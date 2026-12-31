#if os(macOS)
    import CtrlxCore
    import Dependencies
    import Foundation
    import Observation

    package enum AgentCLIOperationKind: Equatable, Sendable {
        case check
        case install
        case maintain(AgentCLIMaintenanceAction)

        package var isMutating: Bool {
            self != .check
        }
    }

    package enum AgentCLIBannerOutcome: Equatable, Sendable {
        case succeeded(installedVersion: String)
        case failed(targetVersion: String?, message: String)
    }

    package struct AgentCLIActiveUpdate: Identifiable, Equatable, Sendable {
        package let agent: InstallableAgentCLI
        package let phase: String?
        package let startedAt: Date?

        package var id: String {
            agent.id
        }
    }

    package struct AgentCLIBannerOutcomeItem: Identifiable, Equatable, Sendable {
        package let agent: InstallableAgentCLI
        package let outcome: AgentCLIBannerOutcome

        package var id: String {
            agent.id
        }
    }

    package struct AgentCLIInstallation {
        package var availability: AgentCLIAvailability?
        package var managedInstallation: AgentCLIManagedInstallation?
        package var latestVersion: String?
        package var latestVersionSource: AgentCLIReleaseSource?
        package var latestCheckedAt: Date?
        package var updateCheckError: String?
        package var activeOperation: AgentCLIOperationKind?
        package var phase: String?
        package var startedAt: Date?
        package var error: String?
        package var log = ""

        package init(
            availability: AgentCLIAvailability? = nil,
            managedInstallation: AgentCLIManagedInstallation? = nil,
            latestVersion: String? = nil,
            latestVersionSource: AgentCLIReleaseSource? = nil,
            latestCheckedAt: Date? = nil,
            updateCheckError: String? = nil,
            activeOperation: AgentCLIOperationKind? = nil,
            phase: String? = nil,
            startedAt: Date? = nil,
            error: String? = nil,
            log: String = ""
        ) {
            self.availability = availability
            self.managedInstallation = managedInstallation
            self.latestVersion = latestVersion
            self.latestVersionSource = latestVersionSource
            self.latestCheckedAt = latestCheckedAt
            self.updateCheckError = updateCheckError
            self.activeOperation = activeOperation
            self.phase = phase
            self.startedAt = startedAt
            self.error = error
            self.log = log
        }

        package var isBusy: Bool {
            activeOperation != nil
        }

        package var isPerformingOperation: Bool {
            activeOperation?.isMutating == true
        }

        package var isUpdating: Bool {
            activeOperation == .maintain(.update)
        }

        package var installedVersion: String? {
            guard case let .available(_, version, _) = availability else { return nil }
            return AgentCLIVersion.number(in: version)
        }

        package var updateAvailable: Bool {
            guard
                let installedVersion,
                let latestVersion
            else { return false }
            return AgentCLIVersion.isNewer(latestVersion, than: installedVersion)
        }

        package var updateErrorMessages: [String] {
            [error, updateCheckError].compactMap { $0 }.reduce(into: []) { messages, message in
                if !messages.contains(message) {
                    messages.append(message)
                }
            }
        }
    }

    package struct AgentCLIUpdate: Identifiable, Equatable, Sendable {
        package let agent: InstallableAgentCLI
        package let installedVersion: String
        package let latestVersion: String

        package var id: String {
            "\(agent.id):\(latestVersion)"
        }
    }

    package enum AgentCLICommandSettings {
        package static func command(in data: Data, agent: InstallableAgentCLI) -> String {
            let settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            return settings?["command_path"] as? String ?? agent.command
        }

        package static func adopting(_ path: String, expectedCommand: String, agent: InstallableAgentCLI, data: Data) throws -> Data {
            let object: Any = data.isEmpty ? [String: String]() : try JSONSerialization.jsonObject(with: data)
            guard var settings = object as? [String: Any] else { throw AgentCLIError(message: "Agent settings must be a JSON object.") }
            let current = settings["command_path"] as? String ?? agent.command
            guard current == expectedCommand else {
                throw AgentCLIError(message: "Command settings changed during installation. Check the path in Agents settings.")
            }
            settings["command_path"] = path
            return try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])
        }
    }

    /// App-owned work survives closing windows. Different agents run in parallel,
    /// while same-agent operations serialize and share locks with plugin maintenance.
    @Observable @MainActor
    final package class AgentCLIInstallations {
        package private(set) var entries: [InstallableAgentCLI: AgentCLIInstallation] = [:]
        package private(set) var bannerOutcomes: [InstallableAgentCLI: AgentCLIBannerOutcome] = [:]
        package private(set) var startupPromptPending = false
        package private(set) var commandRevision = 0
        package var remindAtStartup: Bool {
            didSet { preferences.setBool(remindAtStartup, Self.reminderKey) }
        }

        package var isBusy: Bool {
            entries.values.contains(where: \.isBusy)
        }

        package var isPerformingOperation: Bool {
            entries.values.contains(where: \.isPerformingOperation)
        }

        package func isBusy(_ agent: InstallableAgentCLI) -> Bool {
            entries[agent]?.isBusy == true
        }

        package func isUpdating(_ agent: InstallableAgentCLI) -> Bool {
            entries[agent]?.isUpdating == true
        }

        package static let reminderKey = "agentCLI.remindAtStartup"
        @ObservationIgnored @Dependency(AgentCLIClient.self) private var client
        @ObservationIgnored @Dependency(PreferencesService.self) private var preferences
        @ObservationIgnored private var tasks: [InstallableAgentCLI: Task<Void, Never>] = [:]
        @ObservationIgnored private var taskIDs: [InstallableAgentCLI: UUID] = [:]
        @ObservationIgnored private var bannerTargetSources: [InstallableAgentCLI: AgentCLIReleaseSource] = [:]
        @ObservationIgnored private var startupMonitorTask: Task<Void, Never>?
        @ObservationIgnored private var startupChecked = false
        @ObservationIgnored private var startupPromptSuppressed = false
        @ObservationIgnored private var isStopping = false
        @ObservationIgnored private let reminders: AgentUpdateReminderStore
        @ObservationIgnored private let coordinator: AgentMaintenanceCoordinator
        private let command: (InstallableAgentCLI) -> String
        private let useInstalledCommand: (InstallableAgentCLI, String, String) async throws -> Void

        package init(
            reminders: AgentUpdateReminderStore,
            coordinator: AgentMaintenanceCoordinator = AgentMaintenanceCoordinator(),
            command: @escaping (InstallableAgentCLI) -> String,
            useInstalledCommand: @escaping (InstallableAgentCLI, String, String) async throws -> Void
        ) {
            self.reminders = reminders
            self.coordinator = coordinator
            self.command = command
            self.useInstalledCommand = useInstalledCommand
            @Dependency(PreferencesService.self) var preferences
            self.remindAtStartup = preferences.optionalBool(Self.reminderKey) ?? true
        }

        package var missing: [InstallableAgentCLI] {
            InstallableAgentCLI.allCases.filter { entries[$0]?.availability == .missing }
        }

        package var updates: [AgentCLIUpdate] {
            let candidates = InstallableAgentCLI.allCases.compactMap { agent -> AgentCLIUpdate? in
                guard
                    let entry = entries[agent],
                    !entry.isUpdating,
                    bannerOutcomes[agent] == nil,
                    let installedVersion = entry.installedVersion,
                    let latestVersion = entry.latestVersion,
                    AgentCLIVersion.isNewer(latestVersion, than: installedVersion),
                    reminders.shouldShow(.cli(agentID: agent.id, version: latestVersion))
                else { return nil }
                return AgentCLIUpdate(agent: agent, installedVersion: installedVersion, latestVersion: latestVersion)
            }
            let idle = candidates.filter { !isBusy($0.agent) }
            let busy = candidates.filter { isBusy($0.agent) }
            return idle + busy
        }

        package var activeUpdates: [AgentCLIActiveUpdate] {
            InstallableAgentCLI.allCases.compactMap { agent in
                guard let entry = entries[agent], entry.isUpdating else { return nil }
                return AgentCLIActiveUpdate(agent: agent, phase: entry.phase, startedAt: entry.startedAt)
            }
        }

        package var bannerOutcomeItems: [AgentCLIBannerOutcomeItem] {
            InstallableAgentCLI.allCases.compactMap { agent in
                guard let outcome = bannerOutcomes[agent] else { return nil }
                return AgentCLIBannerOutcomeItem(agent: agent, outcome: outcome)
            }
        }

        package func start() {
            guard !startupChecked, !isStopping else { return }
            startupChecked = true
            refresh(atStartup: true)
        }

        package func consumeStartupPrompt(isActive: Bool) -> Bool {
            guard isActive, startupPromptPending, !isBusy else { return false }
            startupPromptPending = false
            return remindAtStartup && !missing.isEmpty
        }

        package func dismissStartupPrompt() {
            startupPromptPending = false
            startupPromptSuppressed = true
        }

        package func refresh(atStartup: Bool = false) {
            guard !isStopping else { return }
            let idleAgents = InstallableAgentCLI.allCases.filter { tasks[$0] == nil }
            guard !idleAgents.isEmpty else { return }
            var launched: [Task<Void, Never>] = []
            for agent in idleAgents {
                launched.append(startCheckTask(for: agent))
            }
            if atStartup {
                startupMonitorTask?.cancel()
                startupMonitorTask = Task {
                    defer { startupMonitorTask = nil }
                    for task in launched {
                        await task.value
                    }
                    guard !Task.isCancelled, !startupPromptSuppressed else { return }
                    startupPromptPending = remindAtStartup && !missing.isEmpty
                }
            }
        }

        package func refresh(_ agent: InstallableAgentCLI) {
            guard !isStopping, tasks[agent] == nil else { return }
            _ = startCheckTask(for: agent)
        }

        package func dismiss(_ update: AgentCLIUpdate) {
            guard entries[update.agent]?.latestVersion == update.latestVersion else { return }
            reminders.dismiss(.cli(agentID: update.agent.id, version: update.latestVersion))
        }

        package func dismissBannerOutcome(_ agent: InstallableAgentCLI) {
            let failedSource = bannerTargetSources.removeValue(forKey: agent)
            guard let outcome = bannerOutcomes.removeValue(forKey: agent) else { return }
            let entry = entries[agent]
            guard entry?.activeOperation != .check else { return }
            let liveSource = client.releaseSource(agent, entry?.managedInstallation)
                ?? entry?.latestVersionSource
            let sameSource = failedSource == nil || liveSource == failedSource
            if
                case let .failed(targetVersion, _) = outcome,
                let targetVersion,
                sameSource,
                entry?.latestVersion == nil || entry?.latestVersion == targetVersion {
                reminders.dismiss(.cli(agentID: agent.id, version: targetVersion))
            }
        }

        package func dismissSucceededBannerOutcomes() {
            bannerOutcomes = bannerOutcomes.filter { _, outcome in
                if case .succeeded = outcome {
                    return false
                }
                return true
            }
        }

        package func startBannerUpdate(_ update: AgentCLIUpdate) {
            guard
                tasks[update.agent] == nil,
                entries[update.agent]?.managedInstallation != nil,
                entries[update.agent]?.latestVersion == update.latestVersion,
                entries[update.agent]?.updateAvailable == true
            else { return }
            maintain(
                update.agent,
                action: .update,
                trackInBanner: true,
                expectedTargetVersion: update.latestVersion,
                expectedTargetSource: entries[update.agent]?.latestVersionSource
            )
        }

        package func retryBannerUpdate(_ agent: InstallableAgentCLI) {
            guard tasks[agent] == nil, entries[agent]?.managedInstallation != nil else { return }
            if let entry = entries[agent], entry.installedVersion != nil, entry.latestVersion != nil, !entry.updateAvailable {
                bannerOutcomes.removeValue(forKey: agent)
                bannerTargetSources.removeValue(forKey: agent)
                return
            }
            let previousTarget: String? = if case let .failed(targetVersion, _) = bannerOutcomes[agent] {
                targetVersion
            } else {
                nil
            }
            let expectedVersion = entries[agent]?.latestVersion ?? previousTarget
            guard expectedVersion != nil else {
                retryUnverifiedBannerUpdate(agent)
                return
            }
            let expectedSource = entries[agent]?.latestVersion != nil
                ? entries[agent]?.latestVersionSource
                : bannerTargetSources[agent]
            maintain(
                agent,
                action: .update,
                trackInBanner: true,
                expectedTargetVersion: expectedVersion,
                expectedTargetSource: expectedSource
            )
        }

        private func retryUnverifiedBannerUpdate(_ agent: InstallableAgentCLI) {
            guard !isStopping, tasks[agent] == nil, entries[agent]?.managedInstallation != nil else { return }
            startupPromptPending = false
            startupPromptSuppressed = true
            let taskID = UUID()
            entries[agent, default: .init()].activeOperation = .maintain(.update)
            entries[agent]?.error = nil
            entries[agent]?.startedAt = Date()
            entries[agent]?.phase = "Checking latest version"
            bannerOutcomes.removeValue(forKey: agent)
            bannerTargetSources.removeValue(forKey: agent)
            taskIDs[agent] = taskID
            tasks[agent] = Task {
                defer {
                    if releaseTask(for: agent, id: taskID) {
                        entries[agent]?.activeOperation = nil
                        entries[agent]?.phase = nil
                        entries[agent]?.startedAt = nil
                    }
                }
                await check(agent)
                if Task.isCancelled {
                    if !isStopping {
                        let message = "Operation cancelled. Any completed files were kept."
                        entries[agent]?.error = message
                        recordFailedBannerOutcome(for: agent, targetVersion: nil, targetSource: nil, message: message)
                    }
                    return
                }
                guard !isStopping else { return }
                let entry = entries[agent] ?? .init()
                guard let installed = entry.installedVersion else {
                    let message = "\(agent.cliDisplayName) could not be verified. Review in Settings."
                    entries[agent]?.error = message
                    recordFailedBannerOutcome(for: agent, targetVersion: nil, targetSource: nil, message: message)
                    return
                }
                guard let latest = entry.latestVersion, let source = entry.latestVersionSource else {
                    let detail = entry.updateCheckError.map { " (\($0))" } ?? ""
                    let message = "\(agent.cliDisplayName) is now on v\(installed), but the current channel's latest version could not be checked\(detail). Retry later or review in Settings."
                    entries[agent]?.error = message
                    recordFailedBannerOutcome(for: agent, targetVersion: nil, targetSource: nil, message: message)
                    return
                }
                guard let capturedTarget = entry.managedInstallation else {
                    return
                }
                guard entry.updateAvailable else {
                    bannerTargetSources.removeValue(forKey: agent)
                    if !AgentCLIVersion.isNewer(installed, than: latest) {
                        bannerOutcomes[agent] = .succeeded(installedVersion: installed)
                    }
                    return
                }
                entries[agent]?.log = ""
                await performMaintenance(
                    agent,
                    action: .update,
                    capturedTarget: capturedTarget,
                    expectedCommand: command(agent),
                    targetVersion: latest,
                    targetReleaseSource: source,
                    trackInBanner: true
                )
            }
        }

        package func install(_ selected: Set<InstallableAgentCLI>) {
            let agents = InstallableAgentCLI.allCases.filter {
                selected.contains($0) && missing.contains($0) && tasks[$0] == nil
            }
            guard !isStopping, !agents.isEmpty else { return }
            let expectedCommands = Dictionary(uniqueKeysWithValues: agents.map { ($0, command($0)) })
            startupPromptPending = false
            startupPromptSuppressed = true
            let batchID = UUID()
            for agent in agents {
                entries[agent, default: .init()].activeOperation = .install
                entries[agent]?.error = nil
                entries[agent]?.log = ""
                entries[agent]?.phase = "Waiting to install"
                entries[agent]?.startedAt = nil
                bannerOutcomes.removeValue(forKey: agent)
                bannerTargetSources.removeValue(forKey: agent)
                taskIDs[agent] = batchID
            }
            let task = Task {
                defer {
                    for agent in agents where releaseTask(for: agent, id: batchID) {
                        entries[agent]?.activeOperation = nil
                        entries[agent]?.phase = nil
                        entries[agent]?.startedAt = nil
                    }
                }
                for agent in agents {
                    guard !Task.isCancelled else { return }
                    await performInstall(agent, expectedCommand: expectedCommands[agent] ?? command(agent))
                    if releaseTask(for: agent, id: batchID) {
                        entries[agent]?.activeOperation = nil
                        entries[agent]?.phase = nil
                        entries[agent]?.startedAt = nil
                    }
                }
            }
            for agent in agents {
                tasks[agent] = task
            }
        }

        package func maintain(
            _ agent: InstallableAgentCLI,
            action: AgentCLIMaintenanceAction,
            trackInBanner: Bool = false,
            expectedTargetVersion: String? = nil,
            expectedTargetSource: AgentCLIReleaseSource? = nil
        ) {
            guard !isStopping, tasks[agent] == nil, let capturedTarget = entries[agent]?.managedInstallation else { return }
            startupPromptPending = false
            startupPromptSuppressed = true
            let expectedCommand = command(agent)
            let targetVersion = expectedTargetVersion ?? entries[agent]?.latestVersion
            let targetReleaseSource = expectedTargetSource ?? entries[agent]?.latestVersionSource ?? client.releaseSource(agent, capturedTarget)
            let taskID = UUID()
            entries[agent, default: .init()].activeOperation = .maintain(action)
            entries[agent]?.error = nil
            entries[agent]?.log = ""
            entries[agent]?.startedAt = Date()
            entries[agent]?.phase = "Checking installation"
            bannerOutcomes.removeValue(forKey: agent)
            bannerTargetSources.removeValue(forKey: agent)
            taskIDs[agent] = taskID
            tasks[agent] = Task {
                defer {
                    if releaseTask(for: agent, id: taskID) {
                        entries[agent]?.activeOperation = nil
                        entries[agent]?.phase = nil
                        entries[agent]?.startedAt = nil
                    }
                }
                await performMaintenance(
                    agent,
                    action: action,
                    capturedTarget: capturedTarget,
                    expectedCommand: expectedCommand,
                    targetVersion: targetVersion,
                    targetReleaseSource: targetReleaseSource,
                    trackInBanner: trackInBanner
                )
            }
        }

        package func cancel() {
            startupMonitorTask?.cancel()
            for task in tasks.values {
                task.cancel()
            }
        }

        package func cancel(_ agent: InstallableAgentCLI) {
            tasks[agent]?.cancel()
        }

        package func cancelUpdates() {
            for agent in InstallableAgentCLI.allCases where entries[agent]?.isUpdating == true {
                tasks[agent]?.cancel()
            }
        }

        package func waitForOperation() async {
            while true {
                let running = Array(tasks.values)
                let startup = startupMonitorTask
                guard !running.isEmpty || startup != nil else { return }
                for task in running {
                    await task.value
                }
                if let startup {
                    await startup.value
                }
            }
        }

        package func beginStopping() {
            isStopping = true
            cancel()
        }

        package func stop() async {
            beginStopping()
            await waitForOperation()
        }

        private func startCheckTask(for agent: InstallableAgentCLI) -> Task<Void, Never> {
            let taskID = UUID()
            entries[agent, default: .init()].activeOperation = .check
            taskIDs[agent] = taskID
            let task = Task {
                defer {
                    if releaseTask(for: agent, id: taskID) {
                        entries[agent]?.activeOperation = nil
                    }
                }
                await check(agent)
            }
            tasks[agent] = task
            return task
        }

        @discardableResult
        private func releaseTask(for agent: InstallableAgentCLI, id: UUID) -> Bool {
            guard taskIDs[agent] == id else { return false }
            tasks.removeValue(forKey: agent)
            taskIDs.removeValue(forKey: agent)
            return true
        }

        private func performInstall(_ agent: InstallableAgentCLI, expectedCommand: String) async {
            entries[agent, default: .init()].error = nil
            entries[agent]?.log = ""
            entries[agent]?.startedAt = Date()
            entries[agent]?.phase = "Checking installation"
            do {
                try Task.checkCancellation()
                let client = client
                try await coordinator.withAgentExclusive(agent.id, onWait: { [weak self] in
                    await MainActor.run {
                        self?.entries[agent]?.phase = "Waiting for CtrlX plugin update"
                    }
                }) { [weak self] in
                    try Task.checkCancellation()
                    guard let self else { throw CancellationError() }
                    // The user may have installed it elsewhere since the prompt appeared.
                    await MainActor.run {
                        self.entries[agent]?.phase = "Checking installation"
                    }
                    await check(agent)
                    let isMissing = await MainActor.run { self.entries[agent]?.availability == .missing }
                    guard isMissing else { return }
                    let currentCommand = await MainActor.run { self.command(agent) }
                    guard currentCommand == expectedCommand else {
                        throw AgentCLIError(message: "Command settings changed. Check again.")
                    }
                    try Task.checkCancellation()
                    try await client.install(agent) { [weak self] event in
                        await self?.receive(event, for: agent)
                    }
                    await MainActor.run {
                        self.entries[agent]?.phase = "Verifying installation"
                    }
                    let result = await client.inspect(agent, agent.nativePath())
                    guard case let .available(path, _, _) = result else {
                        throw AgentCLIError(message: "Installer finished, but the native CLI could not be verified. Check the log and Agents command path.")
                    }
                    try await self.adoptInstalledCommand(agent, path: path, expectedCommand: expectedCommand)
                    let managed = await client.managedInstallation(agent, path)
                    await MainActor.run {
                        self.entries[agent]?.availability = result
                        self.entries[agent]?.managedInstallation = managed
                    }
                }
            } catch {
                if !isStopping {
                    // Cancellation is not rollback. Recheck using an uncancelled task before offering Retry.
                    await Task { await check(agent) }.value
                }
                entries[agent]?.error = Task.isCancelled ? "Operation cancelled. Any completed files were kept." : error.localizedDescription
            }
        }

        private struct ReleaseChannelChangedError: LocalizedError, Sendable {
            package var errorDescription: String? {
                "The agent release channel changed. Check again before retrying."
            }
        }

        private func performMaintenance(
            _ agent: InstallableAgentCLI,
            action: AgentCLIMaintenanceAction,
            capturedTarget: AgentCLIManagedInstallation,
            expectedCommand: String,
            targetVersion: String?,
            targetReleaseSource: AgentCLIReleaseSource?,
            trackInBanner: Bool
        ) async {
            do {
                try Task.checkCancellation()
                let client = client
                let coordinator = coordinator
                let (result, updatedManaged) = try await coordinator.withAgentExclusive(agent.id, onWait: { [weak self] in
                    await MainActor.run {
                        self?.entries[agent]?.phase = "Waiting for CtrlX plugin update"
                    }
                }) { [weak self] in
                    guard let owner = self else { throw CancellationError() }
                    let runAction: @Sendable () async throws -> (AgentCLIAvailability, AgentCLIManagedInstallation?) = { [weak owner] in
                        try Task.checkCancellation()
                        guard let owner else { throw CancellationError() }
                        await MainActor.run {
                            owner.entries[agent]?.phase = "Checking installation"
                        }
                        let currentTarget = await client.managedInstallation(agent, expectedCommand)
                        let currentCommand = await MainActor.run { owner.command(agent) }
                        guard currentTarget == capturedTarget, currentCommand == expectedCommand else {
                            throw AgentCLIError(message: "The agent installation or command changed. Check again before retrying.")
                        }
                        if action == .update, let targetReleaseSource {
                            let currentReleaseSource = client.releaseSource(agent, currentTarget)
                            guard currentReleaseSource == targetReleaseSource else {
                                throw ReleaseChannelChangedError()
                            }
                        }
                        try await client.maintain(action, capturedTarget) { [weak owner] event in
                            await owner?.receive(event, for: agent)
                        }
                        await MainActor.run {
                            owner.entries[agent]?.phase = "Verifying agent launch"
                        }
                        let result = await client.inspect(agent, expectedCommand)
                        let commandAfter = await MainActor.run { owner.command(agent) }
                        guard commandAfter == expectedCommand, case .available = result else {
                            throw AgentCLIError(message: "The operation finished, but the configured agent could not be verified. Check the log and Agents command path.")
                        }
                        try await owner.repairCommandPathIfNeeded(result, for: agent, expectedCommand: expectedCommand)
                        let managed = await client.managedInstallation(agent, expectedCommand)
                        return (result, managed)
                    }
                    if action == .update, case let .homebrew(prefix, _) = capturedTarget.source {
                        return try await coordinator.withExclusive("homebrew:\(prefix)", onWait: { [weak owner] in
                            await MainActor.run {
                                owner?.entries[agent]?.phase = "Waiting for Homebrew"
                            }
                        }) {
                            try await runAction()
                        }
                    }
                    return try await runAction()
                }
                entries[agent]?.availability = result
                entries[agent]?.managedInstallation = updatedManaged
                let currentSource = client.releaseSource(agent, updatedManaged)
                let sourceChanged = targetReleaseSource != nil && currentSource != targetReleaseSource
                if sourceChanged {
                    entries[agent]?.latestVersion = nil
                    entries[agent]?.latestVersionSource = nil
                    entries[agent]?.latestCheckedAt = nil
                }
                let handlePostVerificationCancellation = {
                    let commandChanged = self.command(agent) != expectedCommand
                    let latestSource = commandChanged ? nil : self.client.releaseSource(agent, updatedManaged)
                    let didSourceChange = sourceChanged
                        || commandChanged
                        || (targetReleaseSource != nil && latestSource != targetReleaseSource)
                    if didSourceChange, latestSource == nil || self.entries[agent]?.latestVersionSource != latestSource {
                        self.entries[agent]?.latestVersion = nil
                        self.entries[agent]?.latestVersionSource = nil
                        self.entries[agent]?.latestCheckedAt = nil
                    }
                    guard !self.isStopping else { return }
                    let message = "Operation cancelled. Any completed files were kept."
                    self.entries[agent]?.error = message
                    if trackInBanner, action == .update {
                        let cancelledTarget = didSourceChange ? nil : (self.entries[agent]?.latestVersion ?? targetVersion)
                        let cancelledSource = self.entries[agent]?.latestVersion != nil
                            ? self.entries[agent]?.latestVersionSource
                            : (cancelledTarget == nil ? nil : latestSource)
                        self.recordFailedBannerOutcome(
                            for: agent,
                            targetVersion: cancelledTarget,
                            targetSource: cancelledSource,
                            message: message
                        )
                    }
                }
                if Task.isCancelled {
                    handlePostVerificationCancellation()
                    return
                }
                var installationChangedAfterUpdate = false
                if action == .update, !isStopping {
                    let currentInstalled = entries[agent]?.installedVersion
                    let staleTarget = sourceChanged ? nil : (entries[agent]?.latestVersion ?? targetVersion)
                    let shouldRecheckLatest: Bool = if sourceChanged {
                        true
                    } else if let currentInstalled, let staleTarget {
                        AgentCLIVersion.isNewer(staleTarget, than: currentInstalled)
                    } else {
                        trackInBanner && targetVersion == nil
                    }
                    if shouldRecheckLatest {
                        entries[agent]?.phase = "Checking latest version"
                        let checkResult = await checkLatestVersion(
                            agent,
                            installation: updatedManaged,
                            expectedCommand: expectedCommand
                        )
                        if Task.isCancelled || checkResult == .cancelled {
                            handlePostVerificationCancellation()
                            return
                        }
                        if checkResult == .installationChanged {
                            installationChangedAfterUpdate = true
                            let liveCommand = command(agent)
                            entries[agent]?.managedInstallation = liveCommand == expectedCommand
                                ? await client.managedInstallation(agent, expectedCommand)
                                : nil
                            entries[agent]?.updateCheckError = "The \(agent.name) installation or command changed during verification. Check again."
                        }
                    }
                }
                let finalSource = installationChangedAfterUpdate ? nil : client.releaseSource(agent, updatedManaged)
                let finalSourceChanged = sourceChanged
                    || installationChangedAfterUpdate
                    || (targetReleaseSource != nil && finalSource != targetReleaseSource)
                if finalSourceChanged, finalSource == nil || entries[agent]?.latestVersionSource != finalSource {
                    entries[agent]?.latestVersion = nil
                    entries[agent]?.latestVersionSource = nil
                    entries[agent]?.latestCheckedAt = nil
                }
                if trackInBanner, action == .update, !isStopping {
                    let entry = entries[agent] ?? .init()
                    let effectiveTarget = finalSourceChanged ? entry.latestVersion : (entry.latestVersion ?? targetVersion)
                    guard let installed = entry.installedVersion else {
                        let targetSuffix = effectiveTarget.map { " (expected v\($0))" } ?? ""
                        let message = "\(agent.cliDisplayName) update finished, but the installed version could not be verified\(targetSuffix). Review in Settings."
                        entries[agent]?.error = message
                        recordFailedBannerOutcome(
                            for: agent,
                            targetVersion: effectiveTarget,
                            targetSource: effectiveTarget == nil ? nil : (entry.latestVersionSource ?? finalSource),
                            message: message
                        )
                        return
                    }
                    guard let effectiveTarget else {
                        let detail = entry.updateCheckError.map { " (\($0))" } ?? ""
                        let message = "\(agent.cliDisplayName) is now on v\(installed), but the current channel's latest version could not be checked\(detail). Retry later or review in Settings."
                        entries[agent]?.error = message
                        recordFailedBannerOutcome(for: agent, targetVersion: nil, targetSource: nil, message: message)
                        return
                    }
                    if AgentCLIVersion.isNewer(effectiveTarget, than: installed) {
                        let message = "\(agent.cliDisplayName) is still on v\(installed) (latest v\(effectiveTarget)). Retry later or review in Settings."
                        entries[agent]?.error = message
                        recordFailedBannerOutcome(
                            for: agent,
                            targetVersion: effectiveTarget,
                            targetSource: entry.latestVersionSource ?? finalSource,
                            message: message
                        )
                    } else {
                        bannerTargetSources.removeValue(forKey: agent)
                        bannerOutcomes[agent] = .succeeded(installedVersion: installed)
                    }
                }
            } catch {
                if !isStopping {
                    // Cancellation is not rollback. Recheck using an uncancelled task before offering Retry.
                    await Task { await check(agent) }.value
                }
                let message = Task.isCancelled ? "Operation cancelled. Any completed files were kept." : error.localizedDescription
                entries[agent]?.error = message
                if trackInBanner, action == .update, !isStopping, !(error is ReleaseChannelChangedError) {
                    let currentSource = client.releaseSource(agent, entries[agent]?.managedInstallation)
                    let sourceChanged = targetReleaseSource != nil && currentSource != targetReleaseSource
                    let failedTarget = sourceChanged ? entries[agent]?.latestVersion : (entries[agent]?.latestVersion ?? targetVersion)
                    let failedSource = entries[agent]?.latestVersion != nil
                        ? entries[agent]?.latestVersionSource
                        : (sourceChanged ? nil : targetReleaseSource)
                    recordFailedBannerOutcome(for: agent, targetVersion: failedTarget, targetSource: failedSource, message: message)
                }
            }
        }

        private func recordFailedBannerOutcome(
            for agent: InstallableAgentCLI,
            targetVersion: String?,
            targetSource: AgentCLIReleaseSource?,
            message: String
        ) {
            bannerOutcomes[agent] = .failed(targetVersion: targetVersion, message: message)
            if targetVersion != nil, let targetSource {
                bannerTargetSources[agent] = targetSource
            } else {
                bannerTargetSources.removeValue(forKey: agent)
            }
        }

        private enum LatestVersionCheckResult: Equatable {
            case completed
            case installationChanged
            case cancelled
        }

        private func check(_ agent: InstallableAgentCLI) async {
            for attempt in 0..<2 {
                let expectedCommand = command(agent)
                let result = await client.inspect(agent, expectedCommand)
                let managedInstallation = await client.managedInstallation(agent, expectedCommand)
                guard !Task.isCancelled else { return }
                entries[agent, default: .init()].error = nil
                guard command(agent) == expectedCommand else {
                    entries[agent]?.availability = .unavailable("Command settings changed. Check again.")
                    entries[agent]?.managedInstallation = nil
                    entries[agent]?.latestVersion = nil
                    entries[agent]?.latestVersionSource = nil
                    entries[agent]?.latestCheckedAt = nil
                    reconcileBannerOutcomeAfterCheck(for: agent)
                    return
                }
                entries[agent, default: .init()].availability = result
                entries[agent]?.managedInstallation = managedInstallation
                if case .available = result {
                    let checkResult = await checkLatestVersion(
                        agent,
                        installation: managedInstallation,
                        expectedCommand: expectedCommand
                    )
                    switch checkResult {
                    case .cancelled:
                        return
                    case .installationChanged:
                        if attempt == 0 {
                            continue
                        }
                        entries[agent]?.latestVersion = nil
                        entries[agent]?.latestVersionSource = nil
                        entries[agent]?.latestCheckedAt = nil
                        if command(agent) != expectedCommand {
                            entries[agent]?.availability = .unavailable("Command settings changed. Check again.")
                            entries[agent]?.managedInstallation = nil
                        } else {
                            entries[agent]?.updateCheckError = "The \(agent.name) installation changed during the check. Check again."
                        }
                        reconcileBannerOutcomeAfterCheck(for: agent)
                        return
                    case .completed:
                        break
                    }
                } else {
                    entries[agent]?.latestVersion = nil
                    entries[agent]?.latestVersionSource = nil
                    entries[agent]?.latestCheckedAt = nil
                    entries[agent]?.updateCheckError = nil
                }
                reconcileBannerOutcomeAfterCheck(for: agent)
                do {
                    try await repairCommandPathIfNeeded(result, for: agent, expectedCommand: expectedCommand)
                } catch {
                    entries[agent]?.error = error.localizedDescription
                }
                return
            }
        }

        private func reconcileBannerOutcomeAfterCheck(for agent: InstallableAgentCLI) {
            guard let outcome = bannerOutcomes[agent], let entry = entries[agent] else { return }
            switch outcome {
            case .succeeded:
                if entry.updateAvailable {
                    bannerOutcomes.removeValue(forKey: agent)
                    bannerTargetSources.removeValue(forKey: agent)
                }
            case let .failed(targetVersion, _):
                let sourceMismatch = bannerTargetSources[agent] != nil && entry.latestVersionSource != bannerTargetSources[agent]
                if !entry.updateAvailable || entry.latestVersion != targetVersion || sourceMismatch {
                    bannerOutcomes.removeValue(forKey: agent)
                    bannerTargetSources.removeValue(forKey: agent)
                }
            }
        }

        private func checkLatestVersion(
            _ agent: InstallableAgentCLI,
            installation: AgentCLIManagedInstallation?,
            expectedCommand: String
        ) async -> LatestVersionCheckResult {
            let clearIfStaleOnCancel = {
                let commandChanged = self.command(agent) != expectedCommand
                let liveSource = commandChanged ? nil : self.client.releaseSource(agent, installation)
                if commandChanged || self.entries[agent]?.latestVersionSource != liveSource {
                    self.entries[agent]?.latestVersion = nil
                    self.entries[agent]?.latestVersionSource = nil
                    self.entries[agent]?.latestCheckedAt = nil
                }
            }
            for attempt in 0..<2 {
                let source = client.releaseSource(agent, installation)
                if entries[agent]?.latestVersionSource != source {
                    entries[agent]?.latestVersion = nil
                    entries[agent]?.latestVersionSource = nil
                    entries[agent]?.latestCheckedAt = nil
                }
                if let failedSource = bannerTargetSources[agent], failedSource != source {
                    bannerOutcomes.removeValue(forKey: agent)
                    bannerTargetSources.removeValue(forKey: agent)
                }
                do {
                    let latest: String = if let source, let fetchForSource = client.latestVersionForSource {
                        try await fetchForSource(agent, source)
                    } else {
                        try await client.latestVersion(agent, installation)
                    }
                    guard !Task.isCancelled else {
                        clearIfStaleOnCancel()
                        return .cancelled
                    }
                    guard command(agent) == expectedCommand else {
                        entries[agent]?.latestVersion = nil
                        entries[agent]?.latestVersionSource = nil
                        entries[agent]?.latestCheckedAt = nil
                        return .installationChanged
                    }
                    let liveInstallation = await client.managedInstallation(agent, expectedCommand)
                    guard !Task.isCancelled else {
                        clearIfStaleOnCancel()
                        return .cancelled
                    }
                    guard command(agent) == expectedCommand, liveInstallation == installation else {
                        entries[agent]?.latestVersion = nil
                        entries[agent]?.latestVersionSource = nil
                        entries[agent]?.latestCheckedAt = nil
                        return .installationChanged
                    }
                    let currentSource = client.releaseSource(agent, liveInstallation)
                    guard currentSource == source else {
                        entries[agent]?.latestVersion = nil
                        entries[agent]?.latestVersionSource = nil
                        entries[agent]?.latestCheckedAt = nil
                        if attempt == 0 {
                            continue
                        }
                        entries[agent]?.updateCheckError = "The \(agent.name) release channel changed during the check. Check again."
                        return .completed
                    }
                    entries[agent]?.latestVersion = latest
                    entries[agent]?.latestVersionSource = source
                    entries[agent]?.latestCheckedAt = Date()
                    entries[agent]?.updateCheckError = nil
                    return .completed
                } catch {
                    guard !Task.isCancelled else {
                        clearIfStaleOnCancel()
                        return .cancelled
                    }
                    guard command(agent) == expectedCommand else {
                        entries[agent]?.latestVersion = nil
                        entries[agent]?.latestVersionSource = nil
                        entries[agent]?.latestCheckedAt = nil
                        return .installationChanged
                    }
                    let liveInstallation = await client.managedInstallation(agent, expectedCommand)
                    guard !Task.isCancelled else {
                        clearIfStaleOnCancel()
                        return .cancelled
                    }
                    guard command(agent) == expectedCommand, liveInstallation == installation else {
                        entries[agent]?.latestVersion = nil
                        entries[agent]?.latestVersionSource = nil
                        entries[agent]?.latestCheckedAt = nil
                        return .installationChanged
                    }
                    let currentSource = client.releaseSource(agent, liveInstallation)
                    if currentSource != source {
                        entries[agent]?.latestVersion = nil
                        entries[agent]?.latestVersionSource = nil
                        entries[agent]?.latestCheckedAt = nil
                        if attempt == 0 {
                            continue
                        }
                    }
                    entries[agent]?.updateCheckError = error.localizedDescription
                    return .completed
                }
            }
            return .completed
        }

        private func adoptInstalledCommand(_ agent: InstallableAgentCLI, path: String, expectedCommand: String) async throws {
            try await useInstalledCommand(agent, path, expectedCommand)
            commandRevision += 1
        }

        private func repairCommandPathIfNeeded(_ result: AgentCLIAvailability, for agent: InstallableAgentCLI, expectedCommand: String) async throws {
            // Preserve PATH-resolved names so shell aliases and functions still apply at launch.
            guard expectedCommand == agent.command, case let .available(path, _, true) = result else { return }
            try Task.checkCancellation()
            try await adoptInstalledCommand(agent, path: path, expectedCommand: expectedCommand)
        }

        private func receive(_ event: AgentCLIInstallEvent, for agent: InstallableAgentCLI) {
            switch event {
            case let .phase(phase): entries[agent]?.phase = phase
            case let .output(text):
                let combined = (entries[agent]?.log ?? "") + text
                entries[agent]?.log = String(combined.suffix(128 * 1_024))
            }
        }
    }
#endif
