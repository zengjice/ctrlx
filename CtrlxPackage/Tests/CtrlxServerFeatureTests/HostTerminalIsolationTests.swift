#if os(macOS)
    import CtrlxCommon
    import CtrlxEncryption
    import CtrlxNetworking
    import Darwin
    import Dependencies
    import DependenciesTestSupport
    import Foundation
    import Testing
    import Vapor
    import XCTest
    @testable import CtrlxServerFeature

    @Suite("Host terminal without AppKit progress", .timeLimit(.minutes(1)), .dependency(SecretsService.inMemory()), .dependency(RelayCredentials.inMemory()), .dependency(\.continuousClock, ContinuousClock()))
    @MainActor
    struct HostTerminalIsolationTests {
        @Test(arguments: [false, true])
        func inputSubscriptionAndFitWhileHostMainActorIsBlocked(supportsTransport: Bool) async throws {
            let directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("cx-ti-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let socket = directory.appendingPathComponent("tmux.sock").path
            let runner = ProcessRunner.liveValue
            let tmux = "/opt/homebrew/bin/tmux"
            let created = try await runner.run(tmux, ["-S", socket, "-f", "/dev/null", "new-session", "-d", "-s", "fixture", "-x", "80", "-y", "24", "-P", "-F", "#{pane_id}", "/bin/cat"], ["SHELL": "/bin/sh", "TMUX": "", "TMUX_PANE": ""], 5)
            try #require(created.isSuccess)
            let pane = created.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            let app = try await Application.make(.testing)
            let relay = RelayStreamTestPeer(supportsTransport: supportsTransport)
            let (incoming, continuation) = AsyncStream<(WebSocket, Data)>.makeStream()
            app.webSocket("api", "ws", maxFrameSize: .init(integerLiteral: RelayPayloadLimits.maxWebSocketFrameBytes)) { _, socket in
                socket.onBinary { socket, buffer in continuation.yield((socket, Data(buffer.readableBytesView))) }
            }
            let receiver = Task {
                for await (socket, data) in incoming {
                    do { try await relay.receive(data, from: socket) }
                    catch { Issue.record(error) }
                }
            }
            defer { continuation.finish()
                receiver.cancel()
                relay.cancelAcknowledgements()
            }
            var child: Task<ProcessResult, Error>?
            do {
                try await app.asyncBoot()
                try await app.server.start(address: .hostname("127.0.0.1", port: 0))
                let port = try #require(app.http.server.shared.localAddress?.port)
                let config: [String: String] = [
                    "url": "ws://127.0.0.1:\(port)", "publicKey": relay.crypto.publicKey.base64EncodedString(),
                    "keyID": relay.crypto.keyId, "socket": socket, "pane": pane,
                ]
                try JSONEncoder().encode(config).write(to: directory.appendingPathComponent("config.json"))
                let bundle = Bundle(for: HostTerminalBlockedUIFixture.self).bundleURL.path
                child = Task {
                    try await runner.run(
                        "/usr/bin/xcrun",
                        ["xctest", "-XCTest", "CtrlxServerFeatureTests.HostTerminalBlockedUIFixture/testBlockedMainActor", bundle],
                        ["CTRLX_TERMINAL_ISOLATION_DIRECTORY": directory.path],
                        30
                    )
                }
                try await wait(timeout: .seconds(15)) { FileManager.default.fileExists(atPath: directory.appendingPathComponent("blocked").path) }
                let started = ContinuousClock.now
                let lease = UUID()
                let start = CommandMessage(paneId: pane, command: .startTerminalStream(.init(leaseId: lease)))
                try await relay.sendCommand(start)
                try await wait { hasResponse(start.id, in: relay) }
                try await relay.sendCommand(.init(paneId: pane, command: .sendRawInput(.init(data: Data("INPUT_WHILE_UI_BLOCKED\r".utf8)))))
                try await wait {
                    relay.messages.contains {
                        guard case let .terminalStream(message) = $0, case let .dataChunk(chunk) = message.updateType else { return false }
                        return String(decoding: chunk.data ?? Data(), as: UTF8.self).contains("INPUT_WHILE_UI_BLOCKED")
                    }
                }
                let fit = CommandMessage(paneId: pane, command: .resizeTmuxPane(.init(width: 100, height: 30, userInitiated: true)))
                try await relay.sendCommand(fit)
                try await wait { hasResponse(fit.id, in: relay) }
                let selectPane = CommandMessage(paneId: pane, command: .selectTmuxPane)
                try await relay.sendCommand(selectPane)
                try await wait { hasResponse(selectPane.id, in: relay) }
                let windowID = try await runner.run(tmux, ["-S", socket, "display-message", "-p", "-t", pane, "#{window_id}"], nil, 5).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                let selectWindow = CommandMessage(paneId: windowID, command: .selectTmuxWindow)
                try await relay.sendCommand(selectWindow)
                try await wait { hasResponse(selectWindow.id, in: relay) }
                #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("unblocked").path))
                print("Host terminal completed during 8s UI stall; transportV2=\(supportsTransport), elapsed=\(started.duration(to: .now))")
                let dimensions = try await runner.run(tmux, ["-S", socket, "display-message", "-p", "-t", pane, "#{window_width}x#{window_height}"], nil, 5)
                #expect(dimensions.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) == "100x30")
                for index in 0..<8 {
                    try await Task.sleep(for: .milliseconds(500))
                    let marker = "LIVE_DURING_STALL_\(index)"
                    try await relay.sendCommand(.init(paneId: pane, command: .sendRawInput(.init(data: Data((marker + "\r").utf8)))))
                    try await wait {
                        let bytes = relay.messages.reduce(into: Data()) { output, message in
                            if case let .terminalStream(frame) = message, case let .dataChunk(chunk) = frame.updateType {
                                output.append(chunk.data ?? Data())
                            }
                        }
                        return String(decoding: bytes, as: UTF8.self).contains(marker)
                    }
                }
                #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("unblocked").path))
                let result = try await #require(child).value
                #expect(result.isSuccess, "Child fixture failed: \(result.stdoutString) \(result.stderrString)")
            } catch {
                if let child {
                    switch await child.result {
                    case let .success(result): print("Blocked Host fixture: \(result.stdoutString) \(result.stderrString)")
                    case let .failure(error): print("Blocked Host fixture launch failed: \(error)")
                    }
                }
                await app.server.shutdown()
                try await app.asyncShutdown()
                _ = try await runner.run(tmux, ["-S", socket, "kill-server"], nil, 5)
                throw error
            }
            await app.server.shutdown()
            try await app.asyncShutdown()
            _ = try await runner.run(tmux, ["-S", socket, "kill-server"], nil, 5)
        }

        private func hasResponse(_ id: UUID, in relay: RelayStreamTestPeer) -> Bool {
            relay.messages.contains {
                guard case let .commandResponse(response) = $0, response.commandId == id else { return false }
                #expect(response.success, "\(response.error ?? "")")
                return true
            }
        }

        private func wait(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + timeout
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(condition())
        }
    }

    /// Runs only in xctest's private child process. The parent drives a real
    /// encrypted socket and private tmux while this process's MainActor stops.
    final class HostTerminalBlockedUIFixture: XCTestCase {
        @MainActor
        func testBlockedMainActor() async throws {
            guard let path = ProcessInfo.processInfo.environment["CTRLX_TERMINAL_ISOLATION_DIRECTORY"] else { throw XCTSkip("Subprocess fixture") }
            let directory = URL(fileURLWithPath: path)
            let config = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: directory.appendingPathComponent("config.json")))
            try await withDependencies {
                $0[SecretsService.self] = .inMemory()
                $0[RelayCredentials.self] = .inMemory()
                $0[PreferencesService.self] = .inMemory()
                $0[ProcessRunner.self] = .liveValue
                $0.continuousClock = ContinuousClock()
            } operation: {
                let crypto = E2EEService(keyPair: .generateNew())
                let host = try ConnectedViewer(pairedViewer: .init(id: "terminal-pair", deviceName: "Viewer", partnerPublicKey: XCTUnwrap(config["publicKey"]), partnerPublicKeyId: XCTUnwrap(config["keyID"])), e2eeService: crypto, pingIntervalSeconds: 1, pongTimeoutSeconds: 1)
                let socket = try XCTUnwrap(config["socket"])
                let tmux = TmuxService(socketPath: socket)
                let controls = TmuxControlClientManager(socketPath: socket)
                let gate = AgentWorkflowInputGate()
                tmux.workflowInputGate = gate
                controls.workflowInputGate = gate
                let panes = PaneStreamManager(tmuxService: tmux, controlClientManager: controls, fifoDirectory: directory)
                let local = try await panes.subscribeLocal(
                    paneId: XCTUnwrap(config["pane"]),
                    target: XCTUnwrap(config["pane"]),
                    expectedWorkspacePane: nil,
                    onData: { _ in true },
                    onDimensionChange: { _, _ in },
                    onResync: { _ in }
                )
                await panes.activateLocalSubscription(local.subscriptionId)
                let connections = HostTerminalConnections()
                let streams = TerminalStreamService(streamSender: connections, paneStreamManager: panes)
                let executor = TmuxCommandExecutor(tmuxService: tmux, didFit: { await panes.applyFittedDimensions($0) }) { try await panes.sendRawBytesIfConnected(paneId: $0, data: $1, expectedWorkspacePane: $2) }
                host.configureTerminalRuntime(streams, executor: executor, connections: connections)
                host.onViewerConnected = {
                    guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent("blocked").path) else { return }
                    do {
                        try Data().write(to: directory.appendingPathComponent("blocked"))
                        // Only this private process is frozen; the parent owns its timer.
                        usleep(8_000_000)
                        try Data().write(to: directory.appendingPathComponent("unblocked"))
                    } catch { XCTFail("Fixture marker failed: \(error)") }
                }
                try await host.connect(serverURL: XCTUnwrap(try URL(string: XCTUnwrap(config["url"]))), deviceId: "host", deviceName: "Host", username: "fixture", publicKey: crypto.publicKey.base64EncodedString(), publicKeyId: crypto.keyId)
                let deadline = ContinuousClock.now + .seconds(15)
                while !FileManager.default.fileExists(atPath: directory.appendingPathComponent("unblocked").path), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("unblocked").path))
                await host.disconnect()
                await panes.disconnectAll()
                await controls.disconnectAll()
            }
        }
    }
#endif
