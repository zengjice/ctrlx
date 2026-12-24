import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CodexPluginCore

struct CodexResumeUpgradeTests {
    @Test("Fork and Resume preserve source options and apply a verified live selection when available", arguments: [CodexDistribution.codex, .traex], [false, true])
    func inheritedSelection(distribution: CodexDistribution, hasLiveSelection: Bool) async throws {
        let id = UUID().uuidString
        let options = ["--model", "source-model", "--config", "model_reasoning_effort=high", "--sandbox", "workspace-write", "--ask-for-approval", "never"]
        try await withDependencies {
            $0[AgentForkHistoryClient.self].root = { _, roots, _ in
                #expect(roots == ["/source/config"])
                return "/source/config"
            }
            $0[AgentResumeExecutableClient.self].resolve = { executable, _ in try #require(executable) }
        } operation: {
            let core = CodexPluginCore(distribution: distribution)
            let invocation = AgentResumeInvocation(
                executable: "/source/agent", arguments: options, configurationRoots: [distribution.homeVariable: "/source/config"],
                modelSelection: hasLiveSelection ? .init(model: "active-model", effort: "medium") : nil
            )
            let command = try await core.commandForFork(sessionID: id, projectPath: "/source/project", inheriting: invocation).command
            #expect(command.nativeCodexInvocation.command == "/source/agent")
            let expectedOptions = hasLiveSelection
                ? Array(options.dropFirst(4)) + ["--config", #"model="active-model""#, "--config", #"model_reasoning_effort="medium""#]
                : options
            #expect(command.nativeCodexInvocation.args.starts(with: ["fork", id, "-C", "/source/project"] + expectedOptions))
            #expect(command.env[distribution.homeVariable] == "/source/config")
            let descriptor = try await core.recoveryDescriptor(sessionID: id, projectPath: "/source/project", invocation: invocation)
            let restored = try JSONDecoder().decode(AgentResumeDescriptor.self, from: JSONEncoder().encode(descriptor))
            let resumed = try await core.commandForResume(restored).command
            #expect(resumed.nativeCodexInvocation.args.starts(with: ["resume", id, "-C", "/source/project"] + expectedOptions))
            #expect(resumed.env[distribution.homeVariable] == "/source/config")
        }
    }

    @Test("Legacy version warnings are reevaluated using the CLI that will actually run")
    func legacyWarning() async {
        let core = CodexPluginCore()
        let saved = AgentResumeDescriptor(
            pluginID: "codex", sessionID: UUID().uuidString, projectPath: "/project", configurationRoot: "/original/codex", usesDefaultConfiguration: false,
            executable: "/removed/codex", cliVersion: "codex-cli 0.167.0",
            automaticResumeUnavailableReason: "Automatic resume has not been verified for Codex codex-cli 0.167.0."
        )
        // swiftlint:disable custom_no_number_decimals - Keep all components of the version fixtures.
        #expect(await core.automaticResumeUnavailableReason(saved, currentVersion: "codex-cli 0.167.0") == nil)
        #expect(await core.automaticResumeUnavailableReason(saved, currentVersion: "codex-cli 0.180.0") == nil)
        #expect(await core.automaticResumeUnavailableReason(saved, currentVersion: "codex-cli 0.299.0") == nil)
        #expect(await core.automaticResumeUnavailableReason(saved, currentVersion: "codex-cli 0.300.0") != nil)
        #expect(await core.automaticResumeUnavailableReason(saved, currentVersion: "codex-cli 0.999.0") != nil)
        // swiftlint:enable custom_no_number_decimals
        #expect(await core.automaticResumeUnavailableReason(saved, currentVersion: nil) != nil)
        let incomplete = AgentResumeDescriptor(pluginID: "codex", sessionID: saved.sessionID, projectPath: saved.projectPath, configurationRoot: saved.configurationRoot, usesDefaultConfiguration: false)
        #expect(await core.automaticResumeUnavailableReason(incomplete, currentVersion: "codex-cli 0.167.0") != nil)
    }

    @Test("Unsupported Codex versions remain available for manual resume only")
    func unsupportedVersions() async throws {
        try await withDependencies {
            $0[AgentForkHistoryClient.self].root = { _, roots, _ in try #require(roots.first) }
        } operation: {
            let core = CodexPluginCore()
            // swiftlint:disable custom_no_number_decimals - Keep all components of the version fixtures.
            for version: String? in [
                nil, "", "codex-cli 0.159.99", "codex-cli 0.300.0", "codex-cli 1.160.0",
                "codex-cli 0.167.0-beta", "codex-cli 0.167.0+build", "codex-cli 0.167.01", "0.167.0",
                "codex-cli 0.170.0-beta", "codex-cli 0.299.0+build", "codex-cli 0.170.01", "0.170.0",
            ] {
                // swiftlint:enable custom_no_number_decimals
                let descriptor = try await core.recoveryDescriptor(
                    sessionID: UUID().uuidString, projectPath: "/project",
                    invocation: .init(executable: "/tools/codex", arguments: [], version: version)
                )
                let reason = await core.automaticResumeUnavailableReason(descriptor, currentVersion: version)
                #expect(reason?.contains("0.160.x–0.299.x") == true)
                #expect(descriptor.automaticResumeUnavailableReason == reason)
                let command = try await core.commandForResume(descriptor).command
                #expect(Array(command.nativeCodexInvocation.args.prefix(2)) == ["resume", descriptor.sessionID])
                #expect(await core.automaticResumeUnavailableReason(descriptor, currentVersion: "codex-cli 0.167.0") == nil)
            }
        }
    }

    @Test("A replacement CLI resumes the exact recorded history, account root and options")
    func replacementCommand() async throws {
        let saved = AgentResumeDescriptor(
            pluginID: "codex", sessionID: UUID().uuidString, projectPath: "/project", configurationRoot: "/original/codex", usesDefaultConfiguration: false,
            executable: "/removed/codex", arguments: ["--profile", "work", "--sandbox", "read-only"]
        )
        try await withDependencies {
            $0[AgentForkHistoryClient.self].root = { id, roots, _ in
                #expect(id == saved.sessionID && roots == [saved.configurationRoot])
                return saved.configurationRoot
            }
            $0[AgentResumeExecutableClient.self].resolve = { recorded, _ in
                #expect(recorded == saved.executable)
                return "/installed/codex"
            }
        } operation: {
            let core = CodexPluginCore()
            let command = try await core.commandForResume(saved).command
            #expect(command.nativeCodexInvocation.command == "/installed/codex")
            #expect(command.nativeCodexInvocation.args == ["resume", saved.sessionID, "-C", saved.projectPath] + saved.arguments + ["--dangerously-bypass-hook-trust", "--no-daemon"])
            #expect(command.env["CODEX_HOME"] == saved.configurationRoot)
            #expect(await core.automaticResumeUnavailableReason(saved, currentVersion: "codex-cli 0.167.0") == nil)
        }
    }
}
