#if os(macOS)
    import CtrlxCore
    import CtrlxPluginProtocol
    import Foundation
    import Observation

    package struct AgentPluginLocation: Hashable, Sendable {
        package let pluginID: String
        package let configRoot: String?

        package init(
            pluginID: String,
            configRoot: String?,
            environment: [String: String] = ProcessInfo.processInfo.environment,
            home: URL = FileManager.default.homeDirectoryForCurrentUser
        ) {
            self.pluginID = pluginID
            let variable = switch pluginID {
            case "codex": "CODEX_HOME"
            case "traex": "TRAE_HOME"
            case "antigravity": "ANTIGRAVITY_GEMINI_DIR"
            default: "CLAUDE_CONFIG_DIR"
            }
            let override = environment[variable].flatMap { $0.isEmpty ? nil : $0 }
            let directory = switch pluginID {
            case "codex": ".codex"
            case "traex": ".trae"
            case "antigravity": ".gemini"
            default: ".claude"
            }
            let path = configRoot ?? override ?? home.appendingPathComponent(directory).path
            // Capture the actual default once, so the displayed folder matches
            // the CLI target and a duplicate default row cannot bypass the lock.
            self.configRoot = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
        }

        package var isDefaultLocation: Bool {
            self == AgentPluginLocation(pluginID: pluginID, configRoot: nil)
        }

        /// Canonical physical directory identity with symlinks resolved, used for
        /// deduplication and concurrency locking while preserving `configRoot`
        /// for display.
        package var canonicalConfigRoot: String? {
            configRoot.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path }
        }

        package var canonicalIdentity: String {
            "\(pluginID):\(canonicalConfigRoot ?? "")"
        }
    }

    package enum AgentPluginBannerOutcome: Equatable, Sendable {
        case succeeded(installedVersion: String?)
        case failed(targetVersion: String?, message: String)
    }

    package struct AgentPluginActiveUpdate: Identifiable, Equatable, Sendable {
        package let location: AgentPluginLocation
        package let phase: String?

        package var id: String {
            "\(location.pluginID):\(location.configRoot ?? "")"
        }
    }

    package struct AgentPluginBannerOutcomeItem: Identifiable, Equatable, Sendable {
        package let location: AgentPluginLocation
        package let outcome: AgentPluginBannerOutcome

        package var id: String {
            "\(location.pluginID):\(location.configRoot ?? "")"
        }
    }

    package struct AgentPluginInstallation: Sendable {
        package enum Change: Sendable {
            case installed
            case uninstalled
        }

        package var status: PluginInstallStatus?
        package var bundledVersion: String?
        package var isBusy = false
        package var isUpdating = false
        package var phase: String?
        package var error: String?
        package var lastChange: Change?

        package init(
            status: PluginInstallStatus? = nil,
            bundledVersion: String? = nil,
            isBusy: Bool = false,
            isUpdating: Bool = false,
            phase: String? = nil,
            error: String? = nil,
            lastChange: Change? = nil
        ) {
            self.status = status
            self.bundledVersion = bundledVersion
            self.isBusy = isBusy
            self.isUpdating = isUpdating
            self.phase = phase
            self.error = error
            self.lastChange = lastChange
        }

        package var updateAvailable: Bool {
            guard case let .installed(version) = status, let bundledVersion else { return false }
            return AgentPluginResourceClient.updateAvailable(installed: version, bundled: bundledVersion)
        }
    }

    /// Local Agent installation state, shared by startup checks, banners, and settings.
    /// Per-location serialization keeps a slow check from overwriting a reinstall while
    /// allowing independent plugins and config roots to update in parallel.
    @Observable @MainActor
    final package class AgentPluginInstallations {
        package private(set) var installations: [AgentPluginLocation: AgentPluginInstallation] = [:]
        package private(set) var bannerOutcomes: [AgentPluginLocation: AgentPluginBannerOutcome] = [:]
        @ObservationIgnored private var tasks: [AgentPluginLocation: Task<Void, Never>] = [:]
        @ObservationIgnored private var taskIDs: [AgentPluginLocation: UUID] = [:]
        @ObservationIgnored private var startupChecked = false
        @ObservationIgnored package private(set) var isStopping = false
        @ObservationIgnored private let reminders: AgentUpdateReminderStore
        @ObservationIgnored private let coordinator: AgentMaintenanceCoordinator
        @ObservationIgnored private let core: (String) async -> (any AgentPluginMaintenance)?

        package init(
            reminders: AgentUpdateReminderStore,
            coordinator: AgentMaintenanceCoordinator = AgentMaintenanceCoordinator(),
            core: @escaping (String) async -> (any AgentPluginMaintenance)?
        ) {
            self.reminders = reminders
            self.coordinator = coordinator
            self.core = core
        }

        package func installation(for location: AgentPluginLocation) -> AgentPluginInstallation {
            if let direct = installations[location] {
                return direct
            }
            let target = location.canonicalIdentity
            return installations.first { $0.key.canonicalIdentity == target }?.value ?? .init()
        }

        package func isBusy(_ location: AgentPluginLocation) -> Bool {
            let target = location.canonicalIdentity
            return installations.contains { $0.key.canonicalIdentity == target && $0.value.isBusy }
                || tasks.keys.contains { $0.canonicalIdentity == target }
        }

        package var updates: [AgentPluginLocation] {
            let updatingTargets = Set(
                installations.compactMap { $0.value.isUpdating ? $0.key.canonicalIdentity : nil }
            )
            let outcomeTargets = Set(bannerOutcomes.keys.map(\.canonicalIdentity))
            let candidates = installations.keys.filter { location in
                let target = location.canonicalIdentity
                guard
                    let state = installations[location],
                    !updatingTargets.contains(target),
                    !outcomeTargets.contains(target),
                    state.updateAvailable,
                    let version = state.bundledVersion
                else { return false }
                return reminders.shouldShow(reminderKey(for: location, version: version))
            }
            .sorted { lhs, rhs in
                let lhsBusy = isBusy(lhs)
                let rhsBusy = isBusy(rhs)
                if lhsBusy != rhsBusy {
                    return !lhsBusy
                }
                if lhs.isDefaultLocation != rhs.isDefaultLocation {
                    return lhs.isDefaultLocation
                }
                return (lhs.pluginID, lhs.configRoot ?? "") < (rhs.pluginID, rhs.configRoot ?? "")
            }
            var seenTargets: Set<String> = []
            return candidates.filter { seenTargets.insert($0.canonicalIdentity).inserted }
        }

        package var activeUpdates: [AgentPluginActiveUpdate] {
            installations.keys
                .filter { installations[$0]?.isUpdating == true }
                .sorted { ($0.pluginID, $0.configRoot ?? "") < ($1.pluginID, $1.configRoot ?? "") }
                .map { AgentPluginActiveUpdate(location: $0, phase: installations[$0]?.phase) }
        }

        package var bannerOutcomeItems: [AgentPluginBannerOutcomeItem] {
            bannerOutcomes.keys
                .sorted { ($0.pluginID, $0.configRoot ?? "") < ($1.pluginID, $1.configRoot ?? "") }
                .compactMap { location in
                    bannerOutcomes[location].map { AgentPluginBannerOutcomeItem(location: location, outcome: $0) }
                }
        }

        package func dismiss(_ location: AgentPluginLocation) {
            guard
                installations[location]?.updateAvailable == true,
                let version = installations[location]?.bundledVersion
            else { return }
            reminders.dismiss(reminderKey(for: location, version: version))
        }

        package func dismissBannerOutcome(_ location: AgentPluginLocation) {
            guard let outcome = bannerOutcomes.removeValue(forKey: location) else { return }
            if
                case let .failed(targetVersion, _) = outcome,
                let targetVersion,
                installations[location]?.bundledVersion == targetVersion {
                reminders.dismiss(reminderKey(for: location, version: targetVersion))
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

        package func forget(_ location: AgentPluginLocation) {
            guard installations[location]?.isBusy != true, tasks[location] == nil else { return }
            installations.removeValue(forKey: location)
            bannerOutcomes.removeValue(forKey: location)
        }

        package func checkAtStartup(_ locations: [AgentPluginLocation]) async {
            guard !startupChecked, !isStopping else { return }
            startupChecked = true
            var seenTargets: Set<String> = []
            for location in locations where seenTargets.insert(location.canonicalIdentity).inserted {
                guard !Task.isCancelled, !isStopping else { return }
                await refresh(location)
            }
        }

        package func startRefresh(_ location: AgentPluginLocation) {
            guard !isStopping, !isBusy(location) else { return }
            seedLocationIfNeeded(location)
            installations[location, default: .init()].isBusy = true
            installations[location]?.phase = "Checking installation…"
            launchOperation(for: location) {
                await self.runRefreshClaimed(location)
            }
        }

        package func startUpdate(_ location: AgentPluginLocation, fromBanner: Bool = false) {
            let state = installation(for: location)
            guard
                !isStopping,
                !isBusy(location),
                state.bundledVersion != nil,
                state.status != .agentUnavailable
            else { return }
            claimLocation(location, isUpdating: true, phase: "Updating CtrlX plugin…")
            launchOperation(for: location) {
                await self.runPerformClaimed(location, uninstall: false, reinstall: true, trackInBanner: fromBanner)
            }
        }

        package func startUninstall(_ location: AgentPluginLocation) {
            guard !isStopping, !isBusy(location) else { return }
            claimLocation(location, isUpdating: false, phase: "Uninstalling CtrlX plugin…")
            launchOperation(for: location) {
                await self.runPerformClaimed(location, uninstall: true, reinstall: true, trackInBanner: false)
            }
        }

        package func refresh(_ location: AgentPluginLocation) async {
            guard !isStopping, !Task.isCancelled, !isBusy(location) else { return }
            seedLocationIfNeeded(location)
            installations[location, default: .init()].isBusy = true
            installations[location]?.phase = "Checking installation…"
            let task = launchOperation(for: location) {
                await self.runRefreshClaimed(location)
            }
            await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
        }

        package func reinstall(_ location: AgentPluginLocation) async {
            await perform(location, uninstall: false)
        }

        package func install(_ location: AgentPluginLocation) async {
            await perform(location, uninstall: false, reinstall: false)
        }

        package func uninstall(_ location: AgentPluginLocation) async {
            await perform(location, uninstall: true)
        }

        package func cancel() {
            for task in tasks.values {
                task.cancel()
            }
        }

        package func waitForOperations() async {
            while true {
                let running = Array(tasks.values)
                guard !running.isEmpty else { return }
                for task in running {
                    await task.value
                }
            }
        }

        package func beginStopping() {
            isStopping = true
            cancel()
        }

        package func stop() async {
            beginStopping()
            await waitForOperations()
        }

        private func reminderKey(for location: AgentPluginLocation, version: String) -> AgentUpdateReminderKey {
            .plugin(pluginID: location.pluginID, configRoot: location.canonicalConfigRoot, version: version)
        }

        private func syncCanonicalSiblings(of location: AgentPluginLocation) {
            guard let source = installations[location] else { return }
            let target = location.canonicalIdentity
            for sibling in installations.keys where sibling != location && sibling.canonicalIdentity == target {
                installations[sibling]?.status = source.status
                installations[sibling]?.bundledVersion = source.bundledVersion
                installations[sibling]?.error = source.error
                installations[sibling]?.lastChange = source.lastChange
                reconcileBannerOutcomeAfterRefresh(for: sibling)
            }
        }

        private func seedLocationIfNeeded(_ location: AgentPluginLocation) {
            guard installations[location] == nil else { return }
            var state = installation(for: location)
            state.isBusy = false
            state.isUpdating = false
            state.phase = nil
            installations[location] = state
        }

        private func claimLocation(_ location: AgentPluginLocation, isUpdating: Bool, phase: String) {
            seedLocationIfNeeded(location)
            installations[location, default: .init()].isBusy = true
            installations[location]?.isUpdating = isUpdating
            installations[location]?.phase = phase
            installations[location]?.error = nil
            installations[location]?.lastChange = nil
            let target = location.canonicalIdentity
            for key in bannerOutcomes.keys where key.canonicalIdentity == target {
                bannerOutcomes.removeValue(forKey: key)
            }
        }

        @discardableResult
        private func launchOperation(
            for location: AgentPluginLocation,
            operation: @escaping @MainActor () async -> Void
        ) -> Task<Void, Never> {
            let id = UUID()
            taskIDs[location] = id
            let task = Task {
                defer { releaseTask(for: location, id: id) }
                await operation()
            }
            tasks[location] = task
            return task
        }

        private func releaseTask(for location: AgentPluginLocation, id: UUID) {
            guard taskIDs[location] == id else { return }
            tasks.removeValue(forKey: location)
            taskIDs.removeValue(forKey: location)
        }

        private func runRefreshClaimed(_ location: AgentPluginLocation) async {
            defer {
                installations[location]?.isBusy = false
                installations[location]?.phase = nil
            }
            guard !Task.isCancelled, !isStopping else { return }
            guard let core = await core(location.pluginID) else {
                guard !Task.isCancelled, !isStopping else { return }
                installations[location]?.status = .agentUnavailable
                return
            }
            let status: PluginInstallStatus
            if core.serializesConfigRoots {
                let coordinator = coordinator
                let lockKey = "plugin-serial:\(location.pluginID)"
                do {
                    status = try await coordinator.withExclusive(lockKey) {
                        try Task.checkCancellation()
                        return await core.installStatus(configRoot: location.configRoot)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    return
                }
            } else {
                status = await core.installStatus(configRoot: location.configRoot)
            }
            guard !Task.isCancelled, !isStopping else { return }
            installations[location]?.status = status
            do {
                let version = try await core.bundledPluginVersion()
                guard !Task.isCancelled, !isStopping else { return }
                installations[location]?.bundledVersion = version
                installations[location]?.error = nil
            } catch {
                guard !Task.isCancelled, !isStopping else { return }
                installations[location]?.bundledVersion = nil
                installations[location]?.error = error.localizedDescription
            }
            reconcileBannerOutcomeAfterRefresh(for: location)
            syncCanonicalSiblings(of: location)
        }

        private func reconcileBannerOutcomeAfterRefresh(for location: AgentPluginLocation) {
            guard let outcome = bannerOutcomes[location], let state = installations[location] else { return }
            switch outcome {
            case .succeeded:
                if state.updateAvailable {
                    bannerOutcomes.removeValue(forKey: location)
                }
            case let .failed(targetVersion, _):
                if !state.updateAvailable || state.bundledVersion != targetVersion {
                    bannerOutcomes.removeValue(forKey: location)
                }
            }
        }

        private func perform(_ location: AgentPluginLocation, uninstall: Bool, reinstall: Bool = true) async {
            guard !isStopping, !Task.isCancelled, !isBusy(location) else { return }
            let phase = uninstall ? "Uninstalling CtrlX plugin…" : reinstall ? "Updating CtrlX plugin…" : "Installing CtrlX plugin…"
            claimLocation(location, isUpdating: !uninstall, phase: phase)
            let task = launchOperation(for: location) {
                await self.runPerformClaimed(location, uninstall: uninstall, reinstall: reinstall, trackInBanner: false)
            }
            await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
        }

        private func runPerformClaimed(_ location: AgentPluginLocation, uninstall: Bool, reinstall: Bool, trackInBanner: Bool) async {
            defer {
                installations[location]?.isBusy = false
                installations[location]?.isUpdating = false
                installations[location]?.phase = nil
            }
            let initialBundledVersion = installations[location]?.bundledVersion
            guard let core = await core(location.pluginID) else {
                installations[location]?.status = .agentUnavailable
                if trackInBanner, !uninstall, !isStopping {
                    bannerOutcomes[location] = .failed(
                        targetVersion: initialBundledVersion,
                        message: "The Agent plugin is disabled or its CLI is unavailable."
                    )
                }
                return
            }
            let actionPhase = uninstall ? "Uninstalling CtrlX plugin…" : reinstall ? "Updating CtrlX plugin…" : "Installing CtrlX plugin…"
            let coordinator = coordinator
            let lockKey = core.serializesConfigRoots
                ? "plugin-serial:\(location.pluginID)"
                : "plugin-root:\(location.canonicalIdentity)"
            do {
                try await coordinator.withAgentShared(location.pluginID, onWait: { [weak self] in
                    await MainActor.run {
                        self?.installations[location]?.phase = "Waiting for CLI update…"
                    }
                }) { [weak self] in
                    guard let owner = self else { throw CancellationError() }
                    try await coordinator.withExclusive(lockKey, onWait: { [weak owner] in
                        await MainActor.run {
                            owner?.installations[location]?.phase = "Waiting for another plugin operation…"
                        }
                    }) { [weak owner] in
                        try Task.checkCancellation()
                        await MainActor.run {
                            owner?.installations[location]?.phase = actionPhase
                        }
                        var caughtError: Error?
                        do {
                            if !uninstall {
                                let bundled = try await core.bundledPluginVersion()
                                await MainActor.run {
                                    owner?.installations[location]?.bundledVersion = bundled
                                }
                            }
                            if uninstall {
                                try await core.uninstall(configRoot: location.configRoot)
                            } else if reinstall {
                                _ = try await core.reinstall(configRoot: location.configRoot)
                            } else {
                                _ = try await core.install(configRoot: location.configRoot)
                            }
                            await MainActor.run {
                                owner?.installations[location]?.lastChange = uninstall ? .uninstalled : .installed
                                if uninstall {
                                    // Successful removal must not depend on listing an old source.
                                    owner?.installations[location]?.status = .notInstalled
                                }
                            }
                            if uninstall {
                                return
                            }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            caughtError = error
                        }
                        try Task.checkCancellation()
                        // Query even on failure while still holding the shared agent and
                        // physical-root locks so concurrent operations cannot race verification.
                        let status = await core.installStatus(configRoot: location.configRoot)
                        try Task.checkCancellation()
                        await MainActor.run {
                            if let caughtError {
                                owner?.installations[location]?.error = caughtError.localizedDescription
                            }
                            owner?.installations[location]?.status = status
                        }
                    }
                }
            } catch is CancellationError {
                installations[location]?.error = "Operation cancelled."
                if isStopping {
                    return
                }
                let status = await Task { await core.installStatus(configRoot: location.configRoot) }.value
                installations[location]?.status = status
            } catch {
                installations[location]?.error = error.localizedDescription
            }
            syncCanonicalSiblings(of: location)
            if trackInBanner, !uninstall, !isStopping {
                recordBannerOutcome(for: location, fallbackTargetVersion: initialBundledVersion)
            }
        }

        private func recordBannerOutcome(for location: AgentPluginLocation, fallbackTargetVersion: String?) {
            let state = installations[location] ?? .init()
            let targetVersion = state.bundledVersion ?? fallbackTargetVersion
            if let error = state.error {
                bannerOutcomes[location] = .failed(targetVersion: targetVersion, message: error)
                return
            }
            switch state.status {
            case let .installed(version) where !state.updateAvailable && state.lastChange == .installed:
                bannerOutcomes[location] = .succeeded(installedVersion: version)
            case .agentUnavailable:
                bannerOutcomes[location] = .failed(targetVersion: targetVersion, message: "The Agent plugin is disabled or its CLI is unavailable.")
            case let .checkFailed(message):
                bannerOutcomes[location] = .failed(targetVersion: targetVersion, message: message)
            default:
                let message = targetVersion.map { "CtrlX plugin update did not reach v\($0). Review in Settings and retry." }
                    ?? "CtrlX plugin update could not be verified. Review in Settings and retry."
                installations[location]?.error = message
                bannerOutcomes[location] = .failed(targetVersion: targetVersion, message: message)
            }
        }
    }
#endif
