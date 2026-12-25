import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

#if os(macOS)
    import AppKit
    import SwiftUI
#endif

private actor ForkPanelBackgroundCaller {
    func run(configuration: AgentForkConfiguration, source: AgentForkSource) async throws {
        _ = try await configuration.prepare(source)
        try await configuration.fork(.init(source: source))
    }
}

@MainActor
@Suite(.serialized)
struct AgentForkConfigurationTests {
    @Test("Context Fork keeps Native Fork as the default and requires an updated Host", arguments: ["codex", "claude-code", "antigravity"])
    func sameAgentContextForkRequest(pluginID: String) throws {
        let source = try #require(AgentForkSource(pane: pane("%1", index: 1, agent: pluginID)))
        let prepared = AgentForkPreparation(
            source: source, worktree: nil,
            sourceSettings: .init(providerID: "source", modelSelection: nil),
            handoffTargets: [.init(pluginID: pluginID, displayName: "Agent", isNativeFork: true)]
        )
        let config = AgentForkConfiguration(sources: [source], hostSupportsHandoff: true, hostSupportsSameAgentContextFork: true, prepare: { _ in prepared }, fork: { _ in })
        let native = try config.forkRequest(source: source, preparation: prepared, name: "native", allowUncommittedChanges: false, targetProviderID: "source", targetPluginID: pluginID)
        #expect(!native.isCrossAgentHandoff && native.useContextFork == nil && native.inheritsSourceConfiguration == true)
        let context = try config.forkRequest(source: source, preparation: prepared, name: "context", allowUncommittedChanges: false, targetProviderID: "target", targetPluginID: pluginID, useContextFork: true, continuationPrompt: "  Continue work  ", pinnedItemIDs: ["task"])
        #expect(context.isCrossAgentHandoff && context.useContextFork == true)
        #expect(context.inheritsSourceConfiguration == nil && context.targetProviderID == "target")
        #expect(context.continuationPrompt == "Continue work" && context.pinnedItemIDs == ["task"])
        let oldHost = AgentForkConfiguration(sources: [source], hostSupportsHandoff: true, prepare: { _ in prepared }, fork: { _ in })
        #expect(throws: AgentForkError.self) {
            try oldHost.forkRequest(source: source, preparation: prepared, name: "context", allowUncommittedChanges: false, targetProviderID: nil, targetPluginID: pluginID, useContextFork: true)
        }
        let busy = AgentForkPreparation(source: source, worktree: nil, handoffTargets: prepared.handoffTargets, handoffUnavailableReason: "Wait for the source Agent to finish.")
        #expect(throws: AgentForkError.self) {
            try config.forkRequest(source: source, preparation: busy, name: "context", allowUncommittedChanges: false, targetProviderID: nil, targetPluginID: pluginID, useContextFork: true)
        }
        #expect(try config.forkRequest(source: source, preparation: busy, name: "native", allowUncommittedChanges: false, targetProviderID: nil, targetPluginID: pluginID).useContextFork == nil)
    }

    #if os(macOS)
        @Test("Fork displays the native family name and separate effort, falling back for older Hosts", arguments: [nil, "Gemini 4 Neon"] as [String?])
        func nativeSourceModelName(modelName: String?) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let source = try #require(AgentForkSource(pane: pane("%1", index: 1, agent: "antigravity")))
            let prepared = AgentForkPreparation(source: source, worktree: nil, sourceSettings: .init(
                providerID: "cli", modelSelection: .init(model: "gemini-4-neon-low", effort: "xhigh"), modelName: modelName
            ))
            let config = AgentForkConfiguration(sources: [source], prepare: { _ in prepared }, fork: { _ in })
            let host = NSHostingView(rootView: AgentForkPanel(configuration: config).environment(\.scenePhase, .active))
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            func attribute(_ name: String, _ node: NSObject) -> Any? {
                let selector = NSSelectorFromString(name)
                return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
            }
            func values(_ node: NSObject) -> [String] {
                let children = (attribute("accessibilityChildren", node) as? [NSObject] ?? []) + ((node as? NSView)?.subviews ?? [])
                return [attribute("accessibilityValue", node), attribute("accessibilityLabel", node)].compactMap { $0 as? String } + children.flatMap(values)
            }
            let expected = modelName ?? "gemini-4-neon-low"
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if values(host).contains(expected) {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(values(host).contains(expected))
            #expect(values(host).contains("xhigh"))
            if modelName != nil {
                #expect(!values(host).contains("gemini-4-neon-low"))
            }
        }

        @Test("Native Fork panel exposes previous-conversation control only when offered by the Host", arguments: [false, true])
        func nativeContinuationPicker(hasPrevious: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let source = try #require(AgentForkSource(pane: pane("%1", index: 1)))
            let old = try #require(AgentForkSource(pane: pane("%2", index: 2)))
            let returnID = UUID()
            let prepared = AgentForkPreparation(
                source: source,
                worktree: nil,
                handoffTargets: [.init(pluginID: "codex", displayName: "Codex", isNativeFork: true)],
                handoffReturnTargets: hasPrevious ? [.init(id: returnID, source: old)] : nil
            )
            let config = AgentForkConfiguration(
                sources: [source],
                hostSupportsHandoff: true,
                prepare: { _ in prepared },
                fork: { _ in }
            )
            let host = NSHostingView(rootView: AgentForkPanel(configuration: config).environment(\.scenePhase, .active))
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: 100, y: 100, width: 560, height: 700), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "CtrlX handoff fixture"
            window.isReleasedWhenClosed = false
            window.contentView = host
            NSApp.setActivationPolicy(.accessory)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            defer { window.close() }
            func attribute(_ name: String, _ node: NSObject) -> Any? {
                let selector = NSSelectorFromString(name)
                return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
            }
            func nodes(_ node: NSObject) -> [NSObject] {
                let children = (attribute("accessibilityChildren", node) as? [NSObject] ?? []) + ((node as? NSView)?.subviews ?? [])
                return [node] + children.flatMap(nodes)
            }
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if nodes(host).contains(where: { attribute("accessibilityValue", $0) as? String == "Codex (Native Fork)" }) {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(nodes(host).contains { attribute("accessibilityValue", $0) as? String == "Codex (Native Fork)" })
            #expect(nodes(host).contains { attribute("accessibilityValue", $0) as? String == "New conversation" } == hasPrevious)
            #expect(nodes(host).contains { attribute("accessibilityLabel", $0) as? String == "Fork Name" })
        }
    #endif

    @Test("Returning to an offered conversation preserves its tab and rejects legacy or unrelated targets")
    func incrementalContinuationRequest() throws {
        let source = try #require(AgentForkSource(pane: pane("%1", index: 1, agent: "antigravity")))
        let target = try #require(AgentForkSource(pane: pane("%2", index: 2)))
        let id = UUID()
        let config = AgentForkConfiguration(sources: [source], hostSupportsHandoff: true, prepare: { _ in .init(source: source, worktree: nil) }, fork: { _ in })
        let prepared = AgentForkPreparation(source: source, worktree: nil, handoffReturnTargets: [.init(id: id, source: target)])
        let request = try config.forkRequest(source: source, preparation: prepared, name: "", allowUncommittedChanges: false, targetProviderID: "ignored-new-default", targetPluginID: "codex", continuationPrompt: "Continue tests", returnToHandoffID: id)
        #expect(request.returnToHandoffID == id)
        #expect(request.windowName == nil && request.targetProviderID == nil)
        #expect(request.isCrossAgentHandoff)
        try request.validateName()
        #expect(throws: AgentForkError.self) {
            try config.forkRequest(source: source, preparation: .init(source: source, worktree: nil), name: "", allowUncommittedChanges: false, targetProviderID: nil, targetPluginID: "codex", returnToHandoffID: id)
        }
        #expect(throws: AgentForkError.self) {
            try config.forkRequest(source: source, preparation: prepared, name: "", allowUncommittedChanges: false, targetProviderID: nil, targetPluginID: "claude-code", returnToHandoffID: id)
        }
    }

    @Test("Shared Mac/iOS panel callbacks retain MainActor isolation across suspension")
    func callbackIsolation() async throws {
        let source = try #require(AgentForkSource(pane: pane("%1", index: 1)))
        var calls = 0
        let config = AgentForkConfiguration(sources: [source], prepare: { source in
            MainActor.preconditionIsolated()
            await Task.detached { }.value
            MainActor.preconditionIsolated()
            calls += 1
            return .init(source: source, worktree: nil)
        }, fork: { _ in
            MainActor.preconditionIsolated()
            await Task.detached { }.value
            MainActor.preconditionIsolated()
            calls += 1
        })
        try await ForkPanelBackgroundCaller().run(configuration: config, source: source)
        #expect(calls == 2)
    }

    private func pane(_ id: String, index: Int, agent: String = "codex", active: Bool = false) -> PaneState {
        PaneState(
            paneId: id, sessionName: "work", tmuxWindowId: "@4", paneIndex: index, currentPath: "/Host/repo", isActive: active,
            agentSession: .init(paneId: id, pluginID: agent), claudeSessionID: UUID().uuidString
        )
    }

    private func configuration(
        sources: [AgentForkSource], directorySource: RoomDirectorySource? = nil
    ) -> AgentForkConfiguration {
        AgentForkConfiguration(sources: sources, directorySource: directorySource, prepare: { _ in
            Issue.record("Validating a draft must not send a preparation request")
            throw CancellationError()
        }, fork: { _ in Issue.record("Validating a draft must not create a window") })
    }

    @Test("Mac/iOS source choice prefers the controlled pane, then Host active pane, then pane order")
    func sources() {
        let panes = [pane("%3", index: 3), pane("%2", index: 2, agent: "claude-code"), pane("%1", index: 1, active: true)]
        #expect(AgentForkConfiguration.orderedSources(panes: panes, focusedPaneID: "%2").map(\.paneID) == ["%2", "%1", "%3"])
        #expect(AgentForkConfiguration.orderedSources(panes: panes, focusedPaneID: nil).map(\.paneID) == ["%1", "%2", "%3"])
        #expect(AgentForkConfiguration.orderedSources(panes: panes, focusedPaneID: "%removed").map(\.paneID) == ["%1", "%2", "%3"])
    }

    @Test("Antigravity retains a verified Resume identity without advertising automatic Fork")
    func antigravityResumeIdentity() throws {
        let agy = pane("%9", index: 9, agent: "antigravity")
        let source = try #require(AgentForkSource(pane: agy))
        #expect(source.pluginID == "antigravity" && source.supportsFork)
        #expect(AgentForkConfiguration.orderedSources(panes: [agy], focusedPaneID: "%9").map(\.paneID) == ["%9"])
        #expect(AgentForkSource.unavailableReason(panes: [agy]) == nil)
        #expect(AgentForkConfiguration.orderedSources(panes: [agy, pane("%1", index: 1)], focusedPaneID: "%9").map(\.paneID) == ["%9", "%1"])
    }

    #if os(macOS)
        @Test("Mac native Fork menus filter Resume-only Agents before enabling destinations")
        func nativeMenuFiltersResumeOnlyAgents() {
            let agy = pane("%9", index: 9, agent: "antigravity")
            for mixed in [false, true] {
                let panes = mixed ? [agy, pane("%1", index: 1)] : [agy]
                let sources = AgentForkConfiguration.orderedSources(panes: panes, focusedPaneID: "%9")
                let button = AgentForkButton(sources: sources, unavailableReason: nil, sourceUnavailableReason: AgentForkSource.unavailableReason(panes: panes), open: { })
                #expect(buttonParts(button.contextMenuItem)?.isEnabled == true)
                #expect(sources.map(\.pluginID) == (mixed ? ["antigravity", "codex"] : ["antigravity"]))
                #expect(AgentForkSource(pane: agy) != nil)
            }
        }
    #endif

    @Test("A focused shell, unknown Agent or missing native UUID cannot become the Fork source")
    func unrecognizedSources() {
        let valid = pane("%1", index: 1, agent: "claude-code")
        var shell = pane("%2", index: 2)
        shell.agentSession = nil
        var unidentified = pane("%3", index: 3)
        unidentified.claudeSessionID = nil
        let sources = AgentForkConfiguration.orderedSources(panes: [shell, unidentified, pane("%4", index: 4, agent: "unsupported"), valid], focusedPaneID: "%2")
        #expect(sources.map(\.paneID) == ["%1"])
    }

    @Test("Current-directory Fork needs no Git preparation or dirty-file approval")
    func currentDirectory() throws {
        let source = try #require(AgentForkSource(pane: pane("%1", index: 1)))
        let config = configuration(sources: [source])
        #expect(try config.worktreeRequest(source: source, preparation: nil, destination: .currentDirectory, name: "", allowUncommittedChanges: false) == nil)
    }

    @Test("Fork preserves the form's official, custom and explicit CLI Provider selections", arguments: ["openai", "custom", nil] as [String?])
    func providerSelection(providerID: String?) throws {
        let source = try #require(AgentForkSource(pane: pane("%1", index: 1)))
        let config = configuration(sources: [source])
        let request = try config.forkRequest(
            source: source, preparation: nil, name: "fork", allowUncommittedChanges: false, targetProviderID: providerID
        )
        #expect(request.targetProviderID == providerID)
    }

    @Test("Choosing the source Provider inherits its settings at every destination", arguments: [nil, "custom"] as [String?])
    func sourceProviderSelection(providerID: String?) throws {
        let source = try #require(AgentForkSource(pane: pane("%1", index: 1)))
        let directorySource = RoomDirectorySource(id: "host", list: { _ in throw CancellationError() })
        let config = configuration(sources: [source], directorySource: directorySource)
        let prepared = AgentForkPreparation(
            source: source, worktree: .init(repositoryRoot: "/Host/repo", primaryRoot: "/Host/repo", head: "HEAD", relativeDirectory: "", hasUncommittedChanges: false),
            sourceSettings: .init(providerID: providerID, modelSelection: .init(model: "source-model", effort: "high"))
        )
        for destination: AgentForkDestination in [.currentDirectory, .otherDirectory("/Other"), .worktree] {
            let request = try config.forkRequest(
                source: source, preparation: prepared, destination: destination, name: "fork",
                allowUncommittedChanges: false, targetProviderID: providerID
            )
            #expect(request.inheritsSourceConfiguration == true)
            #expect(request.targetProviderID == nil)
            #expect((request.worktree != nil) == (destination == .worktree))
            #expect(request.workingDirectory == (destination == .otherDirectory("/Other") ? "/Other" : nil))
        }
        let override = try config.forkRequest(
            source: source, preparation: prepared, name: "fork", allowUncommittedChanges: false, targetProviderID: "different"
        )
        #expect(override.inheritsSourceConfiguration == nil)
        #expect(override.targetProviderID == "different")
    }

    @Test("Mac/iOS current-directory Fork uses the entered window name without needing Git", arguments: ["codex", "claude-code"])
    func currentDirectoryName(agent: String) throws {
        let source = try #require(AgentForkSource(pane: pane("%1", index: 1, agent: agent)))
        let config = configuration(sources: [source])
        let request = try config.forkRequest(
            source: source, preparation: nil, name: "  我的 Fork  ", allowUncommittedChanges: false,
            targetProviderID: nil
        )
        #expect(request.windowName == "我的 Fork")
        #expect(request.worktree == nil)
        #expect(request.workingDirectory == nil)
        #expect(request.source.pluginID == agent)
        for name in ["", "  ", "line\nbreak"] {
            #expect(throws: AgentForkError.self) {
                try config.forkRequest(source: source, preparation: nil, name: name, allowUncommittedChanges: false, targetProviderID: nil)
            }
        }
    }

    @Test("Other-directory Fork requires an explicit Host directory and the Host capability")
    func arbitraryDirectory() throws {
        let source = try #require(AgentForkSource(pane: pane("%1", index: 1)))
        let directorySource = RoomDirectorySource(id: "host", list: { _ in throw CancellationError() })
        let config = configuration(sources: [source], directorySource: directorySource)
        let request = try config.forkRequest(
            source: source, preparation: nil, destination: .otherDirectory("~/Other Project"), name: "elsewhere", allowUncommittedChanges: false,
            targetProviderID: nil
        )
        #expect(request.workingDirectory == "~/Other Project")
        #expect(request.worktree == nil)
        let unchanged = try config.forkRequest(
            source: source, preparation: nil, destination: .otherDirectory(source.workingDirectory), name: "current", allowUncommittedChanges: false,
            targetProviderID: nil
        )
        #expect(unchanged.workingDirectory == nil)
        for directory in ["", "  ", "relative", "~/line\nbreak"] {
            #expect(throws: AgentForkError.self) {
                try config.forkRequest(
                    source: source, preparation: nil, destination: .otherDirectory(directory), name: "elsewhere", allowUncommittedChanges: false,
                    targetProviderID: nil
                )
            }
        }
        let legacyHost = configuration(sources: [source])
        #expect(throws: AgentForkError.self) {
            try legacyHost.forkRequest(
                source: source, preparation: nil, destination: .otherDirectory("/other"), name: "legacy", allowUncommittedChanges: false,
                targetProviderID: nil
            )
        }
    }

    @Test("Mac/iOS worktree drafts share one name; correcting a conflict gets a fresh retry identity", arguments: ["codex", "claude-code"])
    func namedWorktree(agent: String) throws {
        let source = try #require(AgentForkSource(pane: pane("%1", index: 1, agent: agent)))
        let config = configuration(sources: [source])
        let preparation = AgentForkPreparation(source: source, worktree: .init(
            repositoryRoot: "/Host/repo", primaryRoot: "/Host/repo", head: "source-head", relativeDirectory: "", hasUncommittedChanges: false
        ))
        for name in ["", "  "] {
            #expect(throws: AgentForkError.self) {
                try config.forkRequest(
                    source: source, preparation: preparation, destination: .worktree, name: name, allowUncommittedChanges: false, targetProviderID: nil
                )
            }
        }
        let first = try config.forkRequest(
            source: source, preparation: preparation, destination: .worktree, name: "  feature  ", allowUncommittedChanges: false,
            targetProviderID: nil
        )
        #expect(first.windowName == "feature")
        #expect(first.worktree?.name == "feature")
        #expect(first.workingDirectory == nil)
        #expect(first.source.pluginID == agent)
        #expect(try preparation.worktree?.directory(name: #require(first.windowName)) == "/Host/repo/.worktrees/feature")
        let corrected = try config.forkRequest(
            source: source, preparation: preparation, destination: .worktree, name: "feature-2", allowUncommittedChanges: false, targetProviderID: nil
        )
        #expect(corrected.requestID != first.requestID)
        #expect(corrected.windowName == corrected.worktree?.name)
    }

    @Test("Worktree review preserves the selected source HEAD and requires dirty-file acknowledgement", arguments: [false, true])
    func worktree(hasChanges: Bool) throws {
        let source = try #require(AgentForkSource(pane: pane("%1", index: 1)))
        let config = configuration(sources: [source])
        let preparation = AgentForkPreparation(source: source, worktree: .init(
            repositoryRoot: "/Host/repo", primaryRoot: "/Host/repo", head: "source-head", relativeDirectory: "src", hasUncommittedChanges: hasChanges
        ))
        if hasChanges {
            #expect(throws: AgentForkError.self) { try config.worktreeRequest(source: source, preparation: preparation, destination: .worktree, name: "new", allowUncommittedChanges: false) }
        }
        let request = try #require(try config.worktreeRequest(source: source, preparation: preparation, destination: .worktree, name: "new", allowUncommittedChanges: hasChanges))
        #expect(request == .init(name: "new", expectedHead: "source-head", allowUncommittedChanges: hasChanges))
        #expect(throws: AgentForkError.self) { try config.worktreeRequest(source: source, preparation: preparation, destination: .worktree, name: "../escape", allowUncommittedChanges: true) }
    }

    @Test("Switching source requires its own preparation; failed checks never downgrade to current-directory Fork")
    func mismatchedPreparation() throws {
        let codex = try #require(AgentForkSource(pane: pane("%1", index: 1)))
        let claude = try #require(AgentForkSource(pane: pane("%2", index: 2, agent: "claude-code")))
        let config = configuration(sources: [codex, claude])
        let wrongSource = AgentForkPreparation(source: codex, worktree: .init(
            repositoryRoot: "/Host/repo", primaryRoot: "/Host/repo", head: "codex-head", relativeDirectory: "", hasUncommittedChanges: false
        ))
        let preparations: [AgentForkPreparation?] = [nil, wrongSource, .init(source: claude, worktree: nil, worktreeUnavailableReason: "Not a Git repository")]
        for preparation in preparations {
            #expect(throws: AgentForkError.self) {
                try config.worktreeRequest(source: claude, preparation: preparation, destination: .worktree, name: "new", allowUncommittedChanges: true)
            }
        }
        let differentWindow = try #require(AgentForkSource(pane: pane("%9", index: 9)))
        #expect(throws: AgentForkError.self) {
            try configuration(sources: [codex]).worktreeRequest(source: differentWindow, preparation: nil, destination: .currentDirectory, name: "", allowUncommittedChanges: false)
        }
    }

    @Test("Fork capability is per Host and rechecked for offline, legacy and downgraded peers")
    func hostAvailability() {
        let store = RoomStore()
        store.handleStateUpdate(SessionStateMessage(pairId: "office", paneStates: [:], supportsAgentFork: true))
        #expect(store.agentForkUnavailableReason(hostID: "office", isConnected: true) == nil)
        #expect(store.agentForkUnavailableReason(hostID: "office", isConnected: true, requiresDirectory: true)?.contains("directory") == true)
        #expect(store.agentForkUnavailableReason(hostID: "office", isConnected: false)?.contains("offline") == true)
        #expect(store.agentForkUnavailableReason(hostID: "home", isConnected: true)?.contains("Update") == true)
        store.handleStateUpdate(SessionStateMessage(pairId: "office", paneStates: [:]))
        #expect(store.agentForkUnavailableReason(hostID: "office", isConnected: true) != nil)
        store.handleStateUpdate(SessionStateMessage(pairId: "office", paneStates: [:], supportsAgentFork: true))
        store.clearRooms(for: "office")
        #expect(store.agentForkUnavailableReason(hostID: "office", isConnected: true) != nil)
        store.handleStateUpdate(SessionStateMessage(
            pairId: "office", paneStates: [:], supportsAgentFork: true, supportsAgentForkDirectory: true
        ))
        #expect(store.hostsSupportingAgentForkDirectory.contains("office"))
        #expect(store.agentForkUnavailableReason(hostID: "office", isConnected: true, requiresDirectory: true) == nil)
        store.handleStateUpdate(SessionStateMessage(pairId: "office", paneStates: [:], supportsAgentFork: true))
        #expect(!store.hostsSupportingAgentForkDirectory.contains("office"))
        #expect(store.agentForkUnavailableReason(hostID: "office", isConnected: true, requiresDirectory: true)?.contains("Update") == true)
    }

    #if os(macOS)
        @Test("Fork starts with the directory browser collapsed")
        func startsWithDirectoryBrowserCollapsed() async throws {
            let source = try #require(AgentForkSource(pane: pane("%1", index: 1)))
            var paths: [String] = []
            let configuration = AgentForkConfiguration(sources: [source], directorySource: .init(id: "host") { request in
                paths.append(request.path)
                return .init(directory: request.path, parentDirectory: "/Host", isExactDirectory: true, entries: [])
            }, prepare: { .init(source: $0, worktree: nil) }, fork: { _ in
                Issue.record("Browsing should not create a Fork")
            })
            _ = NSApplication.shared
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentForkPanel(configuration: configuration))
            window.orderBack(nil)
            defer { window.close() }

            try await Task.sleep(for: .milliseconds(400))
            #expect(paths.isEmpty)
        }

        @Test("Native window context menu opens one Fork form directly")
        func nativeForkContextMenu() throws {
            let source = try #require(AgentForkSource(pane: pane("%1", index: 1)))
            var opened = false
            let button = AgentForkButton(sources: [source], unavailableReason: nil, open: { opened = true })
            let item = try #require(buttonParts(button.contextMenuItem))
            #expect(item.title == "Fork")
            #expect(item.isEnabled)
            item.action()
            #expect(opened)
        }

        @Test("Native window context menu explains an unavailable Fork")
        func nativeForkContextMenuUnavailable() throws {
            let button = AgentForkButton(sources: [], unavailableReason: "Host is offline.", open: { })
            let item = try #require(buttonParts(button.contextMenuItem))
            #expect(item.title.contains("Host is offline."))
            #expect(!item.isEnabled)
        }

        private func buttonParts(
            _ item: ContextMenuItem
        ) -> (title: String, isEnabled: Bool, action: @MainActor () -> Void)? {
            guard case let .button(title, _, isEnabled, _, action) = item else { return nil }
            return (title, isEnabled, action)
        }
    #endif

    @Test("Antigravity native Fork remains available with or without cross-Agent handoff capability")
    func antigravityNativeForkWithHandoffCapability() {
        let agy = pane("%9", index: 9, agent: "antigravity")
        let codex = pane("%1", index: 1, agent: "codex")
        // Native Fork does not require the separate cross-Agent handoff capability.
        #expect(AgentForkConfiguration.orderedSources(panes: [agy], focusedPaneID: "%9").map(\.paneID) == ["%9"])
        #expect(AgentForkConfiguration.orderedSources(panes: [agy, codex], focusedPaneID: "%9").map(\.paneID) == ["%9", "%1"])
        // Handoff support preserves the same native source ordering.
        #expect(AgentForkConfiguration.orderedSources(panes: [agy], focusedPaneID: "%9", hostSupportsHandoff: true).map(\.paneID) == ["%9"])
        #expect(AgentForkConfiguration.orderedSources(panes: [agy, codex], focusedPaneID: "%9", hostSupportsHandoff: true).map(\.paneID) == ["%9", "%1"])
        #expect(AgentForkSource.unavailableReason(panes: [agy], hostSupportsHandoff: false) == nil)
        #expect(AgentForkSource.unavailableReason(panes: [agy], hostSupportsHandoff: true) == nil)
    }

    @Test("Cross-Agent handoff request builds cleanly, isolates native Fork from busy handoff gate, and enforces Host capability")
    func crossAgentHandoffConfiguration() throws {
        let codex = try #require(AgentForkSource(pane: pane("%1", index: 1, agent: "codex")))
        let agy = try #require(AgentForkSource(pane: pane("%2", index: 2, agent: "antigravity")))
        let directorySource = RoomDirectorySource(id: "host", list: { _ in throw CancellationError() })
        let config = AgentForkConfiguration(
            sources: [codex, agy],
            directorySource: directorySource,
            hostSupportsHandoff: true,
            prepare: { .init(source: $0, worktree: nil) },
            fork: { _ in }
        )

        let targets: [AgentHandoffTargetOption] = [
            .init(pluginID: "codex", displayName: "Codex", isNativeFork: true, providers: [.init(id: "openai", name: "OpenAI")]),
            .init(pluginID: "claude-code", displayName: "Claude Code", isNativeFork: false, providers: [.init(id: "anthropic", name: "Anthropic")], defaultProviderID: "anthropic"),
            .init(pluginID: "antigravity", displayName: "Antigravity", isNativeFork: false, unavailableReason: "Enable Antigravity in Settings."),
        ]
        let preparedCodex = AgentForkPreparation(
            source: codex,
            worktree: .init(repositoryRoot: "/Host/repo", primaryRoot: "/Host/repo", head: "HEAD", relativeDirectory: "", hasUncommittedChanges: false),
            sourceSettings: .init(providerID: "openai", modelSelection: nil),
            handoffTargets: targets,
            handoffPreview: .init(
                sourcePluginID: "codex",
                sourceDisplayName: "Codex",
                totalItemCount: 4,
                includedItemCount: 4,
                omittedItemCount: 0,
                estimatedBytes: 1_024,
                targetMaximumInputBytes: 64_000,
                truncated: false
            )
        )
        #expect(config.defaultTargetPluginID(for: codex, preparation: preparedCodex) == "codex")

        // Cross-Agent request sets targetPluginID, never inherits source configuration, and carries target provider + prompt + pins.
        let handoff = try config.forkRequest(
            source: codex,
            preparation: preparedCodex,
            destination: .otherDirectory("/Other"),
            name: "claude-handoff",
            allowUncommittedChanges: false,
            targetProviderID: "anthropic",
            targetPluginID: "claude-code",
            continuationPrompt: "  Continue fixing tests  ",
            pinnedItemIDs: ["item-2"]
        )
        #expect(handoff.isCrossAgentHandoff)
        #expect(handoff.targetPluginID == "claude-code")
        #expect(handoff.targetProviderID == "anthropic")
        #expect(handoff.inheritsSourceConfiguration == nil)
        #expect(handoff.workingDirectory == "/Other")
        #expect(handoff.continuationPrompt == "Continue fixing tests")
        #expect(handoff.pinnedItemIDs == ["item-2"])

        // Unavailable target plugin is rejected.
        #expect(throws: AgentForkError.self) {
            _ = try config.forkRequest(
                source: codex,
                preparation: preparedCodex,
                name: "agy",
                allowUncommittedChanges: false,
                targetProviderID: nil,
                targetPluginID: "antigravity"
            )
        }

        // Busy handoff blocks cross-Agent handoff while STILL allowing same-Agent native Fork!
        let busyPrepared = AgentForkPreparation(
            source: codex,
            worktree: nil,
            sourceSettings: .init(providerID: "openai", modelSelection: nil),
            handoffTargets: targets,
            handoffUnavailableReason: "Wait for the source Agent to finish its current turn."
        )
        #expect(throws: AgentForkError.self) {
            _ = try config.forkRequest(
                source: codex,
                preparation: busyPrepared,
                name: "claude-handoff",
                allowUncommittedChanges: false,
                targetProviderID: nil,
                targetPluginID: "claude-code"
            )
        }
        let nativeWhileBusy = try config.forkRequest(
            source: codex,
            preparation: busyPrepared,
            name: "codex-native",
            allowUncommittedChanges: false,
            targetProviderID: "openai",
            targetPluginID: "codex"
        )
        #expect(!nativeWhileBusy.isCrossAgentHandoff)
        #expect(nativeWhileBusy.inheritsSourceConfiguration == true)

        // Same-Agent Antigravity defaults to native Fork; switching target performs cross-Agent handoff.
        let preparedAgy = AgentForkPreparation(
            source: agy,
            worktree: nil,
            sourceSettings: .init(providerID: nil, modelSelection: nil),
            handoffTargets: [
                .init(pluginID: "antigravity", displayName: "Antigravity", isNativeFork: true),
                .init(pluginID: "claude-code", displayName: "Claude Code", isNativeFork: false),
            ]
        )
        #expect(config.defaultTargetPluginID(for: agy, preparation: preparedAgy) == "antigravity")
        let agyNativeFork = try config.forkRequest(
            source: agy,
            preparation: preparedAgy,
            name: "agy-fork",
            allowUncommittedChanges: false,
            targetProviderID: nil,
            targetPluginID: "antigravity"
        )
        #expect(!agyNativeFork.isCrossAgentHandoff)
        #expect(agyNativeFork.targetPluginID == nil)
        #expect(agyNativeFork.inheritsSourceConfiguration == true)
        let agyToClaude = try config.forkRequest(
            source: agy,
            preparation: preparedAgy,
            name: "agy-to-claude",
            allowUncommittedChanges: false,
            targetProviderID: nil,
            targetPluginID: "claude-code",
            continuationPrompt: "Continue in Claude"
        )
        #expect(agyToClaude.isCrossAgentHandoff)
        #expect(agyToClaude.targetPluginID == "claude-code")

        // Legacy Host (hostSupportsHandoff == false) refuses cross-Agent handoff.
        let legacyConfig = AgentForkConfiguration(
            sources: [codex],
            hostSupportsHandoff: false,
            prepare: { .init(source: $0, worktree: nil) },
            fork: { _ in }
        )
        #expect(throws: AgentForkError.self) {
            _ = try legacyConfig.forkRequest(
                source: codex,
                preparation: preparedCodex,
                name: "blocked",
                allowUncommittedChanges: false,
                targetProviderID: nil,
                targetPluginID: "claude-code"
            )
        }

        // Cross-Agent handoff is rejected when preparation did not supply handoffTargets.
        let noTargetsPrepared = AgentForkPreparation(source: codex, worktree: nil, handoffTargets: nil)
        #expect(throws: AgentForkError.self) {
            _ = try config.forkRequest(
                source: codex,
                preparation: noTargetsPrepared,
                name: "missing-targets",
                allowUncommittedChanges: false,
                targetProviderID: nil,
                targetPluginID: "claude-code"
            )
        }

        // CRLF / CR line endings in continuationPrompt are normalized cleanly instead of tripping control-char validation.
        let crlfRequest = try config.forkRequest(
            source: codex,
            preparation: preparedCodex,
            name: "crlf-ok",
            allowUncommittedChanges: false,
            targetProviderID: "anthropic",
            targetPluginID: "claude-code",
            continuationPrompt: "Step 1\r\nStep 2\rStep 3"
        )
        #expect(crlfRequest.continuationPrompt == "Step 1\nStep 2\nStep 3")
        #expect(throws: AgentForkError.self) {
            _ = try config.forkRequest(
                source: codex,
                preparation: preparedCodex,
                name: "ctrl-char",
                allowUncommittedChanges: false,
                targetProviderID: "anthropic",
                targetPluginID: "claude-code",
                continuationPrompt: "Bad\u{001B}[31mEscape"
            )
        }
    }

    @Test("RoomStore gates cross-Agent handoff separately from native Fork and clears on downgrade")
    func roomStoreHandoffCapabilityGate() {
        let store = RoomStore()
        store.handleStateUpdate(SessionStateMessage(pairId: "mac", paneStates: [:], supportsAgentFork: true))
        #expect(store.agentForkUnavailableReason(hostID: "mac", isConnected: true) == nil)
        #expect(store.agentForkUnavailableReason(hostID: "mac", isConnected: true, requiresHandoff: true)?.contains("Update") == true)

        store.handleStateUpdate(SessionStateMessage(pairId: "mac", paneStates: [:], supportsAgentFork: true, supportsAgentHandoff: true, supportsSameAgentContextFork: true))
        #expect(store.agentForkUnavailableReason(hostID: "mac", isConnected: true, requiresHandoff: true) == nil)
        #expect(store.hostsSupportingSameAgentContextFork.contains("mac"))

        store.handleStateUpdate(SessionStateMessage(pairId: "mac", paneStates: [:], supportsAgentFork: true))
        #expect(store.agentForkUnavailableReason(hostID: "mac", isConnected: true, requiresHandoff: true)?.contains("Update") == true)
        #expect(!store.hostsSupportingSameAgentContextFork.contains("mac"))
        store.handleStateUpdate(SessionStateMessage(pairId: "mac", paneStates: [:], supportsSameAgentContextFork: true))
        store.clearRooms(for: "mac")
        #expect(!store.hostsSupportingSameAgentContextFork.contains("mac"))
    }

    @Test("D04: Fork model customization is gated by Host capability across AgentForkConfiguration and RoomStore")
    func forkModelCustomizationHostCapabilityGate() throws {
        let codex = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
            agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: UUID().uuidString
        )))
        let prepared = AgentForkPreparation(
            source: codex,
            worktree: nil,
            providers: [
                .init(id: "openai", name: "OpenAI", kind: .officialSubscription),
                .init(id: "openai:c1", name: "OpenAI · Work", kind: .officialSubscription),
            ],
            sourceSettings: .init(
                providerID: "openai",
                modelSelection: .init(model: "gpt-5.4", effort: "high"),
                modelName: "GPT-5.4",
                modelSource: .live
            )
        )

        // Old Host (hostSupportsForkModelCustomization == false): rejects explicit model policy/custom overrides,
        // and standard Fork omits new fields cleanly.
        let oldHostConfig = AgentForkConfiguration(
            sources: [codex],
            hostSupportsForkModelCustomization: false,
            prepare: { _ in prepared },
            fork: { _ in }
        )
        #expect(throws: AgentForkError.self) {
            _ = try oldHostConfig.forkRequest(
                source: codex,
                preparation: prepared,
                name: "cross",
                allowUncommittedChanges: false,
                targetProviderID: "openai:c1",
                modelPolicy: .custom,
                modelSelection: .init(model: "gpt-5.4", effort: "high")
            )
        }
        let oldHostReq = try oldHostConfig.forkRequest(
            source: codex,
            preparation: prepared,
            name: "cross",
            allowUncommittedChanges: false,
            targetProviderID: "openai:c1"
        )
        #expect(!oldHostReq.usesForkModelCustomization)
        #expect(oldHostReq.targetProviderID == "openai:c1")

        // New Host (hostSupportsForkModelCustomization == true): emits all 3 model policies,
        // while unchanged same-provider inherit preserves Quick/Inherited Fork semantics.
        let newHostConfig = AgentForkConfiguration(
            sources: [codex],
            hostSupportsForkModelCustomization: true,
            prepare: { _ in prepared },
            fork: { _ in }
        )
        let sameUnchanged = try newHostConfig.forkRequest(
            source: codex,
            preparation: prepared,
            name: "same",
            allowUncommittedChanges: false,
            targetProviderID: "openai",
            modelPolicy: .inheritSource
        )
        #expect(sameUnchanged.inheritsSourceConfiguration == true)
        #expect(sameUnchanged.targetProviderID == nil)
        #expect(!sameUnchanged.usesForkModelCustomization)

        let sameTargetDefault = try newHostConfig.forkRequest(
            source: codex,
            preparation: prepared,
            name: "same-def",
            allowUncommittedChanges: false,
            targetProviderID: "openai",
            modelPolicy: .targetDefault
        )
        #expect(sameTargetDefault.inheritsSourceConfiguration == nil)
        #expect(sameTargetDefault.targetProviderID == "openai")
        #expect(sameTargetDefault.modelPolicy == .targetDefault)

        let crossCustom = try newHostConfig.forkRequest(
            source: codex,
            preparation: prepared,
            name: "cross-custom",
            allowUncommittedChanges: false,
            targetProviderID: "openai:c1",
            modelPolicy: .custom,
            modelSelection: .init(model: "o3-pro", effort: "high")
        )
        #expect(crossCustom.targetProviderID == "openai:c1")
        #expect(crossCustom.modelPolicy == .custom)
        #expect(crossCustom.modelSelection == .init(model: "o3-pro", effort: "high"))

        // RoomStore gates model customization separately and clears on downgrade/disconnect.
        let store = RoomStore()
        store.handleStateUpdate(SessionStateMessage(pairId: "mac", paneStates: [:], supportsAgentFork: true))
        #expect(store.agentForkUnavailableReason(hostID: "mac", isConnected: true, requiresModelCustomization: true)?.contains("Update") == true)

        store.handleStateUpdate(SessionStateMessage(pairId: "mac", paneStates: [:], supportsAgentFork: true, supportsAgentForkModelCustomization: true))
        #expect(store.agentForkUnavailableReason(hostID: "mac", isConnected: true, requiresModelCustomization: true) == nil)
        #expect(store.hostsSupportingAgentForkModelCustomization.contains("mac"))

        store.handleStateUpdate(SessionStateMessage(pairId: "mac", paneStates: [:], supportsAgentFork: true))
        #expect(store.agentForkUnavailableReason(hostID: "mac", isConnected: true, requiresModelCustomization: true)?.contains("Update") == true)
        #expect(!store.hostsSupportingAgentForkModelCustomization.contains("mac"))

        store.handleStateUpdate(SessionStateMessage(pairId: "mac", paneStates: [:], supportsAgentForkModelCustomization: true))
        store.clearRooms(for: "mac")
        #expect(!store.hostsSupportingAgentForkModelCustomization.contains("mac"))

        // D07: Per-plugin model customization gating (old Host defaults to codex + claude-code only,
        // blocking Antigravity customization; new Host explicitly advertises antigravity).
        store.handleStateUpdate(SessionStateMessage(
            pairId: "old-mac",
            paneStates: [:],
            supportsAgentFork: true,
            supportsAgentForkModelCustomization: true
        ))
        #expect(store.forkModelCustomizationPluginIDs(for: "old-mac") == ["codex", "claude-code"])
        #expect(store.agentForkUnavailableReason(hostID: "old-mac", isConnected: true, requiresModelCustomization: true, pluginID: "codex") == nil)
        #expect(store.agentForkUnavailableReason(hostID: "old-mac", isConnected: true, requiresModelCustomization: true, pluginID: "antigravity")?.contains("Update") == true)

        store.handleStateUpdate(SessionStateMessage(
            pairId: "new-mac",
            paneStates: [:],
            supportsAgentFork: true,
            supportsAgentForkModelCustomization: true,
            agentForkModelCustomizationPluginIDs: ["codex", "claude-code", "antigravity"]
        ))
        #expect(store.forkModelCustomizationPluginIDs(for: "new-mac") == ["codex", "claude-code", "antigravity"])
        #expect(store.agentForkUnavailableReason(hostID: "new-mac", isConnected: true, requiresModelCustomization: true, pluginID: "antigravity") == nil)

        let agy = try #require(AgentForkSource(pane: pane("%9", index: 1, agent: "antigravity")))
        let agyOldHost = AgentForkConfiguration(
            sources: [agy],
            hostSupportsForkModelCustomization: true,
            prepare: { _ in .init(source: agy, worktree: nil) },
            fork: { _ in }
        )
        #expect(!agyOldHost.supportsForkModelCustomization(for: "antigravity"))
        #expect(throws: AgentForkError.self) {
            _ = try agyOldHost.forkRequest(
                source: agy,
                preparation: nil,
                name: "agy-old",
                allowUncommittedChanges: false,
                targetProviderID: "google",
                modelPolicy: .custom,
                modelSelection: .init(model: "gemini-2.5-pro", effort: "high")
            )
        }
        let agyNewHost = AgentForkConfiguration(
            sources: [agy],
            hostSupportsForkModelCustomization: true,
            hostForkModelCustomizationPluginIDs: ["codex", "claude-code", "antigravity"],
            prepare: { _ in .init(source: agy, worktree: nil) },
            fork: { _ in }
        )
        #expect(agyNewHost.supportsForkModelCustomization(for: "antigravity"))
        let agyCustom = try agyNewHost.forkRequest(
            source: agy,
            preparation: nil,
            name: "agy-new",
            allowUncommittedChanges: false,
            targetProviderID: "google:g1",
            modelPolicy: .custom,
            modelSelection: .init(model: "gemini-2.5-pro", effort: "high")
        )
        #expect(agyCustom.modelPolicy == .custom)
        #expect(agyCustom.modelSelection == .init(model: "gemini-2.5-pro", effort: "high"))

        // D07: Toggling Context Fork preserves a still-valid explicit target provider (e.g. google:g2).
        let agyPrep = AgentForkPreparation(
            source: agy,
            worktree: nil,
            providers: [
                .init(id: "google", name: "Google (official login)", kind: .officialSubscription),
                .init(id: "google:g1", name: "Google · Work", kind: .officialSubscription),
                .init(id: "google:g2", name: "Google · Personal", kind: .officialSubscription),
            ],
            sourceSettings: .init(providerID: "google:g1", modelSelection: nil),
            handoffTargets: [
                .init(
                    pluginID: "antigravity",
                    displayName: "Antigravity",
                    isNativeFork: true,
                    providers: [
                        .init(id: "google", name: "Google (official login)", kind: .officialSubscription),
                        .init(id: "google:g1", name: "Google · Work", kind: .officialSubscription),
                        .init(id: "google:g2", name: "Google · Personal", kind: .officialSubscription),
                    ],
                    defaultProviderID: "google"
                ),
            ]
        )
        #expect(AgentForkPanel.resolvedTargetProviderOnContextForkToggle(
            currentTargetProviderID: "google:g2",
            useContextFork: true,
            targetPluginID: "antigravity",
            source: agy,
            preparation: agyPrep
        ) == "google:g2")
        #expect(AgentForkPanel.resolvedTargetProviderOnContextForkToggle(
            currentTargetProviderID: "invalid-id",
            useContextFork: true,
            targetPluginID: "antigravity",
            source: agy,
            preparation: agyPrep
        ) == "google")

        // D08: AgentLaunchProviderPicker preserves uncategorized options (ADC) when grouped into sections.
        let agyLaunch = RoomLaunchAgent(
            id: "antigravity",
            name: "Antigravity",
            providers: [
                .init(id: "google", name: "Google (official login)", kind: .officialSubscription),
                .init(id: "google:g1", name: "Google · Work", kind: .officialSubscription),
                .init(id: "adc", name: "Application Default Credentials (ADC)"),
                .init(id: "gw", name: "Gateway", kind: .customAPI, storageBadge: "Vault · Touch ID"),
            ],
            defaultProviderID: "google:g1"
        )
        let sections = try #require(AgentLaunchProviderPicker.groupedSections(for: agyLaunch))
        #expect(sections.map(\.title) == ["Subscriptions", "Custom API", "Other"])
        #expect(sections.last?.providers.map(\.id) == ["adc"])
        #expect(AgentLaunchProviderPicker.autoMenuLabel(for: agyLaunch) == "Auto (Project binding or Google · Work)")
    }

    #if os(macOS)
        @Test("AgentHandoffDeliveryBanner renders cleanly across all delivery statuses")
        func deliveryBannerRendersAllStatuses() {
            _ = NSApplication.shared
            for deliveryStatus: AgentHandoffDeliveryStatus in [.delivering, .awaitingDelivery, .uncertain, .failed] {
                let status = AgentHandoffPaneStatus(
                    handoffID: UUID(),
                    sourcePluginID: "codex",
                    targetPluginID: "claude-code",
                    status: deliveryStatus,
                    message: "Status: \(deliveryStatus.rawValue)",
                    canRetry: deliveryStatus == .awaitingDelivery
                )
                let host = NSHostingView(rootView: AgentHandoffDeliveryBanner(
                    status: status,
                    paneID: "%9",
                    isConnected: true,
                    onRetry: { _ in },
                    onCopy: { _ in "rendered context" }
                ))
                host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.height > 0)
            }
        }
    #endif
}
