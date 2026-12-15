import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowRetryLabel: View {
    let status: AgentWorkflowRetryStatus

    var body: some View {
        if let deadline = status.notBefore {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = deadline.timeIntervalSince(context.date).rounded(.up)
                if remaining > 0 {
                    Text("\(status.message) in \(remaining, format: .number)s")
                        .monospacedDigit()
                } else {
                    Text("\(status.message) · Waiting for the Host…")
                }
            }
        } else {
            Text(status.message)
        }
    }
}
