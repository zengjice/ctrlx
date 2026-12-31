import CtrlxNetworking

/// Display context from the current connection and Agent, independent of saved messages.
public enum RichChatPendingStatus: Equatable, Sendable {
    case working
    case offline
    case awaitingHuman(RichChatMessage.Source)

    public init(isConnected: Bool = true, instance: AgentWorkflowInstance? = nil) {
        if !isConnected {
            self = .offline
        } else if let instance, instance.readiness == .awaitingHuman {
            self = .awaitingHuman(.init(instance))
        } else {
            self = .working
        }
    }

    public func notice(for message: RichChatMessage) -> String? {
        guard message.pending else { return nil }
        if case let .awaitingHuman(source) = self {
            guard let sender = message.source else { return "Waiting for an Agent update." }
            guard sender.matches(source) else { return nil }
        }
        return notice
    }

    public var notice: String? {
        switch self {
        case .working: nil
        case .offline: "Host is offline. Waiting to reconnect."
        case .awaitingHuman: "Your input is needed in the Agent tab."
        }
    }
}
