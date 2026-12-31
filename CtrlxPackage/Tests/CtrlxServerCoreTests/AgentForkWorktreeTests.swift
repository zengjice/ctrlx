import ClaudeCodePluginCore
import CodexPluginCore
import CtrlxCore
import CtrlxLoopbackTestSupport
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore

private struct ForkGitFixture {
    let container: URL
    let root: URL
    var source: String {
        root.appendingPathComponent("src folder").path
    }

    static func make() async throws -> Self {
        let files = FileManager.default
        let container = files.temporaryDirectory.appendingPathComponent("cx-fork-\(UUID().uuidString.prefix(8))").resolvingSymlinksInPath()
        let root = container.appendingPathComponent("repo with space")
        try files.createDirectory(at: root.appendingPathComponent("src folder"), withIntermediateDirectories: true)
        let fixture = Self(container: container, root: root)
        _ = try await fixture.git(["init", "--initial-branch=main"])
        _ = try await fixture.git(["config", "user.name", "CtrlX Fork Test"])
        _ = try await fixture.git(["config", "user.email", "ctrlx-test@example.invalid"])
        _ = try await fixture.git(["config", "core.hooksPath", "/dev/null"])
        _ = try await fixture.git(["config", "core.excludesFile", "/dev/null"])
        _ = try await fixture.git(["config", "commit.gpgSign", "false"])
        try "committed".write(to: root.appendingPathComponent("src folder/file.txt"), atomically: true, encoding: .utf8)
        _ = try await fixture.git(["add", "."])
        _ = try await fixture.git(["commit", "-m", "fixture"])
        return fixture
    }

    func git(_ arguments: [String], at directory: String? = nil) async throws -> String {
        let result = try await ProcessRunner.liveValue.runOrThrow(executable: "/usr/bin/git", arguments: ["-C", directory ?? root.path] + arguments)
        return result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func cleanUp() throws {
        try FileManager.default.removeItem(at: container)
    }
}

@MainActor
struct AgentForkWorktreeTests {
    private func live<T>(_ operation: () async throws -> T) async throws -> T {
        try await withDependencies {
            $0[ProcessRunner.self] = .liveValue
            $0[RoomDirectoryClient.self] = .liveValue
            $0.continuousClock = ContinuousClock()
        } operation: { try await operation() }
    }

    @Test("A clean Git worktree starts at source HEAD, preserves subdirectory, and stays locally ignored")
    func cleanWorktree() async throws {
        try await live {
            let fixture = try await ForkGitFixture.make()
            defer { try? fixture.cleanUp() }
            let manager = AgentForkWorktreeManager()
            let plan = try await manager.inspect(fixture.source)
            #expect(plan.primaryRoot == fixture.root.path)
            #expect(plan.relativeDirectory == "src folder")
            #expect(!plan.hasUncommittedChanges)
            let cwd = try await manager.create(fixture.source, request: .init(name: "new-agent", expectedHead: plan.head))
            let path = plan.directory(name: "new-agent")
            #expect(cwd == path + "/src folder")
            #expect(try await fixture.git(["rev-parse", "HEAD"], at: cwd) == plan.head)
            #expect(try await fixture.git(["branch", "--show-current"], at: cwd) == "new-agent")
            #expect(try String(contentsOfFile: cwd + "/file.txt", encoding: .utf8) == "committed")
            #expect(try await fixture.git(["status", "--porcelain"]).isEmpty)
            // Retrying with a different request must not overwrite an existing checkout.
            await #expect(throws: AgentForkError.self) { try await manager.create(fixture.source, request: .init(name: "new-agent", expectedHead: plan.head)) }
            #expect(FileManager.default.fileExists(atPath: path))
        }
    }

    @Test("Start in Directory creates a fresh branch and prepares a fresh agent in its subdirectory")
    func directorySession() async throws {
        try await live {
            let fixture = try await ForkGitFixture.make()
            defer { try? fixture.cleanUp() }
            let manager = AgentForkWorktreeManager()
            let core = SessionLaunchTestCore(launch: .init(command: "custom-agent", args: ["--start"]))
            try await withDependencies {
                $0[AgentForkWorktreeClient.self] = .init(
                    inspect: { try await manager.inspect($0) },
                    create: { try await manager.create($0, request: $1) }
                )
            } operation: {
                let plan = try await RoomLaunchPreparation.inspectWorktree(path: fixture.source)
                let request = try plan.request(name: "fresh-session", allowUncommittedChanges: false)
                let prepared = try await RoomLaunchPreparation.prepare(path: fixture.source, pluginID: "custom-agent", requireAgentLaunch: true, core: core, worktree: request)
                let destination = plan.directory(name: "fresh-session") + "/src folder"
                #expect(prepared.workingDirectory == destination)
                #expect(try prepared.agentLaunch(shell: "/bin/zsh", tmuxExecutable: "/fixture/tmux")?.command == "custom-agent '--start'")
                #expect(await core.paths == [fixture.source, destination])
                #expect(try await fixture.git(["branch", "--show-current"], at: destination) == "fresh-session")
                #expect(try await fixture.git(["rev-parse", "HEAD"], at: destination) == plan.head)
                #expect(try await fixture.git(["branch", "--show-current"]) == "main")
                #expect(try await fixture.git(["status", "--porcelain"]).isEmpty)
                await #expect(throws: AgentForkError.self) {
                    try await RoomLaunchPreparation.prepare(path: fixture.source, pluginID: "custom-agent", requireAgentLaunch: true, core: core, worktree: request)
                }
                #expect(FileManager.default.fileExists(atPath: destination))
            }
        }
    }

    @Test("Negated ignore rules must reject checkout rather than stage a nested repository", arguments: ["!*/\n", "/.worktrees/\n!/.worktrees/\n"])
    func overriddenExclude(ignoreRules: String) async throws {
        try await live {
            let fixture = try await ForkGitFixture.make()
            defer { try? fixture.cleanUp() }
            let ignoreFile = fixture.root.appendingPathComponent(".gitignore")
            try ignoreRules.write(to: ignoreFile, atomically: true, encoding: .utf8)
            _ = try await fixture.git(["add", ".gitignore"])
            _ = try await fixture.git(["commit", "-m", "ignore rules"])
            let manager = AgentForkWorktreeManager()
            let plan = try await manager.inspect(fixture.source)
            #expect(!plan.hasUncommittedChanges)
            for _ in 0..<2 {
                do {
                    _ = try await manager.create(fixture.source, request: .init(name: "blocked", expectedHead: plan.head))
                    Issue.record("A worktree that is not ignored must not be created")
                } catch {
                    #expect(error.localizedDescription.contains("Git ignore rules override info/exclude"))
                    #expect(error.localizedDescription.contains(".gitignore"))
                }
            }
            #expect(!FileManager.default.fileExists(atPath: plan.directory(name: "blocked")))
            #expect(try await fixture.git(["branch", "--list", "blocked"]).isEmpty)
            #expect(try await fixture.git(["status", "--porcelain"]).isEmpty)
            #expect(try String(contentsOf: ignoreFile, encoding: .utf8) == ignoreRules)
            let excludePath = try await fixture.git(["rev-parse", "--path-format=absolute", "--git-path", "info/exclude"])
            let contents = try String(contentsOfFile: excludePath, encoding: .utf8)
            #expect(contents.components(separatedBy: "\n").filter { $0 == "/.worktrees/" }.count == 1)
            _ = try await fixture.git(["add", "."])
            #expect(try await fixture.git(["diff", "--cached", "--name-only"]).isEmpty)
        }
    }

    @Test("A tracked ignore rule can resolve an exclude conflict without being edited by Fork")
    func resolvedExcludeConflict() async throws {
        try await live {
            let fixture = try await ForkGitFixture.make()
            defer { try? fixture.cleanUp() }
            let ignoreRules = "!*/\n/.worktrees/\n"
            let ignoreFile = fixture.root.appendingPathComponent(".gitignore")
            try ignoreRules.write(to: ignoreFile, atomically: true, encoding: .utf8)
            _ = try await fixture.git(["add", ".gitignore"])
            _ = try await fixture.git(["commit", "-m", "ignore rules"])
            let manager = AgentForkWorktreeManager()
            let plan = try await manager.inspect(fixture.source)
            _ = try await manager.create(fixture.source, request: .init(name: "allowed", expectedHead: plan.head))
            #expect(try String(contentsOf: ignoreFile, encoding: .utf8) == ignoreRules)
            #expect(try await fixture.git(["status", "--porcelain"]).isEmpty)
            _ = try await fixture.git(["add", "."])
            #expect(try await fixture.git(["diff", "--cached", "--name-only"]).isEmpty)
        }
    }

    @Test("Dirty source requires acknowledgment and never copies modified/untracked files")
    func dirtyWorktree() async throws {
        try await live {
            let fixture = try await ForkGitFixture.make()
            defer { try? fixture.cleanUp() }
            try "dirty".write(toFile: fixture.source + "/file.txt", atomically: true, encoding: .utf8)
            try "untracked".write(to: fixture.root.appendingPathComponent("untracked.txt"), atomically: true, encoding: .utf8)
            let manager = AgentForkWorktreeManager()
            let plan = try await manager.inspect(fixture.source)
            #expect(plan.hasUncommittedChanges)
            await #expect(throws: AgentForkError.self) { try await manager.create(fixture.source, request: .init(name: "clean", expectedHead: plan.head)) }
            #expect(!FileManager.default.fileExists(atPath: plan.directory(name: "clean")))
            let cwd = try await manager.create(fixture.source, request: .init(name: "clean", expectedHead: plan.head, allowUncommittedChanges: true))
            #expect(try String(contentsOfFile: cwd + "/file.txt", encoding: .utf8) == "committed")
            #expect(try String(contentsOfFile: fixture.source + "/file.txt", encoding: .utf8) == "dirty")
            #expect(!FileManager.default.fileExists(atPath: plan.directory(name: "clean") + "/untracked.txt"))
        }
    }

    @Test("Forking a linked worktree uses its HEAD, but places the new checkout under the primary repository")
    func linkedWorktree() async throws {
        try await live {
            let fixture = try await ForkGitFixture.make()
            defer { try? fixture.cleanUp() }
            let linked = fixture.container.appendingPathComponent("linked")
            _ = try await fixture.git(["worktree", "add", "-b", "linked", linked.path, "HEAD"])
            try "linked".write(to: linked.appendingPathComponent("src folder/file.txt"), atomically: true, encoding: .utf8)
            _ = try await fixture.git(["commit", "-am", "linked change"], at: linked.path)
            let manager = AgentForkWorktreeManager()
            let source = linked.appendingPathComponent("src folder").path
            let plan = try await manager.inspect(source)
            #expect(plan.primaryRoot == fixture.root.path)
            #expect(try plan.head != (await fixture.git(["rev-parse", "HEAD"])))
            let cwd = try await manager.create(source, request: .init(name: "child", expectedHead: plan.head))
            #expect(cwd == fixture.root.path + "/.worktrees/child/src folder")
            #expect(try String(contentsOfFile: cwd + "/file.txt", encoding: .utf8) == "linked")
        }
    }

    @Test("Stale HEAD, an existing branch and path traversal are rejected before checkout")
    func invalidDestination() async throws {
        try await live {
            let fixture = try await ForkGitFixture.make()
            defer { try? fixture.cleanUp() }
            let manager = AgentForkWorktreeManager()
            let plan = try await manager.inspect(fixture.source)
            await #expect(throws: AgentForkError.self) { try await manager.create(fixture.source, request: .init(name: "../escape", expectedHead: plan.head)) }
            _ = try await fixture.git(["branch", "existing"])
            await #expect(throws: AgentForkError.self) { try await manager.create(fixture.source, request: .init(name: "existing", expectedHead: plan.head)) }
            _ = try await fixture.git(["commit", "--allow-empty", "-m", "new HEAD"])
            await #expect(throws: AgentForkError.self) { try await manager.create(fixture.source, request: .init(name: "stale", expectedHead: plan.head)) }
            #expect(!FileManager.default.fileExists(atPath: plan.directory(name: "stale")))
        }
    }

    @Test("Existing exact branch or directory names prompt renaming without overwriting anything", arguments: ["branch", "directory"])
    func nameConflicts(kind: String) async throws {
        try await live {
            let fixture = try await ForkGitFixture.make()
            defer { try? fixture.cleanUp() }
            let manager = AgentForkWorktreeManager()
            let plan = try await manager.inspect(fixture.source)
            let existingPath = plan.directory(name: "existing")
            if kind == "branch" {
                _ = try await fixture.git(["branch", "existing"])
            } else {
                try FileManager.default.createDirectory(atPath: existingPath, withIntermediateDirectories: true)
                try "keep me".write(toFile: existingPath + "/sentinel.txt", atomically: true, encoding: .utf8)
            }
            do {
                _ = try await manager.create(fixture.source, request: .init(name: "existing", expectedHead: plan.head, allowUncommittedChanges: true))
                Issue.record("An existing destination must not be reused")
            } catch {
                #expect(error.localizedDescription.contains(kind == "branch" ? "Branch already exists: existing" : "Worktree folder already exists:"))
                #expect(error.localizedDescription.contains("Choose a different name"))
            }
            #expect(try await fixture.git(["worktree", "list", "--porcelain"]).components(separatedBy: "worktree ").count == 2)
            if kind == "branch" {
                #expect(try await fixture.git(["rev-parse", "existing"]) == plan.head)
                #expect(!FileManager.default.fileExists(atPath: existingPath))
            } else {
                #expect(try String(contentsOfFile: existingPath + "/sentinel.txt", encoding: .utf8) == "keep me")
                #expect(try await fixture.git(["branch", "--list", "existing"]).isEmpty)
            }
            let newPath = try await manager.create(fixture.source, request: .init(name: "available", expectedHead: plan.head, allowUncommittedChanges: true))
            #expect(newPath == plan.directory(name: "available") + "/src folder")
            #expect(try await fixture.git(["branch", "--show-current"], at: newPath) == "available")
        }
    }

    @Test("An untracked source subdirectory absent from HEAD reports and retains the created worktree")
    func missingSubdirectory() async throws {
        try await live {
            let fixture = try await ForkGitFixture.make()
            defer { try? fixture.cleanUp() }
            let source = fixture.root.appendingPathComponent("untracked folder")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try "only here".write(to: source.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
            let manager = AgentForkWorktreeManager()
            let plan = try await manager.inspect(source.path)
            let path = plan.directory(name: "retained")
            do {
                _ = try await manager.create(source.path, request: .init(name: "retained", expectedHead: plan.head, allowUncommittedChanges: true))
                Issue.record("Missing cwd must fail rather than silently launch at the repository root")
            } catch { #expect(error.localizedDescription.contains(path)) }
            #expect(FileManager.default.fileExists(atPath: path))
            #expect(try await fixture.git(["branch", "--show-current"], at: path) == "retained")
        }
    }

    @MainActor
    @Test("Real Git/tmux Fork ignores custom shell defaults and never leaks config roots", arguments: ["codex", "claude-code", "claude-default"], [
        (worktree: false, overwriteRoot: false),
        (worktree: false, overwriteRoot: true),
        (worktree: true, overwriteRoot: false),
        (worktree: true, overwriteRoot: true),
    ])
    func nativeLaunchPlumbing(pluginID: String, mode: (worktree: Bool, overwriteRoot: Bool)) async throws {
        try await live {
            let fixture = try await ForkGitFixture.make()
            defer { try? fixture.cleanUp() }
            let socket = fixture.container.appendingPathComponent("tmux.sock").path
            let tmuxPath = try #require(TmuxBinaryLocator.liveValue.find())
            let runner = ProcessRunner.liveValue
            let shellConfiguration = """
            HISTFILE=/dev/null
            SAVEHIST=0
            \(mode.overwriteRoot ? "export CODEX_HOME='/wrong codex root'\nexport CLAUDE_CONFIG_DIR='/wrong claude root'" : "")
            PROMPT='FORK_READY> '
            """
            try shellConfiguration.write(to: fixture.container.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
            // An argv/cwd probe, not an Agent or model call. Exercise the native
            // builders and actual tmux/Git without touching real conversations.
            let executable = fixture.container.appendingPathComponent("agent probe")
            try """
            #!/bin/sh
            if [ "$1" = -p ]; then
                cat >/dev/null
                printf '%s\\n' '{"type":"control_response","response":{"subtype":"success","request_id":"ctrlx-fork-defaults","response":{"effective":{"model":"fixture-model"},"applied":{"model":"fixture-model"}}}}'
                exit 0
            fi
            prefix=FORK
            if [ "$1" = normal ]; then prefix=NORMAL; fi
            printf 'FORK_CWD[%s]\\n' "$PWD"
            printf 'FORK_ARG[%s]\\n' "$@"
            printf '%s_CONFIG[%s]\\n' "$prefix" "$(if [ "$FORK_TEST_AGENT" = codex ]; then printf '%s' "${CODEX_HOME-UNSET}"; else printf '%s' "${CLAUDE_CONFIG_DIR-UNSET}"; fi)"
            """.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            // Exercise a tcsh default-shell without sourcing user startup files.
            let defaultShell = fixture.container.appendingPathComponent("tcsh")
            try "#!/bin/sh\nexec /bin/tcsh -f \"$@\"\n".write(to: defaultShell, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: defaultShell.path)
            let core: any AgentSessionForking
            if pluginID == "codex" {
                let codex = CodexPluginCore()
                _ = try await codex.applySettings(JSONEncoder().encode(CodexSettings(commandPath: executable.path, autoRun: false, exportTelemetry: false)))
                core = codex
            } else {
                let claude = ClaudeCodePluginCore()
                _ = try await claude.applySettings(JSONEncoder().encode(ClaudeCodeSettings(commandPath: executable.path, autoRun: false)))
                core = claude
            }
            do {
                try await withDependencies {
                    $0[ProcessRunner.self].runWithExactEnvironment = { executable, arguments, _, timeout, limit, input in
                        try await runner.runWithExactEnvironment(executable, arguments, [
                            "HOME": fixture.container.path, "ZDOTDIR": fixture.container.path, "PATH": "/usr/bin:/bin",
                        ], timeout, limit, input)
                    }
                    $0[AgentForkHistoryClient.self].root = { _, _, _ in
                        pluginID == "claude-default"
                            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").resolvingSymlinksInPath().path
                            : fixture.container.path
                    }
                    $0[AgentForkWorktreeClient.self] = .liveValue
                } operation: {
                    let tmux = TmuxService(tmuxPath: tmuxPath, socketPath: socket)
                    tmux.zdotDirOverride = fixture.container.path
                    let original = try await tmux.createSession(baseName: "fork-test", width: 240, height: 24, workingDirectory: fixture.source)
                    // Only this isolated server is changed. A clean inherited
                    // environment exposes leaks that rc overrides would mask.
                    for variable in ["CODEX_HOME", "CLAUDE_CONFIG_DIR"] {
                        let reset = try await runner.run(tmuxPath, [
                            "-S", socket, "set-environment", "-gu", variable,
                            ";", "set-environment", "-u", "-t", original.sessionName, variable,
                        ], nil, nil)
                        #expect(reset.isSuccess)
                    }
                    let defaults = try await runner.run(tmuxPath, [
                        "-S", socket, "set-option", "-t", original.sessionName, "default-shell", defaultShell.path,
                        ";", "set-option", "-t", original.sessionName, "default-command", "exec /bin/tcsh -f",
                    ], nil, nil)
                    #expect(defaults.isSuccess)
                    let source = try #require(try AgentForkSource(pane: PaneState(
                        paneId: original.paneId, sessionName: original.sessionName, tmuxWindowId: "@0", currentPath: fixture.source,
                        agentSession: .init(paneId: original.paneId, pluginID: pluginID == "codex" ? "codex" : "claude-code"), claudeSessionID: UUID().uuidString,
                        workspaceIdentity: #require(tmux.panes.first { $0.paneId == original.paneId }?.workspaceIdentity)
                    )))
                    let service = AgentForkService(
                        source: { $0 == source.paneID ? source : nil }, core: { _ in core },
                        refresh: { _ = await tmux.refreshPanes() },
                        launch: { source, name, prepared, _, creationID, _ in
                            let agentLaunch = try tmux.agentLaunch(prepared)
                            return try await tmux.newWindow(
                                sessionName: source.sessionName,
                                workingDirectory: prepared.workingDirectory,
                                windowName: name,
                                runCommand: agentLaunch?.command,
                                extraEnvironment: ["FORK_TEST_AGENT=\(pluginID)"],
                                launchPayload: agentLaunch?.payload,
                                forceLoginShell: true,
                                expectedWorkspacePane: source.workspaceIdentity,
                                expectedSourcePaneID: source.paneID, creationID: creationID
                            )
                        }
                    )
                    let plan = try await service.prepare(source)
                    let worktree = try mode.worktree ? ForkAgentSession.Worktree(name: "probe", expectedHead: #require(plan.worktree).head) : nil
                    let name = mode.worktree ? "probe" : "我的 Fork probe"
                    let request = ForkAgentSession(source: source, windowName: name, worktree: worktree)
                    let creationID = UUID()
                    let paneID = try await service.fork(request, creationID: creationID)
                    #expect(try await service.fork(request, creationID: creationID) == paneID)
                    let token = try await tmux.runTmuxCommand(["show-option", "-pv", "-t", paneID, "@ctrlx-creation-id"])
                    #expect(token.isSuccess && token.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) == creationID.uuidString)
                    let sourceToken = try await tmux.runTmuxCommand(["show-option", "-pqv", "-t", source.paneID, "@ctrlx-creation-id"])
                    #expect(sourceToken.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    let expectedDirectory = mode.worktree ? fixture.root.path + "/.worktrees/probe/src folder" : fixture.source
                    var screen = ""
                    for _ in 0..<30 {
                        screen = try await tmux.capturePaneText(paneID)
                        if screen.contains("FORK_CONFIG[") {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    #expect(screen.contains("FORK_CWD[\(expectedDirectory)]"))
                    #expect(screen.contains("FORK_ARG[\(source.sessionID)]"))
                    let expectedConfig = pluginID == "claude-default" ? "UNSET" : fixture.container.path
                    #expect(screen.contains("FORK_CONFIG[\(expectedConfig)]"))
                    let windowName = try await runner.runOrThrow(executable: tmuxPath, arguments: [
                        "-S", socket, "display-message", "-p", "-t", paneID, "#{window_name}",
                    ])
                    #expect(windowName.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) == name)
                    if pluginID == "codex" {
                        #expect(screen.contains("FORK_ARG[fork]"))
                        #expect(screen.contains("FORK_ARG[-C]"))
                    } else {
                        #expect(screen.contains("FORK_ARG[--resume]"))
                        #expect(screen.contains("FORK_ARG[--fork-session]"))
                    }
                    let nextLaunch = """
                    \(executable.path.posixSingleQuoted) normal; printf 'PARENT_CODEX[%s]PARENT_CLAUDE[%s]\\n' "${CODEX_HOME-UNSET}" "${CLAUDE_CONFIG_DIR-UNSET}"
                    """
                    let normalCodexRoot = mode.overwriteRoot ? "/wrong codex root" : "UNSET"
                    let normalClaudeRoot = mode.overwriteRoot ? "/wrong claude root" : "UNSET"
                    let expectedParent = "PARENT_CODEX[\(normalCodexRoot)]PARENT_CLAUDE[\(normalClaudeRoot)]"
                    let sent = try await runner.run(tmuxPath, ["-S", socket, "send-keys", "-t", paneID, nextLaunch, "Enter"], nil, nil)
                    #expect(sent.isSuccess)
                    for _ in 0..<30 {
                        screen = try await tmux.capturePaneText(paneID)
                        if screen.contains("NORMAL_CONFIG["), screen.contains(expectedParent) {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    #expect(screen.contains("NORMAL_CONFIG[\(pluginID == "codex" ? normalCodexRoot : normalClaudeRoot)]"))
                    #expect(screen.contains(expectedParent))
                    let panes = await tmux.refreshPanes()
                    #expect(panes.count == 2)
                    #expect(panes.contains { $0.paneId == original.paneId })
                    let originalScreen = try await tmux.capturePaneText(original.paneId)
                    #expect(!originalScreen.contains("FORK_CWD["))
                    // Ordinary Terminal must still honor the session's tcsh
                    // default; forcing the Host shell is specific to Fork.
                    let ordinaryPane = try await tmux.newWindow(sessionName: original.sessionName, windowName: "ordinary terminal")
                    var ordinaryCommand = ""
                    for _ in 0..<30 {
                        let result = try await runner.run(tmuxPath, ["-S", socket, "display-message", "-p", "-t", ordinaryPane, "#{pane_current_command}"], nil, nil)
                        ordinaryCommand = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                        if ordinaryCommand == "tcsh" {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    #expect(ordinaryCommand == "tcsh")
                    // Closing the fork tab must not delete the checkout.
                    if mode.worktree {
                        let windowID = try #require(tmux.windows.first(where: { $0.panes.contains { $0.paneId == paneID } })?.stableId)
                        try await tmux.killWindow(windowID)
                        #expect(FileManager.default.fileExists(atPath: expectedDirectory))
                    }
                }
            } catch {
                await core.shutdown()
                _ = try? await runner.run(tmuxPath, ["-S", socket, "kill-server"], nil, nil)
                throw error
            }
            await core.shutdown()
            let cleanup = try await runner.run(tmuxPath, ["-S", socket, "kill-server"], nil, nil)
            #expect(cleanup.isSuccess)
        }
    }

    @Test("R06: Read-only Git probes cancel promptly when source preflight or parallel ref validation fails")
    func readOnlyGitProbesCancelPromptlyOnPreflightOrParallelCheckFailure() async throws {
        let fixture = try await ForkGitFixture.make()
        defer { try? fixture.cleanUp() }

        // 1. Source preflight fails immediately while `worktrees.inspect` blocks in a slow `git status`.
        let gitStatusCancelled = LockIsolated(false)
        let recordedCancellableArgs = LockIsolated<[[String]]>([])
        let enteredStatus = AsyncStream<Void>.makeStream()
        let manager = AgentForkWorktreeManager()
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%61",
            sessionName: "r06",
            tmuxWindowId: "@6",
            currentPath: fixture.source,
            agentSession: .init(paneId: "%61", pluginID: "codex"),
            claudeSessionID: UUID().uuidString
        )))

        let preflightStart = ContinuousClock.now
        await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[LoginShellPath.self] = LoginShellPath(resolve: { "/usr/bin:/bin" })
            $0[ProcessRunner.self] = ProcessRunner(
                run: { executable, arguments, env, timeout in
                    try await ProcessRunner.liveValue.run(executable, arguments, env, timeout)
                }
            )
            $0[ProcessRunner.self].runCancellable = { executable, arguments, env, timeout in
                recordedCancellableArgs.withValue { $0.append(arguments) }
                if arguments.contains("status") {
                    enteredStatus.continuation.yield(())
                    enteredStatus.continuation.finish()
                    do {
                        try await Task.sleep(for: .seconds(15))
                    } catch is CancellationError {
                        gitStatusCancelled.setValue(true)
                        throw CancellationError()
                    }
                }
                return try await ProcessRunner.liveValue.runCancellable(executable, arguments, env, timeout)
            }
            $0[AgentForkWorktreeClient.self].inspect = { dir in
                try await manager.inspect(dir)
            }
        } operation: {
            let service = AgentForkService(
                source: { _ in source },
                core: { _ in CodexPluginCore(distribution: .codex) },
                refresh: { },
                sourceContext: { _ in
                    // Wait until `worktrees.inspect` has actually entered `git status`, then fail fast.
                    for await _ in enteredStatus.stream {
                        break
                    }
                    throw AgentForkError("The source conversation history is unavailable.")
                },
                launch: { _, _, _, _, _, _ in "%99" }
            )
            await #expect(throws: AgentForkError.self) {
                _ = try await service.prepare(source)
            }
        }
        #expect(ContinuousClock.now - preflightStart < .seconds(2))
        #expect(gitStatusCancelled.value)
        #expect(!recordedCancellableArgs.value.isEmpty)
        let firstPhaseAllNoOptionalLocks = recordedCancellableArgs.value.allSatisfy { $0.first == "--no-optional-locks" }
        #expect(firstPhaseAllNoOptionalLocks)

        // 2. Parallel `check-ref-format` fails while sibling `show-ref` / `check-ignore` blocks.
        let siblingCancelled = LockIsolated(false)
        let enteredCheckIgnore = AsyncStream<Void>.makeStream()
        let plan = try await live { try await manager.inspect(fixture.source) }
        let createStart = ContinuousClock.now
        await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[LoginShellPath.self] = LoginShellPath(resolve: { "/usr/bin:/bin" })
            $0[ProcessRunner.self] = ProcessRunner(
                run: { executable, arguments, env, timeout in
                    try await ProcessRunner.liveValue.run(executable, arguments, env, timeout)
                }
            )
            $0[ProcessRunner.self].runCancellable = { executable, arguments, env, timeout in
                recordedCancellableArgs.withValue { $0.append(arguments) }
                if arguments.contains("check-ref-format") {
                    for await _ in enteredCheckIgnore.stream {
                        break
                    }
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("invalid branch".utf8))
                }
                if arguments.contains("check-ignore") {
                    enteredCheckIgnore.continuation.yield(())
                    enteredCheckIgnore.continuation.finish()
                    do {
                        try await Task.sleep(for: .seconds(15))
                    } catch is CancellationError {
                        siblingCancelled.setValue(true)
                        throw CancellationError()
                    }
                }
                return try await ProcessRunner.liveValue.runCancellable(executable, arguments, env, timeout)
            }
        } operation: {
            await #expect(throws: Error.self) {
                _ = try await manager.create(fixture.source, request: .init(name: "bad-ref", expectedHead: plan.head))
            }
        }
        #expect(ContinuousClock.now - createStart < .seconds(2))
        #expect(siblingCancelled.value)
        let allProbesNoOptionalLocks = recordedCancellableArgs.value.allSatisfy { $0.first == "--no-optional-locks" }
        #expect(allProbesNoOptionalLocks)

        // 3. R06 (Round 2): Cancelling real `git --no-optional-locks status` mid-flight while index
        //    entries have stale mtimes never leaves `.git/index.lock` behind and keeps subsequent
        //    Git writes (`add`, `commit`, `worktree add`) working; dirty detection remains preserved.
        try await live {
            let filesDir = fixture.root.appendingPathComponent("bulk", isDirectory: true)
            try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
            for idx in 0..<250 {
                try "tracked-\(idx)\n".write(
                    to: filesDir.appendingPathComponent("f-\(idx).txt"),
                    atomically: true,
                    encoding: .utf8
                )
            }
            _ = try await fixture.git(["add", "bulk"])
            _ = try await fixture.git(["commit", "-m", "Add bulk tracked files"])
            // Rewrite mtimes so default `git status` would attempt an index stat-cache refresh.
            let futureDate = Date().addingTimeInterval(120)
            for idx in 0..<250 {
                try FileManager.default.setAttributes(
                    [.modificationDate: futureDate],
                    ofItemAtPath: filesDir.appendingPathComponent("f-\(idx).txt").path
                )
            }

            let sawStatusWithNoOptionalLocks = LockIsolated(false)
            let realStatusStarted = AsyncStream<Void>.makeStream()
            await withDependencies {
                $0.continuousClock = ContinuousClock()
                $0[LoginShellPath.self] = LoginShellPath(resolve: { "/usr/bin:/bin" })
                $0[ProcessRunner.self] = ProcessRunner.liveValue
                $0[ProcessRunner.self].runCancellable = { executable, arguments, env, timeout in
                    if arguments.contains("status") {
                        #expect(arguments.first == "--no-optional-locks")
                        sawStatusWithNoOptionalLocks.setValue(true)
                        realStatusStarted.continuation.yield(())
                        realStatusStarted.continuation.finish()
                    }
                    return try await ProcessRunner.liveValue.runCancellable(executable, arguments, env, timeout)
                }
            } operation: {
                let inspectTask = Task { try await manager.inspect(fixture.source) }
                for await _ in realStatusStarted.stream {
                    break
                }
                inspectTask.cancel()
                _ = try? await inspectTask.value
            }
            #expect(sawStatusWithNoOptionalLocks.value)

            // Repeated rapid cancellation of real `inspect()` against stale-mtime index entries.
            for _ in 0..<5 {
                let task = Task { try await manager.inspect(fixture.source) }
                try await Task.sleep(for: .milliseconds(3))
                task.cancel()
                _ = try? await task.value
            }

            let indexLockPath = fixture.root.appendingPathComponent(".git/index.lock").path
            #expect(!FileManager.default.fileExists(atPath: indexLockPath))

            // Preserved dirty detection under `--no-optional-locks` + working subsequent Git writes.
            let dirtyFile = fixture.root.appendingPathComponent("dirty-after-cancel.txt")
            try "after-cancel\n".write(to: dirtyFile, atomically: true, encoding: .utf8)
            let dirtyPlan = try await manager.inspect(fixture.source)
            #expect(dirtyPlan.hasUncommittedChanges)

            _ = try await fixture.git(["add", "dirty-after-cancel.txt"])
            _ = try await fixture.git(["commit", "-m", "Commit succeeds without stale index.lock"])
            let cleanPlan = try await manager.inspect(fixture.source)
            #expect(!cleanPlan.hasUncommittedChanges)

            let createdPath = try await manager.create(
                fixture.source,
                request: .init(name: "r06-after-cancel", expectedHead: cleanPlan.head)
            )
            #expect(FileManager.default.fileExists(atPath: createdPath))
        }
    }

    @Test("Worktree create runs git status at most once when /.worktrees/ is already ignored while still rejecting dirty repos and stale HEAD")
    func worktreeCreateDeduplicatesGitStatusWhenAlreadyIgnored() async throws {
        try await live {
            let fixture = try await ForkGitFixture.make()
            defer { try? fixture.cleanUp() }
            try "/.worktrees/\n".write(to: fixture.root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
            _ = try await fixture.git(["add", ".gitignore"])
            _ = try await fixture.git(["commit", "-m", "ignore worktrees"])

            let manager = AgentForkWorktreeManager()
            let plan = try await manager.inspect(fixture.source)
            let statusCalls = LockIsolated(0)
            let worktreeAddCalls = LockIsolated(0)
            let injectDirtyDuringCheckIgnore = LockIsolated(false)
            let midFlightDirtyFile = fixture.root.appendingPathComponent("mid-flight-dirty.txt")

            try await withDependencies {
                $0.continuousClock = ContinuousClock()
                $0[RoomDirectoryClient.self] = .liveValue
                $0[ProcessRunner.self] = ProcessRunner.liveValue
                $0[ProcessRunner.self].run = { executable, arguments, env, timeout in
                    if arguments.contains("worktree") && arguments.contains("add") {
                        worktreeAddCalls.withValue { $0 += 1 }
                    }
                    return try await ProcessRunner.liveValue.run(executable, arguments, env, timeout)
                }
                $0[ProcessRunner.self].runCancellable = { executable, arguments, env, timeout in
                    if arguments.contains("status") {
                        statusCalls.withValue { $0 += 1 }
                    }
                    if arguments.contains("check-ignore"), injectDirtyDuringCheckIgnore.value {
                        // R08: Dirty the repo while `check-ignore` is in-flight (before post-probe reverify).
                        try "dirty-during-probe".write(to: midFlightDirtyFile, atomically: true, encoding: .utf8)
                    }
                    return try await ProcessRunner.liveValue.runCancellable(executable, arguments, env, timeout)
                }
            } operation: {
                // 1. R08: A file dirtied while `check-ignore` runs MUST be caught before creating `.worktrees`
                //    or invoking `git worktree add`, while still running `git status` at most once.
                injectDirtyDuringCheckIgnore.setValue(true)
                await #expect(throws: AgentForkError.self) {
                    _ = try await manager.create(
                        fixture.source,
                        request: .init(name: "r08-midflight-dirty", expectedHead: plan.head)
                    )
                }
                #expect(worktreeAddCalls.value == 0)
                #expect(statusCalls.value == 1)
                #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(".worktrees").path))

                // Clean up mid-flight dirty file and reset counters for the clean single-status preserved path.
                try? FileManager.default.removeItem(at: midFlightDirtyFile)
                injectDirtyDuringCheckIgnore.setValue(false)
                statusCalls.setValue(0)
                worktreeAddCalls.setValue(0)

                // 2. Preserved clean `alreadyIgnored` path runs `git status` once and creates the worktree.
                let cwd = try await manager.create(
                    fixture.source,
                    request: .init(name: "single-status", expectedHead: plan.head)
                )
                #expect(FileManager.default.fileExists(atPath: cwd))
                #expect(statusCalls.value == 1)
                #expect(worktreeAddCalls.value == 1)

                // 3. Pre-existing dirty working tree is still rejected before creating the worktree.
                try "uncommitted".write(to: fixture.root.appendingPathComponent("dirty.txt"), atomically: true, encoding: .utf8)
                await #expect(throws: AgentForkError.self) {
                    _ = try await manager.create(
                        fixture.source,
                        request: .init(name: "blocked-dirty", expectedHead: plan.head)
                    )
                }
                #expect(!FileManager.default.fileExists(atPath: plan.directory(name: "blocked-dirty")))
            }
        }
    }
}
