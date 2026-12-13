import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityTests {
    private func row(_ index: Int, type: String, source: String = "MODEL", content: String = "", tools: [[String: String]] = []) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["step_index": index, "type": type, "source": source, "status": "DONE", "content": content, "tool_calls": tools, "created_at": "2026-12-01T09:27:26Z"])
    }

    @Test
    func inputUsesNativeStepAndExcludesGeneratedMetadata() throws {
        var parser = AntigravityWorkflowTranscript(nativeTurnID: "step-12")
        let line = try row(12, type: "USER_INPUT", source: "USER_EXPLICIT", content: "<USER_REQUEST>\nTask\n</USER_REQUEST>\n<ADDITIONAL_METADATA>private</ADDITIONAL_METADATA>")
        #expect(try parser.submittedTurnID(in: line) == "step-12")
        #expect(try parser.isTurnStart(line))
        #expect(try parser.submittedInput(in: line) == "Task")
        #expect(try parser.submittedTurnID(in: row(13, type: "USER_INPUT", source: "USER_IMPLICIT", content: "child")) == nil)
        #expect(try parser.submittedTurnID(in: row(14, type: "GENERIC", content: "tool result")) == nil)
    }

    @Test
    func finalAnswerNeedsMatchingStopAndTracksLastResponse() throws {
        var parser = AntigravityWorkflowTranscript(nativeTurnID: "step-0")
        _ = try parser.consume(row(0, type: "USER_INPUT", source: "USER_EXPLICIT", content: "Task"))
        _ = try parser.consume(row(1, type: "PLANNER_RESPONSE", content: "Proposal"))
        #expect(parser.recoveredCompletion == nil)
        #expect(parser.updateCandidate("Proposal") == .succeeded("Proposal"))
        _ = try parser.consume(row(2, type: "PLANNER_RESPONSE", content: "Working", tools: [["name": "run_command"]]))
        #expect(parser.recoveredCompletion == nil)
        _ = try parser.consume(row(3, type: "PLANNER_RESPONSE", content: "Final"))
        #expect(parser.recoveredCompletion == nil)
        #expect(parser.updateCandidate("Final") == .succeeded("Final"))
        _ = try parser.consume(row(4, type: "USER_INPUT", source: "USER_EXPLICIT", content: "Next task"))
        _ = try parser.consume(row(5, type: "PLANNER_RESPONSE", content: "Wrong turn"))
        #expect(parser.recoveredCompletion == .succeeded("Final"))
    }

    @Test
    func systemSDKInputDoesNotEndTheExplicitTurnOrBecomeASubmission() throws {
        var parser = AntigravityWorkflowTranscript(nativeTurnID: "step-0", candidate: "Final")
        _ = try parser.consume(row(0, type: "USER_INPUT", source: "USER_EXPLICIT", content: "Task"))
        let injection = try row(1, type: "USER_INPUT", source: "SYSTEM_SDK", content: "Injected context")
        #expect(try parser.submittedTurnID(in: injection) == nil)
        #expect(try parser.submittedInput(in: injection) == nil)
        _ = try parser.consume(row(1, type: "PLANNER_RESPONSE", content: "Proposal"))
        #expect(parser.updateCandidate("Proposal") == .succeeded("Proposal"))
        _ = try parser.consume(injection)
        #expect(parser.recoveredCompletion == nil)
        _ = parser.updateCandidate("Final")
        #expect(try parser.consume(row(2, type: "PLANNER_RESPONSE", content: "Final")) == .succeeded("Final"))
        _ = try parser.consume(row(3, type: "USER_INPUT", source: "USER_IMPLICIT", content: "Child"))
        _ = try parser.consume(row(4, type: "PLANNER_RESPONSE", content: "Child answer"))
        #expect(parser.updateCandidate("Child answer") == nil)
    }

    @Test
    func toolsExposeNamesWithoutArgumentsOrReasoning() throws {
        var parser = AntigravityWorkflowTranscript(nativeTurnID: "step-0")
        parser.captureActivity(aligningWith: [])
        _ = try parser.consume(row(0, type: "USER_INPUT", source: "USER_EXPLICIT", content: "Task"))
        _ = try parser.consume(row(1, type: "PLANNER_RESPONSE", content: "private", tools: [["name": "run_command", "args": "secret"], ["name": "read_file"]]))
        #expect(parser.activity.map(\.text) == ["Ran a command", "Read a file"])
        #expect(parser.activity.map(\.kind) == [.command, .file])
    }

    @Test
    func modelsUseNativeIDsAndRejectUnrecognizedCatalogs() throws {
        let models = try AntigravityPluginCore.parseModels("gemini-high\tGemini (High)\ngemini-low\tGemini (Low)\ngemini-high\tDuplicate\n")
        #expect(models.map(\.id) == ["gemini-low"])
        #expect(models.first?.name == "Gemini")
        #expect(models.first?.efforts == ["low", "high"])
        #expect(throws: AgentModelError.self) { try AntigravityPluginCore.parseModels("Log in first") }
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        #expect(core.modelSelection(lines: ["                 Gemini (High)"], models: models) == .init(model: "gemini-low", effort: "high"))
        #expect(core.modelSelection(lines: ["Switch to Gemini (High)"], models: models) == nil)
        #expect(core.supportsWorkflowCLI("1.5.18\n"))
        #expect(!core.supportsWorkflowCLI("1.6.0"))
    }

    @Test
    func resumeKeepsModelAndSafetyButNeverReplaysInput() async throws {
        let id = "11111111-1111-4111-8111-111111111111"
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: ["--model", "gemini-high", "--mode", "plan", "-r", id, "Do not replay"], configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": "/fixture/gemini"], version: "1.5.18")
        let descriptor = try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: invocation)
        try await withDependencies {
            $0[AntigravitySessionClient.self].verify = { root, actual in
                #expect(root == "/fixture/gemini" && actual == id)
            }
            $0[ProcessRunner.self].run = { command, args, env, _ in
                #expect(command == "/fixture/agy" && args == ["--version"])
                #expect(env?["ANTIGRAVITY_GEMINI_DIR"] == "/fixture/gemini")
                return .init(exitCode: 0, stdout: Data("1.5.18\n".utf8), stderr: Data())
            }
        } operation: {
            let launch = try await core.commandForResume(descriptor)
            #expect(launch.command.args == AntigravityPluginCore.terminalLaunchArguments + ["--model", "gemini-high", "--mode", "plan", "--conversation", id])
        }
        #expect(throws: AgentResumeConfigurationError.self) { try AntigravityPluginCore.capture(["--settings", "{\"secret\":1}"]) }
    }

    @Test("Automatic Resume accepts every supported patch version in either direction", arguments: [
        ("1.5.29", "1.5.30"),
        ("1.5.30", "1.5.29"),
        ("agy 1.5.0", "1.5.999"),
        ("1.5.999", "agy 1.5.0\n"),
    ])
    func automaticResumePatchCompatibility(recorded: String, current: String) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: [], version: recorded)
        let descriptor = try await core.recoveryDescriptor(sessionID: UUID().uuidString, projectPath: "/project", invocation: invocation)
        #expect(await core.automaticResumeUnavailableReason(descriptor, currentVersion: current) == nil)
    }

    @Test("Automatic Resume rejects unknown, unsupported and prerelease CLI versions", arguments: [
        (nil, "1.5.30"),
        ("1.5.29", nil),
        ("1.4.29", "1.5.30"),
        ("1.5.29", "1.6.0"),
        ("1.5.29", "2.5.30"),
        ("1.5.29", "1.5.30-beta"),
        ("1.5.29", "1.5.30+build"),
        ("1.5.29", "1.5"),
    ] as [(String?, String?)])
    func automaticResumeVersionGating(recorded: String?, current: String?) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: [], version: recorded)
        let descriptor = try await core.recoveryDescriptor(sessionID: UUID().uuidString, projectPath: "/project", invocation: invocation)
        #expect(await core.automaticResumeUnavailableReason(descriptor, currentVersion: current) != nil)
    }

    @Test("Patch compatibility never grants automatic recovery to unverified startup options")
    func automaticResumeNeedsVerifiedInvocation() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let descriptor = try await core.recoveryDescriptor(sessionID: UUID().uuidString, projectPath: "/project", invocation: nil)
        let reason = try #require(descriptor.automaticResumeUnavailableReason)
        #expect(await core.automaticResumeUnavailableReason(descriptor, currentVersion: "1.5.30") == reason)
    }

    @Test("Recovery keeps display-only settings without persisting arbitrary configuration")
    func resumeDisplaySettings() throws {
        let defaults = AntigravityPluginCore.terminalLaunchArguments
        #expect(try AntigravityPluginCore.capture(defaults + ["--continue"]) == defaults)
        let inline = ["--settings", #"{"altScreenMode":"never"}"#]
        #expect(try AntigravityPluginCore.capture(inline) == inline)
        #expect(try AntigravityPluginCore.capture([#"--settings={"altScreenMode":"default"}"#]) == ["--settings", #"{"altScreenMode":"default"}"#])
        for value in ["/private/settings.json", #"{"altScreenMode":"always","apiKey":"secret"}"#, #"{"altScreenMode":"unknown"}"#] {
            #expect(throws: AgentResumeConfigurationError.self) {
                try AntigravityPluginCore.capture(["--settings", value])
            }
        }
    }
}
