import CtrlxNetworking
import Foundation
import Observation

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

/// Negotiated Orbie capabilities are strictly scoped to one (hostID, connection generation).
@MainActor @Observable
final public class OrbieChatNegotiation {
    private struct Scope: Equatable {
        package let hostID: UUID
        package let generation: UUID?
    }

    private var scope: Scope?
    public private(set) var sharedChatVersion: Int?
    public private(set) var capabilities: Set<OrbieChatCapability> = []

    public init() { }

    public var hasRecorded: Bool {
        scope != nil
    }

    public func isRecorded(for generation: UUID?) -> Bool {
        guard let scope else { return false }
        return scope.generation == generation
    }

    public var isNegotiated: Bool {
        sharedChatVersion == AgentChatWire.version
    }

    public func supports(_ capability: OrbieChatCapability) -> Bool {
        isNegotiated && capabilities.contains(capability)
    }

    public func reset() {
        scope = nil
        sharedChatVersion = nil
        capabilities = []
    }

    public func resetIfNeeded(generation: UUID?) {
        if let scope, scope.generation != generation {
            reset()
        }
    }

    public func record(snapshot: OrbieChatSnapshot, generation: UUID?) {
        let next = Scope(hostID: snapshot.hostID, generation: generation)
        if scope != next {
            reset()
            scope = next
        }
        if snapshot.sharedChatVersion == AgentChatWire.version {
            sharedChatVersion = snapshot.sharedChatVersion
            capabilities = Set(snapshot.capabilities ?? [])
        } else {
            sharedChatVersion = nil
            capabilities = []
        }
    }
}

@MainActor
public struct OrbieChatEndpoint {
    public let id: String
    public let name: String
    public let isLocal: Bool
    private let connected: @MainActor () -> Bool
    private let supported: @MainActor () -> Bool
    private let connectionReady: @MainActor () -> Bool
    private let connectionGeneration: @MainActor () -> UUID?
    private let perform: @MainActor (ManageOrbieChat) async throws -> OrbieChatResponse

    public var isConnected: Bool {
        connected()
    }

    public var isSupported: Bool {
        supported()
    }

    public var isReady: Bool {
        isConnected && connectionReady()
    }

    public var generation: UUID? {
        connectionGeneration()
    }

    public init(
        id: String,
        name: String,
        isLocal: Bool = false,
        connected: @escaping @MainActor () -> Bool,
        supported: @escaping @MainActor () -> Bool,
        ready: @escaping @MainActor () -> Bool = { true },
        generation: @escaping @MainActor () -> UUID? = { nil },
        perform: @escaping @MainActor (ManageOrbieChat) async throws -> OrbieChatResponse
    ) {
        self.id = id
        self.name = name
        self.isLocal = isLocal
        self.connected = connected
        self.supported = supported
        self.connectionReady = ready
        self.connectionGeneration = generation
        self.perform = perform
    }

    public func request(
        _ operation: ManageOrbieChat.Operation,
        hostID: UUID? = nil,
        creationID: UUID? = nil,
        instance: AgentWorkflowInstance? = nil,
        botRevision: Int? = nil,
        chatProtocol: Int? = nil,
        controlsOnly: Bool? = nil,
        observesHistory: Bool? = nil,
        knownHistoryPage: UUID? = nil,
        historySource: OrbieChatHistorySource? = nil,
        supportsFollowUpParent: Bool? = nil,
        expectedParentMessageID: UUID? = nil,
        expectedModelConversationID: String? = nil
    ) async throws -> OrbieChatResponse {
        guard isConnected else { throw AgentWorkflowError("The Host is offline. Your draft is kept on this device.") }
        guard isReady else { throw AgentWorkflowError("Waiting for the Host’s session state.") }
        guard isSupported else { throw AgentWorkflowError("Update the Host Mac to use Orbie on this device.") }
        let request = ManageOrbieChat(
            operation,
            expectedHostID: hostID,
            expectedCreationID: creationID,
            expectedInstance: instance,
            expectedBotRevision: botRevision,
            chatProtocol: chatProtocol,
            controlsOnly: controlsOnly,
            observesHistory: observesHistory,
            knownHistoryPage: knownHistoryPage,
            historySource: historySource,
            supportsFollowUpParent: supportsFollowUpParent,
            expectedParentMessageID: expectedParentMessageID,
            expectedModelConversationID: expectedModelConversationID
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard try encoder.encode(request).count <= request.maximumEncodedBytes else {
            throw AgentWorkflowError("The Orbie request is too large.")
        }
        let response = try await perform(request)
        guard
            response.version == OrbieChatWire.version, hostID == nil || response.hostID == hostID,
            response.snapshot.map({ $0.hostID == response.hostID }) != false else {
            throw AgentWorkflowError("The Host or Orbie protocol changed. Reload before continuing.")
        }
        if let snapshot = response.snapshot, let inner = snapshot.chat {
            guard
                inner.hostID == response.hostID,
                inner.instance.hostID == response.hostID,
                snapshot.instance.map({ inner.instance.matchesBinding($0) && inner.instance.workingDirectory == $0.workingDirectory }) != false else {
                throw AgentWorkflowError("The Host returned a mismatched Agent conversation. Reload before continuing.")
            }
        }
        return response
    }

    public func text(
        _ reference: AgentChatTextReference,
        conversationID: String,
        hostID: UUID,
        instance: AgentWorkflowInstance? = nil,
        historySource: OrbieChatHistorySource? = nil,
        validate: @MainActor () throws -> Void = { }
    ) async throws -> String {
        try await AgentChatEndpoint.loadVerifiedText(reference, generation: connectionGeneration, validate: validate) { offset in
            try await request(
                .chat(conversationID: conversationID, .text(reference, offset: offset)),
                hostID: hostID,
                instance: instance,
                chatProtocol: AgentChatWire.version,
                historySource: historySource
            ).text
        }
    }

    public func prepareToSend(_ snapshot: OrbieChatSnapshot) async throws -> OrbieChatSnapshot {
        guard snapshot.botVersion == 1, let revision = snapshot.botRevision else { throw AgentWorkflowError("Update the Host Mac to start this Orbiter.") }
        let response = try await request(.prepareBot(id: snapshot.conversationID, revision: revision), hostID: snapshot.hostID, chatProtocol: AgentChatWire.version)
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

    public static func local(
        id: String = "local",
        name: String = "This Mac",
        perform: @escaping @MainActor (ManageOrbieChat) async throws -> OrbieChatResponse
    ) -> Self {
        Self(id: id, name: name, isLocal: true, connected: { true }, supported: { true }, ready: { true }, generation: { nil }, perform: perform)
    }

    public static func remote(_ host: PairedHost, manager: ViewerConnectionManager) -> Self {
        let connection = manager.connection(for: host.id)
        return Self(
            id: host.id,
            name: host.displayName,
            isLocal: false,
            connected: { connection?.isHostConnected == true },
            supported: { connection?.relayClient.hostOrbieChatVersion == OrbieChatWire.version },
            ready: { connection?.relayClient.hasReceivedSessionState == true },
            generation: { connection?.relayClient.fileTransferEpoch }
        ) { command in
            guard let connection else { throw ViewerRelayClientError.notConnected }
            let epoch = connection.relayClient.fileTransferEpoch
            let isModelOp = switch command.operation {
            case .models,
                 .chat(_, .models): true
            default: false
            }
            let timeout: TimeInterval = isModelOp ? AgentModelControls.commandTimeout : 60
            let response = try await connection.relayClient.sendCommand(command, paneId: "", timeout: timeout).get()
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
