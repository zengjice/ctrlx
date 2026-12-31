import Foundation
import SwiftUI

private struct AgentWorkflowNowKey: EnvironmentKey {
    static let defaultValue: @Sendable () -> Date = Date.init
}

extension EnvironmentValues {
    var agentWorkflowNow: @Sendable () -> Date {
        get { self[AgentWorkflowNowKey.self] }
        set { self[AgentWorkflowNowKey.self] = newValue }
    }
}
