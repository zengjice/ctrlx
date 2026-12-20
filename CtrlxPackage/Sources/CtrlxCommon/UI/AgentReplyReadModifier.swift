import CtrlxNetworking
import SwiftUI

public extension View {
    @MainActor
    func onRemoteAgentReplyRead(snapshot: OrbieChatSnapshot?, store: RoomStore?, connection: ViewerConnection?) -> some View {
        let source = snapshot?.replyInstance ?? snapshot?.instance
        return onAgentReplyRead(
            instance: source,
            pane: source.flatMap { store?.paneState(for: $0.paneID, hostId: connection?.id ?? "") },
            message: snapshot?.messages.last, isLatestPage: snapshot?.newerPageStartID == nil,
            isConnected: store?.chatReplyReadBinding(instance: source, connection: connection) != nil
        ) { completion in
            guard let connection else { return }
            store?.acknowledgeChatReply(completion, connection: connection)
        }
    }

    func onAgentReplyRead(
        instance: AgentWorkflowInstance?, pane: PaneState?, message: RichChatMessage?,
        isLatestPage: Bool, isConnected: Bool = true, perform: @escaping (MarkHandled) -> Void
    ) -> some View {
        modifier(AgentReplyReadModifier(instance: instance, pane: pane, message: message, isLatestPage: isLatestPage, isConnected: isConnected, perform: perform))
    }
}

private struct AgentReplyReadModifier: ViewModifier {
    let instance: AgentWorkflowInstance?
    let pane: PaneState?
    let message: RichChatMessage?
    let isLatestPage: Bool
    let isConnected: Bool
    let perform: (MarkHandled) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var isVisible = false
    @State private var hasVisibleArea = false

    private var completion: MarkHandled? {
        guard
            isLatestPage, isConnected, let instance, let pane, let message,
            !message.pending, message.answer?.isEmpty == false || message.issue?.isEmpty == false,
            message.source?.matches(.init(instance)) == true, let completion = message.completionTurn else { return nil }
        let request = MarkHandled(expectedInstance: instance, expectedCompletion: completion)
        return request.matches(pane) ? request : nil
    }

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Bool.self) { geometry in
                geometry.size.width > 0 && geometry.size.height > 0
            } action: { visible in
                hasVisibleArea = visible
                readIfActive()
            }
            .task {
                guard !Task.isCancelled else { return }
                isVisible = true
                readIfActive()
            }
            .onDisappear { isVisible = false }
            .onChange(of: completion) { readIfActive() }
            .onChange(of: scenePhase) { readIfActive() }
    }

    private func readIfActive() {
        guard isVisible, hasVisibleArea, scenePhase == .active, let completion else { return }
        perform(completion)
    }
}
