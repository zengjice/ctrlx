import AppKit
import ConcurrencyExtras
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import DependenciesTestSupport
import SwiftUI
import Testing
import Vapor
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized, .dependency(SecretsService.inMemory()), .dependency(RelayCredentials.inMemory()), .dependency(PreferencesService.inMemory()), .dependency(\.continuousClock, ContinuousClock()))
struct RemoteTerminalRetentionTransportTests {
    @Test("A-B-A reuses the live terminal and does not send another bootstrap request", arguments: [false, true])
    func returningToLiveTerminal(retaining: Bool) async throws {
        _ = NSApplication.shared
        try await TestAppVersionOverride.withVersion("3.1.51") {
            let relay = PhraseTestRelay()
            let app = try await Application.make(.testing)
            app.webSocket("api", "ws") { _, socket in
                socket.onBinary { socket, bytes in
                    let data = Data(bytes.readableBytesView)
                    Task { await relay.receive(data, from: socket) }
                }
                socket.onClose.whenComplete { _ in Task { await relay.closed(socket) } }
            }
            try await app.asyncBoot()
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let hostCrypto = try await E2EEService(), viewerCrypto = try await E2EEService()
            let host = ConnectedViewer(pairedViewer: .init(id: "retention-pair", deviceName: "Viewer", partnerPublicKey: viewerCrypto.publicKey.base64EncodedString(), partnerPublicKeyId: viewerCrypto.keyId), e2eeService: hostCrypto)
            let connection = ViewerConnection(pairedDevice: .init(id: "retention-pair", hostName: "Host", username: "test", partnerPublicKey: hostCrypto.publicKey.base64EncodedString(), partnerPublicKeyId: hostCrypto.keyId), e2eeService: viewerCrypto)
            let cache = RemoteTerminalViewCache(capacity: retaining ? 2 : 0)
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 800, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let settings = AppSettings()
            func root(_ pane: String?) -> AnyView {
                guard let pane else { return AnyView(EmptyView()) }
                return AnyView(RemoteTerminalContainerView(paneId: pane, hostName: "Host", connection: connection, settings: settings, showStatusBar: false, autoFocus: false)
                    .id(pane).environment(\.remoteTerminalViewCache, cache))
            }
            let hosting = NSHostingView(rootView: root(nil))
            window.contentView = hosting
            var starts: [String: Int] = [:], stops = 0, leases: [String: UUID] = [:], inputs: [String: Data] = [:]
            let scope = WorkspaceIdentityScope(hostID: UUID(), serverID: "private-retention-server")
            let session = UUID()
            let panes = ["%1", "%2"].map { id in
                PaneState(paneId: id, sessionName: "private", tmuxWindowId: "@\(id.dropFirst())", workspaceIdentity: .init(serverID: scope.serverID ?? "", sessionID: session, windowID: UUID(), paneID: UUID()))
            }
            host.onSessionStateRequest = {
                .init(pairId: "retention-pair", paneStates: Dictionary(uniqueKeysWithValues: panes.map { ($0.paneId, $0) }), workspaceIdentity: scope, hasAuthoritativePaneSnapshot: true, supportsWorkspaceInputIdentity: true, supportsTerminalStreamIdentity: true)
            }
            host.onCommand = { [weak host] command in
                switch command.command {
                case let .startTerminalStream(spec):
                    starts[command.paneId, default: 0] += 1
                    leases[command.paneId] = spec.leaseId
                    await host?.sendTerminalStream(.init(paneId: command.paneId, updateType: .initialState(.init(width: 80, height: 24, content: Data("Ready \(command.paneId)".utf8))), leaseId: spec.leaseId))
                case .stopTerminalStream: stops += 1
                case let .sendRawInput(spec): inputs[command.paneId, default: Data()].append(spec.data ?? Data())
                default: return .failure(for: command.id, error: "Unexpected test command")
                }
                return .success(for: command.id)
            }
            do {
                let port = try #require(app.http.server.shared.localAddress?.port)
                let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
                await host.connect(serverURL: url, deviceId: "host", deviceName: "Host", username: "test", publicKey: hostCrypto.publicKey.base64EncodedString(), publicKeyId: hostCrypto.keyId)
                await connection.connect(serverURL: url, deviceId: "viewer", deviceName: "Viewer", publicKey: viewerCrypto.publicKey.base64EncodedString(), publicKeyId: viewerCrypto.keyId)
                try await wait { RemoteTerminalRetentionKey.current(connection: connection, paneID: "%1") != nil }
                hosting.rootView = root("%1")
                hosting.layoutSubtreeIfNeeded()
                try await wait { terminal(hosting)?.isHidden == false }
                let original = try #require(terminal(hosting))
                let staleInputCallback = original.onRawInput
                hosting.rootView = root("%2")
                hosting.layoutSubtreeIfNeeded()
                try await wait { cache.count == (retaining ? 1 : 0) && terminal(hosting)?.isHidden == false && terminal(hosting) !== original }
                #expect(original.onInput == nil && original.voiceInputEndpoint == nil)
                staleInputCallback?(Data("must-not-send-while-hidden".utf8))
                try await Task.sleep(for: .milliseconds(50))
                #expect(inputs.isEmpty)
                if retaining {
                    let lease = try #require(leases["%1"])
                    await host.sendTerminalStream(.init(paneId: "%1", updateType: .dataChunk(.init(data: Data("\r\nUPDATED_WHILE_CACHED".utf8))), leaseId: lease))
                    try await wait { VoiceInputContext.recentTerminalText(original.getTerminal())?.contains("UPDATED_WHILE_CACHED") == true }
                }
                hosting.rootView = root("%1")
                hosting.layoutSubtreeIfNeeded()
                try await wait { terminal(hosting)?.isHidden == false }
                #expect((terminal(hosting) === original) == retaining)
                #expect(starts == ["%1": retaining ? 1 : 2, "%2": 1])
                if !retaining {
                    try await wait { stops == 2 }
                }
                #expect(stops == (retaining ? 0 : 2))
                #expect(terminal(hosting)?.onInput != nil)
                terminal(hosting)?.onRawInput?(Data("typed-after-return".utf8))
                try await wait { inputs["%1"] == Data("typed-after-return".utf8) }
                #expect(inputs["%2"] == nil)
                print("Private A-B-A: retaining=\(retaining), startRequests=\(starts.values.reduce(0, +)), stopRequests=\(stops), sameNativeView=\(terminal(hosting) === original)")
                hosting.rootView = root(nil)
                hosting.layoutSubtreeIfNeeded()
                await Task.megaYield()
                cache.removeAll()
                await connection.disconnect()
                await host.disconnect()
            } catch {
                hosting.rootView = root(nil)
                hosting.layoutSubtreeIfNeeded()
                cache.removeAll()
                await connection.disconnect()
                await host.disconnect()
                window.contentView = nil
                window.close()
                await app.server.shutdown()
                try await app.asyncShutdown()
                throw error
            }
            window.contentView = nil
            window.close()
            await app.server.shutdown()
            try await app.asyncShutdown()
        }
    }

    private func terminal(_ view: NSView) -> InteractiveTerminalView? {
        if let terminal = view as? InteractiveTerminalView {
            return terminal
        }
        return view.subviews.lazy.compactMap { terminal($0) }.first
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }
}
