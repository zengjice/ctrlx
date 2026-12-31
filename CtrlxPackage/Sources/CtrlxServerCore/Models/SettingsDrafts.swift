import Observation

/// Unapplied edits belong to the Settings window, not to the running services.
@MainActor
@Observable
final package class SettingsDrafts {
    package var selectedPluginID = ""
    package var agentCommands: [String: String] = [:]
    package var tmux: TmuxSettingsDraft?

    package init() { }

    package func discard() {
        agentCommands.removeAll()
        tmux = nil
    }
}
