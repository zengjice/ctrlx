import ConcurrencyExtras
import CryptoKit
import CtrlxNetworking
import Dependencies
import DependenciesTestSupport
import Foundation
import Testing
import Vapor
@testable import CtrlxCommon
@testable import CtrlxEncryption

@Suite(
    "Remote Room note paste per-chunk target locking (#3)",
    .dependency(SecretsService.inMemory()),
    .dependency(RelayCredentials.inMemory())
)
@MainActor
struct RoomNoteRemotePasteTests {
    @Test("Connected ViewerRelayClient.pasteRoomNote enforces validateTarget before block 0 and aborts after block 0 when active terminal switches")
    func connectedRemotePasteEnforcesPerChunkTargetValidation() async throws {
        let pairID = "room-note-paste-pair"
        let hostE2EE = try await E2EEService()
        let viewerE2EE = try await E2EEService()
        try await hostE2EE.establishSession(
            partnerPublicKey: viewerE2EE.publicKey,
            partnerKeyId: viewerE2EE.keyId,
            pairId: pairID
        )

        let activePane = LockIsolated("%1")
        let receivedCommands = LockIsolated<[CommandMessage]>([])
        let relay = try await CommandRespondingRelay.start(hostE2EE: hostE2EE) { command in
            receivedCommands.withValue { $0.append(command) }
            // Simulate the user switching to pane %2 right after block 0 succeeds on the Host,
            // while pane %1 remains alive, connected, and bound on the same connection epoch.
            if case .pasteTerminalText = command.command {
                activePane.setValue("%2")
            }
            return CommandResponseMessage(commandId: command.id, success: true)
        }
        defer { relay.stop() }

        let connection = ViewerConnection(
            pairedDevice: .init(
                id: pairID,
                hostName: "Host",
                username: "test",
                partnerPublicKey: hostE2EE.publicKey.base64EncodedString(),
                partnerPublicKeyId: hostE2EE.keyId
            ),
            e2eeService: viewerE2EE
        )
        let client = connection.relayClient
        try await connection.connect(
            serverURL: #require(URL(string: "ws://127.0.0.1:\(relay.port)")),
            deviceId: "note-paste-viewer",
            deviceName: "Viewer",
            publicKey: viewerE2EE.publicKey.base64EncodedString(),
            publicKeyId: viewerE2EE.keyId
        )
        defer { Task { await connection.disconnect() } }

        try #require(await waitUntil { relay.isConnected && client.state.isConnected })
        try await relay.send(.peerHello(.init(appVersion: "3.1.51", minRequiredPartnerVersion: "")))
        let hostID = UUID()
        let roomID = UUID()
        let serverID = "100:1"
        let identity1 = WorkspacePaneIdentity(serverID: serverID, sessionID: roomID, windowID: UUID(), paneID: UUID())
        let identity2 = WorkspacePaneIdentity(serverID: serverID, sessionID: roomID, windowID: UUID(), paneID: UUID())
        let pane1 = PaneState(paneId: "%1", sessionName: "work", windowIndex: 0, tmuxWindowId: "@1", workspaceIdentity: identity1)
        let pane2 = PaneState(paneId: "%2", sessionName: "work", windowIndex: 1, tmuxWindowId: "@2", workspaceIdentity: identity2)
        let state = SessionStateMessage(
            pairId: pairID,
            paneStates: ["%1": pane1, "%2": pane2],
            supportsTerminalPaste: true,
            workspaceIdentity: .init(hostID: hostID, serverID: serverID),
            supportsWorkspaceInputIdentity: true,
            supportsRoomNoteImages: true
        )
        try await relay.send(.sessionState(state))
        try #require(await waitUntil {
            client.isHostConnected
                && client.hostSupportsTerminalPaste
                && client.workspaceInputState.supportsIdentity
                && client.workspaceInputState.binding(paneID: "%1") != .unavailable
        })

        let binding1 = client.workspaceInputState.binding(paneID: "%1")
        guard case .pane = binding1 else {
            Issue.record("Expected live pane binding for %1")
            return
        }

        // 1. Pre-send validation on a connected, bound client: validateTarget returning false must run
        // and block block 0 with the exact pre-send error without transmitting any command.
        var preSendChecks = 0
        do {
            try await client.pasteRoomNote(
                RoomNoteContent(text: "must-not-send"),
                paneID: "%1",
                binding: binding1,
                expectedEpoch: client.hostConnectionEpoch,
                validateTarget: {
                    preSendChecks += 1
                    return false
                }
            )
            Issue.record("Expected pasteRoomNote to fail before sending when validateTarget returns false")
        } catch {
            #expect(preSendChecks == 1)
            #expect(receivedCommands.value.isEmpty)
            #expect(error.localizedDescription == "The target terminal changed, disconnected, or closed. Try sending again.")
        }

        // 2. Multi-block text+image note: block 0 reaches the Host and succeeds; user switches to %2;
        // block 1+ must abort immediately via validateTarget even though %1 is still connected and bound.
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
        let image = RoomNoteImage(data: png, format: .png)
        let richContent = RoomNoteContent(blocks: [.text("first-block"), .image(image), .text("after-image")])
        activePane.setValue("%1")
        var perChunkChecks = 0
        do {
            try await client.pasteRoomNote(
                richContent,
                paneID: "%1",
                binding: binding1,
                expectedEpoch: client.hostConnectionEpoch,
                validateTarget: {
                    perChunkChecks += 1
                    return activePane.value == "%1"
                }
            )
            Issue.record("Expected pasteRoomNote to abort remaining blocks after active terminal switched")
        } catch {
            #expect(perChunkChecks == 2)
            #expect(receivedCommands.value.count == 1)
            #expect(receivedCommands.value.first?.paneId == "%1")
            if case let .pasteTerminalText(spec) = receivedCommands.value.first?.command {
                #expect(spec.text == "first-block")
            } else {
                Issue.record("Expected only block 0 PasteTerminalText to be delivered")
            }
            // Confirm %1 stayed connected and bound throughout — only validateTarget prevented block 1+.
            #expect(client.isHostConnected)
            #expect(client.hostSupportsTerminalPaste)
            #expect(client.workspaceInputState.binding(paneID: "%1") == binding1)
            #expect(error.localizedDescription.contains("Sending stopped partway through"))
            #expect(error.localizedDescription.contains("Check the terminal before trying again"))
            #expect(error.localizedDescription.contains("The note has been kept"))
        }
    }

    private func waitUntil(
        timeout: Duration = .seconds(4),
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return await condition()
    }
}

private struct CommandRespondingRelay {
    let app: Application
    let port: Int
    private let state: State

    static func start(
        hostE2EE: E2EEService,
        onCommand: @escaping @Sendable (CommandMessage) async -> CommandResponseMessage
    ) async throws -> CommandRespondingRelay {
        let app = try await Application.make(.testing)
        let state = State()
        app.webSocket("api", "ws") { _, ws in
            state.attach(ws)
            ws.onText { ws, text in
                Task {
                    await handleFrame(Data(text.utf8), on: ws, hostE2EE: hostE2EE, onCommand: onCommand)
                }
            }
            ws.onBinary { ws, buffer in
                let data = Data(buffer: buffer)
                Task {
                    await handleFrame(data, on: ws, hostE2EE: hostE2EE, onCommand: onCommand)
                }
            }
        }
        do {
            try await app.asyncBoot()
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            guard let port = app.http.server.shared.localAddress?.port else {
                await app.server.shutdown()
                try await app.asyncShutdown()
                throw RelayError.noPort
            }
            return CommandRespondingRelay(app: app, port: port, state: state)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    var isConnected: Bool {
        state.hasSocket
    }

    func send(_ message: WebSocketMessage) async throws {
        let socket = try #require(state.socket)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try await socket.send(raw: encoder.encode(message), opcode: .text)
    }

    func stop() {
        let app = app
        Task {
            await app.server.shutdown()
            try? await app.asyncShutdown()
        }
    }

    private static func handleFrame(
        _ data: Data,
        on ws: WebSocket,
        hostE2EE: E2EEService,
        onCommand: @escaping @Sendable (CommandMessage) async -> CommandResponseMessage
    ) async {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let envelope = try? decoder.decode(WebSocketMessage.self, from: data) else { return }
        let message: WebSocketMessage
        switch envelope {
        case let .encrypted(encrypted):
            guard
                let plaintext = try? await hostE2EE.decrypt(encrypted.payload),
                let inner = try? decoder.decode(WebSocketMessage.self, from: plaintext) else { return }
            message = inner
        default:
            message = envelope
        }
        guard case let .command(command) = message else { return }
        let response = await onCommand(command)
        guard
            let encryptedReply = try? await RelayPeerTransport.encryptLegacy(.commandResponse(response), using: hostE2EE),
            let encoded = try? RelayPayloadLimits.encodeFrame(encryptedReply) else { return }
        try? await ws.send(raw: encoded, opcode: .text)
    }

    private enum RelayError: Error {
        case noPort
    }

    final private class State: @unchecked Sendable {
        private let lock = NSLock()
        private var currentSocket: WebSocket?

        func attach(_ ws: WebSocket) {
            lock.withLock { currentSocket = ws }
        }

        var hasSocket: Bool {
            lock.withLock { currentSocket != nil }
        }

        var socket: WebSocket? {
            lock.withLock { currentSocket }
        }
    }
}
