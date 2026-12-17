import CtrlxNetworking
import Foundation

/// A response keeps its original destination while the core translates it and
/// awaits text/key delivery. Native actor calls inherit this task-local value;
/// the sidecar adapter carries it across its ordered RPC notification stream.
struct PluginResponseContext: Sendable {
    @TaskLocal static var current: PluginResponseContext?

    let pluginID: String
    let paneID: String
    let workspaceIdentity: WorkspacePaneIdentity?
    let agentPluginID: String?
    let conversationID: String?
    let processRuntimeID: String?
    let requestID: String?
    let pendingQuestion: Bool
    let requiresYolo: Bool

    init(pluginID: String, pane: PaneState, requestID: String?, expectedWorkspacePane: WorkspacePaneIdentity? = nil, pendingQuestion: Bool = false, requiresYolo: Bool = false) throws {
        self.pluginID = pluginID
        self.paneID = pane.paneId
        self.workspaceIdentity = expectedWorkspacePane ?? pane.workspaceIdentity
        self.agentPluginID = pane.agentSession?.pluginID
        self.conversationID = pane.claudeSessionID
        self.processRuntimeID = pane.agentSession?.processRuntimeID
        self.requestID = requestID
        self.pendingQuestion = pendingQuestion
        self.requiresYolo = requiresYolo
        guard agentPluginID == nil || agentPluginID == pluginID else { throw Failure.changed }
        try validate(pluginID: pluginID, paneID: paneID, pane: pane)
    }

    func validate(pluginID: String, paneID: String, pane: PaneState?) throws {
        try Task.checkCancellation()
        if
            requestID != nil, case let .awaitingPermission(request, _) = pane?.agentSession?.state,
            request.requiresNativeApproval == true {
            throw Failure.nativeApproval
        }
        guard
            let pane,
            self.pluginID == pluginID, self.paneID == paneID,
            workspaceIdentity?.isSamePane(as: pane.workspaceIdentity) ?? (pane.workspaceIdentity == nil),
            agentPluginID == pane.agentSession?.pluginID,
            conversationID == pane.claudeSessionID,
            processRuntimeID == pane.agentSession?.processRuntimeID,
            requestID == nil || (pendingQuestion
                ? pane.agentSession?.pendingQuestionIDs?.contains(requestID ?? "") == true && pane.agentSession?.state.openForm == nil
                : requestID == pane.agentSession?.state.openForm?.requestID) else {
            throw Failure.changed
        }
    }

    enum Failure: LocalizedError {
        case changed
        case nativeApproval
        var errorDescription: String? {
            switch self {
            case .changed: "The Agent request or terminal changed before the response was delivered."
            case .nativeApproval: "Review this native approval in the Agent terminal."
            }
        }
    }
}
