import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
#if os(macOS)
    import CtrlxVaultProtocol
#endif

/// The launcher execs the real TUI; the private server remains its child.
public enum CodexNativeChatLaunch {
    public static var launcherPath: String? {
        Bundle.module.url(forResource: "native_chat", withExtension: "py")?.path
    }

    public static func command(_ launch: LaunchCommand) throws -> LaunchCommand {
        guard let launcherPath else {
            throw AgentResumeConfigurationError("The Codex native Chat launcher is missing. Reinstall CtrlX before starting this Agent.")
        }
        return LaunchCommand(
            command: "/usr/bin/python3",
            args: ["-I", launcherPath, "launch", launch.command] + launch.args,
            env: launch.env, unsetEnvironment: launch.unsetEnvironment
        )
    }

    public static func unwrapped(_ launch: LaunchCommand) -> LaunchCommand {
        let unwrappedCommand: String
        let unwrappedArgs: [String]
        #if os(macOS)
            if let unwrapped = VaultLaunchSpec.unwrapProxyInvocation(command: launch.command, arguments: launch.args) {
                unwrappedCommand = unwrapped.command
                unwrappedArgs = unwrapped.arguments
            } else {
                unwrappedCommand = launch.command
                unwrappedArgs = launch.args
            }
        #else
            unwrappedCommand = launch.command
            unwrappedArgs = launch.args
        #endif
        guard
            unwrappedCommand == "/usr/bin/python3", unwrappedArgs.count >= 4,
            unwrappedArgs[0] == "-I", unwrappedArgs[1] == launcherPath, unwrappedArgs[2] == "launch" else {
            return LaunchCommand(
                command: unwrappedCommand,
                args: unwrappedArgs,
                env: launch.env,
                unsetEnvironment: launch.unsetEnvironment
            )
        }
        return LaunchCommand(
            command: unwrappedArgs[3],
            args: Array(unwrappedArgs.dropFirst(4)),
            env: launch.env,
            unsetEnvironment: launch.unsetEnvironment
        )
    }

    static func executable(_ launch: LaunchCommand) -> String {
        unwrapped(launch).command
    }
}
