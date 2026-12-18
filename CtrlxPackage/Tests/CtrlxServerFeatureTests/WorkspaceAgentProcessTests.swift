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
}
