#if os(macOS)
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Foundation
    import Logging

    /// Marshals every `PluginCore` method to a JSON-RPC request over the sidecar
    /// transport, and translates inbound notifications/requests into `PluginHost`
    /// callbacks (spec §2 / task 6).
    public actor SidecarPluginCore: PluginMaintenanceExecutableOverriding, SidecarTransportDelegate {
        private let manifest: PluginManifest
        private let layout: PluginRootLayout
        private let supervisor: SidecarSupervisor
        private let maintenanceRequestTimeout: Duration
        private let logger = Logger(label: "com.jicezeng.ctrlx.sidecar.core")

        /// Retained at `initialize`; NEVER marshaled over the wire.
        private var host: (any PluginHost)?
        private var transport: SidecarTransport?
        /// The env passed at `initialize`, retained so a post-crash restart can
        /// re-handshake the fresh child with the same environment.
        private var lastEnv: PluginEnv?
        private var pendingResponses: Set<String> = []
        private var responseContexts: [String: PluginResponseContext] = [:]
        private var retiringTransports: [ObjectIdentifier: Task<Void, Never>] = [:]
        private var recoveryTask: Task<Void, Never>?
        private var isShuttingDown = false
        private var inFlightStatusCount = 0
        private let maintenanceQueue = AgentMaintenanceCoordinator()

        // MARK: - Optional-capability callbacks

        /// Called when the sidecar sends a `prompt_user` notification AND
        /// `manifest.capabilities.modalPrompts == true`. The coordinator sets this
        /// to surface an actual Mac modal; `nil`-safe (ignored when unset).
        public var onPromptUser: (@Sendable (PromptUserRequest) async -> Void)?

        /// Set the `onPromptUser` callback from outside the actor's isolation domain.
        public func setOnPromptUser(_ handler: (@Sendable (PromptUserRequest) async -> Void)?) {
            onPromptUser = handler
        }

        public init(
            manifest: PluginManifest,
            layout: PluginRootLayout,
            supervisor: SidecarSupervisor,
            maintenanceRequestTimeout: Duration = .seconds(30)
        ) {
            self.manifest = manifest
            self.layout = layout
            self.supervisor = supervisor
            self.maintenanceRequestTimeout = maintenanceRequestTimeout
        }

        /// Test seam: inject a ready transport so tests skip the real subprocess spawn.
        /// The caller is responsible for having created the transport with this core as its delegate.
        package func injectTransport(_ t: SidecarTransport) {
            transport = t
        }

        // MARK: - PluginCore

        public func initialize(_ env: PluginEnv, host: any PluginHost) async throws {
            isShuttingDown = false
            self.host = host
            lastEnv = env
            // Refresh the cached transport whenever the supervisor restarts the
            // child after a crash — otherwise post-restart RPCs marshal over the
            // dead pipe and silently fail (translate_event → nil).
            await supervisor.setOnRestart { [weak self] newTransport in
                await self?.adoptTransport(newTransport)
            }
            if transport == nil {
                transport = try await supervisor.startTransport(delegate: self)
            }
            let wire = try PluginEnvWire(env)
            _ = try await requireTransport().request(SidecarRPC.initialize, JSONValue(encoding: wire), timeout: .seconds(10))
        }

        /// Replace the cached transport after a supervisor restart and re-send
        /// `initialize` so the fresh child has its env/handshake before any
        /// subsequent `translate_event` arrives. The retained `host` is reused
        /// as-is (it never crosses the wire), so only the env handshake replays.
        private func adoptTransport(_ t: SidecarTransport) async {
            transport = t
            guard
                let env = lastEnv,
                let wire = try? PluginEnvWire(env),
                let payload = try? JSONValue(encoding: wire) else {
                logger.warning("adoptTransport: could not encode env to re-initialize sidecar '\(manifest.id)'")
                return
            }
            do {
                _ = try await t.request(SidecarRPC.initialize, payload, timeout: .seconds(10))
            } catch {
                logger.warning("adoptTransport: re-initialize RPC failed for '\(manifest.id)': \(error)")
            }
        }

        public func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
            guard let transport else { return nil }
            do {
                let wire = IngressFrameWire(frame)
                let result = try await transport.request(SidecarRPC.translateEvent, JSONValue(encoding: wire))
                if case .null = result {
                    return nil
                }
                return try result.decode(PluginEvent.self)
            } catch {
                logger.debug("translate_event failed: \(error)")
                return nil
            }
        }

        public func deliverResponse(sessionID: String, requestID: String, _ response: AgentResponse) async {
            guard let transport, pendingResponses.insert(sessionID).inserted else {
                logger.warning("Response delivery unavailable or already pending for \(sessionID)")
                return
            }
            responseContexts[sessionID] = PluginResponseContext.current
            defer {
                pendingResponses.remove(sessionID)
                responseContexts.removeValue(forKey: sessionID)
            }
            struct Params: Encodable {
                let sessionID: String
                let requestID: String
                let response: AgentResponse
            }
            let params: JSONValue
            do {
                params = try JSONValue(encoding: Params(sessionID: sessionID, requestID: requestID, response: response))
            } catch {
                // Don't ship a malformed `deliver_response` with nil params and
                // silently drop the user's reply — surface the encode failure.
                logger.error("deliverResponse: failed to encode params for session \(sessionID): \(error) — dropping response")
                return
            }
            do {
                _ = try await transport.request(SidecarRPC.deliverResponse, params)
            } catch {
                logger.warning("Response delivery failed for \(sessionID): \(error)")
                if let failure = error as? TransportError, case .timeout = failure {
                    // Late send_* notifications cannot inherit a later response's
                    // destination. Retire the timed-out ordered stream.
                    await transport.close()
                    if self.transport === transport {
                        self.transport = nil
                        await supervisor.stop()
                        logger.error("Sidecar stopped after response timeout; re-enable the plugin to reconnect")
                    }
                }
            }
        }

        public func refreshProjects() async {
            _ = try? await transport?.request(SidecarRPC.refreshProjects, nil)
        }

        public func commandForLaunch(projectPath: String) async -> LaunchCommand? {
            guard
                let result = try? await transport?.request(
                    SidecarRPC.commandForLaunch,
                    .object(["projectPath": .string(projectPath)])
                ) else { return nil }
            if case .null = result {
                return nil
            }
            return try? result.decode(LaunchCommand.self)
        }

        public func install(configRoot: String?) async throws -> InstallResult {
            try await install(configRoot: configRoot, commandPath: nil)
        }

        public func install(configRoot: String?, commandPath: String?) async throws -> InstallResult {
            try await maintenanceQueue.withExclusive("sidecar") {
                try await self.performInstall(configRoot: configRoot, commandPath: commandPath)
            }
        }

        public func uninstall(configRoot: String?) async throws {
            try await uninstall(configRoot: configRoot, commandPath: nil)
        }

        public func uninstall(configRoot: String?, commandPath: String?) async throws {
            try await maintenanceQueue.withExclusive("sidecar") {
                try await self.performUninstall(configRoot: configRoot, commandPath: commandPath)
            }
        }

        private func performInstall(configRoot: String?, commandPath: String?) async throws -> InstallResult {
            try Task.checkCancellation()
            let transport = try requireTransport()
            do {
                let result = try await transport.request(
                    SidecarRPC.install,
                    configRootParams(configRoot, commandPath: commandPath),
                    timeout: maintenanceRequestTimeout,
                    cancelOnTaskCancellation: true
                )
                return try result.decode(InstallResult.self)
            } catch is CancellationError {
                await retireTransport(transport, reason: "cancelled maintenance request", restartAfterStop: false)
                throw CancellationError()
            } catch let error as TransportError where error.isTimeout {
                await retireTransport(transport, reason: "maintenance request timeout", restartAfterStop: true)
                throw error
            }
        }

        private func performUninstall(configRoot: String?, commandPath: String?) async throws {
            try Task.checkCancellation()
            let transport = try requireTransport()
            do {
                _ = try await transport.request(
                    SidecarRPC.uninstall,
                    configRootParams(configRoot, commandPath: commandPath),
                    timeout: maintenanceRequestTimeout,
                    cancelOnTaskCancellation: true
                )
            } catch is CancellationError {
                await retireTransport(transport, reason: "cancelled maintenance request", restartAfterStop: false)
                throw CancellationError()
            } catch let error as TransportError where error.isTimeout {
                await retireTransport(transport, reason: "maintenance request timeout", restartAfterStop: true)
                throw error
            }
        }

        private func retireTransport(_ transport: SidecarTransport, reason: String, restartAfterStop: Bool) async {
            let key = ObjectIdentifier(transport)
            if let existing = retiringTransports[key] {
                await existing.value
                return
            }
            let shouldStopSupervisor = self.transport === transport
            let completion = AsyncStream<Void>.makeStream()
            let waitTask = Task<Void, Never> {
                for await _ in completion.stream { }
            }
            retiringTransports[key] = waitTask
            defer {
                retiringTransports.removeValue(forKey: key)
                completion.continuation.finish()
            }
            let stopTask = Task<Bool, Never> { [supervisor] in
                await transport.close()
                guard shouldStopSupervisor else { return false }
                return await supervisor.stop()
            }
            if shouldStopSupervisor {
                self.transport = nil
                logger.warning("Sidecar '\(manifest.id)' stopped after \(reason)")
            }
            let stoppedProcess = await stopTask.value
            guard restartAfterStop, stoppedProcess, !isShuttingDown, !Task.isCancelled else { return }
            await restartAfterMaintenanceTimeout()
        }

        private func waitForLifecycleTransitions() async {
            while true {
                let retiring = Array(retiringTransports.values)
                let recovery = recoveryTask
                guard !retiring.isEmpty || recovery != nil else { return }
                for task in retiring {
                    await task.value
                }
                if let recovery {
                    await recovery.value
                }
            }
        }

        private func updateSavedSettings(_ raw: Data) {
            guard let env = lastEnv else { return }
            lastEnv = PluginEnv(
                pluginRoot: env.pluginRoot,
                stateDir: env.stateDir,
                appVersion: env.appVersion,
                settings: raw,
                marketplaceSource: env.marketplaceSource,
                otlpReceiverEndpoint: env.otlpReceiverEndpoint
            )
        }

        private func restartAfterMaintenanceTimeout() async {
            guard !isShuttingDown, !Task.isCancelled, transport == nil, let env = lastEnv else { return }
            if let existing = recoveryTask {
                await existing.value
                return
            }
            let task = Task {
                await self.performRestartAfterMaintenanceTimeout(env: env)
            }
            recoveryTask = task
            await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            if recoveryTask == task {
                recoveryTask = nil
            }
        }

        private func performRestartAfterMaintenanceTimeout(env: PluginEnv) async {
            guard !isShuttingDown, !Task.isCancelled, transport == nil else { return }
            guard
                let wire = try? PluginEnvWire(env),
                let payload = try? JSONValue(encoding: wire) else {
                logger.warning("Sidecar '\(manifest.id)' could not encode env to restart after maintenance timeout")
                return
            }
            do {
                let fresh = try await supervisor.startTransport(delegate: self)
                if isShuttingDown || Task.isCancelled {
                    await Task { [supervisor] in
                        await fresh.close()
                        await supervisor.stop()
                    }.value
                    return
                }
                _ = try await fresh.request(
                    SidecarRPC.initialize,
                    payload,
                    timeout: .seconds(10),
                    cancelOnTaskCancellation: true
                )
                if isShuttingDown || Task.isCancelled {
                    await Task { [supervisor] in
                        await fresh.close()
                        await supervisor.stop()
                    }.value
                    return
                }
                transport = fresh
                logger.info("Sidecar '\(manifest.id)' restarted after maintenance timeout")
            } catch {
                logger.warning("Sidecar '\(manifest.id)' failed to restart after maintenance timeout: \(error)")
                await Task { [supervisor] in
                    _ = await supervisor.stop()
                }.value
                transport = nil
            }
        }

        public func installStatus(configRoot: String?) async -> PluginInstallStatus {
            await installStatus(configRoot: configRoot, commandPath: nil)
        }

        public func installStatus(configRoot: String?, commandPath: String?) async -> PluginInstallStatus {
            guard !Task.isCancelled, !isShuttingDown else { return .agentUnavailable }
            let statusStream = AsyncStream<PluginInstallStatus>.makeStream()
            let requestTask = Task<Void, Never> {
                do {
                    try await self.maintenanceQueue.withExclusive("sidecar") {
                        try Task.checkCancellation()
                        let status = await self.performInFlightInstallStatus(configRoot: configRoot, commandPath: commandPath)
                        statusStream.continuation.yield(status)
                        statusStream.continuation.finish()
                    }
                } catch {
                    statusStream.continuation.yield(.agentUnavailable)
                    statusStream.continuation.finish()
                }
            }
            return await withTaskCancellationHandler {
                for await status in statusStream.stream {
                    return status
                }
                return .agentUnavailable
            } onCancel: {
                requestTask.cancel()
                statusStream.continuation.finish()
            }
        }

        private func performInFlightInstallStatus(configRoot: String?, commandPath: String?) async -> PluginInstallStatus {
            guard !isShuttingDown, !Task.isCancelled else { return .agentUnavailable }
            // Once dispatched to the single-threaded sidecar, drain inside an uncancelled
            // task so caller cancellation returns immediately while maintenanceQueue stays
            // held until the remote query completes, closes, or times out and recovers.
            return await Task<PluginInstallStatus, Never> {
                guard !self.isShuttingDown else { return .agentUnavailable }
                guard let currentTransport = self.transport else { return .agentUnavailable }
                self.inFlightStatusCount += 1
                defer { self.inFlightStatusCount -= 1 }
                do {
                    let result = try await currentTransport.request(
                        SidecarRPC.installStatus,
                        self.configRootParams(configRoot, commandPath: commandPath),
                        timeout: self.maintenanceRequestTimeout,
                        cancelOnTaskCancellation: false
                    )
                    return (try? result.decode(PluginInstallStatus.self)) ?? .agentUnavailable
                } catch let error as TransportError where error.isTimeout {
                    await self.retireTransport(currentTransport, reason: "status request timeout", restartAfterStop: true)
                    return .agentUnavailable
                } catch {
                    return .agentUnavailable
                }
            }.value
        }

        public func applySettings(_ raw: Data) async -> SettingsResult {
            do {
                return try await maintenanceQueue.withExclusive("sidecar") {
                    await self.performApplySettings(raw)
                }
            } catch {
                return .error(field: "settings", message: "Plugin settings update was cancelled.")
            }
        }

        private func performApplySettings(_ raw: Data) async -> SettingsResult {
            let settings = (try? JSONDecoder().decode(JSONValue.self, from: raw)) ?? .object([:])
            let params: JSONValue = .object(["settings": settings])

            for attempt in 0..<2 {
                await waitForLifecycleTransitions()
                guard !isShuttingDown else {
                    return .error(field: "settings", message: "The Agent plugin helper is shutting down; settings could not be applied.")
                }
                guard let currentTransport = transport else {
                    return .error(field: "settings", message: "The Agent plugin helper is unavailable; settings could not be applied.")
                }
                do {
                    let result = try await currentTransport.request(SidecarRPC.applySettings, params)
                    let settingsResult = (try? result.decode(SettingsResult.self)) ?? .applied
                    if case .applied = settingsResult {
                        updateSavedSettings(raw)
                    }
                    return settingsResult
                } catch let TransportError.rpc(rpcError) where rpcError.code == RPCError.methodNotFound(SidecarRPC.applySettings).code {
                    updateSavedSettings(raw)
                    return .applied
                } catch TransportError.peerClosed where attempt == 0 {
                    await waitForLifecycleTransitions()
                    if transport != nil, transport !== currentTransport {
                        continue
                    }
                    return .error(field: "settings", message: "The Agent plugin helper restarted unexpectedly; retry saving settings.")
                } catch {
                    return .error(field: "settings", message: "Could not apply plugin settings: \(error.localizedDescription)")
                }
            }
            return .error(field: "settings", message: "The Agent plugin helper is unavailable; settings could not be applied.")
        }

        public func shutdown() async {
            isShuttingDown = true
            recoveryTask?.cancel()
            if let recovery = recoveryTask {
                await recovery.value
            }
            let retiring = Array(retiringTransports.values)
            for task in retiring {
                await task.value
            }
            if inFlightStatusCount == 0 {
                _ = try? await transport?.request(SidecarRPC.shutdown, nil, timeout: .seconds(3))
            }
            await transport?.close()
            _ = await supervisor.stop()
            transport = nil
        }

        // MARK: - SidecarTransportDelegate (inbound notifications and requests)

        public func handleNotification(_ method: String, _ params: JSONValue?) async {
            guard let host, !Task.isCancelled else { return }
            switch method {
            case HostRPC.setProjects:
                if
                    let obj = params?.objectValue,
                    let list = try? obj["projects"]?.decode([AgentProject].self) {
                    await host.setProjects(list)
                }
            case HostRPC.emitEvent:
                if let event = try? params?.decode(PluginEvent.self) {
                    await host.emit(event)
                }
            case HostRPC.sendText:
                if
                    let obj = params?.objectValue,
                    let sessionID = obj["sessionID"]?.stringValue,
                    let text = obj["text"]?.stringValue {
                    await PluginResponseContext.$current.withValue(responseContexts[sessionID]) {
                        await host.sendText(sessionID: sessionID, text)
                    }
                }
            case HostRPC.sendKeys:
                if
                    let obj = params?.objectValue,
                    let sessionID = obj["sessionID"]?.stringValue,
                    let keys = try? obj["keys"]?.decode([PluginTmuxKey].self) {
                    await PluginResponseContext.$current.withValue(responseContexts[sessionID]) {
                        await host.sendKeys(sessionID: sessionID, keys)
                    }
                }
            case HostRPC.log:
                if let line = try? params?.decode(LogLine.self) {
                    await host.log(line)
                }
            case HostRPC.promptUser:
                // Optional capability: modal_prompts. Gate on manifest before decoding.
                guard manifest.capabilities.modalPrompts else {
                    logger.debug("prompt_user ignored: modal_prompts not declared in manifest")
                    return
                }
                if let req = try? params?.decode(PromptUserRequest.self) {
                    await onPromptUser?(req)
                }
            default:
                logger.debug("unknown inbound notification: \(method)")
            }
        }

        public func handleInboundRequest(_ method: String, _ params: JSONValue?) async -> Result<JSONValue, RPCError> {
            switch method {
            case HostRPC.agentPanes:
                let panes = await host?.agentPanes() ?? []
                return .success(.array(panes.map { .string($0) }))
            default:
                return .failure(.methodNotFound(method))
            }
        }

        // MARK: - Optional capability: rich_pane_detection (spec §Task-17)

        /// Ask the sidecar whether `paneInfo` belongs to its agent.
        ///
        /// Returns `nil` when:
        /// - the manifest does not declare `rich_pane_detection`
        /// - the sidecar answered with a `MethodNotFound` error (not implemented)
        /// - any other transport / decode error
        ///
        /// Callers that receive `nil` MUST fall back to the standard `process_names`
        /// detection path — the `PluginCore` protocol and v1 contract are untouched.
        public func detectPane(_ paneInfo: SidecarPaneInfo) async -> SidecarPaneMatch? {
            guard manifest.capabilities.richPaneDetection else { return nil }
            guard let transport else { return nil }
            do {
                let params = try JSONValue(encoding: paneInfo)
                let result = try await transport.request(SidecarRPC.detectPane, params)
                return try result.decode(SidecarPaneMatch.self)
            } catch {
                logger.debug("detect_pane failed (degrading to nil): \(error)")
                return nil
            }
        }

        // MARK: - Arbitrary sidecar RPC passthrough (spec §10 / Task 16)

        /// Forward an arbitrary `method` string over the sidecar transport.
        /// Used by `PluginRegistry.callCore`'s `default:` path so operator-defined
        /// sidecar methods are reachable via `ctrlx plugin call`.
        public func callRPC(_ method: String, params: JSONValue?) async throws -> JSONValue {
            let t = try requireTransport()
            return try await t.request(method, params)
        }

        // MARK: - Helpers

        private func requireTransport() throws -> SidecarTransport {
            guard let transport else { throw SupervisorError.notExecutable(manifest.id) }
            return transport
        }

        private func configRootParams(_ root: String?, commandPath: String? = nil) -> JSONValue {
            var fields: [String: JSONValue] = ["configRoot": root.map { .string($0) } ?? .null]
            if let commandPath, !commandPath.isEmpty {
                fields["commandPath"] = .string(commandPath)
            }
            return .object(fields)
        }
    }
#endif
