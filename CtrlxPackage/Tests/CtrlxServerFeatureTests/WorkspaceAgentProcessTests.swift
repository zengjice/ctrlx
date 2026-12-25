import AntigravityPluginCore
import ClaudeCodePluginCore
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

struct WorkspaceAgentProcessTests {
    @Test("An unsuccessful version probe is retried without changing the executable", arguments: [
        ProcessResult(exitCode: 1, stdout: Data(), stderr: Data()),
        ProcessResult(exitCode: 0, stdout: Data(), stderr: Data()),
    ])
    func retriesFailedVersionProbe(_ initial: ProcessResult) async {
        let executable = "/fixture/\(UUID())/codex"
        let calls = LockIsolated(0)
        await withDependencies {
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                #expect(arguments == ["--version"])
                let call = calls.withValue {
                    $0 += 1
                    return $0
                }
                return call == 1 ? initial : .init(exitCode: 0, stdout: Data("codex-cli 0.173.0\n".utf8), stderr: Data())
            }
        } operation: {
            let client = WorkspaceAgentProcessClient.liveValue
            #expect(await client.version(executable) == nil)
            #expect(await client.version(executable) == "codex-cli 0.173.0")
            #expect(await client.version(executable) == "codex-cli 0.173.0")
            #expect(calls.value == 2)
        }
    }

    @Test("Node process titles resolve to the CLI launcher, not the JavaScript runtime")
    func namedScriptLauncher() throws {
        let parsed = WorkspaceAgentProcessArguments.Parsed(arguments: ["pi", "", ""], configurationRoots: [:], environment: ["PATH": "/runtime/bin:/usr/bin", "_": "/profile/bin/pi"])
        let original = try WorkspaceAgentProcessArguments.scriptExecutable(kernelExecutable: "/runtime/bin/node", parsed: parsed, isExecutable: { $0 == "/profile/bin/pi" || $0 == "/runtime/bin/pi" })
        #expect(original == "/profile/bin/pi")
        #expect(try WorkspaceAgentProcessArguments.scriptExecutable(kernelExecutable: "/runtime/bin/node", parsed: parsed, isExecutable: { $0 == "/runtime/bin/pi" }) == "/runtime/bin/pi")
        #expect(try WorkspaceAgentProcessArguments.scriptExecutable(kernelExecutable: "/bin/codex", parsed: parsed, isExecutable: { _ in true }) == nil)
        #expect(throws: WorkspaceRecoveryError.self) { try WorkspaceAgentProcessArguments.scriptExecutable(kernelExecutable: "/runtime/bin/node", parsed: parsed, isExecutable: { _ in false }) }
        let plainNode = WorkspaceAgentProcessArguments.Parsed(arguments: ["node", "/source/app.js"], configurationRoots: [:], environment: ["PATH": "/runtime/bin"])
        #expect(throws: WorkspaceRecoveryError.self) { try WorkspaceAgentProcessArguments.scriptExecutable(kernelExecutable: "/runtime/bin/node", parsed: plainNode, isExecutable: { _ in true }) }
    }

    @Test("A Node process titled pi remains running when its launcher is unavailable", .enabled(if: ProcessInfo.processInfo.environment["CTRLX_PI_TEST_EXECUTABLE"] != nil))
    func nativePiWithoutLauncher() async throws {
        let node = try #require((ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/node" }.first { FileManager.default.isExecutableFile(atPath: $0) })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-pi-launcher-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ready = root.appendingPathComponent("ready")
        let script = root.appendingPathComponent("cli.js")
        try "process.title = 'pi'; require('fs').writeFileSync(process.argv[2], 'ready'); setInterval(() => {}, 1000);".write(to: script, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = [script.path, ready.path]
        process.environment = ["PATH": "/usr/bin:/bin", "_": script.path]
        let exits = AsyncStream<Int32> { continuation in
            process.terminationHandler = { process in
                continuation.yield(process.terminationStatus)
                continuation.finish()
            }
        }
        try process.run()
        do {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(3))
            while !FileManager.default.fileExists(atPath: ready.path), clock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(FileManager.default.fileExists(atPath: ready.path))
            let pid = String(process.processIdentifier)
            let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
            await #expect(throws: WorkspaceRecoveryError.self) { try await WorkspaceAgentProcessClient.liveValue.invocation(pid, runtime) }
            #expect(process.isRunning)
        } catch {
            process.terminate()
            var exit = exits.makeAsyncIterator()
            _ = await exit.next()
            throw error
        }
        process.terminate()
        var exit = exits.makeAsyncIterator()
        #expect(await exit.next() != nil)
    }

    @Test("Version discovery accepts Traex's installation line without hiding unknown output")
    func versionOutput() async {
        let cases: [(String, Int32, String?)] = [
            ("codex-cli 0.167.0\n", 0, "codex-cli 0.167.0"),
            ("2.1.308 (Claude Code)\n", 0, "2.1.308 (Claude Code)"),
            ("traecli 0.213.1\ninstallation: public\n", 0, "traecli 0.213.1"),
            ("traecli 0.214.0\ninstallation: public\n", 0, "traecli 0.214.0"),
            ("traecli 0.220.0\ninstallation: public\n", 0, "traecli 0.220.0"),
            ("traecli 0.213.1\ninstallation: public\nextra output\n", 0, nil),
            ("traecli 0.213.1\nunrecognized diagnostic\n", 0, nil),
            ("codex-cli 0.167.0\ninstallation: public\n", 0, nil),
            ("traecli 0.213.1\ninstallation: public\n", 1, nil),
        ]
        for (output, exitCode, expected) in cases {
            await withDependencies {
                $0[ProcessRunner.self].run = { _, arguments, _, _ in
                    #expect(arguments == ["--version"])
                    return .init(exitCode: exitCode, stdout: Data(output.utf8), stderr: Data())
                }
            } operation: {
                let version = await WorkspaceAgentProcessClient.liveValue.version("/fixture/\(UUID())/agent")
                #expect(version == expected)
                if let version, version.hasPrefix("traecli ") {
                    let core = CodexPluginCore(distribution: .traex)
                    #expect((core.workflowRuntimeIssue(cliVersion: version) == nil) == (version != "traecli 0.220.0"))
                }
            }
        }
    }

    @Test("Native Traex multiline version reaches model and automatic-resume admission", .enabled(if: ProcessInfo.processInfo.environment["CTRLX_TRAEX_NATIVE_TESTS"] == "1"))
    func nativeTraexVersion() async throws {
        let environment = ProcessInfo.processInfo.environment
        let executable = try #require(environment["CTRLX_TRAEX_TEST_EXECUTABLE"]
            ?? (environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/traex" }
            .first { FileManager.default.isExecutableFile(atPath: $0) })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-traex-version-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[ProcessRunner.self].run = { path, arguments, _, timeout in
                try await ProcessRunner.liveValue.run(path, arguments, [
                    "HOME": root.path, "TRAE_HOME": root.path,
                    "TRAEX_AUTO_UPDATE_ON_STARTUP": "0", "TRAECLI_AUTO_UPDATE_ON_STARTUP": "0",
                ], timeout)
            }
            $0[AgentForkHistoryClient.self].root = { _, _, _ in root.path }
        } operation: {
            let version = try #require(await WorkspaceAgentProcessClient.liveValue.version(executable))
            #expect(version == "traecli 0.213.1")
            let core = CodexPluginCore(distribution: .traex)
            #expect(core.workflowRuntimeIssue(cliVersion: version) == nil)
            let context = AgentModelContext(invocation: .init(executable: executable, arguments: [], version: version), environment: [:], directory: root.path)
            #expect(core.modelRuntimeIssue(context) == nil)
            let descriptor = try await core.recoveryDescriptor(sessionID: UUID().uuidString, projectPath: root.path, invocation: context.invocation)
            #expect(descriptor.automaticResumeUnavailableReason == nil)
            #expect(await core.automaticResumeUnavailableReason(descriptor, currentVersion: version) == nil)
        }
    }

    @Test("Removing or replacing a disk executable never changes the running source version", arguments: ["codex", "claude-code", "antigravity"])
    func removedExecutable(pluginID: String) async throws {
        try await withDependencies {
            $0[ProcessRunner.self] = .liveValue
            $0.continuousClock = ContinuousClock()
        } operation: {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let provider: any AgentWorkflowProviding
            let version: String
            switch pluginID {
            case "antigravity": (provider, version) = (AntigravityPluginCore(sidecar: EchoPluginCore()), "1.6.0")
            case "codex": (provider, version) = (CodexPluginCore(), "codex-cli 0.167.0")
            default: (provider, version) = (ClaudeCodePluginCore(), "2.1.308 (Claude Code)")
            }
            let source = directory.appendingPathComponent("agent.c")
            let executable = directory.appendingPathComponent("agent")
            try "#include <unistd.h>\n#include <stdio.h>\nint main(int argc, char **argv) { if (argc > 1) { puts(\"\(version)\"); return 0; } sleep(30); return 0; }\n".write(to: source, atomically: true, encoding: .utf8)
            let result = try await ProcessRunner.liveValue.run("/usr/bin/clang", [source.path, "-o", executable.path], nil, 15)
            try #require(result.isSuccess, "\(result.stderrString)")
            let process = Process()
            process.executableURL = executable
            process.environment = ["PATH": "/usr/bin", "CODEX_HOME": directory.appendingPathComponent("codex").path]
            let exits = AsyncStream<Int32> { continuation in
                process.terminationHandler = { process in
                    continuation.yield(process.terminationStatus)
                    continuation.finish()
                }
            }
            try process.run()
            func stopProcess() async {
                if process.isRunning {
                    process.terminate()
                }
                var exit = exits.makeAsyncIterator()
                _ = await exit.next()
            }
            do {
                let pid = String(process.processIdentifier)
                let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
                let client = WorkspaceAgentProcessClient.liveValue
                let invocation = try await client.invocation(pid, runtime)
                #expect(invocation.version == version)
                #expect(invocation.processVersion == version)
                #expect(provider.workflowRuntimeIssue(cliVersion: invocation.version) == nil)
                let attributes = try FileManager.default.attributesOfItem(atPath: executable.path)
                try FileManager.default.removeItem(at: executable)
                let removed = try await client.invocation(pid, runtime)
                // Kernel argv retains the launch path; proc_pidpath can canonicalize /var.
                #expect(removed.executable == executable.path)
                #expect(removed.arguments == invocation.arguments)
                #expect(removed.configurationRoots == invocation.configurationRoots)
                #expect(removed.version == nil)
                #expect(removed.processVersion == nil)
                #expect(provider.workflowRuntimeIssue(cliVersion: removed.version) == nil)
                await #expect(throws: WorkspaceRecoveryError.self) { try await client.invocation(pid, "replacement-process") }
                await #expect(throws: AgentModelError.self) { try await client.modelContext(pid, runtime, directory.path, "agent") }
                // Keep the old size/mtime, as installers may preserve both.
                let size = try #require((attributes[.size] as? NSNumber)?.intValue)
                let replacement = "#!/bin/sh\nprintf '1.5.32\\n'\n#"
                try replacement.padding(toLength: size, withPad: " ", startingAt: 0).write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700, .modificationDate: #require(attributes[.modificationDate])], ofItemAtPath: executable.path)
                let changed = try await client.invocation(pid, runtime)
                #expect(changed.version == "1.5.32")
                #expect(changed.processVersion == nil)
                #expect(AgentSessionIdentityClient.processRuntimeID(pid) == runtime)
                #expect(process.isRunning)
            } catch {
                await stopProcess()
                throw error
            }
            await stopProcess()
        }
    }

    @Test("Live process provenance reads only the owned PID instance and recorded configuration roots")
    func liveProcess() async throws {
        let process = Process()
        let python = try #require(["/opt/homebrew/bin/python3", "/usr/local/bin/python3"].first { FileManager.default.isExecutableFile(atPath: $0) }, "A non-system Python is required to exercise readable process environment on macOS")
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-c", "import time; time.sleep(30)"]
        process.environment = ["CODEX_HOME": "/fixture/codex", "TRAE_HOME": "/fixture/traex", "PRIVATE_TOKEN": "not-persisted"]
        // Observe exit without blocking Swift's cooperative test executor.
        let exits = AsyncStream<Int32> { continuation in
            process.terminationHandler = { process in
                continuation.yield(process.terminationStatus)
                continuation.finish()
            }
        }
        try process.run()

        func stopProcess() async {
            if process.isRunning {
                process.terminate()
            }
            var exit = exits.makeAsyncIterator()
            let status = await exit.next()
            #expect(status != nil)
            #expect(!process.isRunning)
        }

        do {
            let pid = String(process.processIdentifier)
            let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
            try await withDependencies {
                $0[ProcessRunner.self] = .liveValue
                $0.continuousClock = ContinuousClock()
            } operation: {
                let client = WorkspaceAgentProcessClient.liveValue
                let invocation = try await client.invocation(pid, runtime)
                #expect(invocation.executable.hasPrefix("/") && invocation.executable.lowercased().contains("python"))
                #expect(invocation.arguments == ["-c", "import time; time.sleep(30)"])
                #expect(invocation.configurationRoots == ["CODEX_HOME": "/fixture/codex", "TRAE_HOME": "/fixture/traex"])
                await #expect(throws: WorkspaceRecoveryError.self) { try await client.invocation(pid, "obsolete-runtime") }
            }
        } catch {
            await stopProcess()
            throw error
        }
        await stopProcess()
    }

    private func arguments(_ argv: [String], environment: [String], executable: String = "/tools/agent") -> Data {
        var argc = Int32(argv.count)
        var data = Data(bytes: &argc, count: MemoryLayout<Int32>.size)
        data += Data((executable + "\0\0\0").utf8)
        for value in argv + environment {
            data += Data((value + "\0").utf8)
        }
        data += Data([0, 0])
        return data
    }

    @Test("Kernel argv decoding preserves empty arguments but only admits configuration roots from env")
    func decode() throws {
        let argv = ["/tools/agent", "--model", "large", "", "private prompt"]
        let data = arguments(argv, environment: [
            "API_KEY=private-token",
            "CODEX_HOME=/private/codex",
            "TRAE_HOME=/private/traex",
            "CLAUDE_CONFIG_DIR=/private/claude",
            "\(AgentProviderEnvironment.markerKey)=custom",
            "PATH=/bin",
        ])
        let parsed = try WorkspaceAgentProcessArguments.parse(data)
        #expect(parsed.arguments == argv)
        #expect(parsed.configurationRoots == ["CODEX_HOME": "/private/codex", "TRAE_HOME": "/private/traex", "CLAUDE_CONFIG_DIR": "/private/claude"])
        #expect(parsed.providerID == "custom")
        #expect(!parsed.hasGeminiAPIKey)

        let withEnvGemini = try WorkspaceAgentProcessArguments.parse(arguments(["agy"], environment: ["GEMINI_API_KEY=raw-env-secret", "PATH=/bin"], executable: "/tools/agy"))
        #expect(withEnvGemini.hasGeminiAPIKey)
        #expect(withEnvGemini.providerID == nil)
        #expect(!withEnvGemini.configurationRoots.values.contains("raw-env-secret"))
        let emptyEnvGemini = try WorkspaceAgentProcessArguments.parse(arguments(["agy"], environment: ["GEMINI_API_KEY=", "PATH=/bin"], executable: "/tools/agy"))
        #expect(!emptyEnvGemini.hasGeminiAPIKey)
    }

    @Test("Relative, conflicting or truncated process evidence is rejected")
    func invalid() {
        #expect(throws: WorkspaceRecoveryError.self) { try WorkspaceAgentProcessArguments.parse(arguments(["agent"], environment: [])) }
        #expect(throws: WorkspaceRecoveryError.self) { try WorkspaceAgentProcessArguments.parse(arguments(["agent"], environment: ["CODEX_HOME=relative"])) }
        #expect(throws: WorkspaceRecoveryError.self) { try WorkspaceAgentProcessArguments.parse(arguments(["agent"], environment: ["CODEX_HOME=/one", "CODEX_HOME=/two"])) }
        #expect(throws: WorkspaceRecoveryError.self) { try WorkspaceAgentProcessArguments.parse(arguments(["agent"], environment: ["\(AgentProviderEnvironment.markerKey)=one", "\(AgentProviderEnvironment.markerKey)=two"])) }
        #expect(throws: WorkspaceRecoveryError.self) { try WorkspaceAgentProcessArguments.parse(Data([1, 0, 0, 0, 65])) }
        #expect(throws: WorkspaceRecoveryError.self) { try WorkspaceAgentProcessArguments.parse(Data([255, 255, 255, 255])) }
    }

    @Test("ADC credential selectors affect only managed AGY; other Agents keep their existing startup environment")
    func adcCredentialLocationScope() throws {
        let marker = "\(AgentProviderEnvironment.markerKey)=adc"
        let native = try WorkspaceAgentProcessArguments.parse(arguments(["agy"], environment: ["GOOGLE_APPLICATION_CREDENTIALS=/private/adc.json", marker], executable: "/tools/agy"))
        #expect(native.configurationRoots["GOOGLE_APPLICATION_CREDENTIALS"] == "/private/adc.json")
        for executable in ["/tools/codex", "/tools/claude"] {
            let unrelated = try WorkspaceAgentProcessArguments.parse(arguments([executable], environment: [marker, "GOOGLE_APPLICATION_CREDENTIALS=relative.json"], executable: executable))
            #expect(unrelated.configurationRoots["GOOGLE_APPLICATION_CREDENTIALS"] == nil)
            #expect(unrelated.environment["GOOGLE_APPLICATION_CREDENTIALS"] == "relative.json")
        }
        for locations in [["relative.json"], ["/one", "/two"]] {
            #expect(throws: WorkspaceRecoveryError.self) {
                try WorkspaceAgentProcessArguments.parse(arguments(["agy"], environment: [marker] + locations.map { "GOOGLE_APPLICATION_CREDENTIALS=\($0)" }, executable: "/tools/agy"))
            }
        }
    }

    @Test("D08: Antigravity --gemini_dir argv is parsed into configurationRoots and rejects conflicts with ANTIGRAVITY_GEMINI_DIR")
    func antigravityGeminiDirArgvParsingAndConflictRejection() throws {
        // 1. Flag-only (--gemini_dir /path and --gemini_dir=/path) populates ANTIGRAVITY_GEMINI_DIR.
        let splitFlag = try WorkspaceAgentProcessArguments.parse(arguments(
            ["agy", "--gemini_dir", "/Users/test/.ctrlx/a/g1", "--no-server"],
            environment: ["PATH=/usr/bin"],
            executable: "/tools/agy"
        ))
        #expect(splitFlag.configurationRoots["ANTIGRAVITY_GEMINI_DIR"] == "/Users/test/.ctrlx/a/g1")

        let equalsFlag = try WorkspaceAgentProcessArguments.parse(arguments(
            ["agy", "--gemini_dir=/Users/test/.ctrlx/a/g2"],
            environment: ["PATH=/usr/bin"],
            executable: "/tools/agy"
        ))
        #expect(equalsFlag.configurationRoots["ANTIGRAVITY_GEMINI_DIR"] == "/Users/test/.ctrlx/a/g2")

        // 2. Matching flag + environment agrees cleanly.
        let matching = try WorkspaceAgentProcessArguments.parse(arguments(
            ["agy", "--gemini_dir", "/Users/test/.ctrlx/a/g1"],
            environment: ["PATH=/usr/bin", "ANTIGRAVITY_GEMINI_DIR=/Users/test/.ctrlx/a/g1"],
            executable: "/tools/agy"
        ))
        #expect(matching.configurationRoots["ANTIGRAVITY_GEMINI_DIR"] == "/Users/test/.ctrlx/a/g1")

        // 3. Conflicting flag vs environment or relative flag is rejected.
        #expect(throws: WorkspaceRecoveryError.self) {
            try WorkspaceAgentProcessArguments.parse(arguments(
                ["agy", "--gemini_dir", "/Users/test/.ctrlx/a/g1"],
                environment: ["PATH=/usr/bin", "ANTIGRAVITY_GEMINI_DIR=/Users/test/.ctrlx/a/g2"],
                executable: "/tools/agy"
            ))
        }
        #expect(throws: WorkspaceRecoveryError.self) {
            try WorkspaceAgentProcessArguments.parse(arguments(
                ["agy", "--gemini_dir", "relative/dir"],
                environment: ["PATH=/usr/bin"],
                executable: "/tools/agy"
            ))
        }
    }

    @Test("In-place updater .old backups fall back to the original launch path across canonical dirs and symlinks")
    func resolvedExecutablePrefersOriginalOverUpdaterBackup() {
        let resolvePath: (String) -> String = { path in
            switch path {
            case "/var/bin": "/private/var/bin"
            case "/opt/bin/agy": "/Users/test/.local/bin/agy"
            case "/var/link": "/private/var/real/sub"
            case "/private/var/real/sub/..": "/private/var/real"
            case "/var/work": "/private/var/work"
            case "/private/var/work/.": "/private/var/work"
            case "/private/var/aliases/.": "/private/var/aliases"
            case "/private/var/aliases/../app": "/private/var/app"
            case "/private/var/aliases/../bin/..": "/private/var/app"
            case "/private/var/aliases/custom-agy",
                 "/private/var/app/agy": "/private/var/v163/agy"
            default: path
            }
        }
        let symlinks: [String: String] = [
            "/opt/bin/dangling-agy": "/Users/test/.local/bin/agy",
            "/opt/bin/hop-1": "hop-2",
            "/opt/bin/hop-2": "/Users/test/.local/bin/agy",
            "/opt/bin/cycle-1": "/opt/bin/cycle-2",
            "/opt/bin/cycle-2": "/opt/bin/cycle-1",
            "/var/link/rel-agy": "../agy",
            "/private/var/real/sub/rel-agy": "../agy",
            "/private/var/work/custom-agy": "/Users/test/.local/bin/agy",
            "/private/var/work/explicit-backup": "/Users/test/.local/bin/agy.1797925193560694000.old",
            "/private/var/work/agy": "/Users/test/.local/bin/agy.1797925193560694000.old",
            "/private/var/aliases/custom-agy": "../app/agy",
            "/private/var/aliases/bin-hop": "../bin/../agy",
        ]
        let backup = "/Users/test/.local/bin/agy.1797925193560694000.old"
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: nil, parsedExecutable: "/Users/test/.local/bin/agy", resolvePath: resolvePath) == "/Users/test/.local/bin/agy")
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: "/private/var/bin/agy", parsedExecutable: "/var/bin/agy", resolvePath: resolvePath) == "/private/var/bin/agy")
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: backup, parsedExecutable: "/Users/test/.local/bin/agy", resolvePath: resolvePath) == "/Users/test/.local/bin/agy")
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: "/private/var/bin/agy.1797925193560694000.old", parsedExecutable: "/var/bin/agy", resolvePath: resolvePath) == "/var/bin/agy")
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: backup, parsedExecutable: "/opt/bin/agy", resolvePath: resolvePath) == "/opt/bin/agy")
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: backup, parsedExecutable: "/opt/bin/dangling-agy", resolvePath: resolvePath, symlinkDestination: { symlinks[$0] }) == "/opt/bin/dangling-agy")
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: backup, parsedExecutable: "/opt/bin/hop-1", resolvePath: resolvePath, symlinkDestination: { symlinks[$0] }) == "/opt/bin/hop-1")
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: backup, parsedExecutable: "/opt/bin/cycle-1", resolvePath: resolvePath, symlinkDestination: { symlinks[$0] }) == backup)
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: "/private/var/real/agy.1797925193560694000.old", parsedExecutable: "/var/link/rel-agy", resolvePath: resolvePath, symlinkDestination: { symlinks[$0] }) == "/var/link/rel-agy")
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: backup, parsedExecutable: "./agy", resolvePath: resolvePath) == "/Users/test/.local/bin/agy")
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: backup, parsedExecutable: "./custom-agy", searchDirectories: ["/var/work"], resolvePath: resolvePath, symlinkDestination: { symlinks[$0] }) == "/Users/test/.local/bin/agy")
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: backup, parsedExecutable: "./explicit-backup", searchDirectories: ["/var/work"], resolvePath: resolvePath, symlinkDestination: { symlinks[$0] }) == backup)
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: backup, parsedExecutable: "./agy", searchDirectories: ["/var/work"], resolvePath: resolvePath, symlinkDestination: { symlinks[$0] }) == backup)
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: backup, parsedExecutable: "/other/dir/agy", resolvePath: resolvePath) == backup)
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: backup, parsedExecutable: backup, resolvePath: resolvePath) == backup)
        // Cross-directory alias pointing to an original slot replaced with a symlink to another dir,
        // and intermediate symlinked dir traversal (`../bin/../agy`).
        let appBackup = "/private/var/app/agy.123.old"
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: appBackup, parsedExecutable: "/private/var/aliases/custom-agy", resolvePath: resolvePath, symlinkDestination: { symlinks[$0] }) == "/private/var/aliases/custom-agy")
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: appBackup, parsedExecutable: "./custom-agy", searchDirectories: ["/private/var/aliases"], resolvePath: resolvePath, symlinkDestination: { symlinks[$0] }) == "/private/var/app/agy")
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: appBackup, parsedExecutable: "/private/var/aliases/bin-hop", resolvePath: resolvePath, symlinkDestination: { symlinks[$0] }) == "/private/var/aliases/bin-hop")
        // Volume case sensitivity: case-sensitive volumes reject different case; case-insensitive volumes accept it.
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: appBackup, parsedExecutable: "/private/var/app/AGY", resolvePath: resolvePath, isCaseSensitiveDirectory: { _ in true }) == appBackup)
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: appBackup, parsedExecutable: "/private/var/app/AGY", resolvePath: resolvePath, isCaseSensitiveDirectory: { _ in false }) == "/private/var/app/AGY")
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: appBackup, parsedExecutable: "./AGY", searchDirectories: ["/private/var/app"], resolvePath: resolvePath, isCaseSensitiveDirectory: { _ in true }) == appBackup)
        #expect(WorkspaceAgentProcessArguments.resolvedExecutable(kernelPath: appBackup, parsedExecutable: "./AGY", searchDirectories: ["/private/var/app"], resolvePath: resolvePath, isCaseSensitiveDirectory: { _ in false }) == "/private/var/app/agy")
    }

    @Test("Renaming a running binary to .old in place keeps the original launch path and uses the replacement binary")
    func renamedUpdaterBackupExecutable() async throws {
        try await withDependencies {
            $0[ProcessRunner.self] = .liveValue
            $0.continuousClock = ContinuousClock()
        } operation: {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-rename-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let source = directory.appendingPathComponent("agent.c")
            let executable = directory.appendingPathComponent("agy")
            let backup = directory.appendingPathComponent("agy.1797925193560694000.old")
            let ready = directory.appendingPathComponent("ready")
            try #"""
            #include <unistd.h>
            #include <stdio.h>
            #include <stdlib.h>
            int main(int argc, char **argv) {
                if (argc > 1) { puts("1.6.1"); return 0; }
                FILE *f = fopen(getenv("CTRLX_TEST_READY"), "w");
                if (!f) return 1;
                fclose(f);
                sleep(30);
                return 0;
            }
            """#.write(to: source, atomically: true, encoding: .utf8)
            let compiled = try await ProcessRunner.liveValue.run("/usr/bin/clang", [source.path, "-o", executable.path], nil, 15)
            try #require(compiled.isSuccess, "\(compiled.stderrString)")
            let process = Process()
            process.executableURL = executable
            process.environment = ["PATH": "/usr/bin:/bin", "CTRLX_TEST_READY": ready.path]
            let exits = AsyncStream<Int32> { continuation in
                process.terminationHandler = { process in
                    continuation.yield(process.terminationStatus)
                    continuation.finish()
                }
            }
            try process.run()
            func stopProcess() async {
                if process.isRunning {
                    process.terminate()
                }
                var exit = exits.makeAsyncIterator()
                _ = await exit.next()
            }
            do {
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                while !FileManager.default.fileExists(atPath: ready.path), process.isRunning, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(FileManager.default.fileExists(atPath: ready.path))
                let pid = String(process.processIdentifier)
                let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
                let client = WorkspaceAgentProcessClient.liveValue

                // Rename in place without unlinking, mirroring agy's self-updater.
                try FileManager.default.moveItem(at: executable, to: backup)
                let midUpdate = try await client.invocation(pid, runtime)
                #expect(midUpdate.executable == executable.path)
                #expect(midUpdate.version == nil)
                #expect(midUpdate.processVersion == nil)

                // Place the upgraded binary while leaving `.old` on disk.
                try "#!/bin/sh\nprintf '1.6.3\\n'\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
                let updated = try await client.invocation(pid, runtime)
                #expect(updated.executable == executable.path)
                #expect(updated.version == "1.6.3")
                #expect(updated.processVersion == nil)

                let context = try await client.modelContext(pid, runtime, directory.path, "agy")
                #expect(context.invocation.executable == executable.path)
                #expect(context.discoveryExecutable == executable.path)
                #expect(context.discoveryVersion == "1.6.3")
            } catch {
                await stopProcess()
                throw error
            }
            await stopProcess()
        }
    }

    @Test("A process launched through a relative or multi-hop alias symlink resolves to the updated binary instead of .old", arguments: ["relative-alias", "absolute-alias", "explicit-backup-alias"])
    func renamedUpdaterBackupViaRelativeAliasSymlink(scenario: String) async throws {
        try await withDependencies {
            $0[ProcessRunner.self] = .liveValue
            $0.continuousClock = ContinuousClock()
        } operation: {
            let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ctrlx-agy-rel-alias-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let source = directory.appendingPathComponent("agent.c")
            let launcher = directory.appendingPathComponent("launcher")
            let executable = directory.appendingPathComponent("agy")
            let hop = directory.appendingPathComponent("hop-agy")
            let alias = directory.appendingPathComponent("custom-agy")
            let backup = directory.appendingPathComponent("agy.1797925193560694000.old")
            let ready = directory.appendingPathComponent("ready")
            try #"""
            #include <unistd.h>
            #include <stdio.h>
            #include <stdlib.h>
            #include <string.h>
            int main(int argc, char **argv) {
                if (argc == 3 && strcmp(argv[1], "--exec") == 0) {
                    execl(argv[2], argv[2], (char *)NULL);
                    return 127;
                }
                if (argc > 1) { puts("1.6.1"); return 0; }
                FILE *f = fopen(getenv("CTRLX_TEST_READY"), "w");
                if (!f) return 1;
                fclose(f);
                sleep(30);
                return 0;
            }
            """#.write(to: source, atomically: true, encoding: .utf8)
            let compiled = try await ProcessRunner.liveValue.run("/usr/bin/clang", [source.path, "-o", launcher.path], nil, 15)
            try #require(compiled.isSuccess, "\(compiled.stderrString)")

            if scenario == "explicit-backup-alias" {
                try FileManager.default.copyItem(at: launcher, to: backup)
                try "#!/bin/sh\nprintf '1.6.3\\n'\n".write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
                try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: "./\(backup.lastPathComponent)")
            } else {
                try FileManager.default.copyItem(at: launcher, to: executable)
                try FileManager.default.createSymbolicLink(atPath: hop.path, withDestinationPath: "./agy")
                try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: "./hop-agy")
            }

            let process = Process()
            process.currentDirectoryURL = directory
            if scenario == "absolute-alias" {
                process.executableURL = alias
            } else {
                process.executableURL = launcher
                process.arguments = ["--exec", "./custom-agy"]
            }
            // Deliberately omit PWD so relative resolution relies on the inspected process's own cwd, never Host cwd.
            process.environment = ["PATH": "/usr/bin:/bin", "CTRLX_TEST_READY": ready.path]
            let exits = AsyncStream<Int32> { continuation in
                process.terminationHandler = { process in
                    continuation.yield(process.terminationStatus)
                    continuation.finish()
                }
            }
            try process.run()
            func stopProcess() async {
                if process.isRunning {
                    process.terminate()
                }
                var exit = exits.makeAsyncIterator()
                _ = await exit.next()
            }
            do {
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                while !FileManager.default.fileExists(atPath: ready.path), process.isRunning, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(FileManager.default.fileExists(atPath: ready.path))
                let pid = String(process.processIdentifier)
                let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
                let client = WorkspaceAgentProcessClient.liveValue

                if scenario == "explicit-backup-alias" {
                    let invocation = try await client.invocation(pid, runtime)
                    #expect(URL(fileURLWithPath: invocation.executable).resolvingSymlinksInPath().path == backup.path)
                    #expect(invocation.version == "1.6.1")
                    let context = try await client.modelContext(pid, runtime, directory.path, "agy")
                    #expect(URL(fileURLWithPath: context.discoveryExecutable).resolvingSymlinksInPath().path == backup.path)
                    #expect(context.discoveryVersion == "1.6.1")
                } else {
                    let expectedPath = scenario == "absolute-alias" ? alias.path : executable.path
                    // Mid-update: multi-hop alias symlink is temporarily dangling.
                    try FileManager.default.moveItem(at: executable, to: backup)
                    let midUpdate = try await client.invocation(pid, runtime)
                    #expect(midUpdate.executable == expectedPath)
                    #expect(midUpdate.version == nil)
                    #expect(midUpdate.processVersion == nil)

                    // Post-update: new 1.6.3 installed at original path while `.old` stays on disk.
                    try "#!/bin/sh\nprintf '1.6.3\\n'\n".write(to: executable, atomically: true, encoding: .utf8)
                    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
                    let updated = try await client.invocation(pid, runtime)
                    #expect(updated.executable == expectedPath)
                    #expect(updated.version == "1.6.3")
                    #expect(updated.processVersion == nil)

                    let context = try await client.modelContext(pid, runtime, directory.path, "agy")
                    #expect(context.invocation.executable == expectedPath)
                    #expect(context.discoveryExecutable == expectedPath)
                    #expect(context.discoveryVersion == "1.6.3")
                }
            } catch {
                await stopProcess()
                throw error
            }
            await stopProcess()
        }
    }

    @Test("Cross-directory alias symlinks and case-variant launches resolve to the updated binary when the original slot is replaced by a symlink", arguments: ["cross-dir-relative", "cross-dir-absolute", "cross-dir-symlink-parent", "case-variant-absolute", "case-variant-relative"])
    func renamedUpdaterBackupCrossDirSymlinkAndCaseVariant(scenario: String) async throws {
        try await withDependencies {
            $0[ProcessRunner.self] = .liveValue
            $0.continuousClock = ContinuousClock()
        } operation: {
            let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ctrlx-agy-edge-\(UUID())")
            let app = root.appendingPathComponent("app")
            let appBin = app.appendingPathComponent("bin")
            let aliases = root.appendingPathComponent("aliases")
            let upgraded = root.appendingPathComponent("v163")
            let fallbackBin = root.appendingPathComponent("fallback-bin")
            for dir in [appBin, aliases, upgraded, fallbackBin] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            defer { try? FileManager.default.removeItem(at: root) }

            let isCaseVariant = scenario.hasPrefix("case-variant-")
            if isCaseVariant {
                let caseSensitive = (try? app.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? true
                if caseSensitive {
                    return
                }
            }

            let source = root.appendingPathComponent("agent.c")
            let launcher = root.appendingPathComponent("launcher")
            let executable = app.appendingPathComponent("agy")
            let uppercaseExecutable = app.appendingPathComponent("AGY")
            let backup = app.appendingPathComponent("agy.1797925193560694000.old")
            let upgradedBinary = upgraded.appendingPathComponent("agy")
            let fallbackBinary = fallbackBin.appendingPathComponent("agy")
            let ready = root.appendingPathComponent("ready")
            try #"""
            #include <unistd.h>
            #include <stdio.h>
            #include <stdlib.h>
            #include <string.h>
            int main(int argc, char **argv) {
                if (argc == 3 && strcmp(argv[1], "--exec") == 0) {
                    execl(argv[2], argv[2], (char *)NULL);
                    return 127;
                }
                if (argc > 1) { puts("1.6.1"); return 0; }
                FILE *f = fopen(getenv("CTRLX_TEST_READY"), "w");
                if (!f) return 1;
                fclose(f);
                sleep(30);
                return 0;
            }
            """#.write(to: source, atomically: true, encoding: .utf8)
            let compiled = try await ProcessRunner.liveValue.run("/usr/bin/clang", [source.path, "-o", launcher.path], nil, 15)
            try #require(compiled.isSuccess, "\(compiled.stderrString)")
            try FileManager.default.copyItem(at: launcher, to: executable)
            for script in [upgradedBinary, fallbackBinary] {
                try "#!/bin/sh\nprintf '1.6.3\\n'\n".write(to: script, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            }

            let alias = aliases.appendingPathComponent("custom-agy")
            if scenario == "cross-dir-symlink-parent" {
                try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("bin").path, withDestinationPath: "app/bin")
                try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: "../bin/../agy")
            } else if scenario.hasPrefix("cross-dir-") {
                try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: "../app/agy")
            }

            let process = Process()
            switch scenario {
            case "cross-dir-relative":
                process.currentDirectoryURL = aliases
                process.executableURL = launcher
                process.arguments = ["--exec", "./custom-agy"]
            case "cross-dir-absolute",
                 "cross-dir-symlink-parent":
                process.currentDirectoryURL = aliases
                process.executableURL = alias
            case "case-variant-absolute":
                process.currentDirectoryURL = app
                process.executableURL = uppercaseExecutable
            default:
                process.currentDirectoryURL = app
                process.executableURL = launcher
                process.arguments = ["--exec", "./AGY"]
            }
            process.environment = ["PATH": "\(fallbackBin.path):/usr/bin:/bin", "CTRLX_TEST_READY": ready.path]
            let exits = AsyncStream<Int32> { continuation in
                process.terminationHandler = { process in
                    continuation.yield(process.terminationStatus)
                    continuation.finish()
                }
            }
            try process.run()
            func stopProcess() async {
                if process.isRunning {
                    process.terminate()
                }
                var exit = exits.makeAsyncIterator()
                _ = await exit.next()
            }
            do {
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                while !FileManager.default.fileExists(atPath: ready.path), process.isRunning, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(FileManager.default.fileExists(atPath: ready.path))
                let pid = String(process.processIdentifier)
                let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
                let client = WorkspaceAgentProcessClient.liveValue

                // Mid-update: original slot missing while `.old` remains executable on disk.
                // Discovery must skip `.old` and fall back to `1.6.3` in PATH.
                try FileManager.default.moveItem(at: executable, to: backup)
                let midUpdate = try await client.invocation(pid, runtime)
                #expect(midUpdate.version == nil)
                #expect(midUpdate.processVersion == nil)
                let midContext = try await client.modelContext(pid, runtime, root.path, "agy")
                #expect(midContext.discoveryExecutable == fallbackBinary.path)
                #expect(midContext.discoveryVersion == "1.6.3")

                // Post-update: original slot is replaced by a symlink to another directory's 1.6.3 binary.
                try FileManager.default.createSymbolicLink(atPath: executable.path, withDestinationPath: upgradedBinary.path)
                let updated = try await client.invocation(pid, runtime)
                #expect(updated.version == "1.6.3")
                #expect(updated.processVersion == nil)
                let updatedContext = try await client.modelContext(pid, runtime, root.path, "agy")
                #expect(updatedContext.discoveryVersion == "1.6.3")
                #expect(URL(fileURLWithPath: updatedContext.discoveryExecutable).resolvingSymlinksInPath().path == upgradedBinary.path)
            } catch {
                await stopProcess()
                throw error
            }
            await stopProcess()
        }
    }
}
