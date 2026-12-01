import CtrlxNetworking
import SwiftUI

@MainActor
public struct AgentLogoutConfirmation: Identifiable {
    public nonisolated var id: UUID {
        request.requestID
    }

    public let request: RestartAgentSession
    private let confirm: @MainActor () -> Void

    public init(request: RestartAgentSession, confirm: @escaping @MainActor () -> Void) {
        self.request = request
        self.confirm = confirm
    }

    public var alert: Alert {
        Alert(
            title: Text("Log Out and Log In?"),
            message: Text("This will stop the Agent in \(request.source.sessionName) and sign out the CLI account shared by this configuration. The same conversation will reopen and may require you to log in again."),
            primaryButton: .destructive(Text("Log Out and Log In"), action: confirm),
            secondaryButton: .cancel()
        )
    }
}

public extension View {
    func agentLogoutConfirmation(_ confirmation: Binding<AgentLogoutConfirmation?>) -> some View {
        background {
            // Legacy item alerts on the same view replace one another.
            Color.clear.alert(item: confirmation) { $0.alert }
        }
    }
}
