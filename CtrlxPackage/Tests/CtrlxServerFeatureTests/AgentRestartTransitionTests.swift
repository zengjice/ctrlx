import CodexPluginCore
import ConcurrencyExtras
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct AgentRestartTransitionTests {
    enum Change: CaseIterable, Sendable {
        case shell
        case process
        case workspace
        case input
        case cancelled
        case ambiguous
        case missingReceipt
        case wrongSetting
    }

    @Test(arguments: Change.allCases)
    func betweenInspectionAndRespawn(_ change: Change) async throws {
        try await verify(change)
    }

    @Test
    func removedTTYOnlyCountsAsIdleAfterPaneDeath() throws {
        let live = try AgentRestartTerminal.Snapshot(output: "101\u{1f}/dev/ttys999\u{1f}0\u{1f}zsh")
        let dead = try AgentRestartTerminal.Snapshot(output: "101\u{1f}/dev/ttys999\u{1f}1\u{1f}zsh")
        let missing = ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("ps: /dev/ttys999: No such file or directory\n".utf8))
        #expect(try !AgentRestartTerminal.isFree(live, occupants: missing))
        #expect(try AgentRestartTerminal.isFree(dead, occupants: missing))
        let truncated = ProcessResult(exitCode: 0, stdout: Data(), stderr: Data(), outputTruncated: true)
        #expect(throws: AgentRestartError.self) { try AgentRestartTerminal.isFree(dead, occupants: truncated) }
    }

    @Test(arguments: ["failed", "inherited"], [false, true])
    func exitDuringPreparationKeepsOriginalExitSetting(setting: String, automatic: Bool) async throws {
        let terminal = try Terminal()
        defer { try? FileManager.default.removeItem(at: terminal.root) }
        let tmux = terminal.tmux
        let signals = LockIsolated(0)
        let launches = LockIsolated(0)
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[AgentSessionIdentityClient.self].runtimeID = { AgentSessionIdentityClient.processRuntimeID($0) }
            $0[AgentRestartProcessClient.self].terminate = { _, _ in
                signals.withValue { $0 += 1 }
                throw AgentRestartError("Unexpected signal")
            }
            $0[ProcessRunner.self].run = terminal.run
            $0[ProcessRunner.self].runWithExactEnvironment = terminal.runner.runWithExactEnvironment
            $0[ProcessRunner.self].runWithInput = { _, _, _, _, _ in
                launches.withValue { $0 += 1 }
                throw AgentRestartError("Unexpected Resume")
            }
        } operation: {
            let command = "while ! test -f exit; do /bin/sleep 0.02; done; exit 7"
            _ = try await tmux(["new-session", "-d", "-s", "fixture", "-c", terminal.root.path, "/bin/sh", "-c", command])
            do {
                let inherited = setting == "inherited"
                _ = try await tmux(["set-option", inherited ? "-w" : "-p", "-t", "%0", "remain-on-exit", inherited ? "on" : "failed"])
                let pid = try await tmux(["display-message", "-p", "-t", "%0", "#{pane_pid}"])
                let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
                let gate = AgentWorkflowInputGate()
                let (service, proof) = try await terminal.service(gate: gate, pid: pid, runtime: runtime)
                let localSetting = ["show-options", "-p", "-q", "-t", "%0", "remain-on-exit"]
                let original = try await tmux(localSetting)
                try #require(original == (inherited ? "" : "remain-on-exit failed"))
                let resume = AgentForkLaunch(command: .init(command: "/bin/cat"))
                let launch = AgentRestartLaunch(resume: resume) { _ in
                    try Data().write(to: terminal.root.appendingPathComponent("exit"))
                    for _ in 0..<150 {
                        if try await tmux(["display-message", "-p", "-t", "%0", "#{pane_dead}"]) == "1", AgentSessionIdentityClient.processRuntimeID(pid) == nil {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    try #require(try await tmux(["display-message", "-p", "-t", "%0", "#{pane_dead}"]) == "1")
                    try #require(AgentSessionIdentityClient.processRuntimeID(pid) == nil)
                }
                let claim = automatic ? gate.claim(paneID: "%0") : nil
                await #expect(throws: AgentRestartError.self) {
                    try await service.restartAgent(proof, command: launch, inputClaim: claim) {
                        guard AgentSessionIdentityClient.processRuntimeID(pid) == runtime else {
                            throw AgentRestartError("The Agent exited before SIGTERM")
                        }
                    }
                }
                #expect(signals.value == 0 && launches.value == 0)
                #expect(try await tmux(localSetting) == original)
                if inherited {
                    _ = try await tmux(["set-option", "-w", "-t", "%0", "remain-on-exit", "off"])
                    #expect(try await tmux(["display-message", "-p", "-t", "%0", "#{remain-on-exit}"]) == "off")
                }
            } catch {
                _ = try? await tmux(["kill-server"])
                throw error
            }
            _ = try await tmux(["kill-server"])
        }
    }

    /// Pass an absolute native Codex binary path. No account or model request is used.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CTRLX_RESTART_CODEX"] != nil))
    func nativeCodexExitDuringShellTransition() async throws {
        let codex = try #require(ProcessInfo.processInfo.environment["CTRLX_RESTART_CODEX"])
        try await verify(.shell, codex: codex)
    }

    private struct Terminal: Sendable {
        let root = URL(fileURLWithPath: "/tmp/cx-restart-\(UUID())")
        let runner = ProcessRunner.liveValue
        let binary: String
        var socket: String {
            root.appendingPathComponent("tmux.sock").path
        }

        var env: [String: String] {
            ["HOME": root.path, "ZDOTDIR": root.path, "TMUX": "", "TMUX_PANE": "", "HISTFILE": "/dev/null"]
        }

        init() throws {
            self.binary = try #require(ProcessInfo.processInfo.environment["CTRLX_RESTART_TMUX"] ?? TmuxBinaryLocator.liveValue.find())
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }

        func tmux(_ args: [String]) async throws -> String {
            try await withDependencies { $0.continuousClock = ContinuousClock() } operation: {
                let result = try await runner.run(executable: binary, arguments: ["-S", socket, "-f", "/dev/null"] + args, environment: env, timeout: 5)
                try #require(result.isSuccess)
                return result.stdoutString.trimmingCharacters(in: .newlines)
            }
        }

        func run(_ path: String, _ args: [String], _ given: [String: String]?, _ timeout: TimeInterval?) async throws -> ProcessResult {
            try await runner.run(executable: path, arguments: args, environment: (given ?? [:]).merging(env) { _, isolated in isolated }, timeout: timeout)
        }

        @MainActor
        func service(gate: AgentWorkflowInputGate, pid: String, runtime: String) async throws -> (TmuxService, AgentSessionIdentity) {
            let service = TmuxService(tmuxPath: binary, socketPath: socket)
            service.zdotDirOverride = root.path
            service.workflowInputGate = gate
            let info = try #require(await service.refreshPanes().first)
            let workspace = try #require(info.workspaceIdentity)
            let pane = PaneState(paneId: info.paneId, sessionName: info.sessionName, tmuxWindowId: info.tmuxWindowId, currentPath: info.currentPath, agentSession: .init(paneId: info.paneId, pluginID: "codex", processRuntimeID: runtime), claudeSessionID: UUID().uuidString, workspaceIdentity: workspace)
            return try (service, AgentSessionIdentity(source: #require(AgentForkSource(pane: pane)), processID: pid, runtimeID: runtime))
        }
    }

    enum Interruption: CaseIterable {
        case keys
        case control
        case paste
        case direct
        case cancelDirect
    }

    @Test(arguments: Interruption.allCases, [false, true])
    func inputDuringExit(_ interruption: Interruption, automatic: Bool) async throws {
        let direct = interruption == .direct || interruption == .cancelDirect
        let terminal = try Terminal()
        let root = terminal.root
        defer { try? FileManager.default.removeItem(at: root) }
        let tmux = terminal.tmux
        let pidFile = root.appendingPathComponent("old.pid")
        let program = """
        import os, signal, sys, time
        def finish(*args):
            time.sleep(0.65)
            sys.exit(0)
        signal.signal(signal.SIGTERM, finish)
        with open('old.pid', 'w') as out: out.write(str(os.getpid()))
        signal.pause()
        """
        let agent = ["/usr/bin/python3", "-I", "-c", program]
        let command = direct ? agent : ["/bin/sh", "-c", agent.map(\.posixSingleQuoted).joined(separator: " ") + "; exec /bin/zsh -f"]
        let signals = LockIsolated(0)
        let launches = LockIsolated(0)
        let gate = AgentWorkflowInputGate()
        let manager = TmuxControlClientManager(tmuxPath: terminal.binary, socketPath: terminal.socket)
        manager.workflowInputGate = gate
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[AgentSessionIdentityClient.self].runtimeID = { AgentSessionIdentityClient.processRuntimeID($0) }
            $0[AgentRestartProcessClient.self].terminate = { pid, runtime in
                try AgentRestartProcessClient.liveValue.terminate(pid, runtime)
                signals.withValue { $0 += 1 }
            }
            $0[ProcessRunner.self].run = terminal.run
            $0[ProcessRunner.self].runWithInput = { _, _, _, _, _ in
                launches.withValue { $0 += 1 }
                throw AgentRestartError("Unexpected Resume")
            }
        } operation: {
            _ = try await tmux(["new-session", "-d", "-s", "fixture", "-c", root.path] + command)
            do {
                if automatic {
                    _ = try await tmux(["set-option", "-p", "-t", "%0", "remain-on-exit", "off"])
                }
                for _ in 0..<200 where !FileManager.default.fileExists(atPath: pidFile.path) {
                    try await Task.sleep(for: .milliseconds(10))
                }
                let pid = try String(contentsOf: pidFile, encoding: .utf8)
                let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
                let (service, proof) = try await terminal.service(gate: gate, pid: pid, runtime: runtime)
                let workspace = try #require(proof.source.workspaceIdentity)
                let rootPID = try await tmux(["display-message", "-p", "-t", "%0", "#{pane_pid}"])
                try #require((rootPID == pid) == direct)
                if interruption == .control {
                    try await manager.registerPaneDimensions(paneId: "%0", sessionName: "fixture", dimensions: (100, 30))
                }
                let claim = automatic ? gate.claim(paneID: "%0") : nil
                let resume = AgentForkLaunch(command: .init(command: "/bin/cat"))
                let task = Task { try await service.restartAgent(proof, command: .init(resume: resume), inputClaim: claim) { } }
                defer { task.cancel() }
                for _ in 0..<300 where signals.value == 0 {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(signals.value == 1 && AgentSessionIdentityClient.processRuntimeID(pid) == runtime)
                if interruption == .cancelDirect {
                    task.cancel()
                    await #expect(throws: CancellationError.self) { try await task.value }
                } else {
                    let text = "echo stale-$((123+456))"
                    await #expect(throws: AgentRestartError.self) {
                        if interruption == .control {
                            _ = try await manager.sendRawBytesIfConnected(paneId: "%0", sessionName: "fixture", data: Data((text + "\r").utf8), expectedWorkspacePane: workspace)
                        } else if interruption == .paste {
                            try await service.loadAndPasteBuffer(target: "%0", content: text + "\r", bufferName: "stale", expectedWorkspacePane: workspace)
                        } else {
                            try await service.sendKeystrokes("%0", keys: [.text(text), .enter], expectedWorkspacePane: workspace)
                        }
                    }
                    let error = await #expect(throws: AgentRestartError.self) { try await task.value }
                    #expect(error?.message.contains("input changed") == true)
                }
                #expect(signals.value == 1 && launches.value == 0)
                let status = ["display-message", "-p", "-t", "%0", "#{pane_pid}/#{pane_dead}/#{pane_current_command}"]
                let deadPrefixes = ["\(pid)/1/", "/1/"]
                for _ in 0..<100 {
                    let value = try await tmux(status)
                    if direct ? deadPrefixes.contains(where: value.hasPrefix) : value == "\(rootPID)/0/zsh" {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let setting = try await tmux(["show-options", "-p", "-q", "-t", "%0", "remain-on-exit"])
                if direct {
                    let value = try await tmux(status)
                    #expect(deadPrefixes.contains(where: value.hasPrefix))
                    #expect(setting == "remain-on-exit on")
                } else {
                    #expect(try await tmux(status) == "\(rootPID)/0/zsh")
                    #expect(setting == (automatic ? "remain-on-exit off" : ""))
                    try await service.sendKeystrokes("%0", keys: [.text("echo fresh-$((123+456))"), .enter], expectedWorkspacePane: workspace)
                    let capture = ["capture-pane", "-p", "-t", "%0"]
                    for _ in 0..<50 {
                        if try await tmux(capture).contains("fresh-579") {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    let screen = try await tmux(capture)
                    #expect(screen.contains("fresh-579"))
                    #expect(!screen.contains("stale-"))
                }
            } catch {
                await manager.disconnectAll()
                _ = try? await tmux(["kill-server"])
                throw error
            }
            await manager.disconnectAll()
            _ = try await tmux(["kill-server"])
        }
    }

    private func verify(_ change: Change, codex: String? = nil) async throws {
        let terminal = try Terminal()
        let root = terminal.root
        defer { try? FileManager.default.removeItem(at: root) }
        let tmux = terminal.tmux
        let gate = AgentWorkflowInputGate()
        let rejection = AgentRestartTerminal.rejection
        let success = AgentRestartTerminal.success
        let signals = LockIsolated(0)
        let submissions = LockIsolated(0)
        let samples = LockIsolated(0)
        let editing = LockIsolated<Task<Void, Error>?>(nil)
        let marker = root.appendingPathComponent("resumed")
        let source = try sourceCommand(root: root, codex: codex, binary: terminal.binary)
        _ = try await tmux(["new-session", "-d", "-s", "fixture", "-x", "175", "-y", "59", "-c", root.path, "/bin/cat"])
        do {
            if change == .cancelled {
                _ = try await tmux(["set-option", "-p", "-t", "%0", "remain-on-exit", "off"])
            }
            _ = try await tmux(["set-option", "-p", "-t", "%0", RoomLaunchPreparation.launchPayloadOption, #require(source.payload)])
            // Hold the wrapper at a shell builtin until the Host has sampled
            // the idle shell. Only this fixture's private tmux receives input.
            let process = AgentRestartTerminal.process(loginShell: nil, invocation: source.command + "; read -r trigger", prefix: "umask 0022", shellCommand: "exec /bin/zsh -f")
            _ = try await tmux(["respawn-pane", "-k", "-t", "%0", "-c", root.path] + process)
            let pidFile = root.appendingPathComponent("old.pid")
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidFile.path) {
                try await Task.sleep(for: .milliseconds(20))
            }
            let pid = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .newlines)
            let endpoint = "/tmp/ctrlx-native-chat-\(getuid())/\(pid).json"
            if codex != nil {
                for _ in 0..<80 {
                    if try await tmux(["capture-pane", "-p", "-t", "%0"]).contains("Ask Codex to do anything") {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                try #require(try await tmux(["capture-pane", "-p", "-t", "%0"]).contains("Ask Codex to do anything"))
                try #require(FileManager.default.fileExists(atPath: endpoint))
            }
            let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
            let tty = try await tmux(["display-message", "-p", "-t", "%0", "#{pane_tty}"])
            let processes = try await terminal.runner.run(executable: "/bin/ps", arguments: ["-t", tty, "-o", "pid=,comm="], environment: terminal.env, timeout: nil)
            try #require(processes.stdoutString.split(separator: "\n").contains { line in
                let fields = line.split(whereSeparator: \.isWhitespace)
                return fields.first.map(String.init) == pid && fields.last?.hasSuffix(codex == nil ? "/sleep" : "/codex") == true
            })
            try await withDependencies {
                $0.continuousClock = ContinuousClock()
                $0[AgentRestartProcessClient.self].terminate = { id, token in
                    signals.withValue { $0 += 1 }
                    try AgentRestartProcessClient.liveValue.terminate(id, token)
                }
                $0[AgentSessionIdentityClient.self].runtimeID = { AgentSessionIdentityClient.processRuntimeID($0) }
                $0[ProcessRunner.self].run = { path, args, given, timeout in
                    if path == "/bin/ps", args.contains("pid=") {
                        samples.withValue { $0 += 1 }
                    }
                    return try await terminal.run(path, args, given, timeout)
                }
                $0[ProcessRunner.self].runWithInput = { path, args, given, timeout, input in
                    try #require(args == ["-S", terminal.socket, "source-file", "-"])
                    let first = submissions.withValue {
                        $0 += 1
                        return $0 == 1
                    }
                    #expect(samples.value >= 2)
                    samples.setValue(0)
                    if first {
                        switch change {
                        case .shell,
                             .input:
                            _ = try await tmux(["send-keys", "-t", "%0", "C-j"])
                            for _ in 0..<50 {
                                if try await tmux(["display-message", "-p", "-t", "%0", "#{pane_current_command}"]) == "zsh" {
                                    break
                                }
                                try await Task.sleep(for: .milliseconds(10))
                            }
                        case .process:
                            _ = try await tmux(["respawn-pane", "-k", "-t", "%0", "/bin/zsh", "-f"])
                        case .workspace:
                            _ = try await tmux(["set-option", "-p", "-t", "%0", WorkspaceTmuxRecovery.paneKey, UUID().uuidString])
                        case .cancelled:
                            withUnsafeCurrentTask { $0?.cancel() }
                            throw CancellationError()
                        case .ambiguous:
                            return ProcessResult(exitCode: 0, stdout: Data(rejection.utf8), stderr: Data("error".utf8))
                        case .missingReceipt,
                             .wrongSetting:
                            break
                        }
                    }
                    let result = try await terminal.runner.runWithInput(executable: path, arguments: args, environment: given, timeout: timeout, input: input)
                    if first, change == .shell || change == .input {
                        try #require(result.stdoutString.trimmingCharacters(in: .newlines) == rejection)
                        if change == .input {
                            let claim = gate.claim(paneID: "%0")
                            editing.setValue(Task { try await gate.human(paneID: "%0") { } })
                            while (try? gate.validate(claim)) != nil {
                                await Task.yield()
                            }
                        }
                    }
                    if change == .missingReceipt || change == .wrongSetting {
                        let text = change == .missingReceipt ? "" : "remain-on-exit on\n\(success)\n"
                        return ProcessResult(exitCode: 0, stdout: Data(text.utf8), stderr: Data())
                    }
                    return result
                }
            } operation: {
                let (service, identity) = try await terminal.service(gate: gate, pid: pid, runtime: runtime)
                let resume = AgentForkLaunch(command: .init(command: "/bin/sh", args: ["-c", "echo ok >> \(marker.path.posixSingleQuoted); exec /bin/cat"]))
                let restart = { try await service.restartAgent(identity, command: .init(resume: resume)) { } }
                if change == .shell {
                    try await restart()
                } else if change == .cancelled {
                    await #expect(throws: CancellationError.self) { try await restart() }
                } else {
                    let failure = await #expect(throws: AgentRestartError.self) { try await restart() }
                    if change == .input {
                        #expect(failure?.message.contains("input changed") == true)
                    }
                    if change == .wrongSetting {
                        #expect(failure?.message.contains("Resume started") == true)
                    }
                }
                if let edit = editing.value {
                    await #expect(throws: AgentRestartError.self) { try await edit.value }
                }
                #expect(signals.value == 1)
                #expect(submissions.value == (change == .shell ? 2 : 1))
                #expect(AgentSessionIdentityClient.processRuntimeID(pid) == nil)
                if change == .shell || change == .missingReceipt || change == .wrongSetting {
                    for _ in 0..<80 where !FileManager.default.fileExists(atPath: marker.path) {
                        try await Task.sleep(for: .milliseconds(25))
                    }
                    #expect(try String(contentsOf: marker, encoding: .utf8) == "ok\n")
                } else {
                    #expect(!FileManager.default.fileExists(atPath: marker.path))
                }
                let setting = try await tmux(["show-options", "-p", "-q", "-t", "%0", "remain-on-exit"])
                switch change {
                case .process,
                     .workspace: #expect(setting == "remain-on-exit on")
                case .cancelled: #expect(setting == "remain-on-exit off")
                default: #expect(setting.isEmpty)
                }
            }
            if codex != nil {
                for _ in 0..<60 where FileManager.default.fileExists(atPath: endpoint) {
                    try await Task.sleep(for: .milliseconds(100))
                }
                #expect(!FileManager.default.fileExists(atPath: endpoint))
            }
        } catch {
            _ = try? await tmux(["kill-server"])
            throw error
        }
        _ = try await tmux(["kill-server"])
    }

    private func sourceCommand(root: URL, codex: String?, binary: String) throws -> RoomLaunchPreparation.AgentLaunch {
        let home = root.appendingPathComponent("codex")
        let env = ["HOME": root.path, "CODEX_HOME": home.path, "TERM": "xterm-256color", "PATH": "/usr/bin:/bin:/opt/homebrew/bin", "LANG": "en_US.UTF-8"]
        let command: String
        if let codex {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            try """
            model = "fixture"
            model_provider = "fixture"
            check_for_update_on_startup = false
            cli_auth_credentials_store = "file"
            sandbox_mode = "read-only"
            [model_providers.fixture]
            name = "Offline restart fixture"
            base_url = "http://127.0.0.1:1/v1"
            wire_api = "responses"
            requires_openai_auth = false
            [projects."\(root.path)"]
            trust_level = "trusted"
            [projects."/private\(root.path)"]
            trust_level = "trusted"
            """.write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
            let native = try CodexNativeChatLaunch.command(.init(command: codex, args: ["--no-daemon"]))
            command = ([native.command] + native.args).map(\.posixSingleQuoted).joined(separator: " ")
        } else {
            command = "/bin/sleep 60"
        }
        let launch = LaunchCommand(command: "/bin/sh", args: ["-c", "echo $$ > old.pid; exec \(command)"], env: env)
        return try #require(try RoomLaunchPreparation(workingDirectory: root.path, launch: launch).agentLaunch(shell: "/bin/zsh", tmuxExecutable: binary, exactEnvironment: true))
    }
}
