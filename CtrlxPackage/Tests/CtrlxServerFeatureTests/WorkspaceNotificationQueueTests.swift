#if os(macOS)
    @testable import CtrlxCore
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows
    @testable import CtrlxServerRuntime
    @testable import CtrlxServerFeature

    @Suite("Workspace notification banner queue")
    struct WorkspaceNotificationQueueTests {
        @Test("Active notices are ordered strictly by severity with workspace recovery first")
        func priorityOrdering() {
            let all = WorkspaceNotificationQueuePolicy.activeKinds(
                hasWorkspaceRecovery: true,
                hasQuotaRecovery: true,
                hasAppUpdate: true,
                hasAgentCLIUpdate: true,
                hasAgentPluginUpdate: true
            )
            #expect(all == [.workspaceRecovery, .quotaRecovery, .appUpdate, .agentCLIUpdate, .agentPluginUpdate])
        }

        @Test("Inactive notices are omitted cleanly")
        func omitsInactiveNotices() {
            let subset = WorkspaceNotificationQueuePolicy.activeKinds(
                hasWorkspaceRecovery: false,
                hasQuotaRecovery: true,
                hasAppUpdate: false,
                hasAgentCLIUpdate: false,
                hasAgentPluginUpdate: true
            )
            #expect(subset == [.quotaRecovery, .agentPluginUpdate])

            let none = WorkspaceNotificationQueuePolicy.activeKinds(
                hasWorkspaceRecovery: false,
                hasQuotaRecovery: false,
                hasAppUpdate: false,
                hasAgentCLIUpdate: false,
                hasAgentPluginUpdate: false
            )
            #expect(none.isEmpty)
        }
    }
#endif
