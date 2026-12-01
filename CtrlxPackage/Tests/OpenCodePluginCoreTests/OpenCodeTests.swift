import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import OpenCodePluginCore

struct OpenCodeTests {
    private func row(_ values: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: values)
    }

    @Test
    func durableResultsKeepTheirNativeUserAndSessionIdentity() throws {
        var parser = OpenCodeWorkflowTranscript(conversationID: "ses_native", nativeTurnID: "msg_user", candidate: "Final")
        _ = try parser.consume(row(["type": "session", "id": "ses_native", "version": 1]))
        let user = try row(["type": "user", "id": "msg_user", "sessionId": "ses_native", "content": "Exact task"])
        #expect(try parser.submittedTurnID(in: user) == "msg_user")
        #expect(try parser.submittedInput(in: user) == "Exact task")
        _ = try parser.consume(user)
        #expect(parser.recoveredCompletion == nil)
        _ = try parser.consume(row(["type": "result", "id": "msg_assistant", "sessionId": "ses_native", "parentId": "msg_other", "status": "succeeded", "content": "Wrong task"]))
        #expect(parser.recoveredCompletion == nil)
        _ = try parser.consume(row(["type": "result", "id": "msg_assistant", "sessionId": "ses_native", "parentId": "msg_user", "status": "succeeded", "content": "Final"]))
        #expect(parser.recoveredCompletion == .succeeded("Final"))
        #expect(parser.updateCandidate("Not on disk") == nil)
        #expect(parser.updateCandidate("") == .succeeded("Final"))
        _ = try parser.consume(row(["type": "user", "id": "msg_next", "sessionId": "ses_native", "content": "Next task"]))
        _ = try parser.consume(row(["type": "result", "sessionId": "ses_native", "parentId": "msg_next", "status": "succeeded", "content": "Next answer"]))
        #expect(parser.recoveredCompletion == .succeeded("Final"))
    }

    @Test
    func failuresAndForeignSessionHeadersCannotBecomeSuccess() throws {
        var parser = OpenCodeWorkflowTranscript(conversationID: "ses_native", nativeTurnID: "msg_user")
        #expect(throws: AgentResumeConfigurationError.self) { try parser.consume(row(["type": "session", "id": "ses_child", "version": 1])) }
        _ = try parser.consume(row(["type": "session", "id": "ses_native", "version": 1]))
        _ = try parser.consume(row(["type": "user", "id": "msg_user", "sessionId": "ses_native", "content": "Task"]))
        #expect(try parser.consume(row(["type": "result", "sessionId": "ses_native", "parentId": "msg_user", "status": "failed", "content": "API failed"])) == .failed("API failed"))
        #expect(parser.updateCandidate("An earlier answer") == .failed("API failed"))
    }

    @Test
    func modelCatalogUsesNativeVariantsAndRefusesMalformedOutput() throws {
        let text = "fixture/one\n{\n  \"id\": \"one\",\n  \"name\": \"Fixture One\",\n  \"variants\": {\"low\": {}, \"high\": {}}\n}\nfixture/two\n{\n  \"id\": \"two\",\n  \"name\": \"Fixture Two\"\n}\n"
        let models = try OpenCodePluginCore.parseModels(text)
        #expect(models.map(\.id) == ["fixture/one", "fixture/two"])
        #expect(models[0].efforts == ["default", "high", "low"])
        let core = OpenCodePluginCore(sidecar: EchoPluginCore())
        #expect(core.supportsWorkflowCLI("1.18.21\n"))
        #expect(!core.supportsWorkflowCLI("1.19.0"))
        #expect(core.modelSelection(lines: ["┃  Build · Fixture One Fixture · high"], models: models) == .init(model: "fixture/one", effort: "high"))
        #expect(core.modelSelection(lines: ["Select model", "Build · Fixture One Fixture"], models: models) == nil)
        #expect(throws: AgentModelError.self) { try OpenCodePluginCore.parseModels("Log in first") }
        #expect(throws: AgentModelError.self) { try OpenCodePluginCore.parseModels("fixture/one\n{\n") }
    }

    @Test
    func forkAndResumePreserveStorageWithoutReplayingInputOrSecrets() async throws {
        let core = OpenCodePluginCore(sidecar: EchoPluginCore())
        let invocation = AgentResumeInvocation(executable: "/fixture/opencode", arguments: ["/project", "--model", "fixture/one", "--auto", "--session", "ses_old", "--prompt", "Do not replay"], configurationRoots: ["OPENCODE_DB": "/data/custom.db", "OPENCODE_CONFIG_DIR": "/config", "XDG_STATE_HOME": "/state", "CODEX_HOME": "/unrelated"], version: "1.18.21")
        let descriptor = try await core.recoveryDescriptor(sessionID: "ses_native", projectPath: "/project", invocation: invocation)
        #expect(descriptor.arguments == ["--model", "fixture/one", "--auto"])
        #expect(descriptor.configurationRoots?["CODEX_HOME"] == nil)
        try await withDependencies {
            $0[ProcessRunner.self].run = { executable, args, env, _ in
                #expect(executable == "/fixture/opencode")
                #expect(env?["TMUX_PANE"] == "")
                #expect(env?["OPENCODE_DB"] == "/data/custom.db")
                let output = args == ["--version"] ? "1.18.21\n" : #"{"info":{"id":"ses_native","directory":"/project"}}"#
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
        } operation: {
            let resume = try await core.commandForResume(descriptor)
            #expect(resume.command.args == ["--model", "fixture/one", "--auto", "--session", "ses_native"])
            #expect(resume.command.env["XDG_STATE_HOME"] == "/state")
            let fork = try await core.commandForFork(sessionID: "ses_native", projectPath: "/project", locatingWith: invocation)
            #expect(fork.command.args == ["--session", "ses_native", "--fork"])
            await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForFork(sessionID: "ses_native", projectPath: "/new-worktree", locatingWith: invocation) }
            let inherited = try await core.commandForFork(sessionID: "ses_native", projectPath: "/project", inheriting: invocation)
            #expect(inherited.command.args == ["--model", "fixture/one", "--auto", "--session", "ses_native", "--fork"])
        }
        #expect(throws: AgentResumeConfigurationError.self) { try OpenCodePluginCore.configuration(["OPENAI_API_KEY": "private"]) }
        #expect(throws: AgentResumeConfigurationError.self) { try OpenCodePluginCore.capture(["--attach", "https://remote.example"]) }
        #expect(AgentForkSource.isValidSessionID("ses_native", pluginID: "opencode"))
        #expect(!AgentForkSource.isValidSessionID("ses_native", pluginID: "codex"))
        #expect(!AgentForkSource.isValidSessionID("ses_../../private", pluginID: "opencode"))
    }

    @Test
    func recoveryDescriptorsStillDecodeWithoutConfigurationRoots() throws {
        let original = AgentResumeDescriptor(pluginID: "opencode", sessionID: "ses_native", projectPath: "/project", configurationRoot: "/config", usesDefaultConfiguration: true)
        let data = try JSONEncoder().encode(original)
        let restored = try JSONDecoder().decode(AgentResumeDescriptor.self, from: data)
        #expect(restored.configurationRoots == nil)
        #expect(restored == original)
        #expect(try AgentModelTerminal.commandBytes("/models").last == 13)
        #expect(throws: AgentModelError.self) { try AgentModelTerminal.commandBytes("/models\nexit") }
    }

    @Test
    func modelDiscoveryUsesTheSourceDirectoryAndExactEnvironment() async throws {
        let core = OpenCodePluginCore(sidecar: EchoPluginCore())
        let invocation = AgentResumeInvocation(executable: "/fixture/opencode", arguments: [], version: "1.18.21")
        let context = AgentModelContext(invocation: invocation, environment: ["TMUX_PANE": "%1", "FIXTURE_KEY": "fixture-only"], directory: "/work with spaces")
        try await withDependencies {
            $0[ProcessRunner.self].runWithExactEnvironment = { executable, args, env, _, budget, _ in
                #expect(executable == "/usr/bin/env")
                #expect(args == ["-C", "/work with spaces", "/fixture/opencode", "models", "--pure", "--verbose"])
                #expect(env == ["TMUX_PANE": "", "FIXTURE_KEY": "fixture-only"])
                #expect(budget == 8 * 1_024 * 1_024)
                return .init(exitCode: 0, stdout: Data("fixture/test\n{\n  \"id\": \"test\",\n  \"name\": \"Fixture\"\n}\n".utf8), stderr: Data())
            }
        } operation: {
            let models = try await core.modelOptions(context)
            #expect(models.map(\.id) == ["fixture/test"])
        }
    }
}
