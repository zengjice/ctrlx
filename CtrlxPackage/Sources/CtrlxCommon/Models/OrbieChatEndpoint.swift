import CtrlxNetworking
import Foundation

public struct OrbieChatNavigation: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let pairID: String
    public let conversationID: String
    public let hostID: UUID?

    public init(pairID: String, conversationID: String = OrbieChatWire.mainConversation, hostID: UUID? = nil) {
        self.pairID = pairID
        self.conversationID = conversationID
        self.hostID = hostID
    }
}

@MainActor
public struct OrbieChatEndpoint {
    public let id: String
    public let name: String
    private let connected: @MainActor () -> Bool
    private let supported: @MainActor () -> Bool
    private let perform: @MainActor (ManageOrbieChat) async throws -> OrbieChatResponse

    public var isConnected: Bool {
        connected()
    }

    public var isSupported: Bool {
        supported()
    }

    public init(
        id: String, name: String, connected: @escaping @MainActor () -> Bool,
        supported: @escaping @MainActor () -> Bool,
        perform: @escaping @MainActor (ManageOrbieChat) async throws -> OrbieChatResponse
    ) {
        self.id = id
        self.name = name
        self.connected = connected
        self.supported = supported
        self.perform = perform
    }

    public func request(
        _ operation: ManageOrbieChat.Operation, hostID: UUID? = nil,
        creationID: UUID? = nil, instance: AgentWorkflowInstance? = nil, botRevision: Int? = nil
    ) async throws -> OrbieChatResponse {
        guard isConnected else { throw AgentWorkflowError("The Host is offline. Your draft is kept on this device.") }
        guard isSupported else { throw AgentWorkflowError("Update the Host Mac to use Orbie on this device.") }
        let request = ManageOrbieChat(operation, expectedHostID: hostID, expectedCreationID: creationID, expectedInstance: instance, expectedBotRevision: botRevision)
        guard try JSONEncoder().encode(request).count <= request.maximumEncodedBytes else {
            throw AgentWorkflowError("The Orbie request is too large.")
        }
        let response = try await perform(request)
        guard
            response.version == OrbieChatWire.version, hostID == nil || response.hostID == hostID,
            response.snapshot.map({ $0.hostID == response.hostID }) != false else {
            throw AgentWorkflowError("The Host or Orbie protocol changed. Reload before continuing.")
        }
        return response
    }

    public func prepareToSend(_ snapshot: OrbieChatSnapshot) async throws -> OrbieChatSnapshot {
        guard snapshot.botVersion == 1, let revision = snapshot.botRevision else { throw AgentWorkflowError("Update the Host Mac to start this Orbiter.") }
        let response = try await request(.prepareBot(id: snapshot.conversationID, revision: revision), hostID: snapshot.hostID)
        guard
            let ready = response.snapshot, ready.conversationID == snapshot.conversationID, ready.botRevision == revision,
            ready.instance != nil, ready.availability == nil else { throw AgentWorkflowError("Check this Orbiter before sending. Your draft is kept.") }
        return ready
    }

    public static func delegatedAgent(_ action: String, hostID: UUID) -> AgentID? {
        guard action.hasPrefix("executor:") else { return nil }
        let parts = action.dropFirst("executor:".count).split(separator: "/", omittingEmptySubsequences: false)
        guard
            parts.count == 2, UUID(uuidString: String(parts[0])) == hostID,
            let paneID = UUID(uuidString: String(parts[1])) else { return nil }
        return .init(hostID: hostID, paneID: paneID)
    }

    public static func remote(_ host: PairedHost, manager: ViewerConnectionManager) -> Self {
        let connection = manager.connection(for: host.id)
        return Self(
            id: host.id,
            name: host.displayName,
            connected: { connection?.isHostConnected == true },
            supported: { connection?.relayClient.hostOrbieChatVersion == OrbieChatWire.version }
        ) { command in
            guard let connection else { throw ViewerRelayClientError.notConnected }
            let epoch = connection.relayClient.fileTransferEpoch
            let response = try await connection.relayClient.sendCommand(command, paneId: "", timeout: 60).get()
            guard epoch == connection.relayClient.fileTransferEpoch, connection.isHostConnected else {
                throw AgentWorkflowError("The Host connection changed. Refresh to check the result before retrying.")
            }
            guard response.success, let chat = response.orbieChat else {
                throw AgentWorkflowError(response.error ?? "The Host did not return Orbie data.")
            }
            return chat
        }
    }
}
