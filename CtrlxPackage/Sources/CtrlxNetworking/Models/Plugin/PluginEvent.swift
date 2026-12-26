import Foundation

// MARK: - PluginEvent

/// The single carrier for everything a plugin wants to change about app state.
/// There is no second mechanism. A core returns one from `handleIngress` or
/// pushes one via `host.emit`; a single dispatcher fans its fields out to the
/// state, notification, and app-action sinks (spec §5).
public struct PluginEvent: Codable, Sendable, Equatable {
    public let pluginID: String
    public let sessionID: String

    /// The session's new state, or `nil` for "no opinion, leave it unchanged".
    /// Replaces the former working/attention/responseRequest trio (spec §3); the
    /// open response form, when any, rides the `awaiting*` cases. A `nil`-state
    /// event still flows for its `notification` / `appActions`.
    public let state: AgentState?

    /// Monotonic native input index, scoped to one conversation. Lets a Host
    /// reject delayed Working observations after that input has already ended.
    public var nativeStateRevision: Int?
    /// Tool completion evidence from a native hook, accepted only with its peer.
    public var completedNativeToolID: String?
    public var completedNativePermissionFingerprint: String?

    /// A pre-baked Mac notification + iOS push (strings formatted by the core).
    public let notification: NotificationSpec?
    /// Completion/cancellation of a previously announced tool question.
    public var resolvedQuestionIDs: [String]?
    /// Resolve this session's questions whose known sourceSequence precedes
    /// this event. Independent of the sidecar's retained call IDs after a restart.
    public var allQuestionsResolved: Bool?

    /// Discrete agent-blind Mac-side triggers (markdown suggestion, pane close…).
    public let appActions: [AppAction]

    /// Bootstraps the `AgentSession`↔pane mapping (from the ingress context).
    public let tmuxPane: String?

    /// Lets the app render the project name before any tmux refresh tick.
    public let projectPath: String?

    /// The session's current permission mode (`default` / `plan` / `acceptEdits`
    /// / `bypassPermissions`), when the originating hook carried one. `nil` means
    /// "no opinion, leave it unchanged" — most events don't carry it. This is the
    /// hook-channel seed for the *current* mode so a session that starts in a
    /// non-default mode shows its chip immediately, without waiting for an OTEL
    /// `permission_mode_changed` event (which only fires on a change; issue #597).
    public let permissionMode: String?

    /// Native lifecycle evidence; the Host still authenticates its process and conversation.
    public var conversationStarted: Bool?

    /// Monotonic event order from a resident bridge. Scoped by the Host to the
    /// kernel-authenticated sender process, never used as Agent identity.
    public var sourceSequence: UInt64?

    /// Native turn evidence consumed locally by the workflow executor. Its
    /// claimed source is accepted only with a separate kernel peer snapshot.
    public var workflow: PluginWorkflowEvent?

    /// A Stop with an empty reply can attribute an alert but supplies no result.
    public var emptyStopTurn: PluginWorkflowTurn?

    public var completionTurn: PluginWorkflowTurn? {
        if let workflow, workflow.kind == .stopCandidate || workflow.kind == .interrupted {
            return .init(nativeTurnID: workflow.nativeTurnID, transcriptPath: workflow.transcriptPath)
        }
        return emptyStopTurn
    }

    /// Capability reported by the actual hook bridge, accepted only after the
    /// Host verifies its kernel peer. Zero identifies a legacy bridge.
    public var workflowBridgeVersion: Int?

    /// Advisory hint that the active root session's native title changed
    /// (for example OpenCode `session.updated`). Host still verifies identity
    /// and reads the authoritative native title before renaming any tab.
    public var sessionTitleChanged: Bool?

    public init(
        pluginID: String,
        sessionID: String,
        state: AgentState? = nil,
        notification: NotificationSpec? = nil,
        appActions: [AppAction] = [],
        tmuxPane: String? = nil,
        projectPath: String? = nil,
        permissionMode: String? = nil,
        workflow: PluginWorkflowEvent? = nil,
        workflowBridgeVersion: Int? = nil,
        conversationStarted: Bool? = nil,
        sourceSequence: UInt64? = nil,
        sessionTitleChanged: Bool? = nil
    ) {
        self.pluginID = pluginID
        self.sessionID = sessionID
        self.state = state
        self.notification = notification
        self.appActions = appActions
        self.tmuxPane = tmuxPane
        self.projectPath = projectPath
        self.permissionMode = permissionMode
        self.workflow = workflow
        self.workflowBridgeVersion = workflowBridgeVersion
        self.conversationStarted = conversationStarted
        self.sourceSequence = sourceSequence
        self.sessionTitleChanged = sessionTitleChanged
    }
}

// MARK: - NotificationSpec

/// A pre-formatted notification. The core owns the copy; the app surfaces a Mac
/// notification AND pushes it to iOS.
public struct NotificationSpec: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case replyEnded
        case failed
        case interrupted
        case question
        case approval
        case progress

        public var title: String {
            switch self {
            case .replyEnded: "Turn ended"
            case .failed: "Turn failed"
            case .interrupted: "Turn interrupted"
            case .question: "Needs your answer"
            case .approval: "Needs approval"
            case .progress: "Progress update"
            }
        }

        public var eventType: String {
            "agent.\(rawValue)"
        }
    }

    public let title: String
    public let body: String
    /// Optional so older sidecars and saved events retain their original copy.
    public let kind: Kind?
    /// Questions also alert a foreground Viewer; absent on older plugin events.
    public let isQuestion: Bool?
    /// Stable question identity supplied by the plugin, independent of queue size.
    public let questionID: String?

    public init(title: String, body: String, isQuestion: Bool? = nil, questionID: String? = nil, kind: Kind? = nil) {
        self.title = title
        self.body = body
        self.kind = kind
        self.isQuestion = isQuestion
        self.questionID = questionID
    }
}

// MARK: - AppAction

/// The closed, agent-blind vocabulary of Mac-side feature triggers a plugin can
/// fire (spec §6). The app owns the behavior; the core only states intent.
public enum AppAction: Codable, Sendable, Equatable {
    /// The core saw a write to a `.md`/`.markdown` path; surface an "open this
    /// file?" prompt. `projectDir`, when known, is the project root the file
    /// belongs to — the app roots the opened file tab there (so the tree and the
    /// relative-path header use the project, not the file's immediate folder).
    case openFileSuggestion(sessionID: String, path: String, displayName: String, isPlan: Bool, projectDir: String?)

    /// Clear outstanding file suggestions (e.g. on prompt submit).
    case dismissFileSuggestions(sessionID: String)

    /// The core signals a session end (any reason). The app resets the pane's
    /// session-scoped state — e.g. yolo mode, so a fresh session doesn't inherit
    /// it. `closePaneEligible == true` means BOTH that the agent exited cleanly at
    /// the prompt AND that the per-agent `closePaneOnSessionEnd` setting is on (the
    /// core folds in both); the app closes the pane whenever the flag is true and
    /// checks no pref of its own. The app still owns yolo (reset on every end).
    case sessionEnded(sessionID: String, closePaneEligible: Bool)
}
