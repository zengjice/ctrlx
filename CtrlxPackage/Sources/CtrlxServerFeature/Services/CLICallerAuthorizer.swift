#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Dependencies
    import DependenciesMacros
    import Foundation

    /// Outcome of a Tier 3B human confirmation prompt on the Mac Host.
    public enum CLIConfirmationOutcome: Sendable, Equatable {
        case approved
        case cancelled
        case timedOut
    }

    /// Dependency client for Tier 3B human-confirmed CLI actions.
    /// Live mode activates an AppKit modal sheet/alert on the Mac Host with a
    /// strict timeout; test mode injects deterministic outcomes without UI.
    @DependencyClient
    public struct CLIOperatorConfirmationClient: Sendable {
        public var confirm: @Sendable (_ title: String, _ message: String, _ timeoutSeconds: TimeInterval) async -> CLIConfirmationOutcome = { _, _, _ in
            .cancelled
        }
    }

    extension CLIOperatorConfirmationClient: DependencyKey {
        public static let liveValue = CLIOperatorConfirmationClient(
            confirm: { title, message, timeoutSeconds in
                await MainActor.run {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = title
                    alert.informativeText = message
                    alert.addButton(withTitle: "Approve")
                    alert.addButton(withTitle: "Cancel")

                    final class TimeoutFlag: @unchecked Sendable {
                        var timedOut = false
                    }
                    let flag = TimeoutFlag()
                    let delay = max(1, timeoutSeconds)
                    let timeoutTask = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(delay))
                        guard !Task.isCancelled else { return }
                        flag.timedOut = true
                        NSApp.abortModal()
                    }
                    NSApp.activate(ignoringOtherApps: true)
                    let response = alert.runModal()
                    timeoutTask.cancel()

                    if flag.timedOut {
                        return .timedOut
                    }
                    return response == .alertFirstButtonReturn ? .approved : .cancelled
                }
            }
        )

        public static let testValue = CLIOperatorConfirmationClient()
        public static let previewValue = CLIOperatorConfirmationClient()
    }

    /// Four-tier authorization model enforced at the local Unix socket boundary.
    public enum CLICallerAuthority: Sendable, Equatable {
        /// Any same-UID local process (read-only queries, basic tmux/notes/cache).
        case generalLocal
        /// Authenticated live Agent operating strictly on its own verified instance.
        case selfAgent
        /// Authenticated live main Orbie process.
        case orbie
        /// Local human/script operator outside all managed Agent process trees.
        case operatorStandard
        /// Local non-Agent operator PLUS explicit Host-side human confirmation.
        case operatorHumanConfirmed(title: String, message: String, timeoutSeconds: TimeInterval = 60)
    }

    public struct CLICallerAuthorizationError: Error, LocalizedError, Sendable, Equatable {
        public let code: String
        public let message: String

        public init(code: String, message: String) {
            self.code = code
            self.message = message
        }

        public var errorDescription: String? {
            message
        }
    }

    /// Snapshot of currently managed Agent processes and Agent-hosting tmux pane
    /// shell PIDs used to reject self-escalation from inside any Agent process tree.
    public struct ManagedAgentProcessSnapshot: Sendable, Equatable {
        public struct AgentProcess: Sendable, Equatable {
            public let processID: Int32
            public let runtimeID: String

            public init(processID: Int32, runtimeID: String) {
                self.processID = processID
                self.runtimeID = runtimeID
            }
        }

        public let agents: [AgentProcess]
        public let agentPaneShellPIDs: Set<Int32>
        /// Live root processes spawned by CtrlX's managed Swift build queue.
        /// Any build process or descendant (including reparented members of its
        /// process group) must never inherit operator CLI privileges.
        public let managedBuildProcesses: [AgentProcess]
        /// Non-nil when startup recovery of persisted managed build PGIDs failed
        /// (read/type/JSON error, distinct from missing file). Operator privileges
        /// must fail closed while this error is active (P1-1).
        public let managedBuildRegistryError: String?

        public init(
            agents: [AgentProcess],
            agentPaneShellPIDs: Set<Int32> = [],
            managedBuildProcesses: [AgentProcess] = [],
            managedBuildRegistryError: String? = nil
        ) {
            self.agents = agents
            self.agentPaneShellPIDs = agentPaneShellPIDs
            self.managedBuildProcesses = managedBuildProcesses
            self.managedBuildRegistryError = managedBuildRegistryError
        }

        public func matchingAgent(for peer: PluginIngressPeer) -> AgentProcess? {
            for agent in agents where peer.contains(processID: agent.processID, runtimeID: agent.runtimeID) {
                return agent
            }
            return nil
        }

        public func matchingAgentPaneShell(for peer: PluginIngressPeer) -> PluginIngressPeer.Process? {
            guard !agentPaneShellPIDs.isEmpty else { return nil }
            return peer.processes.first { agentPaneShellPIDs.contains($0.processID) }
        }

        public func matchesManagedBuild(_ peer: PluginIngressPeer) -> Bool {
            for build in managedBuildProcesses {
                if !build.runtimeID.isEmpty, peer.contains(processID: build.processID, runtimeID: build.runtimeID) {
                    return true
                }
                if build.processID > 0 {
                    if build.runtimeID.isEmpty, peer.processes.contains(where: { $0.processID == build.processID }) {
                        return true
                    }
                    if peer.processes.contains(where: { $0.processGroupID == build.processID }) {
                        return true
                    }
                }
            }
            return false
        }

        public func intersects(_ peer: PluginIngressPeer) -> Bool {
            matchingAgent(for: peer) != nil
                || matchingAgentPaneShell(for: peer) != nil
                || matchesManagedBuild(peer)
        }
    }

    /// Classifies and authorizes local Unix socket CLI callers using kernel
    /// `LOCAL_PEERPID` ancestry (`PluginIngressPeer`). Never trusts JSON params
    /// or `$TMUX_PANE` for privilege escalation boundaries.
    struct CLICallerAuthorizer: Sendable {
        static let operatorCLIEnabledPreferenceKey = "operatorCLIEnabled"

        /// Every JSON-RPC method that requires capturing kernel `PluginIngressPeer`
        /// on the Unix socket before dispatch.
        static func requiresPeer(for method: String) -> Bool {
            if OrbieQueryService.methods.contains(method) || AgentCLIService.methods.contains(method) {
                return true
            }
            if
                [
                    "workflow.finish", "workflow.exitLoop", "workflow.completeStep",
                    "workflow.attachments", "workflow.status", "handoff.read",
                ].contains(method) {
                return true
            }
            if
                method.hasPrefix("agent.")
                || method.hasPrefix("build.")
                || method.hasPrefix("workflow.")
                || method.hasPrefix("orbiter.")
                || method.hasPrefix("files.")
                || method.hasPrefix("resources.")
                || method.hasPrefix("app.")
                || method.hasPrefix("pairing.")
                || method.hasPrefix("license.")
                || method.hasPrefix("feishu.")
                || method.hasPrefix("host.")
                || method.hasPrefix("room.")
                || method.hasPrefix("session.")
                || method.hasPrefix("window.")
                || method.hasPrefix("pane.")
                || method.hasPrefix("input.") {
                return true
            }
            return false
        }

        let isOperatorCLIEnabled: @Sendable () async -> Bool
        let managedAgents: @Sendable () async -> ManagedAgentProcessSnapshot
        let confirmOperator: @Sendable (_ title: String, _ message: String, _ timeoutSeconds: TimeInterval) async -> CLIConfirmationOutcome

        init(
            isOperatorCLIEnabled: @escaping @Sendable () async -> Bool = { true },
            managedAgents: @escaping @Sendable () async -> ManagedAgentProcessSnapshot,
            confirmOperator: (@Sendable (_ title: String, _ message: String, _ timeoutSeconds: TimeInterval) async -> CLIConfirmationOutcome)? = nil
        ) {
            self.isOperatorCLIEnabled = isOperatorCLIEnabled
            self.managedAgents = managedAgents
            self.confirmOperator = confirmOperator ?? { title, message, timeout in
                @Dependency(CLIOperatorConfirmationClient.self) var client
                return await client.confirm(title, message, timeout)
            }
        }

        func authorize(_ authority: CLICallerAuthority, peer: PluginIngressPeer?) async throws {
            switch authority {
            case .generalLocal:
                return
            case .selfAgent,
                 .orbie:
                guard peer != nil else {
                    throw CLICallerAuthorizationError(code: "agent_denied", message: "Cannot verify the calling Agent process.")
                }
                return
            case .operatorStandard:
                try await verifyNonAgentOperator(peer: peer)
            case let .operatorHumanConfirmed(title, message, timeoutSeconds):
                try await verifyNonAgentOperator(peer: peer)
                switch await confirmOperator(title, message, timeoutSeconds) {
                case .approved:
                    return
                case .cancelled:
                    throw CLICallerAuthorizationError(
                        code: "approval_cancelled",
                        message: "The operator cancelled this confirmation in CtrlX."
                    )
                case .timedOut:
                    throw CLICallerAuthorizationError(
                        code: "approval_timeout",
                        message: "Confirmation timed out in CtrlX. No change was applied."
                    )
                }
            }
        }

        /// Returns `true` when `peer` is a live managed Agent (or descendant of an
        /// Agent pane shell). Used both to block Tier 3 escalation and to permit
        /// Tier 1 self-control on the caller's own verified pane.
        func isManagedAgentCaller(_ peer: PluginIngressPeer?) async -> Bool {
            guard let peer else { return false }
            let snapshot = await managedAgents()
            return snapshot.intersects(peer)
        }

        private func verifyNonAgentOperator(peer: PluginIngressPeer?) async throws {
            guard let peer else {
                throw CLICallerAuthorizationError(
                    code: "operator_only",
                    message: "Cannot verify the calling process identity on the CtrlX socket."
                )
            }
            guard await isOperatorCLIEnabled() else {
                throw CLICallerAuthorizationError(
                    code: "operator_disabled",
                    message: "Operator CLI mutations are disabled in CtrlX Settings."
                )
            }
            let snapshot = await managedAgents()
            if let buildRegistryError = snapshot.managedBuildRegistryError {
                throw CLICallerAuthorizationError(
                    code: "operator_only",
                    message: "Operator CLI commands are blocked because persisted build process isolation could not be verified on startup: \(buildRegistryError)"
                )
            }
            if snapshot.intersects(peer) {
                throw CLICallerAuthorizationError(
                    code: "operator_only",
                    message: "This command is restricted to local operators outside managed Agent process trees."
                )
            }
        }
    }

    /// Module-internal error type shared across JSON-RPC CLI handlers.
    enum APIError: Error, LocalizedError {
        case notFound(String)
        case invalidParams(String)

        var errorDescription: String? {
            switch self {
            case let .notFound(msg),
                 let .invalidParams(msg): msg
            }
        }
    }
#endif
