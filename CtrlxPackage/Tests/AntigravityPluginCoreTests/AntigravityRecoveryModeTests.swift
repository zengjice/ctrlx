import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityRecoveryModeTests {
    private static let standalone = ["--no-server", "--settings", #"{"agentViewOnStart":false}"#]

    @Test(arguments: [nil, "1.5.32", "1.6.0"] as [String?], [[], ["--no-server", "--settings", #"{"altScreenMode":"never"}"#]])
    func diskVersionCannotAuthorizeAnUnprovenSource(version: String?, arguments: [String]) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore()), id = UUID().uuidString
        let source = AgentResumeInvocation(executable: "/fixture/agy", arguments: arguments, version: version)
        try await withDependencies {
            $0[ProcessRunner.self].run = { _, _, _, _ in
                Issue.record("An unsafe source reached the later successful target-version probe")
                return .init(exitCode: 0, stdout: Data("1.6.0".utf8), stderr: Data())
            }
            $0[AntigravitySessionClient.self].verify = { _, _ in Issue.record("Unsafe source reached native history") }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in
                Issue.record("Unsafe source mutated native history")
                return UUID().uuidString
            }
        } operation: {
            await #expect(throws: AgentResumeConfigurationError.self) { try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: source) }
            for inherit in [true, false] {
                await #expect(throws: AgentResumeConfigurationError.self) { try await core.validateFork(sessionID: id, projectPath: "/project", locatingWith: source, inheriting: inherit) }
            }
            await #expect(throws: AgentForkPreflightError.self) { try await core.commandForFork(sessionID: id, projectPath: "/project", inheriting: source) }
            await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForFork(sessionID: id, projectPath: "/project", locatingWith: source) }
        }
    }

    @Test
    func savedDiskVersionDoesNotBecomeLegacyProcessEvidence() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let old = AgentResumeDescriptor(pluginID: "antigravity", sessionID: UUID().uuidString, projectPath: "/project", configurationRoot: "/fixture/.gemini", usesDefaultConfiguration: false, executable: "/fixture/agy", cliVersion: "1.5.32", automaticResumeUnavailableReason: nil)
        let decoded = try JSONDecoder().decode(AgentResumeDescriptor.self, from: JSONEncoder().encode(old))
        #expect(decoded.sourceProcessVersion == nil)
        #expect(await core.automaticResumeUnavailableReason(decoded, currentVersion: "1.5.32") != nil)
        await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForExitAndResume(decoded) }
        // Even a known running 1.6 source cannot gain 1.5 mode semantics from disk.
        await #expect(throws: AgentResumeConfigurationError.self) {
            try await core.recoveryDescriptor(sessionID: old.sessionID, projectPath: "/project", invocation: .init(executable: "/fixture/agy", arguments: [], version: "1.5.32", processVersion: "1.6.0"))
        }
    }

    @Test
    func provenLegacySourceSurvivesSerializationAndDiskUpgrade() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore()), id = UUID().uuidString
        let descriptor = try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: .init(executable: "/fixture/agy", arguments: [], version: "1.6.0", processVersion: "1.5.32"))
        let saved = try JSONDecoder().decode(AgentResumeDescriptor.self, from: JSONEncoder().encode(descriptor))
        #expect(saved.sourceProcessVersion == "1.5.32")
        #expect(await core.automaticResumeUnavailableReason(saved, currentVersion: "1.6.0") == nil)
        try await withDependencies {
            $0[AntigravitySessionClient.self].verify = { _, actual in #expect(actual == id) }
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.6.0".utf8), stderr: Data()) }
        } operation: {
            let launch = try await core.commandForExitAndResume(saved)
            #expect(launch.resume.command.args.contains("--no-server"))
        }
    }

    @Test(arguments: [
        [], ["--no-server"], ["--settings", #"{"agentViewOnStart":false}"#],
        standalone + ["--settings", #"{"altScreenMode":"never"}"#],
        standalone + ["--settings", #"{"showFeedbackSurvey":false}"#],
        ["--no-server", "--settings", #"{"agentViewOnStart":0}"#],
    ])
    func unverified16ModeCannotCaptureOrConsumeARecovery(arguments: [String]) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore()), id = UUID().uuidString
        await #expect(throws: AgentResumeConfigurationError.self) {
            try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: .init(executable: "/fixture/agy", arguments: arguments, version: "1.6.0"))
        }
        // Old descriptors must be rechecked even if they have no stored warning.
        let saved = AgentResumeDescriptor(pluginID: "antigravity", sessionID: id, projectPath: "/project", configurationRoot: "/fixture/.gemini", usesDefaultConfiguration: false, executable: "/fixture/agy", cliVersion: "1.6.0", arguments: arguments, automaticResumeUnavailableReason: nil)
        #expect(await core.automaticResumeUnavailableReason(saved, currentVersion: "1.6.1") != nil)
        await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForExitAndResume(saved) }
        await #expect(throws: AgentForkPreflightError.self) {
            try await core.commandForFork(sessionID: id, projectPath: "/project", inheriting: .init(executable: "/fixture/agy", arguments: arguments, version: "1.6.0"))
        }
    }

    @Test(arguments: [
        standalone,
        ["--no-server", "--settings", #"{"altScreenMode":"never"}"#, "--settings", #"{"agentViewOnStart":false}"#],
        ["--no-server", "--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#],
    ])
    func explicitStandaloneModeSurvives16PatchesAndDowngrade(arguments: [String]) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore()), id = UUID().uuidString
        let descriptor = try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: .init(executable: "/fixture/agy", arguments: arguments, version: "1.6.0"))
        for current in ["1.6.1", "1.5.32"] {
            #expect(await core.automaticResumeUnavailableReason(descriptor, currentVersion: current) == nil)
            try await withDependencies {
                $0[AntigravitySessionClient.self].verify = { _, actual in #expect(actual == id) }
                $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data(current.utf8), stderr: Data()) }
            } operation: {
                let launch = try await core.commandForExitAndResume(descriptor)
                #expect(launch.resume.command.args.suffix(2) == ["--conversation", id])
                let settings = try #require(launch.resume.command.args.first { $0.hasPrefix("{") })
                #expect(AntigravityPluginCore.safeInlineSettings(settings)?["showFeedbackSurvey"] as? Bool == false)
                #expect(AntigravityPluginCore.safeInlineSettings(settings)?["agentViewOnStart"] as? Bool == (current.hasPrefix("1.6.") ? false : nil))
            }
        }
    }

    @Test(arguments: [["--", "agentview"], ["--", "server"], standalone + ["--", "agentview"]])
    func separatorDoesNotGrantAGYSubcommandRecovery(arguments: [String]) throws {
        #expect(throws: AgentResumeConfigurationError.self) { try AntigravityPluginCore.capture(arguments) }
    }

    @Test
    func oldDescriptorWithoutVersionCannotGain16ModeAuthority() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let saved = AgentResumeDescriptor(pluginID: "antigravity", sessionID: UUID().uuidString, projectPath: "/project", configurationRoot: "/fixture/.gemini", usesDefaultConfiguration: false, executable: "/fixture/agy", automaticResumeUnavailableReason: nil)
        try await withDependencies {
            $0[AntigravitySessionClient.self].verify = { _, _ in }
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.6.0".utf8), stderr: Data()) }
        } operation: {
            await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForExitAndResume(saved) }
        }
    }

    @Test
    func sharedParserStillDiscardsPromptTextAfterTheSeparator() throws {
        #expect(try AgentResumeArguments.capture(["--", "server", "agentview"], values: [], flags: [], ignoredValues: [], ignoredFlags: []) == [])
        #expect(try AntigravityPluginCore.capture(["--agent", "server", "--model", "agentview"]).suffix(4) == ["--agent", "server", "--model", "agentview"])
    }
}
