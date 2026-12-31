import CodexPluginCore
import CtrlxCore
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

/// Private native CLI profiles and tmux socket; no model prompt or live Agent input.
@MainActor
struct CodexHookUpgradeNativeTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CTRLX_HOOK_UPGRADE_CODEX"] != nil), arguments: [100, 240])
    func upgradeAndRefreshWithoutRestart(width: Int) async throws {
        try await withDependencies {
            $0[ProcessRunner.self] = .liveValue
            $0.continuousClock = ContinuousClock()
        } operation: { try await runUpgrade(width: width) }
    }

    private func runUpgrade(width: Int) async throws {
        let codex = try #require(ProcessInfo.processInfo.environment["CTRLX_HOOK_UPGRADE_CODEX"])
        let fixture = try NativeHookUpgrade(codex: codex, width: width)
        do {
            try await fixture.install(version: "1.1.0")
            try await fixture.start("old")
            #expect(try await CodexPluginCore().trustHooks(terminal: fixture.terminal("old")) == .approved)
            let pid = try await fixture.tmux(["display-message", "-p", "-t", "probe:old", "#{pane_pid}"])
            try await fixture.install(version: "1.1.1")
            try await fixture.start("new")
            let approval = try await CodexPluginCore().trustHooks(terminal: fixture.terminal("new"))
            #expect(approval == .approved || approval == .alreadyTrusted)
            #expect(try await CodexPluginCore().trustHooks(terminal: fixture.terminal("old"), refreshIfTrusted: true) == .alreadyTrusted)
            #expect(try await fixture.tmux(["display-message", "-p", "-t", "probe:old", "#{pane_pid}"]) == pid)
            let config = try String(contentsOf: fixture.home.appendingPathComponent("config.toml"), encoding: .utf8)
            let key = #"[hooks.state."ctrlx-hooks@ctrlx:hooks/hooks.json:user_prompt_submit:0:0"]"#
            let section = try #require(config.range(of: key))
            let value = config[section.upperBound...].split(separator: "[", maxSplits: 1).first ?? ""
            #expect(value.contains("enabled = true"))
            let observations = fixture.observations("old")
            #expect(observations.contains { $0.contains("1.1.0") })
            #expect(observations.contains { $0.contains("1.1.1") })
            if width == 100 {
                #expect(observations.contains { $0.contains(" \n") })
            }
            print("Native upgrade hook selections at \(width) columns: \(observations)")
        } catch {
            try await fixture.stop()
            print("Native hook upgrade evidence: \(fixture.root.path)")
            throw error
        }
        try await fixture.stop()
        try FileManager.default.removeItem(at: fixture.root)
    }
}

@MainActor
final private class NativeHookUpgrade {
    nonisolated let root: URL
    nonisolated let home: URL
    private let codex: String
    private let width: Int
    private let runner = ProcessRunner.liveValue
    private let core = CodexPluginCore()
    private let tmuxPath = "/opt/homebrew/bin/tmux"
    private let host: TmuxService
    private var launched = false
    private var selections: [String: Set<String>] = [:]

    init(codex: String, width: Int) throws {
        self.codex = codex
        self.width = width
        self.root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cx-hook-upgrade-\(UUID())")
        self.home = root.appendingPathComponent("codex")
        self.host = TmuxService(socketPath: root.appendingPathComponent("tmux.sock").path)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try """
        model = "fixture"
        model_provider = "fixture"
        check_for_update_on_startup = false
        cli_auth_credentials_store = "file"
        approval_policy = "never"
        sandbox_mode = "read-only"
        [model_providers.fixture]
        name = "Local no-prompt hook fixture"
        base_url = "http://127.0.0.1:1/v1"
        wire_api = "responses"
        requires_openai_auth = false
        [projects."\(root.path)"]
        trust_level = "trusted"
        """.write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
    }

    func install(version: String) async throws {
        let market = root.appendingPathComponent("market")
        let plugin = market.appendingPathComponent("ctrlx-hooks")
        for path in [".agents/plugins", "ctrlx-hooks/.codex-plugin", "ctrlx-hooks/hooks", "ctrlx-hooks/scripts"] {
            try FileManager.default.createDirectory(at: market.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try #"{"name":"ctrlx","plugins":[{"name":"ctrlx-hooks","source":{"source":"local","path":"./ctrlx-hooks"},"policy":{"installation":"AVAILABLE","authentication":"ON_INSTALL"},"category":"Productivity"}]}"#
            .write(to: market.appendingPathComponent(".agents/plugins/marketplace.json"), atomically: true, encoding: .utf8)
        try "{\"name\":\"ctrlx-hooks\",\"version\":\"\(version)\"}"
            .write(to: plugin.appendingPathComponent(".codex-plugin/plugin.json"), atomically: true, encoding: .utf8)
        try #"{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"\"${PLUGIN_ROOT}/scripts/hook.py\""}]}]}}"#
            .write(to: plugin.appendingPathComponent("hooks/hooks.json"), atomically: true, encoding: .utf8)
        let script = plugin.appendingPathComponent("scripts/hook.py")
        try "#!/usr/bin/env python3\n# Private version \(version)\nprint('{}')\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let env = ["HOME": root.path, "CODEX_HOME": home.path, "PATH": "/opt/homebrew/bin:/usr/bin:/bin"]
        if !launched {
            let added = try await runner.run(codex, ["plugin", "marketplace", "add", market.path], env, 30)
            guard added.isSuccess else { throw AgentHookTrustError(added.stderrString) }
        }
        let result = try await runner.run(codex, ["plugin", "add", "ctrlx-hooks@ctrlx"], env, 30)
        guard result.isSuccess else { throw AgentHookTrustError(result.stderrString) }
    }

    func tmux(_ args: [String]) async throws -> String {
        let result = try await runner.run(tmuxPath, ["-S", root.appendingPathComponent("tmux.sock").path, "-f", "/dev/null"] + args, ["TMUX": "", "TMUX_PANE": ""], 10)
        guard result.isSuccess else { throw AgentHookTrustError(result.stderrString) }
        return result.stdoutString
    }

    func start(_ name: String) async throws {
        let action = launched ? ["new-window", "-t", "probe", "-n", name] : ["new-session", "-d", "-s", "probe", "-n", name, "-x", "\(width)", "-y", "50"]
        _ = try await tmux(action + ["-c", root.path, "/usr/bin/env", "-i", "HOME=\(root.path)", "CODEX_HOME=\(home.path)", "PATH=/opt/homebrew/bin:/usr/bin:/bin", "TERM=xterm-256color", codex, "--no-daemon", "--no-alt-screen"])
        launched = true
        var stableReads = 0
        var reviewReads = 0
        var skippedReview = false
        for _ in 0..<100 {
            let lines = try await read(name)
            if CodexPluginCore.isStartupHookReview(lines: lines) {
                reviewReads += 1
                if reviewReads >= 4, !skippedReview {
                    _ = try await tmux(["send-keys", "-t", "probe:\(name)", "Escape"])
                    skippedReview = true
                }
                stableReads = 0
            } else if lines.contains(where: { $0.contains("Ask Codex to do anything") }) {
                stableReads += 1
                if stableReads >= 10 {
                    return
                }
            } else {
                stableReads = 0
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AgentHookTrustError("Private Codex did not reach its composer")
    }

    func read(_ name: String) async throws -> [String] {
        let target = try await host.captureWorkspacePane(target: "probe:\(name)")
        let capture = try await host.captureAgentTerminal(paneID: target.info.paneId, identity: target.identity)
        let lines = capture.plainLines
        let screen = lines.joined(separator: "\n")
        try screen.write(to: root.appendingPathComponent("screen-\(name).txt"), atomically: true, encoding: .utf8)
        for line in screen.components(separatedBy: .newlines).map({ $0.trimmingCharacters(in: .whitespaces) }) where line.hasPrefix("Source ") || line.hasPrefix("Command ") || line.hasPrefix("Trust ") {
            selections[name, default: []].insert(line)
        }
        if
            let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("Command ") }),
            let end = lines.indices.dropFirst(start + 1).first(where: { lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("Mode ") }) {
            selections[name, default: []].insert(lines[start..<end].joined(separator: "\n"))
        }
        return lines
    }

    func observations(_ name: String) -> [String] {
        (selections[name] ?? []).sorted()
    }

    func terminal(_ name: String) -> AgentHookTrustTerminal {
        .init(read: { try await self.read(name) }, perform: { try await self.perform($0, name: name) })
    }

    private func perform(_ action: AgentHookTrustAction, name: String) async throws {
        let target = "probe:\(name)"
        switch action {
        case .open:
            guard try await read(name).contains(where: { $0.contains("Ask Codex to do anything") }) else { throw AgentHookTrustError("Private composer is not ready") }
            _ = try await tmux(["send-keys", "-t", target, "-l", "--", "/hooks"])
            try await Task.sleep(for: .milliseconds(300))
            _ = try await tmux(["send-keys", "-t", target, "Enter"])
        case .close:
            _ = try await tmux(["send-keys", "-t", target, "Escape"])
            for _ in 0..<30 {
                if try await read(name).contains(where: { $0.contains("Ask Codex to do anything") }) {
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw AgentHookTrustError("Private hook panel did not close")
        case .trustAll:
            guard try core.hookTrustPanel(lines: await read(name)) == .needsReview else { throw AgentHookTrustError("Unexpected trust screen") }
            _ = try await tmux(["send-keys", "-t", target, "-l", "--", "t"])
        case let .press(key, screen):
            guard try await read(name) == screen, core.hookTrustAllows(key, lines: screen) else { throw AgentHookTrustError("Native hook selection changed") }
            _ = try await tmux(["send-keys", "-t", target, key.rawValue])
        }
    }

    func stop() async throws {
        _ = try await runner.run(tmuxPath, ["-S", root.appendingPathComponent("tmux.sock").path, "kill-server"], nil, 10)
    }
}
