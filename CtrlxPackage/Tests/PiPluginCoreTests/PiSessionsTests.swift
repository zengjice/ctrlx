import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import PiPluginCore

struct PiSessionsTests {
    @Test(arguments: ["default", "PI_CODING_AGENT_DIR", "PI_CODING_AGENT_SESSION_DIR"])
    func ordinaryForkLocatesSourceWithoutInheritingItsLaunch(environmentKey: String) async throws {
        let id = UUID().uuidString
        let directory = environmentKey == "default" ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".pi/agent/sessions").path : environmentKey == "PI_CODING_AGENT_DIR" ? "/profile/sessions" : "/profile"
        let core = withDependencies {
            $0[PiSessionClient.self].find = { requested, actual in
                #expect(requested == id && actual == directory)
                return .init(id: id, path: directory + "/source.jsonl", cwd: "/source", startupArguments: [])
            }
        } operation: { PiPluginCore(sidecar: EchoPluginCore()) }
        let invocation = AgentResumeInvocation(executable: "/source/bin/pi", arguments: [], configurationRoots: environmentKey == "default" ? [:] : [environmentKey: "/profile"])
        let fork = try await core.commandForFork(sessionID: id, projectPath: "/destination", locatingWith: invocation)
        #expect(fork.command.command == "pi")
        #expect(fork.command.args == ["--fork", directory + "/source.jsonl"])
        #expect(fork.command.env["PI_CODING_AGENT_DIR"] != "/profile")
    }

    @Test(arguments: ["node", "bun"])
    func javascriptRuntimesCannotBecomePiLaunchers(runtime: String) async throws {
        let core = PiPluginCore(sidecar: EchoPluginCore())
        let id = UUID().uuidString
        let invocation = AgentResumeInvocation(executable: "/runtime/" + runtime, arguments: [])
        await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForFork(sessionID: id, projectPath: "/source", inheriting: invocation) }
        await #expect(throws: AgentResumeConfigurationError.self) { try await core.recoveryDescriptor(sessionID: id, projectPath: "/source", invocation: invocation) }
        let old = AgentResumeDescriptor(pluginID: "pi", sessionID: id, projectPath: "/source", configurationRoot: "/profile", usesDefaultConfiguration: false, executable: invocation.executable, arguments: [], automaticResumeUnavailableReason: nil)
        await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForResume(old) }
    }

    @Test
    func customSessionDirectorySurvivesRecovery() async throws {
        let id = UUID().uuidString
        let core = withDependencies {
            $0[PiSessionClient.self].find = { requested, directory in
                #expect(requested == id && directory == "/custom/sessions")
                return .init(id: id, path: "/custom/sessions/source.jsonl", cwd: "/source", startupArguments: [])
            }
        } operation: { PiPluginCore(sidecar: EchoPluginCore()) }
        let invocation = AgentResumeInvocation(executable: "/bin/pi", arguments: [], configurationRoots: ["PI_CODING_AGENT_SESSION_DIR": "/custom/sessions"])
        let descriptor = try await core.recoveryDescriptor(sessionID: id, projectPath: "/source", invocation: invocation)
        #expect(descriptor.arguments == ["--session-dir", "/custom/sessions"])
        let resume = try await core.commandForResume(descriptor)
        #expect(resume.command.args == descriptor.arguments + ["--session", "/custom/sessions/source.jsonl"])
    }

    @Test
    func forkAndResumePreserveTheVerifiedSourceConfiguration() async throws {
        let id = UUID().uuidString
        let arguments = ["--model", "fixture/model", "--thinking", "high", "--skill", "/source/my-skill"]
        let core = withDependencies {
            $0[PiSessionClient.self].find = { requested, directory in
                #expect(requested == id)
                #expect(directory == "/profile/sessions")
                return .init(id: id, path: "/profile/sessions/source.jsonl", cwd: "/source", startupArguments: arguments)
            }
        } operation: { PiPluginCore(sidecar: EchoPluginCore()) }
        let invocation = AgentResumeInvocation(executable: "/source/bin/pi", arguments: [""], configurationRoots: ["PI_CODING_AGENT_DIR": "/profile"], version: "1.7.0")
        let fork = try await core.commandForFork(sessionID: id, projectPath: "/new-worktree", inheriting: invocation)
        #expect(fork.command.command == "/source/bin/pi")
        #expect(fork.command.args == arguments + ["--fork", "/profile/sessions/source.jsonl"])
        #expect(fork.command.env["PI_CODING_AGENT_DIR"] == "/profile")
        let descriptor = try await core.recoveryDescriptor(sessionID: id, projectPath: "/source", invocation: invocation)
        #expect(descriptor.automaticResumeUnavailableReason == nil)
        let resume = try await core.commandForResume(descriptor)
        #expect(resume.command.args == arguments + ["--session", "/profile/sessions/source.jsonl"])
        #expect(resume.command.command == "/source/bin/pi")
        #expect(await core.automaticResumeUnavailableReason(descriptor, currentVersion: "1.7.1") != nil)
    }

    @Test
    func unconfirmedStartupOptionsCannotBeSilentlyDroppedByFork() async throws {
        let core = withDependencies {
            $0[PiSessionClient.self].find = { id, _ in .init(id: id, path: "/source/session.jsonl", cwd: "/source", startupArguments: nil) }
        } operation: { PiPluginCore(sidecar: EchoPluginCore()) }
        await #expect(throws: AgentResumeConfigurationError.self) {
            try await core.commandForFork(sessionID: UUID().uuidString, projectPath: "/target")
        }
        let descriptor = try await core.recoveryDescriptor(sessionID: UUID().uuidString, projectPath: "/source", invocation: nil)
        await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForResume(descriptor) }
        #expect(throws: AgentResumeConfigurationError.self) { try PiPluginCore.capture(["--api-key", "never-persist-this"]) }
        #expect(try PiPluginCore.capture(["--session", "old", "--model", "fixture/test", "positional task"]) == ["--model", "fixture/test"])
    }

    @Test
    func nativeSessionHeaderAndLatestLaunchMetadataAreVerified() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-pi-session-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString
        let file = root.appendingPathComponent("session_\(id).jsonl")
        let header = "{\"type\":\"session\",\"version\":3,\"id\":\"\(id)\",\"cwd\":\"/source\"}\n"
        let first = #"{"type":"custom","customType":"ctrlx.launch","data":{"complete":true,"arguments":["--thinking","low"]}}"# + "\n"
        let filler = String(repeating: #"{"type":"custom","customType":"other","data":"padding"}"# + "\n", count: 40_000)
        let last = #"{"type":"custom","customType":"ctrlx.launch","data":{"complete":true,"arguments":["--thinking","high"]}}"# + "\n"
        try (header + first + filler + last + filler).write(to: file, atomically: true, encoding: .utf8)
        let session = try PiSessionClient.read(file: file, expectedID: id)
        #expect(session.startupArguments == ["--thinking", "high"])
        #expect(session.cwd == "/source")
        #expect(throws: AgentResumeConfigurationError.self) { try PiSessionClient.read(file: file, expectedID: UUID().uuidString) }
    }

    @Test
    func modelDiscoveryUsesStructuredMetadataAndCannotBindToTheLivePane() async throws {
        try await withDependencies {
            $0[ProcessRunner.self].runWithInput = { executable, arguments, environment, _, input in
                #expect(executable == "/bin/pi")
                #expect(arguments.contains("--no-session"))
                #expect(arguments.contains("--no-extensions"))
                #expect(environment?["TMUX_PANE"] == "")
                #expect(String(decoding: input, as: UTF8.self).contains("get_available_models"))
                let response = #"{"type":"response","id":"ctrlx-models","command":"get_available_models","success":true,"data":{"models":[{"provider":"local","id":"model:latest","reasoning":false}]}}"#
                return .init(exitCode: 0, stdout: Data(response.utf8), stderr: Data())
            }
        } operation: {
            let core = PiPluginCore(sidecar: EchoPluginCore())
            let models = try await core.modelOptions(.init(invocation: .init(executable: "/bin/pi", arguments: []), environment: ["TMUX_PANE": "%1"], directory: "/source"))
            #expect(models.map(\.id) == ["local/model:latest"])
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CTRLX_PI_UI_EVIDENCE"] != nil))
    func nativeFooterAndModelResponse() throws {
        let root = try URL(fileURLWithPath: #require(ProcessInfo.processInfo.environment["CTRLX_PI_UI_EVIDENCE"]))
        let models = try PiPluginCore.parseModels(String(contentsOf: root.appendingPathComponent("models.jsonl"), encoding: .utf8))
        let footer = try String(contentsOf: root.appendingPathComponent("model.txt"), encoding: .utf8).components(separatedBy: "\n")
        let core = PiPluginCore(sidecar: EchoPluginCore())
        #expect(core.modelSelection(lines: footer, models: models) == .init(model: "fixture/second", effort: nil))
    }

    @Test
    func launchModelArgumentsApplyProviderModelAndThinking() throws {
        let core = PiPluginCore(sidecar: EchoPluginCore())
        #expect(core.supportsLaunchModelSelection)
        let base = LaunchCommand(
            command: "pi",
            args: ["--session-dir", "/tmp/pi", "--provider", "old", "--model", "legacy", "--thinking", "low"]
        )
        let updated = try core.applyingLaunchModel(.init(model: "anthropic/claude-sonnet-4", effort: "high"), to: base)
        #expect(updated.args == ["--session-dir", "/tmp/pi", "--provider", "anthropic", "--model", "claude-sonnet-4", "--thinking", "high"])

        #expect(throws: AgentModelError.self) {
            try core.applyingLaunchModel(.init(model: "local-model", effort: nil), to: base)
        }
    }
}
