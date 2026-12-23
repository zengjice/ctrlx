#if os(macOS)
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Darwin
    import Foundation
    import Testing
    @testable import CtrlxServerFeature

    // MARK: - MockPluginHost (local mirror; cannot import CtrlxPluginProtocolTests)

    /// Records every `PluginHost` callback for assertion.
    actor MockPluginHost: PluginHost {
        private(set) var projectsCalls: [[AgentProject]] = []
        private(set) var emittedEvents: [PluginEvent] = []
        private(set) var sentText: [(sessionID: String, text: String)] = []
        private(set) var sentKeys: [(sessionID: String, keys: [PluginTmuxKey])] = []
        private(set) var logLines: [LogLine] = []
        private(set) var responseContexts: [PluginResponseContext?] = []

        func setProjects(_ projects: [AgentProject]) async {
            projectsCalls.append(projects)
        }

        func emit(_ event: PluginEvent) async {
            emittedEvents.append(event)
        }

        func sendText(sessionID: String, _ text: String) async {
            responseContexts.append(PluginResponseContext.current)
            sentText.append((sessionID, text))
        }

        func sendKeys(sessionID: String, _ keys: [PluginTmuxKey]) async {
            responseContexts.append(PluginResponseContext.current)
            sentKeys.append((sessionID, keys))
        }

        func log(_ line: LogLine) async {
            logLines.append(line)
        }
    }

    /// A host variant that returns fixed pane IDs from `agentPanes()`.
    actor PanesHost: PluginHost {
        private let panes: [String]

        init(panes: [String]) {
            self.panes = panes
        }

        func setProjects(_: [AgentProject]) async { }
        func emit(_: PluginEvent) async { }
        func sendText(sessionID _: String, _: String) async { }
        func sendKeys(sessionID _: String, _: [PluginTmuxKey]) async { }
        func log(_: LogLine) async { }

        func agentPanes() async -> [String] {
            panes
        }
    }

    // MARK: - MockSidecarProcess

    /// An in-memory peer transport wired to a `SidecarPluginCore`'s transport via
    /// two `Pipe()`s. Simulates the sidecar process for unit tests.
    ///
    /// Wire topology:
    ///   core's appTransport writes  → appToPeer  → peerTransport reads
    ///   peerTransport writes        → peerToApp  → core's appTransport reads
    ///
    /// The core is the delegate of appTransport so it handles inbound notifications
    /// and requests from the peer. The peer's scripted handler answers App→Sidecar
    /// requests (e.g. initialize, translate_event).
    actor MockSidecarProcess {
        private let appToPeer = Pipe()
        private let peerToApp = Pipe()

        /// The peer transport (simulates the sidecar process side).
        private let peerTransport: SidecarTransport
        private let peerDelegate: PeerDelegate

        private static func makeManifest(id: String) -> PluginManifest {
            PluginManifest(
                schemaVersion: 1,
                id: id,
                displayName: id,
                shortName: id,
                version: "1.0.0",
                processNames: [],
                ui: PluginManifest.UI(icon: nil, color: nil),
                runtime: .sidecar,
                sidecar: PluginManifest.Sidecar(executable: "/nonexistent/sidecar")
            )
        }

        private static func makeLayout() -> PluginRootLayout {
            PluginRootLayout(
                pluginRoot: URL(fileURLWithPath: "/tmp"),
                stateDir: URL(fileURLWithPath: "/tmp"),
                logDir: URL(fileURLWithPath: "/tmp"),
                ingressSocketPath: "/tmp/test.sock",
                appVersion: "1.0.0"
            )
        }

        init() {
            _ = fcntl(appToPeer.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            _ = fcntl(peerToApp.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            self.peerDelegate = PeerDelegate()
            // Peer writes to peerToApp pipe (app reads from it).
            self.peerTransport = SidecarTransport(
                writeHandle: peerToApp.fileHandleForWriting,
                delegate: peerDelegate
            )
        }

        /// Register a scripted handler for App→Sidecar requests arriving at the peer.
        func onRequest(_ handler: @escaping @Sendable (String, JSONValue?) async -> Result<JSONValue, RPCError>) {
            peerDelegate.setHandler(handler)
        }

        /// Push a notification from the peer (Sidecar→App direction).
        func pushNotification(_ method: String, _ params: JSONValue?) async throws {
            try await peerTransport.notify(method, params)
        }

        /// Send a request from the peer side (Sidecar→App), e.g. `agent_panes`.
        func request(_ method: String, _ params: JSONValue?) async throws -> JSONValue {
            try await peerTransport.request(method, params)
        }

        /// Create a `SidecarPluginCore` with the app-side transport injected (no real spawn).
        ///
        /// Creates the core first, then creates the app-side transport with the core as its
        /// delegate — so inbound peer→app notifications and requests reach the core directly.
        func makeCore(manifestID: String) async throws -> SidecarPluginCore {
            try await makeCore(manifest: Self.makeManifest(id: manifestID))
        }

        /// Overload that accepts a fully-specified manifest (used by capability tests).
        func makeCore(manifest: PluginManifest) async throws -> SidecarPluginCore {
            let layout = Self.makeLayout()
            let supervisor = SidecarSupervisor(manifest: manifest, layout: layout)
            let core = SidecarPluginCore(manifest: manifest, layout: layout, supervisor: supervisor)

            // App writes to appToPeer (peer reads from it); app reads from peerToApp (peer writes to it).
            let appTransport = SidecarTransport(
                writeHandle: appToPeer.fileHandleForWriting,
                delegate: core
            )

            // Wire read loops: app reads what peer writes and vice versa.
            let peerStream = byteStream(peerToApp.fileHandleForReading)
            let appStream = byteStream(appToPeer.fileHandleForReading)
            await appTransport.start(reading: peerStream)
            await peerTransport.start(reading: appStream)

            await core.injectTransport(appTransport)
            return core
        }

        /// Convenience overload: build a manifest with custom capabilities (Task-17 tests).
        func makeCore(manifestID: String, capabilities: PluginManifest.Capabilities) async throws -> SidecarPluginCore {
            let manifest = PluginManifest(
                schemaVersion: 1,
                id: manifestID,
                displayName: manifestID,
                shortName: manifestID,
                version: "1.0.0",
                processNames: [],
                ui: PluginManifest.UI(icon: nil, color: nil),
                runtime: .sidecar,
                sidecar: PluginManifest.Sidecar(executable: "/nonexistent/sidecar"),
                capabilities: capabilities
            )
            return try await makeCore(manifest: manifest)
        }

        /// A stub `PluginEnv` with minimal data.
        var env: PluginEnv {
            PluginEnv(
                pluginRoot: URL(fileURLWithPath: "/tmp"),
                stateDir: URL(fileURLWithPath: "/tmp"),
                appVersion: "1.0.0",
                settings: Data("{}".utf8),
                marketplaceSource: URL(fileURLWithPath: "/tmp")
            )
        }

        private func byteStream(_ handle: FileHandle) -> AsyncStream<Data> {
            AsyncStream { continuation in
                handle.readabilityHandler = { h in
                    let d = h.availableData
                    if d.isEmpty {
                        continuation.finish()
                    } else {
                        continuation.yield(d)
                    }
                }
                continuation.onTermination = { _ in handle.readabilityHandler = nil }
            }
        }
    }

    /// Delegate for the peer transport — routes inbound requests through the scripted handler.
    final private class PeerDelegate: SidecarTransportDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var _handler: ((String, JSONValue?) async -> Result<JSONValue, RPCError>)?

        func setHandler(_ h: @escaping @Sendable (String, JSONValue?) async -> Result<JSONValue, RPCError>) {
            lock.withLock { _handler = h }
        }

        func handleNotification(_: String, _: JSONValue?) async { }

        func handleInboundRequest(_ method: String, _ params: JSONValue?) async -> Result<JSONValue, RPCError> {
            let h = lock.withLock { _handler }
            if let h {
                return await h(method, params)
            }
            return .success(.object([:]))
        }
    }

    // MARK: - Tests

    @Suite("SidecarPluginCore marshalling")
    struct SidecarPluginCoreTests {
        @Test("Sidecar text and key notifications keep the original response scope across RPC awaits")
        func responseContext() async throws {
            let mock = MockSidecarProcess()
            let (started, signalStarted) = AsyncStream<Void>.makeStream()
            let (resume, signalResume) = AsyncStream<Void>.makeStream()
            defer {
                signalStarted.finish()
                signalResume.finish()
            }
            await mock.onRequest { method, _ in
                guard method == SidecarRPC.deliverResponse else { return .success(.object([:])) }
                signalStarted.yield()
                for await _ in resume {
                    break
                }
                do {
                    try await mock.pushNotification(HostRPC.sendText, .object(["sessionID": .string("%7"), "text": .string("feedback")]))
                    try await mock.pushNotification(HostRPC.sendKeys, .object(["sessionID": .string("%7"), "keys": JSONValue(encoding: [PluginTmuxKey.enter])]))
                } catch { Issue.record("Sidecar notification failed: \(error)") }
                return .success(.object([:]))
            }
            let core = try await mock.makeCore(manifestID: "echo")
            let host = MockPluginHost()
            try await core.initialize(mock.env, host: host)
            let pane = PaneState(paneId: "%7", workspaceIdentity: .init(serverID: "100:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()))
            let context = try PluginResponseContext(pluginID: "echo", pane: pane, requestID: nil)
            let pending = Task {
                await PluginResponseContext.$current.withValue(context) {
                    await core.deliverResponse(sessionID: "%7", requestID: "original", .prompt(text: "feedback"))
                }
            }
            for await _ in started {
                break
            }
            // A second call must not replace the first call's notification scope.
            await core.deliverResponse(sessionID: "%7", requestID: "replacement", .prompt(text: "wrong"))
            signalResume.finish()
            await pending.value
            let contexts = await host.responseContexts
            #expect(contexts.count == 2)
            #expect(contexts.allSatisfy { $0?.workspaceIdentity == context.workspaceIdentity })
            #expect(await host.sentText.first?.text == "feedback")
            #expect(await host.sentKeys.first?.keys == [.enter])
            await core.shutdown()
        }

        @Test("Cancelling deliverResponse caller retains approval context so late keys cannot approve a newer request")
        func cancelledCallerKeepsApprovalContextForLateKeysAndText() async throws {
            let mock = MockSidecarProcess()
            let (started, signalStarted) = AsyncStream<Void>.makeStream()
            let (resume, signalResume) = AsyncStream<Void>.makeStream()
            defer {
                signalStarted.finish()
                signalResume.finish()
            }
            await mock.onRequest { method, _ in
                guard method == SidecarRPC.deliverResponse else { return .success(.object([:])) }
                signalStarted.yield()
                for await _ in resume {
                    break
                }
                do {
                    try await mock.pushNotification(HostRPC.sendKeys, .object(["sessionID": .string("%7"), "keys": JSONValue(encoding: [PluginTmuxKey.enter])]))
                    try await mock.pushNotification(HostRPC.sendText, .object(["sessionID": .string("%7"), "text": .string("y")]))
                } catch { Issue.record("Sidecar notification failed: \(error)") }
                return .success(.object([:]))
            }
            let core = try await mock.makeCore(manifestID: "echo")
            let host = MockPluginHost()
            try await core.initialize(mock.env, host: host)

            let workspace = WorkspacePaneIdentity(serverID: "100:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let paneA = PaneState(
                paneId: "%7",
                agentSession: .init(
                    paneId: "%7",
                    pluginID: "echo",
                    state: .awaitingPermission(.init(title: "Run A", description: "cmd A"), requestID: "req-A"),
                    processRuntimeID: "rt-1"
                ),
                workspaceIdentity: workspace
            )
            let paneB = PaneState(
                paneId: "%7",
                agentSession: .init(
                    paneId: "%7",
                    pluginID: "echo",
                    state: .awaitingPermission(.init(title: "Run B", description: "cmd B"), requestID: "req-B"),
                    processRuntimeID: "rt-1"
                ),
                workspaceIdentity: workspace
            )
            let contextA = try PluginResponseContext(pluginID: "echo", pane: paneA, requestID: "req-A")

            let pending = Task {
                await PluginResponseContext.$current.withValue(contextA) {
                    await core.deliverResponse(sessionID: "%7", requestID: "req-A", .permission(decision: .allow, appliedSuggestionID: nil))
                }
            }
            for await _ in started {
                break
            }

            // Simulate Viewer disconnect cancelling the awaiting UI task while sidecar still owns req-A.
            pending.cancel()
            try await Task.sleep(for: .milliseconds(30))

            // Same pane must remain locked out until the ordered stream finishes req-A.
            await core.deliverResponse(sessionID: "%7", requestID: "req-B", .permission(decision: .deny, appliedSuggestionID: nil))

            signalResume.finish()
            await pending.value

            let capturedContexts = await host.responseContexts
            #expect(capturedContexts.count == 2)
            for captured in capturedContexts {
                let context = try #require(captured)
                #expect(context.requestID == "req-A")
                #expect(throws: Error.self) {
                    _ = try context.validate(pluginID: "echo", paneID: "%7", pane: paneB)
                }
            }
            await core.shutdown()
        }

        @Test("Maintenance install RPC cancels promptly on task cancellation")
        func installCancelsPromptlyOnTaskCancellation() async throws {
            let mock = MockSidecarProcess()
            let (started, signalStarted) = AsyncStream<Void>.makeStream()
            let (resume, signalResume) = AsyncStream<Void>.makeStream()
            defer {
                signalStarted.finish()
                signalResume.finish()
            }
            await mock.onRequest { method, _ in
                guard method == SidecarRPC.install else { return .success(.object([:])) }
                signalStarted.yield()
                for await _ in resume {
                    break
                }
                return .success(.object(["status": .string("alreadyInstalled")]))
            }
            let core = try await mock.makeCore(manifestID: "echo")
            let host = MockPluginHost()
            try await core.initialize(mock.env, host: host)

            let installTask = Task {
                try await core.install(configRoot: "/tmp/cfg")
            }
            for await _ in started {
                break
            }
            let startTime = ContinuousClock.now
            installTask.cancel()
            do {
                _ = try await installTask.value
                Issue.record("Expected install RPC to cancel")
            } catch is CancellationError { }
            #expect(startTime.duration(to: .now) < .seconds(5))
            await core.shutdown()
        }

        @Test("A timed-out response retires the stream before late input or another reply")
        func timedOutResponse() async throws {
            let mock = MockSidecarProcess()
            let (resume, signalResume) = AsyncStream<Void>.makeStream()
            let (sent, signalSent) = AsyncStream<Void>.makeStream()
            defer {
                signalResume.finish()
                signalSent.finish()
            }
            await mock.onRequest { method, _ in
                guard method == SidecarRPC.deliverResponse else { return .success(.object([:])) }
                for await _ in resume {
                    break
                }
                do {
                    try await mock.pushNotification(HostRPC.sendText, .object(["sessionID": .string("%7"), "text": .string("late reply")]))
                } catch { Issue.record("Sidecar notification failed: \(error)") }
                signalSent.yield()
                return .success(.object([:]))
            }
            let core = try await mock.makeCore(manifestID: "echo")
            let host = MockPluginHost()
            try await core.initialize(mock.env, host: host)
            // Exercise the production RPC deadline rather than a simulated error.
            await core.deliverResponse(sessionID: "%7", requestID: "expired", .prompt(text: "old"))
            signalResume.finish()
            for await _ in sent {
                break
            }
            await core.deliverResponse(sessionID: "%7", requestID: "new", .prompt(text: "new"))
            try await Task.sleep(for: .milliseconds(100))
            #expect(await host.sentText.isEmpty)
            #expect(await host.sentKeys.isEmpty)
            await core.shutdown()
        }

        @Test("handleIngress marshals translate_event and decodes the returned PluginEvent")
        func translateEvent() async throws {
            let mock = MockSidecarProcess()
            // Scripted: answer initialize with empty ok, translate_event with a PluginEvent.
            await mock.onRequest { method, _ in
                if method == SidecarRPC.initialize {
                    return .success(.object([:]))
                }
                #expect(method == SidecarRPC.translateEvent)
                let event = PluginEvent(
                    pluginID: "opencode",
                    sessionID: "s1",
                    state: .doneWorking(summary: nil),
                    tmuxPane: "%4"
                )
                return .success((try? JSONValue(encoding: event)) ?? .object([:]))
            }
            let core = try await mock.makeCore(manifestID: "opencode")
            let host = MockPluginHost()
            try await core.initialize(mock.env, host: host)
            let frame = IngressFrame(
                pluginID: "opencode",
                context: ["TMUX_PANE": "%4"],
                payload: Data("{}".utf8)
            )
            let event = await core.handleIngress(frame)
            #expect(event?.pluginID == "opencode")
            #expect(event?.state?.needsAttention == true)
            #expect(event?.tmuxPane == "%4")
        }

        @Test("handleIngress decodes a hand-built PluginEvent JSON only when appActions is present")
        func translateEventRawJSONRequiresAppActions() async throws {
            /// A non-Swift sidecar (e.g. the opencode Python sidecar) hand-builds
            /// the PluginEvent JSON rather than encoding a Swift struct. PluginEvent
            /// .appActions is NON-optional, so the host's synthesized decode requires
            /// the key — omitting it makes the whole event silently drop (the bug
            /// that left opencode panes showing a terminal icon while working).
            func handle(_ rawJSON: String) async throws -> PluginEvent? {
                let mock = MockSidecarProcess()
                await mock.onRequest { method, _ in
                    if method == SidecarRPC.initialize {
                        return .success(.object([:]))
                    }
                    let value = (try? JSONDecoder().decode(JSONValue.self, from: Data(rawJSON.utf8))) ?? .null
                    return .success(value)
                }
                let core = try await mock.makeCore(manifestID: "opencode")
                try await core.initialize(mock.env, host: MockPluginHost())
                let frame = IngressFrame(pluginID: "opencode", context: ["TMUX_PANE": "%4"], payload: Data("{}".utf8))
                return await core.handleIngress(frame)
            }

            let withAppActions = try await handle(
                #"{"pluginID":"opencode","sessionID":"s1","state":{"working":{}},"notification":null,"appActions":[],"tmuxPane":"%4","projectPath":"/p"}"#
            )
            #expect(withAppActions?.state == .working)
            #expect(withAppActions?.tmuxPane == "%4")

            // Same payload minus appActions → decode fails → event dropped.
            let withoutAppActions = try await handle(
                #"{"pluginID":"opencode","sessionID":"s1","state":{"working":{}},"tmuxPane":"%4","projectPath":"/p"}"#
            )
            #expect(withoutAppActions == nil)
        }

        @Test("a hand-built sessionEnded appAction decodes from translate_event JSON")
        func translateEventSessionEndedAppAction() async throws {
            // The opencode sidecar signals an opencode quit by returning a
            // state-less PluginEvent whose appActions carries a sessionEnded keyed
            // by the PANE id (the host's endAgentSession key). Lock the exact wire
            // shape so the exit path can't silently regress.
            let mock = MockSidecarProcess()
            let rawJSON =
                #"{"pluginID":"opencode","sessionID":"%4","state":null,"notification":null,"appActions":[{"sessionEnded":{"sessionID":"%4","closePaneEligible":false}}],"tmuxPane":"%4","projectPath":null}"#
            await mock.onRequest { method, _ in
                if method == SidecarRPC.initialize {
                    return .success(.object([:]))
                }
                let value = (try? JSONDecoder().decode(JSONValue.self, from: Data(rawJSON.utf8))) ?? .null
                return .success(value)
            }
            let core = try await mock.makeCore(manifestID: "opencode")
            try await core.initialize(mock.env, host: MockPluginHost())
            let frame = IngressFrame(pluginID: "opencode", context: ["TMUX_PANE": "%4"], payload: Data("{}".utf8))
            let event = await core.handleIngress(frame)
            #expect(event?.state == nil)
            #expect(event?.appActions == [.sessionEnded(sessionID: "%4", closePaneEligible: false)])
        }

        @Test("an inbound set_projects notification reaches host.setProjects")
        func inboundSetProjects() async throws {
            let mock = MockSidecarProcess()
            let core = try await mock.makeCore(manifestID: "opencode")
            let host = MockPluginHost()
            try await core.initialize(mock.env, host: host)
            // The sidecar pushes set_projects autonomously.
            let projects = [AgentProject(name: "Demo", path: "/demo", pluginID: "opencode")]
            let params = try JSONValue(encoding: ["projects": projects])
            try await mock.pushNotification(HostRPC.setProjects, params)
            try await Task.sleep(for: .milliseconds(200))
            #expect(await host.projectsCalls.first?.first?.name == "Demo")
        }

        @Test("an inbound agent_panes request is answered from host.agentPanes()")
        func inboundAgentPanes() async throws {
            let mock = MockSidecarProcess()
            let core = try await mock.makeCore(manifestID: "opencode")
            let host = PanesHost(panes: ["%7", "%8"])
            try await core.initialize(mock.env, host: host)
            let answer = try await mock.request(HostRPC.agentPanes, nil)
            #expect(answer == .array([.string("%7"), .string("%8")]))
        }

        @Test("applySettings preserves method_not_found compatibility and surfaces unavailable sidecar failures")
        func applySettingsMethodNotFoundAndUnavailableBehavior() async throws {
            let mock = MockSidecarProcess()
            await mock.onRequest { method, _ in
                if method == SidecarRPC.applySettings {
                    return .failure(.methodNotFound(method))
                }
                return .success(.object([:]))
            }
            let core = try await mock.makeCore(manifestID: "legacy")
            try await core.initialize(mock.env, host: MockPluginHost())

            let compat = await core.applySettings(Data(#"{"command_path":"/custom/legacy"}"#.utf8))
            guard case .applied = compat else {
                Issue.record("Expected method_not_found to preserve .applied compatibility, got \(compat)")
                return
            }

            await core.shutdown()
            let unavailable = await core.applySettings(Data(#"{"command_path":"/custom/after-shutdown"}"#.utf8))
            guard case .error = unavailable else {
                Issue.record("Expected applySettings after shutdown to fail instead of claiming .applied")
                return
            }
        }
    }
#endif
