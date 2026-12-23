import AntigravityPluginCore
import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

struct AntigravityProcessVersionTests {
    private static func header(pid: String = "123", version: String = "1.5.32") -> String {
        "I1217 23:18:56.284591      82 server.go:3675] Starting language server process with pid \(pid)\n"
            + "I1217 23:18:56.284865      82 server.go:1591] Setting GOMAXPROCS to 4\n"
            + "I1217 23:18:56.286168      82 server.go:3751] Language server version: \(version)\n"
    }

    @Test(arguments: ["1.5.32", "1.6.0", "1.7.0"])
    func parsesOnlyTheProcessStartup(version: String) {
        #expect(AntigravityProcessVersionReader.startupVersion(Data(Self.header(version: version).utf8), processID: "123") == .version(version))
    }

    @Test
    func incompleteUTF8InLaterOutputDoesNotChangeTheStartupHeader() {
        let bytes = Data(Self.header().utf8) + Data([0xE4, 0xB8])
        #expect(AntigravityProcessVersionReader.startupVersion(bytes, processID: "123") == .version("1.5.32"))
    }

    @Test
    func logsContainingOnlyOtherProcessesRemainUnrelated() {
        let bytes = Data((Self.header(pid: "456") + Self.header(pid: "789", version: "1.6.0")).utf8)
        #expect(AntigravityProcessVersionReader.startupVersion(bytes, processID: "123") == .unrelated)
    }

    @Test(arguments: ["wrong-pid", "tool-output", "partial", "duplicate", "prerelease", "late", "foreign-start", "same-pid-start", "foreign-then-current", "partial-next-start", "partial-next-version", "invalid-next-version"])
    func rejectsUnboundOrAmbiguousHeaders(scenario: String) {
        let header = Self.header()
        let input: String = switch scenario {
        case "wrong-pid": Self.header(pid: "456")
        case "tool-output": "Tool printed:\n" + header
        case "partial": String(header.dropLast())
        case "duplicate": header + header
        case "prerelease": Self.header(version: "1.5.32-dev")
        case "foreign-start": header.components(separatedBy: "\n")[0] + "\n" + Self.header(pid: "456")
        case "same-pid-start": header.components(separatedBy: "\n")[0] + "\n" + header
        case "foreign-then-current": Self.header(pid: "456") + header
        case "partial-next-start": header + Self.header(pid: "456").components(separatedBy: "\n")[0]
        case "partial-next-version": header + String(Self.header(version: "1.6.0").components(separatedBy: "\n")[2])
        case "invalid-next-version": header + Self.header(version: "1.6.0-dev").components(separatedBy: "\n")[2] + "\n"
        default: Self.header().components(separatedBy: "\n")[0] + "\n" + String(repeating: "unrelated\n", count: 8) + header
        }
        #expect(AntigravityProcessVersionReader.startupVersion(Data(input.utf8), processID: "123") == (scenario == "wrong-pid" ? .unrelated : .invalid))
    }

    @Test("A replaced binary migrates only a proven legacy process, retaining its native conversation", arguments: ["legacy", "renamed-legacy", "agentview", "wrong-pid", "wrong-root", "readonly", "replaced-log", "stale-log", "symlink", "conflict", "unreplaced", "shared-log", "acl-log", "foreign-start", "duplicate-modern", "mixed-starts", "incomplete-log", "unrelated-log", "multiple-handles"])
    func replacedExecutable(scenario: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-version-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logs = directory.appendingPathComponent("antigravity-cli/log")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let file = logs.appendingPathComponent("cli-20261217_231856.log")
        let sourceVersion = scenario == "agentview" ? "1.6.0" : "1.5.32"
        let imageVersion = scenario == "unreplaced" ? "1.6.0" : sourceVersion
        let source = directory.appendingPathComponent("agent.c"), executable = directory.appendingPathComponent("custom-agy")
        try #"""
        #include <unistd.h>
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>
        #include <fcntl.h>
        int main(int argc, char **argv) {
            if (argc == 2 && strcmp(argv[1], "--version") == 0) { puts("\#(imageVersion)"); return 0; }
            const char *path = getenv("LOG_PATH"), *scenario = getenv("SCENARIO");
            FILE *log = fopen(path, "w");
            fprintf(log, "I1217 23:18:56.284591      82 server.go:3675] Starting language server process with pid %d\n", strcmp(scenario, "wrong-pid") == 0 ? 1 : getpid());
            if (strcmp(scenario, "foreign-start") == 0) {
                fprintf(log, "I1217 23:18:56.284591      82 server.go:3675] Starting language server process with pid %d\n", getpid() + 1);
            }
            fprintf(log, "I1217 23:18:56.286168      82 server.go:3751] Language server version: %s\n", getenv("SOURCE_VERSION"));
            fflush(log);
            if (strcmp(scenario, "multiple-handles") == 0) {
                FILE *other = fopen(path, "a");
                if (!other) return 1;
            }
            if (strcmp(scenario, "conflict") == 0 || strcmp(scenario, "duplicate-modern") == 0 || strcmp(scenario, "mixed-starts") == 0 || strcmp(scenario, "incomplete-log") == 0 || strcmp(scenario, "unrelated-log") == 0) {
                char second[4096]; snprintf(second, sizeof(second), "%s/antigravity-cli/log/cli-20261217_231857.log", getenv("ANTIGRAVITY_GEMINI_DIR"));
                FILE *other = fopen(second, "w");
                fprintf(other, "I1217 23:18:56.284591      82 server.go:3675] Starting language server process with pid %d\n", getpid() + (strcmp(scenario, "unrelated-log") == 0));
                if (strcmp(scenario, "incomplete-log") != 0) {
                    fprintf(other, "I1217 23:18:56.286168      82 server.go:3751] Language server version: 1.6.0\n");
                }
                if (strcmp(scenario, "duplicate-modern") == 0) {
                    fprintf(other, "I1217 23:18:56.286168      82 server.go:3751] Language server version: 1.6.0\n");
                }
                if (strcmp(scenario, "mixed-starts") == 0) {
                    fprintf(other, "I1217 23:18:56.284591      82 server.go:3675] Starting language server process with pid %d\n", getpid() + 1);
                    fprintf(other, "I1217 23:18:56.286168      82 server.go:3751] Language server version: 1.5.32\n");
                }
                fflush(other);
            }
            if (strcmp(scenario, "readonly") == 0) { fclose(log); log = fopen(path, "r"); }
            puts("ready"); fflush(stdout);
            sleep(60); return 0;
        }
        """#.write(to: source, atomically: true, encoding: .utf8)
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[ProcessRunner.self] = .liveValue
        } operation: {
            let build = try await ProcessRunner.liveValue.run("/usr/bin/clang", [source.path, "-o", executable.path], nil, 15)
            try #require(build.isSuccess, "\(build.stderrString)")
            let process = Process(), output = Pipe()
            process.executableURL = executable
            let id = UUID().uuidString
            process.arguments = ["--settings", #"{"altScreenMode":"always"}"#, "--model", "gemini-4-neon-high", "--mode", "plan", "--agent", "developer", "--conversation", id, "Do not replay this input"]
            process.environment = ["PATH": "/usr/bin:/bin", "SOURCE_VERSION": sourceVersion, "LOG_PATH": file.path, "SCENARIO": scenario, "ANTIGRAVITY_GEMINI_DIR": directory.path]
            process.standardOutput = output
            let exits = AsyncStream<Void>.makeStream()
            process.terminationHandler = { _ in exits.continuation.yield(())
                exits.continuation.finish()
            }
            try process.run()
            func stop() async {
                if process.isRunning {
                    process.terminate()
                }
                for await _ in exits.stream {
                    break
                }
            }
            do {
                let ready = try output.fileHandleForReading.read(upToCount: 6)
                try #require(ready == Data("ready\n".utf8))
                let pid = String(process.processIdentifier)
                let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
                if scenario == "shared-log" {
                    try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
                }
                if scenario == "acl-log" {
                    let acl = try await ProcessRunner.liveValue.run("/bin/chmod", ["+a", "everyone allow write", file.path], nil, 5)
                    try #require(acl.isSuccess, "\(acl.stderrString)")
                }
                if scenario == "wrong-root" {
                    try FileManager.default.moveItem(at: logs, to: directory.appendingPathComponent("elsewhere"))
                }
                if scenario == "stale-log" {
                    try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: file.path)
                }
                if scenario == "replaced-log" || scenario == "symlink" {
                    let old = directory.appendingPathComponent("original.log")
                    if scenario == "symlink" {
                        try FileManager.default.moveItem(at: file, to: old)
                        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: old)
                    } else {
                        try FileManager.default.removeItem(at: file)
                        try Self.header(pid: pid).write(to: file, atomically: true, encoding: .utf8)
                    }
                }
                // The native image is now unlinked or renamed to `.old`; disk version must not identify it.
                let diskVersion = scenario == "agentview" ? "1.5.32" : "1.6.0"
                if scenario == "renamed-legacy" {
                    let backup = directory.appendingPathComponent("custom-agy.1797925193560694000.old")
                    try FileManager.default.moveItem(at: executable, to: backup)
                    try "#!/bin/sh\nprintf '\(diskVersion)\\n'\n".write(to: executable, atomically: true, encoding: .utf8)
                    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
                } else if scenario != "unreplaced" {
                    try FileManager.default.removeItem(at: executable)
                    try "#!/bin/sh\nprintf '\(diskVersion)\\n'\n".write(to: executable, atomically: true, encoding: .utf8)
                    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
                }
                let invocation = try await WorkspaceAgentProcessClient.liveValue.invocation(pid, runtime)
                let migrates = ["legacy", "renamed-legacy", "unrelated-log", "multiple-handles"].contains(scenario)
                if scenario == "renamed-legacy" {
                    #expect(invocation.executable == executable.path)
                }
                #expect(invocation.version == diskVersion)
                #expect(invocation.processVersion == (scenario == "unreplaced" ? "1.6.0" : migrates || scenario == "agentview" ? sourceVersion : nil))
                #expect(AntigravityProcessVersionReader.version(processID: pid, runtimeID: "stale-runtime", configurationRoot: directory.path) == nil)
                let core = AntigravityPluginCore(sidecar: EchoPluginCore())
                if migrates {
                    let descriptor = try await core.recoveryDescriptor(sessionID: id, projectPath: directory.path, invocation: invocation)
                    #expect(descriptor.sourceProcessVersion == "1.5.32")
                    try await withDependencies {
                        $0[AntigravitySessionClient.self].verify = { root, savedID in
                            #expect(root == directory.path && savedID == id)
                        }
                    } operation: {
                        let saved = try JSONDecoder().decode(AgentResumeDescriptor.self, from: JSONEncoder().encode(descriptor))
                        let launch = try await core.commandForExitAndResume(saved)
                        if scenario == "renamed-legacy" {
                            #expect(launch.resume.command.command == executable.path)
                        }
                        #expect(launch.resume.command.args.contains("--no-server"))
                        #expect(launch.resume.command.args.contains(#"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#))
                        #expect(launch.resume.command.args.suffix(2) == ["--conversation", id])
                        #expect(launch.resume.command.args.contains("gemini-4-neon-high"))
                        #expect(launch.resume.command.args.contains("plan"))
                        #expect(launch.resume.command.args.contains("developer"))
                        #expect(!launch.resume.command.args.contains("Do not replay this input"))
                    }
                } else {
                    await #expect(throws: AgentResumeConfigurationError.self) {
                        try await core.recoveryDescriptor(sessionID: id, projectPath: directory.path, invocation: invocation)
                    }
                    for inheriting in [false, true] {
                        await #expect(throws: AgentResumeConfigurationError.self) {
                            try await core.validateFork(sessionID: id, projectPath: directory.path, locatingWith: invocation, inheriting: inheriting)
                        }
                    }
                }
                #expect(process.isRunning)
            } catch {
                await stop()
                throw error
            }
            await stop()
        }
    }
}
