import Foundation
import Testing
@testable import CtrlxNetworking

struct AgentForkTests {
    @Test("Inherited Fork can change destination while retaining the source Provider")
    func inheritedConfiguration() throws {
        let source = try #require(AgentForkSource(pane: .init(paneId: "%1", sessionName: "work", currentPath: "/source", agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: UUID().uuidString)))
        let legacy = ForkAgentSession(source: source)
        #expect(try JSONDecoder().decode(ForkAgentSession.self, from: JSONEncoder().encode(legacy)).inheritsSourceConfiguration == nil)
        let inherited = ForkAgentSession(source: source, windowName: "source-time", inheritsSourceConfiguration: true)
        #expect(try JSONDecoder().decode(ForkAgentSession.self, from: JSONEncoder().encode(inherited)) == inherited)
        try inherited.validateName()
        #expect(throws: AgentForkError.self) { try ForkAgentSession(source: source, targetProviderID: "other", inheritsSourceConfiguration: true).validateName() }
        try ForkAgentSession(source: source, workingDirectory: "/other", inheritsSourceConfiguration: true).validateName()
        try ForkAgentSession(source: source, worktree: .init(name: "fork", expectedHead: "head"), inheritsSourceConfiguration: true).validateName()
        let state = SessionStateMessage(pairId: "host", paneStates: [:], supportsAgentForkInheritance: true)
        #expect(state.withPairId("viewer").supportsAgentForkInheritance == true)
        #expect(SessionStateMessage(pairId: "legacy", paneStates: [:]).supportsAgentForkInheritance == nil)
    }

    @Test("Fork explains unsupported Agents, unverified IDs and unavailable directories without enabling invalid sources")
    func unavailableReasons() {
        var pane = PaneState(paneId: "%1", sessionName: "work", currentPath: "/repo", agentSession: .init(paneId: "%1", pluginID: "codex"))
        #expect(AgentForkSource.unavailableReason(panes: [pane])?.contains("not verified") == true)
        pane.claudeSessionID = UUID().uuidString
        #expect(AgentForkSource.unavailableReason(panes: [pane]) == nil)
        pane.currentPath = nil
        #expect(AgentForkSource.unavailableReason(panes: [pane])?.contains("directory") == true)
        pane.agentSession?.pluginID = "unsupported"
        #expect(AgentForkSource.unavailableReason(panes: [pane])?.contains("native session support") == true)
    }

    @Test("Only recognized native Agent conversations can be forked; window reordering preserves identity", arguments: ["codex", "claude-code", "traex", "pi"])
    func sourceIdentity(pluginID: String) throws {
        var pane = PaneState(
            paneId: "%12",
            sessionName: "work",
            tmuxWindowId: "@4",
            currentPath: "/repo",
            agentSession: .init(paneId: "%12", pluginID: pluginID),
            claudeSessionID: UUID().uuidString
        )
        let source = try #require(AgentForkSource(pane: pane))
        pane.windowIndex = 10
        #expect(AgentForkSource(pane: pane) == source)
        pane.claudeSessionID = UUID().uuidString
        #expect(AgentForkSource(pane: pane) != source)
        pane.claudeSessionID = nil
        #expect(AgentForkSource(pane: pane) == nil)
        pane.claudeSessionID = "--last"
        #expect(AgentForkSource(pane: pane) == nil)
        pane.claudeSessionID = UUID().uuidString
        pane.agentSession?.pluginID = "unsupported"
        #expect(AgentForkSource(pane: pane) == nil)
    }

    @Test("Fork source retains workspace identity and accepts omitted identity only from legacy requests")
    func workspaceIdentityWire() throws {
        let identity = WorkspacePaneIdentity(serverID: "11:22", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        var pane = PaneState(
            paneId: "%1",
            sessionName: "work",
            tmuxWindowId: "@2",
            currentPath: "/repo",
            agentSession: .init(paneId: "%1", pluginID: "codex"),
            claudeSessionID: UUID().uuidString,
            workspaceIdentity: identity
        )
        let current = try #require(AgentForkSource(pane: pane))
        let data = try JSONEncoder().encode(current)
        let decoded = try JSONDecoder().decode(AgentForkSource.self, from: data)
        #expect(decoded.workspaceIdentity == identity)
        #expect(decoded == current)
        var legacyJSON = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacyJSON.removeValue(forKey: "workspaceIdentity")
        let legacy = try JSONDecoder().decode(AgentForkSource.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        #expect(legacy.workspaceIdentity == nil)
        #expect(legacy.matches(current))
        #expect(!current.matches(legacy))
        pane.workspaceIdentity?.serverID = "33:44"
        let restored = try #require(AgentForkSource(pane: pane))
        #expect(!current.matches(restored))
        #expect(current != restored)
        struct LegacySource: Decodable {
            let paneID, sessionID, pluginID, sessionName, windowID, workingDirectory: String
        }
        let oldPeer = try JSONDecoder().decode(LegacySource.self, from: data)
        #expect(oldPeer.paneID == current.paneID && oldPeer.sessionID == current.sessionID)
    }

    @Test("Native UUID, Host scope and worktree options survive the command wire")
    func wire() throws {
        let source = try #require(AgentForkSource(pane: .init(
            paneId: "%9",
            sessionName: "office",
            tmuxWindowId: "@3",
            currentPath: "/repo 'space'",
            agentSession: .init(paneId: "%9", pluginID: "claude-code"),
            claudeSessionID: UUID().uuidString
        )))
        let request = ForkAgentSession(
            source: source,
            windowName: "feature",
            worktree: .init(name: "feature", expectedHead: "abc", allowUncommittedChanges: true),
            targetProviderID: "custom"
        )
        let command = CommandMessage(paneId: "", command: request.commandType)
        let decoded = try JSONDecoder().decode(CommandMessage.self, from: JSONEncoder().encode(command))
        #expect(decoded.command == command.command)
        let oldState = try JSONDecoder().decode(SessionStateMessage.self, from: Data(#"{"pairId":"old","paneStates":{},"homeDirectory":"/Host"}"#.utf8))
        #expect(oldState.supportsAgentFork == nil)
        #expect(oldState.supportsAgentForkDirectory == nil)
        let state = SessionStateMessage(pairId: "one", paneStates: [:], supportsAgentFork: true, supportsAgentForkDirectory: true)
        #expect(state.withPairId("two").supportsAgentFork == true)
        #expect(state.withPairId("two").supportsAgentForkDirectory == true)
        let oldResponse = try JSONDecoder().decode(CommandResponseMessage.self, from: Data("{\"commandId\":\"\(UUID().uuidString)\",\"success\":true}".utf8))
        #expect(oldResponse.forkPreparation == nil)
        let response = CommandResponseMessage(commandId: command.id, success: true, forkPreparation: .init(source: source, worktree: nil))
        #expect(try JSONDecoder().decode(CommandResponseMessage.self, from: JSONEncoder().encode(response)).forkPreparation == response.forkPreparation)
    }

    @Test("Unnamed legacy Fork requests still decode; new names survive both Fork modes")
    func legacyNames() throws {
        let source = try #require(AgentForkSource(pane: .init(
            paneId: "%1", sessionName: "office", currentPath: "/repo",
            agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: UUID().uuidString
        )))
        for worktree in [nil, ForkAgentSession.Worktree(name: "feature", expectedHead: "abc")] {
            let request = ForkAgentSession(source: source, worktree: worktree)
            let data = try JSONEncoder().encode(request)
            let dictionary = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(dictionary["windowName"] == nil)
            #expect(dictionary["targetProviderID"] == nil)
            #expect(dictionary["workingDirectory"] == nil)
            let legacy = try JSONDecoder().decode(ForkAgentSession.self, from: data)
            #expect(legacy == request)
            try legacy.validateName()
            let named = ForkAgentSession(source: source, windowName: worktree?.name ?? "我的 Fork", worktree: worktree)
            #expect(try JSONDecoder().decode(ForkAgentSession.self, from: JSONEncoder().encode(named)) == named)
            try named.validateName()
            #expect(throws: AgentForkError.self) { try ForkAgentSession(source: source, windowName: "\t").validateName() }
        }
        #expect(throws: AgentForkError.self) {
            try ForkAgentSession(source: source, windowName: "other", worktree: .init(name: "feature", expectedHead: "abc")).validateName()
        }
    }

    @Test("Fork can target another Host directory, but never together with a worktree")
    func workingDirectory() throws {
        let source = try #require(AgentForkSource(pane: .init(
            paneId: "%1", sessionName: "office", currentPath: "/repo",
            agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: UUID().uuidString
        )))
        for directory in ["/other", "/other with spaces", "~", "~/project"] {
            let request = ForkAgentSession(source: source, windowName: "fork", workingDirectory: directory)
            try request.validateName()
            #expect(try JSONDecoder().decode(ForkAgentSession.self, from: JSONEncoder().encode(request)) == request)
        }
        for directory in ["", "relative", "../other", "~/line\nbreak"] {
            #expect(throws: AgentForkError.self) {
                try ForkAgentSession(source: source, workingDirectory: directory).validateName()
            }
        }
        #expect(throws: AgentForkError.self) {
            try ForkAgentSession(
                source: source,
                worktree: .init(name: "feature", expectedHead: "abc"),
                workingDirectory: "/other"
            ).validateName()
        }
    }

    @Test("Worktree names cannot escape the primary repository or become Git options")
    func worktreeNames() {
        for name in ["codex-123", "feature.x", "fix_42"] {
            #expect(AgentForkWorktree.isValidName(name))
        }
        for name in ["", "..", ".hidden", "../other", "a/b", "--force", "a b", "a\n", "HEAD", "a..b", "a.", "a.lock", String(repeating: "x", count: 81)] {
            #expect(!AgentForkWorktree.isValidName(name))
        }
    }

    @Test("Legacy presentations omit Provider choices; new choices round-trip without credentials")
    func providerPresentationWire() throws {
        let legacy = try JSONDecoder().decode(PluginPresentation.self, from: Data("""
        {"id":"codex","version":"1","displayName":"Codex","shortName":"Codex","color":"#3B82F6"}
        """.utf8))
        #expect(legacy.providers == nil && legacy.defaultProviderID == nil)

        let providers = [AgentProviderOption(id: "openai", name: "OpenAI"), .init(id: "custom", name: "Custom")]
        let current = legacy.withProviders(providers, defaultProviderID: "custom")
        let decoded = try JSONDecoder().decode(PluginPresentation.self, from: JSONEncoder().encode(current))
        #expect(decoded == current)
        #expect(decoded.providers == providers)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as? [String: Any])
        #expect(json["providers"] != nil && !json.keys.contains { $0.lowercased().contains("key") })
    }
}
