import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

private actor AuthenticationSidecar: PluginCore {
    let command: String
    init(command: String = "/fixture/agy") {
        self.command = command
    }

    func initialize(_: PluginEnv, host _: any PluginHost) { }
    func handleIngress(_: IngressFrame) -> PluginEvent? {
        nil
    }

    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
    func refreshProjects() { }
    func commandForLaunch(projectPath _: String) -> LaunchCommand? {
        .init(command: command, args: AntigravityPluginCore.terminalLaunchArguments + ["--mode", "plan"], env: [:])
    }

    func install(configRoot _: String?) -> InstallResult {
        .alreadyInstalled
    }

    func uninstall(configRoot _: String?) { }
    func installStatus(configRoot _: String?) -> PluginInstallStatus {
        .installed(version: "fixture")
    }

    func applySettings(_: Data) -> SettingsResult {
        .applied
    }

    func shutdown() { }
}

struct AntigravityAuthenticationTests {
    @Test("Configured PATH commands and absolute paths use the same executable for probe and launch", arguments: ["custom-agy", "agy", "absolute", "missing-agy"])
    func launchResolvesConfiguredCommand(command: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-path-\(UUID())/bin with spaces")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        for name in ["custom-agy", "agy"] {
            let path = root.appendingPathComponent(name)
            try Data("#!/bin/sh\n[ \"$1\" = --version ] || exit 99\nprintf '1.6.0\\n'\n".utf8).write(to: path)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        }
        let configured = command == "absolute" ? root.appendingPathComponent("custom-agy").path : command
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[ProcessRunner.self] = .liveValue
            $0[AgentResumeExecutableClient.self] = .liveValue
            $0[LoginShellPath.self].resolve = { root.path + ":/usr/bin:/bin" }
        } operation: {
            let core = AntigravityPluginCore(sidecar: AuthenticationSidecar(command: configured))
            if command == "missing-agy" {
                await #expect(throws: ProcessRunnerError.self) {
                    try await core.commandForLaunch(projectPath: "/project", providerID: "cli")
                }
            } else {
                let launch = try #require(try await core.commandForLaunch(projectPath: "/project", providerID: "cli"))
                #expect(launch.command == root.appendingPathComponent(command == "absolute" ? "custom-agy" : command).path)
                #expect(launch.args.contains("plan") && launch.args.contains("--no-server"))
            }
        }
    }

    @Test(arguments: ["1.5.32", "1.6.0"])
    func launchSelectsStandaloneModeWithoutChanging15(version: String) async throws {
        try await withDependencies {
            $0[ProcessRunner.self].run = { executable, args, environment, _ in
                #expect(executable == "/fixture/agy" && args == ["--version"])
                #expect(environment?["TMUX_PANE"] == "")
                return .init(exitCode: 0, stdout: Data(version.utf8), stderr: Data())
            }
        } operation: {
            let core = AntigravityPluginCore(sidecar: AuthenticationSidecar())
            let command = try #require(try await core.commandForLaunch(projectPath: "/project", providerID: "cli"))
            #expect(command.args.filter { $0 == "--no-server" }.count == (version == "1.6.0" ? 1 : 0))
            #expect(command.args.contains("plan"))
            let settings = try #require(command.args.first { $0.hasPrefix("{") })
            #expect(AntigravityPluginCore.safeInlineSettings(settings)?["agentViewOnStart"] as? Bool == (version == "1.6.0" ? false : nil))
            #expect(AntigravityPluginCore.safeInlineSettings(settings)?["showFeedbackSurvey"] as? Bool == false)
        }
    }

    @Test("ADC uses the native credential resolver and preserves only credential locations on Resume and Fork")
    func adcAuthentication() async throws {
        try await withDependencies {
            $0[SecretsService.self].loadSecret = { _ in Issue.record("ADC must not load a Gemini key")
                return nil
            }
            $0[AntigravitySessionClient.self].verify = { _, _ in }
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.5.27".utf8), stderr: Data()) }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in "22222222-2222-4222-8222-222222222222" }
        } operation: {
            let core = AntigravityPluginCore(sidecar: AuthenticationSidecar())
            let launch = try #require(try await core.commandForLaunch(projectPath: "/project", providerID: "adc"))
            #expect(launch.env["AGY_ADC_AUTH"] == "true")
            #expect(launch.unsetEnvironment.contains("GEMINI_API_KEY"))
            #expect(launch.args.contains(#"{"altScreenMode":"always","modelProvider":"","showFeedbackSurvey":false}"#))
            let source = AgentResumeInvocation(executable: "/fixture/agy", arguments: launch.args, configurationRoots: ["GOOGLE_APPLICATION_CREDENTIALS": "/private/adc.json", "XDG_CONFIG_HOME": "/private/config"], providerID: "adc", version: "1.5.27", processVersion: "1.5.27")
            let id = "11111111-1111-4111-8111-111111111111"
            let descriptor = try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: source)
            let resume = try await core.commandForResume(descriptor)
            #expect(resume.command.env["GOOGLE_APPLICATION_CREDENTIALS"] == "/private/adc.json")
            #expect(resume.command.env["AGY_ADC_AUTH"] == "true")
            let fork = try await core.commandForFork(sessionID: id, projectPath: "/project", inheriting: source)
            #expect(fork.command.env["GOOGLE_APPLICATION_CREDENTIALS"] == "/private/adc.json")
            #expect(fork.command.env["AGY_ADC_AUTH"] == "true")
            #expect(fork.command.unsetEnvironment.contains("GEMINI_API_KEY"))
        }
    }

    @Test("Model discovery uses the running Agent's authentication without adopting a rotated key")
    func modelDiscoveryAuthentication() async throws {
        try await withDependencies {
            $0[ProcessRunner.self].runWithExactEnvironment = { executable, arguments, environment, timeout, limit, input in
                #expect(executable == "/fixture/agy")
                #expect(arguments == ["--settings", #"{"modelProvider":"gemini"}"#, "models"])
                #expect(environment["GEMINI_API_KEY"] == "running-key")
                #expect(environment["TMUX_PANE"] == "")
                #expect(timeout == 15 && limit > 0 && input == nil)
                return .init(exitCode: 0, stdout: Data("fixture\tFixture\n".utf8), stderr: Data())
            }
            $0[SecretsService.self].loadSecret = { _ in
                Issue.record("Running model discovery must not load another authentication key")
                return "rotated-key"
            }
        } operation: {
            let core = AntigravityPluginCore(sidecar: AuthenticationSidecar())
            let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: [], providerID: "gemini", version: "1.5.27", processVersion: "1.5.27")
            let models = try await core.modelOptions(.init(invocation: invocation, environment: ["GEMINI_API_KEY": "running-key"], directory: "/project"))
            #expect(models.map(\.id) == ["fixture"])
            await #expect(throws: AgentModelError.self) {
                try await core.modelOptions(.init(invocation: invocation, environment: [:], directory: "/project"))
            }
        }
    }

    @Test("Model discovery preserves source environment omissions and explicit credentials", arguments: ["adc-default", "adc-file", "cli", "implicit-native"])
    func modelDiscoveryEnvironment(_ mode: String) async throws {
        let adc = mode == "adc-default" || mode == "adc-file"
        let implicitNative = mode == "implicit-native"
        var source = ["PATH": "/fixture/bin:/usr/bin", "HOME": "/fixture/agent-home", "XDG_CONFIG_HOME": "/fixture/agent-config"]
        if mode == "adc-file" || !adc {
            source["GOOGLE_APPLICATION_CREDENTIALS"] = "/fixture/agent-adc.json"
        }
        if adc {
            source["GEMINI_API_KEY"] = "unused-source-key"
        }
        var expected = source
        expected["TMUX_PANE"] = ""
        if adc {
            expected["AGY_ADC_AUTH"] = "true"
            expected.removeValue(forKey: "GEMINI_API_KEY")
        }
        let expectedEnvironment = expected
        let sourceEnvironment = source
        let expectedArgs = implicitNative ? ["models"] : ["--settings", #"{"modelProvider":""}"#, "models"]
        try await withDependencies {
            $0[ProcessRunner.self].run = { _, _, _, _ in
                Issue.record("Model discovery must not merge the Host's environment")
                return .init(exitCode: 0, stdout: Data("host\tHost credential catalog\n".utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { executable, arguments, environment, _, _, _ in
                #expect(executable == "/fixture/agy")
                #expect(environment == expectedEnvironment)
                #expect(arguments == expectedArgs)
                return .init(exitCode: 0, stdout: Data("source\tSource credential catalog\n".utf8), stderr: Data())
            }
        } operation: {
            let core = AntigravityPluginCore(sidecar: AuthenticationSidecar())
            let providerID: String? = adc ? "adc" : (implicitNative ? nil : "cli")
            let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: [], providerID: providerID, version: "1.5.27", processVersion: "1.5.27")
            let models = try await core.modelOptions(.init(invocation: invocation, environment: sourceEnvironment, directory: "/fixture/project"))
            #expect(models.map(\.id) == ["source"])
        }
    }

    @Test("Real discovery children keep a missing ADC selector absent and preserve an explicit source path", arguments: [false, true])
    func modelDiscoveryActualChild(_ explicitCredentials: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-model-env-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("agy")
        try Data("""
        #!/bin/sh
        selector=absent
        if [ -n "$GOOGLE_APPLICATION_CREDENTIALS" ]; then
          selector=inherited
          if [ "$GOOGLE_APPLICATION_CREDENTIALS" = /fixture/source-adc.json ]; then selector=source; fi
        fi
        printf 'fixture\\t%s\\n' "$selector"
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        var environment = ["PATH": "/usr/bin:/bin", "HOME": root.path]
        if explicitCredentials {
            environment["GOOGLE_APPLICATION_CREDENTIALS"] = "/fixture/source-adc.json"
        }
        let sourceEnvironment = environment
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[ProcessRunner.self] = .liveValue
        } operation: {
            let core = AntigravityPluginCore(sidecar: AuthenticationSidecar())
            let invocation = AgentResumeInvocation(executable: executable.path, arguments: [], providerID: "adc", version: "1.5.27", processVersion: "1.5.27")
            let models = try await core.modelOptions(.init(invocation: invocation, environment: sourceEnvironment, directory: root.path))
            #expect(models.map(\.name) == [explicitCredentials ? "source" : "absent"])
        }
    }

    @Test("Failed or truncated discovery never exposes a partial model catalog", arguments: [false, true])
    func modelDiscoveryRejectsIncompleteOutput(_ truncated: Bool) async {
        await withDependencies {
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                .init(exitCode: truncated ? 0 : 1, stdout: Data("partial\tPartial catalog\n".utf8), stderr: Data(), outputTruncated: truncated)
            }
        } operation: {
            let core = AntigravityPluginCore(sidecar: AuthenticationSidecar())
            let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: [], providerID: "adc", version: "1.5.27", processVersion: "1.5.27")
            await #expect(throws: AgentModelError.self) {
                try await core.modelOptions(.init(invocation: invocation, environment: [:], directory: "/fixture/project"))
            }
        }
    }

    @Test("Native authentication injects keys only into the process environment")
    func launchAndMissingCredentials() async throws {
        try await withDependencies {
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.5.27".utf8), stderr: Data()) }
        } operation: {
            let core = AntigravityPluginCore(sidecar: AuthenticationSidecar())
            await #expect(throws: AgentProviderError.self) {
                try await core.commandForLaunch(projectPath: "/project", providerID: "gemini")
            }
            @Dependency(SecretsService.self) var secrets
            try await secrets.storeSecret("fixture-private-key", AntigravityAuthentication.geminiKeychainAccount)
            let launch = try #require(try await core.commandForLaunch(projectPath: "/project", providerID: "gemini"))
            #expect(launch.env["GEMINI_API_KEY"] == "fixture-private-key")
            #expect(launch.env[AgentProviderEnvironment.markerKey] == "gemini")
            #expect(!launch.args.joined().contains("fixture-private-key"))
            #expect(launch.args.contains(#"{"altScreenMode":"always","modelProvider":"gemini","showFeedbackSurvey":false}"#))
            #expect(launch.args.suffix(2) == ["--mode", "plan"])
            let native = try #require(try await core.commandForLaunch(projectPath: "/project", providerID: "cli"))
            #expect(native.env["GEMINI_API_KEY"] == nil)
            #expect(native.unsetEnvironment.contains("GEMINI_API_KEY"))
            // R04: Explicit legacy "cli" maps to Default Google and forces modelProvider="" to override persisted Gemini API config.
            #expect(native.args.contains(#"{"altScreenMode":"always","modelProvider":"","showFeedbackSurvey":false}"#))
            #expect(native.args.suffix(2) == ["--mode", "plan"])
            // AC-4: Unconfigured Auto launch (providerID == nil) falls back to Official Google default:
            // scrubs conflicting API/ADC env, tags google marker, and pins modelProvider="".
            let officialDefault = try #require(try await core.commandForLaunch(projectPath: "/project", providerID: nil))
            #expect(officialDefault.env[AgentProviderEnvironment.markerKey] == AntigravitySettings.builtInProviderID)
            #expect(officialDefault.unsetEnvironment.contains("GEMINI_API_KEY"))
            #expect(officialDefault.unsetEnvironment.contains("GOOGLE_API_KEY"))
            #expect(officialDefault.unsetEnvironment.contains("GOOGLE_GEMINI_BASE_URL"))
            #expect(officialDefault.unsetEnvironment.contains("AGY_ADC_AUTH"))
            #expect(officialDefault.args.contains(#"{"altScreenMode":"always","modelProvider":"","showFeedbackSurvey":false}"#))
            #expect(officialDefault.args.suffix(2) == ["--mode", "plan"])
            await #expect(throws: AgentProviderError.self) {
                try await core.commandForLaunch(projectPath: "/project", providerID: "arbitrary-endpoint")
            }
        }
    }

    @Test("Resume reloads a rotated key without persisting credentials or changing authentication")
    func resumeRotation() async throws {
        try await withDependencies {
            $0[SecretsService.self] = .inMemory()
            $0[AntigravitySessionClient.self].verify = { _, _ in }
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.5.27".utf8), stderr: Data()) }
        } operation: {
            @Dependency(SecretsService.self) var secrets
            try await secrets.storeSecret("first-key", AntigravityAuthentication.geminiKeychainAccount)
            let core = AntigravityPluginCore(sidecar: AuthenticationSidecar())
            let launch = try #require(try await core.commandForLaunch(projectPath: "/project", providerID: "gemini"))
            let invocation = AgentResumeInvocation(executable: launch.command, arguments: launch.args, providerID: "gemini", version: "1.5.27", processVersion: "1.5.27")
            let descriptor = try await core.recoveryDescriptor(sessionID: "11111111-1111-4111-8111-111111111111", projectPath: "/project", invocation: invocation)
            #expect(descriptor.providerID == "gemini")
            #expect(try !String(decoding: JSONEncoder().encode(descriptor), as: UTF8.self).contains("first-key"))
            try await secrets.storeSecret("rotated-key", AntigravityAuthentication.geminiKeychainAccount)
            let resumed = try await core.commandForResume(descriptor)
            #expect(resumed.command.env["GEMINI_API_KEY"] == "rotated-key")
            #expect(resumed.command.args.contains(#"{"altScreenMode":"always","modelProvider":"gemini","showFeedbackSurvey":false}"#))
            try await secrets.deleteSecret(AntigravityAuthentication.geminiKeychainAccount)
            await #expect(throws: AgentProviderError.self) { try await core.commandForResume(descriptor) }
        }
    }

    @Test("Fork validates credentials before mutating native history and preserves source authentication")
    func forkAuthentication() async throws {
        try await withDependencies {
            $0[SecretsService.self] = .inMemory()
            $0[AntigravitySessionClient.self].verify = { _, _ in }
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.5.27".utf8), stderr: Data()) }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in "22222222-2222-4222-8222-222222222222" }
        } operation: {
            let core = AntigravityPluginCore(sidecar: AuthenticationSidecar())
            let id = "11111111-1111-4111-8111-111111111111"
            let source = AgentResumeInvocation(executable: "/fixture/agy", arguments: ["--settings", #"{"altScreenMode":"always","modelProvider":"gemini"}"#], providerID: "gemini", version: "1.5.27", processVersion: "1.5.27")
            await #expect(throws: AgentProviderError.self) {
                try await core.validateFork(sessionID: id, projectPath: "/project", locatingWith: source, inheriting: false, targetProviderID: "gemini")
            }
            @Dependency(SecretsService.self) var secrets
            try await secrets.storeSecret("fork-key", AntigravityAuthentication.geminiKeychainAccount)
            let child = try await core.commandForFork(sessionID: id, projectPath: "/project", inheriting: source)
            #expect(child.command.env["GEMINI_API_KEY"] == "fork-key")
            #expect(child.command.env[AgentProviderEnvironment.markerKey] == "gemini")
            let native = try await core.commandForFork(sessionID: id, projectPath: "/project", targetProviderID: "cli", locatingWith: source)
            #expect(native.command.env["GEMINI_API_KEY"] == nil)
            #expect(native.command.args.contains(#"{"altScreenMode":"always","modelProvider":"","showFeedbackSurvey":false}"#))
        }
    }

    @Test("Unmanaged inline keys and arbitrary settings never become automatic recovery credentials")
    func unmanagedConfiguration() async throws {
        let core = AntigravityPluginCore(sidecar: AuthenticationSidecar())
        let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: ["--settings", #"{"modelProvider":"gemini"}"#], version: "1.5.27", processVersion: "1.5.27")
        let descriptor = try await core.recoveryDescriptor(sessionID: "11111111-1111-4111-8111-111111111111", projectPath: "/project", invocation: invocation)
        #expect(descriptor.automaticResumeUnavailableReason != nil)
        await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForResume(descriptor) }
        #expect(AntigravityPluginCore.safeInlineSettings(#"{"modelProvider":"other"}"#) == nil)
        #expect(AntigravityPluginCore.safeInlineSettings(#"{"modelProvider":"gemini","apiKey":"secret"}"#) == nil)
    }
}
