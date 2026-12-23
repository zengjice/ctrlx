import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

/// Shared Host-side preparation for local and remote session creation. Does no
/// tmux mutation: bad paths and declined explicit launches fail before creation.
struct RoomLaunchPreparation: Sendable {
    struct AgentLaunch: Equatable, Sendable {
        let command: String
        let payload: String?
    }

    let workingDirectory: String?
    let launch: LaunchCommand?
    let createdWorktreeDirectory: String?
    private let environmentToUnset: [String]

    init(workingDirectory: String?, launch: LaunchCommand?, createdWorktreeDirectory: String? = nil) {
        self.workingDirectory = workingDirectory
        self.launch = launch
        self.createdWorktreeDirectory = createdWorktreeDirectory
        self.environmentToUnset = launch?.unsetEnvironment ?? []
    }

    init(workingDirectory: String, fork: AgentForkLaunch) {
        self.workingDirectory = workingDirectory
        self.launch = fork.command
        self.createdWorktreeDirectory = nil
        self.environmentToUnset = Self.unique(fork.command.unsetEnvironment + fork.unsetEnvironment)
    }

    static let launchPayloadOption = "@ctrlx-launch"

    static func supportsPayloadShell(_ shell: String) -> Bool {
        ["zsh", "bash", "sh", "dash", "ksh"].contains((shell as NSString).lastPathComponent)
    }

    /// Merges extra per-launch environment variables into the prepared Agent command.
    /// Because `agentLaunch` executes env-bearing commands inside a subshell, these
    /// variables stay scoped strictly to the launched OS process and are never
    /// inherited by the parent login shell or subsequent manual restarts in the pane.
    func addingLaunchEnvironment(_ extra: [String: String]) -> Self {
        guard !extra.isEmpty, let launch else { return self }
        var env = launch.env
        for (key, value) in extra {
            env[key] = value
        }
        return Self(
            workingDirectory: workingDirectory,
            launch: LaunchCommand(
                command: launch.command,
                args: launch.args,
                env: env,
                unsetEnvironment: launch.unsetEnvironment
            ),
            createdWorktreeDirectory: createdWorktreeDirectory
        )
    }

    /// Environment-bearing launches use a per-pane payload. The typed command is
    /// a fixed-size entry point, so shell startup cannot truncate it at the
    /// terminal's canonical-input limit. The payload is cleared before the Agent
    /// starts and is never inherited by another pane.
    func agentLaunch(shell: String, tmuxExecutable: String, exactEnvironment: Bool = false) throws -> AgentLaunch? {
        guard let command = launch else { return nil }
        // Keep simple command names bare so existing shell aliases still
        // expand. Paths with spaces/metacharacters are a single shell word.
        let executable = command.command.range(of: #"^[A-Za-z0-9_./-]+$"#, options: .regularExpression) != nil
            ? command.command : command.command.posixSingleQuoted
        let invocation = ([executable] + command.args.map(\.posixSingleQuoted)).joined(separator: " ")
        let unset = environmentToUnset.filter { command.env[$0] == nil }
        guard exactEnvironment || !command.env.isEmpty || !unset.isEmpty else {
            return AgentLaunch(command: invocation, payload: nil)
        }
        switch (shell as NSString).lastPathComponent {
        case "zsh",
             "bash",
             "sh",
             "dash",
             "ksh":
            let exports = command.env.sorted { $0.key < $1.key }.map { "export \($0.key)=\($0.value.posixSingleQuoted)" }
            let script: String
            if exactEnvironment {
                // Feed the prepared exports on a separate descriptor. The Agent
                // still receives the tmux tty on stdin and no secret in argv.
                let delimiter = "CTRLX_ENV_\(UUID().uuidString)"
                let arguments = ([command.command] + command.args).map(\.posixSingleQuoted).joined(separator: " ")
                script = ([
                    #"/usr/bin/env -i /bin/sh -c '. /dev/fd/3 || exit; exec 3<&-; exec "$@"' ctrlx-resume "# + arguments + " 3<<" + delimiter.posixSingleQuoted,
                ] + exports + [delimiter, ""]).joined(separator: "\n")
            } else {
                script = (unset.map { "unset \($0.posixSingleQuoted)" } + exports + [invocation, ""]).joined(separator: "\n")
            }
            return AgentLaunch(
                command: Self.payloadEntryCommand(tmuxExecutable: tmuxExecutable),
                payload: Data(script.utf8).base64EncodedString()
            )
        default:
            throw LaunchError.unsupportedShell(shell)
        }
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    private static func payloadEntryCommand(tmuxExecutable: String) -> String {
        let tmux = "\(tmuxExecutable.posixSingleQuoted) -S \"${TMUX%%,*}\""
        let option = launchPayloadOption.posixSingleQuoted
        return "( __ctrlx_cleanup() { \(tmux) set-option -pu -t \"$TMUX_PANE\" \(option) >/dev/null 2>&1; return 0; }; "
            + "trap '__ctrlx_cleanup' 0 1 2 15; "
            + "__ctrlx_payload=$(\(tmux) show-options -pv -t \"$TMUX_PANE\" \(option)) && "
            + "__ctrlx_cleanup && trap - 0 1 2 15 && "
            + "eval \"$(printf '%s' \"$__ctrlx_payload\" | /usr/bin/base64 -D)\" )"
    }

    static func prepare(
        path: String?,
        pluginID: String,
        requireAgentLaunch: Bool,
        core: (any PluginCore)?,
        worktree: ForkAgentSession.Worktree? = nil,
        providerID: String? = nil,
        overridingArguments: [String]? = nil,
        modelSelection: AgentModelSelection? = nil
    ) async throws -> Self {
        let requireAgentLaunch = requireAgentLaunch || worktree != nil
        guard let path else {
            guard !requireAgentLaunch else { throw LaunchError.missingDirectory }
            return Self(workingDirectory: nil, launch: nil)
        }
        @Dependency(RoomDirectoryClient.self) var directories
        let directory = try await directories.resolve(path)
        if requireAgentLaunch && core == nil {
            throw LaunchError.unavailable(pluginID)
        }
        let launch = try await launchCommand(
            core: core,
            projectPath: directory,
            providerID: providerID,
            overridingArguments: overridingArguments,
            modelSelection: modelSelection
        )
        if requireAgentLaunch && launch == nil {
            throw LaunchError.autoRunDisabled(pluginID)
        }
        guard let worktree else { return Self(workingDirectory: directory, launch: launch) }
        @Dependency(AgentForkWorktreeClient.self) var worktrees
        let destination = try await worktrees.create(directory, worktree)
        let destinationLaunch = try await launchCommand(
            core: core,
            projectPath: destination,
            providerID: providerID,
            overridingArguments: overridingArguments,
            modelSelection: modelSelection
        )
        let prepared = Self(
            workingDirectory: destination,
            launch: destinationLaunch,
            createdWorktreeDirectory: destination
        )
        guard prepared.launch != nil else {
            throw AgentForkError(prepared.failureDescription(LaunchError.autoRunDisabled(pluginID)))
        }
        return prepared
    }

    static func launchCommand(
        core: (any PluginCore)?,
        projectPath: String,
        providerID: String?,
        overridingArguments: [String]? = nil,
        modelSelection: AgentModelSelection? = nil
    ) async throws -> LaunchCommand? {
        guard let core else {
            guard providerID == nil else {
                throw AgentProviderError("The selected Agent is unavailable on this Host.")
            }
            return nil
        }
        let overrides = (overridingArguments?.isEmpty == false) ? overridingArguments : nil
        let resolved: LaunchCommand?
        if let selecting = core as? any AgentProviderSelecting {
            resolved = try await selecting.commandForLaunch(
                projectPath: projectPath,
                providerID: providerID,
                overridingArguments: overrides
            )
        } else {
            guard providerID == nil else {
                throw AgentProviderError("Update this Host before choosing an Agent Provider.")
            }
            if let base = await core.commandForLaunch(projectPath: projectPath) {
                if let overrides {
                    resolved = LaunchCommand(
                        command: base.command,
                        args: overrides,
                        env: base.env,
                        unsetEnvironment: base.unsetEnvironment
                    )
                } else {
                    resolved = base
                }
            } else {
                resolved = nil
            }
        }
        guard let command = resolved else { return nil }
        guard let modelSelection else { return command }
        guard let modelProvider = core as? any AgentModelProviding, modelProvider.supportsLaunchModelSelection else {
            throw AgentModelError("This Agent does not support launch-time model selection.")
        }
        return try modelProvider.applyingLaunchModel(modelSelection, to: command)
    }

    static func inspectWorktree(path: String) async throws -> AgentForkWorktree {
        @Dependency(RoomDirectoryClient.self) var directories
        @Dependency(AgentForkWorktreeClient.self) var worktrees
        let directory = try await directories.resolve(path)
        return try await worktrees.inspect(directory)
    }

    func failureDescription(_ error: any Error) -> String {
        error.localizedDescription + (createdWorktreeDirectory.map { "\nThe new worktree is kept at \($0). Check it before retrying." } ?? "")
    }

    enum LaunchError: Error, LocalizedError {
        case missingDirectory
        case unavailable(String)
        case autoRunDisabled(String)
        case unsupportedShell(String)

        var errorDescription: String? {
            switch self {
            case .missingDirectory: "Choose a directory on the Host before starting an agent."
            case let .unavailable(id): "Agent '\(id)' is unavailable on this Host. Enable it in Settings → Agents."
            case let .autoRunDisabled(id):
                "Agent '\(id)' declined the launch. Enable Auto-run in the Host's Settings → Agents and retry."
            case let .unsupportedShell(shell):
                "Agent environment overrides cannot be applied safely in shell '\(shell)'. Use zsh, bash, sh, dash or ksh."
            }
        }
    }
}
