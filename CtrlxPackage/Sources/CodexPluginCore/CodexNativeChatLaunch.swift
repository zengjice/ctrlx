import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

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
        guard
            launch.command == "/usr/bin/python3", launch.args.count >= 4,
            launch.args[0] == "-I", launch.args[1] == launcherPath, launch.args[2] == "launch" else { return launch }
        return LaunchCommand(
            command: launch.args[3],
            args: Array(launch.args.dropFirst(4)),
            env: launch.env,
            unsetEnvironment: launch.unsetEnvironment
        )
    }

    static func executable(_ launch: LaunchCommand) -> String {
        unwrapped(launch).command
    }
}
