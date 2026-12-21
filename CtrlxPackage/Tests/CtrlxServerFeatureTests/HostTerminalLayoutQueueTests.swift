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

    @Suite("Host layout replies during Fit refresh", .timeLimit(.minutes(1)), .dependency(SecretsService.inMemory()), .dependency(RelayCredentials.inMemory()))
    @MainActor
    struct HostTerminalLayoutQueueTests {
        enum Completion: CaseIterable, Sendable { case refresh, disconnect, replacePeer, unchanged }

        @Test(arguments: [false, true], Completion.allCases)
        func fitRefreshDoesNotHoldRequests(supportsTransport: Bool, completion: Completion) async throws {
            let refresh = HeldFitRefresh()
            let inputs = InputCount()
            try await withDependencies {
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    if arguments.contains("#{window_id}\t#{window_layout}") {
                        return ProcessResult(exitCode: 0, stdout: Data("@1\t80x24,0,0,1\n".utf8), stderr: Data())
                    }
                    if arguments.contains("list-panes") {
                        let geometry = completion == .unchanged ? "80\t24" : "100\t30"
                        return ProcessResult(exitCode: 0, stdout: Data("1:1\t%1\t\(geometry)\n".utf8), stderr: Data())
                    }
                    throw CocoaError(.fileReadUnknown)
                }
            } operation: {
                let app = try await Application.make(.testing)
                let relay = RelayStreamTestPeer(supportsTransport: supportsTransport, acknowledgementDelay: .zero)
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
                    refresh.releaseAll()
                    continuation.finish()
                    receiver.cancel()
                    relay.cancelAcknowledgements()
                }
                let crypto = E2EEService(keyPair: .generateNew())
                let host = ConnectedViewer(pairedViewer: .init(
                    id: "layout-queue-pair", deviceName: "Viewer",
                    partnerPublicKey: relay.crypto.publicKey.base64EncodedString(), partnerPublicKeyId: relay.crypto.keyId
                ), e2eeService: crypto)
                let tmux = TmuxService(tmuxPath: "/must/not/run")
                let controls = TmuxControlClientManager(tmuxPath: "/must/not/run")
                let panes = PaneStreamManager(tmuxService: tmux, controlClientManager: controls)
                let connections = HostTerminalConnections()
                let streams = TerminalStreamService(streamSender: connections, paneStreamManager: panes)
                let executor = TmuxCommandExecutor(tmuxService: tmux) { _, _, _ in
                    await inputs.increment()
                    return true
                }
                host.configureTerminalRuntime(streams, executor: executor, connections: connections)
                host.onTerminalLayoutChanged = { await refresh.run() }
                host.onCommand = { command in
                    guard case .setSharedTerminalLayout = command.command else {
                        Issue.record("Unexpected UI command")
                        return .failure(for: command.id, error: "Unexpected command")
                    }
                    return .success(for: command.id)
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
                    let first = completion == .unchanged
                        ? CommandMessage(paneId: "%1", command: .resizeTmuxPane(.init(width: 80, height: 24, userInitiated: true))) : fit()
                    try await relay.sendCommand(first)
                    try await wait { hasResponse(first.id, relay: relay) && (completion == .unchanged || refresh.started == 1) }
                    if completion == .unchanged {
                        try await relay.sendCommand(.init(paneId: "%1", command: .sendRawInput(.init(data: Data("barrier".utf8)))))
                        try await wait { await inputs.value == 1 }
                        try await Task.sleep(for: .milliseconds(50))
                        #expect(refresh.started == 0)
                        await host.disconnect()
                        await app.server.shutdown()
                        try await app.asyncShutdown()
                        return
                    }

                    let layout = CommandMessage(paneId: "", command: SetSharedTerminalLayout(sessionName: "fixture", leftWindowId: "@1").commandType)
                    try await relay.sendCommand(layout)
                    try await relay.sendCommand(.init(paneId: "%1", command: .sendRawInput(.init(data: Data("first".utf8)))))
                    try await wait {
                        let count = await inputs.value
                        return hasResponse(layout.id, relay: relay) && count == 1
                    }
                    #expect(refresh.finished == 0)

                    // A burst replaces the one pending refresh; it cannot spawn
                    // another running refresh or hold later keyboard commands.
                    let fits = (0..<12).map { _ in fit() }
                    for command in fits {
                        try await relay.sendCommand(command)
                    }
                    try await relay.sendCommand(.init(paneId: "%1", command: .sendRawInput(.init(data: Data("barrier".utf8)))))
                    try await wait { await inputs.value == 2 }
                    #expect(fits.allSatisfy { hasResponse($0.id, relay: relay) })
                    #expect(refresh.started == 1)

                    if completion == .disconnect {
                        await host.disconnect()
                        refresh.releaseAll()
                        try await wait { refresh.finished == 1 }
                        try await Task.sleep(for: .milliseconds(100))
                        #expect(refresh.started == 1)
                        #expect(refresh.cancelled == 1)
                    } else {
                        if completion == .replacePeer {
                            try await wait { relay.pendingAcknowledgements == 0 }
                            try await relay.setViewerConnected(false)
                            try await wait { !host.isViewerConnected }
                            try await relay.setViewerConnected(true)
                            try await wait { host.isViewerConnected && relay.helloExchanged }
                            let replacementFit = fit()
                            try await relay.sendCommand(replacementFit)
                            try await relay.sendCommand(.init(paneId: "%1", command: .sendRawInput(.init(data: Data("replacement".utf8)))))
                            try await wait {
                                let count = await inputs.value
                                return count == 3 && hasResponse(replacementFit.id, relay: relay)
                            }
                            #expect(hasResponse(replacementFit.id, relay: relay))
                            #expect(refresh.started == 1)
                        }
                        refresh.releaseAll()
                        try await wait { refresh.started == 2 }
                        let nextLayout = CommandMessage(paneId: "", command: layout.command)
                        try await relay.sendCommand(nextLayout)
                        try await wait { hasResponse(nextLayout.id, relay: relay) }
                        #expect(refresh.finished == 1)
                        refresh.releaseAll()
                        try await wait { refresh.finished == 2 }
                        try await Task.sleep(for: .milliseconds(100))
                        #expect(refresh.started == 2)
                        #expect(refresh.cancelled == (completion == .replacePeer ? 1 : 0))
                    }
                    #expect(refresh.maximumActive == 1)
                } catch {
                    await host.disconnect()
                    refresh.releaseAll()
                    await app.server.shutdown()
                    try await app.asyncShutdown()
                    throw error
                }
                await host.disconnect()
                await app.server.shutdown()
                try await app.asyncShutdown()
            }
        }

        @Test("Remote tab and pane selection runs off the UI queue and uses selection projection unless coalesced with Fit")
        func selectionRunsOffMainActorAndCoalesces() async throws {
            let layoutRefresh = HeldFitRefresh()
            let selectionRefresh = HeldFitRefresh()
            let inputs = InputCount()
            try await withDependencies {
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    if arguments.contains("select-pane") || arguments.contains("select-window") {
                        return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                    if arguments.contains("#{window_id}\t#{window_layout}") {
                        return ProcessResult(exitCode: 0, stdout: Data("@1\t80x24,0,0,1\n".utf8), stderr: Data())
                    }
                    if arguments.contains("list-panes") {
                        return ProcessResult(exitCode: 0, stdout: Data("1:1\t%1\t100\t30\n".utf8), stderr: Data())
                    }
                    throw CocoaError(.fileReadUnknown)
                }
            } operation: {
                let app = try await Application.make(.testing)
                let relay = RelayStreamTestPeer(supportsTransport: true, acknowledgementDelay: .zero)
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
                    layoutRefresh.releaseAll()
                    selectionRefresh.releaseAll()
                    continuation.finish()
                    receiver.cancel()
                    relay.cancelAcknowledgements()
                }
                let crypto = E2EEService(keyPair: .generateNew())
                let host = ConnectedViewer(pairedViewer: .init(
                    id: "selection-queue-pair", deviceName: "Viewer",
                    partnerPublicKey: relay.crypto.publicKey.base64EncodedString(), partnerPublicKeyId: relay.crypto.keyId
                ), e2eeService: crypto)
                let tmux = TmuxService(tmuxPath: "/must/not/run")
                let controls = TmuxControlClientManager(tmuxPath: "/must/not/run")
                let panes = PaneStreamManager(tmuxService: tmux, controlClientManager: controls)
                let connections = HostTerminalConnections()
                let streams = TerminalStreamService(streamSender: connections, paneStreamManager: panes)
                let executor = TmuxCommandExecutor(tmuxService: tmux) { _, _, _ in
                    await inputs.increment()
                    return true
                }
                host.configureTerminalRuntime(streams, executor: executor, connections: connections)
                host.onTerminalLayoutChanged = { await layoutRefresh.run() }
                host.onTerminalSelectionChanged = { await selectionRefresh.run() }
                host.onCommand = { command in
                    Issue.record("Selection must not enter UI onCommand: \(command.command.diagnosticDescription)")
                    return .failure(for: command.id, error: "Unexpected UI command")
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

                    let selectWindow = CommandMessage(paneId: "@1", command: .selectTmuxWindow)
                    let selectPane = CommandMessage(paneId: "%1", command: .selectTmuxPane)
                    try await relay.sendCommand(selectWindow)
                    try await relay.sendCommand(selectPane)
                    try await relay.sendCommand(.init(paneId: "%1", command: .sendRawInput(.init(data: Data("ok".utf8)))))
                    try await wait {
                        let count = await inputs.value
                        return hasResponse(selectWindow.id, relay: relay)
                            && hasResponse(selectPane.id, relay: relay)
                            && count == 1
                            && selectionRefresh.started == 1
                    }
                    #expect(layoutRefresh.started == 0)

                    // A Fit followed by another selection while a refresh is held must
                    // preserve broadcast = true for the coalesced follow-up refresh.
                    let fitCommand = fit()
                    let trailingSelect = CommandMessage(paneId: "@2", command: .selectTmuxWindow)
                    try await relay.sendCommand(fitCommand)
                    try await relay.sendCommand(trailingSelect)
                    try await wait { hasResponse(fitCommand.id, relay: relay) && hasResponse(trailingSelect.id, relay: relay) }

                    selectionRefresh.releaseAll()
                    try await wait { layoutRefresh.started == 1 }
                    layoutRefresh.releaseAll()
                    try await wait { layoutRefresh.finished == 1 && selectionRefresh.finished == 1 }
                } catch {
                    await host.disconnect()
                    layoutRefresh.releaseAll()
                    selectionRefresh.releaseAll()
                    await app.server.shutdown()
                    try await app.asyncShutdown()
                    throw error
                }
                await host.disconnect()
                await app.server.shutdown()
                try await app.asyncShutdown()
            }
        }

        private func fit() -> CommandMessage {
            .init(paneId: "%1", command: .resizeTmuxPane(.init(width: 100, height: 30, userInitiated: true)))
        }

        private func hasResponse(_ id: UUID, relay: RelayStreamTestPeer) -> Bool {
            relay.messages.contains {
                guard case let .commandResponse(response) = $0, response.commandId == id else { return false }
                #expect(response.success, "\(response.error ?? "")")
                return true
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

    @MainActor
    final private class HeldFitRefresh {
        var started = 0
        var finished = 0
        var cancelled = 0
        var maximumActive = 0
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func run() async {
            started += 1
            maximumActive = max(maximumActive, started - finished)
            // Deliberately ignores cancellation until released to model an
            // in-flight refresh and verify that workers never overlap.
            await withCheckedContinuation { waiting.append($0) }
            finished += 1
            if Task.isCancelled {
                cancelled += 1
            }
        }

        func releaseAll() {
            let pending = waiting
            waiting.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    private actor InputCount {
        var value = 0
        func increment() {
            value += 1
        }
    }
#endif
