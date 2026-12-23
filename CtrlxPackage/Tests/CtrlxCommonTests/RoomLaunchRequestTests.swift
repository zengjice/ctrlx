import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

struct RoomLaunchRequestTests {
    @Test("A custom launch needs no project history and preserves the Host path")
    func customDirectory() {
        let request = RoomLaunchRequest.directory(
            path: "~/Projects/new project",
            pluginID: "codex",
            providerID: "custom"
        )
        #expect(request.requiresAgentLaunch)
        #expect(request.project?.path == "~/Projects/new project")
        #expect(request.project?.name == "new project")
        #expect(request.project?.pluginID == "codex")
        #expect(request.providerID == "custom")
    }

    @Test("A new worktree names the session and preserves its Host source and agent")
    func worktreeDirectory() {
        let worktree = ForkAgentSession.Worktree(name: "feature", expectedHead: "abc")
        let request = RoomLaunchRequest.directory(path: "~/repo/src", pluginID: "custom-agent", worktree: worktree)
        #expect(request.project?.name == "feature")
        #expect(request.project?.path == "~/repo/src")
        #expect(request.project?.pluginID == "custom-agent")
        #expect(request.requiresAgentLaunch)
        #expect(request.worktree == worktree)
        #expect(RoomLaunchRequest.terminal.worktree == nil)
    }

    @Test("Existing project configuration and Terminal semantics are preserved")
    func existingChoices() {
        let project = AgentProject(name: "Test", path: "/Host/Test", configDir: "/config", pluginID: "claude-code")
        #expect(RoomLaunchRequest.project(project).project == project)
        #expect(!RoomLaunchRequest.project(project).requiresAgentLaunch)
        #expect(RoomLaunchRequest.terminal.project == nil)
        #expect(!RoomLaunchRequest.terminal.requiresAgentLaunch)
    }

    @Test("Root and home paths have usable session names", arguments: ["/", "~", "~/"])
    func rootNames(path: String) {
        #expect(RoomLaunchRequest.directory(path: path, pluginID: "codex").project?.name == "session")
    }

    @Test("Invalid input is rejected", arguments: ["", "relative", "~someone/repo", " /repo", "/x\ny", "/x\ry", "/x\u{0}", "/x\ty"])
    func invalidPaths(path: String) {
        #expect(!RoomDirectoryPath.isValid(path))
        #expect(RoomDirectoryPath.expanded(path, hostHome: "/Users/host") == nil)
    }

    @Test("Tilde expansion uses the Host home and preserves literal shell characters")
    func hostExpansion() {
        #expect(RoomDirectoryPath.expanded("~", hostHome: "/Users/host") == "/Users/host")
        #expect(RoomDirectoryPath.expanded("~/Projects/../Other", hostHome: "/Users/host") == "/Users/host/Other")
        #expect(RoomDirectoryPath.expanded("/tmp/a 'b' $(echo x) ", hostHome: "/Users/host") == "/tmp/a 'b' $(echo x) ")
    }
}

@MainActor
struct RoomLaunchAgentTests {
    private func presentation(_ id: String, name: String) -> PluginPresentation {
        PluginPresentation(id: id, version: "1", displayName: name, shortName: name, color: "#ffffff")
    }

    @Test("Agent choices are isolated per target Host, replaced and cleared")
    func hostIsolation() {
        let store = RoomStore()
        store.handlePluginPresentations(.init(pairId: "office", presentations: [presentation("codex", name: "Codex")]))
        store.handlePluginPresentations(.init(pairId: "home", presentations: [presentation("claude-code", name: "Claude Code")]))
        #expect(store.launchAgents(for: "office") == [.init(id: "codex", name: "Codex")])
        #expect(store.launchAgents(for: "home") == [.init(id: "claude-code", name: "Claude Code")])
        #expect(store.launchAgents(for: "unknown").isEmpty)

        store.handlePluginPresentations(.init(pairId: "office", presentations: []))
        #expect(store.launchAgents(for: "office").isEmpty)
        #expect(store.launchAgents(for: "home").count == 1)
        store.clearRooms(for: "home")
        #expect(store.launchAgents(for: "home").isEmpty)
    }

    @Test("Duplicate presentation IDs cannot produce ambiguous Picker rows")
    func deduplicates() {
        let store = RoomStore()
        store.handlePluginPresentations(.init(pairId: "office", presentations: [
            presentation("codex", name: "Old"), presentation("codex", name: "Codex"),
            presentation("claude-code", name: "Claude Code"),
        ]))
        #expect(store.launchAgents(for: "office") == [
            .init(id: "claude-code", name: "Claude Code"), .init(id: "codex", name: "Codex"),
        ])
    }

    @Test("Provider choices and defaults stay scoped to their Host presentation")
    func providers() {
        let store = RoomStore()
        let providers = [AgentProviderOption(id: "openai", name: "OpenAI"), .init(id: "custom", name: "Custom")]
        store.handlePluginPresentations(.init(pairId: "office", presentations: [
            PluginPresentation(
                id: "codex", version: "1", displayName: "Codex", shortName: "Codex", color: "#ffffff",
                providers: providers, defaultProviderID: "custom"
            ),
        ]))
        #expect(store.launchAgents(for: "office") == [
            .init(id: "codex", name: "Codex", providers: providers, defaultProviderID: "custom"),
        ])
        #expect(store.launchAgents(for: "office").first?.orderedProviders.map(\.id) == ["custom", "openai"])
        #expect(store.launchAgents(for: "office").first?.defaultProvider?.id == "custom")
        #expect(store.launchAgents(for: "office").first?.initialProviderID == nil)

        store.handlePluginPresentations(.init(pairId: "legacy", presentations: [presentation("codex", name: "Codex")]))
        #expect(store.launchAgents(for: "legacy").first?.providers.isEmpty == true)
        #expect(store.launchAgents(for: "legacy").first?.defaultProvider == nil)
    }
}
