#if os(macOS)
    import CtrlxCommon
    import Dependencies
    import Foundation
    import Observation

    enum AgentCLIOperationKind: Equatable, Sendable {
        case check
        case install
        case maintain(AgentCLIMaintenanceAction)

        var isMutating: Bool {
            self != .check
        }
    }

    enum AgentCLIBannerOutcome: Equatable, Sendable {
        case succeeded(installedVersion: String)
        case failed(targetVersion: String?, message: String)
    }

    struct AgentCLIActiveUpdate: Identifiable, Equatable, Sendable {
        let agent: InstallableAgentCLI
        let phase: String?
        let startedAt: Date?

        var id: String {
            agent.id
        }
    }

    struct AgentCLIBannerOutcomeItem: Identifiable, Equatable, Sendable {
        let agent: InstallableAgentCLI
        let outcome: AgentCLIBannerOutcome

        var id: String {
            agent.id
        }
    }

    struct AgentCLIInstallation {
        var availability: AgentCLIAvailability?
        var managedInstallation: AgentCLIManagedInstallation?
        var latestVersion: String?
        var latestCheckedAt: Date?
        var updateCheckError: String?
        var activeOperation: AgentCLIOperationKind?
        var phase: String?
        var startedAt: Date?
        var error: String?
        var log = ""

        var isBusy: Bool {
            activeOperation != nil
        }

        var isPerformingOperation: Bool {
            activeOperation?.isMutating == true
        }

        var isUpdating: Bool {
            activeOperation == .maintain(.update)
        }

        var installedVersion: String? {
            guard case let .available(_, version, _) = availability else { return nil }
            return AgentCLIVersion.number(in: version)
        }

        var updateAvailable: Bool {
            guard
                let installedVersion,
                let latestVersion
            else { return false }
            return AgentCLIVersion.isNewer(latestVersion, than: installedVersion)
        }

        var updateErrorMessages: [String] {
            [error, updateCheckError].compactMap { $0 }.reduce(into: []) { messages, message in
                if !messages.contains(message) {
                    messages.append(message)
                }
            }
        }
    }

    struct AgentCLIUpdate: Identifiable, Equatable, Sendable {
        let agent: InstallableAgentCLI
        let installedVersion: String
        let latestVersion: String

        var id: String {
            "\(agent.id):\(latestVersion)"
        }
    }

    enum AgentCLICommandSettings {
        static func command(in data: Data, agent: InstallableAgentCLI) -> String {
            let settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            return settings?["command_path"] as? String ?? agent.command
        }

        static func adopting(_ path: String, expectedCommand: String, agent: InstallableAgentCLI, data: Data) throws -> Data {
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
    final class AgentCLIInstallations {
        private(set) var entries: [InstallableAgentCLI: AgentCLIInstallation] = [:]
        private(set) var bannerOutcomes: [InstallableAgentCLI: AgentCLIBannerOutcome] = [:]
        private(set) var startupPromptPending = false
        private(set) var commandRevision = 0
        var remindAtStartup: Bool {
            didSet { preferences.setBool(remindAtStartup, Self.reminderKey) }
        }

        var isBusy: Bool {
            entries.values.contains(where: \.isBusy)
        }

        var isPerformingOperation: Bool {
            entries.values.contains(where: \.isPerformingOperation)
        }

        func isBusy(_ agent: InstallableAgentCLI) -> Bool {
            entries[agent]?.isBusy == true
        }

        func isUpdating(_ agent: InstallableAgentCLI) -> Bool {
            entries[agent]?.isUpdating == true
        }

        static let reminderKey = "agentCLI.remindAtStartup"
        @ObservationIgnored @Dependency(AgentCLIClient.self) private var client
        @ObservationIgnored @Dependency(PreferencesService.self) private var preferences
        @ObservationIgnored private var tasks: [InstallableAgentCLI: Task<Void, Never>] = [:]
        @ObservationIgnored private var taskIDs: [InstallableAgentCLI: UUID] = [:]
        @ObservationIgnored private var startupMonitorTask: Task<Void, Never>?
        @ObservationIgnored private var startupChecked = false
        @ObservationIgnored private var startupPromptSuppressed = false
        @ObservationIgnored private var isStopping = false
        @ObservationIgnored private let reminders: AgentUpdateReminderStore
        @ObservationIgnored private let coordinator: AgentMaintenanceCoordinator
        private let command: (InstallableAgentCLI) -> String
        private let useInstalledCommand: (InstallableAgentCLI, String, String) async throws -> Void

        init(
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

        var missing: [InstallableAgentCLI] {
            InstallableAgentCLI.allCases.filter { entries[$0]?.availability == .missing }
        }

        var updates: [AgentCLIUpdate] {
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

        var activeUpdates: [AgentCLIActiveUpdate] {
            InstallableAgentCLI.allCases.compactMap { agent in
                guard let entry = entries[agent], entry.isUpdating else { return nil }
                return AgentCLIActiveUpdate(agent: agent, phase: entry.phase, startedAt: entry.startedAt)
            }
        }

        var bannerOutcomeItems: [AgentCLIBannerOutcomeItem] {
            InstallableAgentCLI.allCases.compactMap { agent in
                guard let outcome = bannerOutcomes[agent] else { return nil }
                return AgentCLIBannerOutcomeItem(agent: agent, outcome: outcome)
            }
        }

        func start() {
            guard !startupChecked, !isStopping else { return }
            startupChecked = true
            refresh(atStartup: true)
        }

        func consumeStartupPrompt(isActive: Bool) -> Bool {
            guard isActive, startupPromptPending, !isBusy else { return false }
            startupPromptPending = false
            return remindAtStartup && !missing.isEmpty
        }

        func dismissStartupPrompt() {
            startupPromptPending = false
            startupPromptSuppressed = true
        }

        func refresh(atStartup: Bool = false) {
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

        func refresh(_ agent: InstallableAgentCLI) {
            guard !isStopping, tasks[agent] == nil else { return }
            _ = startCheckTask(for: agent)
        }

        func dismiss(_ update: AgentCLIUpdate) {
            guard entries[update.agent]?.latestVersion == update.latestVersion else { return }
            reminders.dismiss(.cli(agentID: update.agent.id, version: update.latestVersion))
        }

        func dismissBannerOutcome(_ agent: InstallableAgentCLI) {
            guard let outcome = bannerOutcomes.removeValue(forKey: agent) else { return }
            if
                case let .failed(targetVersion, _) = outcome,
                let targetVersion,
                entries[agent]?.latestVersion == nil || entries[agent]?.latestVersion == targetVersion {
                reminders.dismiss(.cli(agentID: agent.id, version: targetVersion))
            }
        }

        func dismissSucceededBannerOutcomes() {
            bannerOutcomes = bannerOutcomes.filter { _, outcome in
                if case .succeeded = outcome {
                    return false
                }
                return true
            }
        }

        func startBannerUpdate(_ update: AgentCLIUpdate) {
            guard
                tasks[update.agent] == nil,
                entries[update.agent]?.managedInstallation != nil,
                entries[update.agent]?.latestVersion == update.latestVersion,
                entries[update.agent]?.updateAvailable == true
            else { return }
            maintain(update.agent, action: .update, trackInBanner: true, expectedTargetVersion: update.latestVersion)
        }

        func retryBannerUpdate(_ agent: InstallableAgentCLI) {
            guard tasks[agent] == nil, entries[agent]?.managedInstallation != nil else { return }
            let previousTarget: String? = if case let .failed(targetVersion, _) = bannerOutcomes[agent] {
                targetVersion
            } else {
                nil
            }
            maintain(agent, action: .update, trackInBanner: true, expectedTargetVersion: entries[agent]?.latestVersion ?? previousTarget)
        }

        func install(_ selected: Set<InstallableAgentCLI>) {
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
                taskIDs[agent] = batchID
            }
            let task = Task {
                defer {
                    for agent in agents {
                        if releaseTask(for: agent, id: batchID) {
                            entries[agent]?.activeOperation = nil
                            entries[agent]?.phase = nil
                            entries[agent]?.startedAt = nil
                        }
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

        func maintain(
            _ agent: InstallableAgentCLI,
            action: AgentCLIMaintenanceAction,
            trackInBanner: Bool = false,
            expectedTargetVersion: String? = nil
        ) {
            guard !isStopping, tasks[agent] == nil, let capturedTarget = entries[agent]?.managedInstallation else { return }
            startupPromptPending = false
            startupPromptSuppressed = true
            let expectedCommand = command(agent)
            let targetVersion = expectedTargetVersion ?? entries[agent]?.latestVersion
            let taskID = UUID()
            entries[agent, default: .init()].activeOperation = .maintain(action)
            entries[agent]?.error = nil
            entries[agent]?.log = ""
            entries[agent]?.startedAt = Date()
            entries[agent]?.phase = "Checking installation"
            bannerOutcomes.removeValue(forKey: agent)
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
                    trackInBanner: trackInBanner
                )
            }
        }

        func cancel() {
            startupMonitorTask?.cancel()
            for task in tasks.values {
                task.cancel()
            }
        }

        func cancel(_ agent: InstallableAgentCLI) {
            tasks[agent]?.cancel()
        }

        func cancelUpdates() {
            for agent in InstallableAgentCLI.allCases where entries[agent]?.isUpdating == true {
                tasks[agent]?.cancel()
            }
        }

        func waitForOperation() async {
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

        func beginStopping() {
            isStopping = true
            cancel()
        }

        func stop() async {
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

        private func performMaintenance(
            _ agent: InstallableAgentCLI,
            action: AgentCLIMaintenanceAction,
            capturedTarget: AgentCLIManagedInstallation,
            expectedCommand: String,
            targetVersion: String?,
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
                if trackInBanner, action == .update {
                    let entry = entries[agent] ?? .init()
                    let effectiveTarget = entry.latestVersion ?? targetVersion
                    guard let installed = entry.installedVersion else {
                        let targetSuffix = effectiveTarget.map { " (expected v\($0))" } ?? ""
                        let message = "\(agent.cliDisplayName) update finished, but the installed version could not be verified\(targetSuffix). Review in Settings."
                        entries[agent]?.error = message
                        bannerOutcomes[agent] = .failed(targetVersion: effectiveTarget, message: message)
                        return
                    }
                    if let effectiveTarget, AgentCLIVersion.isNewer(effectiveTarget, than: installed) {
                        let message = "\(agent.cliDisplayName) is still on v\(installed) (latest v\(effectiveTarget)). Retry later or review in Settings."
                        entries[agent]?.error = message
                        bannerOutcomes[agent] = .failed(targetVersion: effectiveTarget, message: message)
                    } else {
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
                if trackInBanner, action == .update, !isStopping {
                    bannerOutcomes[agent] = .failed(targetVersion: entries[agent]?.latestVersion ?? targetVersion, message: message)
                }
            }
        }

        private func check(_ agent: InstallableAgentCLI) async {
            let expectedCommand = command(agent)
            let result = await client.inspect(agent, expectedCommand)
            let managedInstallation = await client.managedInstallation(agent, expectedCommand)
            guard !Task.isCancelled else { return }
            entries[agent, default: .init()].error = nil
            guard command(agent) == expectedCommand else {
                entries[agent]?.availability = .unavailable("Command settings changed. Check again.")
                entries[agent]?.managedInstallation = nil
                return
            }
            entries[agent, default: .init()].availability = result
            entries[agent]?.managedInstallation = managedInstallation
            if case .available = result {
                await checkLatestVersion(agent)
            } else {
                entries[agent]?.latestVersion = nil
                entries[agent]?.latestCheckedAt = nil
                entries[agent]?.updateCheckError = nil
            }
            reconcileBannerOutcomeAfterCheck(for: agent)
            do {
                try await repairCommandPathIfNeeded(result, for: agent, expectedCommand: expectedCommand)
            } catch {
                entries[agent]?.error = error.localizedDescription
            }
        }

        private func reconcileBannerOutcomeAfterCheck(for agent: InstallableAgentCLI) {
            guard let outcome = bannerOutcomes[agent], let entry = entries[agent] else { return }
            switch outcome {
            case .succeeded:
                if entry.updateAvailable {
                    bannerOutcomes.removeValue(forKey: agent)
                }
            case let .failed(targetVersion, _):
                if !entry.updateAvailable || entry.latestVersion != targetVersion {
                    bannerOutcomes.removeValue(forKey: agent)
                }
            }
        }

        private func checkLatestVersion(_ agent: InstallableAgentCLI) async {
            do {
                let latest = try await client.latestVersion(agent)
                guard !Task.isCancelled else { return }
                entries[agent]?.latestVersion = latest
                entries[agent]?.latestCheckedAt = Date()
                entries[agent]?.updateCheckError = nil
            } catch {
                guard !Task.isCancelled else { return }
                entries[agent]?.updateCheckError = error.localizedDescription
            }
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
