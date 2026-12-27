import CtrlxNetworking
import Dependencies
import SwiftUI

/// A pane keeps its terminal and, once opened, chat renderer mounted. Switching
/// presentation does not replace the native Agent or its terminal stream.
@MainActor
public struct AgentChatPane<Terminal: View>: View {
    let endpoint: AgentChatEndpoint?
    let fileSource: ((AgentWorkflowInstance) throws -> FileBrowserSource)?
    let terminal: (Bool) -> Terminal
    let onModeChange: (Bool) -> Void
    let isActive: Bool
    let onActivate: () -> Void
    let showsHeader: Bool
    @Environment(\.agentChatEnabled) private var isChatEnabled
    @Environment(\.agentChatPresentation) private var sharedPresentation
    @Environment(\.isRoomWorkspaceVisible) private var isRoomWorkspaceVisible
    @State private var localPresentation = AgentChatPresentation()
    @State private var openedChat = false
    @Dependency(PreferencesService.self) private var preferences
    private var canPresentChat: Bool {
        guard isChatEnabled else { return false }
        return endpoint.map { $0.isSupported || (openedChat && !$0.isReady) } ?? false
    }

    private var presentation: AgentChatPresentation {
        sharedPresentation ?? localPresentation
    }

    private var showsChat: Bool {
        get { isChatEnabled && (endpoint.map { presentation.showsChat(for: $0) } ?? false) }
        nonmutating set {
            if let endpoint {
                presentation.setChat(newValue, for: endpoint)
            }
        }
    }

    private var isShowingChat: Bool {
        showsChat && canPresentChat
    }

    public init(endpoint: AgentChatEndpoint?, isActive: Bool = true, showsHeader: Bool = true, onActivate: @escaping () -> Void = { }, fileSource: ((AgentWorkflowInstance) throws -> FileBrowserSource)? = nil, onModeChange: @escaping (Bool) -> Void = { _ in }, @ViewBuilder terminal: @escaping (Bool) -> Terminal) {
        self.endpoint = endpoint
        self.isActive = isActive
        self.onActivate = onActivate
        self.showsHeader = showsHeader
        self.fileSource = fileSource
        self.onModeChange = onModeChange
        self.terminal = terminal
    }

    public var body: some View {
        VStack(spacing: 0) {
            if showsHeader, let endpoint, canPresentChat {
                HStack {
                    Text(endpoint.title).font(.caption.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 8)
                    AgentChatDisplayModePicker(endpoint: endpoint, presentation: presentation)
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                Divider()
            }
            let effectiveTerminalVisible = !isShowingChat && isRoomWorkspaceVisible
            ZStack {
                terminal(effectiveTerminalVisible)
                    .environment(\.agentChatTerminalVisible, effectiveTerminalVisible)
                    .opacity(isShowingChat ? 0 : 1)
                    .allowsHitTesting(!isShowingChat && isRoomWorkspaceVisible)
                    .accessibilityHidden(isShowingChat || !isRoomWorkspaceVisible)
                if openedChat, let endpoint {
                    AgentChatConversationView(endpoint: endpoint, isVisible: isShowingChat && isRoomWorkspaceVisible, isActive: isActive && isRoomWorkspaceVisible, onActivate: onActivate, fileSource: fileSource, openTerminal: { showsChat = false }, preferences: preferences)
                        .id(endpoint.id)
                        .opacity(isShowingChat ? 1 : 0)
                        .allowsHitTesting(isShowingChat && isRoomWorkspaceVisible)
                        .accessibilityHidden(!isShowingChat || !isRoomWorkspaceVisible)
                }
            }
            .ctrlxAnimation(.snappy, value: isShowingChat)
        }
        .task(id: endpoint?.preferenceKey) {
            updatePresentation()
        }
        .onChange(of: isShowingChat) { updatePresentation() }
    }

    private func updatePresentation() {
        // A mode preference alone must not retain an unsupported Host's Chat offline.
        openedChat = openedChat || isShowingChat
        onModeChange(isShowingChat)
    }
}

private struct AgentChatTerminalVisibilityKey: EnvironmentKey {
    static let defaultValue = true
}

private struct RoomWorkspaceVisibilityKey: EnvironmentKey {
    static let defaultValue = true
}

public extension EnvironmentValues {
    var agentChatTerminalVisible: Bool {
        get { self[AgentChatTerminalVisibilityKey.self] }
        set { self[AgentChatTerminalVisibilityKey.self] = newValue }
    }

    var isRoomWorkspaceVisible: Bool {
        get { self[RoomWorkspaceVisibilityKey.self] }
        set { self[RoomWorkspaceVisibilityKey.self] = newValue }
    }
}

public extension View {
    func agentChat(endpoint: AgentChatEndpoint?, isActive: Bool = true, showsHeader: Bool = true, onActivate: @escaping () -> Void = { }, fileSource: ((AgentWorkflowInstance) throws -> FileBrowserSource)? = nil, onModeChange: @escaping (Bool) -> Void = { _ in }) -> some View {
        AgentChatPane(endpoint: endpoint, isActive: isActive, showsHeader: showsHeader, onActivate: onActivate, fileSource: fileSource, onModeChange: onModeChange) { _ in self }
    }
}

extension AgentChatSnapshot {
    var composerNotice: String? {
        guard let pendingMessage else { return inputIssue }
        // Older Hosts sent this placeholder even for an ordinary running turn.
        // Only suppress the display text. The pending ID still blocks sends.
        if let inputIssue, inputIssue != "This Agent has an unfinished message. Open its terminal for questions or approvals." {
            return inputIssue
        }
        guard pendingMessage.instance.matchesBinding(instance) else {
            return "A previous message is still pending."
        }
        guard instance.readiness != .busy, form == nil, (pendingQuestionCount ?? 0) == 0 else { return nil }
        return "Waiting for the Agent to finish the previous message."
    }
}

@MainActor
struct AgentChatConversationView: View {
    let endpoint: AgentChatEndpoint
    let isVisible: Bool
    var isActive = true
    var onActivate: () -> Void = { }
    let fileSource: ((AgentWorkflowInstance) throws -> FileBrowserSource)?
    let openTerminal: @MainActor () -> Void
    @State private var drafts: ChatDrafts
    @State private var artifactReader = AgentChatArtifactReader()
    @Dependency(ClipboardClient.self) private var clipboard

    init(endpoint: AgentChatEndpoint, isVisible: Bool, isActive: Bool = true, onActivate: @escaping () -> Void = { }, fileSource: ((AgentWorkflowInstance) throws -> FileBrowserSource)?, openTerminal: @escaping @MainActor () -> Void, preferences: PreferencesService) {
        self.endpoint = endpoint
        self.isVisible = isVisible
        self.isActive = isActive
        self.onActivate = onActivate
        self.fileSource = fileSource
        self.openTerminal = openTerminal
        self._drafts = State(initialValue: ChatDrafts(preferences: preferences, namespace: "agent.chat.draft."))
    }

    var body: some View {
        ChatConversationView(
            adapter: .agentChat(endpoint: endpoint, artifactReader: artifactReader, fileSource: fileSource, openTerminal: openTerminal),
            drafts: drafts,
            isVisible: isVisible,
            isActive: isActive,
            onActivate: onActivate,
            clipboard: _clipboard
        )
    }
}
