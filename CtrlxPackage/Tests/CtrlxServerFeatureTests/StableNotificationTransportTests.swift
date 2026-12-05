import ConcurrencyExtras
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import DependenciesTestSupport
import Foundation
import Testing
import Vapor
@testable import CtrlxServerFeature

@MainActor
@Suite(.dependency(SecretsService.inMemory()), .dependency(RelayCredentials.inMemory()), .dependency(PushNotificationLogService.previewValue))
struct StableNotificationTransportTests {
    @Test("Offline APNs retains authenticated targets with or without answer actions", arguments: [false, true])
    func offlinePushCapabilities(hasAnswerAction: Bool) async throws {
        let relay = PhraseTestRelay()
        let liveFrames = LockIsolated<[Data]>([])
        let app = try await Application.make(.testing)
        app.webSocket("api", "ws") { _, ws in
            ws.onBinary { ws, bytes in
                let data = Data(bytes.readableBytesView)
                if let message = try? JSONDecoder().decode(WebSocketMessage.self, from: data), case .encrypted = message {
                    liveFrames.withValue { $0.append(data) }
                }
                Task { await relay.receive(data, from: ws) }
            }
        }
        try await app.asyncBoot()
        try await app.server.start(address: .hostname("127.0.0.1", port: 0))
        let hostEncryption = try await encryption()
        let viewerEncryption = try await encryption()
        var pairing = PairedViewer(id: "pair", deviceName: "Viewer", partnerPublicKey: viewerEncryption.publicKey.base64EncodedString(), partnerPublicKeyId: viewerEncryption.keyId)
        var host = ConnectedViewer(pairedViewer: pairing, e2eeService: hostEncryption)
        host.onStableAgentNotificationsReceived = { supported, publicKey, keyID in
            #expect(publicKey == pairing.partnerPublicKey && keyID == pairing.partnerPublicKeyId)
            pairing.supportsStableAgentNotifications = supported
        }
        do {
            let port = try #require(app.http.server.shared.localAddress?.port)
            let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
            try await viewerEncryption.establishSession(partnerPublicKey: hostEncryption.publicKey, partnerKeyId: hostEncryption.keyId, pairId: "pair")
            let id = AgentID(hostID: UUID(), paneID: UUID())
            let pluginID = hasAnswerAction ? "pi" : "traex"
            var pane = PaneState(paneId: "%1", agentSession: .init(paneId: "%1", pluginID: pluginID), claudeSessionID: "A", workspaceIdentity: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: id.paneID))
            pane.agentSession?.processRuntimeID = "runtime"
            let binding = try #require(AgentNotificationBinding(agentID: id, pane: pane))
            let action = hasAnswerAction ? NotificationActionContext(sessionId: "%1", pluginId: pluginID, requestId: "request", form: .permission(.init(alwaysSuggestionID: nil)), agent: binding) : nil

            func connect() async throws {
                await host.connect(serverURL: url, deviceId: "host", deviceName: "Host", username: "test", publicKey: hostEncryption.publicKey.base64EncodedString(), publicKeyId: hostEncryption.keyId)
                try await waitUntil { host.state.isConnected }
            }
            func hello(_ supports: Bool?, using encryption: E2EEService) async throws {
                let message = WebSocketMessage.peerHello(.init(appVersion: "3.1.0", minRequiredPartnerVersion: "", supportsStableAgentNotifications: supports))
                let encrypted = try await message.encrypt(using: encryption)
                try await relay.sendToHost(encrypted)
                try await waitUntil { host.isViewerConnected }
            }
            func offline() async throws {
                try await relay.sendToHost(.viewerDisconnected)
                try await waitUntil { !host.isViewerConnected }
            }
            func checkPush(using encryption: E2EEService, actionable: Bool) async throws {
                let count = await relay.pushes.count
                #expect(await host.sendCustomPushNotification(title: "Question", body: "Allow?", paneId: "%1", action: action, isQuestion: true, agentID: id))
                try await waitUntil { await relay.pushes.count == count + 1 }
                let payload = try #require(await relay.pushes.last)
                let content = try await encryption.decrypt(payload.encryptedContent, as: NotificationContent.self)
                #expect(content.agentID == (actionable ? id : nil))
                #expect(content.paneId == (actionable ? "%1" : nil))
                #expect(content.action == (actionable ? action : nil))
            }

            try await connect()
            let node = AgentWorkflowNode(name: "Summary", content: .init(text: "Done"))
            let instance = try AgentWorkflowInstance(
                hostID: id.hostID, pluginID: pluginID, processID: 100, processRuntimeID: "runtime",
                workspacePane: #require(pane.workspaceIdentity), paneID: "%1", conversationID: "A", displayName: "bugfix review",
                workingDirectory: "/work", capabilities: nil, readiness: .ready
            )
            let run = AgentWorkflowRun(definition: .init(name: "Review", hostID: id.hostID, nodes: [node], edges: [], entryNodeID: node.id), instances: [instance], createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(60))
            let notification = AgentWorkflowNotification(run: run, hostID: run.definition.hostID, kind: .completed)
            #expect(await !host.sendWorkflowLiveNotification(notification))
            let pushesBeforeWorkflow = await relay.pushes.count
            #expect(await host.sendCustomPushNotification(title: notification.title, subtitle: notification.subtitle, body: notification.body, paneId: nil, eventType: notification.eventType, workflow: notification.target, includeLiveNotification: false))
            try await waitUntil { await relay.pushes.count == pushesBeforeWorkflow + 1 }
            let workflowPayload = try #require(await relay.pushes.last)
            let workflowContent = try await viewerEncryption.decrypt(workflowPayload.encryptedContent, as: NotificationContent.self)
            #expect(workflowContent.workflow == notification.target && workflowContent.agentID == nil)
            #expect(workflowContent.subtitle == "bugfix review")
            let native = TerminalNotificationService.content(
                paneId: "system", notification: .init(title: notification.title, subtitle: notification.subtitle, body: notification.body, paneState: nil, workflow: notification.target), hostId: nil
            )
            #expect(native.subtitle == workflowContent.subtitle)
            try await checkPush(using: viewerEncryption, actionable: false) // not yet advertised
            try await hello(true, using: viewerEncryption)
            let framesBeforeWorkflow = await relay.encryptedFrames
            let liveCount = liveFrames.value.count
            #expect(await host.sendWorkflowLiveNotification(notification))
            try await waitUntil { await relay.encryptedFrames > framesBeforeWorkflow }
            let frame = try #require(liveFrames.value.dropFirst(liveCount).first)
            let live = try await JSONDecoder().decode(WebSocketMessage.self, from: frame).decrypt(using: viewerEncryption)
            guard case let .agentNotification(message) = live else {
                throw AgentWorkflowError("Expected a Workflow live notification")
            }
            #expect(message.subtitle == workflowContent.subtitle)
            #expect(message.workflow == notification.target)
            try await offline()
            try await checkPush(using: viewerEncryption, actionable: true)
            await host.disconnect() // Relay connection cleanup also preserves capability.
            try await connect()
            try await checkPush(using: viewerEncryption, actionable: true)

            await host.disconnect()
            let restored = try JSONDecoder().decode(PairedViewer.self, from: JSONEncoder().encode(pairing))
            host = ConnectedViewer(pairedViewer: restored, e2eeService: hostEncryption)
            try await connect() // A new Host object has not received another Viewer Hello.
            try await checkPush(using: viewerEncryption, actionable: true)

            let replacement = try await encryption()
            try await replacement.establishSession(partnerPublicKey: hostEncryption.publicKey, partnerKeyId: hostEncryption.keyId, pairId: "pair")
            var learnedReplacement = false
            host.onPartnerKeyReceived = { _, key in learnedReplacement = key == replacement.keyId }
            try await relay.sendToHost(.viewerConnected(.init(publicKey: replacement.publicKey.base64EncodedString(), publicKeyId: replacement.keyId)))
            try await waitUntil { learnedReplacement }
            try await checkPush(using: replacement, actionable: false)
            try await hello(true, using: replacement)
            try await offline()
            try await checkPush(using: replacement, actionable: true)
            try await hello(nil, using: replacement) // older client on the same key
            try await offline()
            try await checkPush(using: replacement, actionable: false)
            try await hello(true, using: replacement)
            try await relay.sendToHost(.unpaired)
            try await waitUntil { host.state == .disconnected }
            try await connect()
            try await checkPush(using: replacement, actionable: false)
            #expect(await relay.errors.isEmpty)
        } catch {
            await host.disconnect()
            await app.server.shutdown()
            try await app.asyncShutdown()
            throw error
        }
        await host.disconnect()
        await app.server.shutdown()
        try await app.asyncShutdown()
    }

    private func encryption() async throws -> E2EEService {
        try await withDependencies { $0[SecretsService.self] = .inMemory() } operation: { try await E2EEService() }
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(await condition(), "Notification transport did not converge")
    }
}
