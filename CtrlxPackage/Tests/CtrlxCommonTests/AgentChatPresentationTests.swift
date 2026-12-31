import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

@MainActor
struct AgentChatPresentationTests {
    private func endpoint(_ id: String) -> AgentChatEndpoint {
        .init(id: id, title: "Agent", target: .init(workspacePane: .init(serverID: "test", sessionID: UUID(), windowID: UUID(), paneID: UUID()), pluginID: "codex", conversationID: "native"), connected: { true }, supported: { true }) { _ in
            Issue.record("Choosing a display mode must not send an Agent request")
            return .init(hostID: UUID())
        }
    }

    @Test
    func newPanesFollowPlatformDefaultsWithoutWritingAnExplicitChoice() {
        let macPreferences = PreferencesService.inMemory()
        let macPresentation = AgentChatPresentation(preferences: macPreferences, defaultShowsChat: false)
        let first = endpoint("host:first"), second = endpoint("host:second")
        #if os(macOS)
            #expect(!AgentChatPresentation.platformDefaultShowsChat)
        #else
            #expect(AgentChatPresentation.platformDefaultShowsChat)
        #endif
        #expect(!macPresentation.showsChat(for: first))
        #expect(macPreferences.optionalBool(first.preferenceKey) == nil)
        macPresentation.setChat(true, for: first)
        #expect(macPresentation.showsChat(for: first))
        #expect(!macPresentation.showsChat(for: second))
        #expect(macPreferences.optionalBool(second.preferenceKey) == nil)
        #expect(AgentChatPresentation(preferences: macPreferences, defaultShowsChat: false).showsChat(for: first))

        let iosPreferences = PreferencesService.inMemory()
        let iosPresentation = AgentChatPresentation(preferences: iosPreferences, defaultShowsChat: true)
        #expect(iosPresentation.showsChat(for: first))
        #expect(iosPreferences.optionalBool(first.preferenceKey) == nil)
        iosPresentation.setChat(false, for: first)
        #expect(!iosPresentation.showsChat(for: first))
        #expect(iosPresentation.showsChat(for: second))
        #expect(iosPreferences.optionalBool(second.preferenceKey) == nil)
        #expect(!AgentChatPresentation(preferences: iosPreferences, defaultShowsChat: true).showsChat(for: first))
    }

    @Test(arguments: [false, true])
    func explicitChoicesSurviveReloadAndStayDeviceLocal(chat: Bool) {
        let macPreferences = PreferencesService.inMemory(), iosPreferences = PreferencesService.inMemory()
        let target = endpoint("host:pane")
        let mac = AgentChatPresentation(preferences: macPreferences, defaultShowsChat: false)
        mac.binding(for: target).wrappedValue = chat
        #expect(AgentChatPresentation(preferences: macPreferences, defaultShowsChat: false).showsChat(for: target) == chat)
        #expect(AgentChatPresentation(preferences: iosPreferences, defaultShowsChat: true).showsChat(for: target))
        #expect(iosPreferences.optionalBool(target.preferenceKey) == nil)
    }

    @Test("R1: ChatConversationView stopWaitingTarget resolves resending failed messages for both role and project chats while ignoring plain failed messages")
    func stopWaitingTargetSupportsResendingAndPreservesPendingAndPlainFailed() {
        let hostID = UUID()
        let instance = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 42,
            processRuntimeID: "rt-42",
            workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%5",
            conversationID: UUID().uuidString,
            displayName: "Orbie",
            workingDirectory: "/work",
            capabilities: nil,
            readiness: .ready
        )
        let resendingID = UUID()
        let failedID = UUID()
        let pendingID = UUID()
        let resendingMsg = RichChatMessage(
            id: resendingID,
            text: "Check status",
            answer: nil,
            pending: false,
            issue: "stream disconnected",
            actions: [.init(id: "stop", title: "Stop Waiting")],
            recovery: .init(retryMessageID: UUID(), phase: .resending, detail: "Retrying in 10s")
        )
        let plainFailedMsg = RichChatMessage(
            id: failedID,
            text: "Old failed",
            answer: nil,
            pending: false,
            issue: "stream disconnected"
        )
        let pendingMsg = RichChatMessage(
            id: pendingID,
            text: "Running",
            answer: nil,
            pending: true,
            actions: [.init(id: "stop", title: "Stop Waiting")]
        )

        let roleSnapshot = ChatPageSnapshot(
            hostID: hostID,
            conversationID: OrbieChatWire.mainConversation,
            title: "Orbie",
            creationID: UUID(),
            instance: instance,
            source: .saved,
            messages: [plainFailedMsg, resendingMsg],
            pendingMessage: nil
        )
        // Role session: `.resending` resolves target even when `pendingMessage == nil`; plain `.failed` stays nil.
        let roleTarget = roleSnapshot.stopWaitingTarget(for: resendingID, isRoleSession: true)
        #expect(roleTarget?.id == resendingID && roleTarget?.instance == instance)
        #expect(roleSnapshot.stopWaitingTarget(for: failedID, isRoleSession: true) == nil)

        // Delegated project Agent chat (`isRoleSession == false`): `.resending` also resolves target.
        let projectTarget = roleSnapshot.stopWaitingTarget(for: resendingID, isRoleSession: false)
        #expect(projectTarget?.id == resendingID && projectTarget?.instance == instance)
        #expect(roleSnapshot.stopWaitingTarget(for: failedID, isRoleSession: false) == nil)

        // Preserved normal pending message path.
        let pendingEntry = AgentChatPendingMessage(id: pendingID, instance: instance)
        let pendingSnapshot = ChatPageSnapshot(
            hostID: hostID,
            conversationID: OrbieChatWire.mainConversation,
            title: "Orbie",
            creationID: UUID(),
            instance: instance,
            source: .saved,
            messages: [pendingMsg],
            pendingMessage: pendingEntry
        )
        #expect(pendingSnapshot.stopWaitingTarget(for: pendingID, isRoleSession: true) == pendingEntry)
        #expect(pendingSnapshot.stopWaitingTarget(for: pendingID, isRoleSession: false) == pendingEntry)
    }
}
