import CtrlxNetworking
import CtrlxPluginProtocol
#if os(macOS)
    import CtrlxVaultProtocol
#endif
import Dependencies
import Foundation

/// Carries a request-scoped forced agent process scan so concurrent Fork /
/// Prepare requests never share mutable scan state on `AppCoordinator` (R02).
package enum AgentCommandScanMode: Sendable {
    case fresh
    case preloaded([String: TmuxService.DetectedAgentPane]?)

    package var isPreloaded: Bool {
        if case .preloaded = self { return true }
        return false
    }
}

/// One Host-side path for local menus and encrypted Viewer commands.
@MainActor
final package class AgentForkService {
    package struct PreparedSourceContext: Sendable {
        package let settings: AgentForkPreparation.SourceSettings
        package let invocation: AgentResumeInvocation

        package init(settings: AgentForkPreparation.SourceSettings, invocation: AgentResumeInvocation) {
            self.settings = settings
            self.invocation = invocation
        }
    }

    private let source: @MainActor (String) -> AgentForkSource?
    private let core: @MainActor (String) -> (any AgentSessionForking)?
    private let refresh: @MainActor () async -> Void
    private let refreshScan: (@MainActor () async -> [String: TmuxService.DetectedAgentPane]?)?
    private let inherit: @MainActor (AgentForkSource, String) async throws -> AgentForkLaunch
    private let inheritWithOptions: (@MainActor (AgentForkSource, String, AgentCommandScanMode) async throws -> AgentForkLaunch)?
    private let sourceSettings: @MainActor (AgentForkSource) async throws -> AgentForkPreparation.SourceSettings?
    private let sourceContext: (@MainActor (AgentForkSource) async throws -> PreparedSourceContext)?
    private let sourceContextWithScan: (@MainActor (AgentForkSource, AgentCommandScanMode) async throws -> PreparedSourceContext)?
    private let sourceContextWithOptions: (@MainActor (AgentForkSource, AgentCommandScanMode, Bool) async throws -> PreparedSourceContext)?
    private let sourceInvocation: (@MainActor (AgentForkSource) async throws -> AgentResumeInvocation)?
    private let sourceInvocationWithOptions: (@MainActor (AgentForkSource, AgentCommandScanMode, Bool) async throws -> AgentResumeInvocation)?
    private let providerOptions: (@MainActor (String) async -> [AgentProviderOption])?
    private let providerModelOptions: (@MainActor (String) async -> [String: [AgentModelOption]])?
    private let launch: @MainActor (AgentForkSource, String, RoomLaunchPreparation, String?, UUID?, Bool) async throws -> String
    private let launchWithTitleOrigin: (@MainActor (AgentForkSource, String, TmuxWindowTitleOrigin, RoomLaunchPreparation, String?, UUID?, Bool) async throws -> String)?
    private let prepareHandoff: (@MainActor (AgentForkSource, WorkspacePaneIdentity?) async -> AgentHandoffPreparationResult?)?
    private let prepareHandoffWithOptions: (@MainActor (AgentForkSource, WorkspacePaneIdentity?, Bool) async -> AgentHandoffPreparationResult?)?
    private let executeHandoff: (@MainActor (ForkAgentSession, WorkspacePaneIdentity?) async throws -> String)?
    private var operations: [UUID: (request: ForkAgentSession, source: AgentForkSource, task: Task<String, Error>)] = [:]
    private var completed: [UUID] = []

    package init(
        source: @escaping @MainActor (String) -> AgentForkSource?,
        core: @escaping @MainActor (String) -> (any AgentSessionForking)?,
        refresh: @escaping @MainActor () async -> Void,
        refreshScan: (@MainActor () async -> [String: TmuxService.DetectedAgentPane]?)? = nil,
        inherit: @escaping @MainActor (AgentForkSource, String) async throws -> AgentForkLaunch = { _, _ in throw AgentForkError("Source configuration is unavailable.") },
        inheritWithOptions: (@MainActor (AgentForkSource, String, AgentCommandScanMode) async throws -> AgentForkLaunch)? = nil,
        sourceSettings: @escaping @MainActor (AgentForkSource) async throws -> AgentForkPreparation.SourceSettings? = { _ in nil },
        sourceContext: (@MainActor (AgentForkSource) async throws -> PreparedSourceContext)? = nil,
        sourceContextWithScan: (@MainActor (AgentForkSource, AgentCommandScanMode) async throws -> PreparedSourceContext)? = nil,
        sourceContextWithOptions: (@MainActor (AgentForkSource, AgentCommandScanMode, Bool) async throws -> PreparedSourceContext)? = nil,
        sourceInvocation: (@MainActor (AgentForkSource) async throws -> AgentResumeInvocation)? = nil,
        sourceInvocationWithOptions: (@MainActor (AgentForkSource, AgentCommandScanMode, Bool) async throws -> AgentResumeInvocation)? = nil,
        providerOptions: (@MainActor (String) async -> [AgentProviderOption])? = nil,
        providerModelOptions: (@MainActor (String) async -> [String: [AgentModelOption]])? = nil,
        launch: @escaping @MainActor (AgentForkSource, String, RoomLaunchPreparation, String?, UUID?, Bool) async throws -> String,
        launchWithTitleOrigin: (@MainActor (AgentForkSource, String, TmuxWindowTitleOrigin, RoomLaunchPreparation, String?, UUID?, Bool) async throws -> String)? = nil,
        prepareHandoff: (@MainActor (AgentForkSource, WorkspacePaneIdentity?) async -> AgentHandoffPreparationResult?)? = nil,
        prepareHandoffWithOptions: (@MainActor (AgentForkSource, WorkspacePaneIdentity?, Bool) async -> AgentHandoffPreparationResult?)? = nil,
        executeHandoff: (@MainActor (ForkAgentSession, WorkspacePaneIdentity?) async throws -> String)? = nil
    ) {
        self.source = source
        self.core = core
        self.refresh = refresh
        self.refreshScan = refreshScan
        self.inherit = inherit
        self.inheritWithOptions = inheritWithOptions
        self.sourceSettings = sourceSettings
        self.sourceContext = sourceContext
        self.sourceContextWithScan = sourceContextWithScan
        self.sourceContextWithOptions = sourceContextWithOptions
        self.sourceInvocation = sourceInvocation
        self.sourceInvocationWithOptions = sourceInvocationWithOptions
        self.providerOptions = providerOptions
        self.providerModelOptions = providerModelOptions
        self.launch = launch
        self.launchWithTitleOrigin = launchWithTitleOrigin
        self.prepareHandoff = prepareHandoff
        self.prepareHandoffWithOptions = prepareHandoffWithOptions
        self.executeHandoff = executeHandoff
    }

    private func performRefresh() async -> AgentCommandScanMode {
        if let refreshScan {
            return .preloaded(await refreshScan())
        }
        await refresh()
        return .preloaded(nil)
    }

    package func prepare(
        _ expected: AgentForkSource,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        includeHandoffPreview: Bool = true,
        awaitModelCatalog: Bool = true
    ) async throws -> AgentForkPreparation {
        let initialScan = await performRefresh()
        let captured = try validatedSource(expected, identity: expectedWorkspacePane)
        let validatedAgent: (any AgentSessionForking)?
        if captured.supportsFork {
            validatedAgent = try validate(captured)
        } else {
            guard captured.supportsHandoff, prepareHandoffWithOptions != nil || prepareHandoff != nil else {
                throw AgentForkError("This Agent is unavailable or does not support native Fork.")
            }
            validatedAgent = nil
        }

        // Run read-only Git worktree inspection (and lightweight Handoff target/
        // ancestor lookup when preview export is deferred) concurrently with
        // source/plugin preparation instead of waiting serially.
        enum WorktreeInspectOutcome: Sendable {
            case ready(AgentForkWorktree)
            case unavailable(String)
            case cancelled
        }
        @Dependency(AgentForkWorktreeClient.self) var worktrees
        let workingDirectory = captured.workingDirectory
        async let worktreeOutcome: WorktreeInspectOutcome = {
            do {
                return .ready(try await worktrees.inspect(workingDirectory))
            } catch is CancellationError {
                return .cancelled
            } catch {
                return .unavailable(error.localizedDescription)
            }
        }()
        let overlapLightweightHandoff = captured.supportsFork && !includeHandoffPreview && prepareHandoffWithOptions != nil
        async let concurrentHandoffOutcome: AgentHandoffPreparationResult? = {
            guard overlapLightweightHandoff, let prepareHandoffWithOptions else { return nil }
            return await prepareHandoffWithOptions(captured, expectedWorkspacePane, false)
        }()

        let settings: AgentForkPreparation.SourceSettings?
        let providers: [AgentProviderOption]?
        let resolvedProviderModelOptions: [String: [AgentModelOption]]?
        if let agent = validatedAgent {
            let preloadedInvocation: AgentResumeInvocation?
            if let sourceContextWithOptions {
                let context = try await sourceContextWithOptions(captured, initialScan, awaitModelCatalog)
                settings = context.settings
                preloadedInvocation = context.invocation
            } else if let sourceContextWithScan {
                let context = try await sourceContextWithScan(captured, initialScan)
                settings = context.settings
                preloadedInvocation = context.invocation
            } else if let sourceContext {
                let context = try await sourceContext(captured)
                settings = context.settings
                preloadedInvocation = context.invocation
            } else {
                settings = try await sourceSettings(captured)
                preloadedInvocation = nil
            }
            let hasSideEffects = await agent.forkHasSideEffects(for: nil, inheriting: false)
            if settings == nil {
                if hasSideEffects {
                    try await validateForkPreflight(
                        agent,
                        source: captured,
                        projectPath: captured.workingDirectory,
                        targetProviderID: nil,
                        inheriting: false,
                        modelOptions: nil,
                        preloadedInvocation: preloadedInvocation
                    )
                } else {
                    _ = try await forkCommand(
                        agent,
                        source: captured,
                        projectPath: captured.workingDirectory,
                        targetProviderID: nil,
                        modelOptions: nil,
                        preloadedInvocation: preloadedInvocation
                    )
                }
            } else {
                // D05: Even when sourceSettings was captured, run non-mutating
                // plugin preflight so missing history surfaces during prepare.
                try await validateForkPreflight(
                    agent,
                    source: captured,
                    projectPath: captured.workingDirectory,
                    targetProviderID: nil,
                    inheriting: false,
                    modelOptions: nil,
                    preloadedInvocation: preloadedInvocation
                )
            }
            if let providerOptions {
                providers = await providerOptions(captured.pluginID)
            } else if let selecting = agent as? any AgentProviderSelecting {
                providers = await selecting.providerOptions()
            } else {
                providers = []
            }
            if let providerModelOptions {
                let catalog = await providerModelOptions(captured.pluginID)
                resolvedProviderModelOptions = catalog.isEmpty ? nil : catalog
            } else {
                resolvedProviderModelOptions = nil
            }
            _ = try validate(captured)
        } else {
            settings = nil
            providers = nil
            resolvedProviderModelOptions = nil
        }

        let plan: AgentForkWorktree?
        let unavailableReason: String?
        switch await worktreeOutcome {
        case let .ready(worktree):
            plan = worktree
            unavailableReason = nil
        case let .unavailable(reason):
            plan = nil
            unavailableReason = reason
        case .cancelled:
            throw CancellationError()
        }
        if captured.supportsFork {
            _ = try validate(captured)
        } else {
            _ = try validatedSource(captured)
        }
        let handoff: AgentHandoffPreparationResult? = if overlapLightweightHandoff {
            await concurrentHandoffOutcome
        } else if let prepareHandoffWithOptions {
            await prepareHandoffWithOptions(captured, expectedWorkspacePane, includeHandoffPreview)
        } else {
            await prepareHandoff?(captured, expectedWorkspacePane)
        }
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
            handoffReturnTargets: handoff?.returnTargets,
            providerModelOptions: resolvedProviderModelOptions
        )
    }

    package func fork(_ request: ForkAgentSession, expectedWorkspacePane: WorkspacePaneIdentity? = nil, creationID: UUID? = nil) async throws -> String {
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
        let initialScan = await performRefresh()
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
        let task = Task { try await perform(request, source: captured, creationID: creationID, initialScan: initialScan) }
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

    private func perform(
        _ request: ForkAgentSession,
        source: AgentForkSource,
        creationID: UUID?,
        initialScan: AgentCommandScanMode
    ) async throws -> String {
        var createdWorktree: String?
        var createdSession: AgentForkCreatedSession?
        var preparing = true
        let targetedFork = creationID != nil && request.inheritsSourceConfiguration == true && request.worktree == nil
        var mayHaveCopied = false
        let requestModelOptions = Self.modelOptions(from: request)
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
            let hasSideEffects = await agent.forkHasSideEffects(
                for: request.targetProviderID,
                inheriting: request.inheritsSourceConfiguration == true
            )
            // Provider-capable plugins (Codex/Traex/Claude/Antigravity) implement
            // read-only `validateFork`; for inherited Worktree forks we validate
            // before creating the worktree instead of running `forkCommand` twice
            // (which would trigger config.toml / model_catalog_json writes before
            // worktree creation while keeping non-worktree Orbie retry semantics
            // intact via `hasSideEffects`, R17).
            let useReadOnlyPreflightBeforeWorktree = request.worktree != nil
                && (hasSideEffects || (request.inheritsSourceConfiguration == true && agent is any AgentProviderForking))
            let prebuiltCommand: AgentForkLaunch?
            if hasSideEffects || useReadOnlyPreflightBeforeWorktree {
                if request.worktree != nil {
                    try await validateForkPreflight(
                        agent,
                        source: source,
                        projectPath: directory,
                        targetProviderID: request.targetProviderID,
                        inheriting: request.inheritsSourceConfiguration == true,
                        modelOptions: requestModelOptions,
                        scanMode: initialScan,
                        includeLiveModels: Self.needsSourceLiveModel(for: request)
                    )
                }
                prebuiltCommand = nil
            } else {
                prebuiltCommand = try await forkCommand(
                    agent,
                    source: source,
                    projectPath: directory,
                    request: request,
                    scanMode: initialScan
                )
            }
            _ = try validate(source)
            let postWorktreeScan: AgentCommandScanMode
            if let worktree = request.worktree {
                @Dependency(AgentForkWorktreeClient.self) var worktrees
                guard let sourceDirectory else { throw AgentForkError("The source directory is unavailable.") }
                directory = try await worktrees.create(sourceDirectory, worktree)
                createdWorktree = directory
                // Worktree checkout can take seconds; re-scan source process/pane state
                // before any post-worktree native copy or launch.
                postWorktreeScan = await performRefresh()
            } else {
                // Non-worktree Fork just ran `initialScan` immediately before resolving
                // `directory` (or already validated via `prebuiltCommand`), avoiding a
                // duplicate full-server tmux scan while preserving `validateForkProcess`.
                postWorktreeScan = initialScan
            }
            _ = try validate(source)
            // Some engines create a native conversation while building the command.
            // A later failure to open the tmux window cannot undo that Fork.
            mayHaveCopied = hasSideEffects
            let forkCommand: AgentForkLaunch = if let prebuiltCommand, request.worktree == nil {
                prebuiltCommand
            } else {
                try await forkCommand(
                    agent,
                    source: source,
                    projectPath: directory,
                    request: request,
                    scanMode: postWorktreeScan
                )
            }
            createdSession = forkCommand.createdSession
            _ = try validate(source)
            let windowName = request.windowName ?? request.worktree?.name ?? (forkCommand.command.command as NSString).lastPathComponent.appending(" fork")
            let titleOrigin: TmuxWindowTitleOrigin = (request.windowName?.isEmpty == false || request.worktree != nil || creationID != nil)
                ? .explicitManual
                : .automaticFollowing
            preparing = false
            let launchPrep = RoomLaunchPreparation(workingDirectory: directory, fork: forkCommand)
            if let launchWithTitleOrigin {
                return try await launchWithTitleOrigin(source, windowName, titleOrigin, launchPrep, request.targetProviderID, creationID, request.inheritsSourceConfiguration == true)
            }
            return try await launch(source, windowName, launchPrep, request.targetProviderID, creationID, request.inheritsSourceConfiguration == true)
        } catch {
            #if os(macOS)
                let underlyingVaultError: VaultError? = if let wrapped = error as? WorktreeVaultLaunchError {
                    wrapped.vaultError
                } else if let wrapped = error as? VaultWrappedError {
                    wrapped.vaultError
                } else if let direct = error as? VaultError {
                    direct
                } else {
                    nil
                }
            #endif
            if let created = createdSession {
                var lines = [error.localizedDescription]
                if let createdWorktree {
                    lines.append("The new worktree is kept at \(createdWorktree).")
                }
                lines.append("The forked session was already created in \(created.targetAccountLabel) (session ID: \(created.sessionID)) and was preserved.")
                lines.append("Resume it directly with: \(created.recoveryCommand)")
                let combined = lines.joined(separator: "\n")
                #if os(macOS)
                    if let underlyingVaultError {
                        throw WorktreeVaultLaunchError(vaultError: underlyingVaultError, descriptionText: combined)
                    }
                #endif
                throw AgentForkError(combined)
            }
            let beforeCopy = !mayHaveCopied || (preparing && error is AgentForkPreflightError)
            if targetedFork && beforeCopy && (preparing || error is OrbieSessionPlacement.NotStarted) {
                throw OrbieSessionPlacement.NotStarted(reason: error.localizedDescription)
            }
            if let createdWorktree {
                let message = error.localizedDescription + "\nThe new worktree is kept at \(createdWorktree). Check it before retrying."
                #if os(macOS)
                    if let underlyingVaultError {
                        throw WorktreeVaultLaunchError(vaultError: underlyingVaultError, descriptionText: message)
                    }
                #endif
                throw AgentForkError(message)
            }
            #if os(macOS)
                if let wrapped = error as? VaultWrappedError {
                    throw WorktreeVaultLaunchError(vaultError: wrapped.vaultError, descriptionText: wrapped.descriptionText)
                }
                if let underlyingVaultError {
                    throw underlyingVaultError
                }
            #endif
            if !preparing || error is OrbieSessionPlacement.NotStarted {
                throw AgentForkError(error.localizedDescription)
            }
            throw (error as? AgentForkPreflightError)?.underlying ?? error
        }
    }

    private static func modelOptions(from request: ForkAgentSession) -> AgentForkModelOptions? {
        guard request.usesForkModelCustomization else { return nil }
        return AgentForkModelOptions(
            policy: request.modelPolicy,
            selection: request.modelSelection,
            customEffort: request.customEffort
        )
    }

    private static func needsSourceLiveModel(for request: ForkAgentSession) -> Bool {
        if request.inheritsSourceConfiguration == true {
            return true
        }
        switch request.modelPolicy {
        case .targetDefault,
             .custom:
            return false
        case .inheritSource,
             nil:
            return true
        }
    }

    private func resolveSourceInvocation(
        for agent: any AgentSessionForking,
        source: AgentForkSource,
        preloadedInvocation: AgentResumeInvocation? = nil,
        scanMode: AgentCommandScanMode = .fresh,
        includeLiveModels: Bool = true
    ) async throws -> AgentResumeInvocation? {
        guard agent is any AgentSourceSessionForking else { return nil }
        if let preloadedInvocation {
            return preloadedInvocation
        }
        if let sourceInvocationWithOptions {
            return try await sourceInvocationWithOptions(source, scanMode, includeLiveModels)
        }
        guard let sourceInvocation else {
            if agent is any AgentProviderForking {
                return nil
            }
            throw AgentForkError("The source Agent process configuration is unavailable.")
        }
        // When wired (including the real Host), never swallow identity verification,
        // host-shutdown, or process-inspection failures.
        return try await sourceInvocation(source)
    }

    private func validateForkPreflight(
        _ agent: any AgentSessionForking,
        source: AgentForkSource,
        projectPath: String,
        targetProviderID: String?,
        inheriting: Bool,
        modelOptions: AgentForkModelOptions?,
        preloadedInvocation: AgentResumeInvocation? = nil,
        scanMode: AgentCommandScanMode = .fresh,
        includeLiveModels: Bool = true
    ) async throws {
        if !(agent is any AgentProviderForking), targetProviderID != nil {
            throw AgentProviderError("This Agent does not support Forking into a different Provider.")
        }
        let invocation = try await resolveSourceInvocation(
            for: agent,
            source: source,
            preloadedInvocation: preloadedInvocation,
            scanMode: scanMode,
            includeLiveModels: includeLiveModels
        )
        try await agent.validateFork(
            sessionID: source.sessionID,
            projectPath: projectPath,
            locatingWith: invocation,
            inheriting: inheriting,
            targetProviderID: targetProviderID,
            modelOptions: modelOptions
        )
    }

    private func validate(_ expected: AgentForkSource) throws -> any AgentSessionForking {
        _ = try validatedSource(expected)
        guard let agent = core(expected.pluginID) else { throw AgentForkError("This Agent is unavailable or does not support native Fork.") }
        return agent
    }

    private func forkCommand(
        _ agent: any AgentSessionForking,
        source: AgentForkSource,
        projectPath: String,
        request: ForkAgentSession,
        scanMode: AgentCommandScanMode = .fresh
    ) async throws -> AgentForkLaunch {
        if request.inheritsSourceConfiguration == true {
            if let inheritWithOptions {
                return try await inheritWithOptions(source, projectPath, scanMode)
            }
            return try await inherit(source, projectPath)
        }
        return try await forkCommand(
            agent,
            source: source,
            projectPath: projectPath,
            targetProviderID: request.targetProviderID,
            modelOptions: Self.modelOptions(from: request),
            scanMode: scanMode,
            includeLiveModels: Self.needsSourceLiveModel(for: request)
        )
    }

    private func forkCommand(
        _ agent: any AgentSessionForking,
        source: AgentForkSource,
        projectPath: String,
        targetProviderID: String?,
        modelOptions: AgentForkModelOptions?,
        preloadedInvocation: AgentResumeInvocation? = nil,
        scanMode: AgentCommandScanMode = .fresh,
        includeLiveModels: Bool = true
    ) async throws -> AgentForkLaunch {
        if let selecting = agent as? any AgentProviderForking {
            let invocation: AgentResumeInvocation?
            do {
                invocation = try await resolveSourceInvocation(
                    for: agent,
                    source: source,
                    preloadedInvocation: preloadedInvocation,
                    scanMode: scanMode,
                    includeLiveModels: includeLiveModels
                )
            } catch {
                throw AgentForkPreflightError(error)
            }
            return try await selecting.commandForFork(
                sessionID: source.sessionID,
                projectPath: projectPath,
                targetProviderID: targetProviderID,
                locatingWith: invocation,
                modelOptions: modelOptions
            )
        }
        guard targetProviderID == nil else {
            throw AgentProviderError("This Agent does not support Forking into a different Provider.")
        }
        if modelOptions?.hasExplicitCustomization == true {
            throw AgentForkError("This Agent does not support customizing Model and Reasoning Effort when Forking.")
        }
        if let locating = agent as? any AgentSourceSessionForking {
            let invocation: AgentResumeInvocation?
            do {
                invocation = try await resolveSourceInvocation(
                    for: agent,
                    source: source,
                    preloadedInvocation: preloadedInvocation,
                    scanMode: scanMode,
                    includeLiveModels: includeLiveModels
                )
            } catch {
                throw AgentForkPreflightError(error)
            }
            guard let invocation else {
                throw AgentForkPreflightError(AgentForkError("The source Agent process configuration is unavailable."))
            }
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
