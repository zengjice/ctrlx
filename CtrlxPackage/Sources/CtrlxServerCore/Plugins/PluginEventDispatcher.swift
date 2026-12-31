#if os(macOS)
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Foundation
    import Synchronization

    /// The single, agent-blind consumer of every `PluginEvent` (spec §5). A core
    /// returns one from `handleIngress` or pushes one via `host.emit`; this
    /// dispatcher fans its fields out to injected sink closures. There is exactly
    /// one path — no second mechanism, no per-field callbacks on the host.
    ///
    /// It depends on **nothing** in `AppCoordinator`: the wiring phase supplies the
    /// real sink closures (state → `AgentSession`, notification → Mac + iOS push,
    /// app actions → Mac features). For now the closures default to no-ops and the
    /// unit tests inject recording closures.
    ///
    /// An `actor` so it stays `Sendable` while it owns the (now stateless) fan-out.
    public actor PluginEventDispatcher {
        // MARK: - Sink closure signatures
        //
        // The wiring phase (AppCoordinator) supplies these. Keep them flat and
        // value-typed so the dispatcher never reaches back into app state.

        /// The session's state changed. Drives `AgentSession.state` and the
        /// `agent_session_status` push. Also the sole open/retract-form signal: an
        /// `awaiting*` state opens the form, any other state retracts it.
        public typealias StateSink = @Sendable (
            _ pluginID: String,
            _ sessionID: String,
            _ state: AgentState,
            _ tmuxPane: String?,
            _ projectPath: String?,
            _ permissionMode: String?
        ) async -> Void

        /// A pre-baked notification to surface Mac-side and push to iOS.
        /// `paneID` is the tmux pane (falling back to the agent session id) so the
        /// push can be associated with its session. `state` is the event's
        /// (effective) state when it carried one — an `awaiting*` state lets the
        /// push offer action buttons for the open form (issue #710); `nil` for
        /// bare notifications.
        public typealias NotificationSink = @Sendable (
            _ pluginID: String,
            _ paneID: String,
            _ notification: NotificationSpec,
            _ state: AgentState?
        ) async -> Void

        /// Silently approve an auto-approvable permission on a yolo pane: deliver
        /// `.permission(.allow)` to the owning core. The session is kept `.working`
        /// (the awaiting transition is dropped) and the notification is suppressed.
        public typealias AutoApproveSink = @Sendable (
            _ pluginID: String,
            _ sessionID: String,
            _ requestID: String
        ) async -> Bool

        /// One discrete agent-blind Mac-side trigger (markdown suggestion, pane close…).
        public typealias AppActionSink = @Sendable (_ action: AppAction, _ event: PluginEvent, _ peer: PluginIngressPeer?, _ origin: PluginEventOrigin?) async -> Void

        public typealias WorkflowSink = @Sendable (_ event: PluginEvent, _ peer: PluginIngressPeer) async -> Void

        /// Whether the pane is in yolo mode (queried Mac-side). Used to decide
        /// whether to auto-approve an auto-approvable permission silently. The core
        /// never learns about yolo — this is purely app state.
        public typealias AutoApproveCheck = @Sendable (_ paneID: String) async -> Bool

        // MARK: - Stored sinks

        private let onState: StateSink
        private let onNotification: NotificationSink
        private let onQuestions: @Sendable (PluginEvent) async -> Void
        private let onAutoApprove: AutoApproveSink
        private let onAppAction: AppActionSink
        private let isYoloModeEnabled: AutoApproveCheck
        private let onWorkflow: WorkflowSink
        private let onUnconfirmedSubmission: WorkflowSink
        private let shouldSuppressAgentCompletion: @Sendable (PluginEvent, PluginIngressPeer) async -> Bool
        private let onSessionTitleChanged: @Sendable (PluginEvent, PluginIngressPeer?) async -> Void
        public typealias CurrentEventSink = @Sendable (
            _ event: PluginEvent,
            _ peer: PluginIngressPeer?,
            _ recordSequence: Bool,
            _ operation: @escaping @Sendable () async -> Void
        ) async -> Bool
        private let withCurrentEvent: CurrentEventSink
        public typealias NativePermissionCheck = @Sendable (PluginEvent, NativePermissionRequest, Bool) async -> Bool
        private let nativePermissionCheck: NativePermissionCheck

        // MARK: - Initialization

        public init(
            onState: @escaping StateSink = { _, _, _, _, _, _ in },
            onNotification: @escaping NotificationSink = { _, _, _, _ in },
            onQuestions: @escaping @Sendable (PluginEvent) async -> Void = { _ in },
            onAutoApprove: @escaping AutoApproveSink = { _, _, _ in false },
            onAppAction: @escaping AppActionSink = { _, _, _, _ in },
            isYoloModeEnabled: @escaping AutoApproveCheck = { _ in false },
            onWorkflow: @escaping WorkflowSink = { _, _ in },
            onUnconfirmedSubmission: @escaping WorkflowSink = { _, _ in },
            shouldSuppressAgentCompletion: @escaping @Sendable (PluginEvent, PluginIngressPeer) async -> Bool = { _, _ in false },
            onSessionTitleChanged: @escaping @Sendable (PluginEvent, PluginIngressPeer?) async -> Void = { _, _ in },
            nativePermissionCheck: NativePermissionCheck? = nil,
            withCurrentEvent: @escaping CurrentEventSink = { _, _, _, operation in
                await operation()
                return true
            }
        ) {
            self.onState = onState
            self.onNotification = onNotification
            self.onQuestions = onQuestions
            self.onAutoApprove = onAutoApprove
            self.onAppAction = onAppAction
            self.isYoloModeEnabled = isYoloModeEnabled
            self.onWorkflow = onWorkflow
            self.onUnconfirmedSubmission = onUnconfirmedSubmission
            self.shouldSuppressAgentCompletion = shouldSuppressAgentCompletion
            self.onSessionTitleChanged = onSessionTitleChanged
            self.withCurrentEvent = withCurrentEvent
            self.nativePermissionCheck = nativePermissionCheck ?? { event, _, eligible in
                guard eligible, let pane = event.tmuxPane else { return false }
                return await isYoloModeEnabled(pane)
            }
        }

        // MARK: - Dispatch

        public func nativeToolAutoApproval(_ event: PluginEvent, ingressPeer: PluginIngressPeer?) async -> Bool {
            guard let ingressPeer, let pane = event.tmuxPane else { return false }
            let decision = Mutex(false)
            let check = isYoloModeEnabled
            // Pre-dispatch policy check: do not consume (peer, sourceSequence),
            // otherwise the same PreToolUse frame's deferred permission prompt
            // is rejected as a replay when it later dispatches.
            let current = await withCurrentEvent(event, ingressPeer, false) {
                let enabled = await check(pane)
                decision.withLock { $0 = enabled }
            }
            return current && decision.withLock { $0 }
        }

        /// Decide before publishing state: Viewer traffic must not delay the
        /// synchronous native hook response. This path never sends approval keys.
        public func decideNativePermission(_ event: PluginEvent, request: NativePermissionRequest, ingressPeer: PluginIngressPeer?) async -> Bool {
            guard
                let ingressPeer, event.tmuxPane != nil,
                case let .awaitingPermission(permission, _) = event.state else { return false }
            let decision = Mutex(false)
            let current = await withCurrentEvent(event, ingressPeer, false) {
                let allowed = await self.nativePermissionCheck(event, request, permission.isAutoApprovable)
                decision.withLock { $0 = allowed }
            }
            return current && decision.withLock { $0 }
        }

        /// The ingress FIFO publishes after releasing the reply continuation,
        /// before consuming subsequent frames. Revalidate the owner after the hop.
        public func publishNativePermission(_ event: PluginEvent, autoApproved: Bool, ingressPeer: PluginIngressPeer?) async {
            guard let ingressPeer, let pane = event.tmuxPane else { return }
            guard case let .awaitingPermission(permission, requestID) = event.state else {
                await dispatch(event, ingressPeer: ingressPeer)
                return
            }
            _ = await withCurrentEvent(event, ingressPeer, true) {
                let manual = PermissionRequest(
                    title: permission.title,
                    description: permission.description,
                    isAutoApprovable: false,
                    suggestions: permission.suggestions,
                    allowsCustomInstructions: permission.allowsCustomInstructions
                )
                let state: AgentState = autoApproved ? .working : .awaitingPermission(manual, requestID: requestID)
                await self.onState(event.pluginID, event.sessionID, state, event.tmuxPane, event.projectPath, event.permissionMode)
                if !autoApproved, let notification = event.notification {
                    await self.onNotification(event.pluginID, pane, notification, state)
                }
            }
        }

        /// Fan one envelope out to the sinks (spec §5).
        public func dispatch(_ event: PluginEvent, ingressPeer: PluginIngressPeer? = nil, origin: PluginEventOrigin? = nil) async {
            let isAdvisoryTitleOnly = event.sessionTitleChanged == true
                && event.state == nil
                && event.notification == nil
                && event.appActions.isEmpty
                && event.workflow == nil
                && event.resolvedQuestionIDs == nil
                && event.allQuestionsResolved != true
            if isAdvisoryTitleOnly {
                await onSessionTitleChanged(event, ingressPeer)
                return
            }

            // A final Stop can complete the run while it is being routed.
            let quietCompletion: Bool
            if
                case .doneWorking = event.state,
                event.completionTurn != nil || event.workflow?.kind == .failed,
                event.notification?.isQuestion != true, let ingressPeer {
                quietCompletion = await shouldSuppressAgentCompletion(event, ingressPeer)
            } else {
                quietCompletion = false
            }
            if
                event.workflow?.kind != .submitted,
                event.workflow != nil || event.workflowBridgeVersion != nil,
                let ingressPeer {
                await onWorkflow(event, ingressPeer)
            }

            // An end envelope must be validated as a whole before it touches
            // live state. Its idle state could otherwise overwrite a successor.
            if
                event.appActions.contains(where: {
                    if case .sessionEnded = $0 {
                        true
                    } else {
                        false
                    }
                }) {
                for action in event.appActions {
                    guard case .sessionEnded = action else { continue }
                    await onAppAction(action, event, ingressPeer, origin)
                }
                return
            }

            let isCurrent = await withCurrentEvent(event, ingressPeer, true) {
                await self.dispatchCurrent(event, ingressPeer: ingressPeer, quietCompletion: quietCompletion)
            }
            if !isCurrent {
                AntigravityHookTiming.current?.record(.rejected)
            }
            if !isCurrent, event.workflow?.kind == .submitted, let ingressPeer {
                await onUnconfirmedSubmission(event, ingressPeer)
            }
        }

        private func dispatchCurrent(_ event: PluginEvent, ingressPeer: PluginIngressPeer?, quietCompletion: Bool) async {
            // A submission can change the workflow's current turn.
            if event.workflow?.kind == .submitted, let ingressPeer {
                await onWorkflow(event, ingressPeer)
            }
            let paneID = event.tmuxPane ?? event.sessionID
            if event.notification?.isQuestion == true || event.resolvedQuestionIDs != nil || event.allQuestionsResolved == true {
                await onQuestions(event)
            }
            if let state = event.state {
                // Yolo auto-approve (spec §6): an auto-approvable permission on a
                // yolo pane is approved silently — deliver .allow, keep the session
                // working, and suppress the notification. The form is never shown.
                // A non-awaiting state IS the retract: there is no separate signal.
                var effectiveState = state
                if quietCompletion {
                    effectiveState = .idle
                }
                var suppressNotification = false
                if
                    case let .awaitingPermission(permission, requestID) = state,
                    permission.isAutoApprovable,
                    await isYoloModeEnabled(paneID),
                    await onAutoApprove(event.pluginID, paneID, requestID) {
                    effectiveState = .working
                    suppressNotification = true
                }
                await onState(
                    event.pluginID,
                    event.sessionID,
                    effectiveState,
                    event.tmuxPane,
                    event.projectPath,
                    event.permissionMode
                )
                if let notification = event.notification, !suppressNotification, !quietCompletion {
                    await onNotification(event.pluginID, paneID, notification, effectiveState)
                }
            } else if let notification = event.notification {
                // No state opinion — a bare notification push (decoupled, spec §5).
                await onNotification(event.pluginID, paneID, notification, nil)
            }

            // App actions.
            for action in event.appActions {
                await onAppAction(action, event, ingressPeer, nil)
            }
            if event.sessionTitleChanged == true {
                await onSessionTitleChanged(event, ingressPeer)
            }
        }
    }
#endif
