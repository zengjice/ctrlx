#if os(macOS)
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Foundation

    /// The live `PluginHost` the runtime hands each core at `initialize` (spec §4).
    /// One instance per active plugin (it carries its own `pluginID`).
    ///
    /// It owns no app state of its own: every method forwards to an injected sink
    /// or to shared collaborators (`PluginEventDispatcher`, `PluginLogSink`) so the
    /// host stays agent-blind and the wiring phase decides where the calls land.
    /// `Sendable` (a `struct` of `@Sendable` closures + shared actors) so a core
    /// actor can retain and call it freely.
    public struct LivePluginHost: PluginHost {
        /// The plugin this host serves; stamped onto `setProjects` / `sendText` /
        /// `sendKeys` so the wiring layer can resolve session→pane per plugin.
        public let pluginID: String

        /// Full project-list replacement for this plugin (push-based).
        public typealias SetProjectsSink = @Sendable (_ pluginID: String, _ projects: [AgentProject]) async -> Void
        /// Write text to the pane backing a session (verbatim).
        public typealias SendTextSink = @Sendable (_ pluginID: String, _ sessionID: String, _ text: String) async -> Void
        /// Send a key sequence to the pane backing a session.
        public typealias SendKeysSink = @Sendable (_ pluginID: String, _ sessionID: String, _ keys: [PluginTmuxKey]) async -> Void
        /// Resolve the panes currently running this plugin's agent process.
        /// nil preserves an unavailable probe instead of reporting a false exit.
        public typealias AgentPanesSink = @Sendable (_ pluginID: String) async -> [String]?

        private let dispatcher: PluginEventDispatcher
        private let logSink: PluginLogSink
        private let onSetProjects: SetProjectsSink
        private let onSendText: SendTextSink
        private let onSendKeys: SendKeysSink
        private let onNativeFormKeys: (@Sendable (String, String, [PluginTmuxKey]) async -> PluginKeyDeliveryResult)?
        private let onPermissionKeys: @Sendable (String, String, [PluginTmuxKey]) async -> Bool
        private let onAgentPanes: AgentPanesSink
        private let captureObservedPeer: @Sendable (PluginEventOrigin) async -> PluginIngressPeer?
        private let captureTerminal: @Sendable (String) async -> [String]?
        private let captureOrigin: @Sendable (String) async -> PluginEventOrigin?
        private let captureInvocation: @Sendable (PluginEventOrigin) async -> AgentResumeInvocation?

        public init(
            pluginID: String,
            dispatcher: PluginEventDispatcher,
            logSink: PluginLogSink,
            onSetProjects: @escaping SetProjectsSink = { _, _ in },
            onSendText: @escaping SendTextSink = { _, _, _ in },
            onSendKeys: @escaping SendKeysSink = { _, _, _ in },
            onNativeFormKeys: (@Sendable (String, String, [PluginTmuxKey]) async -> PluginKeyDeliveryResult)? = nil,
            onPermissionKeys: @escaping @Sendable (String, String, [PluginTmuxKey]) async -> Bool = { _, _, _ in false },
            onAgentPanes: @escaping AgentPanesSink = { _ in nil },
            captureObservedPeer: @escaping @Sendable (PluginEventOrigin) async -> PluginIngressPeer? = { _ in nil },
            captureTerminal: @escaping @Sendable (String) async -> [String]? = { _ in nil },
            captureOrigin: @escaping @Sendable (String) async -> PluginEventOrigin? = { _ in nil },
            captureInvocation: @escaping @Sendable (PluginEventOrigin) async -> AgentResumeInvocation? = { _ in nil }
        ) {
            self.pluginID = pluginID
            self.dispatcher = dispatcher
            self.logSink = logSink
            self.onSetProjects = onSetProjects
            self.onSendText = onSendText
            self.onSendKeys = onSendKeys
            self.onNativeFormKeys = onNativeFormKeys
            self.onPermissionKeys = onPermissionKeys
            self.onAgentPanes = onAgentPanes
            self.captureOrigin = captureOrigin
            self.captureInvocation = captureInvocation
            self.captureObservedPeer = captureObservedPeer
            self.captureTerminal = captureTerminal
        }

        // MARK: - PluginHost

        public func setProjects(_ projects: [AgentProject]) async {
            await onSetProjects(pluginID, projects)
        }

        public func emit(_ event: PluginEvent) async {
            await dispatcher.dispatch(event)
        }

        public func emit(_ event: PluginEvent, origin: PluginEventOrigin?) async {
            if let origin, event.workflow == nil, event.appActions.isEmpty {
                guard
                    event.pluginID == pluginID, origin.pluginID == pluginID,
                    event.tmuxPane == origin.paneID, event.sessionID == origin.conversationID,
                    let peer = await captureObservedPeer(origin) else { return }
                await dispatcher.dispatch(event, ingressPeer: peer, origin: origin)
                return
            }
            await dispatcher.dispatch(event, origin: origin)
        }

        public func eventOrigin(paneID: String) async -> PluginEventOrigin? {
            await captureOrigin(paneID)
        }

        public func processInvocation(matching origin: PluginEventOrigin) async -> AgentResumeInvocation? {
            guard origin.pluginID == pluginID else { return nil }
            return await captureInvocation(origin)
        }

        public func sendText(sessionID: String, _ text: String) async {
            await onSendText(pluginID, sessionID, text)
        }

        public func sendKeys(sessionID: String, _ keys: [PluginTmuxKey]) async {
            await onSendKeys(pluginID, sessionID, keys)
        }

        public func sendNativeFormKeys(sessionID: String, _ keys: [PluginTmuxKey]) async -> PluginKeyDeliveryResult {
            if let onNativeFormKeys {
                return await onNativeFormKeys(pluginID, sessionID, keys)
            }
            await onSendKeys(pluginID, sessionID, keys)
            return .delivered
        }

        public func sendPermissionKeys(sessionID: String, _ keys: [PluginTmuxKey]) async -> Bool {
            await onPermissionKeys(pluginID, sessionID, keys)
        }

        public func terminalSnapshot(paneID: String) async -> [String]? {
            await captureTerminal(paneID)
        }

        public func agentPanes() async -> [String] {
            await onAgentPanes(pluginID) ?? []
        }

        public func agentPanesIfAvailable() async -> [String]? {
            await onAgentPanes(pluginID)
        }

        public func log(_ line: LogLine) async {
            await logSink.append(line)
        }
    }
#endif
