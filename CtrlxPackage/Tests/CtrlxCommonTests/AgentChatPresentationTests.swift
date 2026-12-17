import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon

@MainActor
struct AgentChatPresentationTests {
    private func endpoint(_ id: String) -> AgentChatEndpoint {
        .init(id: id, title: "Agent", target: .init(workspacePane: .init(serverID: "test", sessionID: UUID(), windowID: UUID(), paneID: UUID()), pluginID: "codex", conversationID: "native"), connected: { true }, supported: { true }) { _ in
            Issue.record("Choosing a display mode must not send an Agent request")
            return .init(hostID: UUID())
        }
    }

    @Test
    func newPanesDefaultToChatWithoutWritingAnExplicitChoice() {
        let preferences = PreferencesService.inMemory()
        let presentation = AgentChatPresentation(preferences: preferences)
        let first = endpoint("host:first"), second = endpoint("host:second")
        #expect(presentation.showsChat(for: first))
        #expect(preferences.optionalBool(first.preferenceKey) == nil)
        presentation.setChat(false, for: first)
        #expect(!presentation.showsChat(for: first))
        #expect(presentation.showsChat(for: second))
        #expect(preferences.optionalBool(second.preferenceKey) == nil)
        #expect(!AgentChatPresentation(preferences: preferences).showsChat(for: first))
    }

    @Test(arguments: [false, true])
    func explicitChoicesSurviveReloadAndStayDeviceLocal(chat: Bool) {
        let macPreferences = PreferencesService.inMemory(), iosPreferences = PreferencesService.inMemory()
        let target = endpoint("host:pane")
        let mac = AgentChatPresentation(preferences: macPreferences)
        mac.binding(for: target).wrappedValue = chat
        #expect(AgentChatPresentation(preferences: macPreferences).showsChat(for: target) == chat)
        #expect(AgentChatPresentation(preferences: iosPreferences).showsChat(for: target))
        #expect(iosPreferences.optionalBool(target.preferenceKey) == nil)
    }
}
