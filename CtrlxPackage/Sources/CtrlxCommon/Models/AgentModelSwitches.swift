import CtrlxNetworking
import Foundation
import Observation
import SwiftUI

/// In-flight model changes belong to the running conversation, beyond any one chat view.
@MainActor @Observable
final public class AgentModelSwitches {
    public struct Target: Hashable, Sendable {
        public let hostID: String
        public let serverID: String
        public let paneID: UUID
        public let pluginID: String
        public let runtimeID: String?
        public let conversationID: String?

        public init(hostID: String, serverID: String, paneID: UUID, pluginID: String, runtimeID: String?, conversationID: String?) {
            self.hostID = hostID
            self.serverID = serverID
            self.paneID = paneID
            self.pluginID = pluginID
            self.runtimeID = runtimeID
            self.conversationID = conversationID?.isEmpty == false ? conversationID : nil
        }

        public init(hostID: String?, instance: AgentWorkflowInstance) {
            self.init(
                hostID: hostID ?? "local",
                serverID: instance.workspacePane.serverID,
                paneID: instance.workspacePane.paneID,
                pluginID: instance.pluginID,
                runtimeID: instance.processRuntimeID,
                conversationID: instance.conversationID
            )
        }
    }

    private var active: Set<Target> = []

    public init() { }

    public func isSwitching(_ target: Target) -> Bool {
        active.contains(target)
    }

    public func isSwitching(hostID: String?, instance: AgentWorkflowInstance?) -> Bool {
        guard let instance else { return false }
        return active.contains(Target(hostID: hostID, instance: instance))
    }

    public func begin(_ target: Target) -> Bool {
        active.insert(target).inserted
    }

    public func end(_ target: Target) {
        active.remove(target)
    }
}

private struct AgentModelSwitchesKey: EnvironmentKey {
    static let defaultValue: AgentModelSwitches? = nil
}

public extension EnvironmentValues {
    var agentModelSwitches: AgentModelSwitches? {
        get { self[AgentModelSwitchesKey.self] }
        set { self[AgentModelSwitchesKey.self] = newValue }
    }
}
