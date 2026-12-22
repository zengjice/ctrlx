/// Native rename commands understood by a plugin's supported interactive CLI.
public enum AgentSessionRenameCommand: Sendable {
    case inline(String)
    case dialog(command: String, title: String)
}

public protocol AgentSessionRenaming: AgentWorkflowProviding {
    nonisolated var sessionRenameCommand: AgentSessionRenameCommand { get }
    func renameSessionNative(
        _ title: String,
        context: AgentSessionControlContext,
        beforeWrite: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<String>
}

public extension AgentSessionRenaming {
    func renameSessionNative(
        _: String,
        context _: AgentSessionControlContext,
        beforeWrite _: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<String> {
        .unsupported(reason: "Native session renaming is not supported by this Agent.")
    }
}
