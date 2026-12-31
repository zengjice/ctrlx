#if os(macOS)
    import CtrlxServerWorkflows
    import CtrlxServerWorkflowsTestSupport
    import Foundation
    import Testing

    extension AgentInteractionTestSupport {
        convenience init(verificationTimeout: Duration = .seconds(60), nativeChat: Bool = false) async throws {
            try await self.init(
                verificationTimeout: verificationTimeout,
                nativeChat: nativeChat,
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
        }

        func restartInteraction(verificationTimeout: Duration = .seconds(60)) async throws {
            try await restartInteraction(
                verificationTimeout: verificationTimeout,
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
        }

        static func readOnly(
            root: URL,
            hostID: UUID,
            workflows: AgentWorkflowService
        ) async throws -> AgentMessageService {
            try await readOnly(
                root: root,
                hostID: hostID,
                workflows: workflows,
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
        }
    }
#endif
