#if os(macOS)
    import CtrlxPluginProtocol
    import Foundation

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

        public init(
            agents: [AgentProcess],
            agentPaneShellPIDs: Set<Int32> = []
        ) {
            self.agents = agents
            self.agentPaneShellPIDs = agentPaneShellPIDs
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

        public func intersects(_ peer: PluginIngressPeer) -> Bool {
            matchingAgent(for: peer) != nil
                || matchingAgentPaneShell(for: peer) != nil
        }
    }

    /// Module-internal error type shared across JSON-RPC CLI handlers and core launch helpers.
    package enum APIError: Error, LocalizedError {
        case notFound(String)
        case invalidParams(String)

        public var errorDescription: String? {
            switch self {
            case let .notFound(msg),
                 let .invalidParams(msg): msg
            }
        }
    }
#endif
