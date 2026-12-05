/// Native rename commands understood by a plugin's supported interactive CLI.
public enum AgentSessionRenameCommand: Sendable {
    case inline(String)
    case dialog(command: String, title: String)
}

public protocol AgentSessionRenaming: AgentWorkflowProviding {
    nonisolated var sessionRenameCommand: AgentSessionRenameCommand { get }
}
