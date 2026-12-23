import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

/// One Host-side path for local menus and encrypted Viewer commands.
@MainActor
final class AgentForkService {
    private let source: @MainActor (String) -> AgentForkSource?
    private let core: @MainActor (String) -> (any AgentSessionForking)?
    private let refresh: @MainActor () async -> Void
    private let inherit: @MainActor (AgentForkSource, String) async throws -> AgentForkLaunch
    private let sourceSettings: @MainActor (AgentForkSource) async throws -> AgentForkPreparation.SourceSettings?
    private let sourceInvocation: @MainActor (AgentForkSource) async throws -> AgentResumeInvocation
    private let providerOptions: (@MainActor (String) async -> [AgentProviderOption])?
    private let launch: @MainActor (AgentForkSource, String, RoomLaunchPreparation, String?, UUID?, Bool) async throws -> String
    private let prepareHandoff: (@MainActor (AgentForkSource, WorkspacePaneIdentity?) async -> AgentHandoffService.PreparationResult?)?
    private let executeHandoff: (@MainActor (ForkAgentSession, WorkspacePaneIdentity?) async throws -> String)?
    private var operations: [UUID: (request: ForkAgentSession, source: AgentForkSource, task: Task<String, Error>)] = [:]
    private var completed: [UUID] = []

    init(
        source: @escaping @MainActor (String) -> AgentForkSource?,
        core: @escaping @MainActor (String) -> (any AgentSessionForking)?,
        refresh: @escaping @MainActor () async -> Void,
        inherit: @escaping @MainActor (AgentForkSource, String) async throws -> AgentForkLaunch = { _, _ in throw AgentForkError("Source configuration is unavailable.") },
        sourceSettings: @escaping @MainActor (AgentForkSource) async throws -> AgentForkPreparation.SourceSettings? = { _ in nil },
        sourceInvocation: @escaping @MainActor (AgentForkSource) async throws -> AgentResumeInvocation = { _ in throw AgentForkError("The source Agent process configuration is unavailable.") },
        providerOptions: (@MainActor (String) async -> [AgentProviderOption])? = nil,
        launch: @escaping @MainActor (AgentForkSource, String, RoomLaunchPreparation, String?, UUID?, Bool) async throws -> String,
        prepareHandoff: (@MainActor (AgentForkSource, WorkspacePaneIdentity?) async -> AgentHandoffService.PreparationResult?)? = nil,
        executeHandoff: (@MainActor (ForkAgentSession, WorkspacePaneIdentity?) async throws -> String)? = nil
    ) {
        self.source = source
        self.core = core
        self.refresh = refresh
        self.inherit = inherit
        self.sourceSettings = sourceSettings
        self.sourceInvocation = sourceInvocation
        self.providerOptions = providerOptions
        self.launch = launch
        self.prepareHandoff = prepareHandoff
        self.executeHandoff = executeHandoff
    }

    func prepare(_ expected: AgentForkSource, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws -> AgentForkPreparation {
        await refresh()
        let captured = try validatedSource(expected, identity: expectedWorkspacePane)
        let settings: AgentForkPreparation.SourceSettings?
        let providers: [AgentProviderOption]?
        if captured.supportsFork {
            let agent = try validate(captured)
            settings = try await sourceSettings(captured)
            if settings == nil {
                if agent.forkHasSideEffects {
                    try await validateForkPreflight(
                        agent,
                        source: captured,
                        projectPath: captured.workingDirectory,
                        targetProviderID: nil,
                        inheriting: false
                    )
                } else {
                    _ = try await forkCommand(agent, source: captured, projectPath: captured.workingDirectory, targetProviderID: nil)
                }
            }
            if let providerOptions {
                providers = await providerOptions(captured.pluginID)
            } else if let selecting = agent as? any AgentProviderSelecting {
                providers = await selecting.providerOptions()
            } else {
                providers = []
            }
            _ = try validate(captured)
        } else {
            guard captured.supportsHandoff, prepareHandoff != nil else {
                throw AgentForkError("This Agent is unavailable or does not support native Fork.")
            }
            settings = nil
            providers = nil
        }
        @Dependency(AgentForkWorktreeClient.self) var worktrees
        let plan: AgentForkWorktree?
        let unavailableReason: String?
        do {
            plan = try await worktrees.inspect(captured.workingDirectory)
            unavailableReason = nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            plan = nil
            unavailableReason = error.localizedDescription
        }
        if captured.supportsFork {
            _ = try validate(captured)
        } else {
            _ = try validatedSource(captured)
        }
        let handoff = await prepareHandoff?(captured, expectedWorkspacePane)
        if !captured.supportsFork, handoff == nil {
            throw AgentForkError("Cross-Agent handoff is still starting on this Host. Try again shortly.")
        }
        return AgentForkPreparation(
            source: expected,
            worktree: plan,
            worktreeUnavailableReason: unavailableReason,
            providers: providers,
            sourceSettings: settings,
            handoffTargets: handoff?.targets,
            handoffPreview: handoff?.preview,
            handoffUnavailableReason: handoff?.unavailableReason,
            handoffReturnTargets: handoff?.returnTargets
        )
    }

    func fork(_ request: ForkAgentSession, expectedWorkspacePane: WorkspacePaneIdentity? = nil, creationID: UUID? = nil) async throws -> String {
        try request.validateName()
        if request.isCrossAgentHandoff {
            guard creationID == nil else {
                throw AgentForkError("Cross-Agent handoff is not supported for Orbiter creation.")
            }
            guard let executeHandoff else {
                throw AgentForkError("Cross-Agent handoff is unavailable on this Host.")
            }
            return try await executeHandoff(request, expectedWorkspacePane)
        }
        await refresh()
        let captured: AgentForkSource
        do {
            captured = try validatedSource(request.source, identity: expectedWorkspacePane)
        } catch where creationID != nil && request.inheritsSourceConfiguration == true && operations[request.requestID] == nil {
            throw OrbieSessionPlacement.NotStarted(reason: error.localizedDescription)
        }
        if let operation = operations[request.requestID] {
            guard operation.request == request else { throw AgentForkError("A Fork retry must use the same source and destination.") }
            guard operation.source == captured else { throw changedSource() }
            return try await operation.task.value
        }
        let task = Task { try await perform(request, source: captured, creationID: creationID) }
        operations[request.requestID] = (request, captured, task)
        let result = await task.result
        if case let .failure(error) = result, error is OrbieSessionPlacement.NotStarted {
            operations[request.requestID] = nil
        } else {
            completed.append(request.requestID)
            if completed.count > 128 {
                operations.removeValue(forKey: completed.removeFirst())
            }
        }
        return try result.get()
    }

    private func perform(_ request: ForkAgentSession, source: AgentForkSource, creationID: UUID?) async throws -> String {
        var createdWorktree: String?
        var preparing = true
        let targetedFork = creationID != nil && request.inheritsSourceConfiguration == true && request.worktree == nil
        var mayHaveCopied = false
        do {
            let agent = try validate(source)
            @Dependency(RoomDirectoryClient.self) var directories
            let sourceDirectory: String?
            var directory: String
            if let workingDirectory = request.workingDirectory {
                sourceDirectory = nil
                directory = try await directories.resolve(workingDirectory)
            } else {
                let resolved = try await directories.resolve(source.workingDirectory)
                sourceDirectory = resolved
                directory = resolved
            }
            let prebuiltCommand: AgentForkLaunch?
            if agent.forkHasSideEffects {
                if request.worktree != nil {
                    try await validateForkPreflight(
                        agent,
                        source: source,
                        projectPath: directory,
                        targetProviderID: request.targetProviderID,
                        inheriting: request.inheritsSourceConfiguration == true
                    )
                }
                prebuiltCommand = nil
            } else {
                prebuiltCommand = try await forkCommand(agent, source: source, projectPath: directory, request: request)
            }
            _ = try validate(source)
            if let worktree = request.worktree {
                @Dependency(AgentForkWorktreeClient.self) var worktrees
                guard let sourceDirectory else { throw AgentForkError("The source directory is unavailable.") }
                directory = try await worktrees.create(sourceDirectory, worktree)
                createdWorktree = directory
            }
            await refresh()
            _ = try validate(source)
            // Some engines create a native conversation while building the command.
            // A later failure to open the tmux window cannot undo that Fork.
            mayHaveCopied = agent.forkHasSideEffects
            let forkCommand: AgentForkLaunch = if let prebuiltCommand, request.worktree == nil {
                prebuiltCommand
            } else {
                try await forkCommand(
                    agent,
                    source: source,
                    projectPath: directory,
                    request: request
                )
            }
            _ = try validate(source)
            let windowName = request.windowName ?? request.worktree?.name ?? (forkCommand.command.command as NSString).lastPathComponent.appending(" fork")
            preparing = false
            return try await launch(source, windowName, RoomLaunchPreparation(workingDirectory: directory, fork: forkCommand), request.targetProviderID, creationID, request.inheritsSourceConfiguration == true)
        } catch {
            let beforeCopy = !mayHaveCopied || (preparing && error is AgentForkPreflightError)
            if targetedFork && beforeCopy && (preparing || error is OrbieSessionPlacement.NotStarted) {
                throw OrbieSessionPlacement.NotStarted(reason: error.localizedDescription)
            }
            if let createdWorktree {
                throw AgentForkError(error.localizedDescription + "\nThe new worktree is kept at \(createdWorktree). Check it before retrying.")
            }
            if !preparing || error is OrbieSessionPlacement.NotStarted {
                throw AgentForkError(error.localizedDescription)
            }
            throw (error as? AgentForkPreflightError)?.underlying ?? error
        }
    }

    private func validateForkPreflight(
        _ agent: any AgentSessionForking,
        source: AgentForkSource,
        projectPath: String,
        targetProviderID: String?,
        inheriting: Bool
    ) async throws {
        if !(agent is any AgentProviderForking), targetProviderID != nil {
            throw AgentProviderError("This Agent does not support Forking into a different Provider.")
        }
        let invocation: AgentResumeInvocation? = if agent is any AgentSourceSessionForking {
            try await sourceInvocation(source)
        } else {
            nil
        }
        try await agent.validateFork(
            sessionID: source.sessionID,
            projectPath: projectPath,
            locatingWith: invocation,
            inheriting: inheriting,
            targetProviderID: targetProviderID
        )
    }

    private func validate(_ expected: AgentForkSource) throws -> any AgentSessionForking {
        _ = try validatedSource(expected)
        guard let agent = core(expected.pluginID) else { throw AgentForkError("This Agent is unavailable or does not support native Fork.") }
        return agent
    }

    private func forkCommand(
        _ agent: any AgentSessionForking, source: AgentForkSource, projectPath: String, request: ForkAgentSession
    ) async throws -> AgentForkLaunch {
        if request.inheritsSourceConfiguration == true {
            return try await inherit(source, projectPath)
        }
        return try await forkCommand(agent, source: source, projectPath: projectPath, targetProviderID: request.targetProviderID)
    }

    private func forkCommand(
        _ agent: any AgentSessionForking,
        source: AgentForkSource,
        projectPath: String,
        targetProviderID: String?
    ) async throws -> AgentForkLaunch {
        if let selecting = agent as? any AgentProviderForking {
            let invocation = if agent is any AgentSourceSessionForking {
                try await sourceInvocation(source)
            } else {
                nil as AgentResumeInvocation?
            }
            return try await selecting.commandForFork(
                sessionID: source.sessionID,
                projectPath: projectPath,
                targetProviderID: targetProviderID,
                locatingWith: invocation
            )
        }
        guard targetProviderID == nil else {
            throw AgentProviderError("This Agent does not support Forking into a different Provider.")
        }
        if let locating = agent as? any AgentSourceSessionForking {
            let invocation = try await sourceInvocation(source)
            return try await locating.commandForFork(sessionID: source.sessionID, projectPath: projectPath, locatingWith: invocation)
        }
        return try await agent.commandForFork(sessionID: source.sessionID, projectPath: projectPath)
    }

    private func validatedSource(_ expected: AgentForkSource, identity: WorkspacePaneIdentity? = nil) throws -> AgentForkSource {
        guard
            let current = source(expected.paneID), expected.matches(current),
            identity == nil || identity == current.workspaceIdentity else { throw changedSource() }
        return current
    }

    private func changedSource() -> AgentForkError {
        AgentForkError("The source pane, conversation or directory changed. Reopen Fork for the current Agent.")
    }
}
