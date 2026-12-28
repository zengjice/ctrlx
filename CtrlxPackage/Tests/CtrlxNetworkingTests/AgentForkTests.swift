import Foundation
import Testing
@testable import CtrlxNetworking

struct AgentForkTests {
    @Test("Same-type Context Fork is explicit, validates its mode, and survives the wire", arguments: ["codex", "claude-code", "antigravity"])
    func sameAgentContextFork(pluginID: String) throws {
        let source = try #require(AgentForkSource(pane: .init(paneId: "%1", sessionName: "work", currentPath: "/repo", agentSession: .init(paneId: "%1", pluginID: pluginID), claudeSessionID: UUID().uuidString)))
        let native = ForkAgentSession(source: source, targetPluginID: pluginID)
        #expect(!native.isCrossAgentHandoff && native.useContextFork == nil)
        let legacy = try JSONDecoder().decode(ForkAgentSession.self, from: JSONEncoder().encode(native))
        #expect(legacy.useContextFork == nil)
        let context = ForkAgentSession(source: source, windowName: "context", targetPluginID: pluginID, useContextFork: true, continuationPrompt: "Continue testing", pinnedItemIDs: ["task"])
        try context.validateName()
        #expect(context.isCrossAgentHandoff)
        #expect(try JSONDecoder().decode(ForkAgentSession.self, from: JSONEncoder().encode(context)) == context)
        #expect(throws: AgentForkError.self) { try ForkAgentSession(source: source, useContextFork: true).validateName() }
        #expect(throws: AgentForkError.self) { try ForkAgentSession(source: source, inheritsSourceConfiguration: true, targetPluginID: pluginID, useContextFork: true).validateName() }
        #expect(throws: AgentForkError.self) { try ForkAgentSession(source: source, targetPluginID: pluginID, useContextFork: true, returnToHandoffID: UUID()).validateName() }
    }

    @Test("Fork model names round-trip without changing selection or breaking older peers")
    func sourceModelNameWire() throws {
        let selection = AgentModelSelection(model: "gemini-4-neon-low", effort: "xhigh")
        let settings = AgentForkPreparation.SourceSettings(providerID: "cli", modelSelection: selection, modelName: "Gemini 4 Neon")
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(AgentForkPreparation.SourceSettings.self, from: data) == settings)
        struct LegacySettings: Decodable {
            let providerID: String?
            let modelSelection: AgentModelSelection?
        }
        let oldReader = try JSONDecoder().decode(LegacySettings.self, from: data)
        #expect(oldReader.providerID == "cli" && oldReader.modelSelection == selection)
        let legacy = try JSONDecoder().decode(AgentForkPreparation.SourceSettings.self, from: Data(#"{"providerID":"cli","modelSelection":{"model":"gemini-4-neon-low","effort":"xhigh"}}"#.utf8))
        #expect(legacy.modelName == nil && legacy.modelSelection == selection)
    }

    @Test("Incremental continuation round-trips and cannot change the previous tab's configuration")
    func continuationWire() throws {
        let source = try #require(AgentForkSource(pane: .init(paneId: "%1", sessionName: "work", currentPath: "/repo", agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: UUID().uuidString)))
        let request = ForkAgentSession(source: source, targetPluginID: "codex", continuationPrompt: "Continue", returnToHandoffID: UUID())
        #expect(try JSONDecoder().decode(ForkAgentSession.self, from: JSONEncoder().encode(request)) == request)
        #expect(try JSONDecoder().decode(ForkAgentSession.self, from: JSONEncoder().encode(ForkAgentSession(source: source))).returnToHandoffID == nil)
        try request.validateName()
        #expect(throws: AgentForkError.self) { try ForkAgentSession(source: source, windowName: "replacement", targetPluginID: "codex", returnToHandoffID: UUID()).validateName() }
        #expect(throws: AgentForkError.self) { try ForkAgentSession(source: source, workingDirectory: "/other", targetPluginID: "codex", returnToHandoffID: UUID()).validateName() }
        let preparation = AgentForkPreparation(source: source, worktree: nil)
        #expect(try JSONDecoder().decode(AgentForkPreparation.self, from: JSONEncoder().encode(preparation)).handoffReturnTargets == nil)
    }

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

    @Test("Cross-Agent handoff wire fields remain backwards-compatible and validate strictly")
    func crossAgentHandoffWireAndValidation() throws {
        let codex = try #require(AgentForkSource(pane: .init(
            paneId: "%1",
            sessionName: "work",
            tmuxWindowId: "@1",
            currentPath: "/repo",
            agentSession: .init(paneId: "%1", pluginID: "codex"),
            claudeSessionID: UUID().uuidString
        )))
        let agyPane = PaneState(
            paneId: "%2",
            sessionName: "work",
            tmuxWindowId: "@2",
            currentPath: "/repo",
            agentSession: .init(paneId: "%2", pluginID: "antigravity"),
            claudeSessionID: UUID().uuidString
        )
        let agy = try #require(AgentForkSource(pane: agyPane))
        #expect(agy.supportsFork)
        #expect(agy.supportsHandoff)
        #expect(agy.supportsForkOrHandoff(hostSupportsHandoff: false))
        #expect(agy.supportsForkOrHandoff(hostSupportsHandoff: true) == true)
        #expect(AgentForkSource.unavailableReason(panes: [agyPane], hostSupportsHandoff: false) == nil)
        #expect(AgentForkSource.unavailableReason(panes: [agyPane], hostSupportsHandoff: true) == nil)

        // Legacy session state and pane state omit handoff fields cleanly.
        let legacyState = try JSONDecoder().decode(
            SessionStateMessage.self,
            from: Data(#"{"pairId":"old","paneStates":{},"homeDirectory":"/Host"}"#.utf8)
        )
        #expect(legacyState.supportsAgentHandoff == nil)
        #expect(legacyState.supportsSameAgentContextFork == nil)
        let handoffStatus = AgentHandoffPaneStatus(
            handoffID: UUID(),
            sourcePluginID: "codex",
            targetPluginID: "claude-code",
            status: .awaitingDelivery,
            message: "Finish trust prompt",
            canRetry: true
        )
        let newState = SessionStateMessage(
            pairId: "host",
            paneStates: ["%3": PaneState(paneId: "%3", sessionName: "work", handoff: handoffStatus)],
            supportsAgentHandoff: true,
            supportsSameAgentContextFork: true
        )
        let relayedState = try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(newState.withPairId("viewer")))
        #expect(relayedState.supportsAgentHandoff == true)
        #expect(relayedState.supportsSameAgentContextFork == true)
        #expect(relayedState.paneStates["%3"]?.handoff == handoffStatus)

        // Cross-Agent request validation.
        let cross = ForkAgentSession(
            source: codex,
            windowName: "claude-handoff",
            targetProviderID: "anthropic",
            targetPluginID: "claude-code",
            continuationPrompt: "Finish fixing the parser\nand run tests",
            pinnedItemIDs: ["item-1", "item-2"]
        )
        #expect(cross.isCrossAgentHandoff)
        try cross.validateName()
        #expect(try JSONDecoder().decode(ForkAgentSession.self, from: JSONEncoder().encode(cross)) == cross)

        // Cross-Agent cannot inherit source configuration.
        #expect(throws: AgentForkError.self) {
            try ForkAgentSession(
                source: codex,
                inheritsSourceConfiguration: true,
                targetPluginID: "claude-code"
            ).validateName()
        }
        // Native Fork rejects handoff-only fields.
        #expect(throws: AgentForkError.self) {
            try ForkAgentSession(
                source: codex,
                targetPluginID: "codex",
                continuationPrompt: "Should fail on native fork"
            ).validateName()
        }
        // Antigravity supports native ACP Fork (same-Agent is native; cross-Agent is handoff).
        let nativeAgy = ForkAgentSession(source: agy, targetPluginID: "antigravity")
        #expect(!nativeAgy.isCrossAgentHandoff)
        try nativeAgy.validateName()
        #expect(throws: AgentForkError.self) {
            try ForkAgentSession(
                source: agy,
                targetPluginID: "antigravity",
                continuationPrompt: "Should fail on native Antigravity fork"
            ).validateName()
        }
        let crossFromAgy = ForkAgentSession(
            source: agy,
            targetPluginID: "codex",
            continuationPrompt: "Continue in Codex"
        )
        #expect(crossFromAgy.isCrossAgentHandoff)
        try crossFromAgy.validateName()

        // Preparation payload with preview and targets round-trips.
        let prep = AgentForkPreparation(
            source: codex,
            worktree: nil,
            handoffTargets: [
                .init(pluginID: "codex", displayName: "Codex", isNativeFork: true),
                .init(pluginID: "claude-code", displayName: "Claude Code", isNativeFork: false, providers: [.init(id: "default", name: "Default")]),
            ],
            handoffPreview: .init(
                sourcePluginID: "codex",
                sourceDisplayName: "Codex",
                totalItemCount: 10,
                includedItemCount: 8,
                omittedItemCount: 2,
                estimatedBytes: 12_000,
                targetMaximumInputBytes: 64_000,
                truncated: true,
                warnings: ["2 older items omitted"],
                recentItems: [
                    .init(id: "u-1", sequence: 1, kind: .userMessage, summary: "Fix bug", defaultSelected: true),
                ]
            )
        )
        #expect(try JSONDecoder().decode(AgentForkPreparation.self, from: JSONEncoder().encode(prep)) == prep)

        // RetryAgentHandoffDelivery command round-trips and uses file request queue.
        let retry = RetryAgentHandoffDelivery(handoffID: UUID(), paneID: "%9")
        let retryCommand = CommandMessage(paneId: "%9", command: retry.commandType)
        #expect(retryCommand.command.usesFileRequestQueue)
        #expect(try JSONDecoder().decode(CommandMessage.self, from: JSONEncoder().encode(retryCommand)).command == retry.commandType)
    }

    @Test("Cross-subscription Fork model policy wire compatibility and validation")
    func forkModelPolicyWireCompatibilityAndValidation() throws {
        let codex = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
            agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: UUID().uuidString
        )))

        // 1. New Viewer -> New Host round-trip for all 3 model policies + effort-only.
        let customReq = ForkAgentSession(
            source: codex,
            targetProviderID: "openai:c2",
            modelPolicy: .custom,
            modelSelection: .init(model: "gpt-5.4", effort: "high")
        )
        try customReq.validateName()
        #expect(customReq.usesForkModelCustomization)
        #expect(try JSONDecoder().decode(ForkAgentSession.self, from: JSONEncoder().encode(customReq)) == customReq)

        let targetDefReq = ForkAgentSession(
            source: codex,
            targetProviderID: "openai:c2",
            modelPolicy: .targetDefault
        )
        try targetDefReq.validateName()
        #expect(try JSONDecoder().decode(ForkAgentSession.self, from: JSONEncoder().encode(targetDefReq)) == targetDefReq)

        let effortOnlyReq = ForkAgentSession(
            source: codex,
            targetProviderID: "openai:c2",
            modelPolicy: .inheritSource,
            customEffort: "xhigh"
        )
        try effortOnlyReq.validateName()
        #expect(try JSONDecoder().decode(ForkAgentSession.self, from: JSONEncoder().encode(effortOnlyReq)) == effortOnlyReq)

        // 2. Legacy Viewer JSON (omitting new modelPolicy/modelSelection/customEffort) decodes cleanly on new Host.
        let legacyReq = ForkAgentSession(source: codex, targetProviderID: "openai:c2")
        #expect(!legacyReq.usesForkModelCustomization)
        let decodedLegacy = try JSONDecoder().decode(ForkAgentSession.self, from: JSONEncoder().encode(legacyReq))
        #expect(decodedLegacy.modelPolicy == nil && decodedLegacy.modelSelection == nil && decodedLegacy.customEffort == nil)

        // 3. Invalid combinations rejected.
        #expect(throws: AgentForkError.self) {
            try ForkAgentSession(source: codex, targetProviderID: "openai:c2", modelPolicy: .custom).validateName()
        }
        #expect(throws: AgentForkError.self) {
            try ForkAgentSession(source: codex, targetProviderID: "openai:c2", modelPolicy: .targetDefault, customEffort: "high").validateName()
        }
        #expect(throws: AgentForkError.self) {
            try ForkAgentSession(source: codex, inheritsSourceConfiguration: true, modelPolicy: .targetDefault).validateName()
        }
        #expect(throws: AgentForkError.self) {
            try ForkAgentSession(source: codex, targetProviderID: "openai:c2", modelPolicy: .custom, modelSelection: .init(model: "bad model", effort: nil)).validateName()
        }
        // R11: Reject leading '-' tokens on model and effort to block CLI flag injection, while keeping valid custom IDs.
        #expect(throws: AgentForkError.self) {
            try ForkAgentSession(source: codex, targetProviderID: "openai:c2", modelPolicy: .custom, modelSelection: .init(model: "--dangerously-skip-permissions", effort: nil)).validateName()
        }
        #expect(throws: AgentForkError.self) {
            try ForkAgentSession(source: codex, targetProviderID: "openai:c2", modelPolicy: .custom, modelSelection: .init(model: "gpt-5.4", effort: "-high")).validateName()
        }
        #expect(throws: AgentForkError.self) {
            try ForkAgentSession(source: codex, targetProviderID: "openai:c2", modelPolicy: .inheritSource, customEffort: "--xhigh").validateName()
        }
        try ForkAgentSession(source: codex, targetProviderID: "openrouter", modelPolicy: .custom, modelSelection: .init(model: "openrouter/anthropic/claude-opus-4.6", effort: "high")).validateName()
        try ForkAgentSession(source: codex, targetProviderID: "anthropic:k1", modelPolicy: .custom, modelSelection: .init(model: "opusplan[1m]", effort: "max")).validateName()
        #expect(throws: AgentForkError.self) {
            try ForkAgentSession(source: codex, targetPluginID: "claude-code", modelPolicy: .targetDefault).validateName()
        }

        // 4. SourceSettings modelSource, modelOptions & providerModelOptions (R10) round-trip, and SessionStateMessage capability forwards via withPairId.
        let prep = AgentForkPreparation(
            source: codex,
            worktree: nil,
            sourceSettings: .init(
                providerID: "openai:c1",
                modelSelection: .init(model: "gpt-5.4", effort: "high"),
                modelName: "GPT-5.4",
                modelSource: .startup,
                modelOptions: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["low", "high"], defaultEffort: "high")]
            ),
            providerModelOptions: [
                "deepseek": [.init(id: "deepseek-chat", name: "deepseek-chat", efforts: ["low", "high"], defaultEffort: "high")],
            ]
        )
        #expect(try JSONDecoder().decode(AgentForkPreparation.self, from: JSONEncoder().encode(prep)) == prep)

        let state = SessionStateMessage(
            pairId: "a",
            paneStates: [:],
            supportsAgentForkModelCustomization: true,
            agentForkModelCustomizationPluginIDs: ["codex", "claude-code", "antigravity"]
        )
        let forwarded = state.withPairId("b")
        #expect(forwarded.supportsAgentForkModelCustomization == true)
        #expect(forwarded.agentForkModelCustomizationPluginIDs == ["codex", "claude-code", "antigravity"])
    }

    @Test("PrepareAgentFork includeHandoffPreview preserves legacy nil default and explicit false/true round-trip")
    func prepareAgentForkIncludeHandoffPreviewWireCompatibility() throws {
        let codex = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
            agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: UUID().uuidString
        )))

        // Legacy payload omits `includeHandoffPreview` and `awaitModelCatalog` -> both decode as nil
        // (Host defaults BOTH to `true` for full compatibility with older Viewers and CLI, R04).
        let legacyJSON = try JSONEncoder().encode(["source": codex])
        let decodedFromOldWire = try JSONDecoder().decode(PrepareAgentFork.self, from: legacyJSON)
        #expect(decodedFromOldWire.includeHandoffPreview == nil)
        #expect(decodedFromOldWire.awaitModelCatalog == nil)

        let legacy = PrepareAgentFork(source: codex)
        #expect(legacy.includeHandoffPreview == nil)
        #expect(legacy.awaitModelCatalog == nil)
        let decodedLegacy = try JSONDecoder().decode(PrepareAgentFork.self, from: JSONEncoder().encode(legacy))
        #expect(decodedLegacy == legacy)
        #expect(decodedLegacy.includeHandoffPreview == nil)
        #expect(decodedLegacy.awaitModelCatalog == nil)

        // New Viewer initial lightweight prepare passes explicit `false` for both.
        let lightweight = PrepareAgentFork(source: codex, includeHandoffPreview: false, awaitModelCatalog: false)
        let decodedLight = try JSONDecoder().decode(PrepareAgentFork.self, from: JSONEncoder().encode(lightweight))
        #expect(decodedLight == lightweight)
        #expect(decodedLight.includeHandoffPreview == false)
        #expect(decodedLight.awaitModelCatalog == false)

        // On-demand Handoff preview / deferred model catalog pass explicit `true`.
        let full = PrepareAgentFork(source: codex, includeHandoffPreview: true, awaitModelCatalog: true)
        let decodedFull = try JSONDecoder().decode(PrepareAgentFork.self, from: JSONEncoder().encode(full))
        #expect(decodedFull == full)
        #expect(decodedFull.includeHandoffPreview == true)
        #expect(decodedFull.awaitModelCatalog == true)
    }
}
