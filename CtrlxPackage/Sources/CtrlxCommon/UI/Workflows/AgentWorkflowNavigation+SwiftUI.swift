import CtrlxNetworking
import Foundation
import SwiftUI

private struct AgentWorkflowNavigationKey: EnvironmentKey {
    static let defaultValue: AgentWorkflowNavigation? = nil
}

private struct OpenWorkflowsWindowKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Void)? = nil
}

private struct OpenAgentWorkflowsSheetKey: EnvironmentKey {
    static let defaultValue: (@MainActor (String, WorkspacePaneIdentity) -> Void)? = nil
}

private struct WorkflowWorkspaceVisibleKey: EnvironmentKey {
    static let defaultValue = true
}

public extension EnvironmentValues {
    var agentWorkflowNavigation: AgentWorkflowNavigation? {
        get { self[AgentWorkflowNavigationKey.self] }
        set { self[AgentWorkflowNavigationKey.self] = newValue }
    }

    var openAgentWorkflowsSheet: (@MainActor (String, WorkspacePaneIdentity) -> Void)? {
        get { self[OpenAgentWorkflowsSheetKey.self] }
        set { self[OpenAgentWorkflowsSheetKey.self] = newValue }
    }

    var openWorkflowsWindow: (@MainActor () -> Void)? {
        get { self[OpenWorkflowsWindowKey.self] }
        set { self[OpenWorkflowsWindowKey.self] = newValue }
    }

    var isWorkflowWorkspaceVisible: Bool {
        get { self[WorkflowWorkspaceVisibleKey.self] }
        set { self[WorkflowWorkspaceVisibleKey.self] = newValue }
    }
}
