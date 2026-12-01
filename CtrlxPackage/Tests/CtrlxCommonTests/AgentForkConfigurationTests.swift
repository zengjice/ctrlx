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
struct AgentForkConfigurationTests {
    @Test("Shared Mac/iOS panel callbacks retain MainActor isolation across suspension")
    func callbackIsolation() async throws {
        let source = try #require(AgentForkSource(pane: pane("%1", index: 1)))
        var calls = 0
        let config = AgentForkConfiguration(sources: [source], destination: .currentDirectory, prepare: { source in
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
        sources: [AgentForkSource], destination: AgentForkDestination, directorySource: SessionDirectorySource? = nil
    ) -> AgentForkConfiguration {
        AgentForkConfiguration(sources: sources, destination: destination, directorySource: directorySource, prepare: { _ in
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
        #expect(source.pluginID == "antigravity" && !source.supportsFork)
        #expect(AgentForkConfiguration.orderedSources(panes: [agy], focusedPaneID: "%9").isEmpty)
        #expect(AgentForkSource.unavailableReason(panes: [agy])?.contains("/fork") == true)
        #expect(AgentForkConfiguration.orderedSources(panes: [agy, pane("%1", index: 1)], focusedPaneID: "%9").map(\.paneID) == ["%1"])
    }

    #if os(macOS)
        @Test("Mac native Fork menus filter Resume-only Agents before enabling destinations")
        func nativeMenuFiltersResumeOnlyAgents() {
            let agy = pane("%9", index: 9, agent: "antigravity")
            for mixed in [false, true] {
                let panes = mixed ? [agy, pane("%1", index: 1)] : [agy]
                let sources = AgentForkConfiguration.orderedSources(panes: panes, focusedPaneID: "%9")
                let menu = AgentForkMenu(sources: sources, unavailableReason: nil, sourceUnavailableReason: AgentForkSource.unavailableReason(panes: panes), choose: { _ in })
                guard case let .submenu(_, _, _, _, items) = menu.contextMenuItem else { Issue.record("Missing native Fork submenu")
                    return
                }
                let buttons = items.compactMap(buttonParts)
                #expect(buttons.prefix(3).count == 3)
                #expect(buttons.prefix(3).allSatisfy { $0.isEnabled == mixed })
                #expect(sources.map(\.pluginID) == (mixed ? ["codex"] : []))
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
        let config = configuration(sources: [source], destination: .currentDirectory)
        #expect(try config.worktreeRequest(source: source, preparation: nil, name: "", allowUncommittedChanges: false) == nil)
    }

    @Test("Fork preserves the form's official, custom and explicit CLI Provider selections", arguments: ["openai", "custom", nil] as [String?])
    func providerSelection(providerID: String?) throws {
        let source = try #require(AgentForkSource(pane: pane("%1", index: 1)))
        let config = configuration(sources: [source], destination: .currentDirectory)
        let request = try config.forkRequest(
            source: source, preparation: nil, name: "fork", allowUncommittedChanges: false, targetProviderID: providerID
        )
        #expect(request.targetProviderID == providerID)
    }

    @Test("Mac/iOS current-directory Fork uses the entered window name without needing Git", arguments: ["codex", "claude-code"])
    func currentDirectoryName(agent: String) throws {
        let source = try #require(AgentForkSource(pane: pane("%1", index: 1, agent: agent)))
        let config = configuration(sources: [source], destination: .currentDirectory)
        let request = try config.forkRequest(
            source: source, preparation: nil, name: "  我的 Fork  ", allowUncommittedChanges: false,
            targetProviderID: nil, directory: "/Other Place"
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
        let directorySource = SessionDirectorySource(id: "host", list: { _ in throw CancellationError() })
        let config = configuration(sources: [source], destination: .otherDirectory, directorySource: directorySource)
        let request = try config.forkRequest(
            source: source, preparation: nil, name: "elsewhere", allowUncommittedChanges: false,
            targetProviderID: nil, directory: "~/Other Project"
        )
        #expect(request.workingDirectory == "~/Other Project")
        #expect(request.worktree == nil)
        let unchanged = try config.forkRequest(
            source: source, preparation: nil, name: "current", allowUncommittedChanges: false,
            targetProviderID: nil, directory: source.workingDirectory
        )
        #expect(unchanged.workingDirectory == nil)
        for directory in [nil, "", "  ", "relative", "~/line\nbreak"] as [String?] {
            #expect(throws: AgentForkError.self) {
                try config.forkRequest(
                    source: source, preparation: nil, name: "elsewhere", allowUncommittedChanges: false,
                    targetProviderID: nil, directory: directory
                )
            }
        }
        let legacyHost = configuration(sources: [source], destination: .otherDirectory)
        #expect(throws: AgentForkError.self) {
            try legacyHost.forkRequest(
                source: source, preparation: nil, name: "legacy", allowUncommittedChanges: false,
                targetProviderID: nil, directory: "/other"
            )
        }
    }

    @Test("Mac/iOS worktree drafts share one name; correcting a conflict gets a fresh retry identity", arguments: ["codex", "claude-code"])
    func namedWorktree(agent: String) throws {
        let source = try #require(AgentForkSource(pane: pane("%1", index: 1, agent: agent)))
        let config = configuration(sources: [source], destination: .worktree)
        let preparation = AgentForkPreparation(source: source, worktree: .init(
            repositoryRoot: "/Host/repo", primaryRoot: "/Host/repo", head: "source-head", relativeDirectory: "", hasUncommittedChanges: false
        ))
        for name in ["", "  "] {
            #expect(throws: AgentForkError.self) {
                try config.forkRequest(
                    source: source, preparation: preparation, name: name, allowUncommittedChanges: false, targetProviderID: nil
                )
            }
        }
        let first = try config.forkRequest(
            source: source, preparation: preparation, name: "  feature  ", allowUncommittedChanges: false,
            targetProviderID: nil, directory: "/other"
        )
        #expect(first.windowName == "feature")
        #expect(first.worktree?.name == "feature")
        #expect(first.workingDirectory == nil)
        #expect(first.source.pluginID == agent)
        #expect(try preparation.worktree?.directory(name: #require(first.windowName)) == "/Host/repo/.worktrees/feature")
        let corrected = try config.forkRequest(
            source: source, preparation: preparation, name: "feature-2", allowUncommittedChanges: false, targetProviderID: nil
        )
        #expect(corrected.requestID != first.requestID)
        #expect(corrected.windowName == corrected.worktree?.name)
    }

    @Test("Worktree review preserves the selected source HEAD and requires dirty-file acknowledgement", arguments: [false, true])
    func worktree(hasChanges: Bool) throws {
        let source = try #require(AgentForkSource(pane: pane("%1", index: 1)))
        let config = configuration(sources: [source], destination: .worktree)
        let preparation = AgentForkPreparation(source: source, worktree: .init(
            repositoryRoot: "/Host/repo", primaryRoot: "/Host/repo", head: "source-head", relativeDirectory: "src", hasUncommittedChanges: hasChanges
        ))
        if hasChanges {
            #expect(throws: AgentForkError.self) { try config.worktreeRequest(source: source, preparation: preparation, name: "new", allowUncommittedChanges: false) }
        }
        let request = try #require(try config.worktreeRequest(source: source, preparation: preparation, name: "new", allowUncommittedChanges: hasChanges))
        #expect(request == .init(name: "new", expectedHead: "source-head", allowUncommittedChanges: hasChanges))
        #expect(throws: AgentForkError.self) { try config.worktreeRequest(source: source, preparation: preparation, name: "../escape", allowUncommittedChanges: true) }
    }

    @Test("Switching source requires its own preparation; failed checks never downgrade to current-directory Fork")
    func mismatchedPreparation() throws {
        let codex = try #require(AgentForkSource(pane: pane("%1", index: 1)))
        let claude = try #require(AgentForkSource(pane: pane("%2", index: 2, agent: "claude-code")))
        let config = configuration(sources: [codex, claude], destination: .worktree)
        let wrongSource = AgentForkPreparation(source: codex, worktree: .init(
            repositoryRoot: "/Host/repo", primaryRoot: "/Host/repo", head: "codex-head", relativeDirectory: "", hasUncommittedChanges: false
        ))
        let preparations: [AgentForkPreparation?] = [nil, wrongSource, .init(source: claude, worktree: nil, worktreeUnavailableReason: "Not a Git repository")]
        for preparation in preparations {
            #expect(throws: AgentForkError.self) {
                try config.worktreeRequest(source: claude, preparation: preparation, name: "new", allowUncommittedChanges: true)
            }
        }
        let differentWindow = try #require(AgentForkSource(pane: pane("%9", index: 9)))
        #expect(throws: AgentForkError.self) {
            try configuration(sources: [codex], destination: .currentDirectory).worktreeRequest(source: differentWindow, preparation: nil, name: "", allowUncommittedChanges: false)
        }
    }

    @Test("Fork capability is per Host and rechecked for offline, legacy and downgraded peers")
    func hostAvailability() {
        let store = SessionStore()
        store.handleStateUpdate(SessionStateMessage(pairId: "office", paneStates: [:], supportsAgentFork: true))
        #expect(store.agentForkUnavailableReason(hostID: "office", isConnected: true) == nil)
        #expect(store.agentForkUnavailableReason(hostID: "office", isConnected: true, requiresDirectory: true)?.contains("directory") == true)
        #expect(store.agentForkUnavailableReason(hostID: "office", isConnected: false)?.contains("offline") == true)
        #expect(store.agentForkUnavailableReason(hostID: "home", isConnected: true)?.contains("Update") == true)
        store.handleStateUpdate(SessionStateMessage(pairId: "office", paneStates: [:]))
        #expect(store.agentForkUnavailableReason(hostID: "office", isConnected: true) != nil)
        store.handleStateUpdate(SessionStateMessage(pairId: "office", paneStates: [:], supportsAgentFork: true))
        store.clearSessions(for: "office")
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
        @Test("A blank Fork directory field browses the source Agent's current directory")
        func browseSourceFromEmptyForkDirectory() async throws {
            let source = try #require(AgentForkSource(pane: pane("%1", index: 1)))
            var paths: [String] = []
            let configuration = AgentForkConfiguration(sources: [source], destination: .otherDirectory, directorySource: .init(id: "host") { request in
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

            for _ in 0..<100 {
                if !paths.isEmpty {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(paths.first == source.workingDirectory)
        }

        @Test("Native window context menu preserves every Fork destination and action")
        func nativeForkContextMenu() throws {
            let source = try #require(AgentForkSource(pane: pane("%1", index: 1)))
            var chosen: [AgentForkDestination] = []
            let menu = AgentForkMenu(
                sources: [source], unavailableReason: nil, sourceUnavailableReason: nil,
                allowsOtherDirectory: true, choose: { chosen.append($0) }
            )
            guard case let .submenu(title, _, isEnabled, _, items) = menu.contextMenuItem else {
                Issue.record("Expected a native Fork submenu")
                return
            }
            let buttons = try items.map { try #require(buttonParts($0)) }
            #expect(title == "Fork")
            #expect(isEnabled)
            #expect(buttons.map { $0.title } == ["In Current Directory", "In Other Directory…", "In New Worktree…"])
            #expect(buttons.allSatisfy { $0.isEnabled })
            for button in buttons {
                button.action()
            }
            #expect(chosen == [.currentDirectory, .otherDirectory, .worktree])
        }

        @Test("Native window context menu explains an unavailable Fork without hiding its submenu")
        func nativeForkContextMenuUnavailable() throws {
            let menu = AgentForkMenu(
                sources: [], unavailableReason: "Host is offline.", sourceUnavailableReason: nil,
                allowsOtherDirectory: true, choose: { _ in }
            )
            guard case let .submenu(title, _, isEnabled, _, items) = menu.contextMenuItem else {
                Issue.record("Expected a native Fork submenu")
                return
            }
            let buttons = try items.map { try #require(buttonParts($0)) }
            #expect(title == "Fork")
            #expect(isEnabled)
            #expect(buttons.map { $0.title } == ["In Current Directory", "In Other Directory…", "In New Worktree…", "Host is offline."])
            #expect(buttons.allSatisfy { !$0.isEnabled })
        }

        private func buttonParts(
            _ item: ContextMenuItem
        ) -> (title: String, isEnabled: Bool, action: @MainActor () -> Void)? {
            guard case let .button(title, _, isEnabled, _, action) = item else { return nil }
            return (title, isEnabled, action)
        }
    #endif
}
