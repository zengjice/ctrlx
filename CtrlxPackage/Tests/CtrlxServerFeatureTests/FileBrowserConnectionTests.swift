import ConcurrencyExtras
import CryptoKit
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import DependenciesTestSupport
import Foundation
import Testing
import Vapor
#if os(macOS)
    import AppKit
    import WebKit
#endif
@testable import CtrlxCommon
@testable import CtrlxServerFeature

@MainActor
@Suite("File requests across Viewer reconnects", .serialized, .dependency(SecretsService.inMemory()), .dependency(RelayCredentials.inMemory()))
struct FileBrowserConnectionTests {
    @Test("Source-bound Files replies are rejected after Host reconstruction", arguments: [
        FileBrowserOperation.tabs(.open(sessionName: "test", new: false)),
        .list(path: nil, offset: 0, includeHidden: false),
        .repositoryInfo(path: "README.md", context: .init(pluginID: "codex", sessionID: "conversation", projectDirectory: "/Host/old")),
    ])
    func retiredFilesOpen(operation: FileBrowserOperation) async throws {
        try await TestAppVersionOverride.withVersion("3.1.51") {
            let relay = PhraseTestRelay()
            let app = try await Application.make(.testing)
            app.webSocket("api", "ws", maxFrameSize: .init(integerLiteral: RelayPayloadLimits.maxWebSocketFrameBytes)) { _, ws in
                ws.onBinary { ws, bytes in
                    let data = Data(bytes.readableBytesView)
                    Task { await relay.receive(data, from: ws) }
                }
            }
            try await app.asyncBoot()
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            do {
                let port = try #require(app.http.server.shared.localAddress?.port)
                let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
                let hostEncryption = try await encryption(), viewerEncryption = try await encryption()
                let host = ConnectedViewer(pairedViewer: .init(
                    id: "pair", deviceName: "Viewer", partnerPublicKey: viewerEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: viewerEncryption.keyId
                ), e2eeService: hostEncryption)
                let connection = ViewerConnection(pairedDevice: .init(
                    id: "pair", hostName: "Host", username: "test", partnerPublicKey: hostEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: hostEncryption.keyId
                ), e2eeService: viewerEncryption)
                let viewer = connection.relayClient
                let hostID = UUID()
                let original = WorkspacePaneIdentity(serverID: "100:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                let current = LockIsolated(original)
                let supportsIdentity = LockIsolated(true)
                let staleTab = HostFileTab(sessionName: "test", windowID: "@1", sourcePaneID: "%7", initialDirectory: "/Host/old")
                let (gate, release) = AsyncStream<Void>.makeStream()
                defer { release.finish() }
                var commands = 0
                host.onSessionStateRequest = {
                    .init(
                        pairId: "",
                        paneStates: ["%7": .init(
                            paneId: "%7", sessionName: "test", tmuxWindowId: "@1", workspaceIdentity: supportsIdentity.value ? current.value : nil
                        )],
                        supportsFileBrowsing: true,
                        supportsRepositoryFileLinks: true,
                        supportsPaneFiles: true,
                        fileTabs: [],
                        workspaceIdentity: supportsIdentity.value ? .init(hostID: hostID, serverID: current.value.serverID) : nil,
                        supportsWorkspaceInputIdentity: supportsIdentity.value ? true : nil
                    )
                }
                host.onCommand = { command in
                    guard case let .browseFiles(spec) = command.command else {
                        Issue.record("Unexpected command")
                        return .failure(for: command.id, error: "Unexpected command")
                    }
                    #expect(command.expectedWorkspacePane == (spec.operation.usesSourcePane && supportsIdentity.value ? original : nil))
                    commands += 1
                    for await _ in gate {
                        break
                    }
                    let files: FileBrowserResponse = switch spec.operation {
                    case .tabs: .tab(staleTab)
                    case .list: .listing(.init(directory: "/Host/old", homeDirectory: "/Host", entries: [], nextOffset: nil, revision: "1"))
                    default: .info(.init(path: "/Host/old/README.md", name: "README.md", kind: .text, size: 0, revision: "1"))
                    }
                    return .init(commandId: command.id, success: true, fileBrowser: files)
                }
                await host.connect(serverURL: url, deviceId: "host", deviceName: "Host", username: "test", publicKey: hostEncryption.publicKey.base64EncodedString(), publicKeyId: hostEncryption.keyId)
                do {
                    await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                    try await waitUntil { host.isViewerConnected && viewer.hostSupportsPaneFiles }
                    let source = FileBrowserSource.remote(hostID: "pair", paneID: "%7", connection: connection)
                    let preview: TerminalArtifactPreview?
                    if case let .repositoryInfo(path, context) = operation {
                        let link = TerminalFileLinkRequest(path: path, paneID: "%7", hostID: "pair")
                        preview = .init(
                            link: link, context: context, path: "/Host/old/README.md",
                            inputBinding: viewer.workspaceInputState.binding(paneID: "%7"), initialConnectionID: source.connectionID
                        ) {
                            connection
                        }
                    } else {
                        preview = nil
                    }
                    let pending = Task {
                        if case .tabs = operation {
                            return try await FileBrowserResponse.tab(HostFileTabClient.open(connection: connection, sessionName: "test", paneID: "%7"))
                        }
                        return try await source.request(operation)
                    }
                    defer { pending.cancel() }
                    try await waitUntil { commands == 1 }
                    let rebuilt = WorkspacePaneIdentity(serverID: "200:2", sessionID: original.sessionID, windowID: original.windowID, paneID: original.paneID)
                    current.setValue(rebuilt)
                    await host.pushSessionState()
                    try await waitUntil { viewer.workspaceInputState.catalog?.scope.serverID == rebuilt.serverID }
                    release.finish()
                    await #expect(throws: (any Error).self) { try await pending.value }
                    #expect(viewer.fileTabs.isEmpty)
                    // A file-link path lookup may finish only after reconstruction.
                    // Its original binding must reject the open before transmission.
                    await #expect(throws: (any Error).self) {
                        if case .tabs = operation {
                            _ = try await HostFileTabClient.open(connection: connection, sessionName: "test", paneID: "%7", inputBinding: .pane(pairID: "pair", hostID: hostID, identity: original))
                        } else {
                            _ = try await source.request(operation)
                        }
                    }
                    #expect(commands == 1)
                    // Browsing an explicit path remains useful after its terminal exits.
                    _ = try await source.request(.info(path: "/Host/old/README.md"))
                    #expect(commands == 2)
                    if let preview {
                        await #expect(throws: (any Error).self) { try await preview.load() }
                        #expect(commands == 2, "A preview must reject a replacement pane before sending a request")

                        let previousEpoch = viewer.fileTransferEpoch
                        current.setValue(original)
                        await viewer.disconnect()
                        #expect(preview.connectionID == nil)
                        await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                        try await waitUntil { host.isViewerConnected && viewer.hostSupportsPaneFiles && viewer.workspaceInputState.catalog?.scope.serverID == original.serverID }
                        #expect(viewer.fileTransferEpoch != previousEpoch)
                        #expect(preview.connectionID == viewer.fileTransferEpoch)
                        #expect(try await preview.load() == Data())
                        #expect(commands > 2)

                        supportsIdentity.setValue(false)
                        await host.pushSessionState()
                        let legacyBinding = ViewerWorkspaceInputBinding.legacy(pairID: "pair")
                        try await waitUntil { viewer.workspaceInputState.binding(paneID: "%7") == legacyBinding }
                        let legacyEpoch = viewer.fileTransferEpoch
                        let legacyContext = RepositoryFileContext(
                            pluginID: preview.context.pluginID, sessionID: nil, projectDirectory: preview.context.projectDirectory
                        )
                        let legacyPreview = TerminalArtifactPreview(
                            link: preview.link, context: legacyContext, path: preview.path,
                            inputBinding: legacyBinding, initialConnectionID: legacyEpoch
                        ) {
                            connection
                        }
                        #expect(try await legacyPreview.load() == Data())

                        let beforeReconnect = commands
                        current.setValue(rebuilt)
                        await viewer.disconnect()
                        await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                        try await waitUntil { host.isViewerConnected && viewer.workspaceInputState.binding(paneID: "%7") == legacyBinding }
                        #expect(viewer.fileTransferEpoch != legacyEpoch)
                        await #expect(throws: FileBrowserError.self) { try await legacyPreview.load() }
                        #expect(commands == beforeReconnect, "An open legacy preview must not resolve a recycled pane ID")
                    }
                    #expect(await relay.errors.isEmpty)
                } catch {
                    await viewer.disconnect()
                    await host.disconnect()
                    throw error
                }
                await viewer.disconnect()
                await host.disconnect()
            } catch {
                await app.server.shutdown()
                try await app.asyncShutdown()
                throw error
            }
            await app.server.shutdown()
            try await app.asyncShutdown()
        }
    }

    @Test("Viewer can check for a Host update only after the Host advertises the command")
    func remoteAppUpdateCheckCapability() async throws {
        try await TestAppVersionOverride.withVersion("3.1.51") {
            let relay = PhraseTestRelay()
            let app = try await Application.make(.testing)
            app.webSocket("api", "ws", maxFrameSize: .init(integerLiteral: RelayPayloadLimits.maxWebSocketFrameBytes)) { _, ws in
                ws.onBinary { ws, bytes in
                    let data = Data(bytes.readableBytesView)
                    Task { await relay.receive(data, from: ws) }
                }
            }
            try await app.asyncBoot()
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            do {
                let port = try #require(app.http.server.shared.localAddress?.port)
                let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
                let hostEncryption = try await encryption(), viewerEncryption = try await encryption()
                let host = ConnectedViewer(
                    pairedViewer: .init(
                        id: "pair",
                        deviceName: "Viewer",
                        partnerPublicKey: viewerEncryption.publicKey.base64EncodedString(),
                        partnerPublicKeyId: viewerEncryption.keyId
                    ),
                    e2eeService: hostEncryption
                )
                let connection = ViewerConnection(pairedDevice: .init(
                    id: "pair", hostName: "Host", username: "test",
                    partnerPublicKey: hostEncryption.publicKey.base64EncodedString(),
                    partnerPublicKeyId: hostEncryption.keyId
                ), e2eeService: viewerEncryption)
                let viewer = connection.relayClient
                let supportsCheck = LockIsolated(false)
                var commands = 0
                host.onSessionStateRequest = {
                    .init(
                        pairId: "",
                        paneStates: [:],
                        supportsCtrlXAppUpdate: true,
                        supportsCtrlXAppUpdateCheck: supportsCheck.value
                    )
                }
                host.onCommand = { command in
                    guard case .checkCtrlXAppUpdate = command.command else {
                        Issue.record("Unexpected command")
                        return .failure(for: command.id, error: "Unexpected command")
                    }
                    commands += 1
                    return .init(
                        commandId: command.id,
                        success: true,
                        ctrlXAppUpdate: .init(
                            phase: .upToDate,
                            currentVersion: "3.0.106",
                            currentBuild: "1",
                            latestVersion: "3.0.106",
                            latestBuild: "1"
                        )
                    )
                }
                await host.connect(
                    serverURL: url,
                    deviceId: "host",
                    deviceName: "Host",
                    username: "test",
                    publicKey: hostEncryption.publicKey.base64EncodedString(),
                    publicKeyId: hostEncryption.keyId
                )
                do {
                    await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                    try await waitUntil { host.isViewerConnected && viewer.hostSupportsCtrlXAppUpdate }
                    #expect(!viewer.hostSupportsCtrlXAppUpdateCheck)

                    let rejected = await viewer.sendCommand(
                        CheckCtrlXAppUpdate(),
                        paneId: "",
                        timeout: CheckCtrlXAppUpdate.responseTimeout
                    )
                    #expect(commands == 0)
                    if case let .failure(error) = rejected {
                        #expect(error.localizedDescription.contains("check for CtrlX updates"))
                    } else {
                        Issue.record("Expected the capability check to reject the command")
                    }

                    supportsCheck.setValue(true)
                    await host.pushSessionState()
                    try await waitUntil { viewer.hostSupportsCtrlXAppUpdateCheck }

                    let response = try await viewer.sendCommand(
                        CheckCtrlXAppUpdate(),
                        paneId: "",
                        timeout: CheckCtrlXAppUpdate.responseTimeout
                    ).get()
                    #expect(commands == 1)
                    #expect(response.ctrlXAppUpdate?.phase == .upToDate)
                    #expect(viewer.ctrlXAppUpdateState?.phase == .upToDate)
                    #expect(await relay.errors.isEmpty)
                } catch {
                    await viewer.disconnect()
                    await host.disconnect()
                    throw error
                }
                await viewer.disconnect()
                await host.disconnect()
            } catch {
                await app.server.shutdown()
                try await app.asyncShutdown()
                throw error
            }
            await app.server.shutdown()
            try await app.asyncShutdown()
        }
    }

    @Test
    func browserCapabilitySlowFramesAndReconnect() async throws {
        try await TestAppVersionOverride.withVersion("3.1.51") {
            #expect(ConnectedViewer.canCaptureBrowserFrame(.empty))
            #expect(!ConnectedViewer.canCaptureBrowserFrame(.init(depth: 3, oldestWaitMilliseconds: 1)))
            #expect(!ConnectedViewer.canCaptureBrowserFrame(.init(depth: 1, oldestWaitMilliseconds: 100)))
            let relay = PhraseTestRelay()
            let app = try await Application.make(.testing)
            app.webSocket("api", "ws", maxFrameSize: .init(integerLiteral: RelayPayloadLimits.maxWebSocketFrameBytes)) { _, ws in
                ws.onBinary { ws, bytes in
                    let data = Data(bytes.readableBytesView)
                    Task { await relay.receive(data, from: ws) }
                }
                ws.onClose.whenComplete { _ in Task { await relay.closed(ws) } }
            }
            try await app.asyncBoot()
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            do {
                let port = try #require(app.http.server.shared.localAddress?.port)
                let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
                let hostEncryption = try await encryption(), viewerEncryption = try await encryption()
                let host = ConnectedViewer(
                    pairedViewer: .init(
                        id: "pair",
                        deviceName: "Viewer",
                        partnerPublicKey: viewerEncryption.publicKey.base64EncodedString(),
                        partnerPublicKeyId: viewerEncryption.keyId
                    ),
                    e2eeService: hostEncryption
                )
                let connection = ViewerConnection(pairedDevice: .init(
                    id: "pair", hostName: "Host", username: "test",
                    partnerPublicKey: hostEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: hostEncryption.keyId
                ), e2eeService: viewerEncryption)
                let viewer = connection.relayClient
                let enabled = LockIsolated(false)
                let browserAudioEnabled = LockIsolated(false)
                let paneBrowserEnabled = LockIsolated(false)
                let paneFilesEnabled = LockIsolated(false)
                let filesClosed = LockIsolated(false)
                let rejectClose = LockIsolated(true)
                let fileTab = HostFileTab(sessionName: "test", windowID: "@1", sourcePaneID: "%7", initialDirectory: "/Host")
                var held: [CheckedContinuation<Void, Never>] = []
                var cancelled = 0
                var input = false
                defer { for continuation in held {
                    continuation.resume()
                } }
                host.onSessionStateRequest = {
                    .init(
                        pairId: "",
                        paneStates: [:],
                        supportsFileBrowsing: true,
                        supportsBrowserAudio: browserAudioEnabled.value ? true : nil,
                        supportsBrowserSharing: enabled.value ? true : nil,
                        supportsPaneBrowser: paneBrowserEnabled.value ? true : nil,
                        supportsPaneFiles: paneFilesEnabled.value ? true : nil,
                        fileTabs: paneFilesEnabled.value ? (filesClosed.value ? [] : [fileTab]) : nil
                    )
                }
                host.onCommand = { command in
                    if case let .browseFiles(spec) = command.command, case let .tabs(operation) = spec.operation {
                        if case .close = operation, !rejectClose.value {
                            filesClosed.setValue(true)
                            return .init(commandId: command.id, success: true, fileBrowser: .tabClosed)
                        }
                        return .init(commandId: command.id, success: true, fileBrowser: .tab(fileTab))
                    }
                    if case let .browseBrowser(spec) = command.command, spec.operation == .frame {
                        await withCheckedContinuation { held.append($0) }
                        if Task.isCancelled {
                            cancelled += 1
                        }
                    }
                    if case .sendKeystroke = command.command {
                        input = true
                    }
                    return .init(commandId: command.id, success: true, browser: .init())
                }
                await host.connect(
                    serverURL: url,
                    deviceId: "host",
                    deviceName: "Host",
                    username: "test",
                    publicKey: hostEncryption.publicKey.base64EncodedString(),
                    publicKeyId: hostEncryption.keyId
                )
                do {
                    await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                    // Count only after the initial capability snapshot, not while it is in flight.
                    try await waitUntil { host.isViewerConnected && viewer.hostSupportsFileBrowsing }
                    let command = BrowseBrowser(sessionName: "test", surfaceID: UUID(), operation: .frame)
                    let frames = await relay.encryptedFrames
                    let rejected = await viewer.sendCommand(command, paneId: "")
                    if case .success = rejected {
                        Issue.record("Legacy Host accepted browser input")
                    }
                    #expect(await relay.encryptedFrames == frames)
                    let legacyAudio = await viewer.sendCommand(BrowseBrowser(sessionName: "test", surfaceID: UUID(), operation: .audio(streamID: UUID(), revision: 1, enabled: true)), paneId: "")
                    if case .success = legacyAudio {
                        Issue.record("Legacy Host accepted audio")
                    }
                    #expect(await relay.encryptedFrames == frames)
                    enabled.setValue(true)
                    await host.pushSessionState()
                    try await waitUntil { viewer.hostSupportsBrowserSharing }
                    let beforeAudio = await relay.encryptedFrames
                    let unsupportedAudio = await viewer.sendCommand(BrowseBrowser(sessionName: "test", surfaceID: UUID(), operation: .audio(streamID: UUID(), revision: 1, enabled: true)), paneId: "")
                    if case .success = unsupportedAudio {
                        Issue.record("Browser-sharing-only Host accepted audio")
                    }
                    #expect(await relay.encryptedFrames == beforeAudio)
                    browserAudioEnabled.setValue(true)
                    await host.pushSessionState()
                    try await waitUntil { viewer.hostSupportsBrowserAudio }
                    let streamID = UUID()
                    var receivedAudio: [RemoteBrowserAudio] = []
                    viewer.registerBrowserAudio(streamID) { receivedAudio.append($0) }
                    let audio = RemoteBrowserAudio(
                        tabID: UUID(),
                        surfaceID: UUID(),
                        controlID: UUID(),
                        streamID: streamID,
                        sequence: 1,
                        packets: [Data(repeating: 255, count: 4_096)]
                    )
                    let relayViewer = try #require(await relay.viewer)
                    try await relayViewer.send(raw: JSONEncoder().encode(WebSocketMessage.browserAudio(audio)), opcode: .binary)
                    try await Task.sleep(for: .milliseconds(20))
                    #expect(receivedAudio.isEmpty)
                    await host.sendBrowserAudio(audio)
                    try await waitUntil { receivedAudio.count == 1 }
                    #expect(receivedAudio == [audio])
                    viewer.unregisterBrowserAudio(streamID)
                    await host.sendBrowserAudio(audio)
                    try await Task.sleep(for: .milliseconds(20))
                    #expect(receivedAudio.count == 1)
                    let open = BrowseBrowser(sessionName: "test", surfaceID: UUID(), operation: .openPane(url: nil), sourcePaneID: "%7")
                    let legacyOpen = await viewer.sendCommand(open, paneId: "")
                    if case .success = legacyOpen {
                        Issue.record("Browser-sharing-only Host accepted pane open")
                    }
                    #expect(!viewer.hostSupportsPaneBrowser)
                    paneBrowserEnabled.setValue(true)
                    await host.pushSessionState()
                    try await waitUntil { viewer.hostSupportsPaneBrowser }
                    #expect(try await viewer.sendCommand(open, paneId: "").get().success)
                    let openFiles = BrowseFiles(.tabs(.open(sessionName: "test", new: false)))
                    let beforeFiles = await relay.encryptedFrames
                    if case .success = await viewer.sendCommand(openFiles, paneId: "%7") {
                        Issue.record("Old Host accepted shared Files")
                    }
                    #expect(await relay.encryptedFrames == beforeFiles)
                    paneFilesEnabled.setValue(true)
                    await host.pushSessionState()
                    try await waitUntil { viewer.hostSupportsPaneFiles }
                    #expect(viewer.fileTabs == [fileTab])
                    #expect(try await viewer.sendCommand(openFiles, paneId: "%7").get().fileBrowser == .tab(fileTab))
                    let requests = (0..<4).map { _ in Task { await viewer.sendCommand(command, paneId: "") } }
                    defer { requests.forEach { $0.cancel() } }
                    try await waitUntil { held.count == 4 }
                    _ = await viewer.sendCommand(SendKeystroke([.text("typing")]), paneId: "%7")
                    try await waitUntil { input }
                    #expect(cancelled == 0, "Keyboard must not wait for browser capture")
                    await viewer.disconnect()
                    #expect(!viewer.hostSupportsBrowserSharing)
                    #expect(!viewer.hostSupportsPaneBrowser)
                    #expect(!viewer.hostSupportsPaneFiles)
                    #expect(viewer.fileTabs == [fileTab], "Transient disconnect must not erase Host identities")
                    try await waitUntil { !host.isViewerConnected }
                    for request in requests {
                        _ = await request.value
                    }
                    await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                    try await waitUntil { viewer.hostSupportsBrowserSharing && host.isViewerConnected }
                    let fresh = await viewer.sendCommand(BrowseBrowser(sessionName: "test", surfaceID: UUID(), operation: .create), paneId: "")
                    #expect(try fresh.get().success, "Disconnected captures must free request slots")
                    let old = held
                    held.removeAll()
                    old.forEach { $0.resume() }
                    try await waitUntil { cancelled == 4 }
                    await #expect(throws: FileBrowserError.self) {
                        try await HostFileTabClient.close(connection: connection, id: fileTab.id)
                    }
                    #expect(viewer.fileTabs == [fileTab], "An unconfirmed close must retain the tab")
                    rejectClose.setValue(false)
                    try await HostFileTabClient.close(connection: connection, id: fileTab.id)
                    #expect(viewer.fileTabs.isEmpty, "Confirmed close must update the catalog without waiting for its snapshot")
                    #expect(await relay.errors.isEmpty)
                    #expect(await relay.unexpectedTypes.isEmpty)
                } catch {
                    await viewer.disconnect()
                    await host.disconnect()
                    throw error
                }
                await viewer.disconnect()
                await host.disconnect()
            } catch {
                await app.server.shutdown()
                try await app.asyncShutdown()
                throw error
            }
            await app.server.shutdown()
            try await app.asyncShutdown()
        }
    }

    @Test
    func encryptedMarkdownSaveFitsTheFrameLimit() async throws {
        let viewer = try await encryption()
        let host = try await encryption()
        try await viewer.establishSession(partnerPublicKey: host.publicKey, partnerKeyId: host.keyId, pairId: "pair")
        try await host.establishSession(partnerPublicKey: viewer.publicKey, partnerKeyId: viewer.keyId, pairId: "pair")
        // Each UTF-8 triple produces "77+/" in Base64.
        let data = Data((String(repeating: "\u{FFFF}", count: FileBrowserLimits.maximumTextBytes / 3) + "ab").utf8)
        #expect(data.count == FileBrowserLimits.maximumTextBytes)
        let operation = FileBrowserOperation.saveMarkdown(path: "/Host/notes.md", revision: "1", data: data)
        let command = CommandMessage(paneId: "", command: BrowseFiles(operation).commandType)
        let sealed = try await WebSocketMessage.command(command).encrypt(using: viewer)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let frame = try encoder.encode(sealed)
        #expect(frame.count <= RelayPayloadLimits.maxWebSocketFrameBytes)
        let decoded = try await JSONDecoder().decode(WebSocketMessage.self, from: frame).decrypt(using: host)
        guard case let .command(message) = decoded else {
            Issue.record("Expected Markdown save command")
            return
        }
        #expect(message.command == command.command)
    }

    @Test("Downloads and app updates leave keyboard input responsive", arguments: [false, true])
    func backgroundRequestsLeaveKeyboardCommandsResponsive(duringAppUpdate: Bool) async throws {
        try await TestAppVersionOverride.withVersion("3.1.51") {
            let relay = PhraseTestRelay()
            let app = try await Application.make(.testing)
            app.webSocket("api", "ws", maxFrameSize: .init(integerLiteral: RelayPayloadLimits.maxWebSocketFrameBytes)) { _, ws in
                ws.onBinary { ws, bytes in
                    let data = Data(bytes.readableBytesView)
                    Task { await relay.receive(data, from: ws) }
                }
            }
            try await app.asyncBoot()
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            do {
                let port = try #require(app.http.server.shared.localAddress?.port)
                let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
                let hostEncryption = try await encryption(), viewerEncryption = try await encryption()
                let host = ConnectedViewer(
                    pairedViewer: .init(
                        id: "pair",
                        deviceName: "Viewer",
                        partnerPublicKey: viewerEncryption.publicKey.base64EncodedString(),
                        partnerPublicKeyId: viewerEncryption.keyId
                    ), e2eeService: hostEncryption
                )
                let viewer = ViewerRelayClient()
                let block = FileBrowserLimits.chunkBytes
                let info = FileBrowserEntry(
                    path: "/Host/movie.mp4",
                    name: "movie.mp4",
                    kind: .unsupported,
                    size: 2 * block + 13,
                    revision: "1"
                )
                let (gate, release) = AsyncStream<Void>.makeStream()
                defer { release.finish() }
                var reading = false
                var replied = false
                var keysArrived = false
                var tailReads = 0
                host.onSessionStateRequest = { .init(pairId: "", paneStates: [:], supportsFileBrowsing: true, supportsFileDownloads: true, supportsCtrlXAppUpdate: true) }
                host.onCommand = { command in
                    if case .installCtrlXAppUpdate = command.command {
                        reading = true
                        for await _ in gate {
                            break
                        }
                        replied = true
                        return .success(for: command.id)
                    }
                    if
                        case let .browseFiles(spec) = command.command,
                        case let .download(path, offset, revision) = spec.operation {
                        if offset == block, !duringAppUpdate {
                            reading = true
                            for await _ in gate {
                                break
                            }
                            replied = true
                        } else if offset == 2 * block {
                            tailReads += 1
                        }
                        return .init(
                            commandId: command.id,
                            success: true,
                            fileBrowser: .chunk(.init(
                                path: path,
                                revision: revision,
                                offset: offset,
                                data: Data(repeating: 0xFF, count: min(block, info.size - offset))
                            ))
                        )
                    }
                    if case .sendKeystroke = command.command {
                        keysArrived = true
                    }
                    return .success(for: command.id)
                }
                await host.connect(
                    serverURL: url,
                    deviceId: "host",
                    deviceName: "Host",
                    username: "test",
                    publicKey: hostEncryption.publicKey.base64EncodedString(),
                    publicKeyId: hostEncryption.keyId
                )
                do {
                    await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                    try await waitUntil { host.isViewerConnected && viewer.hostSupportsFileDownloads }
                    let source = FileBrowserSource(id: "remote", paneID: "%7") { operation in
                        let response = try await viewer.sendCommand(BrowseFiles(operation), paneId: "%7").get()
                        return try #require(response.fileBrowser)
                    }
                    let reader = try FileBrowserVideoReader(info: info, source: source)
                    let request = Task {
                        if duringAppUpdate {
                            _ = try await viewer.sendCommand(InstallCtrlXAppUpdate(version: "3.0.99", build: "32"), paneId: "", timeout: InstallCtrlXAppUpdate.responseTimeout).get()
                        }
                        return try await reader.read(offset: block + 7, length: block)
                    }
                    defer { request.cancel() }
                    try await waitUntil { reading && (duringAppUpdate || tailReads > 0) }
                    _ = await viewer.sendCommand(SendKeystroke([.text("test")]), paneId: "%7")
                    try await waitUntil { keysArrived }
                    #expect(!replied, "Keyboard input must arrive before a blocked download or app update completes")
                    release.yield()
                    #expect(try await request.value == Data(repeating: 0xFF, count: block - 7))
                    #expect(try await reader.read(offset: info.size - 2, length: 8) == Data(repeating: 0xFF, count: 2))
                    #expect(tailReads == 1)
                    #expect(reader.cachedBytes == block + 13)
                    #expect(await relay.errors.isEmpty)
                    #expect(await relay.unexpectedTypes.isEmpty)
                } catch {
                    await viewer.disconnect()
                    await host.disconnect()
                    throw error
                }
                await viewer.disconnect()
                await host.disconnect()
            } catch {
                await app.server.shutdown()
                try await app.asyncShutdown()
                throw error
            }
            await app.server.shutdown()
            try await app.asyncShutdown()
        }
    }

    @Test("Fork preparation and creation leave the same Viewer's keyboard responsive", arguments: [false, true])
    func forkRequestsLeaveKeyboardCommandsResponsive(preparing: Bool) async throws {
        try await TestAppVersionOverride.withVersion("3.1.51") {
            let relay = PhraseTestRelay()
            let app = try await Application.make(.testing)
            app.webSocket("api", "ws", maxFrameSize: .init(integerLiteral: RelayPayloadLimits.maxWebSocketFrameBytes)) { _, ws in
                ws.onBinary { ws, bytes in
                    let data = Data(bytes.readableBytesView)
                    Task { await relay.receive(data, from: ws) }
                }
            }
            try await app.asyncBoot()
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            do {
                let port = try #require(app.http.server.shared.localAddress?.port)
                let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
                let hostEncryption = try await encryption(), viewerEncryption = try await encryption()
                let host = ConnectedViewer(pairedViewer: .init(
                    id: "pair", deviceName: "Viewer", partnerPublicKey: viewerEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: viewerEncryption.keyId
                ), e2eeService: hostEncryption)
                let viewer = ViewerRelayClient()
                let pane = PaneState(
                    paneId: "%7", sessionName: "test", tmuxWindowId: "@1", currentPath: "/Host/repo",
                    agentSession: .init(paneId: "%7", pluginID: "claude-code"), claudeSessionID: UUID().uuidString
                )
                let source = try #require(AgentForkSource(pane: pane))
                let (gate, release) = AsyncStream<Void>.makeStream()
                defer { release.finish() }
                var started = false
                var replied = false
                var keys: [[TmuxKey]] = []
                var supportsFork = false
                viewer.onSessionState = { supportsFork = $0.supportsAgentFork == true }
                host.onSessionStateRequest = { .init(pairId: "", paneStates: [pane.paneId: pane], supportsAgentFork: true) }
                host.onCommand = { command in
                    switch command.command {
                    case .prepareAgentFork,
                         .forkAgentSession:
                        started = true
                        for await _ in gate {
                            break
                        }
                        replied = true
                        if preparing {
                            return .init(commandId: command.id, success: true, forkPreparation: .init(source: source, worktree: nil))
                        }
                        return .success(for: command.id, paneId: "%99")
                    case let .sendKeystroke(spec):
                        keys.append(spec.keystrokes)
                        return .success(for: command.id)
                    default:
                        Issue.record("Unexpected command")
                        return .failure(for: command.id, error: "Unexpected command")
                    }
                }
                await host.connect(serverURL: url, deviceId: "host", deviceName: "Host", username: "test", publicKey: hostEncryption.publicKey.base64EncodedString(), publicKeyId: hostEncryption.keyId)
                do {
                    await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                    try await waitUntil { host.isViewerConnected && supportsFork }
                    let request = Task {
                        if preparing {
                            return try await viewer.sendCommand(PrepareAgentFork(source: source), paneId: source.paneID).get()
                        }
                        return try await viewer.sendCommand(ForkAgentSession(source: source), paneId: source.paneID).get()
                    }
                    defer { request.cancel() }
                    try await waitUntil { started }
                    _ = try await viewer.sendCommand(SendKeystroke([.text("first")]), paneId: source.paneID).get()
                    _ = try await viewer.sendCommand(SendKeystroke([.text("second")]), paneId: source.paneID).get()
                    try await waitUntil { keys.count == 2 }
                    #expect(keys == [[.text("first")], [.text("second")]])
                    #expect(!replied, "Keyboard input must arrive before Fork finishes")
                    release.yield()
                    let response = try await request.value
                    #expect(response.success)
                    if preparing {
                        #expect(response.forkPreparation?.source == source)
                    } else {
                        #expect(response.paneId == "%99")
                    }
                    #expect(await relay.errors.isEmpty)
                    #expect(await relay.unexpectedTypes.isEmpty)
                } catch {
                    await viewer.disconnect()
                    await host.disconnect()
                    throw error
                }
                await viewer.disconnect()
                await host.disconnect()
            } catch {
                await app.server.shutdown()
                try await app.asyncShutdown()
                throw error
            }
            await app.server.shutdown()
            try await app.asyncShutdown()
        }
    }

    @Test
    func viewerDisconnectFreesSlotsBeforeOldIOFinishes() async throws {
        let uploadRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-wire-upload-\(UUID())")
        try FileManager.default.createDirectory(at: uploadRoot, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: uploadRoot) }
        let uploadID = UUID()
        try await TestAppVersionOverride.withVersion("3.1.51") {
            let relay = PhraseTestRelay()
            let app = try await Application.make(.testing)
            app.webSocket("api", "ws", maxFrameSize: .init(integerLiteral: RelayPayloadLimits.maxWebSocketFrameBytes)) { _, ws in
                ws.onBinary { ws, bytes in
                    let data = Data(bytes.readableBytesView)
                    Task { await relay.receive(data, from: ws) }
                }
                ws.onClose.whenComplete { _ in Task { await relay.closed(ws) } }
            }
            try await app.asyncBoot()
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            do {
                let port = try #require(app.http.server.shared.localAddress?.port)
                let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
                let hostEncryption = try await encryption(), viewerEncryption = try await encryption()
                let host = ConnectedViewer(
                    pairedViewer: .init(
                        id: "pair",
                        deviceName: "Viewer",
                        partnerPublicKey: viewerEncryption.publicKey.base64EncodedString(),
                        partnerPublicKeyId: viewerEncryption.keyId
                    ),
                    e2eeService: hostEncryption
                )
                let viewer = ViewerRelayClient()
                var waiters: [CheckedContinuation<Void, Never>] = []
                var finishedCancelled: [Bool] = []
                var finishedUploads: [(paneID: String, resourceSessionID: UUID?)] = []
                let uploadRoomID = UUID()
                let downloadsEnabled = LockIsolated(false)
                defer { for waiter in waiters {
                    waiter.resume()
                } }
                host.onFileUploadFinished = { paneID, resourceSessionID in
                    finishedUploads.append((paneID, resourceSessionID))
                }
                host.onSessionStateRequest = {
                    .init(
                        pairId: "",
                        paneStates: [:],
                        supportsFileBrowsing: true,
                        supportsFileDownloads: downloadsEnabled.value ? true : nil,
                        supportsFileUploads: downloadsEnabled.value ? true : nil
                    )
                }
                host.onCommand = { command in
                    if
                        case let .browseFiles(spec) = command.command,
                        case let .info(path) = spec.operation, path.hasPrefix("/old/") {
                        // Simulates I/O that cannot finish immediately on cancellation.
                        await withCheckedContinuation { waiters.append($0) }
                        finishedCancelled.append(Task.isCancelled)
                    }
                    if
                        case let .browseFiles(spec) = command.command,
                        case let .download(path, offset, revision) = spec.operation {
                        return .init(
                            commandId: command.id,
                            success: true,
                            fileBrowser: .chunk(.init(
                                path: path,
                                revision: revision,
                                offset: offset,
                                data: Data(repeating: 7, count: FileBrowserLimits.chunkBytes)
                            ))
                        )
                    }
                    return .success(for: command.id)
                }
                await host.connect(
                    serverURL: url,
                    deviceId: "host",
                    deviceName: "Host",
                    username: "test",
                    publicKey: hostEncryption.publicKey.base64EncodedString(),
                    publicKeyId: hostEncryption.keyId
                )
                do {
                    await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                    try await waitUntil { host.isViewerConnected && viewer.hostSupportsFileBrowsing }
                    let frameCount = await relay.encryptedFrames
                    let started = ContinuousClock.now
                    let unsupported = await viewer.sendCommand(BrowseFiles(.download(path: "/movie.mp4", offset: 0, revision: "1")), paneId: "%7")
                    if case .success = unsupported {
                        Issue.record("Legacy Host accepted a download")
                    }
                    #expect(ContinuousClock.now - started < .seconds(1))
                    #expect(await relay.encryptedFrames == frameCount, "Do not send a new enum case to an old Host")
                    let uploadBegin = BrowseFiles(.upload(.begin(id: uploadID, directory: uploadRoot.path, name: "file", size: 3)))
                    if case .success = await viewer.sendCommand(uploadBegin, paneId: "") {
                        Issue.record("Legacy Host accepted an upload")
                    }
                    #expect(await relay.encryptedFrames == frameCount)
                    downloadsEnabled.setValue(true)
                    await host.pushSessionState()
                    try await waitUntil { viewer.hostSupportsFileDownloads }
                    #expect(viewer.hostSupportsFileUploads)
                    #expect(try await viewer.sendCommand(uploadBegin, paneId: "").get().fileBrowser == .uploaded(offset: 0, path: nil))
                    let append = BrowseFiles(.upload(.append(id: uploadID, offset: 0, data: Data([1, 2]))))
                    #expect(try await viewer.sendCommand(append, paneId: "").get().fileBrowser == .uploaded(offset: 2, path: nil))
                    #expect(try FileManager.default.contentsOfDirectory(atPath: uploadRoot.path).count == 1)
                    let modern = await viewer.sendCommand(BrowseFiles(.download(path: "/movie.mp4", offset: 0, revision: "1")), paneId: "%7")
                    if case let .chunk(chunk) = try modern.get().fileBrowser {
                        #expect(chunk.data == Data(repeating: 7, count: FileBrowserLimits.chunkBytes))
                    } else {
                        Issue.record("Missing encrypted file chunk")
                    }
                    let requests = (0..<6).map { index in
                        Task { await viewer.sendCommand(BrowseFiles(.info(path: "/old/\(index)")), paneId: "%7", timeout: 5) }
                    }
                    try await waitUntil { waiters.count == 4 }
                    requests[0].cancel()
                    let cancelled = await requests[0].value
                    if case let .failure(error) = cancelled {
                        #expect(error is CancellationError)
                    } else {
                        Issue.record("Cancelled request unexpectedly succeeded")
                    }
                    requests[4].cancel()
                    if case let .failure(error) = await requests[4].value {
                        #expect(error is CancellationError)
                    } else {
                        Issue.record("A cancelled queued request reached the Host")
                    }
                    await viewer.disconnect()
                    #expect(!viewer.hostSupportsFileDownloads)
                    #expect(!viewer.hostSupportsFileUploads)
                    downloadsEnabled.setValue(false)
                    try await waitUntil { !host.isViewerConnected }
                    try await waitUntil { (try? FileManager.default.contentsOfDirectory(atPath: uploadRoot.path).isEmpty) == true }
                    #expect(host.state.isConnected, "This must exercise peer disconnect, not Host socket cleanup")
                    for request in requests {
                        _ = await request.value
                    }

                    await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                    try await waitUntil { host.isViewerConnected && viewer.hostSupportsFileBrowsing }
                    #expect(!viewer.hostSupportsFileDownloads)
                    let result = await viewer.sendCommand(BrowseFiles(.info(path: "/new")), paneId: "%7", timeout: 5)
                    #expect(try result.get().success, "Old requests must not retain the four slots after reconnect")
                    downloadsEnabled.setValue(true)
                    await host.pushSessionState()
                    try await waitUntil { viewer.hostSupportsFileUploads }
                    let oldUpload = await viewer.sendCommand(append, paneId: "")
                    if case .success = oldUpload {
                        Issue.record("Reconnected Host reused an old upload")
                    }
                    let newID = UUID(), content = Data([4, 5, 6])
                    let freshBegin = BrowseFiles(.upload(.begin(id: newID, directory: uploadRoot.path, name: "complete", size: content.count)), resourceSessionID: uploadRoomID)
                    #expect(try await viewer.sendCommand(freshBegin, paneId: "%7").get().success)
                    let freshAppend = BrowseFiles(.upload(.append(id: newID, offset: 0, data: content)), resourceSessionID: uploadRoomID)
                    #expect(try await viewer.sendCommand(freshAppend, paneId: "%7").get().success)
                    #expect(finishedUploads.isEmpty, "Begin and append chunks must not trigger room interaction")
                    let finish = BrowseFiles(.upload(.finish(id: newID, sha256: SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined())), resourceSessionID: uploadRoomID)
                    let savedPath = uploadRoot.appendingPathComponent("complete").path
                    #expect(try await viewer.sendCommand(finish, paneId: "%7").get().fileBrowser == .uploaded(offset: 3, path: savedPath))
                    try await waitUntil { finishedUploads.count == 1 }
                    #expect(finishedUploads.first?.paneID == "%7")
                    #expect(finishedUploads.first?.resourceSessionID == uploadRoomID)
                    #expect(try Data(contentsOf: URL(fileURLWithPath: savedPath)) == content)
                    #expect(finishedCancelled.isEmpty, "New work must enter before old I/O finishes")
                    let pending = waiters
                    waiters.removeAll()
                    for waiter in pending {
                        waiter.resume()
                    }
                    try await waitUntil { finishedCancelled.count == 4 }
                    #expect(finishedCancelled.allSatisfy { $0 })
                    #expect(await relay.errors.isEmpty)
                    #expect(await relay.unexpectedTypes.isEmpty)
                } catch {
                    await viewer.disconnect()
                    await host.disconnect()
                    throw error
                }
                await viewer.disconnect()
                await host.disconnect()
            } catch {
                await app.server.shutdown()
                try await app.asyncShutdown()
                throw error
            }
            await app.server.shutdown()
            try await app.asyncShutdown()
        }
    }

    #if os(macOS)
        @Test("Markdown galleries share the connection budget with existing file I/O", arguments: [1, 2])
        func markdownGalleriesOverlapFileIO(previewCount: Int) async throws {
            try await TestAppVersionOverride.withVersion("3.1.51") {
                let relay = PhraseTestRelay()
                let app = try await Application.make(.testing)
                app.webSocket("api", "ws", maxFrameSize: .init(integerLiteral: RelayPayloadLimits.maxWebSocketFrameBytes)) { _, ws in
                    ws.onBinary { ws, bytes in
                        let data = Data(bytes.readableBytesView)
                        Task { await relay.receive(data, from: ws) }
                    }
                }
                try await app.asyncBoot()
                try await app.server.start(address: .hostname("127.0.0.1", port: 0))
                do {
                    let port = try #require(app.http.server.shared.localAddress?.port)
                    let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
                    let hostEncryption = try await encryption(), viewerEncryption = try await encryption()
                    let host = ConnectedViewer(pairedViewer: .init(id: "pair", deviceName: "Viewer", partnerPublicKey: viewerEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: viewerEncryption.keyId), e2eeService: hostEncryption)
                    let connection = ViewerConnection(pairedDevice: .init(id: "pair", hostName: "Host", username: "test", partnerPublicKey: hostEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: hostEncryption.keyId), e2eeService: viewerEncryption)
                    let viewer = connection.relayClient
                    let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
                    let (busyGate, busyRelease) = AsyncStream<Void>.makeStream()
                    let (imagesGate, imagesRelease) = AsyncStream<Void>.makeStream()
                    defer { busyRelease.finish()
                        imagesRelease.finish()
                    }
                    var busyStarted = false, typed = false
                    var active = 0, peak = 0
                    var busyReplies = 0, missingRequests = 0
                    host.onSessionStateRequest = {
                        .init(pairId: "", paneStates: ["%7": .init(paneId: "%7", sessionName: "test", tmuxWindowId: "@1")], supportsFileBrowsing: true, supportsRepositoryFileLinks: true)
                    }
                    host.onCommand = { command in
                        if case .sendKeystroke = command.command {
                            typed = true
                            return .success(for: command.id)
                        }
                        guard case let .browseFiles(spec) = command.command else { return .failure(for: command.id, error: "Unexpected command") }
                        active += 1
                        peak = max(peak, active)
                        defer { active -= 1 }
                        if case .info("/busy") = spec.operation {
                            busyStarted = true
                            for await _ in busyGate { }
                            return .success(for: command.id)
                        }
                        if case .info("/missing") = spec.operation {
                            missingRequests += 1
                            return .failure(for: command.id, error: "Image missing")
                        }
                        for await _ in imagesGate { }
                        if previewCount == 2, case .info("/Host/docs/gallery0-0.png") = spec.operation, busyReplies == 0 {
                            busyReplies += 1
                            return .failure(for: command.id, error: FileBrowserLimits.busyError)
                        }
                        let files: FileBrowserResponse
                        switch spec.operation {
                        case let .repositoryInfo(path, _):
                            files = .info(.init(path: "/Host/" + path, name: "image.png", kind: .image, size: png.count, revision: "1"))
                        case let .info(path):
                            files = .info(.init(path: path, name: "image.png", kind: .image, size: png.count, revision: "1"))
                        case let .read(path, offset, revision):
                            files = .chunk(.init(path: path, revision: revision, offset: offset, data: png))
                        default:
                            return .failure(for: command.id, error: "Unexpected file operation")
                        }
                        return .init(commandId: command.id, success: true, fileBrowser: files)
                    }
                    await host.connect(serverURL: url, deviceId: "host", deviceName: "Host", username: "test", publicKey: hostEncryption.publicKey.base64EncodedString(), publicKeyId: hostEncryption.keyId)
                    do {
                        await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                        try await waitUntil { host.isViewerConnected && viewer.hostSupportsFileBrowsing }
                        let background = Task { await viewer.sendCommand(BrowseFiles(.info(path: "/busy")), paneId: "%7", timeout: 15) }
                        defer { background.cancel() }
                        try await waitUntil { busyStarted }
                        _ = NSApplication.shared
                        var renderers: [ArtifactWebRenderer] = []
                        var windows: [NSWindow] = []
                        defer {
                            for renderer in renderers {
                                renderer.stop()
                            }
                            for window in windows {
                                window.close()
                            }
                        }
                        let source = FileBrowserSource.remote(hostID: "pair", paneID: "%7", connection: connection)
                        let preview = TerminalArtifactPreview(link: .init(path: "docs/preview.md", paneID: "%7", hostID: "pair"), context: .init(pluginID: "codex", sessionID: "conversation", projectDirectory: "/Host"), source: source, path: "/Host/docs/preview.md")
                        for index in 0..<previewCount {
                            let renderer = ArtifactWebRenderer()
                            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
                            window.isReleasedWhenClosed = false
                            window.contentView = renderer.webView
                            window.orderBack(nil)
                            renderers.append(renderer)
                            windows.append(window)
                            let markdown = (0..<8).map { "![Image](gallery\(index)-\($0).png)" }.joined(separator: "\n")
                            renderer.load(content: markdown, kind: .markdown, dark: false, imageLoader: preview.loadDocumentImage)
                        }
                        try await waitUntil { active == 4 }
                        _ = try await viewer.sendCommand(SendKeystroke([.text("typing")]), paneId: "%7").get()
                        try await waitUntil { typed }
                        #expect(active == 4, "Keyboard input must bypass occupied file slots")
                        imagesRelease.finish()
                        try await waitUntil {
                            for renderer in renderers {
                                guard
                                    renderer.error == nil, renderer.isReady,
                                    (try? await renderer.webView.evaluateJavaScript("document.querySelectorAll('img').length === 8 && Array.from(document.querySelectorAll('img')).every(i => i.complete && i.naturalWidth > 0) && document.querySelectorAll('.markdown-error').length === 0")) as? Bool == true else { return false }
                            }
                            return true
                        }
                        #expect(peak == FileBrowserLimits.maximumConcurrentRequests)
                        #expect(active == 1, "All images should finish while the original operation is still in flight")
                        #expect(busyReplies == (previewCount == 2 ? 1 : 0))
                        if case .failure = await viewer.sendCommand(BrowseFiles(.info(path: "/missing")), paneId: "%7") { } else {
                            Issue.record("A missing image should remain a real failure")
                        }
                        #expect(missingRequests == 1, "Only an explicit pre-execution busy rejection may retry")
                        busyRelease.finish()
                        #expect(try await background.value.get().success)
                        #expect(await relay.errors.isEmpty)
                    } catch {
                        await viewer.disconnect()
                        await host.disconnect()
                        throw error
                    }
                    await viewer.disconnect()
                    await host.disconnect()
                } catch {
                    await app.server.shutdown()
                    try await app.asyncShutdown()
                    throw error
                }
                await app.server.shutdown()
                try await app.asyncShutdown()
            }
        }

        @Test("Slow directory listing runs on the Host file-request queue without head-of-line blocking other commands")
        func slowDirectoryListingDoesNotHeadOfLineBlockOtherCommands() async throws {
            try await TestAppVersionOverride.withVersion("3.1.51") {
                let relay = PhraseTestRelay()
                let app = try await Application.make(.testing)
                app.webSocket("api", "ws", maxFrameSize: .init(integerLiteral: RelayPayloadLimits.maxWebSocketFrameBytes)) { _, ws in
                    ws.onBinary { ws, bytes in
                        let data = Data(bytes.readableBytesView)
                        Task { await relay.receive(data, from: ws) }
                    }
                }
                try await app.asyncBoot()
                try await app.server.start(address: .hostname("127.0.0.1", port: 0))
                do {
                    let port = try #require(app.http.server.shared.localAddress?.port)
                    let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
                    let hostEncryption = try await encryption(), viewerEncryption = try await encryption()
                    let host = ConnectedViewer(pairedViewer: .init(
                        id: "pair", deviceName: "Viewer", partnerPublicKey: viewerEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: viewerEncryption.keyId
                    ), e2eeService: hostEncryption)
                    let connection = ViewerConnection(pairedDevice: .init(
                        id: "pair", hostName: "Host", username: "test", partnerPublicKey: hostEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: hostEncryption.keyId
                    ), e2eeService: viewerEncryption)
                    let viewer = connection.relayClient
                    let (slowGate, releaseSlow) = AsyncStream<Void>.makeStream()
                    defer { releaseSlow.finish() }
                    var slowStarted = false
                    var fastFinishedWhileSlowBlocked = false
                    host.onSessionStateRequest = {
                        .init(pairId: "", paneStates: [:], supportsDirectoryBrowsing: true)
                    }
                    host.onCommand = { command in
                        guard case let .listSessionDirectories(spec) = command.command else {
                            return .success(for: command.id)
                        }
                        if spec.path == "/Host/slow" {
                            slowStarted = true
                            for await _ in slowGate {
                                break
                            }
                            return .init(
                                commandId: command.id,
                                success: true,
                                directoryListing: .init(directory: "/Host/slow", parentDirectory: "/Host", isExactDirectory: true, entries: [])
                            )
                        }
                        fastFinishedWhileSlowBlocked = slowStarted
                        return .init(
                            commandId: command.id,
                            success: true,
                            directoryListing: .init(directory: spec.path, parentDirectory: "/Host", isExactDirectory: true, entries: [])
                        )
                    }
                    await host.connect(serverURL: url, deviceId: "host", deviceName: "Host", username: "test", publicKey: hostEncryption.publicKey.base64EncodedString(), publicKeyId: hostEncryption.keyId)
                    do {
                        await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                        try await waitUntil { host.isViewerConnected && viewer.isHostConnected }
                        let slowTask = Task {
                            await viewer.sendCommand(ListRoomDirectories(path: "/Host/slow"), paneId: "", timeout: 10)
                        }
                        try await waitUntil { slowStarted }
                        // A second directory lookup must overtake the stalled slow scan instead of blocking on RelayMessageInbox.
                        let fastResponse = try await viewer.sendCommand(ListRoomDirectories(path: "/Host/fast"), paneId: "", timeout: 10).get()
                        #expect(fastResponse.success)
                        #expect(fastResponse.directoryListing?.directory == "/Host/fast")
                        #expect(fastFinishedWhileSlowBlocked)
                        releaseSlow.finish()
                        let slowResponse = try await slowTask.value.get()
                        #expect(slowResponse.success)
                        #expect(slowResponse.directoryListing?.directory == "/Host/slow")
                    } catch {
                        await viewer.disconnect()
                        await host.disconnect()
                        throw error
                    }
                    await viewer.disconnect()
                    await host.disconnect()
                } catch {
                    await app.server.shutdown()
                    try await app.asyncShutdown()
                    throw error
                }
                await app.server.shutdown()
                try await app.asyncShutdown()
            }
        }

        @Test(
            "Hung directory scans coalesce on both Viewer and Host and never starve healthy directories, Files, or Fork before timeout",
            arguments: [false, true]
        )
        func hungDirectoryScansDoNotExhaustSharedFileRequests(expandedConcurrency: Bool) async throws {
            try await TestAppVersionOverride.withVersion("3.1.51") {
                let relay = PhraseTestRelay()
                let app = try await Application.make(.testing)
                app.webSocket("api", "ws", maxFrameSize: .init(integerLiteral: RelayPayloadLimits.maxWebSocketFrameBytes)) { _, ws in
                    ws.onBinary { ws, bytes in
                        let data = Data(bytes.readableBytesView)
                        Task { await relay.receive(data, from: ws) }
                    }
                }
                try await app.asyncBoot()
                try await app.server.start(address: .hostname("127.0.0.1", port: 0))
                do {
                    let port = try #require(app.http.server.shared.localAddress?.port)
                    let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
                    let hostEncryption = try await encryption(), viewerEncryption = try await encryption()
                    let host = ConnectedViewer(pairedViewer: .init(
                        id: "pair", deviceName: "Viewer", partnerPublicKey: viewerEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: viewerEncryption.keyId
                    ), e2eeService: hostEncryption)
                    let tmux = TmuxService(tmuxPath: "/must/not/run")
                    let controls = TmuxControlClientManager(tmuxPath: "/must/not/run")
                    let panes = PaneStreamManager(tmuxService: tmux, controlClientManager: controls)
                    let connections = HostTerminalConnections()
                    let streams = TerminalStreamService(streamSender: connections, paneStreamManager: panes)
                    let executor = TmuxCommandExecutor(tmuxService: tmux)
                    host.configureTerminalRuntime(streams, executor: executor, connections: connections)

                    let connection = ViewerConnection(pairedDevice: .init(
                        id: "pair", hostName: "Host", username: "test", partnerPublicKey: hostEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: hostEncryption.keyId
                    ), e2eeService: viewerEncryption)
                    let viewer = connection.relayClient

                    let forkSource = try #require(AgentForkSource(pane: .init(
                        paneId: "%1",
                        sessionName: "fixture",
                        currentPath: "/Host/repo",
                        agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle),
                        claudeSessionID: UUID().uuidString
                    )))

                    var hungInvocationCounts: [String: Int] = [:]
                    var cancelledHungScans = 0
                    host.onSessionStateRequest = {
                        .init(
                            pairId: "",
                            paneStates: [:],
                            supportsDirectoryBrowsing: true,
                            supportsFileBrowsing: true,
                            fileRequestConcurrencyLimit: expandedConcurrency ? FileBrowserLimits.expandedConcurrentRequests : nil
                        )
                    }
                    host.onCommand = { command in
                        switch command.command {
                        case let .listSessionDirectories(spec):
                            if spec.path.hasPrefix("/mnt/hung") {
                                hungInvocationCounts[spec.path, default: 0] += 1
                                do {
                                    try await Task.sleep(for: .seconds(30))
                                } catch {
                                    cancelledHungScans += 1
                                    return nil
                                }
                            }
                            return .init(
                                commandId: command.id,
                                success: true,
                                directoryListing: .init(directory: spec.path, parentDirectory: "/", isExactDirectory: true, entries: [])
                            )
                        case .browseFiles:
                            return .init(
                                commandId: command.id,
                                success: true,
                                fileBrowser: .listing(.init(directory: "/Host/files", homeDirectory: "/Host", entries: [], nextOffset: nil, revision: "1"))
                            )
                        case .prepareAgentFork:
                            return .init(
                                commandId: command.id,
                                success: true,
                                forkPreparation: .init(source: forkSource, worktree: nil)
                            )
                        default:
                            return .success(for: command.id)
                        }
                    }

                    await host.connect(serverURL: url, deviceId: "host", deviceName: "Host", username: "test", publicKey: hostEncryption.publicKey.base64EncodedString(), publicKeyId: hostEncryption.keyId)
                    do {
                        await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                        try await waitUntil { host.isViewerConnected && viewer.isHostConnected && viewer.hostSupportsFileBrowsing }

                        // Six rapid refreshes (cancel after send + resend) with real 10s timeouts must coalesce
                        // onto 1 Viewer directory slot and 1 Host scan without touching shared fileRequests.
                        var lastRefreshTask: Task<Result<CommandResponseMessage, Error>, Never>?
                        defer { lastRefreshTask?.cancel() }
                        for attempt in 1...6 {
                            let task = Task {
                                await viewer.sendCommand(ListRoomDirectories(path: "/mnt/hung"), paneId: "", timeout: 10)
                            }
                            if attempt == 1 {
                                try await waitUntil { hungInvocationCounts["/mnt/hung"] == 1 }
                            } else {
                                try await Task.sleep(for: .milliseconds(25))
                            }
                            if attempt < 6 {
                                task.cancel()
                                _ = await task.value
                            } else {
                                lastRefreshTask = task
                            }
                        }
                        #expect(hungInvocationCounts["/mnt/hung"] == 1)

                        // Healthy directory, Files, and Fork must all finish well BEFORE the 10s hung timeout.
                        let phase1Start = ContinuousClock.now
                        let healthyDir = try await viewer.sendCommand(ListRoomDirectories(path: "/Host/healthy"), paneId: "", timeout: 2).get()
                        #expect(healthyDir.directoryListing?.directory == "/Host/healthy")

                        let files = try await viewer.sendCommand(BrowseFiles(.list(path: "/Host/files", offset: 0, includeHidden: false)), paneId: "", timeout: 2).get()
                        #expect(files.success)

                        let forkPrep = try await viewer.sendCommand(PrepareAgentFork(source: forkSource), paneId: "%1", timeout: 2).get()
                        #expect(forkPrep.forkPreparation?.source == forkSource)
                        #expect(phase1Start.duration(to: .now) < .seconds(2))
                        #expect(cancelledHungScans == 0)

                        // Fill the remaining 3 directory slots (total 4 distinct hung paths, all 10s timeout),
                        // cancelling each on Viewer after Host admits it so all 4 directory slots stay held.
                        lastRefreshTask?.cancel()
                        for index in 1...3 {
                            let path = "/mnt/hung-\(index)"
                            let task = Task {
                                await viewer.sendCommand(ListRoomDirectories(path: path), paneId: "", timeout: 10)
                            }
                            try await waitUntil { hungInvocationCounts[path] == 1 }
                            task.cancel()
                            _ = await task.value
                        }

                        // Even with all 4 directory slots full on both Viewer and Host (10s timeouts still active),
                        // Files and Fork complete immediately without waiting for directory timeouts.
                        let phase2Start = ContinuousClock.now
                        let filesWhileFull = try await viewer.sendCommand(BrowseFiles(.list(path: "/Host/files", offset: 0, includeHidden: false)), paneId: "", timeout: 2).get()
                        #expect(filesWhileFull.success)
                        let forkWhileFull = try await viewer.sendCommand(PrepareAgentFork(source: forkSource), paneId: "%1", timeout: 2).get()
                        #expect(forkWhileFull.forkPreparation?.source == forkSource)
                        #expect(phase2Start.duration(to: .now) < .seconds(2))
                        #expect(cancelledHungScans == 0)
                    } catch {
                        await viewer.disconnect()
                        await host.disconnect()
                        throw error
                    }
                    await viewer.disconnect()
                    await host.disconnect()
                } catch {
                    await app.server.shutdown()
                    try await app.asyncShutdown()
                    throw error
                }
                await app.server.shutdown()
                try await app.asyncShutdown()
            }
        }

        @Test("Expired hung directory scans cancel on readDeadline and recover without reconnecting")
        func expiredHungDirectoryScansReleaseHostSlotsWithoutReconnect() async throws {
            try await TestAppVersionOverride.withVersion("3.1.51") {
                let relay = PhraseTestRelay()
                let app = try await Application.make(.testing)
                app.webSocket("api", "ws", maxFrameSize: .init(integerLiteral: RelayPayloadLimits.maxWebSocketFrameBytes)) { _, ws in
                    ws.onBinary { ws, bytes in
                        let data = Data(bytes.readableBytesView)
                        Task { await relay.receive(data, from: ws) }
                    }
                }
                try await app.asyncBoot()
                try await app.server.start(address: .hostname("127.0.0.1", port: 0))
                do {
                    let port = try #require(app.http.server.shared.localAddress?.port)
                    let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
                    let hostEncryption = try await encryption(), viewerEncryption = try await encryption()
                    let host = ConnectedViewer(pairedViewer: .init(
                        id: "pair", deviceName: "Viewer", partnerPublicKey: viewerEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: viewerEncryption.keyId
                    ), e2eeService: hostEncryption)
                    let tmux = TmuxService(tmuxPath: "/must/not/run")
                    let controls = TmuxControlClientManager(tmuxPath: "/must/not/run")
                    let panes = PaneStreamManager(tmuxService: tmux, controlClientManager: controls)
                    let connections = HostTerminalConnections()
                    let streams = TerminalStreamService(streamSender: connections, paneStreamManager: panes)
                    let executor = TmuxCommandExecutor(tmuxService: tmux)
                    host.configureTerminalRuntime(streams, executor: executor, connections: connections)

                    let connection = ViewerConnection(pairedDevice: .init(
                        id: "pair", hostName: "Host", username: "test", partnerPublicKey: hostEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: hostEncryption.keyId
                    ), e2eeService: viewerEncryption)
                    let viewer = connection.relayClient

                    var hungInvocationCounts: [String: Int] = [:]
                    var cancelledHungScans = 0
                    host.onSessionStateRequest = {
                        .init(pairId: "", paneStates: [:], supportsDirectoryBrowsing: true)
                    }
                    host.onCommand = { command in
                        guard case let .listSessionDirectories(spec) = command.command else {
                            return .success(for: command.id)
                        }
                        if spec.path.hasPrefix("/mnt/hung") {
                            hungInvocationCounts[spec.path, default: 0] += 1
                            do {
                                try await Task.sleep(for: .seconds(30))
                            } catch {
                                cancelledHungScans += 1
                                return nil
                            }
                        }
                        return .init(
                            commandId: command.id,
                            success: true,
                            directoryListing: .init(directory: spec.path, parentDirectory: "/", isExactDirectory: true, entries: [])
                        )
                    }

                    await host.connect(serverURL: url, deviceId: "host", deviceName: "Host", username: "test", publicKey: hostEncryption.publicKey.base64EncodedString(), publicKeyId: hostEncryption.keyId)
                    do {
                        await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                        try await waitUntil { host.isViewerConnected && viewer.isHostConnected }

                        for index in 1...4 {
                            let path = "/mnt/hung-\(index)"
                            let task = Task {
                                await viewer.sendCommand(ListRoomDirectories(path: path), paneId: "", timeout: 0.3)
                            }
                            try await waitUntil { hungInvocationCounts[path] == 1 }
                            task.cancel()
                            _ = await task.value
                        }

                        try await waitUntil { cancelledHungScans == 4 }
                        let recovered = try await viewer.sendCommand(ListRoomDirectories(path: "/Host/after-timeout"), paneId: "", timeout: 2).get()
                        #expect(recovered.directoryListing?.directory == "/Host/after-timeout")
                    } catch {
                        await viewer.disconnect()
                        await host.disconnect()
                        throw error
                    }
                    await viewer.disconnect()
                    await host.disconnect()
                } catch {
                    await app.server.shutdown()
                    try await app.asyncShutdown()
                    throw error
                }
                await app.server.shutdown()
                try await app.asyncShutdown()
            }
        }

        @Test("Six uncancelled same-path directory requests share one Host scan and overflow rejects explicitly without silent drops")
        func samePathDirectoryCoalescingRepliesToAllAndRejectsOverflowExplicitly() async throws {
            // Direct queue check: overflow rejects explicitly (returns false) and never drops earlier waiters.
            let queue = DirectoryListingCommandQueue(limit: 4, maxWaitersPerKey: 2)
            let spec = ListRoomDirectories(path: "/Host/shared")
            let (unitGate, releaseUnit) = AsyncStream<Void>.makeStream()
            defer { releaseUnit.finish() }
            var unitExecutions = 0
            var receivedIDs: [UUID] = []
            let first = CommandMessage(paneId: "", command: spec.commandType)
            let second = CommandMessage(paneId: "", command: spec.commandType)
            let overflow = CommandMessage(paneId: "", command: spec.commandType)
            let admittedFirst = queue.enqueue(first, spec: spec, deadline: .now + .seconds(5), execute: { command in
                unitExecutions += 1
                for await _ in unitGate {
                    break
                }
                return CommandResponseMessage(
                    commandId: command.id,
                    success: true,
                    directoryListing: .init(directory: "/Host/shared", parentDirectory: "/Host", isExactDirectory: true, entries: [])
                )
            }, reply: { receivedIDs.append($0.commandId) })
            let admittedSecond = queue.enqueue(second, spec: spec, deadline: .now + .seconds(5), execute: { _ in
                Issue.record("Coalesced second waiter must not start a duplicate scan")
                return nil
            }, reply: { receivedIDs.append($0.commandId) })
            let admittedOverflow = queue.enqueue(overflow, spec: spec, deadline: .now + .seconds(5), execute: { _ in
                Issue.record("Rejected overflow waiter must not start a scan")
                return nil
            }, reply: { _ in
                Issue.record("Rejected overflow waiter must not receive a coalesced reply")
            })
            #expect(admittedFirst)
            #expect(admittedSecond)
            #expect(!admittedOverflow)
            try await waitUntil { unitExecutions == 1 }
            releaseUnit.finish()
            try await waitUntil { receivedIDs.count == 2 }
            #expect(receivedIDs == [first.id, second.id])

            // End-to-end check: 6 concurrent uncancelled requests for the same path share 1 Host scan and all 6 succeed.
            try await TestAppVersionOverride.withVersion("3.1.51") {
                let relay = PhraseTestRelay()
                let app = try await Application.make(.testing)
                app.webSocket("api", "ws", maxFrameSize: .init(integerLiteral: RelayPayloadLimits.maxWebSocketFrameBytes)) { _, ws in
                    ws.onBinary { ws, bytes in
                        let data = Data(bytes.readableBytesView)
                        Task { await relay.receive(data, from: ws) }
                    }
                }
                try await app.asyncBoot()
                try await app.server.start(address: .hostname("127.0.0.1", port: 0))
                do {
                    let port = try #require(app.http.server.shared.localAddress?.port)
                    let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
                    let hostEncryption = try await encryption(), viewerEncryption = try await encryption()
                    let host = ConnectedViewer(pairedViewer: .init(
                        id: "pair", deviceName: "Viewer", partnerPublicKey: viewerEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: viewerEncryption.keyId
                    ), e2eeService: hostEncryption)
                    let tmux = TmuxService(tmuxPath: "/must/not/run")
                    let controls = TmuxControlClientManager(tmuxPath: "/must/not/run")
                    let panes = PaneStreamManager(tmuxService: tmux, controlClientManager: controls)
                    let connections = HostTerminalConnections()
                    let streams = TerminalStreamService(streamSender: connections, paneStreamManager: panes)
                    let executor = TmuxCommandExecutor(tmuxService: tmux)
                    host.configureTerminalRuntime(streams, executor: executor, connections: connections)

                    let connection = ViewerConnection(pairedDevice: .init(
                        id: "pair", hostName: "Host", username: "test", partnerPublicKey: hostEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: hostEncryption.keyId
                    ), e2eeService: viewerEncryption)
                    let viewer = connection.relayClient

                    let (scanGate, releaseScan) = AsyncStream<Void>.makeStream()
                    defer { releaseScan.finish() }
                    var hostScanCount = 0
                    host.onSessionStateRequest = {
                        .init(
                            pairId: "",
                            paneStates: [:],
                            supportsDirectoryBrowsing: true,
                            fileRequestConcurrencyLimit: FileBrowserLimits.expandedConcurrentRequests
                        )
                    }
                    host.onCommand = { command in
                        guard case let .listSessionDirectories(spec) = command.command else {
                            return .success(for: command.id)
                        }
                        hostScanCount += 1
                        for await _ in scanGate {
                            break
                        }
                        return .init(
                            commandId: command.id,
                            success: true,
                            directoryListing: .init(directory: spec.path, parentDirectory: "/Host", isExactDirectory: true, entries: [])
                        )
                    }

                    await host.connect(serverURL: url, deviceId: "host", deviceName: "Host", username: "test", publicKey: hostEncryption.publicKey.base64EncodedString(), publicKeyId: hostEncryption.keyId)
                    do {
                        await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                        try await waitUntil { host.isViewerConnected && viewer.isHostConnected }

                        let tasks = (0..<6).map { _ in
                            Task {
                                await viewer.sendCommand(ListRoomDirectories(path: "/Host/shared"), paneId: "", timeout: 5)
                            }
                        }
                        try await waitUntil { hostScanCount == 1 }
                        try await Task.sleep(for: .milliseconds(80))
                        #expect(hostScanCount == 1)

                        releaseScan.finish()
                        for task in tasks {
                            let response = try await task.value.get()
                            #expect(response.success)
                            #expect(response.directoryListing?.directory == "/Host/shared")
                        }
                        #expect(hostScanCount == 1)
                    } catch {
                        releaseScan.finish()
                        await viewer.disconnect()
                        await host.disconnect()
                        throw error
                    }
                    await viewer.disconnect()
                    await host.disconnect()
                } catch {
                    await app.server.shutdown()
                    try await app.asyncShutdown()
                    throw error
                }
                await app.server.shutdown()
                try await app.asyncShutdown()
            }
        }

        @Test("Slow ordinary commands on HostTerminalConnection do not head-of-line block directory listings")
        func slowOrdinaryCommandDoesNotHeadOfLineBlockDirectoryListing() async throws {
            try await TestAppVersionOverride.withVersion("3.1.51") {
                let relay = PhraseTestRelay()
                let app = try await Application.make(.testing)
                app.webSocket("api", "ws", maxFrameSize: .init(integerLiteral: RelayPayloadLimits.maxWebSocketFrameBytes)) { _, ws in
                    ws.onBinary { ws, bytes in
                        let data = Data(bytes.readableBytesView)
                        Task { await relay.receive(data, from: ws) }
                    }
                }
                try await app.asyncBoot()
                try await app.server.start(address: .hostname("127.0.0.1", port: 0))
                do {
                    let port = try #require(app.http.server.shared.localAddress?.port)
                    let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
                    let hostEncryption = try await encryption(), viewerEncryption = try await encryption()
                    let host = ConnectedViewer(pairedViewer: .init(
                        id: "pair", deviceName: "Viewer", partnerPublicKey: viewerEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: viewerEncryption.keyId
                    ), e2eeService: hostEncryption)
                    let tmux = TmuxService(tmuxPath: "/must/not/run")
                    let controls = TmuxControlClientManager(tmuxPath: "/must/not/run")
                    let panes = PaneStreamManager(tmuxService: tmux, controlClientManager: controls)
                    let connections = HostTerminalConnections()
                    let streams = TerminalStreamService(streamSender: connections, paneStreamManager: panes)
                    let executor = TmuxCommandExecutor(tmuxService: tmux)
                    host.configureTerminalRuntime(streams, executor: executor, connections: connections)

                    let connection = ViewerConnection(pairedDevice: .init(
                        id: "pair", hostName: "Host", username: "test", partnerPublicKey: hostEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: hostEncryption.keyId
                    ), e2eeService: viewerEncryption)
                    let viewer = connection.relayClient

                    var currentRelease: AsyncStream<Void>.Continuation?
                    var blockedCommandID: UUID?
                    var finishedCommandIDs: Set<UUID> = []
                    host.onSessionStateRequest = {
                        .init(pairId: "", paneStates: [:], supportsDirectoryBrowsing: true)
                    }
                    host.onCommand = { command in
                        if case let .listSessionDirectories(spec) = command.command {
                            return .init(
                                commandId: command.id,
                                success: true,
                                directoryListing: .init(directory: spec.path, parentDirectory: "/Host", isExactDirectory: true, entries: [])
                            )
                        }
                        let (gate, release) = AsyncStream<Void>.makeStream()
                        currentRelease = release
                        blockedCommandID = command.id
                        for await _ in gate {
                            break
                        }
                        finishedCommandIDs.insert(command.id)
                        return .success(for: command.id)
                    }

                    await host.connect(serverURL: url, deviceId: "host", deviceName: "Host", username: "test", publicKey: hostEncryption.publicKey.base64EncodedString(), publicKeyId: hostEncryption.keyId)
                    do {
                        await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                        try await waitUntil { host.isViewerConnected && viewer.isHostConnected }

                        let ordinaryCommands: [(String, @MainActor () async -> Result<CommandResponseMessage, Error>)] = [
                            ("createTmuxSession", {
                                await viewer.sendCommand(
                                    CreateTmuxSession(sessionName: "slow-room", width: 80, height: 24, workingDirectory: "/Host"),
                                    paneId: "",
                                    timeout: 10
                                )
                            }),
                            ("checkRunningProcesses", {
                                await viewer.sendCommand(CheckRunningProcesses(target: .session("slow-room")), paneId: "", timeout: 10)
                            }),
                            ("sendDroppedFiles", {
                                await viewer.sendCommand(SendDroppedFiles(files: [.init(name: "drop.txt", data: Data("hi".utf8))]), paneId: "%1", timeout: 10)
                            }),
                        ]

                        for (label, sendOrdinary) in ordinaryCommands {
                            blockedCommandID = nil
                            let slowTask = Task { await sendOrdinary() }
                            try await waitUntil { blockedCommandID != nil }
                            let stalledID = try #require(blockedCommandID)

                            // Directory listing must overtake the blocked ordinary command on HostTerminalConnection.
                            let dirResponse = try await viewer.sendCommand(
                                ListRoomDirectories(path: "/Host/\(label)"),
                                paneId: "",
                                timeout: 5
                            ).get()
                            #expect(dirResponse.success)
                            #expect(dirResponse.directoryListing?.directory == "/Host/\(label)")
                            #expect(!finishedCommandIDs.contains(stalledID))

                            currentRelease?.finish()
                            currentRelease = nil
                            let slowResponse = try await slowTask.value.get()
                            #expect(slowResponse.success)
                            #expect(finishedCommandIDs.contains(stalledID))
                        }
                    } catch {
                        currentRelease?.finish()
                        await viewer.disconnect()
                        await host.disconnect()
                        throw error
                    }
                    await viewer.disconnect()
                    await host.disconnect()
                } catch {
                    await app.server.shutdown()
                    try await app.asyncShutdown()
                    throw error
                }
                await app.server.shutdown()
                try await app.asyncShutdown()
            }
        }
    #endif

    private func connect(_ viewer: ViewerRelayClient, url: URL, encryption: E2EEService, hostEncryption: E2EEService) async {
        await viewer.connect(
            serverURL: url,
            pairId: "pair",
            deviceId: "viewer",
            deviceName: "Viewer",
            publicKey: encryption.publicKey.base64EncodedString(),
            publicKeyId: encryption.keyId,
            e2eeService: encryption,
            partnerPublicKey: hostEncryption.publicKey.base64EncodedString(),
            partnerPublicKeyId: hostEncryption.keyId
        )
    }

    private func encryption() async throws -> E2EEService {
        try await withDependencies { $0[SecretsService.self] = .inMemory() } operation: { try await E2EEService() }
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let met = await condition()
        try #require(met, "File-request connection state did not converge")
    }
}
