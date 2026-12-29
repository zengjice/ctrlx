#if os(macOS)
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Foundation

    /// JSON-RPC & NDJSON streaming facade for `ctrlx build` commands.
    /// Enforces kernel-verified `PluginIngressPeer` identity via `CLICallerAuthorizer`
    /// and never relies on client-supplied job IDs or env vars for authorization.
    enum SwiftBuildQueueCLIService {
        static let methods: [String] = [
            "build.submit",
            "build.status",
            "build.list",
            "build.logs",
            "build.cancel",
            "build.config.get",
            "build.config.set",
            "build.clear_completed",
        ]

        static let streamMethods: [String] = [
            "build.wait",
            "build.logs.stream",
        ]

        static func handle(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            service: SwiftBuildQueueService,
            authorizer: CLICallerAuthorizer,
            persistConfiguration: @escaping @MainActor @Sendable (SwiftBuildQueueConfiguration) -> Void
        ) async -> JSONRPCResponse {
            do {
                switch request.method {
                case "build.submit":
                    return try await handleSubmit(request, peer: peer, service: service, authorizer: authorizer)
                case "build.status":
                    try requireVerifiedPeer(peer)
                    return try await handleStatus(request, service: service)
                case "build.list":
                    try requireVerifiedPeer(peer)
                    return await handleList(request, service: service)
                case "build.logs":
                    try requireVerifiedPeer(peer)
                    return try await handleLogs(request, service: service)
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

        // MARK: - Streaming (`build.wait`, `build.logs.stream`)

        static func handleStream(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            writer: APISocketStreamWriter,
            service: SwiftBuildQueueService
        ) async {
            let id = request.id
            guard peer != nil else {
                _ = await writer.sendHandshake(JSONRPCResponse(
                    id: id,
                    error: .init(
                        code: "caller_unverified",
                        message: "Cannot verify the calling process identity on the CtrlX socket."
                    )
                ))
                await writer.finish(id: id, reason: "caller_unverified")
                await writer.waitUntilDrained()
                return
            }
            let params = request.params
            guard let rawJobID = params["job_id"]?.stringValue, let jobID = UUID(uuidString: rawJobID) else {
                _ = await writer.sendHandshake(.invalidParams(id: id, "A valid job_id UUID is required."))
                await writer.finish(id: id, reason: "invalid_params")
                return
            }

            let isLogsStream = request.method == "build.logs.stream"
            let followLogs = isLogsStream ? true : (params["follow_logs"]?.boolValue == true)
            let tailLines = max(0, min(5_000, params["tail"]?.intValue ?? (isLogsStream ? 200 : 200)))

            let subscription: SwiftBuildSubscription
            do {
                subscription = try await service.subscribe(
                    jobID: jobID,
                    includeLogs: followLogs,
                    tailLines: tailLines
                )
            } catch let error as SwiftBuildQueueError {
                _ = await writer.sendHandshake(JSONRPCResponse(
                    id: id,
                    error: .init(code: error.code, message: error.localizedDescription)
                ))
                await writer.finish(id: id, reason: error.code)
                return
            } catch {
                _ = await writer.sendHandshake(.internalError(id: id, error.localizedDescription))
                await writer.finish(id: id, reason: "internal_error")
                return
            }

            var handshakeResult: [String: JSONValue] = [
                "job": .object(subscription.job.toJSONObject()),
                "log_offset": .int(subscription.initialOffset),
            ]
            if followLogs {
                handshakeResult["lines"] = .array(subscription.initialLines.map(JSONValue.string))
            }
            let handshake = JSONRPCResponse(id: id, result: handshakeResult, stream: true)
            guard await writer.sendHandshake(handshake) else {
                await subscription.unsubscribe()
                return
            }

            if subscription.job.state.isTerminal || subscription.stream == nil {
                _ = await writer.sendEvent(JSONRPCStreamEvent(
                    id: id,
                    event: "build.completed",
                    seq: 1,
                    ts: Date().formatted(.iso8601),
                    data: ["job": .object(subscription.job.toJSONObject())]
                ))
                await writer.finish(id: id, reason: "completed")
                await writer.waitUntilDrained()
                await subscription.unsubscribe()
                return
            }

            guard let eventStream = subscription.stream else {
                await writer.finish(id: id, reason: "completed")
                await subscription.unsubscribe()
                return
            }

            let disconnectTask = Task {
                await writer.waitUntilClosed()
                await subscription.unsubscribe()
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
                Task { await subscription.unsubscribe() }
            }

            var seq: UInt64 = 0
            var sentCompletion = false
            for await event in eventStream {
                if subscription.didLag() {
                    await writer.finish(id: id, reason: "stream_lagged")
                    await writer.waitUntilDrained()
                    return
                }
                guard await writer.isOpen else { break }
                seq += 1
                let ts = Date().formatted(.iso8601)
                switch event {
                case let .stateChanged(record):
                    let accepted = await writer.sendEvent(JSONRPCStreamEvent(
                        id: id,
                        event: "build.state",
                        seq: seq,
                        ts: ts,
                        data: ["job": .object(record.toJSONObject())]
                    ))
                    if !accepted {
                        await writer.waitUntilDrained()
                        return
                    }
                case let .logChunk(lines, offset, truncated):
                    let accepted = await writer.sendEvent(JSONRPCStreamEvent(
                        id: id,
                        event: "build.log",
                        seq: seq,
                        ts: ts,
                        data: [
                            "job_id": .string(jobID.uuidString),
                            "lines": .array(lines.map(JSONValue.string)),
                            "offset": .int(offset),
                            "truncated": .bool(truncated),
                        ]
                    ))
                    if !accepted {
                        await writer.waitUntilDrained()
                        return
                    }
                case let .completed(record):
                    if subscription.didLag() {
                        await writer.finish(id: id, reason: "stream_lagged")
                        await writer.waitUntilDrained()
                        return
                    }
                    sentCompletion = true
                    _ = await writer.sendEvent(JSONRPCStreamEvent(
                        id: id,
                        event: "build.completed",
                        seq: seq,
                        ts: ts,
                        data: ["job": .object(record.toJSONObject())]
                    ))
                    await writer.finish(id: id, reason: "completed")
                    await writer.waitUntilDrained()
                    return
                }
            }
            if subscription.didLag() {
                if await writer.isOpen {
                    await writer.finish(id: id, reason: "stream_lagged")
                    await writer.waitUntilDrained()
                }
                return
            }
            if !sentCompletion, await writer.isOpen {
                if let (latest, _) = await service.job(id: jobID), latest.state.isTerminal {
                    seq += 1
                    _ = await writer.sendEvent(JSONRPCStreamEvent(
                        id: id,
                        event: "build.completed",
                        seq: seq,
                        ts: Date().formatted(.iso8601),
                        data: ["job": .object(latest.toJSONObject())]
                    ))
                    await writer.finish(id: id, reason: "completed")
                    await writer.waitUntilDrained()
                    return
                }
                await writer.finish(id: id, reason: "closed")
                await writer.waitUntilDrained()
            }
        }

        // MARK: - Request Handlers

        private static func handleSubmit(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            service: SwiftBuildQueueService,
            authorizer: CLICallerAuthorizer
        ) async throws -> JSONRPCResponse {
            guard let peer else {
                throw CLICallerAuthorizationError(
                    code: "caller_unverified",
                    message: "Cannot verify the calling process identity on the CtrlX socket."
                )
            }
            let snapshot = await authorizer.managedAgents()
            if let buildRegistryError = snapshot.managedBuildRegistryError {
                throw CLICallerAuthorizationError(
                    code: "operator_only",
                    message: "Cannot submit build jobs because persisted build process isolation could not be verified on startup: \(buildRegistryError)"
                )
            }
            if snapshot.matchesManagedBuild(peer) {
                throw SwiftBuildQueueError.nestedBuildDenied
            }

            let owner: SwiftBuildJobOwner
            if let agent = snapshot.matchingAgent(for: peer) {
                owner = .agent(processID: agent.processID, runtimeID: agent.runtimeID)
            } else if let shell = snapshot.matchingAgentPaneShell(for: peer) {
                owner = .agentPaneShell(processID: shell.processID, runtimeID: shell.runtimeID)
            } else if let caller = peer.processes.first {
                let parent = peer.processes.dropFirst().first
                owner = .localCaller(
                    processID: caller.processID,
                    runtimeID: caller.runtimeID,
                    parentProcessID: parent?.processID,
                    parentRuntimeID: parent?.runtimeID
                )
            } else {
                owner = .localOperator
            }

            let p = request.params
            guard case let .array(rawCmd) = p["command"] else {
                throw APIError.invalidParams("command array is required.")
            }
            let command = try rawCmd.map { value -> String in
                guard let str = value.stringValue else {
                    throw APIError.invalidParams("command elements must be strings.")
                }
                return str
            }
            guard let cwd = p["cwd"]?.stringValue, !cwd.isEmpty else {
                throw APIError.invalidParams("cwd is required.")
            }
            let workspaceKey = p["workspace_key"]?.stringValue
            let label = p["label"]?.stringValue
            let requestedCompilerJobs = p["compiler_jobs"]?.intValue
            if p["compiler_jobs"] != nil, requestedCompilerJobs == nil {
                throw APIError.invalidParams("compiler_jobs must be a positive integer.")
            }

            var env: [String: String] = [:]
            if let rawEnv = p["env"], rawEnv != .null {
                guard case let .object(dict) = rawEnv else {
                    throw APIError.invalidParams("env must be a string-to-string object.")
                }
                for (k, v) in dict {
                    guard let sv = v.stringValue else {
                        throw APIError.invalidParams("env.\(k) must be a string.")
                    }
                    env[k] = sv
                }
            }

            let (job, queuePosition) = try await service.submit(
                command: command,
                workingDirectory: cwd,
                workspaceKey: workspaceKey,
                label: label,
                environment: env,
                requestedCompilerJobs: requestedCompilerJobs,
                owner: owner
            )
            let config = await service.currentConfiguration()
            return JSONRPCResponse(id: request.id, result: [
                "job": .object(job.toJSONObject(queuePosition: queuePosition)),
                "config": .object(config.toJSONObject()),
            ])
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
                    throw SwiftBuildQueueError.jobNotFound("Unknown build job '\(rawJobID)'.")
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
                    "running": .int(snap.runningJobs.count),
                    "queued": .int(snap.queuedJobs.count),
                    "completed": .int(snap.recentCompletedJobs.count),
                ]),
            ])
        }

        private static func handleLogs(
            _ request: JSONRPCRequest,
            service: SwiftBuildQueueService
        ) async throws -> JSONRPCResponse {
            guard let rawJobID = request.params["job_id"]?.stringValue, let jobID = UUID(uuidString: rawJobID) else {
                throw APIError.invalidParams("A valid job_id UUID is required.")
            }
            let tailLines = max(0, min(5_000, request.params["tail"]?.intValue ?? 200))
            if let rawSinceOffset = request.params["since_offset"], rawSinceOffset != .null {
                guard let sinceOffset = rawSinceOffset.intValue, sinceOffset >= 0 else {
                    throw APIError.invalidParams("since_offset must be a non-negative integer.")
                }
                let (job, lines, offset, complete) = try await service.readLogsSince(
                    jobID: jobID,
                    sinceOffset: sinceOffset,
                    maxLines: tailLines
                )
                return JSONRPCResponse(id: request.id, result: [
                    "job": .object(job.toJSONObject()),
                    "lines": .array(lines.map(JSONValue.string)),
                    "log_offset": .int(offset),
                    "complete": .bool(complete),
                ])
            }
            let (job, lines, offset) = try await service.readLogs(jobID: jobID, tailLines: tailLines)
            return JSONRPCResponse(id: request.id, result: [
                "job": .object(job.toJSONObject()),
                "lines": .array(lines.map(JSONValue.string)),
                "log_offset": .int(offset),
            ])
        }

        private static func handleCancel(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            service: SwiftBuildQueueService,
            authorizer: CLICallerAuthorizer
        ) async throws -> JSONRPCResponse {
            guard let peer else {
                throw CLICallerAuthorizationError(
                    code: "operator_only",
                    message: "Cannot verify the calling process identity on the CtrlX socket."
                )
            }
            guard let rawJobID = request.params["job_id"]?.stringValue, let jobID = UUID(uuidString: rawJobID) else {
                throw APIError.invalidParams("A valid job_id UUID is required.")
            }
            let snapshot = await authorizer.managedAgents()
            if let buildRegistryError = snapshot.managedBuildRegistryError {
                throw CLICallerAuthorizationError(
                    code: "operator_only",
                    message: "Cannot cancel build jobs because persisted build process isolation could not be verified on startup: \(buildRegistryError)"
                )
            }
            if snapshot.matchesManagedBuild(peer) {
                throw CLICallerAuthorizationError(
                    code: "operator_only",
                    message: "Managed build processes cannot cancel build queue jobs."
                )
            }
            guard let (existing, _) = await service.job(id: jobID) else {
                throw SwiftBuildQueueError.jobNotFound("Unknown build job '\(rawJobID)'.")
            }

            // A verified caller (Agent or local shell) may cancel its own submitted job
            // even when external operator CLI mutations are disabled; cancelling another
            // caller's job requires local non-Agent operator authority (P2-5).
            let isSelfOwner: Bool = switch existing.owner {
            case .agent,
                 .agentPaneShell,
                 .localCaller:
                existing.owner.matches(peer: peer, snapshot: snapshot)
            case .localOperator:
                false
            }
            if !isSelfOwner {
                try await authorizer.authorize(.operatorStandard, peer: peer)
            }

            let reason = request.params["reason"]?.stringValue ?? "user_cancelled"
            let (updated, alreadyTerminal) = try await service.cancel(jobID: jobID, reason: reason)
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
            let p = request.params
            var maxParallel: Int?
            if let value = p["max_parallel"], value != .null {
                guard let n = value.intValue, n >= 1 else {
                    throw SwiftBuildQueueError.invalidConfiguration("max_parallel must be a positive integer.")
                }
                maxParallel = n
            }

            var compilerJobs: Int?
            if let value = p["compiler_jobs"], value != .null {
                if let str = value.stringValue, str.lowercased() == "auto" {
                    compilerJobs = 0
                } else if let n = value.intValue, n >= 0 {
                    compilerJobs = n
                } else {
                    throw SwiftBuildQueueError.invalidConfiguration("compiler_jobs must be 'auto' or a positive integer.")
                }
            }

            guard maxParallel != nil || compilerJobs != nil else {
                throw APIError.invalidParams("Provide at least one of max_parallel or compiler_jobs.")
            }

            let updated = await service.updateConfiguration(
                maxConcurrentJobs: maxParallel,
                configuredCompilerJobs: compilerJobs
            )
            await persistConfiguration(updated)
            return JSONRPCResponse(id: request.id, result: updated.toJSONObject())
        }
    }
#endif
