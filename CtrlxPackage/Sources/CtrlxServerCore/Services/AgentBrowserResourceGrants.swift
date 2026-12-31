import CtrlxBrowserBridge
import CtrlxCore
import CtrlxNetworking
import CtrlxSimulatorProtocol
import Foundation

extension AgentBrowserService {
    package var supportsResourceGrants: Bool {
        runtime?.responds(to: #selector(CXBrowserRuntime.setAgentGrant(_:forTab:))) == true
    }

    package func setResourceGrant(tabID: UUID, sessionID: UUID, agent: ResourceAgent, owner: SimulatorOwner, conversation: AgentResourceIdentity? = nil) throws {
        guard
            let tab = tabs[tabID.uuidString], tab.resourceSessionID == sessionID, tab.owner.isEmpty, !tab.isClosed,
            let runtime, supportsResourceGrants else {
            throw RemoteBrowserError.message("Agent authorization requires the updated native browser runtime and an open human tab.")
        }
        guard remoteControls[tabID] == nil else {
            throw RemoteBrowserError.message("Release Viewer control before authorizing an Agent.")
        }
        var identity: [String: Any] = ["pid": NSNumber(value: owner.pid), "startSeconds": NSNumber(value: owner.startSeconds), "startMicros": NSNumber(value: owner.startMicros)]
        identity["conversation"] = conversation?.key
        identity["session"] = sessionID.uuidString
        guard runtime.setAgentGrant?(identity, forTab: tab.identifier) == true else {
            throw RemoteBrowserError.message("The page is busy or the Agent exited. No authorization was granted.")
        }
        tab.grantAgentID = conversation?.agentID
        tab.grant = .init(agent: agent, canWrite: true)
        publishBrowserTabs()
    }

    package func revokeResourceGrant(tabID: UUID, sessionID: UUID) throws {
        guard
            let tab = tabs[tabID.uuidString], tab.resourceSessionID == sessionID,
            runtime?.setAgentGrant?(nil, forTab: tab.identifier) == true else {
            throw RemoteBrowserError.message("The human browser tab is no longer available.")
        }
        tab.grant = nil
        tab.grantAgentID = nil
        publishBrowserTabs()
    }
}
