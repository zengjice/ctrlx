import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityForkTests {
    private let parent = "11111111-1111-4111-8111-111111111111"
    private let child = "22222222-2222-4222-8222-222222222222"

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
            let invocation = AgentResumeInvocation(executable: "/fixture/agy", arguments: ["--model", "model-high", "--mode", "plan", "--agent", "developer", "--project", "/source/project", "--conversation", parent, "Do not replay"], version: "1.5.26")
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
}
