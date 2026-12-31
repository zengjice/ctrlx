import SwiftUI

private struct AgentModelSwitchesKey: EnvironmentKey {
    static let defaultValue: AgentModelSwitches? = nil
}

public extension EnvironmentValues {
    var agentModelSwitches: AgentModelSwitches? {
        get { self[AgentModelSwitchesKey.self] }
        set { self[AgentModelSwitchesKey.self] = newValue }
    }
}
