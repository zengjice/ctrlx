import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CodexPluginCore

extension LaunchCommand {
    /// Existing launch-policy tests inspect the native invocation after the transport launcher.
    var nativeCodexInvocation: LaunchCommand {
        guard
            command == "/usr/bin/python3", args.count >= 4, args[0] == "-I",
            args[1] == CodexNativeChatLaunch.launcherPath, args[2] == "launch" else { return self }
        return .init(command: args[3], args: Array(args.dropFirst(4)), env: env, unsetEnvironment: unsetEnvironment)
    }
}

struct CodexNativeChatTests {
    @Test
    func launcherPreservesNativeArgumentsAndProviderEnvironment() throws {
        let source = LaunchCommand(command: "/tools/my codex", args: ["resume", "conversation", "-C", "/work space", "-c", "model_provider=fixture", "--no-daemon"], env: ["CODEX_HOME": "/private/account"], unsetEnvironment: ["OPENAI_API_KEY"])
        let launch = try CodexNativeChatLaunch.command(source)
        #expect(launch.command == "/usr/bin/python3")
        #expect(try Array(launch.args.prefix(4)) == ["-I", #require(CodexNativeChatLaunch.launcherPath), "launch", source.command])
        #expect(FileManager.default.fileExists(atPath: launch.args[1]))
        #expect(launch.nativeCodexInvocation.args == source.args)
        #expect(launch.env == source.env && launch.unsetEnvironment == source.unsetEnvironment)
    }

    @Test
    func bindingCannotBeRecoveredFromAReusedProcessID() {
        #expect(CodexNativeChatBinding.read(processID: Int32(ProcessInfo.processInfo.processIdentifier), runtimeID: "previous-instance") == nil)
    }

    @Test
    func logoutUsesTheNativeExecutableAndResumeKeepsItsTransport() throws {
        let command = try CodexNativeChatLaunch.command(.init(command: "/tools/my codex", args: ["resume", "conversation"]))
        let launch = AgentForkLaunch(command: command).loggingOutFirst(arguments: ["logout"], executable: CodexNativeChatLaunch.executable(command))
        let script = try #require(launch.command.args.last)
        #expect(script.contains("'/tools/my codex' 'logout'"))
        #expect(script.contains("exec '/usr/bin/python3' '-I'"))
        #expect(!script.contains("'/usr/bin/python3' 'logout'"))
    }

    @Test
    func anAcceptedReceiptMustNameTheNativeTurn() throws {
        let receipt = try JSONDecoder().decode(CodexNativeChatReceipt.self, from: Data(#"{"state":"accepted","turnID":"turn"}"#.utf8))
        #expect(receipt.state == .accepted && receipt.turnID == "turn")
    }
}
