#if os(macOS)
    import CtrlxCommon
    import CtrlxEncryption
    import CtrlxNetworking
    import DependenciesTestSupport
    import Foundation
    import Testing
    import Vapor
    @testable import CtrlxServerFeature

    @Suite(
        "Terminal streams over Relay",
        .timeLimit(.minutes(1)),
        .dependency(SecretsService.inMemory()),
        .dependency(RelayCredentials.inMemory())
    )
    @MainActor
    struct TerminalStreamPipelineTests {
        @Test(arguments: [false, true])
        func tabSwitchSnapshotsPipelineBeforeResize(supportsTransport: Bool) async throws {
            let app = try await Application.make(.testing)
            let relay = RelayStreamTestPeer(supportsTransport: supportsTransport, acknowledgementDelay: nil)
            let (incoming, continuation) = AsyncStream<(WebSocket, Data)>.makeStream()
            app.webSocket("api", "ws", maxFrameSize: .init(integerLiteral: RelayPayloadLimits.maxWebSocketFrameBytes)) { _, socket in
                socket.onBinary { socket, buffer in
                    continuation.yield((socket, Data(buffer.readableBytesView)))
                }
            }
            let receiver = Task {
                for await (socket, data) in incoming {
                    do { try await relay.receive(data, from: socket) }
                    catch { Issue.record(error) }
                }
            }
            let crypto = E2EEService(keyPair: .generateNew())
            let host = ConnectedViewer(
                pairedViewer: .init(id: "terminal-pair", deviceName: "Viewer", partnerPublicKey: relay.crypto.publicKey.base64EncodedString(), partnerPublicKeyId: relay.crypto.keyId),
                e2eeService: crypto
            )
            let sender = ConnectedTerminalStreamSender(host: host)
            let stream = TerminalStreamService(streamSender: sender)
            // Six distinguishable, compressible history chunks, each smaller on
            // the wire than a transport fragment. No live tmux pane is touched.
            let chunks = (0..<6).map { Data(repeating: UInt8(65 + $0), count: $0 == 5 ? 10 : 64 * 1_024) }
            let history = chunks.reduce(into: Data()) { $0.append($1) }
            let live = Data("live output after bootstrap\r\n".utf8)
            var commands: [CommandMessage] = []
            for index in 0..<5 {
                let lease = UUID()
                commands.append(.init(paneId: "%\(index)", command: .startTerminalStream(.init(leaseId: lease))))
                commands.append(.init(paneId: "%\(index)", command: .stopTerminalStream(.init(leaseId: lease))))
            }
            commands.append(.init(paneId: "%4", command: .resizeTmuxPane(.init(width: 120, height: 40, userInitiated: true))))
            let responseIDs = commands.filter { $0.command.requiresResponse }.map(\.id)
            var executed: [UUID] = []
            host.onCommand = { command in
                executed.append(command.id)
                if case let .startTerminalStream(start) = command.command {
                    let leases = start.leaseId.map { [host.id: $0] } ?? [:]
                    await stream.sendSnapshot(
                        kind: .initial, paneId: command.paneId, width: 80, height: 24,
                        content: history, scrollbackLineLimit: 20_000,
                        recipients: [host.id], leaseIDs: leases
                    )
                    await sender.sendTerminalStream(.dataChunk(paneId: command.paneId, data: live), to: [host.id], leaseIDs: leases)
                }
                return .success(for: command.id, paneId: command.paneId)
            }
            defer {
                host.onCommand = nil
                continuation.finish()
                receiver.cancel()
                relay.cancelAcknowledgements()
            }
            do {
                try await app.asyncBoot()
                try await app.server.start(address: .hostname("127.0.0.1", port: 0))
                let port = try #require(app.http.server.shared.localAddress?.port)
                try await host.connect(
                    serverURL: #require(URL(string: "ws://127.0.0.1:\(port)")),
                    deviceId: "host", deviceName: "Host", username: "fixture",
                    publicKey: crypto.publicKey.base64EncodedString(), publicKeyId: crypto.keyId
                )
                try await wait { host.state.isConnected && host.isViewerConnected && relay.helloExchanged }
                for command in commands {
                    try await relay.sendCommand(command)
                }
                if supportsTransport {
                    // Holding every ACK must allow four writes, then apply backpressure.
                    // Waiting after each terminal message stalls at one instead.
                    try await wait { relay.binaryFrames >= 4 }
                    try await Task.sleep(for: .milliseconds(100))
                    #expect(relay.binaryFrames == 4)
                    #expect(relay.pendingAcknowledgements == 4)
                    #expect(relay.messages.count == 4)
                    #expect(executed == [commands[0].id])
                    try relay.releaseAcknowledgements(after: .milliseconds(100))
                }
                try await wait {
                    relay.messages.filter {
                        if case .commandResponse = $0 {
                            true
                        } else {
                            false
                        }
                    }.count == responseIDs.count
                        && relay.pendingAcknowledgements == 0 && executed.count == commands.count
                }
                #expect(Set(executed) == Set(commands.map(\.id)))
                #expect(executed.filter { responseIDs.contains($0) } == responseIDs)
                #expect(relay.maximumPendingAcknowledgements == (supportsTransport ? 4 : 0))

                var messageIndex = 0
                for command in commands where command.command.requiresResponse {
                    if case let .startTerminalStream(start) = command.command {
                        let expected: [TerminalStreamMessage.StreamUpdateType] = [
                            .initialState(.init(width: 80, height: 24, content: Data(), scrollbackLineLimit: 20_000, contentByteCount: history.count)),
                        ] + (chunks + [live]).map { .dataChunk(.init(data: $0)) }
                        for update in expected {
                            try #require(messageIndex < relay.messages.count)
                            guard case let .terminalStream(message) = relay.messages[messageIndex] else {
                                throw UnexpectedStreamMessage()
                            }
                            #expect(message.paneId == command.paneId)
                            #expect(message.leaseId == start.leaseId)
                            #expect(message.updateType == update)
                            messageIndex += 1
                        }
                    }
                    try #require(messageIndex < relay.messages.count)
                    guard case let .commandResponse(response) = relay.messages[messageIndex] else {
                        throw UnexpectedStreamMessage()
                    }
                    #expect(response.commandId == command.id)
                    #expect(response.success)
                    messageIndex += 1
                }
                #expect(messageIndex == relay.messages.count)
                await host.disconnect()
                await app.server.shutdown()
                try await app.asyncShutdown()
            } catch {
                await host.disconnect()
                await app.server.shutdown()
                try await app.asyncShutdown()
                throw error
            }
        }

        private func wait(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(8)
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(condition())
        }
    }

    private struct UnexpectedStreamMessage: Error { }

    @MainActor
    final private class ConnectedTerminalStreamSender: TerminalStreamSending {
        let host: ConnectedViewer
        init(host: ConnectedViewer) {
            self.host = host
        }

        func sendTerminalStream(_ message: TerminalStreamMessage, to viewerIds: Set<String>, leaseIDs: [String: UUID]) async {
            #expect(viewerIds == [host.id])
            await host.sendTerminalStream(message.withLeaseId(leaseIDs[host.id]))
        }
    }
#endif
