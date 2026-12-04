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
        "Browser audio over Relay",
        .timeLimit(.minutes(1)),
        .dependency(SecretsService.inMemory()),
        .dependency(RelayCredentials.inMemory())
    )
    @MainActor
    struct BrowserAudioTransportTests {
        @Test(arguments: [false, true])
        func continuousAudioSurvivesDelayedAcknowledgements(supportsTransport: Bool) async throws {
            let app = try await Application.make(.testing)
            let relay = RelayStreamTestPeer(supportsTransport: supportsTransport)
            let (incoming, continuation) = AsyncStream<(WebSocket, Data)>.makeStream()
            app.webSocket("api", "ws") { _, socket in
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
                pairedViewer: .init(id: "audio-pair", deviceName: "Viewer", partnerPublicKey: relay.crypto.publicKey.base64EncodedString(), partnerPublicKeyId: relay.crypto.keyId),
                e2eeService: crypto
            )
            let lease = BrowserControlLease(id: UUID(), viewerID: host.id, surfaceID: UUID(), expires: .now + .seconds(60))
            let stream = BrowserAudioStream(id: UUID(), lease: lease)
            defer {
                stream.stop()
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
                    deviceId: "host",
                    deviceName: "Host",
                    username: "fixture",
                    publicKey: crypto.publicKey.base64EncodedString(),
                    publicKeyId: crypto.keyId
                )
                try await wait { host.state.isConnected && host.isViewerConnected }
                let tab = UUID()
                let start = ContinuousClock.now
                // Capture keeps producing every 40 ms, independently of the serial sender.
                for sequence in 0..<75 {
                    try await Task.sleep(until: start + .milliseconds(sequence * 40), clock: .continuous)
                    stream.enqueue(.init(
                        tabID: tab,
                        surfaceID: lease.surfaceID,
                        controlID: lease.id,
                        streamID: stream.id,
                        sequence: UInt64(sequence),
                        packets: [Data(repeating: 42, count: 240), Data(repeating: 43, count: 240)]
                    )) { await host.sendBrowserAudio($0) }
                }
                try await wait {
                    relay.sequences.count + stream.droppedFrames / 2_048 == 75 && relay.pendingAcknowledgements == 0
                }
                #expect(stream.droppedFrames == 0)
                #expect(stream.pendingFrames == 0)
                #expect(relay.sequences == Array(UInt64(0)..<75))
                #expect(relay.binaryFrames == (supportsTransport ? 75 : 0))
                if supportsTransport {
                    #expect(relay.maximumPendingAcknowledgements > 1)
                    #expect(relay.maximumPendingAcknowledgements <= 4)
                }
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

#endif
