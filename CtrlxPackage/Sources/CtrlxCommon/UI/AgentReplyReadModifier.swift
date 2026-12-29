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

/// Platform-specific visibility/presence gate for `AgentReplyReadModifier`.
/// Defaults to `.always` so iOS and standalone SwiftUI tests keep existing behavior,
/// while macOS windows inject key-window, minimization, occlusion, and console-presence checks.
public struct AgentReplyReadGate: Sendable {
    public var isWindowActive: Bool
    public var isUserPresent: @MainActor @Sendable () -> Bool
    public var presenceRecoveryEvents: (@Sendable () -> AsyncStream<Void>)?

    public init(
        isWindowActive: Bool = true,
        isUserPresent: @escaping @MainActor @Sendable () -> Bool = { true },
        presenceRecoveryEvents: (@Sendable () -> AsyncStream<Void>)? = nil
    ) {
        self.isWindowActive = isWindowActive
        self.isUserPresent = isUserPresent
        self.presenceRecoveryEvents = presenceRecoveryEvents
    }

    public static let always = Self()
}

private struct AgentReplyReadGateKey: EnvironmentKey {
    static let defaultValue = AgentReplyReadGate.always
}

public extension EnvironmentValues {
    var agentReplyReadGate: AgentReplyReadGate {
        get { self[AgentReplyReadGateKey.self] }
        set { self[AgentReplyReadGateKey.self] = newValue }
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
    @Environment(\.agentReplyReadGate) private var readGate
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

    /// Keying the recovery task on the active `MarkHandled` identity ensures a
    /// completion replaced directly by a newer completion (A -> B) restarts the
    /// task with fresh value captures instead of submitting stale receipt A.
    private var presenceRecoveryTarget: MarkHandled? {
        guard
            isVisible,
            hasVisibleArea,
            scenePhase == .active,
            readGate.isWindowActive,
            readGate.presenceRecoveryEvents != nil else { return nil }
        return completion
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
            .task(id: presenceRecoveryTarget) {
                guard presenceRecoveryTarget != nil, let stream = readGate.presenceRecoveryEvents else { return }
                if readIfActive() {
                    return
                }
                for await _ in stream() {
                    guard !Task.isCancelled else { return }
                    if readIfActive() {
                        return
                    }
                }
            }
            .onDisappear { isVisible = false }
            .onChange(of: completion) { readIfActive() }
            .onChange(of: scenePhase) { readIfActive() }
            .onChange(of: readGate.isWindowActive) { readIfActive() }
    }

    @discardableResult
    private func readIfActive() -> Bool {
        guard
            isVisible, hasVisibleArea, scenePhase == .active,
            readGate.isWindowActive, readGate.isUserPresent(),
            let completion else { return false }
        perform(completion)
        return true
    }
}
