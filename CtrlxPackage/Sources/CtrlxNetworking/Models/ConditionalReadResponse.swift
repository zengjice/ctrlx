import Crypto
import Foundation

public extension CommandMessage {
    var isDisposableRead: Bool {
        switch command {
        case let .browseBrowser(request): request.operation == .frame || request.operation == .extensions(.frame)
        case .browseSimulator,
             .listSessionDirectories: true
        case let .browseFiles(request):
            if case .download = request.operation {
                true
            } else {
                false
            }
        case let .manageRoomNotes(request):
            switch request.operation {
            case .catalog,
                 .content,
                 .thumbnail,
                 .list,
                 .read: true
            default: false
            }
        default: conditionalReadKey != nil
        }
    }

    /// Monotonic, relative to Host receipt; never compares two devices' clocks.
    var readDeadline: ContinuousClock.Instant? {
        guard isDisposableRead, let lifetime = readLifetimeMilliseconds else { return nil }
        return .now + .milliseconds(max(0, min(600_000, lifetime)))
    }

    /// A request identity includes target and authorization scope; no cache may
    /// cross peers. Only repeatable reads with complete replacement replies opt in.
    var conditionalReadKey: String? {
        let allowed = switch command {
        case .readDashboard: true
        case let .manageAgentChat(request):
            switch request.operation {
            case .snapshot,
                 .receipt,
                 .text: true
            default: false
            }
        case let .manageOrbieChat(request):
            switch request.operation {
            case .snapshot,
                 .snapshotForward,
                 .receipt,
                 .report: true
            case let .chat(_, inner):
                switch inner {
                case .snapshot,
                     .receipt,
                     .text: true
                default: false
                }
            default: false
            }
        case let .manageAgentWorkflows(request):
            switch request.operation {
            case .catalog,
                 .definitions,
                 .definition,
                 .runs,
                 .run,
                 .runDefinition,
                 .invocations,
                 .text: true
            default: false
            }
        default: false
        }
        guard allowed else { return nil }
        let stable = CommandMessage(
            id: .zeroForRead,
            paneId: paneId,
            command: command,
            timestamp: Date(timeIntervalSince1970: 0),
            expectedWorkspacePane: expectedWorkspacePane
        )
        return try? readDigest(stable)
    }
}

/// The polling APIs carry one complete typed result. This does not cache
/// mutations, failures, authorization decisions, or arbitrary command responses.
public struct ConditionalReadResponse: Codable, Sendable {
    public let paneID: String?
    public var dashboard: DashboardSnapshot?
    public let workflow: AgentWorkflowResponse?
    public let chat: OrbieChatResponse?
    public let agentChat: AgentChatResponse?

    public init?(_ response: CommandResponseMessage) {
        guard
            response.success, response.unchangedResponseID == nil,
            [response.dashboard != nil, response.agentWorkflow != nil, response.orbieChat != nil, response.agentChat != nil].filter({ $0 }).count == 1
        else { return nil }
        self.paneID = response.paneId
        self.dashboard = response.dashboard
        self.workflow = response.agentWorkflow
        self.chat = response.orbieChat
        self.agentChat = response.agentChat
    }

    public var contentID: String? {
        var stable = self
        stable.dashboard?.generatedAt = Date(timeIntervalSince1970: 0)
        return try? readDigest(stable)
    }

    public func response(commandID: UUID, generatedAt: Date? = nil) -> CommandResponseMessage {
        var dashboard = dashboard
        if let generatedAt {
            dashboard?.generatedAt = generatedAt
        }
        return CommandResponseMessage(
            commandId: commandID,
            success: true,
            paneId: paneID,
            dashboard: dashboard,
            agentWorkflow: workflow,
            orbieChat: chat,
            agentChat: agentChat
        )
    }
}

public extension CommandResponseMessage {
    func omittingUnchangedRead(for request: CommandMessage) -> Self {
        guard
            request.conditionalReadKey != nil, let known = request.knownResponseID,
            let content = ConditionalReadResponse(self), content.contentID == known else { return self }
        return Self(commandId: commandId, success: true, unchangedResponseID: known, responseGeneratedAt: dashboard?.generatedAt)
    }

    func restoringRead(from base: ConditionalReadResponse?, requestedID: String?) throws -> Self {
        guard let unchangedResponseID else { return self }
        guard
            success, let base, unchangedResponseID == requestedID, base.contentID == unchangedResponseID,
            dashboard == nil, agentWorkflow == nil, orbieChat == nil, agentChat == nil else { throw RelayTransportError.missingBase }
        return base.response(commandID: commandId, generatedAt: responseGeneratedAt)
    }
}

private func readDigest(_ value: some Encodable) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return try SHA256.hash(data: encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
}

private extension UUID {
    static let zeroForRead = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
}
