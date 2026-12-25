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

    @Test("Persisted updater .old descriptors resume and fork using the active sibling agy binary")
    func persistedUpdaterBackupDescriptorResolvesToActiveBinary() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-backup-resume-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let backup = directory.appendingPathComponent("agy.1797925193560694000.old")
        let active = directory.appendingPathComponent("agy")
        try Data("#!/bin/sh\n[ \"$1\" = --version ] || exit 99\nprintf '1.6.1\\n'\n".utf8).write(to: backup)
        try Data("#!/bin/sh\n[ \"$1\" = --version ] || exit 99\nprintf '1.6.3\\n'\n".utf8).write(to: active)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backup.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: active.path)

        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let parent = UUID().uuidString
        let child = UUID().uuidString
        let descriptor = AgentResumeDescriptor(
            pluginID: "antigravity", sessionID: parent, projectPath: directory.path,
            configurationRoot: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path,
            usesDefaultConfiguration: true, executable: backup.path, cliVersion: "1.6.1",
            sourceProcessVersion: "1.6.1", arguments: Self.standalone, automaticResumeUnavailableReason: nil
        )
        let source = AgentResumeInvocation(
            executable: backup.path, arguments: Self.standalone,
            version: "1.6.1", processVersion: "1.6.1"
        )
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[ProcessRunner.self] = .liveValue
            $0[AgentResumeExecutableClient.self] = .liveValue
            $0[AntigravitySessionClient.self].verify = { _, _ in }
            $0[AntigravityACPClient.self].fork = { command, _, _, _ in
                #expect(command == active.path)
                return child
            }
        } operation: {
            let resumed = try await core.commandForResume(descriptor)
            #expect(resumed.command.command == active.path)
            let forked = try await core.commandForFork(sessionID: parent, projectPath: directory.path, inheriting: source)
            #expect(forked.command.command == active.path)
        }
    }

    @Test("Explicit manual resume launches unverified Antigravity descriptors with guaranteed safe standalone display settings", arguments: ["1.6.1", "1.5.32"])
    func manualResumeGuaranteesSafeStandaloneSettings(targetVersion: String) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let id = UUID().uuidString
        let reconstructed = try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: nil)
        #expect(reconstructed.automaticResumeUnavailableReason == AntigravityPluginCore.unverifiedStartupOptionsReason)
        #expect(await core.automaticResumeUnavailableReason(reconstructed, currentVersion: targetVersion) != nil)
        #expect(await core.canManuallyResume(reconstructed, unavailableCaptureReason: AntigravityPluginCore.unverifiedStandaloneReason))
        #expect(await core.allowsHistoryRecovery(unavailableCaptureReason: nil))
        #expect(await core.allowsHistoryRecovery(unavailableCaptureReason: AntigravityPluginCore.unverifiedStandaloneReason))

        // Strict automatic / exit-and-resume path remains refused.
        await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForResume(reconstructed) }
        await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForExitAndResume(reconstructed) }

        // Even if an unverified descriptor carried altScreenMode:never or showFeedbackSurvey:true,
        // manual resume explicitly overrides display settings safely.
        let unsafeDisplay = AgentResumeDescriptor(
            pluginID: "antigravity",
            sessionID: id,
            projectPath: "/project",
            configurationRoot: "/fixture/.gemini",
            usesDefaultConfiguration: false,
            executable: "/fixture/agy",
            cliVersion: nil,
            sourceProcessVersion: nil,
            arguments: ["--settings", #"{"altScreenMode":"never","showFeedbackSurvey":true}"#, "--model", "gemini-4-neon-low"],
            automaticResumeUnavailableReason: AntigravityPluginCore.unverifiedStartupOptionsReason
        )
        try await withDependencies {
            $0[AntigravitySessionClient.self].verify = { _, actual in #expect(actual == id) }
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data(targetVersion.utf8), stderr: Data()) }
        } operation: {
            let launch = try await core.commandForManualResume(unsafeDisplay)
            let is16 = targetVersion.hasPrefix("1.6.")
            #expect(launch.command.args.contains("--no-server") == is16)
            #expect(launch.command.args.suffix(4) == ["--model", "gemini-4-neon-low", "--conversation", id])
            let settingsJSON = try #require(launch.command.args.first { $0.hasPrefix("{") })
            let settings = try #require(AntigravityPluginCore.safeInlineSettings(settingsJSON))
            #expect(settings["altScreenMode"] as? String == "always")
            #expect(settings["showFeedbackSurvey"] as? Bool == false)
            #expect((settings["agentViewOnStart"] as? Bool) == (is16 ? false : nil))
        }
    }

    @Test("Dangerous Antigravity capture configurations set blocksManualResume and remain blocked in manual resume")
    func dangerousCaptureRefusalsBlockManualResume() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let id = UUID().uuidString
        let blockedInvocations: [AgentResumeInvocation] = [
            .init(executable: "/fixture/agy", arguments: Self.standalone, configurationRoots: ["ANTIGRAVITY_APP_DATA_DIR": "/custom/app"], version: "1.6.0", processVersion: "1.6.0"),
            .init(executable: "/fixture/agy", arguments: ["--settings", #"{"apiKey":"raw-secret-must-not-leak"}"#], version: "1.6.0", processVersion: "1.6.0"),
            .init(executable: "/fixture/agy", arguments: ["server"], version: "1.6.0", processVersion: "1.6.0"),
            .init(executable: "/fixture/agy", arguments: ["agentview"], version: "1.6.0", processVersion: "1.6.0"),
            // Unmanaged Gemini key combined with unverified 1.6 launch must NOT degrade into unverifiedStandaloneReason.
            .init(executable: "/fixture/agy", arguments: ["--settings", #"{"modelProvider":"gemini"}"#], version: "1.6.0", processVersion: "1.6.0"),
            // Env-only unmanaged GEMINI_API_KEY (without inline modelProvider or CtrlX provider marker) must also be blocked.
            .init(executable: "/fixture/agy", arguments: [], version: "1.6.0", processVersion: "1.6.0", hasGeminiAPIKey: true),
            // Unknown providerID must be blocked immediately at capture.
            .init(executable: "/fixture/agy", arguments: Self.standalone, providerID: "unknown-provider", version: "1.6.0", processVersion: "1.6.0"),
            // Custom ANTIGRAVITY_GEMINI_DIR without verified standalone flags must not degrade to default ~/.gemini history recovery.
            .init(executable: "/fixture/agy", arguments: [], configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": "/custom/gemini"], version: "1.6.0", processVersion: "1.6.0"),
        ]
        for invocation in blockedInvocations {
            do {
                _ = try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: invocation)
                Issue.record("Expected dangerous invocation to be rejected")
            } catch let error as AgentResumeConfigurationError {
                #expect(error.blocksManualResume)
                #expect(!error.localizedDescription.contains("raw-secret-must-not-leak"))
                #expect(await !core.allowsHistoryRecovery(unavailableCaptureReason: error.localizedDescription))
            }
        }

        // Unmanaged Gemini key (inline or env-only) on a valid standalone launch returns a descriptor that blocks manual resume.
        let unmanaged = try await core.recoveryDescriptor(
            sessionID: id,
            projectPath: "/project",
            invocation: .init(executable: "/fixture/agy", arguments: ["--settings", #"{"modelProvider":"gemini"}"#], version: "1.5.32", processVersion: "1.5.32")
        )
        #expect(await !core.canManuallyResume(unmanaged, unavailableCaptureReason: nil))
        await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForManualResume(unmanaged) }

        let envOnlyUnmanaged = try await core.recoveryDescriptor(
            sessionID: id,
            projectPath: "/project",
            invocation: .init(executable: "/fixture/agy", arguments: Self.standalone, version: "1.6.0", processVersion: "1.6.0", hasGeminiAPIKey: true)
        )
        #expect(envOnlyUnmanaged.automaticResumeUnavailableReason != nil)
        #expect(await !core.canManuallyResume(envOnlyUnmanaged, unavailableCaptureReason: nil))
        await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForManualResume(envOnlyUnmanaged) }

        // CtrlX-managed Gemini provider with GEMINI_API_KEY remains allowed.
        let managedGemini = try await core.recoveryDescriptor(
            sessionID: id,
            projectPath: "/project",
            invocation: .init(executable: "/fixture/agy", arguments: Self.standalone, providerID: "gemini", version: "1.6.0", processVersion: "1.6.0", hasGeminiAPIKey: true)
        )
        #expect(managedGemini.automaticResumeUnavailableReason == nil)
        #expect(await core.canManuallyResume(managedGemini, unavailableCaptureReason: nil))

        // Unknown providerID on a persisted descriptor is blocked during pre-check without reaching authenticated().
        let unknownProvider = AgentResumeDescriptor(
            pluginID: "antigravity",
            sessionID: id,
            projectPath: "/project",
            configurationRoot: "/fixture/.gemini",
            usesDefaultConfiguration: false,
            executable: "/fixture/agy",
            arguments: Self.standalone,
            automaticResumeUnavailableReason: nil,
            providerID: "unknown-provider"
        )
        let unknownReason = try #require(await core.manualResumeUnavailableReason(unknownProvider, unavailableCaptureReason: nil))
        #expect(!unknownReason.contains("Choose Resume"))
        #expect(await !core.canManuallyResume(unknownProvider, unavailableCaptureReason: nil))
        await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForManualResume(unknownProvider) }

        // Tampered descriptor without automaticResumeUnavailableReason still fails independent safety checks.
        let tamperedUnmanaged = AgentResumeDescriptor(
            pluginID: "antigravity",
            sessionID: id,
            projectPath: "/project",
            configurationRoot: "/fixture/.gemini",
            usesDefaultConfiguration: false,
            executable: "/fixture/agy",
            arguments: ["--settings", #"{"modelProvider":"gemini"}"#],
            automaticResumeUnavailableReason: nil,
            providerID: "cli"
        )
        #expect(await !core.canManuallyResume(tamperedUnmanaged, unavailableCaptureReason: nil))
        await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForManualResume(tamperedUnmanaged) }

        // Legacy capture refusal strings also block canManuallyResume even on an older reconstructed descriptor.
        let legacyDescriptor = try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: nil)
        #expect(await !core.canManuallyResume(legacyDescriptor, unavailableCaptureReason: "Custom Antigravity app-data directories must be resumed in the terminal."))
        #expect(await !core.canManuallyResume(legacyDescriptor, unavailableCaptureReason: "A native subcommand must be restored in its own terminal: server"))
    }
}
