#if os(macOS)
    import CtrlxCommon
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Darwin
    import Dependencies
    import Foundation
    import Synchronization
    import Testing
    @testable import CtrlxServerFeature

    /// Yield while the real socket server runs on Swift's executor; a blocking
    /// read here can starve ingress when parameterized tests run concurrently.
    func awaitIngressAcknowledgement(_ fd: Int32, expected: UInt8 = 1) async throws {
        let flags = fcntl(fd, F_GETFL)
        try #require(flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0)
        defer { _ = fcntl(fd, F_SETFL, flags) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        var ack: UInt8 = 0
        while ContinuousClock.now < deadline {
            let count = Darwin.read(fd, &ack, 1)
            if count == 1 {
                try #require(ack == expected)
                return
            }
            try #require(count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
            try await Task.sleep(for: .milliseconds(10))
        }
        throw POSIXError(.ETIMEDOUT)
    }

    /// Collects every `PluginEvent` that reaches the dispatcher so the round-trip
    /// test can assert the echo core's event arrived.
    private actor EventCollector {
        private(set) var events: [PluginEvent] = []
        func record(_ event: PluginEvent) {
            events.append(event)
        }
    }

    private actor DeferredEchoCore: PluginCore, PluginDeferredIngress {
        private let base = EchoPluginCore()
        private var pending: (IngressFrame, @Sendable (PluginEvent) async -> Void)?
        func deferIngress(_ frame: IngressFrame, emit: @escaping @Sendable (PluginEvent) async -> Void) -> Bool {
            guard frame.context["DEFER"] == "1" else { return false }
            pending = (frame, emit)
            return true
        }

        func finish() async {
            guard let (frame, emit) = pending else { return }
            pending = nil
            if let event = await base.handleIngress(frame) {
                await emit(event)
            }
        }

        func initialize(_ env: PluginEnv, host: any PluginHost) async throws {
            try await base.initialize(env, host: host)
        }

        func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
            await base.handleIngress(frame)
        }

        func deliverResponse(sessionID: String, requestID: String, _ response: AgentResponse) async {
            await base.deliverResponse(sessionID: sessionID, requestID: requestID, response)
        }

        func refreshProjects() async {
            await base.refreshProjects()
        }

        func commandForLaunch(projectPath: String) async -> LaunchCommand? {
            await base.commandForLaunch(projectPath: projectPath)
        }

        func install(configRoot: String?) async throws -> InstallResult {
            try await base.install(configRoot: configRoot)
        }

        func uninstall(configRoot: String?) async throws {
            try await base.uninstall(configRoot: configRoot)
        }

        func installStatus(configRoot: String?) async -> PluginInstallStatus {
            await base.installStatus(configRoot: configRoot)
        }

        func applySettings(_ data: Data) async -> SettingsResult {
            await base.applySettings(data)
        }

        func shutdown() async {
            await base.shutdown()
        }
    }

    private actor DeferredToolPermissionCore: PluginCore, PluginDeferredIngress {
        private var pending: (pane: String, conversation: String, sequence: UInt64, emit: @Sendable (PluginEvent) async -> Void)?

        func deferIngress(_ frame: IngressFrame, emit: @escaping @Sendable (PluginEvent) async -> Void) -> Bool {
            guard
                frame.pluginID == "antigravity",
                let payload = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                payload["hookEventName"] as? String == "PreToolUse",
                let conversation = payload["conversationId"] as? String,
                let pane = frame.tmuxPane,
                let sequence = (payload["sourceSequence"] as? NSNumber)?.uint64Value else { return false }
            pending = (pane, conversation, sequence, emit)
            return true
        }

        func emitDeferredPermission(isAutoApprovable: Bool, clearPending: Bool = true) async {
            guard let item = pending else { return }
            if clearPending {
                pending = nil
            }
            await item.emit(PluginEvent(
                pluginID: "antigravity",
                sessionID: item.conversation,
                state: .awaitingPermission(
                    .init(title: "Run command", description: "rsync -az --delete", isAutoApprovable: isAutoApprovable),
                    requestID: "req-\(item.sequence)"
                ),
                notification: .init(title: "Antigravity", body: "An action needs your permission.", kind: .approval),
                tmuxPane: item.pane,
                sourceSequence: item.sequence
            ))
        }

        func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
            guard
                let payload = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                let conversation = payload["conversationId"] as? String,
                let pane = frame.tmuxPane else { return nil }
            let sequence = (payload["sourceSequence"] as? NSNumber)?.uint64Value
            if frame.pluginID == "codex", payload["hook_event_name"] as? String == "PermissionRequest" {
                return PluginEvent(
                    pluginID: "codex",
                    sessionID: conversation,
                    state: .awaitingPermission(.init(title: "Bash", description: "echo", isAutoApprovable: true), requestID: "codex-req"),
                    tmuxPane: pane,
                    sourceSequence: sequence
                )
            }
            if payload["hookEventName"] as? String == "SessionStart" {
                return PluginEvent(
                    pluginID: frame.pluginID,
                    sessionID: conversation,
                    state: .idle,
                    tmuxPane: pane,
                    conversationStarted: true,
                    sourceSequence: sequence
                )
            }
            if payload["hookEventName"] as? String == "PreInvocation" {
                return PluginEvent(
                    pluginID: frame.pluginID,
                    sessionID: conversation,
                    state: .working,
                    tmuxPane: pane,
                    workflow: .init(kind: .submitted, nativeTurnID: "step-0", transcriptPath: "/tmp/native.jsonl", text: "Prompt"),
                    sourceSequence: sequence
                )
            }
            return PluginEvent(
                pluginID: frame.pluginID,
                sessionID: conversation,
                tmuxPane: pane,
                sourceSequence: sequence
            )
        }

        func initialize(_: PluginEnv, host _: any PluginHost) { }
        func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
        func refreshProjects() { }
        func commandForLaunch(projectPath _: String) -> LaunchCommand? {
            nil
        }

        func install(configRoot _: String?) -> InstallResult {
            .alreadyInstalled
        }

        func uninstall(configRoot _: String?) { }
        func installStatus(configRoot _: String?) -> PluginInstallStatus {
            .notInstalled
        }

        func applySettings(_: Data) -> SettingsResult {
            .applied
        }

        func shutdown() { }
    }

    @Suite("IngressSocketServer")
    struct IngressSocketServerTests {
        // MARK: - Helpers

        private func makeSocketPath() -> String {
            // Keep the path short — sockaddr_un.sun_path caps at ~104 bytes.
            "\(NSTemporaryDirectory())gi-\(UUID().uuidString.prefix(8)).sock"
        }

        private func makeDispatcher(_ collector: EventCollector) -> PluginEventDispatcher {
            PluginEventDispatcher(
                onState: { pluginID, sessionID, state, tmuxPane, projectPath, permissionMode in
                    await collector.record(PluginEvent(
                        pluginID: pluginID,
                        sessionID: sessionID,
                        state: state,
                        tmuxPane: tmuxPane,
                        projectPath: projectPath,
                        permissionMode: permissionMode
                    ))
                }
            )
        }

        /// Connect a client `AF_UNIX` socket to `path`, retrying briefly while the
        /// server finishes binding. Returns the connected fd, or `nil` on failure.
        private func connectClient(to path: String, deadline: Date) -> Int32? {
            while Date() < deadline {
                let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                guard fd >= 0 else { return nil }

                var addr = sockaddr_un()
                addr.sun_family = sa_family_t(AF_UNIX)
                path.withCString { ptr in
                    withUnsafeMutablePointer(to: &addr.sun_path) { sunPath in
                        UnsafeMutableRawPointer(sunPath).copyMemory(from: ptr, byteCount: path.utf8.count + 1)
                    }
                }
                let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
                let result = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        connect(fd, sockPtr, addrLen)
                    }
                }
                if result == 0 {
                    return fd
                }
                close(fd)
                usleep(20_000) // 20ms; server is mid-bind
            }
            return nil
        }

        @discardableResult
        private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
            data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.write(fd, base + offset, raw.count - offset)
                    if n <= 0 {
                        return false
                    }
                    offset += n
                }
                return true
            }
        }

        /// Poll `collector` until it has at least `count` events or the deadline
        /// passes. Sanctioned `Task.sleep` poll: the socket read happens on a real
        /// background queue, so there is no virtual clock to advance. The deadline
        /// is generous because the full suite runs in parallel — under CPU
        /// saturation the background read queue can be starved for several seconds;
        /// the loop still returns the instant the events land, so a long deadline
        /// costs nothing on the happy path and only buys patience under load.
        private func waitForEvents(_ collector: EventCollector, atLeast count: Int) async -> [PluginEvent] {
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                let events = await collector.events
                if events.count >= count {
                    return events
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return await collector.events
        }

        private func echoFrameData(directive: EchoDirective, context: [String: String]) throws -> Data {
            let payload = try JSONEncoder().encode(directive)
            let frame = IngressFrame(pluginID: EchoPluginCore.pluginID, context: context, payload: payload)
            return try frame.encodeFrame()
        }

        private func codexPermissionFrame(pane: String = "%1", eligible: Bool = true, token: String = UUID().uuidString) throws -> Data {
            let directive = EchoDirective(
                sessionID: "native",
                state: .awaitingPermission(.init(title: "Bash", description: "echo", isAutoApprovable: eligible), requestID: "request"),
                tmuxPane: pane
            )
            var payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(directive)) as? [String: Any])
            payload["hook_event_name"] = "PermissionRequest"
            return try IngressFrame(
                pluginID: "codex",
                context: ["TMUX_PANE": "%1", "CTRLX_NATIVE_PERMISSION": "1", "CTRLX_PERMISSION_REQUEST_ID": token],
                payload: JSONSerialization.data(withJSONObject: payload)
            ).encodeFrame()
        }

        // MARK: - Tests

        @Test(arguments: ["on", "off", "stale", "unavailable", "question", "malformed", "legacy", "missingPeer", "wrongPane"])
        func nativeToolApprovalRequiresCurrentIdentityAndYolo(mode: String) async throws {
            try await withDependencies {
                $0[PluginIngressPeerClient.self].capture = { fd in
                    mode == "missingPeer" ? nil : PluginIngressPeerClient.liveValue.capture(fd)
                }
            } operation: {
                let core = EchoPluginCore()
                let dispatcher = PluginEventDispatcher(
                    onState: { _, _, _, _, _, _ in Issue.record("A policy query must not change Agent state") },
                    isYoloModeEnabled: { pane in
                        #expect(pane == "%1")
                        return mode != "off"
                    },
                    withCurrentEvent: { _, _, _, operation in
                        guard mode != "stale" else { return false }
                        await operation()
                        return true
                    }
                )
                let server = IngressSocketServer(socketPath: makeSocketPath(), coreLookup: { _ in mode == "unavailable" ? nil : core }, dispatcher: dispatcher)
                try await server.start()
                let fd = try #require(connectClient(to: await server.boundSocketPath, deadline: Date().addingTimeInterval(2)))
                defer { close(fd) }
                let directive = EchoDirective(sessionID: "conversation", tmuxPane: mode == "wrongPane" ? "%2" : "%1")
                var payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(directive)) as? [String: Any])
                payload["hookEventName"] = "PreToolUse"
                payload["toolCall"] = ["id": mode == "malformed" ? "" : "call", "name": mode == "question" ? "ask_question" : "run_command"]
                var context = ["TMUX_PANE": "%1", "CTRLX_INGRESS_ACK": "1"]
                if mode != "legacy" {
                    context["CTRLX_NATIVE_TOOL_PERMISSION"] = "1"
                }
                let frame = try IngressFrame(pluginID: "antigravity", context: context, payload: JSONSerialization.data(withJSONObject: payload))
                try #require(writeAll(fd, frame.encodeFrame()))
                try await awaitIngressAcknowledgement(fd, expected: mode == "on" ? 2 : 1)
                await server.stop()
            }
        }

        @Test(
            "Antigravity deferred permission prompt survives PreToolUse policy check under real conversation evidence",
            arguments: ["yolo", "yoloFirstHook", "manual", "stale"]
        )
        func antigravityDeferredPermissionSurvivesPreToolAutoApproval(mode: String) async throws {
            let livePeer = try #require(PluginIngressPeerClient.liveValue.captureProcess(getpid()))
            let process = try #require(livePeer.processes.first)
            let activeConversation = UUID().uuidString.lowercased()
            let eventConversation = mode == "stale" ? UUID().uuidString.lowercased() : activeConversation
            let yoloEnabled = mode == "yolo" || mode == "yoloFirstHook" || mode == "stale"

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
                $0[PluginIngressPeerClient.self] = .liveValue
                $0[AgentSessionIdentityClient.self].runtimeID = { _ in process.runtimeID }
            } operation: {
                let manager = await MainActor.run {
                    let tmux = TmuxService()
                    let settings = AppSettings()
                    let manager = MirrorWindowManager(
                        settings: settings, tmuxService: tmux,
                        paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                        editorSessionManager: EditorSessionManager()
                    )
                    manager.setPaneStatesForPreview([.init(
                        paneId: "%1", sessionName: "work", tmuxWindowId: "@1",
                        workspaceIdentity: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                    )])
                    manager.reconcileDetectedAgentSessions(["%1": .init(path: "/fixture", pluginID: "antigravity", processIDs: ["\(process.processID)"])])
                    manager.setYoloMode(enabled: yoloEnabled, for: "%1")
                    return manager
                }
                let binding = try #require(await MainActor.run { manager.currentAgentBinding(forPane: "%1") })
                if mode != "yoloFirstHook" {
                    let seed = PluginEvent(pluginID: "antigravity", sessionID: activeConversation, state: .working, tmuxPane: "%1", sourceSequence: 100)
                    let seeded = await MainActor.run {
                        manager.acceptCurrentEvent(seed, binding: binding, peer: livePeer, nativeConversationID: nil) != nil
                    }
                    #expect(seeded)
                }

                let approvals = Mutex<[String]>([])
                let states = Mutex<[AgentState]>([])
                let notifications = Mutex<Int>(0)
                let logs = Mutex<[LogLine]>([])
                let dispatcher = PluginEventDispatcher(
                    onState: { _, _, state, _, _, _ in states.withLock { $0.append(state) } },
                    onNotification: { _, _, _, _ in notifications.withLock { $0 += 1 } },
                    onAutoApprove: { _, _, requestID in
                        approvals.withLock { $0.append(requestID) }
                        return true
                    },
                    isYoloModeEnabled: { pane in
                        await MainActor.run {
                            guard let context = AgentEventContext.current else { return false }
                            return context.matches(manager.paneStates[pane], runtimeID: { _ in process.runtimeID })
                                && manager.isYoloModeEnabled(for: pane)
                        }
                    },
                    withCurrentEvent: { event, peer, recordSequence, operation in
                        guard let peer else { return false }
                        let context = await MainActor.run {
                            manager.acceptCurrentEvent(event, binding: binding, peer: peer, nativeConversationID: nil, recordSequence: recordSequence)
                        }
                        guard let context else { return false }
                        await AgentEventContext.$current.withValue(context) { await operation() }
                        return true
                    }
                )
                let core = DeferredToolPermissionCore()
                let server = IngressSocketServer(
                    socketPath: makeSocketPath(),
                    coreLookup: { _ in core },
                    dispatcher: dispatcher,
                    timingLog: { line in logs.withLock { $0.append(line) } }
                )
                try await server.start()
                defer { Task { await server.stop() } }

                let fd = try #require(connectClient(to: await server.boundSocketPath, deadline: Date().addingTimeInterval(2)))
                defer { close(fd) }
                let payload: [String: Any] = [
                    "conversationId": eventConversation,
                    "hookEventName": "PreToolUse",
                    "sourceSequence": 200,
                    "toolCall": ["id": "call-1", "name": "run_command"],
                ]
                let frame = try IngressFrame(
                    pluginID: "antigravity",
                    context: ["TMUX_PANE": "%1", "CTRLX_INGRESS_ACK": "1", "CTRLX_NATIVE_TOOL_PERMISSION": "1"],
                    payload: JSONSerialization.data(withJSONObject: payload)
                )
                try #require(writeAll(fd, frame.encodeFrame()))
                try await awaitIngressAcknowledgement(fd, expected: (mode == "yolo" || mode == "yoloFirstHook") ? 2 : 1)
                try await server.waitForPendingFrames()

                // Simulate delayed safety-classifier permission dialog from the same PreToolUse frame.
                await core.emitDeferredPermission(isAutoApprovable: true, clearPending: false)
                let stagesAfterFirst = logs.withLock { lines in
                    lines.compactMap { line -> String? in
                        let json = try? JSONSerialization.jsonObject(with: Data(line.message.dropFirst("hook_timing ".count).utf8)) as? [String: Any]
                        return json?["stage"] as? String
                    }
                }

                switch mode {
                case "yolo",
                     "yoloFirstHook":
                    #expect(!stagesAfterFirst.contains("rejected"))
                    #expect(approvals.withLock { $0 } == ["req-200"])
                    #expect(states.withLock { $0 } == [.working])
                    #expect(notifications.withLock { $0 } == 0)

                    // A replay of the same deferred frame after dispatch must still be rejected.
                    await core.emitDeferredPermission(isAutoApprovable: true, clearPending: true)
                    let stagesAfterReplay = logs.withLock { lines in
                        lines.compactMap { line -> String? in
                            let json = try? JSONSerialization.jsonObject(with: Data(line.message.dropFirst("hook_timing ".count).utf8)) as? [String: Any]
                            return json?["stage"] as? String
                        }
                    }
                    #expect(stagesAfterReplay.contains("rejected"))
                    #expect(approvals.withLock { $0 } == ["req-200"])
                case "manual":
                    #expect(!stagesAfterFirst.contains("rejected"))
                    #expect(approvals.withLock { $0 }.isEmpty)
                    if case .awaitingPermission = states.withLock({ $0.last }) {
                        // Expected manual form for non-YOLO pane.
                    } else {
                        Issue.record("Expected awaitingPermission state for non-YOLO deferred prompt")
                    }
                    #expect(notifications.withLock { $0 } == 1)
                default: // stale
                    #expect(stagesAfterFirst.contains("rejected"))
                    #expect(approvals.withLock { $0 }.isEmpty)
                    #expect(states.withLock { $0 }.isEmpty)
                    #expect(notifications.withLock { $0 } == 0)
                }

                await server.stop()
            }
        }

        @Test(
            "Delayed older hook after PreToolUse policy check cannot rewind conversation across initial states",
            arguments: ["firstBinding", "existingB", "retiredA"],
            ["sessionStart", "submitted"]
        )
        func delayedOlderHookAfterPreToolPolicyCheckDoesNotRewindConversation(initialState: String, delayedKind: String) async throws {
            let agentProcess = PluginIngressPeer.Process(processID: 100, parentProcessID: 1, userID: 501, startSeconds: 1, startMicroseconds: 0)
            let conversationA = UUID().uuidString.lowercased()
            let conversationB = UUID().uuidString.lowercased()

            func syntheticHookPeer(pid: Int32, startedAt seconds: UInt64) throws -> PluginIngressPeer {
                try #require(PluginIngressPeer.capture(peerPID: pid, userID: agentProcess.userID) { value in
                    if value == pid {
                        return .init(processID: pid, parentProcessID: agentProcess.processID, userID: agentProcess.userID, startSeconds: seconds, startMicroseconds: 0)
                    }
                    if value == agentProcess.processID {
                        return agentProcess
                    }
                    return nil
                })
            }

            let seedPeerA = try syntheticHookPeer(pid: 40_001, startedAt: 5)
            let seedPeerB = try syntheticHookPeer(pid: 40_002, startedAt: 10)
            let olderHookA = try syntheticHookPeer(pid: 40_003, startedAt: 20)
            let preToolHookB = try syntheticHookPeer(pid: 40_004, startedAt: 30)
            let newerHookA = try syntheticHookPeer(pid: 40_005, startedAt: 40)
            let incomingPeers = Mutex<[PluginIngressPeer]>([preToolHookB, olderHookA, newerHookA])

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
                $0[PluginIngressPeerClient.self].capture = { _ in
                    incomingPeers.withLock { queue in
                        queue.isEmpty ? nil : queue.removeFirst()
                    }
                }
                $0[AgentSessionIdentityClient.self].runtimeID = { _ in agentProcess.runtimeID }
            } operation: {
                let manager = await MainActor.run {
                    let tmux = TmuxService()
                    let manager = MirrorWindowManager(
                        settings: AppSettings(), tmuxService: tmux,
                        paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                        editorSessionManager: EditorSessionManager()
                    )
                    manager.setPaneStatesForPreview([.init(
                        paneId: "%1", sessionName: "work", tmuxWindowId: "@1",
                        workspaceIdentity: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                    )])
                    manager.reconcileDetectedAgentSessions(["%1": .init(path: "/fixture", pluginID: "antigravity", processIDs: ["\(agentProcess.processID)"])])
                    manager.setYoloMode(enabled: true, for: "%1")
                    return manager
                }
                let binding = try #require(await MainActor.run { manager.currentAgentBinding(forPane: "%1") })
                if initialState == "retiredA" {
                    let seededA = await MainActor.run {
                        manager.acceptCurrentEvent(
                            .init(pluginID: "antigravity", sessionID: conversationA, state: .idle, tmuxPane: "%1", conversationStarted: true, sourceSequence: 50),
                            binding: binding, peer: seedPeerA, nativeConversationID: nil
                        ) != nil
                    }
                    #expect(seededA)
                }
                if initialState != "firstBinding" {
                    let seededB = await MainActor.run {
                        manager.acceptCurrentEvent(
                            .init(pluginID: "antigravity", sessionID: conversationB, state: .idle, tmuxPane: "%1", conversationStarted: true, sourceSequence: 100),
                            binding: binding, peer: seedPeerB, nativeConversationID: nil
                        ) != nil
                    }
                    #expect(seededB)
                }

                let approvals = Mutex<[String]>([])
                let states = Mutex<[AgentState]>([])
                let dispatcher = PluginEventDispatcher(
                    onState: { _, _, state, _, _, _ in states.withLock { $0.append(state) } },
                    onAutoApprove: { _, _, requestID in
                        approvals.withLock { $0.append(requestID) }
                        return true
                    },
                    isYoloModeEnabled: { pane in
                        await MainActor.run {
                            guard let context = AgentEventContext.current else { return false }
                            return context.matches(manager.paneStates[pane], runtimeID: { _ in agentProcess.runtimeID })
                                && manager.isYoloModeEnabled(for: pane)
                        }
                    },
                    withCurrentEvent: { event, peer, recordSequence, operation in
                        guard let peer else { return false }
                        let context = await MainActor.run {
                            manager.acceptCurrentEvent(event, binding: binding, peer: peer, nativeConversationID: nil, recordSequence: recordSequence)
                        }
                        guard let context else { return false }
                        await AgentEventContext.$current.withValue(context) { await operation() }
                        return true
                    }
                )
                let core = DeferredToolPermissionCore()
                let server = IngressSocketServer(socketPath: makeSocketPath(), coreLookup: { _ in core }, dispatcher: dispatcher)
                try await server.start()
                defer { Task { await server.stop() } }

                // 1. PreToolUse for B (started at t=30) passes policy check and registers deferred watcher.
                let preToolFd = try #require(connectClient(to: await server.boundSocketPath, deadline: Date().addingTimeInterval(2)))
                defer { close(preToolFd) }
                let preToolFrame = try IngressFrame(
                    pluginID: "antigravity",
                    context: ["TMUX_PANE": "%1", "CTRLX_INGRESS_ACK": "1", "CTRLX_NATIVE_TOOL_PERMISSION": "1"],
                    payload: JSONSerialization.data(withJSONObject: [
                        "conversationId": conversationB,
                        "hookEventName": "PreToolUse",
                        "sourceSequence": 300,
                        "toolCall": ["id": "call-b", "name": "run_command"],
                    ])
                )
                try #require(writeAll(preToolFd, preToolFrame.encodeFrame()))
                try await awaitIngressAcknowledgement(preToolFd, expected: 2)
                try await server.waitForPendingFrames()

                // 2. Delayed older hook for A (started at t=20) arrives before B's deferred form publishes.
                let olderAFd = try #require(connectClient(to: await server.boundSocketPath, deadline: Date().addingTimeInterval(2)))
                defer { close(olderAFd) }
                let olderAFrame = try IngressFrame(
                    pluginID: "antigravity",
                    context: ["TMUX_PANE": "%1", "CTRLX_INGRESS_ACK": "1"],
                    payload: JSONSerialization.data(withJSONObject: [
                        "conversationId": conversationA,
                        "hookEventName": delayedKind == "sessionStart" ? "SessionStart" : "PreInvocation",
                        "sourceSequence": 200,
                    ])
                )
                try #require(writeAll(olderAFd, olderAFrame.encodeFrame()))
                try await awaitIngressAcknowledgement(olderAFd, expected: 1)
                try await server.waitForPendingFrames()

                #expect(await MainActor.run { manager.paneStates["%1"]?.claudeSessionID } == conversationB)

                // 3. B's deferred permission prompt publishes once and auto-approves; replay is rejected.
                await core.emitDeferredPermission(isAutoApprovable: true, clearPending: false)
                #expect(approvals.withLock { $0 } == ["req-300"])
                #expect(states.withLock { $0 } == [.working])
                await core.emitDeferredPermission(isAutoApprovable: true, clearPending: true)
                #expect(approvals.withLock { $0 } == ["req-300"])

                // 4. Control: a genuinely newer hook for A (started at t=40) still switches away from B.
                let newerAFd = try #require(connectClient(to: await server.boundSocketPath, deadline: Date().addingTimeInterval(2)))
                defer { close(newerAFd) }
                let newerAFrame = try IngressFrame(
                    pluginID: "antigravity",
                    context: ["TMUX_PANE": "%1", "CTRLX_INGRESS_ACK": "1"],
                    payload: JSONSerialization.data(withJSONObject: [
                        "conversationId": conversationA,
                        "hookEventName": "SessionStart",
                        "sourceSequence": 400,
                    ])
                )
                try #require(writeAll(newerAFd, newerAFrame.encodeFrame()))
                try await awaitIngressAcknowledgement(newerAFd, expected: 1)
                try await server.waitForPendingFrames()
                #expect(await MainActor.run { manager.paneStates["%1"]?.claudeSessionID } == conversationA)

                await server.stop()
            }
        }

        @Test("Codex native permission with sourceSequence still publishes after synchronous decision")
        func codexNativePermissionWithSequenceSurvivesPublication() async throws {
            let livePeer = try #require(PluginIngressPeerClient.liveValue.captureProcess(getpid()))
            let process = try #require(livePeer.processes.first)
            let conversation = UUID().uuidString.lowercased()

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
                $0[PluginIngressPeerClient.self] = .liveValue
                $0[AgentSessionIdentityClient.self].runtimeID = { _ in process.runtimeID }
            } operation: {
                let manager = await MainActor.run {
                    let tmux = TmuxService()
                    let manager = MirrorWindowManager(
                        settings: AppSettings(), tmuxService: tmux,
                        paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                        editorSessionManager: EditorSessionManager()
                    )
                    manager.setPaneStatesForPreview([.init(
                        paneId: "%1", sessionName: "work", tmuxWindowId: "@1",
                        workspaceIdentity: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                    )])
                    manager.reconcileDetectedAgentSessions(["%1": .init(path: "/fixture", pluginID: "codex", processIDs: ["\(process.processID)"])])
                    manager.setYoloMode(enabled: true, for: "%1")
                    return manager
                }
                let binding = try #require(await MainActor.run { manager.currentAgentBinding(forPane: "%1") })
                let seeded = await MainActor.run {
                    manager.acceptCurrentEvent(.init(pluginID: "codex", sessionID: conversation, state: .working, tmuxPane: "%1", sourceSequence: 10), binding: binding, peer: livePeer, nativeConversationID: conversation) != nil
                }
                #expect(seeded)

                let states = Mutex<[AgentState]>([])
                let dispatcher = PluginEventDispatcher(
                    onState: { _, _, state, _, _, _ in states.withLock { $0.append(state) } },
                    isYoloModeEnabled: { pane in await MainActor.run { manager.isYoloModeEnabled(for: pane) } },
                    withCurrentEvent: { event, peer, recordSequence, operation in
                        guard let peer else { return false }
                        let context = await MainActor.run {
                            manager.acceptCurrentEvent(event, binding: binding, peer: peer, nativeConversationID: conversation, recordSequence: recordSequence)
                        }
                        guard let context else { return false }
                        await AgentEventContext.$current.withValue(context) { await operation() }
                        return true
                    }
                )
                let core = DeferredToolPermissionCore()
                let server = IngressSocketServer(socketPath: makeSocketPath(), coreLookup: { _ in core }, dispatcher: dispatcher)
                try await server.start()
                defer { Task { await server.stop() } }

                let fd = try #require(connectClient(to: await server.boundSocketPath, deadline: Date().addingTimeInterval(2)))
                defer { close(fd) }
                let payload: [String: Any] = [
                    "conversationId": conversation,
                    "hook_event_name": "PermissionRequest",
                    "sourceSequence": 50,
                ]
                let frame = try IngressFrame(
                    pluginID: "codex",
                    context: ["TMUX_PANE": "%1", "CTRLX_NATIVE_PERMISSION": "1", "CTRLX_PERMISSION_REQUEST_ID": UUID().uuidString],
                    payload: JSONSerialization.data(withJSONObject: payload)
                )
                try #require(writeAll(fd, frame.encodeFrame()))
                try await awaitIngressAcknowledgement(fd, expected: 2)
                try await server.waitForPendingFrames()
                #expect(states.withLock { $0 } == [.working])
                await server.stop()
            }
        }

        @Test("Codex native replies require current peer, pane, YOLO and plugin eligibility", arguments: ["on", "off", "stale", "missingPeer", "wrongPane", "ineligible", "invalidToken", "unavailable"])
        func codexNativePermission(mode: String) async throws {
            try await withDependencies {
                $0[PluginIngressPeerClient.self].capture = { fd in mode == "missingPeer" ? nil : PluginIngressPeerClient.liveValue.capture(fd) }
            } operation: {
                let keys = Mutex(0)
                let states = Mutex<[AgentState]>([])
                let core = EchoPluginCore()
                let dispatcher = PluginEventDispatcher(
                    onState: { _, _, state, _, _, _ in states.withLock { $0.append(state) } },
                    onAutoApprove: { _, _, _ in
                        keys.withLock { $0 += 1 }
                        return true
                    },
                    isYoloModeEnabled: { _ in mode != "off" },
                    withCurrentEvent: { _, _, _, operation in
                        guard mode != "stale" else { return false }
                        await operation()
                        return true
                    }
                )
                let server = IngressSocketServer(socketPath: makeSocketPath(), coreLookup: { _ in mode == "unavailable" ? nil : core }, dispatcher: dispatcher)
                try await server.start()
                let fd = try #require(connectClient(to: await server.boundSocketPath, deadline: Date().addingTimeInterval(2)))
                defer { close(fd) }
                let frame = try codexPermissionFrame(
                    pane: mode == "wrongPane" ? "%2" : "%1", eligible: mode != "ineligible",
                    token: mode == "invalidToken" ? "invalid" : UUID().uuidString
                )
                #expect(writeAll(fd, frame))
                try await awaitIngressAcknowledgement(fd, expected: mode == "on" ? 2 : 3)
                try await server.waitForPendingFrames()
                #expect(keys.withLock { $0 } == 0)
                if mode == "on" {
                    #expect(states.withLock { $0 } == [.working])
                }
                if mode == "off" || mode == "ineligible" {
                    if case let .awaitingPermission(permission, _) = states.withLock({ $0.last }) {
                        #expect(!permission.isAutoApprovable)
                    } else {
                        Issue.record("Expected manual approval form")
                    }
                }
                await server.stop()
            }
        }

        @Test("A blocked Viewer publication cannot hold the native permission reply", arguments: ["none", "other-pane", "pre-tool"])
        func nativeReplyPrecedesPublication(preceding: String) async throws {
            try await withDependencies { $0[PluginIngressPeerClient.self] = .liveValue } operation: {
                let earlierFrame = preceding != "none"
                let gate = AsyncStream<Void>.makeStream()
                defer { gate.continuation.finish() }
                let published = Mutex<[String]>([])
                let dispatcher = PluginEventDispatcher(onState: { _, session, _, _, _, _ in
                    if session == (earlierFrame ? "earlier" : "native") {
                        for await _ in gate.stream {
                            break
                        }
                    }
                    published.withLock { $0.append(session) }
                }, isYoloModeEnabled: { _ in true })
                let core = EchoPluginCore()
                let server = IngressSocketServer(socketPath: makeSocketPath(), coreLookup: { _ in core }, dispatcher: dispatcher)
                try await server.start()
                defer { Task { await server.stop() } }
                let fd = try #require(connectClient(to: await server.boundSocketPath, deadline: Date().addingTimeInterval(2)))
                defer { close(fd) }
                if earlierFrame {
                    let directive = EchoDirective(sessionID: "earlier", state: .working)
                    var payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(directive)) as? [String: Any])
                    payload["hook_event_name"] = preceding == "pre-tool" ? "PreToolUse" : "UserPromptSubmit"
                    payload["session_id"] = "native"
                    let earlier = try IngressFrame(
                        pluginID: "codex", context: ["TMUX_PANE": preceding == "pre-tool" ? "%1" : "%2", "CTRLX_INGRESS_ACK": "1"],
                        payload: JSONSerialization.data(withJSONObject: payload)
                    )
                    try #require(writeAll(fd, earlier.encodeFrame()))
                    try await awaitIngressAcknowledgement(fd)
                }
                try #require(writeAll(fd, codexPermissionFrame()))
                try await awaitIngressAcknowledgement(fd, expected: 2)
                #expect(published.withLock { $0 }.isEmpty)
                gate.continuation.finish()
                try await server.waitForPendingFrames()
                #expect(published.withLock { $0 } == (earlierFrame ? ["earlier", "native"] : ["native"]))
                await server.stop()
            }
        }

        @Test("A pending conversation change in the same pane precedes a Codex permission")
        func permissionRespectsEarlierConversationChange() async throws {
            try await withDependencies { $0[PluginIngressPeerClient.self] = .liveValue } operation: {
                let current = Mutex("native")
                let dispatcher = PluginEventDispatcher(
                    onState: { _, session, _, _, _, _ in current.withLock { $0 = session } },
                    isYoloModeEnabled: { _ in true },
                    withCurrentEvent: { event, _, _, operation in
                        guard event.sessionID != "native" || current.withLock({ $0 == event.sessionID }) else { return false }
                        await operation()
                        return true
                    }
                )
                let core = EchoPluginCore()
                let server = IngressSocketServer(socketPath: makeSocketPath(), coreLookup: { _ in core }, dispatcher: dispatcher)
                try await server.start()
                defer { Task { await server.stop() } }
                let fd = try #require(connectClient(to: await server.boundSocketPath, deadline: Date().addingTimeInterval(2)))
                defer { close(fd) }
                let change = try IngressFrame(
                    pluginID: "codex", context: ["TMUX_PANE": "%1", "CTRLX_INGRESS_ACK": "1"],
                    payload: JSONEncoder().encode(EchoDirective(sessionID: "replacement", state: .working, delayMs: 150))
                )
                try #require(writeAll(fd, change.encodeFrame()))
                try await awaitIngressAcknowledgement(fd)
                try #require(writeAll(fd, codexPermissionFrame()))
                try await awaitIngressAcknowledgement(fd, expected: 3)
                try await server.waitForPendingFrames()
                #expect(current.withLock { $0 } == "replacement")
                await server.stop()
            }
        }

        @Test("Stopping ingress releases a pending native hook without allowing it")
        func stopDuringPermissionCheck() async throws {
            try await withDependencies { $0[PluginIngressPeerClient.self] = .liveValue } operation: {
                let started = AsyncStream<Void>.makeStream()
                let gate = AsyncStream<Void>.makeStream()
                defer { gate.continuation.finish() }
                let dispatcher = PluginEventDispatcher(
                    onState: { _, _, _, _, _, _ in Issue.record("Stopped ingress must not publish a late decision.") },
                    nativePermissionCheck: { _, _, _ in
                        started.continuation.finish()
                        for await _ in gate.stream {
                            break
                        }
                        return true
                    }
                )
                let core = EchoPluginCore()
                let server = IngressSocketServer(socketPath: makeSocketPath(), coreLookup: { _ in core }, dispatcher: dispatcher)
                try await server.start()
                defer { Task { await server.stop() } }
                let fd = try #require(connectClient(to: await server.boundSocketPath, deadline: Date().addingTimeInterval(2)))
                defer { close(fd) }
                try #require(writeAll(fd, codexPermissionFrame()))
                for await _ in started.stream {
                    break
                }
                await server.stop()
                try await awaitIngressAcknowledgement(fd, expected: 3)
            }
        }

        @Test("Native permission decisions follow queued state and re-read each YOLO toggle")
        func nativeToolApprovalReadsCurrentPolicyAfterTheIngressBarrier() async throws {
            try await withDependencies {
                $0[PluginIngressPeerClient.self] = .liveValue
            } operation: {
                let yolo = Mutex(false)
                let core = EchoPluginCore()
                let dispatcher = PluginEventDispatcher(
                    onState: { _, _, state, _, _, _ in yolo.withLock { $0 = state == .working } },
                    isYoloModeEnabled: { _ in yolo.withLock { $0 } }
                )
                let server = IngressSocketServer(socketPath: makeSocketPath(), coreLookup: { _ in core }, dispatcher: dispatcher)
                try await server.start()
                let fd = try #require(connectClient(to: await server.boundSocketPath, deadline: Date().addingTimeInterval(2)))
                defer { close(fd) }
                var payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(EchoDirective(sessionID: "conversation"))) as? [String: Any])
                payload["hookEventName"] = "PreToolUse"
                payload["toolCall"] = ["id": "call", "name": "run_command"]
                let frame = try IngressFrame(pluginID: "antigravity", context: ["TMUX_PANE": "%1", "CTRLX_INGRESS_ACK": "1", "CTRLX_NATIVE_TOOL_PERMISSION": "1"], payload: JSONSerialization.data(withJSONObject: payload))
                for enabled in [true, false, true] {
                    let state = EchoDirective(sessionID: "%1", state: enabled ? .working : .idle, delayMs: 100)
                    try #require(writeAll(fd, echoFrameData(directive: state, context: ["TMUX_PANE": "%1", "CTRLX_INGRESS_ACK": "1"])))
                    try await awaitIngressAcknowledgement(fd)
                    try #require(writeAll(fd, frame.encodeFrame()))
                    try await awaitIngressAcknowledgement(fd, expected: enabled ? 2 : 1)
                }
                await server.stop()
            }
        }

        @Test(arguments: [false, true])
        func antigravityTimingSurvivesImmediateAndDeferredDispatch(deferred: Bool) async throws {
            let logs = Mutex<[LogLine]>([])
            let collector = EventCollector()
            let core = DeferredEchoCore()
            let dispatcher = PluginEventDispatcher(onState: { plugin, session, state, pane, project, _ in
                AntigravityHookTiming.current?.record(.stateApplied, state: state)
                await collector.record(.init(pluginID: plugin, sessionID: session, state: state, tmuxPane: pane, projectPath: project))
            })
            let server = IngressSocketServer(socketPath: makeSocketPath(), coreLookup: { _ in core }, dispatcher: dispatcher, timingLog: { line in
                logs.withLock { $0.append(line) }
            })
            try await server.start()
            defer { Task { await server.stop() } }
            let conversation = UUID().uuidString
            let directive = EchoDirective(sessionID: conversation, state: .doneWorking(summary: "private-answer-canary"))
            var payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(directive)) as? [String: Any])
            payload["conversationId"] = conversation
            payload["hookEventName"] = "PreInvocation"
            payload["sourceSequence"] = 42
            payload["hookStartedAtUnixMs"] = 1_800_000_000_000 as Int64
            payload["hookSentAtUnixMs"] = 1_800_000_000_010 as Int64
            let frame = try IngressFrame(pluginID: "antigravity", context: ["TMUX_PANE": "%114", "CTRLX_INGRESS_ACK": "1", "DEFER": deferred ? "1" : "0"], payload: JSONSerialization.data(withJSONObject: payload))
            let fd = try #require(connectClient(to: await pathOf(server), deadline: Date().addingTimeInterval(5)))
            defer { close(fd) }
            try #require(writeAll(fd, frame.encodeFrame()))
            try await awaitIngressAcknowledgement(fd)
            try await server.waitForPendingFrames()
            if deferred {
                #expect(await collector.events.isEmpty)
                await core.finish()
            }
            #expect(await collector.events.count == 1)
            let records = try logs.withLock { lines in
                try lines.map { line in
                    #expect(!line.message.contains("private-answer-canary"))
                    return try #require(JSONSerialization.jsonObject(with: Data(line.message.dropFirst("hook_timing ".count).utf8)) as? [String: Any])
                }
            }
            let stages = records.compactMap { $0["stage"] as? String }
            #expect(stages == (deferred
                    ? ["received", "enqueued", "processing", "deferred", "deferred_ready", "state_applied", "dispatched"]
                    : ["received", "enqueued", "processing", "translated", "state_applied", "dispatched"]))
            #expect(records.allSatisfy { $0["sequence"] as? Int == 42 && $0["pane"] as? String == "%114" })
            #expect(records.first?["hook_started_unix_ms"] as? Int64 == 1_800_000_000_000)
            #expect(AntigravityHookTiming.current == nil)
            await server.stop()
        }

        @Test("receipt captures a kernel peer before a synchronous hook exits")
        func receiptCapturesKernelPeer() async throws {
            let captured = Mutex<PluginIngressPeer?>(nil)
            try await withDependencies {
                $0[PluginIngressPeerClient.self].capture = { fd in
                    let peer = PluginIngressPeerClient.liveValue.capture(fd)
                    captured.withLock { $0 = peer }
                    return peer
                }
            } operation: {
                let collector = EventCollector()
                let core = EchoPluginCore()
                let server = IngressSocketServer(socketPath: makeSocketPath(), coreLookup: { _ in core }, dispatcher: makeDispatcher(collector))
                try await server.start()
                defer { Task { await server.stop() } }
                let fd = try #require(connectClient(to: await pathOf(server), deadline: Date().addingTimeInterval(5)))
                defer { close(fd) }
                var timeout = timeval(tv_sec: 5, tv_usec: 0)
                #expect(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0)
                #expect(try writeAll(fd, echoFrameData(directive: .init(sessionID: "workflow-peer", state: .working), context: [
                    "TMUX_PANE": "%1", "CTRLX_INGRESS_ACK": "1", "PEER_PID": "1",
                ])))
                #expect(shutdown(fd, SHUT_WR) == 0)
                try await awaitIngressAcknowledgement(fd)
                let peer = try #require(captured.withLock { $0 })
                #expect(peer.processes.first?.processID == getpid())
                #expect(peer.processes.first?.userID == getuid())
                #expect(await waitForEvents(collector, atLeast: 1).count == 1)
                await server.stop()
            }
        }

        @Test("deferred completion preserves the kernel peer without holding the ingress barrier")
        func deferredCompletionKeepsItsOriginalPeerAndLetsOtherFramesThrough() async throws {
            let captured = Mutex<PluginIngressPeer?>(nil)
            let delivered = Mutex<PluginIngressPeer?>(nil)
            try await withDependencies {
                $0[PluginIngressPeerClient.self].capture = { fd in
                    let peer = PluginIngressPeerClient.liveValue.capture(fd)
                    captured.withLock {
                        if $0 == nil {
                            $0 = peer
                        }
                    }
                    return peer
                }
            } operation: {
                let collector = EventCollector()
                let core = DeferredEchoCore()
                let dispatcher = PluginEventDispatcher(onState: { plugin, session, state, pane, project, _ in
                    await collector.record(.init(pluginID: plugin, sessionID: session, state: state, tmuxPane: pane, projectPath: project))
                }, withCurrentEvent: { event, peer, _, operation in
                    if event.sessionID == "deferred" {
                        delivered.withLock { $0 = peer }
                    }
                    await operation()
                    return true
                })
                let server = IngressSocketServer(socketPath: makeSocketPath(), coreLookup: { _ in core }, dispatcher: dispatcher)
                try await server.start()
                defer { Task { await server.stop() } }
                let first = try #require(connectClient(to: await pathOf(server), deadline: Date().addingTimeInterval(5)))
                try #require(writeAll(first, echoFrameData(directive: .init(sessionID: "deferred", state: .doneWorking(summary: "Final")), context: ["DEFER": "1", "CTRLX_INGRESS_ACK": "1"])))
                try await awaitIngressAcknowledgement(first)
                close(first)
                try await server.waitForPendingFrames()
                #expect(await collector.events.isEmpty)
                let second = try #require(connectClient(to: await pathOf(server), deadline: Date().addingTimeInterval(5)))
                defer { close(second) }
                try #require(writeAll(second, echoFrameData(directive: .init(sessionID: "normal", state: .working), context: ["CTRLX_INGRESS_ACK": "1"])))
                try await awaitIngressAcknowledgement(second)
                try await server.waitForPendingFrames()
                #expect(await collector.events.map(\.sessionID) == ["normal"])
                await core.finish()
                #expect(await collector.events.map(\.sessionID) == ["normal", "deferred"])
                #expect(delivered.withLock { $0 } == captured.withLock { $0 })
                #expect(delivered.withLock { $0?.processes.first?.processID } == getpid())
                await server.stop()
            }
        }

        @Test(arguments: [false, true])
        func pendingBarrierIsReleasedOnShutdownOrCancellation(cancelWait: Bool) async throws {
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            let core = EchoPluginCore()
            let server = IngressSocketServer(socketPath: makeSocketPath(), coreLookup: { _ in
                for await _ in gate.stream {
                    break
                }
                return core
            }, dispatcher: makeDispatcher(EventCollector()))
            try await server.start()
            defer { Task { await server.stop() } }
            let fd = try #require(connectClient(to: await pathOf(server), deadline: Date().addingTimeInterval(5)))
            defer { close(fd) }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            try #require(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0)
            try #require(writeAll(fd, echoFrameData(directive: .init(sessionID: "blocked", state: .working), context: ["CTRLX_INGRESS_ACK": "1"])))
            try await awaitIngressAcknowledgement(fd)
            let waiter = Task {
                do {
                    try await server.waitForPendingFrames()
                    Issue.record("The blocked ingress barrier completed early")
                } catch is CancellationError {
                    return
                } catch { Issue.record(Comment(rawValue: error.localizedDescription)) }
            }
            try await Task.sleep(for: .milliseconds(20))
            if cancelWait {
                waiter.cancel()
            } else {
                await server.stop()
            }
            await waiter.value
            gate.continuation.finish()
            await server.stop()
            await #expect(throws: CancellationError.self) { try await server.waitForPendingFrames() }
        }

        @Test("round-trip: an echo frame produces a PluginEvent that reaches the dispatcher")
        func roundTrip() async throws {
            let collector = EventCollector()
            let dispatcher = makeDispatcher(collector)
            let core = EchoPluginCore()
            let server = IngressSocketServer(
                socketPath: makeSocketPath(),
                coreLookup: { id in id == EchoPluginCore.pluginID ? core : nil },
                dispatcher: dispatcher
            )
            try await server.start()
            defer { Task { await server.stop() } }

            let path = await pathOf(server)
            let fd = try #require(connectClient(to: path, deadline: Date().addingTimeInterval(5)))
            defer { close(fd) }

            let directive = EchoDirective(sessionID: "sess-1", state: .working)
            let frameData = try echoFrameData(directive: directive, context: ["TMUX_PANE": "%1"])
            #expect(writeAll(fd, frameData))

            let events = await waitForEvents(collector, atLeast: 1)
            #expect(events.count == 1)
            let event = try #require(events.first)
            #expect(event.pluginID == EchoPluginCore.pluginID)
            #expect(event.sessionID == "sess-1")
            #expect(event.state == .working)
            // tmuxPane bootstrapped from the frame context (echo falls back to it).
            #expect(event.tmuxPane == "%1")

            await server.stop()
        }

        @Test("a malformed frame is dropped and the socket survives a subsequent good frame")
        func malformedThenGood() async throws {
            let collector = EventCollector()
            let dispatcher = makeDispatcher(collector)
            let core = EchoPluginCore()
            let server = IngressSocketServer(
                socketPath: makeSocketPath(),
                coreLookup: { id in id == EchoPluginCore.pluginID ? core : nil },
                dispatcher: dispatcher
            )
            try await server.start()
            defer { Task { await server.stop() } }

            let path = await pathOf(server)
            let fd = try #require(connectClient(to: path, deadline: Date().addingTimeInterval(5)))
            defer { close(fd) }

            // 1) Malformed: a 4-byte length prefix followed by non-JSON bytes.
            let garbage = Data([0xFF, 0xFE, 0xFD])
            var malformed = Data()
            var len = UInt32(garbage.count).bigEndian
            malformed.append(Data(bytes: &len, count: 4))
            malformed.append(garbage)
            #expect(writeAll(fd, malformed))

            // 2) A good frame on the same connection should still land.
            let directive = EchoDirective(sessionID: "sess-2", state: .doneWorking(summary: nil))
            let good = try echoFrameData(directive: directive, context: ["TMUX_PANE": "%2"])
            #expect(writeAll(fd, good))

            let events = await waitForEvents(collector, atLeast: 1)
            #expect(events.count == 1)
            #expect(events.first?.sessionID == "sess-2")
            #expect(events.first?.state?.needsAttention == true)

            await server.stop()
        }

        @Test("a frame for an unknown plugin id is dropped")
        func unknownPluginDropped() async throws {
            let collector = EventCollector()
            let dispatcher = makeDispatcher(collector)
            let core = EchoPluginCore()
            let server = IngressSocketServer(
                socketPath: makeSocketPath(),
                // Only echo is known; "ghost" resolves to nil.
                coreLookup: { id in id == EchoPluginCore.pluginID ? core : nil },
                dispatcher: dispatcher
            )
            try await server.start()
            defer { Task { await server.stop() } }

            let path = await pathOf(server)
            let fd = try #require(connectClient(to: path, deadline: Date().addingTimeInterval(5)))
            defer { close(fd) }

            // Frame for a plugin the lookup doesn't know.
            let payload = try JSONEncoder().encode(EchoDirective(sessionID: "x", state: .working))
            let ghost = IngressFrame(pluginID: "ghost", context: [:], payload: payload)
            #expect(try writeAll(fd, ghost.encodeFrame()))

            // Follow with a known-good echo frame to prove the socket is still alive
            // and to give the collector something to wait on deterministically.
            let good = try echoFrameData(
                directive: EchoDirective(sessionID: "sess-known", state: .working),
                context: [:]
            )
            #expect(writeAll(fd, good))

            let events = await waitForEvents(collector, atLeast: 1)
            // Only the known plugin's event arrives; the ghost frame was dropped.
            #expect(events.count == 1)
            #expect(events.first?.sessionID == "sess-known")

            await server.stop()
        }

        @Test("frames from separate connections dispatch in arrival order, not processing-completion order")
        func serializedDispatchOrder() async throws {
            let collector = EventCollector()
            let dispatcher = makeDispatcher(collector)
            let core = EchoPluginCore()
            let server = IngressSocketServer(
                socketPath: makeSocketPath(),
                coreLookup: { id in id == EchoPluginCore.pluginID ? core : nil },
                dispatcher: dispatcher
            )
            try await server.start()
            defer { Task { await server.stop() } }
            let path = await pathOf(server)

            // Connection A: a frame that is slow to process (400ms artificial delay).
            let fdA = try #require(connectClient(to: path, deadline: Date().addingTimeInterval(5)))
            defer { close(fdA) }
            let frameA = try echoFrameData(
                directive: EchoDirective(sessionID: "A", state: .working, tmuxPane: "%1", delayMs: 400),
                context: [:]
            )
            #expect(writeAll(fdA, frameA))

            // Let A be accepted and enter processing before B arrives.
            try await Task.sleep(for: .milliseconds(150))

            // Connection B: processes instantly. With one racing task per connection,
            // B's event would reach the dispatcher ~250ms *before* A's; a serialized
            // ingress must still dispatch A first because it arrived first.
            let fdB = try #require(connectClient(to: path, deadline: Date().addingTimeInterval(5)))
            defer { close(fdB) }
            let frameB = try echoFrameData(
                directive: EchoDirective(sessionID: "B", state: .working, tmuxPane: "%2", delayMs: 0),
                context: [:]
            )
            #expect(writeAll(fdB, frameB))

            let events = await waitForEvents(collector, atLeast: 2)
            #expect(events.count == 2)
            #expect(events.map(\.sessionID) == ["A", "B"])

            await server.stop()
        }

        /// Read the bound path back off the actor (the server holds it privately for
        /// liveness, but the test supplied it; this just keeps the read on-actor).
        private func pathOf(_ server: IngressSocketServer) async -> String {
            await server.boundSocketPath
        }
    }
#endif
