import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import DependenciesTestSupport
import Foundation
import Testing
import CtrlxLoopbackTestSupport
@testable import CtrlxServerCore

@MainActor
@Suite("Quick phrases over real encrypted WebSockets", .serialized, .dependency(SecretsService.inMemory()), .dependency(RelayCredentials.inMemory()))
struct QuickPhraseSyncTransportTests {
    @Test("Host and shared iOS/Mac viewer exchange libraries with saved or newly learned keys", arguments: [true, false])
    func transport(keysKnown: Bool) async throws {
        // SPM's test runner has no CFBundleShortVersionString. Use the existing
        // E2E override so the real clients' compatibility gate remains enabled.
        try await TestAppVersionOverride.withVersion("3.1.51") {
            let relay = PhraseTestRelay()
            let server = try await LoopbackWebSocketServer.start { ws in
                ws.onBinary { ws, data in
                    Task { await relay.receive(data, from: ws) }
                }
                ws.onClose { ws in Task { await relay.closed(ws) } }
            }
            defer { server.stop() }
            do {
                let url = try #require(URL(string: "ws://127.0.0.1:\(server.port)"))
                let hostEncryption = try await encryption(), viewerEncryption = try await encryption()
                let hostStore = library(), viewerStore = library()
                hostStore.updateSyncPairings([.init(pairID: "pair", name: "Viewer", publicKey: keysKnown ? viewerEncryption.publicKey.base64EncodedString() : "")])
                viewerStore.updateSyncPairings([.init(pairID: "pair", name: "Host", publicKey: keysKnown ? hostEncryption.publicKey.base64EncodedString() : "")])
                try hostStore.add("Mac-only secret")
                try viewerStore.add("iPhone-only secret")
                let host = ConnectedViewer(
                    pairedViewer: .init(
                        id: "pair",
                        deviceName: "Viewer",
                        partnerPublicKey: keysKnown ? viewerEncryption.publicKey.base64EncodedString() : "",
                        partnerPublicKeyId: keysKnown ? viewerEncryption.keyId : ""
                    ),
                    e2eeService: hostEncryption
                )
                let viewer = ViewerRelayClient()
                host.configureQuickPhraseSync(store: hostStore)
                viewer.configureQuickPhraseSync(store: viewerStore, pairID: "pair")
                host.onPartnerKeyReceived = { publicKey, _ in
                    hostStore.updateSyncPairings([.init(pairID: "pair", name: "Viewer", publicKey: publicKey)])
                }
                viewer.onPartnerKeyReceived = { publicKey, _ in
                    viewerStore.updateSyncPairings([.init(pairID: "pair", name: "Host", publicKey: publicKey)])
                }
                await host.connect(
                    serverURL: url,
                    deviceId: "host",
                    deviceName: "Host",
                    username: "test",
                    publicKey: hostEncryption.publicKey.base64EncodedString(),
                    publicKeyId: hostEncryption.keyId
                )
                await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                do {
                    try await waitUntil { host.isViewerConnected && viewer.isHostConnected }
                    #expect(hostStore.phrases.count == 1)
                    #expect(viewerStore.phrases.count == 1)
                    hostStore.setSyncEnabled(true, for: "pair")
                    viewerStore.setSyncEnabled(true, for: "pair")
                    try await waitUntil { hostStore.phrases.count == 2 && hostStore.phrases == viewerStore.phrases }
                    #expect(hostStore.syncStatus(for: hostStore.syncDevices[0].id) == .ready)
                    #expect(viewerStore.syncStatus(for: viewerStore.syncDevices[0].id) == .ready)
                    try viewerStore.add("live addition")
                    try await waitUntil { hostStore.phrases.count == 3 }
                    try viewerStore.move(viewerStore.phrases[0].id, to: viewerStore.phrases[2].id)
                    try await waitUntil { hostStore.ordering != nil && hostStore.phrases == viewerStore.phrases }
                    #expect(hostStore.ordering == viewerStore.ordering)
                    try viewerStore.update(viewerStore.phrases[1], text: "edited on iPhone")
                    try await waitUntil {
                        hostStore.phrases[1].text == "edited on iPhone" && hostStore.phrases == viewerStore.phrases
                    }
                    #expect(hostStore.records == viewerStore.records)
                    await viewer.disconnect()
                    try await waitUntil { !host.isViewerConnected }
                    #expect(hostStore.syncStatus(for: hostStore.syncDevices[0].id) == .offline)
                    try hostStore.remove(hostStore.phrases[0].id)
                    try viewerStore.add("offline addition")
                    await connect(viewer, url: url, encryption: viewerEncryption, hostEncryption: hostEncryption)
                    try await waitUntil {
                        hostStore.records == viewerStore.records && hostStore.phrases.count == 3
                            && hostStore.phrases == viewerStore.phrases
                    }
                    #expect(await relay.encryptedFrames > 0)
                    #expect(await relay.unexpectedTypes.isEmpty)
                    #expect(await relay.errors.isEmpty)
                } catch {
                    await viewer.disconnect()
                    await host.disconnect()
                    throw error
                }
                await viewer.disconnect()
                await host.disconnect()
            }
        }
    }

    private func encryption() async throws -> E2EEService {
        try await withDependencies { $0[SecretsService.self] = .inMemory() } operation: { try await E2EEService() }
    }

    private func library() -> QuickPhraseStore {
        withDependencies { $0[PreferencesService.self] = .inMemory() } operation: { QuickPhraseStore() }
    }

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

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(condition(), "Encrypted sync did not converge")
    }
}
