import AntigravityPluginCore
import ClaudeCodePluginCore
import CodexPluginCore
import Darwin
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

struct OrbieEnginesQuery: Equatable, Sendable {
    let includeModels: Bool
    let pluginID: String?
    let providerID: String?
    let refresh: Bool

    init(
        includeModels: Bool = false,
        pluginID: String? = nil,
        providerID: String? = nil,
        refresh: Bool = false
    ) {
        self.includeModels = includeModels
        self.pluginID = pluginID
        self.providerID = providerID
        self.refresh = refresh
    }
}

struct OrbieModelCatalogCacheEntry: Sendable {
    let settingsRevision: Int
    let fetchedAt: Date
    let models: [AgentModelOption]
}

struct OrbieEngineExecutableFingerprint: Equatable, Sendable {
    let device: UInt32
    let inode: UInt64
    let mode: UInt16
    let size: Int64
    let modified: Int64
    let modifiedNanoseconds: Int64
    let changed: Int64
    let changedNanoseconds: Int64

    init?(_ path: String) {
        var value = stat()
        guard
            stat(path, &value) == 0,
            (value.st_mode & S_IFMT) == S_IFREG,
            access(path, X_OK) == 0 else { return nil }
        self.device = UInt32(bitPattern: value.st_dev)
        self.inode = value.st_ino
        self.mode = value.st_mode
        self.size = value.st_size
        self.modified = Int64(value.st_mtimespec.tv_sec)
        self.modifiedNanoseconds = Int64(value.st_mtimespec.tv_nsec)
        self.changed = Int64(value.st_ctimespec.tv_sec)
        self.changedNanoseconds = Int64(value.st_ctimespec.tv_nsec)
    }

    @concurrent
    nonisolated static func read(_ path: String) async -> Self? {
        Self(path)
    }
}

struct OrbieEngineReadinessCacheEntry: Sendable {
    let settingsRevision: Int
    let autoRun: Bool
    let configuredCommand: String
    let executablePath: String
    let executableFingerprint: OrbieEngineExecutableFingerprint
    let cliAvailable: Bool
    let cliVersion: String?
    let launchIssue: String?
    let fetchedAt: Date
}

extension AppCoordinator {
    private static let orbieModelCatalogTTL: TimeInterval = 300

    func cachedOrbieProviderModels(
        pluginID: String,
        providerID: String?,
        refresh: Bool = false,
        now: Date = Date(),
        loadModels: (@MainActor (String, String?) async throws -> [AgentModelOption])? = nil
    ) async throws -> [AgentModelOption] {
        let startRevision = pluginSettingsRevision
        let key = "\(pluginID)|\(providerID ?? "")"
        if
            !refresh,
            let entry = orbieModelCatalogCache[key],
            entry.settingsRevision == startRevision,
            now.timeIntervalSince(entry.fetchedAt) < Self.orbieModelCatalogTTL {
            return entry.models
        }
        let models: [AgentModelOption]
        let isStaleResult: Bool
        if let loadModels {
            models = try await loadModels(pluginID, providerID)
            isStaleResult = false
        } else {
            let resolution = try await agentProviderModelResolution(pluginID: pluginID, providerID: providerID, refresh: refresh)
            models = resolution.models
            isStaleResult = resolution.fromStaleCache || resolution.version == 0
        }
        guard pluginSettingsRevision == startRevision else {
            throw AgentModelError("Agent settings changed while loading models. Retry the request.")
        }
        // R03: Do not stamp a stale SWR disk catalog with a fresh 5-minute Orbie
        // TTL so the next read immediately promotes the background refresh result.
        if !isStaleResult {
            orbieModelCatalogCache[key] = OrbieModelCatalogCacheEntry(
                settingsRevision: startRevision,
                fetchedAt: now,
                models: models
            )
        }
        return models
    }

    func warmCachedModels(pluginID: String, providerID: String?, now: Date) -> [AgentModelOption]? {
        let key = "\(pluginID)|\(providerID ?? "")"
        guard
            let entry = orbieModelCatalogCache[key],
            entry.settingsRevision == pluginSettingsRevision,
            now.timeIntervalSince(entry.fetchedAt) < Self.orbieModelCatalogTTL else {
            return nil
        }
        return entry.models
    }

    func validateOrbieLaunchModel(
        pluginID: String,
        providerID: String?,
        workingDirectory: String? = nil,
        selection: AgentModelSelection,
        loadModels: (@MainActor (String, String?) async throws -> [AgentModelOption])? = nil
    ) async throws -> AgentModelSelection {
        guard
            let core = pluginRegistry?.core(pluginID),
            let modelProvider = core as? any AgentModelProviding,
            modelProvider.supportsLaunchModelSelection else {
            throw AgentModelError("Engine '\(pluginID)' does not support launch-time model selection.")
        }
        for attempt in 0..<2 {
            let startRevision = pluginSettingsRevision
            let resolvedProvider = try resolvedPrelaunchModelProviderID(
                pluginID: pluginID,
                requestedProviderID: providerID,
                workingDirectory: workingDirectory
            )
            do {
                var models = try await cachedOrbieProviderModels(
                    pluginID: pluginID,
                    providerID: resolvedProvider,
                    refresh: false,
                    loadModels: loadModels
                )
                if Self.resolveCatalogModel(selection, in: models, pluginID: pluginID) == nil {
                    models = try await cachedOrbieProviderModels(
                        pluginID: pluginID,
                        providerID: resolvedProvider,
                        refresh: true,
                        loadModels: loadModels
                    )
                }
                guard pluginSettingsRevision == startRevision else {
                    if attempt == 0 {
                        continue
                    }
                    throw AgentModelError("Agent settings changed while validating the model. Retry the request.")
                }
                guard let matched = Self.resolveCatalogModel(selection, in: models, pluginID: pluginID) else {
                    let available = models.prefix(8).map(\.id).joined(separator: ", ")
                    throw AgentModelError("Model '\(selection.model)' is not available for '\(pluginID)'. Available: \(available)")
                }
                if let effort = matched.resolvedEffort {
                    guard !matched.option.efforts.isEmpty else {
                        throw AgentModelError("Model '\(matched.option.id)' does not support adjustable effort levels.")
                    }
                    guard matched.option.efforts.contains(effort) else {
                        throw AgentModelError("Unsupported effort '\(effort)' for model '\(matched.option.id)'. Supported: \(matched.option.efforts.joined(separator: ", ")).")
                    }
                }
                if pluginID == "opencode", let effort = matched.resolvedEffort, effort != "default" {
                    throw AgentModelError("OpenCode launch does not support specifying a non-default variant; omit effort or switch variants after launch.")
                }
                return AgentModelSelection(model: matched.option.id, effort: matched.resolvedEffort)
            } catch is AgentModelError where attempt == 0 && pluginSettingsRevision != startRevision {
                continue
            }
        }
        throw AgentModelError("Agent settings changed while validating the model. Retry the request.")
    }

    static func resolveCatalogModel(
        _ selection: AgentModelSelection,
        in models: [AgentModelOption],
        pluginID: String
    ) -> (option: AgentModelOption, resolvedEffort: String?)? {
        if let exact = models.first(where: { $0.id == selection.model }) {
            return (exact, selection.effort)
        }
        if pluginID == AntigravityPluginCore.pluginID {
            for option in models {
                guard let first = option.efforts.first, option.id.hasSuffix("-" + first) else { continue }
                let prefix = String(option.id.dropLast(first.count))
                if let variantEffort = option.efforts.first(where: { prefix + $0 == selection.model }) {
                    if let explicit = selection.effort, explicit != variantEffort {
                        return nil
                    }
                    return (option, variantEffort)
                }
            }
        }
        return nil
    }

    func orbieEnginesPayload(_ query: OrbieEnginesQuery, at now: Date = Date()) async -> JSONValue {
        let allEngines = workflowAgentLaunchOptions()
        let selectedEngines: [RoomLaunchAgent]
        if let pluginID = query.pluginID {
            selectedEngines = allEngines.filter { $0.id == pluginID }
        } else {
            selectedEngines = allEngines
        }
        let localHost = dashboardStore.hosts.first(where: { $0.id == "local" })
        let localAccounts = localHost?.snapshot?.accounts ?? []

        var readinessByPlugin: [String: (autoRun: Bool, cliAvailable: Bool, cliVersion: String?, launchIssue: String?)] = [:]
        var modelsByPlugin: [String: [AgentModelOption]] = [:]
        var modelsIssueByPlugin: [String: String] = [:]

        await withTaskGroup(of: (String, Bool, Bool, String?, String?).self) { group in
            for engine in selectedEngines {
                let id = engine.id
                group.addTask {
                    let r = await self.inspectOrbieEngineReadiness(pluginID: id, refresh: query.refresh, now: now)
                    return (id, r.autoRun, r.cliAvailable, r.cliVersion, r.launchIssue)
                }
            }
            for await (id, autoRun, cliAvailable, cliVersion, launchIssue) in group {
                readinessByPlugin[id] = (autoRun, cliAvailable, cliVersion, launchIssue)
            }
        }

        if !query.includeModels {
            for engine in selectedEngines {
                do {
                    let effectiveProvider = try resolvedPrelaunchModelProviderID(
                        pluginID: engine.id,
                        requestedProviderID: query.providerID
                    )
                    if let warm = warmCachedModels(pluginID: engine.id, providerID: effectiveProvider, now: now) {
                        modelsByPlugin[engine.id] = warm
                    }
                } catch {
                    continue
                }
            }
        } else {
            await withTaskGroup(of: (String, [AgentModelOption]?, String?).self) { group in
                for engine in selectedEngines {
                    let id = engine.id
                    if let issue = readinessByPlugin[id]?.launchIssue {
                        modelsIssueByPlugin[id] = issue
                        continue
                    }
                    let effectiveProvider: String?
                    do {
                        effectiveProvider = try resolvedPrelaunchModelProviderID(
                            pluginID: id,
                            requestedProviderID: query.providerID
                        )
                    } catch {
                        modelsIssueByPlugin[id] = error.localizedDescription
                        continue
                    }
                    group.addTask {
                        do {
                            let models = try await self.cachedOrbieProviderModels(
                                pluginID: id,
                                providerID: effectiveProvider,
                                refresh: query.refresh,
                                now: now
                            )
                            return (id, models, nil)
                        } catch {
                            return (id, nil, error.localizedDescription)
                        }
                    }
                }
                for await (id, models, issue) in group {
                    if let models {
                        modelsByPlugin[id] = models
                    } else if let issue {
                        modelsIssueByPlugin[id] = issue
                    }
                }
            }
        }

        let entries: [JSONValue] = selectedEngines.map { engine in
            let core = pluginRegistry?.core(engine.id)
            let supportsModels = (core as? any AgentModelProviding)?.supportsLaunchModelSelection == true
            let readiness = readinessByPlugin[engine.id]
            let providerMeta = orbieProviderDefaults(pluginID: engine.id)
            let providers: [JSONValue] = engine.providers.map { provider in
                var obj: [String: JSONValue] = [
                    "id": .string(provider.id),
                    "name": .string(provider.name),
                ]
                if let meta = providerMeta[provider.id] {
                    if let defaultModel = meta.defaultModel {
                        obj["defaultModel"] = .string(defaultModel)
                    }
                    if let defaultEffort = meta.defaultEffort {
                        obj["defaultEffort"] = .string(defaultEffort)
                    }
                }
                return .object(obj)
            }
            var obj: [String: JSONValue] = [
                "id": .string(engine.id),
                "name": .string(engine.name),
                "defaultProviderID": engine.defaultProviderID.map(JSONValue.string) ?? .null,
                "providers": .array(providers),
                "autoRun": .bool(readiness?.autoRun ?? false),
                "cliAvailable": .bool(readiness?.cliAvailable ?? false),
                "supportsModelSelection": .bool(supportsModels),
            ]
            if let version = readiness?.cliVersion {
                obj["cliVersion"] = .string(version)
            }
            if let issue = readiness?.launchIssue {
                obj["launchIssue"] = .string(issue)
            }
            let effectiveProvider = query.providerID ?? engine.defaultProviderID
            if
                let localHost,
                let account = Self.matchingOrbieAccount(
                    pluginID: engine.id,
                    effectiveProviderID: effectiveProvider,
                    in: localAccounts
                ) {
                obj["account"] = Self.encodeOrbieAccountSummary(account, on: localHost, at: now)
            }
            if let models = modelsByPlugin[engine.id] {
                obj["models"] = .array(models.map(Self.encodeOrbieModelOption))
            }
            if let modelsIssue = modelsIssueByPlugin[engine.id] {
                obj["modelsIssue"] = .string(modelsIssue)
            }
            return .object(obj)
        }
        return .array(entries)
    }

    private static let orbieEngineReadinessTTL: TimeInterval = 60

    func inspectOrbieEngineReadiness(
        pluginID: String,
        refresh: Bool = false,
        now: Date = Date()
    ) async -> (autoRun: Bool, cliAvailable: Bool, cliVersion: String?, launchIssue: String?) {
        let startRevision = pluginSettingsRevision
        let data = pluginSettingsData(id: pluginID)
        let autoRun: Bool
        let configuredCommand: String
        switch pluginID {
        case CodexPluginCore.pluginID:
            let s = CodexSettings.decode(from: data)
            autoRun = s.autoRun
            configuredCommand = s.commandPath
        case "traex":
            let s = CodexDistribution.traex.settings(from: data)
            autoRun = s.autoRun
            configuredCommand = s.commandPath
        case ClaudeCodePluginCore.pluginID:
            let s = ClaudeCodeSettings.decode(from: data)
            autoRun = s.autoRun
            configuredCommand = s.commandPath
        default:
            let s = SidecarPluginSettings.decode(from: data)
            autoRun = s.autoRun
            let raw = s.commandPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty {
                configuredCommand = raw
            } else if let modelProvider = pluginRegistry?.core(pluginID) as? any AgentModelProviding, let discovery = modelProvider.modelDiscoveryCommand {
                configuredCommand = discovery
            } else {
                configuredCommand = pluginID
            }
        }
        if
            !refresh,
            let cached = orbieEngineReadinessCache[pluginID],
            cached.settingsRevision == startRevision,
            cached.autoRun == autoRun,
            cached.configuredCommand == configuredCommand,
            let age = Optional(now.timeIntervalSince(cached.fetchedAt)),
            age >= 0, age < Self.orbieEngineReadinessTTL,
            await OrbieEngineExecutableFingerprint.read(cached.executablePath) == cached.executableFingerprint,
            pluginSettingsRevision == startRevision {
            return (cached.autoRun, cached.cliAvailable, cached.cliVersion, cached.launchIssue)
        }
        let workflowCore = pluginRegistry?.core(pluginID) as? any AgentWorkflowProviding
        let cliAvailable: Bool
        let cliVersion: String?
        let resolvedExecutablePath: String?
        let preProbePath: String?
        let preProbeFingerprint: OrbieEngineExecutableFingerprint?
        if let installable = InstallableAgentCLI(rawValue: pluginID) {
            @Dependency(AgentCLIClient.self) var cli
            preProbePath = await cli.resolveExecutable?(installable, configuredCommand)
            preProbeFingerprint = if let preProbePath {
                await OrbieEngineExecutableFingerprint.read(preProbePath)
            } else {
                nil
            }
            if case let .available(path, version, _) = await cli.inspect(installable, configuredCommand) {
                cliAvailable = true
                cliVersion = version
                resolvedExecutablePath = path
            } else {
                cliAvailable = false
                cliVersion = nil
                resolvedExecutablePath = nil
            }
        } else {
            @Dependency(AgentResumeExecutableClient.self) var executables
            @Dependency(WorkspaceAgentProcessClient.self) var processes
            if let resolved = try? await executables.resolve(nil, configuredCommand) {
                preProbePath = resolved
                preProbeFingerprint = await OrbieEngineExecutableFingerprint.read(resolved)
                cliAvailable = true
                cliVersion = await processes.version(resolved)
                resolvedExecutablePath = resolved
            } else {
                preProbePath = nil
                preProbeFingerprint = nil
                cliAvailable = false
                cliVersion = nil
                resolvedExecutablePath = nil
            }
        }
        let launchIssue: String?
        if !autoRun {
            launchIssue = "Auto-run is disabled in Settings → Agents."
        } else if !cliAvailable {
            launchIssue = "CLI binary '\(configuredCommand)' is not installed or unavailable."
        } else if let workflowCore, let version = cliVersion, !workflowCore.supportsWorkflowCLI(version) {
            let support = workflowCore.workflowCLIVersionSupport.map { " (requires \($0))" } ?? ""
            launchIssue = "CLI version \(version) is unsupported\(support)."
        } else {
            launchIssue = nil
        }
        let postProbeFingerprint: OrbieEngineExecutableFingerprint? = if let resolvedExecutablePath {
            await OrbieEngineExecutableFingerprint.read(resolvedExecutablePath)
        } else {
            nil
        }
        if
            pluginSettingsRevision == startRevision,
            let resolvedExecutablePath,
            preProbePath == resolvedExecutablePath,
            let preProbeFingerprint,
            let postProbeFingerprint,
            preProbeFingerprint == postProbeFingerprint {
            orbieEngineReadinessCache[pluginID] = OrbieEngineReadinessCacheEntry(
                settingsRevision: startRevision,
                autoRun: autoRun,
                configuredCommand: configuredCommand,
                executablePath: resolvedExecutablePath,
                executableFingerprint: postProbeFingerprint,
                cliAvailable: cliAvailable,
                cliVersion: cliVersion,
                launchIssue: launchIssue,
                fetchedAt: now
            )
        } else if pluginSettingsRevision == startRevision {
            orbieEngineReadinessCache.removeValue(forKey: pluginID)
        }
        return (autoRun, cliAvailable, cliVersion, launchIssue)
    }

    private func orbieProviderDefaults(pluginID: String) -> [String: (defaultModel: String?, defaultEffort: String?)] {
        let data = pluginSettingsData(id: pluginID)
        switch pluginID {
        case CodexPluginCore.pluginID:
            let s = CodexSettings.decode(from: data)
            return Dictionary(uniqueKeysWithValues: s.providers.map { ($0.id, ($0.model, $0.reasoningEffort?.rawValue)) })
        case "traex":
            let s = CodexDistribution.traex.settings(from: data)
            return Dictionary(uniqueKeysWithValues: s.providers.map { ($0.id, ($0.model, $0.reasoningEffort?.rawValue)) })
        case ClaudeCodePluginCore.pluginID:
            let s = ClaudeCodeSettings.decode(from: data)
            return Dictionary(uniqueKeysWithValues: s.providers.map { ($0.id, ($0.model, $0.reasoningEffort?.rawValue)) })
        case AntigravityPluginCore.pluginID:
            let s = AntigravitySettings.decode(from: data)
            return Dictionary(uniqueKeysWithValues: s.providers.map { ($0.id, ($0.model, nil)) })
        default:
            return [:]
        }
    }

    private static func encodeOrbieModelOption(_ option: AgentModelOption) -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(option.id),
            "name": .string(option.name),
            "efforts": .array(option.efforts.map(JSONValue.string)),
        ]
        if let defaultEffort = option.defaultEffort {
            obj["defaultEffort"] = .string(defaultEffort)
        }
        if let context = option.contextWindowTokens {
            obj["contextWindowTokens"] = .int(context)
        }
        return .object(obj)
    }

    /// Matches a Host subscription quota entry only when the target Provider
    /// actually uses the built-in subscription and the Default configuration's
    /// primary pool is uniquely identified. Secondary pools (such as Codex
    /// `codex_spark`), non-Default roots, and custom API Providers omit `account`.
    static func matchingOrbieAccount(
        pluginID: String,
        effectiveProviderID: String?,
        in accounts: [DashboardAccount]
    ) -> DashboardAccount? {
        switch pluginID {
        case CodexPluginCore.pluginID:
            guard effectiveProviderID == nil || effectiveProviderID == CodexSettings.builtInProviderID else {
                return nil
            }
        case ClaudeCodePluginCore.pluginID:
            guard effectiveProviderID == nil || effectiveProviderID == ClaudeCodeSettings.builtInProviderID else {
                return nil
            }
        default:
            return nil
        }
        let primary = accounts.filter {
            $0.pluginID == pluginID && isPrimaryDefaultPool($0, pluginID: pluginID)
        }
        return primary.count == 1 ? primary[0] : nil
    }

    private static func isPrimaryDefaultPool(_ account: DashboardAccount, pluginID: String) -> Bool {
        guard account.configurationLabel == "Default" else { return false }
        switch pluginID {
        case CodexPluginCore.pluginID:
            if let poolID = account.identity?.poolID {
                return poolID == "codex"
            }
            if account.id.hasSuffix(":codex") {
                return true
            }
            // Any other ":<pool>" suffix (e.g. ":codex_spark") belongs to a secondary pool.
            if let colon = account.id.lastIndex(of: ":"), !account.id[account.id.index(after: colon)...].contains("/") {
                return false
            }
            // Non-pool status placeholders (signedOut / unsupported / waiting / failed) carry no quota payload.
            return account.windows.isEmpty && account.credits == nil && account.limitReached == nil
        case ClaudeCodePluginCore.pluginID:
            if let poolID = account.identity?.poolID {
                return poolID == "claude-code"
            }
            return account.windows.isEmpty && account.credits == nil && account.limitReached == nil
        default:
            return false
        }
    }

    /// Reuses Dashboard's local freshness, connectivity, and window-completeness
    /// rules (`DashboardToolbarAccount`). When current quota cannot be confirmed
    /// (stale reading, expired/reset window, or failed refresh), keeps status
    /// fields while omitting `limitReached` and window percentages.
    static func encodeOrbieAccountSummary(
        _ account: DashboardAccount,
        on host: DashboardHost,
        at now: Date
    ) -> JSONValue {
        var obj: [String: JSONValue] = [
            "authentication": .string(account.authentication.rawValue),
            "availability": .string(account.availability.rawValue),
        ]
        let toolbar = confirmedToolbarAccount(for: account, on: host, at: now)
        if let confirmedRemaining = toolbar?.remaining {
            if let limitReached = account.limitReached {
                obj["limitReached"] = .bool(limitReached)
            }
            let lowest = account.windows.compactMap { window in
                window.remainingPercent(at: now).map { (window, $0) }
            }.min { $0.1 < $1.1 }
            obj["lowestRemainingPercent"] = .int(Int(confirmedRemaining.rounded()))
            if let lowest {
                obj["lowestWindow"] = .string(lowest.0.title)
                if let resetsAt = lowest.0.resetsAt {
                    obj["resetsAt"] = .string(ISO8601DateFormatter().string(from: resetsAt))
                }
            }
        }
        if let detail = account.detail, !detail.isEmpty {
            obj["detail"] = .string(detail)
        } else if toolbar?.remaining == nil, let status = toolbar?.status, !status.isEmpty {
            obj["detail"] = .string(status)
        }
        return .object(obj)
    }

    private static func confirmedToolbarAccount(
        for account: DashboardAccount,
        on host: DashboardHost,
        at now: Date
    ) -> DashboardToolbarAccount? {
        guard let snapshot = host.snapshot else { return nil }
        var isolatedSnapshot = snapshot
        isolatedSnapshot.accounts = [account]
        let isolatedHost = DashboardHost(
            id: host.id,
            name: host.name,
            isLocal: host.isLocal,
            isConnected: host.isConnected,
            isSupported: host.isSupported,
            snapshot: isolatedSnapshot,
            legacyUsage: host.legacyUsage,
            requestedAt: host.requestedAt,
            receivedAt: host.receivedAt,
            error: host.error
        )
        return DashboardToolbarAccount.accounts(in: [isolatedHost], at: now).first
    }
}
