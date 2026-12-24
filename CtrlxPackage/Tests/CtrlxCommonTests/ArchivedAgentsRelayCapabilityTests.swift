import CryptoKit
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import DependenciesTestSupport
import Foundation
import Testing
import Vapor
@testable import CtrlxCommon

@MainActor
@Suite(
    .serialized,
    .dependency(SecretsService.inMemory()),
    .dependency(RelayCredentials.inMemory())
)
struct ArchivedAgentsRelayCapabilityTests {
    final private class RelaySpy: @unchecked Sendable {
        private let lock = NSLock()
        private var upgradeCount = 0
        private var frameCount = 0
        private var socket: WebSocket?

        func recordUpgrade(socket: WebSocket) {
            lock.withLock {
                upgradeCount += 1
                self.socket = socket
            }
        }

        func recordInboundFrame() {
            lock.withLock { frameCount += 1 }
        }

        var upgrades: Int {
            lock.withLock { upgradeCount }
        }

        var inboundFrames: Int {
            lock.withLock { frameCount }
        }

        func send(_ message: WebSocketMessage) async throws {
            let ws = try #require(lock.withLock { socket })
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try await ws.send(raw: encoder.encode(message), opcode: .text)
        }
    }

    private struct LoopbackRelay {
        let app: Application
        let port: Int

        static func start(spy: RelaySpy) async throws -> LoopbackRelay {
            let app = try await Application.make(.testing)
            app.webSocket("api", "ws") { _, ws in
                spy.recordUpgrade(socket: ws)
                ws.onText { _, _ in spy.recordInboundFrame() }
                ws.onBinary { _, _ in spy.recordInboundFrame() }
            }
            try await app.asyncBoot()
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(app.http.server.shared.localAddress?.port)
            return LoopbackRelay(app: app, port: port)
        }

        func stop() {
            let app = app
            Task {
                await app.server.shutdown()
                try? await app.asyncShutdown()
            }
        }
    }

    @Test("Archived agents commands and close archive flags are gated on Host capability and reset on disconnect")
    func archivedAgentsCapabilityGatingAndDisconnectReset() async throws {
        let spy = RelaySpy()
        let server = try await LoopbackRelay.start(spy: spy)
        defer { server.stop() }

        let e2ee = try await E2EEService()
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let connection = ViewerConnection(
            pairedDevice: .init(
                id: "archived-pair",
                hostName: "Host",
                username: "test",
                partnerPublicKey: key.base64EncodedString(),
                partnerPublicKeyId: "host-key"
            ),
            e2eeService: e2ee
        )
        let client = connection.relayClient
        try await connection.connect(
            serverURL: #require(URL(string: "ws://127.0.0.1:\(server.port)")),
            deviceId: "archived-viewer",
            deviceName: "Viewer",
            publicKey: e2ee.publicKey.base64EncodedString(),
            publicKeyId: e2ee.keyId
        )
        defer { Task { await connection.disconnect() } }

        try #require(await waitUntil { spy.upgrades == 1 && client.state.isConnected })
        try await spy.send(.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: "")))
        // Legacy Host omits supportsArchivedAgents and archivedAgentsRevision.
        try await spy.send(.sessionState(.init(pairId: connection.id, paneStates: [:])))
        try #require(await waitUntil { client.isHostConnected && client.hasReceivedSessionState })
        try #require(await waitUntil { spy.inboundFrames >= 2 })

        let framesBefore = spy.inboundFrames
        #expect(!client.hostSupportsArchivedAgents)
        #expect(client.archivedAgentsRevision == nil)

        func expectLegacyRejection<S: CommandSpec>(_ spec: S) async {
            let result = await client.sendCommand(spec, paneId: "", timeout: 0.2)
            if
                case let .failure(error as ViewerRelayClientError) = result,
                case let .commandFailed(message) = error {
                #expect(message.contains("Update the Host Mac"))
            } else {
                Issue.record("Archive command or flag must be rejected locally for legacy Host")
            }
        }

        // Legacy Host must never receive ManageArchivedAgents or close archive flags (including resourceRoom skipArchive).
        await expectLegacyRejection(ManageArchivedAgents(operation: .list(roomID: UUID(), offset: 0, limit: 20)))
        await expectLegacyRejection(KillTmuxWindow(windowId: "@1", skipArchive: true, archiveNote: nil))
        await expectLegacyRejection(KillTmuxSession(sessionName: "work", skipArchive: nil, archiveNote: "note"))
        await expectLegacyRejection(CloseTerminalTab(sessionName: "work", windowID: "@1", scope: .window, skipArchive: true, archiveNote: nil))
        await expectLegacyRejection(ResourceTabRequest(sessionID: UUID(), operation: .closeSession, skipArchive: true))
        #expect(spy.inboundFrames == framesBefore)

        // Upgraded Host advertises capability & revision.
        let revision = UUID()
        let roomID = UUID()
        try await spy.send(.sessionState(.init(
            pairId: connection.id,
            paneStates: [:],
            supportsArchivedAgents: true,
            archivedAgentsRevision: revision
        )))
        try #require(await waitUntil { client.hostSupportsArchivedAgents && client.archivedAgentsRevision == revision })
        #expect(client.archivedAgentsAccess(roomID: roomID).supportsArchivedAgents())
        #expect(client.archivedAgentsAccess(roomID: roomID).revision() == revision)

        // Populate cache, then disconnect -> capability, revision, and cache reset cleanly!
        client.archivedAgentsCache.rememberPage(
            ArchivedAgentsPage(revision: revision, entries: [], offset: 0, totalCount: 3, hasMore: false),
            roomID: roomID
        )
        #expect(client.archivedAgentsCache.peekCount(roomID: roomID, revision: revision) == 3)

        try await spy.send(.hostDisconnected)
        try #require(await waitUntil { !client.isHostConnected })
        #expect(!client.hostSupportsArchivedAgents)
        #expect(client.archivedAgentsRevision == nil)
        #expect(client.archivedAgentsCache.peekCount(roomID: roomID, revision: revision) == nil)
    }

    private func waitUntil(timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return condition()
    }
}
