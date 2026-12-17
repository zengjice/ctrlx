#if os(macOS)
    import CtrlxCommon
    import CtrlxEncryption
    import CtrlxNetworking
    import Dependencies
    import DependenciesTestSupport
    import Foundation
    import Testing
    import Vapor
    @testable import CtrlxServerFeature

    @Suite("Host terminal input ordering", .timeLimit(.minutes(1)), .dependency(SecretsService.inMemory()), .dependency(RelayCredentials.inMemory()))
    @MainActor
    struct HostTerminalCommandOrderingTests {
        @Test(arguments: [false, true])
        func questionsWaitForEarlierInput(supportsTransport: Bool) async throws {
            try await withConnection(supportsTransport: supportsTransport, dedicated: true) { relay, trace, _ in
                try await relay.sendCommand(.init(paneId: "%7", command: SendRawInput(data: Data("first".utf8)).commandType))
                try await wait { await trace.events == ["input-start:first"] }
                let question = CommandMessage(paneId: "%7", command: ExpandCodexQuestions(expectedCount: 1).commandType)
                try await relay.sendCommand(question)
                try await relay.sendCommand(.init(paneId: "%7", command: SendRawInput(data: Data("last".utf8)).commandType))
                try await Task.sleep(for: .milliseconds(100))
                #expect(await trace.events == ["input-start:first"])
                await trace.release()
                try await wait { await trace.events.last == "input-written:last" }
                #expect(await trace.events == [
                    "input-start:first", "input-written:first", "questions-inspected", "question-opener", "input-start:last", "input-written:last",
                ])
                try await wait {
                    relay.messages.contains {
                        guard case let .commandResponse(response) = $0, response.commandId == question.id else { return false }
                        #expect(response.success && response.codexQuestionsHandled == true)
                        return true
                    }
                }
            }
        }

        @Test("An edit received behind a scroll cannot reach a new reader", arguments: [false, true])
        func inputBehindScrollDuringExit(dedicated: Bool) async throws {
            try await withConnection(supportsTransport: true, dedicated: dedicated) { relay, trace, gate in
                let scroll = SendRawInput(data: Data("\u{1b}[<64;1;1M".utf8))
                let keys = SendKeystroke([.text("old input"), .enter], acknowledgeCompletion: true)
                let edit = CommandMessage(paneId: "%7", command: keys.commandType)
                try await gate.restart(paneID: "%7", inputClaim: nil) { @MainActor claim in
                    try gate.perform(claim, beginsAgentExit: true) { }
                    try await relay.sendCommand(.init(paneId: "%7", command: scroll.commandType))
                    try await wait { await trace.events.count == 1 }
                    try gate.validate(claim)
                    try await relay.sendCommand(edit)
                    // A later UI message proves Host receipt while the input FIFO is blocked.
                    try await relay.sendCommand(.init(paneId: "%7", command: .selectTmuxPane))
                    try await wait { await trace.events.last == "marker" }
                    if dedicated {
                        #expect(throws: AgentWorkflowError.self) { try gate.validate(claim) }
                    }
                }
                await trace.release()
                try await relay.sendCommand(.init(paneId: "%7", command: SendRawInput(data: Data("last".utf8)).commandType))
                try await wait { await trace.events.last == "input-written:last" }
                try await wait {
                    relay.messages.contains {
                        guard case let .commandResponse(response) = $0, response.commandId == edit.id else { return false }
                        #expect(!response.success)
                        #expect(response.error == AgentWorkflowInputGate.rejectedInput.localizedDescription)
                        return true
                    }
                }
                #expect(await !trace.events.contains("old-input-written"))
            }
        }

        @Test("A file drop during exit is rejected before a busy UI worker can delay it")
        func dropBehindUICommandDuringExit() async throws {
            try await withConnection(supportsTransport: true, dedicated: true) { relay, trace, gate in
                try await relay.sendCommand(.init(paneId: "%hold", command: .selectTmuxPane))
                try await wait { await trace.events.first == "input-start:first" }
                let drop = SendDroppedFiles(files: [.init(name: "test.png", data: Data([1]))])
                let old = CommandMessage(paneId: "%7", command: drop.commandType)
                try await gate.restart(paneID: "%7", inputClaim: nil) { @MainActor claim in
                    try gate.perform(claim, beginsAgentExit: true) { }
                    try await relay.sendCommand(old)
                    try await wait {
                        relay.messages.contains {
                            guard case let .commandResponse(reply) = $0, reply.commandId == old.id else { return false }
                            return !reply.success && reply.error == AgentWorkflowInputGate.rejectedInput.localizedDescription
                        }
                    }
                    #expect(throws: AgentWorkflowError.self) { try gate.validate(claim) }
                }
                await trace.release()
                try await relay.sendCommand(.init(paneId: "%7", command: drop.commandType))
                try await wait { await trace.events.last == "drop" }
                #expect(await trace.events == ["input-start:first", "input-written:first", "marker", "drop"])
            }
        }

        private func withConnection(
            supportsTransport: Bool, dedicated: Bool,
            _ exercise: @MainActor (RelayStreamTestPeer, InputTrace, AgentWorkflowInputGate) async throws -> Void
        ) async throws {
            let trace = InputTrace()
            let gate = AgentWorkflowInputGate()
            try await withDependencies {
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    if arguments.contains("capture-pane") {
                        await trace.record("questions-inspected")
                        let screen = "codex\t2\t5\t0\noutput\n• Queued follow-up inputs\n? 1 question\nshift← to answer\n\n› Ask Codex to do anything"
                        return ProcessResult(exitCode: 0, stdout: Data(screen.utf8), stderr: Data())
                    }
                    if arguments.contains("S-Left") {
                        await trace.record("question-opener")
                        return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                    if arguments.contains("send-keys") {
                        await trace.record("old-input-written")
                        return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                    throw CocoaError(.fileReadUnknown)
                }
            } operation: {
                let app = try await Application.make(.testing)
                let relay = RelayStreamTestPeer(supportsTransport: supportsTransport)
                let (incoming, continuation) = AsyncStream<(WebSocket, Data)>.makeStream()
                app.webSocket("api", "ws") { _, socket in
                    socket.onBinary { socket, buffer in continuation.yield((socket, Data(buffer.readableBytesView))) }
                }
                let receiver = Task {
                    for await (socket, data) in incoming {
                        do { try await relay.receive(data, from: socket) }
                        catch { Issue.record(error) }
                    }
                }
                defer {
                    continuation.finish()
                    receiver.cancel()
                    relay.cancelAcknowledgements()
                }
                let crypto = E2EEService(keyPair: .generateNew())
                let host = ConnectedViewer(pairedViewer: .init(
                    id: "question-order-pair", deviceName: "Viewer",
                    partnerPublicKey: relay.crypto.publicKey.base64EncodedString(), partnerPublicKeyId: relay.crypto.keyId
                ), e2eeService: crypto)
                let tmux = TmuxService(tmuxPath: "/must/not/run")
                tmux.workflowInputGate = gate
                let controls = TmuxControlClientManager(tmuxPath: "/must/not/run")
                let panes = PaneStreamManager(tmuxService: tmux, controlClientManager: controls)
                let connections = HostTerminalConnections()
                let streams = TerminalStreamService(streamSender: connections, paneStreamManager: panes)
                let executor = TmuxCommandExecutor(tmuxService: tmux) { _, data, _ in await trace.input(data) }
                if dedicated {
                    host.configureTerminalRuntime(streams, executor: executor, connections: connections)
                }
                // Exercise the real UI fallback too: before the fix it invokes
                // this same executor while the first input is suspended.
                host.onCommand = { command in
                    if case .sendDroppedFiles = command.command {
                        #expect(AgentWorkflowInputGate.receivedAt != nil)
                        await trace.record("drop")
                        return .success(for: command.id)
                    }
                    if case .selectTmuxPane = command.command {
                        if command.paneId == "%hold" {
                            _ = await trace.input(Data("first".utf8))
                        }
                        await trace.record("marker")
                        return .success(for: command.id)
                    }
                    return await executor.execute(command)
                }
                do {
                    try await app.asyncBoot()
                    try await app.server.start(address: .hostname("127.0.0.1", port: 0))
                    let port = try #require(app.http.server.shared.localAddress?.port)
                    try await host.connect(
                        serverURL: #require(URL(string: "ws://127.0.0.1:\(port)")), deviceId: "host", deviceName: "Host", username: "fixture",
                        publicKey: crypto.publicKey.base64EncodedString(), publicKeyId: crypto.keyId
                    )
                    try await wait { host.isViewerConnected }
                    try await exercise(relay, trace, gate)
                } catch {
                    await trace.release()
                    await host.disconnect()
                    await app.server.shutdown()
                    try await app.asyncShutdown()
                    throw error
                }
                await host.disconnect()
                await app.server.shutdown()
                try await app.asyncShutdown()
            }
        }

        private func wait(_ condition: () async -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while await !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(await condition())
        }
    }

    private actor InputTrace {
        private(set) var events: [String] = []
        private var continuation: CheckedContinuation<Void, Never>?
        func input(_ data: Data) async -> Bool {
            let value = String(decoding: data, as: UTF8.self)
            events.append("input-start:\(value)")
            if value == "first" || value == "\u{1b}[<64;1;1M" {
                await withCheckedContinuation { continuation = $0 }
            }
            events.append("input-written:\(value)")
            return true
        }

        func record(_ event: String) {
            events.append(event)
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }
    }
#endif
