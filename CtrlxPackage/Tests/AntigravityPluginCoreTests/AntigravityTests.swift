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
        let injection = try row(2, type: "USER_INPUT", source: "SYSTEM_SDK", content: "Injected context")
        #expect(try parser.submittedTurnID(in: injection) == nil)
        #expect(try parser.submittedInput(in: injection) == nil)
        _ = try parser.consume(row(1, type: "PLANNER_RESPONSE", content: "Proposal"))
        #expect(parser.updateCandidate("Proposal") == .succeeded("Proposal"))
        _ = try parser.consume(injection)
        #expect(parser.recoveredCompletion == nil)
        _ = parser.updateCandidate("Final")
        #expect(try parser.consume(row(3, type: "PLANNER_RESPONSE", content: "Final")) == .succeeded("Final"))
        _ = try parser.consume(row(4, type: "USER_INPUT", source: "USER_IMPLICIT", content: "Child"))
        _ = try parser.consume(row(5, type: "PLANNER_RESPONSE", content: "Child answer"))
        #expect(parser.updateCandidate("Child answer") == nil)
    }

    @Test("R1/R2: AntigravityWorkflowTranscript rejects step gaps, misclassified records, and truncated content or tool calls while preserving thinking-only truncation")
    func transcriptRejectsStepGapsMisclassifiedRecordsAndTruncatedReplies() throws {
        // R1: Missing step 2 (0 -> 1 -> 3 -> 4) must not attribute step 3 to step-0.
        var gapParser = AntigravityWorkflowTranscript(nativeTurnID: "step-0", candidate: "Follow-up answer")
        _ = try gapParser.consume(row(0, type: "USER_INPUT", source: "USER_EXPLICIT", content: "Original"))
        _ = try gapParser.consume(row(1, type: "PLANNER_RESPONSE", content: "Original reply"))
        _ = try gapParser.consume(row(3, type: "PLANNER_RESPONSE", content: "Follow-up answer"))
        _ = try gapParser.consume(row(4, type: "USER_INPUT", source: "USER_EXPLICIT", content: "Next"))
        #expect(gapParser.recoveredCompletion == nil)

        // R1: Missing step right before closing USER_INPUT (0 -> 1 -> 3) also invalidates step-0.
        var closingGapParser = AntigravityWorkflowTranscript(nativeTurnID: "step-0", candidate: "Original reply")
        _ = try closingGapParser.consume(row(0, type: "USER_INPUT", source: "USER_EXPLICIT", content: "Original"))
        _ = try closingGapParser.consume(row(1, type: "PLANNER_RESPONSE", content: "Original reply"))
        _ = try closingGapParser.consume(row(3, type: "USER_INPUT", source: "USER_EXPLICIT", content: "Next"))
        #expect(closingGapParser.recoveredCompletion == nil)

        // R1: Unknown record type or USER_* source on non-input fails closed.
        for badRow in [
            try row(2, type: "UNKNOWN_RECORD", source: "MODEL", content: "opaque"),
            try row(2, type: "GENERIC", source: "USER_EXPLICIT", content: "misclassified"),
        ] {
            var badTypeParser = AntigravityWorkflowTranscript(nativeTurnID: "step-0", candidate: "Follow-up")
            _ = try badTypeParser.consume(row(0, type: "USER_INPUT", source: "USER_EXPLICIT", content: "Original"))
            _ = try badTypeParser.consume(row(1, type: "PLANNER_RESPONSE", content: "First"))
            _ = try badTypeParser.consume(badRow)
            _ = try badTypeParser.consume(row(3, type: "PLANNER_RESPONSE", content: "Follow-up"))
            #expect(badTypeParser.recoveredCompletion == nil)
        }

        // R2: Truncated content or tool_calls never yields a completion; truncated tool_calls records execution evidence.
        for field in ["content", "tool_calls"] {
            var truncatedParser = AntigravityWorkflowTranscript(nativeTurnID: "step-0", candidate: "Partial")
            _ = try truncatedParser.consume(row(0, type: "USER_INPUT", source: "USER_EXPLICIT", content: "Task"))
            let truncatedLine = try JSONSerialization.data(withJSONObject: [
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "source": "MODEL",
                "status": "DONE",
                "content": "Partial",
                "tool_calls": [],
                "truncated_fields": [field],
            ])
            #expect(try truncatedParser.consume(truncatedLine) == nil)
            #expect(truncatedParser.recoveredCompletion == nil)
            #expect(truncatedParser.recordedExecutionActivity == (field == "tool_calls"))
        }

        // R2 preserved path: thinking-only truncation still produces a valid completion.
        var thinkingParser = AntigravityWorkflowTranscript(nativeTurnID: "step-0", candidate: "Complete")
        _ = try thinkingParser.consume(row(0, type: "USER_INPUT", source: "USER_EXPLICIT", content: "Task"))
        let thinkingLine = try JSONSerialization.data(withJSONObject: [
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "source": "MODEL",
            "status": "DONE",
            "content": "Complete",
            "tool_calls": [],
            "truncated_fields": ["thinking"],
        ])
        #expect(try thinkingParser.consume(thinkingLine) == .succeeded("Complete"))
        #expect(thinkingParser.recoveredCompletion == .succeeded("Complete"))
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
        #expect(core.supportsWorkflowCLI("1.6.0"))
        #expect(!core.supportsWorkflowCLI("1.7.0"))
    }

    @Test
    func resumeKeepsModelAndSafetyButNeverReplaysInput() async throws {
        let id = "11111111-1111-4111-8111-111111111111"
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: ["--model", "gemini-high", "--mode", "plan", "-r", id, "Do not replay"], configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": "/fixture/gemini"], version: "1.5.18", processVersion: "1.5.18")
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
        ("1.5.32", "1.6.0"),
        ("1.6.0", "1.6.999"),
        ("agy 1.6.1", "1.5.32"),
    ])
    func automaticResumePatchCompatibility(recorded: String, current: String) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let arguments = recorded.contains("1.6.") ? ["--no-server", "--settings", #"{"agentViewOnStart":false}"#] : []
        let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: arguments, version: recorded, processVersion: recorded)
        let descriptor = try await core.recoveryDescriptor(sessionID: UUID().uuidString, projectPath: "/project", invocation: invocation)
        #expect(await core.automaticResumeUnavailableReason(descriptor, currentVersion: current) == nil)
    }

    @Test("Automatic Resume rejects unknown, unsupported and prerelease CLI versions", arguments: [
        (nil, "1.5.30"),
        ("1.5.29", nil),
        ("1.4.29", "1.5.30"),
        ("1.5.29", "1.7.0"),
        ("1.5.29", "2.5.30"),
        ("1.5.29", "1.5.30-beta"),
        ("1.5.29", "1.5.30+build"),
        ("1.5.29", "1.5"),
        ("1.6.0", "1.6.1-beta"),
        ("1.6.0", "1.6.1+build"),
    ] as [(String?, String?)])
    func automaticResumeVersionGating(recorded: String?, current: String?) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let arguments = (recorded == nil || recorded?.contains("1.5.") == false) ? ["--no-server", "--settings", #"{"agentViewOnStart":false}"#] : []
        let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: arguments, version: recorded, processVersion: recorded)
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

    @Test(arguments: [("1.5.32", "1.6.0"), ("1.6.0", "1.6.1"), ("1.6.0", "1.5.32")])
    func resumeSelectsStandaloneArgumentsForTheCurrentExecutable(versions: (String, String)) async throws {
        let (recorded, current) = versions
        let core = AntigravityPluginCore(sidecar: EchoPluginCore()), id = UUID().uuidString
        let arguments = (recorded.hasPrefix("1.6.") ? ["--no-server", "--settings", #"{"agentViewOnStart":false}"#] : []) + ["--model", "fixture-low", "--mode", "plan", "--conversation", id, "Never replay this prompt"]
        let descriptor = try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: .init(executable: "/fixture/agy", arguments: arguments, version: recorded, processVersion: recorded))
        try await withDependencies {
            $0[AntigravitySessionClient.self].verify = { _, actual in #expect(actual == id) }
            $0[ProcessRunner.self].run = { _, args, _, _ in
                #expect(args == ["--version"])
                return .init(exitCode: 0, stdout: Data((current + "\n").utf8), stderr: Data())
            }
        } operation: {
            let launch = try await core.commandForExitAndResume(descriptor)
            #expect(launch.resume.command.args.filter { $0 == "--no-server" }.count == (current.hasPrefix("1.6.") ? 1 : 0))
            #expect(launch.resume.command.args.suffix(2) == ["--conversation", id])
            #expect(launch.resume.command.args.contains("fixture-low") && launch.resume.command.args.contains("plan"))
            #expect(!launch.resume.command.args.contains("Never replay this prompt"))
        }
    }

    @Test(arguments: ["1.6.0", "agy 1.6.1\n"], [nil, "1.6.0"] as [String?])
    func nativeForkSupportsStandalone16(version: String, sourceVersion: String?) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore()), parent = UUID().uuidString, child = UUID().uuidString
        let source = AgentResumeInvocation(executable: "/fixture/agy", arguments: ["--no-server", "--settings", #"{"agentViewOnStart":false}"#, "--mode", "plan"], version: sourceVersion)
        try await withDependencies {
            $0[AntigravitySessionClient.self].verify = { _, id in #expect([parent, child].contains(id)) }
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data(version.utf8), stderr: Data()) }
            $0[AntigravityACPClient.self].fork = { command, _, id, directory in
                #expect(command == "/fixture/agy" && id == parent && directory == "/project")
                return child
            }
        } operation: {
            let launch = try await core.commandForFork(sessionID: parent, projectPath: "/project", inheriting: source)
            #expect(launch.command.args.filter { $0 == "--no-server" }.count == 1)
            #expect(launch.command.args.suffix(2) == ["--conversation", child])
            #expect(launch.command.args.contains("plan"))
        }
    }

    @Test(arguments: ["1.7.0", "1.6.0-beta", "1.6.0+build", "unknown"])
    func resumeReportsUnsupportedVersionBeforeProducingALaunch(version: String) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore()), id = UUID().uuidString
        let descriptor = try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: .init(executable: "/fixture/agy", arguments: [], version: "1.5.32", processVersion: "1.5.32"))
        try await withDependencies {
            $0[AntigravitySessionClient.self].verify = { _, _ in }
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data(version.utf8), stderr: Data()) }
        } operation: {
            do {
                _ = try await core.commandForExitAndResume(descriptor)
                Issue.record("An unsupported CLI must not produce a restart launch")
            } catch {
                #expect(error.localizedDescription.contains(version))
            }
        }
    }

    @Test(arguments: [["--server"], ["agentview"], ["--hub"], ["--remote-agent"]])
    func sharedOrRemoteLaunchesDoNotBecomeStandaloneRecovery(arguments: [String]) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        await #expect(throws: AgentResumeConfigurationError.self) {
            try await core.recoveryDescriptor(sessionID: UUID().uuidString, projectPath: "/project", invocation: .init(executable: "/fixture/agy", arguments: arguments, version: "1.6.0"))
        }
    }

    @Test
    func standaloneModePreservesSelectorsAndOnlyRejectsActualSubcommands() throws {
        let args = ["--agent", "server", "--no-server", "--model", "agentview"]
        #expect(try AntigravityPluginCore.capture(args).suffix(args.count) == args[...])
        #expect(try AntigravityPluginCore.standaloneArguments(args, version: "1.5.32") == ["--agent", "server", "--model", "agentview"])
        let standalone = try AntigravityPluginCore.standaloneArguments(args, version: "1.6.0")
        #expect(standalone == ["--no-server", "--settings", #"{"agentViewOnStart":false}"#, "--agent", "server", "--model", "agentview"])
        #expect(try AntigravityPluginCore.standaloneArguments(standalone, version: "1.6.1") == standalone)
        #expect(try AntigravityPluginCore.standaloneArguments(standalone, version: "1.5.32") == ["--agent", "server", "--model", "agentview"])
        #expect(throws: AgentResumeConfigurationError.self) { try AntigravityPluginCore.capture(["--", "server"]) }
        #expect(throws: AgentResumeConfigurationError.self) { try AntigravityPluginCore.capture(["--no-server", "agentview"]) }
    }

    @Test("Recovery keeps display-only settings without persisting arbitrary configuration")
    func resumeDisplaySettings() throws {
        let defaults = AntigravityPluginCore.terminalLaunchArguments
        #expect(defaults == ["--settings", #"{"altScreenMode":"always","showFeedbackSurvey":false}"#])
        #expect(try AntigravityPluginCore.capture(defaults + ["--continue"]) == defaults)
        let inline = ["--settings", #"{"altScreenMode":"never"}"#]
        #expect(try AntigravityPluginCore.capture(inline) == inline)
        #expect(try AntigravityPluginCore.capture(["--settings", #"{"altScreenMode":"always","agentViewOnStart":false}"#]).count == 2)
        #expect(try AntigravityPluginCore.capture(["--settings", #"{"altScreenMode":"always","agentViewOnStart":false,"showFeedbackSurvey":false}"#]).count == 2)
        #expect(try AntigravityPluginCore.capture(["--settings", #"{"altScreenMode":"never","showFeedbackSurvey":true}"#]) == ["--settings", #"{"altScreenMode":"never","showFeedbackSurvey":true}"#])
        #expect(try AntigravityPluginCore.capture([#"--settings={"altScreenMode":"default"}"#]) == ["--settings", #"{"altScreenMode":"default"}"#])
        for value in [
            "/private/settings.json",
            #"{"altScreenMode":"always","apiKey":"secret"}"#,
            #"{"altScreenMode":"unknown"}"#,
            #"{"agentViewOnStart":true}"#,
            #"{"agentViewOnStart":"false"}"#,
            #"{"showFeedbackSurvey":0}"#,
            #"{"showFeedbackSurvey":"false"}"#,
        ] {
            #expect(throws: AgentResumeConfigurationError.self) {
                try AntigravityPluginCore.capture(["--settings", value])
            }
        }
    }

    @Test("Resume defaults showFeedbackSurvey to false for legacy sources while preserving explicit overrides")
    func resumeFeedbackSurveyDefaultAndOverride() async throws {
        let id = "11111111-1111-4111-8111-111111111111"
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        for (sourceArgs, expectedSettings) in [
            (["--settings", #"{"altScreenMode":"never"}"#], #"{"altScreenMode":"never","showFeedbackSurvey":false}"#),
            (["--settings", #"{"altScreenMode":"never","showFeedbackSurvey":true}"#], #"{"altScreenMode":"never","showFeedbackSurvey":true}"#),
            (["--settings", #"{"showFeedbackSurvey":true}"#], #"{"altScreenMode":"always","showFeedbackSurvey":true}"#),
        ] {
            let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: sourceArgs, version: "1.5.32", processVersion: "1.5.32")
            let descriptor = try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: invocation)
            try await withDependencies {
                $0[AntigravitySessionClient.self].verify = { _, actual in #expect(actual == id) }
                $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.5.32\n".utf8), stderr: Data()) }
            } operation: {
                let launch = try await core.commandForResume(descriptor)
                #expect(launch.command.args == ["--settings", expectedSettings, "--conversation", id])
            }
        }
    }
}
