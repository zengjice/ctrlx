#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Foundation

    /// JSON-RPC & NDJSON streaming facade for lightweight Host build-slot coordination.
    /// Enforces kernel-verified `PluginIngressPeer` identity via `CLICallerAuthorizer`.
    package enum SwiftBuildQueueCLIService {
        package static let methods: [String] = [
            "build.status",
            "build.list",
            "build.release",
            "build.cancel",
            "build.config.get",
            "build.config.set",
            "build.clear_completed",
        ]

        package static let streamMethods: [String] = [
            "build.acquire",
        ]

        package static func handle(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            service: SwiftBuildQueueService,
            authorizer: CLICallerAuthorizer,
            persistConfiguration: @escaping @MainActor @Sendable (SwiftBuildQueueConfiguration) -> Void
        ) async -> JSONRPCResponse {
            do {
                switch request.method {
                case "build.status":
                    try requireVerifiedPeer(peer)
                    return try await handleStatus(request, service: service)
                case "build.list":
                    try requireVerifiedPeer(peer)
                    return await handleList(request, service: service)
                case "build.release":
                    return try await handleRelease(request, peer: peer, service: service, authorizer: authorizer)
                case "build.cancel":
                    return try await handleCancel(request, peer: peer, service: service, authorizer: authorizer)
                case "build.config.get":
                    try requireVerifiedPeer(peer)
                    let config = await service.currentConfiguration()
                    return JSONRPCResponse(id: request.id, result: config.toJSONObject())
                case "build.config.set":
                    try await authorizer.authorize(.operatorStandard, peer: peer)
                    return try await handleConfigSet(request, service: service, persistConfiguration: persistConfiguration)
                case "build.clear_completed":
                    try await authorizer.authorize(.operatorStandard, peer: peer)
                    let cleared = await service.clearCompleted()
                    return JSONRPCResponse(id: request.id, result: ["cleared": .int(cleared)])
                default:
                    return .methodNotFound(id: request.id, request.method)
                }
            } catch let error as CLICallerAuthorizationError {
                return JSONRPCResponse(id: request.id, error: .init(code: error.code, message: error.message))
            } catch let error as SwiftBuildQueueError {
                return JSONRPCResponse(id: request.id, error: .init(code: error.code, message: error.localizedDescription))
            } catch let error as APIError {
                return .invalidParams(id: request.id, error.localizedDescription)
            } catch {
                return .internalError(id: request.id, error.localizedDescription)
            }
        }

        // MARK: - Streaming (`build.acquire`)

        package static func handleStream(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            writer: APISocketStreamWriter,
            service: SwiftBuildQueueService,
            authorizer: CLICallerAuthorizer
        ) async {
            let id = request.id
            guard request.method == "build.acquire" else {
                _ = await writer.sendHandshake(.methodNotFound(id: id, request.method))
                await writer.finish(id: id, reason: "method_not_found")
                await writer.waitUntilDrained()
                return
            }

            let acquireResult: SwiftBuildAcquireResult
            do {
                let verifiedPeer = try requireVerifiedPeer(peer)
                let owner = await resolveOwner(peer: verifiedPeer, authorizer: authorizer)
                let holder = verifiedPeer.processes.first.map {
                    SwiftBuildLeaseHolder(processID: $0.processID, runtimeID: $0.runtimeID)
                }
                let parsed = try parseAcquireParams(request.params)
                acquireResult = try await service.acquire(
                    workingDirectory: parsed.cwd,
                    workspaceKey: parsed.workspaceKey,
                    tool: parsed.tool,
                    label: parsed.label,
                    requestedCompilerJobs: parsed.requestedCompilerJobs,
                    owner: owner,
                    holder: holder,
                    peer: verifiedPeer
                )
            } catch let error as CLICallerAuthorizationError {
                _ = await writer.sendHandshake(JSONRPCResponse(id: id, error: .init(code: error.code, message: error.message)))
                await writer.finish(id: id, reason: error.code)
                await writer.waitUntilDrained()
                return
            } catch let error as SwiftBuildQueueError {
                _ = await writer.sendHandshake(JSONRPCResponse(id: id, error: .init(code: error.code, message: error.localizedDescription)))
                await writer.finish(id: id, reason: error.code)
                await writer.waitUntilDrained()
                return
            } catch let error as APIError {
                _ = await writer.sendHandshake(.invalidParams(id: id, error.localizedDescription))
                await writer.finish(id: id, reason: "invalid_params")
                await writer.waitUntilDrained()
                return
            } catch {
                _ = await writer.sendHandshake(.internalError(id: id, error.localizedDescription))
                await writer.finish(id: id, reason: "internal_error")
                await writer.waitUntilDrained()
                return
            }

            let config = await service.currentConfiguration()
            let handle: SwiftBuildLeaseHandle
            switch acquireResult {
            case let .nestedPassthrough(parentJobID, effectiveCompilerJobs, compilerJobsSource):
                let handshake = JSONRPCResponse(
                    id: id,
                    result: [
                        "nested": .bool(true),
                        "parent_job_id": .string(parentJobID.uuidString),
                        "effective_compiler_jobs": .int(effectiveCompilerJobs),
                        "compiler_jobs_source": .string(compilerJobsSource.rawValue),
                        "config": .object(config.toJSONObject()),
                    ],
                    stream: true
                )
                _ = await writer.sendHandshake(handshake)
                await writer.finish(id: id, reason: "nested_passthrough")
                await writer.waitUntilDrained()
                return
            case let .leased(leasedHandle):
                handle = leasedHandle
            }

            let handshake = JSONRPCResponse(
                id: id,
                result: [
                    "job": .object(handle.job.toJSONObject(queuePosition: handle.queuePosition)),
                    "config": .object(config.toJSONObject()),
                ],
                stream: true
            )
            guard await writer.sendHandshake(handshake) else {
                await handle.releaseOnDisconnect()
                return
            }

            // Releasing on socket EOF ensures crashed, SIGKILL'd, or Ctrl-C'd callers
            // never leave stale slots holding up the queue.
            let disconnectTask = Task {
                await writer.waitUntilClosed()
                await handle.releaseOnDisconnect()
            }
            let heartbeatTask = Task {
                while !Task.isCancelled, await writer.isOpen {
                    try? await Task.sleep(for: .seconds(15))
                    guard !Task.isCancelled, await writer.isOpen else { break }
                    let ok = await writer.sendEvent(JSONRPCStreamEvent(
                        id: id,
                        event: "heartbeat",
                        ts: Date().formatted(.iso8601)
                    ))
                    if !ok { break }
                }
            }
            defer {
                heartbeatTask.cancel()
                disconnectTask.cancel()
                Task { await handle.releaseOnDisconnect() }
            }

            var seq: UInt64 = 0
            for await event in handle.stream {
                guard await writer.isOpen else { break }
                seq += 1
                let ts = Date().formatted(.iso8601)
                switch event {
                case let .granted(record):
                    let accepted = await writer.sendEvent(JSONRPCStreamEvent(
                        id: id,
                        event: "build.granted",
                        seq: seq,
                        ts: ts,
                        data: ["job": .object(record.toJSONObject())]
                    ))
                    if !accepted {
                        await handle.releaseOnDisconnect()
                        await writer.waitUntilDrained()
                        return
                    }
                case let .cancelRequested(jobID, reason):
                    let accepted = await writer.sendEvent(JSONRPCStreamEvent(
                        id: id,
                        event: "build.cancel_requested",
                        seq: seq,
                        ts: ts,
                        data: [
                            "job_id": .string(jobID.uuidString),
                            "reason": .string(reason),
                        ]
                    ))
                    if !accepted {
                        await handle.releaseOnDisconnect()
                        await writer.waitUntilDrained()
                        return
                    }
                case let .cancelled(record):
                    _ = await writer.sendEvent(JSONRPCStreamEvent(
                        id: id,
                        event: "build.cancelled",
                        seq: seq,
                        ts: ts,
                        data: ["job": .object(record.toJSONObject())]
                    ))
                    await writer.finish(id: id, reason: "cancelled")
                    await writer.waitUntilDrained()
                    return
                }
            }

            if await writer.isOpen {
                await writer.finish(id: id, reason: "completed")
                await writer.waitUntilDrained()
            }
        }

        // MARK: - Helpers & Unary Handlers

        @discardableResult
        private static func requireVerifiedPeer(_ peer: PluginIngressPeer?) throws -> PluginIngressPeer {
            guard let peer else {
                throw CLICallerAuthorizationError(
                    code: "caller_unverified",
                    message: "Cannot verify the calling process identity on the CtrlX socket."
                )
            }
            return peer
        }

        private static func resolveOwner(
            peer: PluginIngressPeer,
            authorizer: CLICallerAuthorizer
        ) async -> SwiftBuildJobOwner {
            let snapshot = await authorizer.managedAgents()
            if let agent = snapshot.matchingAgent(for: peer) {
                return .agent(processID: agent.processID, runtimeID: agent.runtimeID)
            }
            if let shell = snapshot.matchingAgentPaneShell(for: peer) {
                return .agentPaneShell(processID: shell.processID, runtimeID: shell.runtimeID)
            }
            if let caller = peer.processes.first {
                let parent = peer.processes.dropFirst().first
                let terminalLeader = peer.controllingTerminalLeader
                return .localCaller(
                    processID: caller.processID,
                    runtimeID: caller.runtimeID,
                    parentProcessID: parent?.processID,
                    parentRuntimeID: parent?.runtimeID,
                    callerSessionID: caller.sessionID,
                    terminalLeaderProcessID: terminalLeader?.processID,
                    terminalLeaderRuntimeID: terminalLeader?.runtimeID,
                    terminalControllingTTY: terminalLeader?.controllingTTY
                )
            }
            return .localOperator
        }

        private struct ParsedAcquireParams {
            package let cwd: String
            package let workspaceKey: String?
            package let tool: String?
            package let label: String?
            package let requestedCompilerJobs: Int?
        }

        private static func parseAcquireParams(_ params: [String: JSONValue]) throws -> ParsedAcquireParams {
            guard let cwd = params["cwd"]?.stringValue, !cwd.isEmpty else {
                throw APIError.invalidParams("cwd is required.")
            }
            if params["tool"] != nil, params["tool"] != .null, params["tool"]?.stringValue == nil {
                throw APIError.invalidParams("tool must be a string.")
            }
            if params["label"] != nil, params["label"] != .null, params["label"]?.stringValue == nil {
                throw APIError.invalidParams("label must be a string.")
            }
            if params["workspace_key"] != nil, params["workspace_key"] != .null, params["workspace_key"]?.stringValue == nil {
                throw APIError.invalidParams("workspace_key must be a string.")
            }
            let requestedCompilerJobs = params["compiler_jobs"]?.intValue
            if params["compiler_jobs"] != nil, params["compiler_jobs"] != .null, requestedCompilerJobs == nil {
                throw APIError.invalidParams("compiler_jobs must be a positive integer.")
            }
            return ParsedAcquireParams(
                cwd: cwd,
                workspaceKey: params["workspace_key"]?.stringValue,
                tool: params["tool"]?.stringValue,
                label: params["label"]?.stringValue,
                requestedCompilerJobs: requestedCompilerJobs
            )
        }

        private static func handleStatus(
            _ request: JSONRPCRequest,
            service: SwiftBuildQueueService
        ) async throws -> JSONRPCResponse {
            if let rawJobID = request.params["job_id"]?.stringValue, !rawJobID.isEmpty {
                guard let jobID = UUID(uuidString: rawJobID) else {
                    throw APIError.invalidParams("Invalid job_id UUID: '\(rawJobID)'.")
                }
                guard let (job, pos) = await service.job(id: jobID) else {
                    throw SwiftBuildQueueError.jobNotFound("Unknown build lease '\(rawJobID)'.")
                }
                let config = await service.currentConfiguration()
                return JSONRPCResponse(id: request.id, result: [
                    "job": .object(job.toJSONObject(queuePosition: pos)),
                    "config": .object(config.toJSONObject()),
                ])
            }
            return await handleList(request, service: service)
        }

        private static func handleList(
            _ request: JSONRPCRequest,
            service: SwiftBuildQueueService
        ) async -> JSONRPCResponse {
            let includeCompleted = request.params["include_completed"]?.boolValue ?? true
            let snap = await service.snapshot()
            let running = snap.runningJobs.map { JSONValue.object($0.toJSONObject()) }
            let queued = snap.queuedJobs.enumerated().map { idx, job in
                JSONValue.object(job.toJSONObject(queuePosition: idx + 1))
            }
            let completed = includeCompleted
                ? snap.recentCompletedJobs.map { JSONValue.object($0.toJSONObject()) }
                : []
            return JSONRPCResponse(id: request.id, result: [
                "config": .object(snap.configuration.toJSONObject()),
                "running": .array(running),
                "queued": .array(queued),
                "completed": .array(completed),
                "counts": .object([
                    "running": .int(running.count),
                    "queued": .int(queued.count),
                    "completed": .int(snap.recentCompletedJobs.count),
                ]),
            ])
        }

        private static func handleRelease(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            service: SwiftBuildQueueService,
            authorizer _: CLICallerAuthorizer
        ) async throws -> JSONRPCResponse {
            let verifiedPeer = try requireVerifiedPeer(peer)
            guard let rawJobID = request.params["job_id"]?.stringValue, let jobID = UUID(uuidString: rawJobID) else {
                throw APIError.invalidParams("A valid job_id UUID is required.")
            }
            guard let (existing, _) = await service.job(id: jobID) else {
                throw SwiftBuildQueueError.jobNotFound("Unknown build lease '\(rawJobID)'.")
            }

            // P1-1: ONLY the exact CLI process that acquired the lease may report completion.
            // Sibling processes in the same shell, the owning Agent, and Operators must use `build.cancel`.
            guard let holder = existing.holder, holder.matchesExact(verifiedPeer) else {
                throw CLICallerAuthorizationError(
                    code: "lease_holder_only",
                    message: "Only the CLI process holding this build lease may report completion; use build.cancel to request cancellation."
                )
            }

            // P2-3: Bounds-checked integer conversion; reject out-of-range or non-integer exit codes.
            let exitCode: Int32?
            if let rawExitCode = request.params["exit_code"], rawExitCode != .null {
                guard
                    let intValue = rawExitCode.intValue,
                    let exact = Int32(exactly: intValue),
                    (0...255).contains(exact) else {
                    throw APIError.invalidParams("exit_code must be an integer between 0 and 255.")
                }
                exitCode = exact
            } else {
                exitCode = nil
            }

            let state: SwiftBuildJobState?
            if let rawState = request.params["state"], rawState != .null {
                guard
                    let stateStr = rawState.stringValue,
                    let parsed = SwiftBuildJobState(rawValue: stateStr),
                    parsed.isTerminal else {
                    throw APIError.invalidParams("state must be one of: succeeded, failed, cancelled.")
                }
                state = parsed
            } else {
                state = nil
            }

            let reason: String?
            if let rawReason = request.params["reason"], rawReason != .null {
                guard let reasonStr = rawReason.stringValue else {
                    throw APIError.invalidParams("reason must be a string.")
                }
                reason = reasonStr
            } else {
                reason = nil
            }

            guard let result = await service.release(
                jobID: jobID,
                exitCode: exitCode,
                reportedState: state,
                reason: reason
            ) else {
                throw SwiftBuildQueueError.jobNotFound("Unknown build lease '\(rawJobID)'.")
            }
            return JSONRPCResponse(id: request.id, result: [
                "job": .object(result.job.toJSONObject()),
                "already_terminal": .bool(result.alreadyTerminal),
            ])
        }

        private static func handleCancel(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            service: SwiftBuildQueueService,
            authorizer: CLICallerAuthorizer
        ) async throws -> JSONRPCResponse {
            let verifiedPeer = try requireVerifiedPeer(peer)
            guard let rawJobID = request.params["job_id"]?.stringValue, let jobID = UUID(uuidString: rawJobID) else {
                throw APIError.invalidParams("A valid job_id UUID is required.")
            }
            guard let (existing, _) = await service.job(id: jobID) else {
                throw SwiftBuildQueueError.jobNotFound("Unknown build lease '\(rawJobID)'.")
            }

            let snapshot = await authorizer.managedAgents()
            if !existing.owner.matches(peer: verifiedPeer, snapshot: snapshot) {
                if snapshot.intersects(verifiedPeer) {
                    throw CLICallerAuthorizationError(
                        code: "agent_denied",
                        message: "Agents can only cancel build slots they own."
                    )
                }
                try await authorizer.authorize(.operatorStandard, peer: verifiedPeer)
            }

            let reason = request.params["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveReason = (reason?.isEmpty == false ? reason! : nil) ?? "user_cancelled"
            let (updated, alreadyTerminal) = try await service.cancel(jobID: jobID, reason: effectiveReason)
            return JSONRPCResponse(id: request.id, result: [
                "job": .object(updated.toJSONObject()),
                "already_terminal": .bool(alreadyTerminal),
            ])
        }

        private static func handleConfigSet(
            _ request: JSONRPCRequest,
            service: SwiftBuildQueueService,
            persistConfiguration: @escaping @MainActor @Sendable (SwiftBuildQueueConfiguration) -> Void
        ) async throws -> JSONRPCResponse {
            let params = request.params
            let maxParallel: Int?
            if let raw = params["max_parallel"] {
                guard let value = raw.intValue, value >= 1 else {
                    throw APIError.invalidParams("max_parallel must be a positive integer.")
                }
                maxParallel = value
            } else {
                maxParallel = nil
            }

            let compilerJobs: Int?
            if let raw = params["compiler_jobs"] {
                if let str = raw.stringValue?.lowercased(), str == "auto" {
                    compilerJobs = 0
                } else if let value = raw.intValue, value >= 1 {
                    compilerJobs = value
                } else {
                    throw APIError.invalidParams("compiler_jobs must be 'auto' or a positive integer.")
                }
            } else {
                compilerJobs = nil
            }

            guard maxParallel != nil || compilerJobs != nil else {
                throw APIError.invalidParams("Specify at least one of max_parallel or compiler_jobs.")
            }

            let updated = await service.updateConfiguration(
                maxConcurrentJobs: maxParallel,
                configuredCompilerJobs: compilerJobs
            )
            await MainActor.run {
                persistConfiguration(updated)
            }
            return JSONRPCResponse(id: request.id, result: updated.toJSONObject())
        }
    }
#endif
