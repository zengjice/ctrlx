import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityForkTests {
    private let parent = "11111111-1111-4111-8111-111111111111"
    private let child = "22222222-2222-4222-8222-222222222222"

    @Test("Fork preserves the effort read from the Gemini 4 Neon footer", arguments: ["low", "medium", "high", "xhigh"])
    func forkInheritsLiveNeonModel(effort: String) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels("""
        gemini-4-neon-high\tGemini 4 Neon (High)
        gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)
        gemini-4-neon-medium\tGemini 4 Neon (Medium)
        gemini-4-neon-low\tGemini 4 Neon (Low)
        """)
        let selection = try #require(core.modelSelection(lines: ["? for shortcuts    auto · Gemini 4 Neon · \(effort)"], models: models))
        #expect(models.first { $0.id == selection.model }?.name == "Gemini 4 Neon")
        let parent = parent, child = child
        try await withDependencies {
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.5.27\n".utf8), stderr: Data()) }
            $0[AntigravitySessionClient.self].verify = { _, _ in }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in child }
        } operation: {
            var invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: ["--model", "gemini-4-neon-low", "--effort", "low"], version: "1.5.27", processVersion: "1.5.27")
            invocation.modelSelection = selection
            let launch = try await core.commandForFork(sessionID: parent, projectPath: "/project", inheriting: invocation)
            #expect(launch.command.args == AntigravityPluginCore.terminalLaunchArguments + ["--model", "gemini-4-neon-\(effort)", "--conversation", child])
        }
    }

    @Test
    func nativeForkInheritsSafetyAndModelWithoutReplayingInput() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let parent = parent, child = child
        try await withDependencies {
            $0[ProcessRunner.self].run = { command, args, _, _ in
                #expect(command == "/fixture/agy" && args == ["--version"])
                return .init(exitCode: 0, stdout: Data("1.5.26\n".utf8), stderr: Data())
            }
            $0[AntigravitySessionClient.self].verify = { _, id in #expect([parent, child].contains(id)) }
            $0[AntigravityACPClient.self].fork = { command, _, id, directory in
                #expect(command == "/fixture/agy" && id == parent && directory == "/other/project")
                return child
            }
        } operation: {
            let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: ["--model", "model-high", "--mode", "plan", "--agent", "developer", "--project", "/source/project", "--conversation", parent, "Do not replay"], version: "1.5.26", processVersion: "1.5.26")
            let fork = try await core.commandForFork(sessionID: parent, projectPath: "/other/project", inheriting: invocation)
            #expect(fork.command.args == AntigravityPluginCore.terminalLaunchArguments + ["--model", "model-high", "--mode", "plan", "--agent", "developer", "--conversation", child])
            #expect(!fork.command.args.contains(parent))
            #expect(!fork.command.args.contains("Do not replay"))
        }
    }

    @Test
    func olderCLIIsRejectedBeforeNativeFork() async {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        await withDependencies {
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.5.25".utf8), stderr: Data()) }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in Issue.record("No Fork before version verification")
                return ""
            }
        } operation: {
            await #expect(throws: AgentResumeConfigurationError.self) { try await core.commandForFork(sessionID: parent, projectPath: "/project") }
        }
    }

    @Test("Inherited grouped model selection resolves to native variant ID without conflicting --effort flag")
    func inheritedModelSelectionResolvesVariantWithoutEffortConflict() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let parent = parent, child = child
        try await withDependencies {
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.5.26\n".utf8), stderr: Data()) }
            $0[AntigravitySessionClient.self].verify = { _, _ in }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in child }
        } operation: {
            // 1. Canonical `-low` family ID + `high` effort -> `--model claude-sonnet-5-5-high`, stripping stale `--effort`.
            var invocation = AgentResumeInvocation(
                executable: "/fixture/agy",
                arguments: ["--model", "claude-sonnet-5-5-low", "--effort", "low", "--mode", "auto"],
                version: "1.5.26", processVersion: "1.5.26"
            )
            invocation.modelSelection = .init(model: "claude-sonnet-5-5-low", effort: "high")
            let variantFork = try await core.commandForFork(sessionID: parent, projectPath: "/project", inheriting: invocation)
            #expect(variantFork.command.args == AntigravityPluginCore.terminalLaunchArguments + ["--mode", "auto", "--model", "claude-sonnet-5-5-high", "--conversation", child])
            #expect(!variantFork.command.args.contains("--effort"))

            // 2. Fixed-effort model (`effort == nil`) strips stale `--effort`.
            invocation.modelSelection = .init(model: "gemini-pro-orchestrator", effort: nil)
            let fixedFork = try await core.commandForFork(sessionID: parent, projectPath: "/project", inheriting: invocation)
            #expect(fixedFork.command.args == AntigravityPluginCore.terminalLaunchArguments + ["--mode", "auto", "--model", "gemini-pro-orchestrator", "--conversation", child])
            #expect(!fixedFork.command.args.contains("--effort"))

            // 3. Un-suffixed base model retains explicit `--effort`.
            invocation.modelSelection = .init(model: "custom-base-model", effort: "xhigh")
            let customFork = try await core.commandForFork(sessionID: parent, projectPath: "/project", inheriting: invocation)
            #expect(customFork.command.args == AntigravityPluginCore.terminalLaunchArguments + ["--mode", "auto", "--model", "custom-base-model", "--effort", "xhigh", "--conversation", child])
        }
    }

    @Test("validateFork checks prerequisites without invoking mutating ACP fork")
    func validateForkDoesNotMutateACP() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        #expect(core.forkHasSideEffects)
        try await withDependencies {
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.5.26\n".utf8), stderr: Data()) }
            $0[AntigravitySessionClient.self].verify = { _, _ in }
            $0[AntigravityACPClient.self].fork = { _, _, _, _ in
                Issue.record("validateFork must never mutate ACP state")
                return ""
            }
        } operation: {
            let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: [], version: "1.5.26", processVersion: "1.5.26")
            try await core.validateFork(sessionID: parent, projectPath: "/project", locatingWith: invocation, inheriting: false)
        }
    }

    #if os(macOS)
        @Test("AntigravityACPClient surfaces JSON-RPC error message details instead of generic unavailable error")
        func acpClientSurfacesServerErrorDetail() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-acp-err-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let command = root.appendingPathComponent("fixture-agy-err")
            let script = #"""
            #!/usr/bin/python3
            import json, sys
            for line in sys.stdin:
                req = json.loads(line)
                if req['method'] == 'initialize':
                    resp = {'jsonrpc': '2.0', 'id': req['id'], 'result': {'protocolVersion': 1, 'agentCapabilities': {'sessionCapabilities': {'fork': {}}}}}
                else:
                    resp = {'jsonrpc': '2.0', 'id': req['id'], 'error': {'code': -32000, 'message': 'Conversation is currently running'}}
                print(json.dumps(resp), flush=True)
            """#
            try Data(script.utf8).write(to: command)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)

            do {
                _ = try await withDependencies {
                    $0.continuousClock = ContinuousClock()
                    $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
                } operation: {
                    try await AntigravityACPClient.liveValue.fork(command.path, root.path, parent, root.path)
                }
                Issue.record("Expected ACP serverError")
            } catch {
                #expect(error.localizedDescription.contains("Conversation is currently running"))
            }
        }
    #endif
}
