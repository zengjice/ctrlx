import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

private actor AuthenticationSidecar: PluginCore {
    func initialize(_: PluginEnv, host _: any PluginHost) { }
    func handleIngress(_: IngressFrame) -> PluginEvent? {
        nil
    }

    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
    func refreshProjects() { }
    func commandForLaunch(projectPath _: String) -> LaunchCommand? {
        .init(command: "/fixture/agy", args: AntigravityPluginCore.terminalLaunchArguments + ["--mode", "plan"], env: [:])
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
    @Test("Model discovery uses the running Agent's authentication without adopting a rotated key")
    func modelDiscoveryAuthentication() async throws {
        try await withDependencies {
            $0[ProcessRunner.self].run = { executable, arguments, environment, _ in
                #expect(executable == "/fixture/agy")
                #expect(arguments == ["--settings", #"{"modelProvider":"gemini"}"#, "models"])
                #expect(environment?["GEMINI_API_KEY"] == "running-key")
                #expect(environment?["TMUX_PANE"] == "")
                return .init(exitCode: 0, stdout: Data("fixture\tFixture\n".utf8), stderr: Data())
            }
            $0[SecretsService.self].loadSecret = { _ in
                Issue.record("Running model discovery must not load another authentication key")
                return "rotated-key"
            }
        } operation: {
            let core = AntigravityPluginCore(sidecar: AuthenticationSidecar())
            let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: [], providerID: "gemini", version: "1.5.27")
            let models = try await core.modelOptions(.init(invocation: invocation, environment: ["GEMINI_API_KEY": "running-key"], directory: "/project"))
            #expect(models.map(\.id) == ["fixture"])
            await #expect(throws: AgentModelError.self) {
                try await core.modelOptions(.init(invocation: invocation, environment: [:], directory: "/project"))
            }
        }
    }

    @Test("Native authentication injects keys only into the process environment")
    func launchAndMissingCredentials() async throws {
        try await withDependencies { $0[SecretsService.self] = .inMemory() } operation: {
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
            #expect(launch.args.contains(#"{"altScreenMode":"always","modelProvider":"gemini"}"#))
            #expect(launch.args.suffix(2) == ["--mode", "plan"])
            let native = try #require(try await core.commandForLaunch(projectPath: "/project", providerID: "cli"))
            #expect(native.env["GEMINI_API_KEY"] == nil)
            #expect(native.args == AntigravityPluginCore.terminalLaunchArguments + ["--mode", "plan"])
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
            let invocation = AgentResumeInvocation(executable: launch.command, arguments: launch.args, providerID: "gemini", version: "1.5.27")
            let descriptor = try await core.recoveryDescriptor(sessionID: "11111111-1111-4111-8111-111111111111", projectPath: "/project", invocation: invocation)
            #expect(descriptor.providerID == "gemini")
            #expect(try !String(decoding: JSONEncoder().encode(descriptor), as: UTF8.self).contains("first-key"))
            try await secrets.storeSecret("rotated-key", AntigravityAuthentication.geminiKeychainAccount)
            let resumed = try await core.commandForResume(descriptor)
            #expect(resumed.command.env["GEMINI_API_KEY"] == "rotated-key")
            #expect(resumed.command.args.contains(#"{"altScreenMode":"always","modelProvider":"gemini"}"#))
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
            let source = AgentResumeInvocation(executable: "/fixture/agy", arguments: ["--settings", #"{"altScreenMode":"always","modelProvider":"gemini"}"#], providerID: "gemini", version: "1.5.27")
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
            #expect(!native.command.args.joined().contains("modelProvider"))
        }
    }

    @Test("Unmanaged inline keys and arbitrary settings never become automatic recovery credentials")
    func unmanagedConfiguration() async throws {
        let core = AntigravityPluginCore(sidecar: AuthenticationSidecar())
        let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: ["--settings", #"{"modelProvider":"gemini"}"#], version: "1.5.27")
        let descriptor = try await core.recoveryDescriptor(sessionID: "11111111-1111-4111-8111-111111111111", projectPath: "/project", invocation: invocation)
        #expect(descriptor.automaticResumeUnavailableReason != nil)
        await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForResume(descriptor) }
        #expect(AntigravityPluginCore.safeInlineSettings(#"{"modelProvider":"other"}"#) == nil)
        #expect(AntigravityPluginCore.safeInlineSettings(#"{"modelProvider":"gemini","apiKey":"secret"}"#) == nil)
    }
}
