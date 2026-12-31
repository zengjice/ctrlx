import CryptoKit
import CtrlxNetworking
import Foundation

@MainActor
public struct AgentChatEndpoint {
    public let id: String
    public let title: String
    public let workflowRoute: String?
    public let target: AgentChatTarget
    private let connectionGeneration: @MainActor () -> UUID?
    public var generation: UUID? {
        connectionGeneration()
    }

    private let currentPane: @MainActor () -> PaneState?
    public let acknowledge: @MainActor (MarkHandled) -> Void
    public var pane: PaneState? {
        currentPane()
    }

    private let connected: @MainActor () -> Bool
    private let supported: @MainActor () -> Bool
    private let ready: @MainActor () -> Bool
    private let navigate: (@MainActor (TmuxKey, AgentWorkflowInstance, AgentChatNavigationSelection, ContinuousClock.Instant) async throws -> Void)?
    public var supportsNavigation: Bool {
        navigate != nil
    }

    private let perform: @MainActor (ManageAgentChat) async throws -> AgentChatResponse

    public var isConnected: Bool {
        connected()
    }

    public var isSupported: Bool {
        supported()
    }

    public var isReady: Bool {
        isConnected && ready()
    }

    public var preferenceKey: String {
        "agent.chat.mode." + id
    }

    public init(id: String, title: String, workflowRoute: String? = nil, pane: @escaping @MainActor () -> PaneState? = { nil }, acknowledge: @escaping @MainActor (MarkHandled) -> Void = { _ in }, target: AgentChatTarget, connected: @escaping @MainActor () -> Bool, supported: @escaping @MainActor () -> Bool, ready: @escaping @MainActor () -> Bool = { true }, generation: @escaping @MainActor () -> UUID? = { nil }, navigate: (@MainActor (TmuxKey, AgentWorkflowInstance, AgentChatNavigationSelection, ContinuousClock.Instant) async throws -> Void)? = nil, perform: @escaping @MainActor (ManageAgentChat) async throws -> AgentChatResponse) {
        self.id = id
        self.title = title
        self.workflowRoute = workflowRoute
        self.currentPane = pane
        self.acknowledge = acknowledge
        self.target = target
        self.connected = connected
        self.supported = supported
        self.ready = ready
        self.connectionGeneration = generation
        self.perform = perform
        self.navigate = navigate
    }

    /// Native navigation follows the terminal input queue, independently of chat sends.
    public func sendNavigation(_ key: TmuxKey, snapshot: AgentChatSnapshot, receivedAt: ContinuousClock.Instant) async throws {
        let instance = snapshot.instance
        guard
            snapshot.canNavigate == true, snapshot.workflowID == nil, let selection = snapshot.navigationSelection,
            key == .up || key == .down, isReady, isSupported, let navigate else {
            throw AgentWorkflowError("Agent navigation is unavailable. Refresh the chat before trying again.")
        }
        guard
            let pane, pane.paneId == instance.paneID, target.pluginID == instance.pluginID,
            target.workspacePane.isSamePane(as: instance.workspacePane),
            pane.workspaceIdentity?.isSamePane(as: instance.workspacePane) == true,
            pane.agentSession?.pluginID == instance.pluginID,
            pane.agentSession?.processRuntimeID == instance.processRuntimeID,
            (pane.claudeSessionID ?? "") == instance.conversationID,
            pane.currentPath == instance.workingDirectory else {
            throw AgentWorkflowError("The Agent conversation changed. Refresh before continuing.")
        }
        try await navigate(key, instance, selection, receivedAt)
    }

    public func request(_ operation: ManageAgentChat.Operation, hostID: UUID? = nil, instance: AgentWorkflowInstance? = nil, expectedModelConversationID: String? = nil, controlsOnly: Bool = false, previousPage: AgentChatSnapshot? = nil, measureOpen: Bool = false, supportsFollowUpParent: Bool? = nil, expectedParentMessageID: UUID? = nil) async throws -> AgentChatResponse {
        guard isConnected else { throw AgentWorkflowError("The Host is offline. Your chat draft is kept on this device.") }
        guard isReady else { throw AgentWorkflowError("Waiting for the Host's Agent chat information.") }
        guard isSupported else { throw AgentWorkflowError("Update the Host Mac to use Agent chat.") }
        let expectedHostID = hostID ?? instance?.hostID ?? previousPage?.hostID
        let snapshot = if case .snapshot = operation {
            true
        } else {
            false
        }
        let request = ManageAgentChat(
            operation, target: target, expectedHostID: expectedHostID, expectedInstance: instance,
            expectedModelConversationID: expectedModelConversationID,
            controlsOnly: controlsOnly ? true : nil, observesHistory: snapshot || controlsOnly ? true : nil,
            knownHistoryPage: snapshot && !controlsOnly ? previousPage?.historyPageID : nil,
            measureOpen: measureOpen && snapshot ? true : nil,
            supportsFollowUpParent: supportsFollowUpParent,
            expectedParentMessageID: expectedParentMessageID
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard try encoder.encode(request).count <= request.maximumEncodedBytes else { throw AgentWorkflowError("The Agent chat request is too large.") }
        var response = try await perform(request)
        guard
            response.version == AgentChatWire.version, expectedHostID == nil || response.hostID == expectedHostID,
            response.snapshot.map({ $0.hostID == response.hostID && $0.instance.hostID == response.hostID && $0.instance.pluginID == target.pluginID && $0.instance.workspacePane.isSamePane(as: target.workspacePane) && (target.conversationID == nil || $0.instance.conversationID == target.conversationID) }) != false else {
            throw AgentWorkflowError("The Host returned another Agent conversation. Refresh before continuing.")
        }
        try response.snapshot?.restoreHistory(from: previousPage)
        return response
    }

    /// Intentionally binds to the durable `claudeSessionID` (not `agentControlTarget`);
    /// pre-first-turn Codex native threads are verified separately by `inspectChatInput`.
    public static func target(pane: PaneState) -> AgentChatTarget? {
        guard let identity = pane.workspaceIdentity, let pluginID = pane.agentSession?.pluginID, AgentChatWire.engineIDs.contains(pluginID) else { return nil }
        return .init(workspacePane: identity, pluginID: pluginID, conversationID: pane.claudeSessionID)
    }

    package func text(_ reference: AgentChatTextReference, instance: AgentWorkflowInstance, validate: @MainActor () throws -> Void = { }) async throws -> String {
        try await Self.loadVerifiedText(reference, generation: connectionGeneration, validate: validate) { offset in
            try await request(.text(reference, offset: offset), instance: instance).text
        }
    }

    package static func loadVerifiedText(
        _ reference: AgentChatTextReference,
        generation: @MainActor () -> UUID?,
        validate: @MainActor () throws -> Void = { },
        fetchPage: @MainActor (Int) async throws -> AgentChatTextPage?
    ) async throws -> String {
        let expectedGeneration = generation()
        var bytes = Data()
        repeat {
            try Task.checkCancellation()
            try validate()
            let fetched = try await fetchPage(bytes.count)
            try Task.checkCancellation()
            try validate()
            guard expectedGeneration == generation() else { throw AgentWorkflowError("The Host connection changed. Reload the message.") }
            guard
                let page = fetched, page.reference == reference, page.offset == bytes.count,
                !page.text.isEmpty, page.text.utf8.count <= AgentChatWire.textChunkBytes,
                page.text.utf8.count <= reference.byteCount - bytes.count else {
                throw AgentWorkflowError("The Host returned an invalid text page. Reload the message.")
            }
            bytes.append(contentsOf: page.text.utf8)
            if let next = page.nextOffset {
                guard next == bytes.count, next < reference.byteCount else { throw AgentWorkflowError("The Host returned an invalid text cursor. Reload the message.") }
            } else {
                guard
                    bytes.count == reference.byteCount,
                    SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == reference.sha256 else {
                    throw AgentWorkflowError("The complete text could not be verified. Reload the message.")
                }
                return String(decoding: bytes, as: UTF8.self)
            }
        } while true
    }

    public static func remote(pane: PaneState, connection: ViewerConnection) -> Self? {
        guard let target = target(pane: pane) else { return nil }
        return Self(id: "\(connection.id):\(target.workspacePane.serverID):\(target.workspacePane.paneID)", title: pane.customDescription ?? pane.windowName, workflowRoute: connection.id, pane: { pane }, acknowledge: { completion in
            guard completion.matches(pane), connection.isHostConnected else { return }
            let binding = connection.relayClient.workspaceInputState.binding(paneID: pane.paneId)
            Task {
                if case let .failure(error) = await connection.sendCommand(completion, paneId: pane.paneId, inputBinding: binding) {
                    print("Could not synchronize the viewed Agent reply: \(error)")
                }
            }
        }, target: target, connected: { connection.isHostConnected }, supported: { connection.relayClient.hostAgentChatVersion == AgentChatWire.version }, ready: { connection.relayClient.hasReceivedSessionState }, generation: { connection.relayClient.fileTransferEpoch }, navigate: { key, instance, selection, _ in
            let request = ManageAgentChat(.navigate(key), target: target, expectedHostID: instance.hostID, expectedInstance: instance, expectedNavigationSelection: selection)
            let epoch = connection.relayClient.fileTransferEpoch
            let response = try await connection.relayClient.sendCommand(request, paneId: pane.paneId, timeout: 15).get()
            guard epoch == connection.relayClient.fileTransferEpoch, connection.isHostConnected else { throw AgentWorkflowError("The Host connection changed.") }
            guard response.agentChat?.hostID == instance.hostID, response.agentChat?.version == AgentChatWire.version else {
                throw AgentWorkflowError("The Host did not confirm Agent navigation. Refresh before continuing.")
            }
        }) { request in
            let epoch = connection.relayClient.fileTransferEpoch
            let timeout: TimeInterval = if case .models = request.operation {
                AgentModelControls.commandTimeout
            } else {
                60
            }
            let response = try await connection.relayClient.sendCommand(request, paneId: pane.paneId, timeout: timeout).get()
            guard epoch == connection.relayClient.fileTransferEpoch, connection.isHostConnected else {
                throw AgentWorkflowError("The Host connection changed. Check the saved message before retrying.")
            }
            guard response.success, let chat = response.agentChat else { throw AgentWorkflowError(response.error ?? "The Host returned no Agent chat data.") }
            return chat
        }
    }
}
