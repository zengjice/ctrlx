import CtrlxLoopbackTestSupport
import AntigravityPluginCore
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import CtrlxVaultCore
import CtrlxVaultProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor
@Suite("Shared Model Catalog Cache, SWR & Fast Identity Paths")
struct AgentModelCatalogCacheTests {
    @Test("Shared catalog cache reuses models across tabs/conversations, deduplicates single-flight, and preserves independent cancellation")
    func crossTabReuseSingleFlightAndIndependentCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-catalog-cache-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent("fake-codex")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        let config = root.appendingPathComponent("config.toml")
        try Data("model = \"gpt-5.4\"\n".utf8).write(to: config)

        let cache = AgentModelCatalogCache()
        let diskURL = root.appendingPathComponent("catalogs.json")
        let key = AgentModelCatalogScopeKey.make(
            pluginID: "codex",
            context: AgentModelContext(
                invocation: .init(executable: bin.path, arguments: [], configurationRoots: ["CODEX_HOME": root.path], providerID: "openai", version: "codex-cli 0.180.1"),
                environment: ["CODEX_HOME": root.path],
                directory: root.path,
                discoveryExecutable: bin.path,
                discoveryVersion: "codex-cli 0.180.1"
            ),
            pluginSettingsData: Data("{}".utf8)
        )
        #expect(key.diskEligible)

        let fetchCount = LockIsolated(0)
        let gate = LockIsolated(true)
        let expected = [AgentModelOption(id: "gpt-5.4", name: "GPT-5.4", efforts: ["high"], defaultEffort: "high")]

        // Two concurrent callers share ONE single-flight fetch; cancelling caller A
        // does not cancel caller B's fetch.
        let taskA = Task { @MainActor in
            try await cache.resolve(key: key, forceRefresh: false, diskURL: diskURL) {
                fetchCount.withValue { $0 += 1 }
                while gate.value {
                    try await Task.sleep(for: .milliseconds(15))
                }
                return expected
            }
        }
        let taskB = Task { @MainActor in
            try await cache.resolve(key: key, forceRefresh: false, diskURL: diskURL) {
                fetchCount.withValue { $0 += 1 }
                while gate.value {
                    try await Task.sleep(for: .milliseconds(15))
                }
                return expected
            }
        }
        try await Task.sleep(for: .milliseconds(60))
        taskA.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await taskA.value
        }
        gate.setValue(false)
        let resB = try await taskB.value
        #expect(resB.models == expected)
        #expect(!resB.fromStaleCache)
        #expect(fetchCount.value == 1)

        // Subsequent hit on same scope returns immediately with zero fetch.
        let hit = try await cache.resolve(key: key, forceRefresh: false, diskURL: diskURL) {
            fetchCount.withValue { $0 += 1 }
            return expected
        }
        #expect(hit.models == expected)
        #expect(!hit.fromStaleCache)
        #expect(fetchCount.value == 1)

        // Wait for async disk persistence, then verify file mode 0600 and zero raw paths on disk.
        await cache.flushDiskPersistenceForTesting()
        let diskBytes = try Data(contentsOf: diskURL)
        let diskText = try #require(String(bytes: diskBytes, encoding: .utf8))
        #expect(!diskText.contains(root.path))
        var st = stat()
        #expect(stat(diskURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // Fresh cache instance after simulated Host restart returns stale disk catalog
        // immediately AND schedules a single-flight background SWR refresh.
        let restarted = AgentModelCatalogCache()
        let bgCount = LockIsolated(0)
        let refreshedList = [
            AgentModelOption(id: "gpt-5.4", name: "GPT-5.4", efforts: ["high"], defaultEffort: "high"),
            AgentModelOption(id: "gpt-5.5", name: "GPT-5.5", efforts: ["high"], defaultEffort: "high"),
        ]
        let warm = try await restarted.resolve(key: key, forceRefresh: false, diskURL: diskURL) {
            bgCount.withValue { $0 += 1 }
            return refreshedList
        }
        #expect(warm.models == expected)
        #expect(warm.fromStaleCache)

        for _ in 0..<50 where bgCount.value == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        // Allow MainActor completion of background SWR to store refreshed list.
        try await Task.sleep(for: .milliseconds(50))
        let afterSWR = try await restarted.resolve(key: key, forceRefresh: false, diskURL: diskURL) {
            bgCount.withValue { $0 += 1 }
            return refreshedList
        }
        #expect(afterSWR.models == refreshedList)
        #expect(!afterSWR.fromStaleCache)
        #expect(bgCount.value == 1)

        // Modifying config.toml changes scope digest -> cache miss automatically!
        try Data("model = \"gpt-5.5\"\n# modified\n".utf8).write(to: config)
        let keyAfterEdit = AgentModelCatalogScopeKey.make(
            pluginID: "codex",
            context: AgentModelContext(
                invocation: .init(executable: bin.path, arguments: [], configurationRoots: ["CODEX_HOME": root.path], providerID: "openai", version: "codex-cli 0.180.1"),
                environment: ["CODEX_HOME": root.path],
                directory: root.path,
                discoveryExecutable: bin.path,
                discoveryVersion: "codex-cli 0.180.1"
            ),
            pluginSettingsData: Data("{}".utf8)
        )
        #expect(keyAfterEdit.digest != key.digest)
    }

    @Test("R01: Distinct non-empty API credentials produce separate in-memory scopes and never persist to disk")
    func distinctCredentialsIsolateCacheAndStayMemoryOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r01-creds-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent("fake-cli")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        let diskURL = root.appendingPathComponent("catalogs.json")
        let cache = AgentModelCatalogCache()

        let cases: [(pluginID: String, envKey: String, providerID: String?)] = [
            ("antigravity", "GEMINI_API_KEY", "gemini"),
            ("claude-code", "ANTHROPIC_API_KEY", "anthropic"),
            ("codex", "OPENAI_API_KEY", "openai"),
            ("pi", "GROQ_API_KEY", nil),
        ]
        for entry in cases {
            let ctxA = AgentModelContext(
                invocation: .init(executable: bin.path, arguments: [], providerID: entry.providerID, version: "1.6.4"),
                environment: [entry.envKey: "secret-credential-alpha"],
                directory: root.path,
                discoveryExecutable: bin.path,
                discoveryVersion: "1.6.4"
            )
            let ctxB = AgentModelContext(
                invocation: .init(executable: bin.path, arguments: [], providerID: entry.providerID, version: "1.6.4"),
                environment: [entry.envKey: "secret-credential-beta"],
                directory: root.path,
                discoveryExecutable: bin.path,
                discoveryVersion: "1.6.4"
            )
            let keyA = AgentModelCatalogScopeKey.make(pluginID: entry.pluginID, context: ctxA, pluginSettingsData: Data("{}".utf8))
            let keyA2 = AgentModelCatalogScopeKey.make(pluginID: entry.pluginID, context: ctxA, pluginSettingsData: Data("{}".utf8))
            let keyB = AgentModelCatalogScopeKey.make(pluginID: entry.pluginID, context: ctxB, pluginSettingsData: Data("{}".utf8))

            #expect(keyA.digest == keyA2.digest)
            #expect(keyA.digest != keyB.digest)
            #expect(!keyA.diskEligible)
            #expect(!keyB.diskEligible)

            let modelsA = [AgentModelOption(id: "\(entry.pluginID)-tier-a", name: "Tier A", efforts: [], defaultEffort: nil)]
            let modelsB = [AgentModelOption(id: "\(entry.pluginID)-tier-b", name: "Tier B", efforts: [], defaultEffort: nil)]
            let fetchCount = LockIsolated(0)
            let rA = try await cache.resolve(key: keyA, forceRefresh: false, diskURL: diskURL) {
                fetchCount.withValue { $0 += 1 }
                return modelsA
            }
            let rA2 = try await cache.resolve(key: keyA2, forceRefresh: false, diskURL: diskURL) {
                fetchCount.withValue { $0 += 1 }
                return modelsA
            }
            let rB = try await cache.resolve(key: keyB, forceRefresh: false, diskURL: diskURL) {
                fetchCount.withValue { $0 += 1 }
                return modelsB
            }
            #expect(rA.models == modelsA)
            #expect(rA2.models == modelsA)
            #expect(rB.models == modelsB)
            #expect(fetchCount.value == 2)
        }
        await cache.flushDiskPersistenceForTesting()
        #expect(!FileManager.default.fileExists(atPath: diskURL.path))
    }

    @Test("R02: Antigravity watches antigravity-cli/settings.json under both default HOME and custom ANTIGRAVITY_GEMINI_DIR")
    func antigravityWatchesAntigravityCLISettingsInDefaultAndCustomRoots() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r02-agy-\(UUID())")
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let defaultCLI = fakeHome.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        let customRoot = root.appendingPathComponent("custom-gemini", isDirectory: true)
        let customCLI = customRoot.appendingPathComponent("antigravity-cli", isDirectory: true)
        try FileManager.default.createDirectory(at: defaultCLI, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: customCLI, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent("agy")
        try Data("#!/bin/sh\n".utf8).write(to: bin)

        // 1. Default HOME/.gemini/antigravity-cli/settings.json
        let defaultSettings = defaultCLI.appendingPathComponent("settings.json")
        try Data(#"{"modelProvider":""}"#.utf8).write(to: defaultSettings)
        let defaultCtx = AgentModelContext(
            invocation: .init(executable: bin.path, arguments: [], version: "1.6.4"),
            environment: ["HOME": fakeHome.path],
            directory: root.path,
            discoveryExecutable: bin.path,
            discoveryVersion: "1.6.4"
        )
        let d1 = AgentModelCatalogScopeKey.make(pluginID: "antigravity", context: defaultCtx, pluginSettingsData: Data("{}".utf8))
        try Data(#"{"modelProvider":"gemini","extra":true}"#.utf8).write(to: defaultSettings)
        let d2 = AgentModelCatalogScopeKey.make(pluginID: "antigravity", context: defaultCtx, pluginSettingsData: Data("{}".utf8))
        #expect(d1.digest != d2.digest)

        // 2. Custom ANTIGRAVITY_GEMINI_DIR/antigravity-cli/settings.json
        let customSettings = customCLI.appendingPathComponent("settings.json")
        try Data(#"{"modelProvider":""}"#.utf8).write(to: customSettings)
        let customCtx = AgentModelContext(
            invocation: .init(executable: bin.path, arguments: [], configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": customRoot.path], version: "1.6.4"),
            environment: ["HOME": fakeHome.path, "ANTIGRAVITY_GEMINI_DIR": customRoot.path],
            directory: root.path,
            discoveryExecutable: bin.path,
            discoveryVersion: "1.6.4"
        )
        let c1 = AgentModelCatalogScopeKey.make(pluginID: "antigravity", context: customCtx, pluginSettingsData: Data("{}".utf8))
        try Data(#"{"modelProvider":"gemini","extra":true}"#.utf8).write(to: customSettings)
        let c2 = AgentModelCatalogScopeKey.make(pluginID: "antigravity", context: customCtx, pluginSettingsData: Data("{}".utf8))
        #expect(c1.digest != c2.digest)
    }

    @Test("R03: Same-pane ordinary polls and Orbie promote background SWR refresh and retry after cooldown")
    func staleDiskCatalogPromotesBackgroundRefreshOnSamePaneAndOrbie() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r03-swr-\(UUID())")
        let stateRoot = root.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent("fake-codex")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        let identity = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sep = String(PaneInfo.fieldSeparator)
        let basePaneFields = [
            "%1", "work", "0", "0", "codex", root.path, "80", "5", "1", "", "", "dev", "1",
            "", "", "", "@1", identity.serverID,
            identity.sessionID.uuidString, identity.windowID.uuidString, identity.paneID.uuidString,
            "$1", "", "0", "", "", "",
        ]
        let paneRow = basePaneFields.joined(separator: sep)
        let singlePaneRow = (basePaneFields + ["100", "0"]).joined(separator: sep)
        let terminal = ["80", "5", "2", "1", "1", "1", "0", "codex"].joined(separator: sep) + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  Model A low · \(root.path)\n\n"

        let modelAJSON = Data(#"{"models":[{"slug":"model-a","display_name":"Model A","visibility":"list","default_reasoning_level":"low","supported_reasoning_levels":[{"effort":"low"}]}]}"#.utf8)
        let modelBJSON = Data(#"{"models":[{"slug":"model-b","display_name":"Model B","visibility":"list","default_reasoning_level":"high","supported_reasoning_levels":[{"effort":"high"}]}]}"#.utf8)

        let payload = LockIsolated(modelAJSON)
        let failNext = LockIsolated(false)
        let holdBG = LockIsolated(false)
        let cliCalls = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "rt-1" }
            $0[WorkspaceAgentProcessClient.self].modelContext = { _, _, _, _ in
                AgentModelContext(
                    invocation: .init(executable: bin.path, arguments: [], version: "codex-cli 0.180.1"),
                    environment: [:],
                    directory: root.path,
                    discoveryExecutable: bin.path,
                    discoveryVersion: "codex-cli 0.180.1"
                )
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "100 1 zsh\n101 100 codex\n"
                } else if args.contains("list-panes") {
                    output = "%1\(sep)100\(sep)\(root.path)\n"
                } else if args.first == "display-message" {
                    output = (args.last?.contains("#{pane_pid}") == true) ? singlePaneRow : paneRow
                } else if args.first == "if-shell" {
                    output = terminal
                } else {
                    throw AgentModelError("Unexpected fixture command")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                cliCalls.withValue { $0 += 1 }
                while holdBG.value {
                    try await Task.sleep(for: .milliseconds(15))
                }
                if failNext.value {
                    return .init(exitCode: 1, stdout: Data(), stderr: Data("offline".utf8))
                }
                return .init(exitCode: 0, stdout: payload.value, stderr: Data())
            }
        } operation: {
            // 1. Seed disk cache with Model A via Coordinator #1.
            let seed = AppCoordinator()
            seed.ctrlxPaths = CtrlxPaths(stateRootOverride: stateRoot)
            let reg1 = PluginRegistry()
            try await reg1.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)), marketplaceSource: root))
            seed.pluginRegistry = reg1
            seed.windowManager.setPaneStatesForPreview([.init(paneId: "%1", agentSession: .init(paneId: "%1", pluginID: "codex"), workspaceIdentity: identity)])
            let seeded = try await seed.handleAgentModels(.init(workspacePane: identity), paneID: "%1")
            #expect(seeded.models.map(\.id) == ["model-a"])
            await seed.agentModelCatalogCache.flushDiskPersistenceForTesting()
            await reg1.disable("codex")

            // 2. Restarted Host (Coordinator #2) loads stale disk A, runs background SWR -> B,
            // and an ordinary poll on the SAME pane promotes B without manual refresh!
            payload.setValue(modelBJSON)
            holdBG.setValue(true)
            let restarted = AppCoordinator()
            restarted.ctrlxPaths = CtrlxPaths(stateRootOverride: stateRoot)
            let reg2 = PluginRegistry()
            try await reg2.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)), marketplaceSource: root))
            restarted.pluginRegistry = reg2
            restarted.windowManager.setPaneStatesForPreview([.init(paneId: "%1", agentSession: .init(paneId: "%1", pluginID: "codex"), workspaceIdentity: identity)])

            let firstRead = try await restarted.handleAgentModels(.init(workspacePane: identity), paneID: "%1")
            #expect(firstRead.models.map(\.id) == ["model-a"])
            holdBG.setValue(false)
            for _ in 0..<60 where restarted.agentModelCatalogCache.currentEntry(forDigest: restarted.agentModelCatalogs["%1"]?.catalogScopeDigest ?? "")?.isStale != false {
                try await Task.sleep(for: .milliseconds(20))
            }
            let promoted = try await restarted.handleAgentModels(.init(workspacePane: identity), paneID: "%1")
            #expect(promoted.models.map(\.id) == ["model-b"])
            await reg2.disable("codex")

            // 3. Orbie cachedOrbieProviderModels also promotes B after disk SWR (never pins stale A for 5 min)!
            let orbieStateRoot = root.appendingPathComponent("orbie-state", isDirectory: true)
            try FileManager.default.createDirectory(at: orbieStateRoot, withIntermediateDirectories: true)
            let orbiePayload = LockIsolated(modelAJSON)
            let orbieHoldBG = LockIsolated(false)
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[LoginShellPath.self] = .testValue
                $0[AgentCLIClient.self].inspect = { _, _ in
                    .available(path: bin.path, version: "codex-cli 0.180.1")
                }
                $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                    while orbieHoldBG.value { try await Task.sleep(for: .milliseconds(15)) }
                    return .init(exitCode: 0, stdout: orbiePayload.value, stderr: Data())
                }
            } operation: {
                let seedOrbie = AppCoordinator()
                seedOrbie.ctrlxPaths = CtrlxPaths(stateRootOverride: orbieStateRoot)
                let regSeed = PluginRegistry()
                let settingsBytes = try JSONEncoder().encode(CodexSettings(commandPath: bin.path, exportTelemetry: false))
                #expect(await seedOrbie.setPluginSettings(id: "codex", settingsBytes) == nil)
                await regSeed.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: settingsBytes, marketplaceSource: root))
                seedOrbie.pluginRegistry = regSeed
                let firstOrbie = try await seedOrbie.cachedOrbieProviderModels(pluginID: "codex", providerID: nil)
                #expect(firstOrbie.map(\.id) == ["model-a"])
                await seedOrbie.agentModelCatalogCache.flushDiskPersistenceForTesting()
                await regSeed.disable("codex")

                orbiePayload.setValue(modelBJSON)
                orbieHoldBG.setValue(true)
                let restartedOrbie = AppCoordinator()
                restartedOrbie.ctrlxPaths = CtrlxPaths(stateRootOverride: orbieStateRoot)
                let regRestart = PluginRegistry()
                #expect(await restartedOrbie.setPluginSettings(id: "codex", settingsBytes) == nil)
                await regRestart.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: settingsBytes, marketplaceSource: root))
                restartedOrbie.pluginRegistry = regRestart
                let staleOrbie = try await restartedOrbie.cachedOrbieProviderModels(pluginID: "codex", providerID: nil)
                #expect(staleOrbie.map(\.id) == ["model-a"])
                orbieHoldBG.setValue(false)
                var promotedOrbie: [AgentModelOption] = []
                for _ in 0..<60 {
                    promotedOrbie = try await restartedOrbie.cachedOrbieProviderModels(pluginID: "codex", providerID: nil)
                    if promotedOrbie.map(\.id) == ["model-b"] { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(promotedOrbie.map(\.id) == ["model-b"])
                await regRestart.disable("codex")
            }

            // 4. Verify cooldown auto-retry directly on a short-cooldown cache:
            let diskKey = AgentModelCatalogScopeKey.make(
                pluginID: "codex",
                context: AgentModelContext(
                    invocation: .init(executable: bin.path, arguments: [], version: "codex-cli 0.180.1"),
                    environment: [:],
                    directory: FileManager.default.homeDirectoryForCurrentUser.path,
                    discoveryExecutable: bin.path,
                    discoveryVersion: "codex-cli 0.180.1"
                ),
                pluginSettingsData: Data("{}".utf8)
            )
            let retryCache = AgentModelCatalogCache(backgroundRetryCooldown: .milliseconds(40))
            let retryDisk = root.appendingPathComponent("retry-catalogs.json")
            let modelA = [AgentModelOption(id: "a", name: "A", efforts: [], defaultEffort: nil)]
            let modelB = [AgentModelOption(id: "b", name: "B", efforts: [], defaultEffort: nil)]
            _ = try await retryCache.resolve(key: diskKey, forceRefresh: false, diskURL: retryDisk) { modelA }
            await retryCache.flushDiskPersistenceForTesting()

            let afterRestart = AgentModelCatalogCache(backgroundRetryCooldown: .milliseconds(40))
            let retryAttempts = LockIsolated(0)
            let r1 = try await afterRestart.resolve(key: diskKey, forceRefresh: false, diskURL: retryDisk) {
                let n = retryAttempts.withValue { $0 += 1; return $0 }
                if n == 1 { throw AgentModelError("temporary offline") }
                return modelB
            }
            #expect(r1.fromStaleCache && r1.models == modelA)
            for _ in 0..<40 where retryAttempts.value < 1 { try await Task.sleep(for: .milliseconds(10)) }
            try await Task.sleep(for: .milliseconds(80)) // exceed 40ms cooldown
            #expect(afterRestart.currentEntry(forDigest: diskKey.digest)?.needsBackgroundRetry == true)
            _ = try await afterRestart.resolve(key: diskKey, forceRefresh: false, diskURL: retryDisk) {
                retryAttempts.withValue { $0 += 1 }
                return modelB
            }
            for _ in 0..<40 where afterRestart.currentEntry(forDigest: diskKey.digest)?.isStale != false {
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(afterRestart.currentEntry(forDigest: diskKey.digest)?.models == modelB)
        }
    }

    @Test("R04: Out-of-order slower prior flight and late cancelled flight cannot overwrite forced refresh result")
    func outOfOrderForcedRefreshCannotBeOverwritten() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r04-order-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent("agy")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        let diskURL = root.appendingPathComponent("catalogs.json")
        let key = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: AgentModelContext(
                invocation: .init(executable: bin.path, arguments: [], providerID: "google", version: "1.6.4"),
                environment: [:],
                directory: root.path,
                discoveryExecutable: bin.path,
                discoveryVersion: "1.6.4"
            ),
            pluginSettingsData: Data("{}".utf8)
        )
        let modelOld = [AgentModelOption(id: "old-a", name: "Old A", efforts: [], defaultEffort: nil)]
        let modelStaleBG = [AgentModelOption(id: "stale-bg", name: "Stale BG", efforts: [], defaultEffort: nil)]
        let modelFreshB = [AgentModelOption(id: "fresh-b", name: "Fresh B", efforts: [], defaultEffort: nil)]

        let seed = AgentModelCatalogCache()
        _ = try await seed.resolve(key: key, forceRefresh: false, diskURL: diskURL) { modelOld }
        await seed.flushDiskPersistenceForTesting()

        let cache = AgentModelCatalogCache()
        let bgStarted = LockIsolated(false)
        let holdBG = LockIsolated(true)
        let bgFinished = LockIsolated(false)

        // 1. Disk hit starts slow background flight A (ignoring cancellation to simulate slow completion).
        let warm = try await cache.resolve(key: key, forceRefresh: false, diskURL: diskURL) {
            bgStarted.setValue(true)
            while holdBG.value {
                try? await Task.sleep(for: .milliseconds(10))
            }
            bgFinished.setValue(true)
            return modelStaleBG
        }
        #expect(warm.fromStaleCache)
        for _ in 0..<50 where !bgStarted.value { try await Task.sleep(for: .milliseconds(10)) }

        // 2. User triggers forced refresh B, which completes FIRST with fresh-b.
        let forced = try await cache.resolve(key: key, forceRefresh: true, diskURL: diskURL) { modelFreshB }
        #expect(forced.models == modelFreshB)

        // 3. Slow background flight A now finishes late with stale-bg -> must NOT overwrite B!
        holdBG.setValue(false)
        for _ in 0..<50 where !bgFinished.value { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(30))

        let after = try await cache.resolve(key: key, forceRefresh: false, diskURL: diskURL) {
            Issue.record("Should hit fresh B in cache")
            return []
        }
        #expect(after.models == modelFreshB)
        #expect(!after.fromStaleCache)

        // 4. Uncooperative cancelled foreground flight completing late must NOT populate cache!
        cache.invalidateAll()
        let uncoopStarted = LockIsolated(false)
        let holdUncoop = LockIsolated(true)
        let uncoopDone = LockIsolated(false)
        let doomed = Task { @MainActor in
            try await cache.resolve(key: key, forceRefresh: false, diskURL: nil) {
                uncoopStarted.setValue(true)
                while holdUncoop.value {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                uncoopDone.setValue(true)
                return modelStaleBG
            }
        }
        for _ in 0..<50 where !uncoopStarted.value { try await Task.sleep(for: .milliseconds(10)) }
        doomed.cancel()
        await #expect(throws: CancellationError.self) { _ = try await doomed.value }
        holdUncoop.setValue(false)
        for _ in 0..<50 where !uncoopDone.value { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(cache.currentEntry(forDigest: key.digest) == nil)
    }

    @Test("R05: invalidateAll catches brand-new first in-flight load and single-plugin invalidate preserves unrelated plugins")
    func globalInvalidationAndSinglePluginIsolation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r05-inv-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let agyBin = root.appendingPathComponent("agy")
        try Data("#!/bin/sh\n".utf8).write(to: agyBin)
        let agyKey = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: AgentModelContext(
                invocation: .init(executable: agyBin.path, arguments: [], version: "1.6.4"),
                environment: [:],
                directory: root.path,
                discoveryExecutable: agyBin.path,
                discoveryVersion: "1.6.4"
            ),
            pluginSettingsData: Data("{}".utf8)
        )
        let codexKey = AgentModelCatalogScopeKey.make(
            pluginID: "codex",
            context: AgentModelContext(
                invocation: .init(executable: "/nonexistent/codex", arguments: [], version: "codex-cli 0.180.1"),
                environment: [:],
                directory: root.path,
                discoveryExecutable: "/nonexistent/codex",
                discoveryVersion: "codex-cli 0.180.1"
            ),
            pluginSettingsData: Data("{}".utf8)
        )

        // 1. Brand-new cache, first-ever load for antigravity + invalidateAll() mid-flight!
        let freshCache = AgentModelCatalogCache()
        let firstStarted = LockIsolated(false)
        let holdFirst = LockIsolated(true)
        let firstTask = Task { @MainActor in
            try await freshCache.resolve(key: agyKey, forceRefresh: false, diskURL: nil) {
                firstStarted.setValue(true)
                while holdFirst.value { try await Task.sleep(for: .milliseconds(10)) }
                return [AgentModelOption(id: "stale-first", name: "Stale First", efforts: [], defaultEffort: nil)]
            }
        }
        for _ in 0..<50 where !firstStarted.value { try await Task.sleep(for: .milliseconds(10)) }
        freshCache.invalidateAll()
        holdFirst.setValue(false)
        await #expect(throws: AgentModelError.self) {
            _ = try await firstTask.value
        }
        #expect(freshCache.currentEntry(forDigest: agyKey.digest) == nil)

        // 2. Single-plugin invalidate("codex") preserves antigravity's SWR cooldown and entries.
        let diskURL = root.appendingPathComponent("r05-catalogs.json")
        let seed = AgentModelCatalogCache()
        _ = try await seed.resolve(key: agyKey, forceRefresh: false, diskURL: diskURL) {
            [AgentModelOption(id: "agy-m1", name: "AGY M1", efforts: [], defaultEffort: nil)]
        }
        await seed.flushDiskPersistenceForTesting()

        let isolatedCache = AgentModelCatalogCache()
        let agyBGAttempts = LockIsolated(0)
        _ = try await isolatedCache.resolve(key: agyKey, forceRefresh: false, diskURL: diskURL) {
            agyBGAttempts.withValue { $0 += 1 }
            throw AgentModelError("agy offline")
        }
        for _ in 0..<50 where agyBGAttempts.value < 1 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(40))
        _ = try await isolatedCache.resolve(key: codexKey, forceRefresh: false, diskURL: nil) {
            [AgentModelOption(id: "cx-1", name: "CX 1", efforts: [], defaultEffort: nil)]
        }

        // Invalidating codex must NOT clear antigravity's cache entry OR cooldown!
        isolatedCache.invalidate(pluginID: "codex")
        #expect(isolatedCache.currentEntry(forDigest: codexKey.digest) == nil)
        #expect(isolatedCache.currentEntry(forDigest: agyKey.digest) != nil)
        #expect(isolatedCache.currentEntry(forDigest: agyKey.digest)?.needsBackgroundRetry == false)
        _ = try await isolatedCache.resolve(key: agyKey, forceRefresh: false, diskURL: diskURL) {
            agyBGAttempts.withValue { $0 += 1 }
            throw AgentModelError("should stay cooled down")
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(agyBGAttempts.value == 1)
    }

    @Test("R08: Disk persistence trims oldest records to stay within maxDiskBytes and reloads cleanly")
    func diskPersistenceRespectsMaxDiskBytesBudget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r08-budget-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent("opencode")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        let diskURL = root.appendingPathComponent("bounded-catalogs.json")
        let budget = 2_000
        let cache = AgentModelCatalogCache(maxDiskBytes: budget)

        var keys: [AgentModelCatalogScopeKey] = []
        for idx in 0..<6 {
            let key = AgentModelCatalogScopeKey.make(
                pluginID: "opencode",
                context: AgentModelContext(
                    invocation: .init(executable: bin.path, arguments: [], providerID: "p-\(idx)", version: "1.18.21"),
                    environment: [:],
                    directory: root.path,
                    discoveryExecutable: bin.path,
                    discoveryVersion: "1.18.21"
                ),
                pluginSettingsData: Data("{}".utf8)
            )
            keys.append(key)
            let largeList = (0..<8).map { m in
                AgentModelOption(id: "provider-\(idx)/model-\(m)", name: "Model \(idx)-\(m)", efforts: ["default", "high"], defaultEffort: "default")
            }
            _ = try await cache.resolve(key: key, forceRefresh: false, diskURL: diskURL) { largeList }
            try await Task.sleep(for: .milliseconds(10))
        }
        await cache.flushDiskPersistenceForTesting()

        let data = try Data(contentsOf: diskURL)
        #expect(data.count <= budget)

        // Fresh cache with same byte budget successfully loads the newest surviving records.
        let reloaded = AgentModelCatalogCache(maxDiskBytes: budget)
        let newest = try await reloaded.resolve(key: keys.last!, forceRefresh: false, diskURL: diskURL) { [] }
        #expect(newest.fromStaleCache)
        #expect(newest.models.count == 8)
    }

    @Test("R10: Cancelling the sole handleAgentModels caller propagates cancellation to underlying model discovery")
    func handleAgentModelsSoleCallerCancellationPropagatesToCLI() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r10-cancel-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let identity = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sep = String(PaneInfo.fieldSeparator)
        let basePaneFields = [
            "%1", "work", "0", "0", "codex", root.path, "80", "5", "1", "", "", "dev", "1",
            "", "", "", "@1", identity.serverID,
            identity.sessionID.uuidString, identity.windowID.uuidString, identity.paneID.uuidString,
            "$1", "", "0", "", "", "",
        ]
        let paneRow = basePaneFields.joined(separator: sep)
        let singlePaneRow = (basePaneFields + ["100", "0"]).joined(separator: sep)
        let terminal = ["80", "5", "2", "1", "1", "1", "0", "codex"].joined(separator: sep) + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  Test Model low · \(root.path)\n\n"

        let cliStarted = LockIsolated(false)
        let cliCancelled = LockIsolated(false)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "rt-1" }
            $0[WorkspaceAgentProcessClient.self].modelContext = { _, _, _, _ in
                AgentModelContext(
                    invocation: .init(executable: "/fixture/codex", arguments: [], version: "codex-cli 0.180.1"),
                    environment: [:],
                    directory: root.path,
                    discoveryExecutable: "/fixture/codex",
                    discoveryVersion: "codex-cli 0.180.1"
                )
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "100 1 zsh\n101 100 codex\n"
                } else if args.contains("list-panes") {
                    output = "%1\(sep)100\(sep)\(root.path)\n"
                } else if args.first == "display-message" {
                    output = (args.last?.contains("#{pane_pid}") == true) ? singlePaneRow : paneRow
                } else if args.first == "if-shell" {
                    output = terminal
                } else {
                    throw AgentModelError("Unexpected command")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                cliStarted.setValue(true)
                do {
                    try await Task.sleep(for: .seconds(20))
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                } catch is CancellationError {
                    cliCancelled.setValue(true)
                    throw CancellationError()
                }
            }
        } operation: {
            let coordinator = AppCoordinator()
            let registry = PluginRegistry()
            try await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)), marketplaceSource: root))
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([.init(paneId: "%1", agentSession: .init(paneId: "%1", pluginID: "codex"), workspaceIdentity: identity)])

            let task = Task {
                try await coordinator.handleAgentModels(.init(workspacePane: identity), paneID: "%1")
            }
            for _ in 0..<80 where !cliStarted.value {
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(cliStarted.value)
            task.cancel()
            await #expect(throws: CancellationError.self) {
                _ = try await task.value
            }
            for _ in 0..<80 where !cliCancelled.value {
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(cliCancelled.value)
            await registry.disable("codex")
        }
    }

    @Test("SWR background failure preserves stale entry and throttles retries until forceRefresh")
    func swrFailureCooldownAndForceRefreshBypass() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-catalog-swr-fail-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent("fake-agy")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        let diskURL = root.appendingPathComponent("catalogs.json")
        let key = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: AgentModelContext(
                invocation: .init(executable: bin.path, arguments: [], providerID: "google", version: "1.6.4"),
                environment: [:],
                directory: root.path,
                discoveryExecutable: bin.path,
                discoveryVersion: "1.6.4"
            ),
            pluginSettingsData: Data("{}".utf8)
        )
        let initial = [AgentModelOption(id: "gemini-3-pro-high", name: "Gemini 3 Pro", efforts: ["low", "high"], defaultEffort: "high")]

        let seed = AgentModelCatalogCache()
        _ = try await seed.resolve(key: key, forceRefresh: false, diskURL: diskURL) { initial }
        await seed.flushDiskPersistenceForTesting()

        let offline = AgentModelCatalogCache()
        let attempts = LockIsolated(0)
        // First read after restart: returns stale disk entry immediately, kicks off 1 failing SWR refresh.
        let r1 = try await offline.resolve(key: key, forceRefresh: false, diskURL: diskURL) {
            attempts.withValue { $0 += 1 }
            throw AgentModelError("Offline")
        }
        #expect(r1.models == initial)
        #expect(r1.fromStaleCache)
        for _ in 0..<50 where attempts.value == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(50))

        // Second read during cooldown: still returns stale entry, does NOT spawn another doomed SWR fetch.
        let r2 = try await offline.resolve(key: key, forceRefresh: false, diskURL: diskURL) {
            attempts.withValue { $0 += 1 }
            throw AgentModelError("Offline")
        }
        #expect(r2.models == initial)
        #expect(r2.fromStaleCache)
        try await Task.sleep(for: .milliseconds(50))
        #expect(attempts.value == 1)

        // Explicit forceRefresh bypasses cooldown and propagates failure cleanly.
        await #expect(throws: AgentModelError.self) {
            _ = try await offline.resolve(key: key, forceRefresh: true, diskURL: diskURL) {
                attempts.withValue { $0 += 1 }
                throw AgentModelError("Still offline")
            }
        }
        #expect(attempts.value == 2)
    }

    @Test("Invalidation prevents an in-flight pre-invalidation fetch from poisoning the cache")
    func invalidationDropsInFlightStaleResult() async throws {
        let cache = AgentModelCatalogCache()
        let key = AgentModelCatalogScopeKey.make(
            pluginID: "codex",
            context: AgentModelContext(
                invocation: .init(executable: "/nonexistent/codex", arguments: [], version: "codex-cli 0.180.1"),
                environment: [:],
                directory: "/tmp",
                discoveryExecutable: "/nonexistent/codex",
                discoveryVersion: "codex-cli 0.180.1"
            ),
            pluginSettingsData: Data("{}".utf8)
        )
        let hold = LockIsolated(true)
        let started = LockIsolated(false)
        let calls = LockIsolated(0)

        let t1 = Task { @MainActor in
            try await cache.resolve(key: key, forceRefresh: false, diskURL: nil) {
                calls.withValue { $0 += 1 }
                started.setValue(true)
                while hold.value {
                    try await Task.sleep(for: .milliseconds(10))
                }
                return [AgentModelOption(id: "stale", name: "Stale", efforts: [], defaultEffort: nil)]
            }
        }
        for _ in 0..<50 where !started.value {
            try await Task.sleep(for: .milliseconds(10))
        }
        cache.invalidate(pluginID: "codex")
        hold.setValue(false)
        await #expect(throws: AgentModelError.self) {
            _ = try await t1.value
        }

        // Next read must miss and fetch fresh because `t1` predated `invalidate`.
        let fresh = try await cache.resolve(key: key, forceRefresh: false, diskURL: nil) {
            calls.withValue { $0 += 1 }
            return [AgentModelOption(id: "fresh", name: "Fresh", efforts: [], defaultEffort: nil)]
        }
        #expect(fresh.models.map(\.id) == ["fresh"])
        #expect(calls.value == 2)
    }

    @Test("Shared catalog cache enforces Antigravity managed isolation and custom API key prerequisites on cache hits")
    func prerequisitesStillEnforcedOnCacheHit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-catalog-prereq-\(UUID())")
        let managedAccountsRoot = root.appendingPathComponent("accounts/antigravity", isDirectory: true)
        let g1 = managedAccountsRoot.appendingPathComponent("g1", isDirectory: true)
        try FileManager.default.createDirectory(at: g1, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cliCalls = LockIsolated(0)
        let allowIsolation = LockIsolated(true)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AccountRegistryClient.self].allManagedRoots = { pluginID in
                pluginID == "antigravity" ? [g1] : []
            }
            $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, _ in
                if !allowIsolation.value {
                    throw VaultError.processFailure("Isolation probe failed after upgrade")
                }
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                cliCalls.withValue { $0 += 1 }
                return ProcessResult(exitCode: 0, stdout: Data("gemini-3-pro\tGemini 3 Pro\n".utf8), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            let core = AntigravityPluginCore(sidecar: MinimalAntigravitySidecar())

            // 1. Managed root succeeds and populates shared cache.
            let managedCtx = AgentModelContext(
                invocation: .init(
                    executable: "/fixture/agy",
                    arguments: [],
                    configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": g1.path],
                    providerID: "google:g1",
                    version: "1.6.4"
                ),
                environment: ["ANTIGRAVITY_GEMINI_DIR": g1.path],
                directory: root.path,
                discoveryExecutable: "/fixture/agy",
                discoveryVersion: "1.6.4"
            )
            let m1 = try await coordinator.loadModelCatalog(pluginID: "antigravity", provider: core, context: managedCtx, forceRefresh: false)
            #expect(m1.map(\.id) == ["gemini-3-pro"])
            #expect(cliCalls.value == 1)

            // Cache hit when isolation still passes: zero CLI call!
            let m2 = try await coordinator.loadModelCatalog(pluginID: "antigravity", provider: core, context: managedCtx, forceRefresh: false)
            #expect(m2.map(\.id) == ["gemini-3-pro"])
            #expect(cliCalls.value == 1)

            // Isolation failure MUST still block even though catalog is cached!
            allowIsolation.setValue(false)
            await #expect(throws: VaultError.self) {
                _ = try await coordinator.loadModelCatalog(pluginID: "antigravity", provider: core, context: managedCtx, forceRefresh: false)
            }

            // 2. Custom API provider with key caches, but missing key STILL throws!
            let withKeyCtx = AgentModelContext(
                invocation: .init(executable: "/fixture/agy", arguments: [], providerID: "gemini", version: "1.6.4"),
                environment: ["GEMINI_API_KEY": "secret-key"],
                directory: root.path,
                discoveryExecutable: "/fixture/agy",
                discoveryVersion: "1.6.4"
            )
            let apiModels = try await coordinator.loadModelCatalog(pluginID: "antigravity", provider: core, context: withKeyCtx, forceRefresh: false)
            #expect(apiModels.map(\.id) == ["gemini-3-pro"])
            #expect(cliCalls.value == 2)

            let withoutKeyCtx = AgentModelContext(
                invocation: .init(executable: "/fixture/agy", arguments: [], providerID: "gemini", version: "1.6.4"),
                environment: [:],
                directory: root.path,
                discoveryExecutable: "/fixture/agy",
                discoveryVersion: "1.6.4"
            )
            await #expect(throws: AgentModelError.self) {
                _ = try await coordinator.loadModelCatalog(pluginID: "antigravity", provider: core, context: withoutKeyCtx, forceRefresh: false)
            }
        }
    }

    @Test("Mac display cache startupTransitionEntry matches only same-pane nil -> UUID transitions")
    func startupTransitionDisplayCacheSemantics() {
        let cache = AgentModelDisplayCache()
        let paneA = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let paneB = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let snap = AgentModelSnapshot(
            runtimeID: "rt-1",
            models: [.init(id: "m1", name: "M1", efforts: ["high"], defaultEffort: "high")],
            selection: .init(model: "m1", effort: "high"),
            unavailableReason: nil
        )
        let unboundKey = AgentModelDisplayCache.Key(hostID: "local", pane: paneA, pluginID: "antigravity", runtimeID: "rt-1", conversationID: nil)
        cache.store(snap, for: unboundKey)

        // Same pane, same runtime, nil -> UUID: matches!
        let boundKey = AgentModelDisplayCache.Key(hostID: "local", pane: paneA, pluginID: "antigravity", runtimeID: "rt-1", conversationID: "conv-1")
        #expect(cache.startupTransitionEntry(for: boundKey)?.snapshot == snap)

        // Different runtime or different pane: must NOT match!
        let restartedKey = AgentModelDisplayCache.Key(hostID: "local", pane: paneA, pluginID: "antigravity", runtimeID: "rt-2", conversationID: "conv-1")
        #expect(cache.startupTransitionEntry(for: restartedKey) == nil)
        let otherPaneKey = AgentModelDisplayCache.Key(hostID: "local", pane: paneB, pluginID: "antigravity", runtimeID: "rt-1", conversationID: "conv-1")
        #expect(cache.startupTransitionEntry(for: otherPaneKey) == nil)

        // Once bound to conv-1, transitioning conv-1 -> conv-2 must NOT match startupTransitionEntry!
        cache.store(snap, for: boundKey)
        let conv2Key = AgentModelDisplayCache.Key(hostID: "local", pane: paneA, pluginID: "antigravity", runtimeID: "rt-1", conversationID: "conv-2")
        #expect(cache.startupTransitionEntry(for: conv2Key) == nil)
    }

    @Test("Antigravity livePresence skips version subprocesses via configurationRootsOnly")
    func antigravityLivePresenceAvoidsFullInvocationProbe() async throws {
        let pid = String(getpid())
        let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
        let versionProbes = LockIsolated(0)

        let state = await withDependencies {
            $0[WorkspaceAgentProcessClient.self] = .liveValue
            $0[ProcessRunner.self].run = { _, args, _, _ in
                if args.contains("--version") {
                    versionProbes.withValue { $0 += 1 }
                }
                return ProcessResult(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data())
            }
        } operation: {
            await AntigravityProcessSessionClient.liveValue.livePresence(pid, runtime)
        }

        #expect(versionProbes.value == 0)
        // Live test runner holds no Antigravity presence lock -> either `.absent` (default ~/.gemini)
        // or `.unknown` if ~/.gemini is absent/unreadable; critically, zero `--version` subprocess ran.
        if case .verified = state {
            Issue.record("Unexpected verified presence for test runner PID")
        }
    }

    @Test("R01: Antigravity official subscription ignores ambient GEMINI_API_KEY while custom provider isolates and stays RAM-only")
    func antigravityOfficialSubscriptionVsCustomAPIKeyDiskEligibility() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-agy-official-vs-api-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("agy")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        let geminiDir = root.appendingPathComponent("gemini")

        func makeKey(providerID: String?, env: [String: String]) -> AgentModelCatalogScopeKey {
            AgentModelCatalogScopeKey.make(
                pluginID: "antigravity",
                context: AgentModelContext(
                    invocation: .init(
                        executable: bin.path,
                        arguments: [],
                        configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": geminiDir.path],
                        providerID: providerID,
                        version: "1.6.4"
                    ),
                    environment: env,
                    directory: root.path,
                    discoveryExecutable: bin.path,
                    discoveryVersion: "1.6.4"
                ),
                pluginSettingsData: Data("{}".utf8)
            )
        }

        // Official Google subscription explicitly strips GEMINI_API_KEY/GOOGLE_API_KEY
        // in AntigravityModels.swift, so ambient shell API keys must not disable disk SWR.
        let officialClean = makeKey(providerID: "google", env: [:])
        let officialAmbientKey = makeKey(providerID: "google", env: ["GEMINI_API_KEY": "ambient-shell-key"])
        #expect(officialClean.diskEligible)
        #expect(officialAmbientKey.diskEligible)
        #expect(officialClean.digest == officialAmbientKey.digest)

        // Custom Gemini API provider depends on the key -> distinct keys produce distinct
        // digests and must NEVER be eligible for disk persistence.
        let customKeyA = makeKey(providerID: "gemini", env: ["GEMINI_API_KEY": "secret-a"])
        let customKeyB = makeKey(providerID: "gemini", env: ["GEMINI_API_KEY": "secret-b"])
        #expect(!customKeyA.diskEligible)
        #expect(!customKeyB.diskEligible)
        #expect(customKeyA.digest != customKeyB.digest)
    }

    @Test("R03: Active pane refreshes after initial fresh TTL expiry and again after SWR promotion expiry")
    func activePaneRefreshesAfterFreshTTLExpiryAndSecondExpiry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r03-ttl-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent("codex")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        let identity = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sep = String(PaneInfo.fieldSeparator)
        let basePaneFields = [
            "%1", "work", "0", "0", "codex", root.path, "80", "5", "1", "", "", "dev", "1",
            "", "", "", "@1", identity.serverID,
            identity.sessionID.uuidString, identity.windowID.uuidString, identity.paneID.uuidString,
            "$1", "", "0", "", "", "",
        ]
        let paneRow = basePaneFields.joined(separator: sep)
        let singlePaneRow = (basePaneFields + ["100", "0"]).joined(separator: sep)
        let terminal = ["80", "5", "2", "1", "1", "1", "0", "codex"].joined(separator: sep) + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  Model A low · \(root.path)\n\n"

        let currentPayload = LockIsolated(Data(#"{"models":[{"slug":"model-a","display_name":"Model A","supported_reasoning_levels":[{"effort":"low"}],"default_reasoning_level":"low","visibility":"list"}]}"#.utf8))
        let payloadB = Data(#"{"models":[{"slug":"model-b","display_name":"Model B","supported_reasoning_levels":[{"effort":"low"}],"default_reasoning_level":"low","visibility":"list"}]}"#.utf8)
        let payloadC = Data(#"{"models":[{"slug":"model-c","display_name":"Model C","supported_reasoning_levels":[{"effort":"low"}],"default_reasoning_level":"low","visibility":"list"}]}"#.utf8)
        let cliCalls = LockIsolated(0)
        let contextCalls = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "rt-1" }
            $0[WorkspaceAgentProcessClient.self].modelContext = { _, _, _, _ in
                contextCalls.withValue { $0 += 1 }
                return AgentModelContext(
                    invocation: .init(executable: bin.path, arguments: [], version: "codex-cli 0.180.1"),
                    environment: [:],
                    directory: root.path,
                    discoveryExecutable: bin.path,
                    discoveryVersion: "codex-cli 0.180.1"
                )
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "100 1 zsh\n101 100 codex\n"
                } else if args.contains("list-panes") {
                    output = "%1\(sep)100\(sep)\(root.path)\n"
                } else if args.first == "display-message" {
                    output = (args.last?.contains("#{pane_pid}") == true) ? singlePaneRow : paneRow
                } else if args.first == "if-shell" {
                    output = terminal
                } else {
                    throw AgentModelError("Unexpected command")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                cliCalls.withValue { $0 += 1 }
                return .init(exitCode: 0, stdout: currentPayload.value, stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.agentModelCatalogCache = AgentModelCatalogCache(freshTTL: .milliseconds(500))
            let registry = PluginRegistry()
            await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: try JSONEncoder().encode(CodexSettings(exportTelemetry: false)), marketplaceSource: root))
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([
                .init(paneId: "%1", agentSession: .init(paneId: "%1", pluginID: "codex"), workspaceIdentity: identity),
            ])

            // 1. Initial fresh read returns model-a.
            let first = try await coordinator.handleAgentModels(.init(workspacePane: identity), paneID: "%1")
            #expect(first.models.map(\.id) == ["model-a"])
            #expect(cliCalls.value == 1)
            #expect(contextCalls.value == 1)

            // 2. Preserved path: poll within freshTTL hits pane cache with zero CLI/context calls.
            let freshPoll = try await coordinator.handleAgentModels(.init(workspacePane: identity), paneID: "%1")
            #expect(freshPoll.models.map(\.id) == ["model-a"])
            #expect(cliCalls.value == 1)
            #expect(contextCalls.value == 1)

            // 3. Natural TTL expiry after initial fresh read -> ordinary poll schedules SWR and promotes model-b.
            currentPayload.setValue(payloadB)
            try await Task.sleep(for: .milliseconds(550))
            var promotedB: [AgentModelOption] = []
            for _ in 0..<40 {
                let snap = try await coordinator.handleAgentModels(.init(workspacePane: identity), paneID: "%1")
                promotedB = snap.models
                if promotedB.map(\.id) == ["model-b"] { break }
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(promotedB.map(\.id) == ["model-b"])
            #expect(cliCalls.value == 2)

            // 4. Second natural TTL expiry after SWR promotion -> ordinary poll schedules SWR again and promotes model-c.
            currentPayload.setValue(payloadC)
            try await Task.sleep(for: .milliseconds(550))
            var promotedC: [AgentModelOption] = []
            for _ in 0..<40 {
                let snap = try await coordinator.handleAgentModels(.init(workspacePane: identity), paneID: "%1")
                promotedC = snap.models
                if promotedC.map(\.id) == ["model-c"] { break }
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(promotedC.map(\.id) == ["model-c"])
            #expect(cliCalls.value == 3)
            await registry.disable("codex")
        }
    }

    @Test("R04/R05: Invalidated or superseded discovery never displays stale models, never submits selection, and rejects Settings stale reads")
    func invalidatedAndSupersededDiscoveryNeverServesStaleModelsOrSelects() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r04-r05-stale-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent("codex")
        try Data("#!/bin/sh\n".utf8).write(to: bin)

        // 1. Superseded foreground A receives newer forced refresh B instead of stale A.
        let key = AgentModelCatalogScopeKey.make(
            pluginID: "codex",
            context: AgentModelContext(
                invocation: .init(executable: bin.path, arguments: [], version: "codex-cli 0.180.1"),
                environment: [:],
                directory: root.path,
                discoveryExecutable: bin.path,
                discoveryVersion: "codex-cli 0.180.1"
            ),
            pluginSettingsData: Data("{}".utf8)
        )
        let modelA = [AgentModelOption(id: "stale-a", name: "Stale A", efforts: ["low"], defaultEffort: "low")]
        let modelB = [AgentModelOption(id: "fresh-b", name: "Fresh B", efforts: ["low"], defaultEffort: "low")]
        let cache = AgentModelCatalogCache()
        let aStarted = LockIsolated(false)
        let holdA = LockIsolated(true)
        let taskA = Task { @MainActor in
            try await cache.resolve(key: key, forceRefresh: false, diskURL: nil) {
                aStarted.setValue(true)
                while holdA.value { try await Task.sleep(for: .milliseconds(10)) }
                return modelA
            }
        }
        for _ in 0..<50 where !aStarted.value { try await Task.sleep(for: .milliseconds(10)) }
        let resB = try await cache.resolve(key: key, forceRefresh: true, diskURL: nil) { modelB }
        #expect(resB.models == modelB)
        holdA.setValue(false)
        let resA = try await taskA.value
        #expect(resA.models == modelB)
        #expect(resA.version == resB.version)

        // 2. Settings change mid-flight during handleAgentModels (with selection!) throws,
        // does not persist stale models, and NEVER submits terminal commands.
        let identity = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let convID = "01a29d8c-0000-70f0-a00e-1234567890ab"
        let sep = String(PaneInfo.fieldSeparator)
        let basePaneFields = [
            "%1", "work", "0", "0", "codex", root.path, "80", "5", "1", "", "", "dev", "1",
            "", "", "", "@1", identity.serverID,
            identity.sessionID.uuidString, identity.windowID.uuidString, identity.paneID.uuidString,
            "$1", "", "0", "", "", "",
        ]
        let paneRow = basePaneFields.joined(separator: sep)
        let singlePaneRow = (basePaneFields + ["100", "0"]).joined(separator: sep)
        let terminal = ["80", "5", "2", "1", "1", "1", "0", "codex"].joined(separator: sep) + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  Stale A low · \(root.path)\n\n"
        let staleJSON = Data(#"{"models":[{"slug":"stale-a","display_name":"Stale A","supported_reasoning_levels":[{"effort":"low"}],"default_reasoning_level":"low","visibility":"list"}]}"#.utf8)

        let cliStarted = LockIsolated(false)
        let holdCLI = LockIsolated(true)
        let launchedCount = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[LoginShellPath.self] = .testValue
            $0[AgentCLIClient.self].inspect = { _, _ in .available(path: bin.path, version: "codex-cli 0.180.1") }
            $0[CodexNativeChatClient.self].binding = { _, _ in nil }
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "rt-1" }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in convID }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in convID }
            $0[WorkspaceAgentProcessClient.self].modelContext = { _, _, _, _ in
                AgentModelContext(
                    invocation: .init(executable: bin.path, arguments: [], version: "codex-cli 0.180.1"),
                    environment: [:],
                    directory: root.path,
                    discoveryExecutable: bin.path,
                    discoveryVersion: "codex-cli 0.180.1"
                )
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await MainActor.run {
                    try launch {
                        launchedCount.withValue { $0 += 1 }
                    }
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "100 1 zsh\n101 100 codex\n"
                } else if args.contains("list-panes") {
                    output = "%1\(sep)100\(sep)\(root.path)\n"
                } else if args.first == "display-message" {
                    output = (args.last?.contains("#{pane_pid}") == true) ? singlePaneRow : paneRow
                } else if args.first == "if-shell" {
                    output = terminal
                } else {
                    throw AgentModelError("Unexpected command")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                cliStarted.setValue(true)
                while holdCLI.value { try await Task.sleep(for: .milliseconds(10)) }
                return .init(exitCode: 0, stdout: staleJSON, stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            let initialSettings = try JSONEncoder().encode(CodexSettings(commandPath: bin.path, exportTelemetry: false))
            #expect(await coordinator.setPluginSettings(id: "codex", initialSettings) == nil)
            await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: initialSettings, marketplaceSource: root))
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([
                .init(paneId: "%1", agentSession: .init(paneId: "%1", pluginID: "codex", processRuntimeID: "rt-1"), claudeSessionID: convID, workspaceIdentity: identity),
            ])

            let switchTask = Task { @MainActor in
                try await coordinator.handleAgentModels(
                    .init(workspacePane: identity, runtimeID: "rt-1", selection: .init(model: "stale-a", effort: "low"), expectedConversationID: convID),
                    paneID: "%1"
                )
            }
            for _ in 0..<80 where !cliStarted.value { try await Task.sleep(for: .milliseconds(10)) }
            #expect(cliStarted.value)

            // Mutate plugin settings mid-flight -> invalidates catalog & bumps pluginSettingsRevision.
            let updatedSettings = try JSONEncoder().encode(CodexSettings(commandPath: bin.path, exportTelemetry: true))
            #expect(await coordinator.setPluginSettings(id: "codex", updatedSettings) == nil)
            holdCLI.setValue(false)

            await #expect(throws: AgentModelError.self) {
                _ = try await switchTask.value
            }
            #expect(launchedCount.value == 0)
            #expect(coordinator.agentModelCatalogs["%1"] == nil)

            // 3. Settings sibling (`agentProviderModels`) also rejects mid-flight settings invalidation.
            cliStarted.setValue(false)
            holdCLI.setValue(true)
            let settingsTask = Task { @MainActor in
                try await coordinator.agentProviderModels(pluginID: "codex", providerID: nil, refresh: false)
            }
            for _ in 0..<80 where !cliStarted.value { try await Task.sleep(for: .milliseconds(10)) }
            let updatedSettings2 = try JSONEncoder().encode(CodexSettings(commandPath: bin.path, exportTelemetry: false))
            #expect(await coordinator.setPluginSettings(id: "codex", updatedSettings2) == nil)
            holdCLI.setValue(false)
            await #expect(throws: AgentModelError.self) {
                _ = try await settingsTask.value
            }

            await registry.disable("codex")
        }
    }

    @Test("R04/R05: Settings change during post-discovery terminal capture or write-lock wait rejects stale catalog and submits zero terminal commands")
    func postDiscoverySettingsChangeDuringTerminalCaptureAndWriteLockRejectsStaleCatalog() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r04-post-capture-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent("codex")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        let identity = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let convID = "01a29d8c-0000-70f0-a00e-1234567890ab"
        let sep = String(PaneInfo.fieldSeparator)
        let basePaneFields = [
            "%1", "work", "0", "0", "codex", root.path, "80", "5", "1", "", "", "dev", "1",
            "", "", "", "@1", identity.serverID,
            identity.sessionID.uuidString, identity.windowID.uuidString, identity.paneID.uuidString,
            "$1", "", "0", "", "", "",
        ]
        let paneRow = basePaneFields.joined(separator: sep)
        let singlePaneRow = (basePaneFields + ["100", "0"]).joined(separator: sep)
        let terminal = ["80", "5", "2", "1", "1", "1", "0", "codex"].joined(separator: sep) + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  Stale A low · \(root.path)\n\n"
        let staleJSON = Data(#"{"models":[{"slug":"stale-a","display_name":"Stale A","supported_reasoning_levels":[{"effort":"low"}],"default_reasoning_level":"low","visibility":"list"}]}"#.utf8)

        let captureEntered = LockIsolated(false)
        let holdCapture = LockIsolated(true)
        let launchedCount = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[CodexNativeChatClient.self].binding = { _, _ in nil }
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "rt-1" }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in convID }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in convID }
            $0[WorkspaceAgentProcessClient.self].modelContext = { _, _, _, _ in
                AgentModelContext(
                    invocation: .init(executable: bin.path, arguments: [], version: "codex-cli 0.180.1"),
                    environment: [:],
                    directory: root.path,
                    discoveryExecutable: bin.path,
                    discoveryVersion: "codex-cli 0.180.1"
                )
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await MainActor.run {
                    try launch {
                        launchedCount.withValue { $0 += 1 }
                    }
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "100 1 zsh\n101 100 codex\n"
                } else if args.contains("list-panes") {
                    output = "%1\(sep)100\(sep)\(root.path)\n"
                } else if args.first == "display-message" {
                    output = (args.last?.contains("#{pane_pid}") == true) ? singlePaneRow : paneRow
                } else if args.first == "if-shell" {
                    captureEntered.setValue(true)
                    while holdCapture.value { try await Task.sleep(for: .milliseconds(10)) }
                    output = terminal
                } else {
                    throw AgentModelError("Unexpected command")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                .init(exitCode: 0, stdout: staleJSON, stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            let settingsV1 = try JSONEncoder().encode(CodexSettings(commandPath: bin.path, exportTelemetry: false))
            #expect(await coordinator.setPluginSettings(id: "codex", settingsV1) == nil)
            await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: settingsV1, marketplaceSource: root))
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([
                .init(paneId: "%1", agentSession: .init(paneId: "%1", pluginID: "codex", processRuntimeID: "rt-1"), claudeSessionID: convID, workspaceIdentity: identity),
            ])

            // 1. Read path suspended inside `if-shell` terminal capture after catalog A returned:
            // mutating codex settings rejects stale A and prevents writing stale pane cache.
            let readTask = Task { @MainActor in
                try await coordinator.handleAgentModels(.init(workspacePane: identity), paneID: "%1")
            }
            for _ in 0..<80 where !captureEntered.value { try await Task.sleep(for: .milliseconds(10)) }
            #expect(captureEntered.value)
            let settingsV2 = try JSONEncoder().encode(CodexSettings(commandPath: bin.path, exportTelemetry: true))
            #expect(await coordinator.setPluginSettings(id: "codex", settingsV2) == nil)
            holdCapture.setValue(false)
            await #expect(throws: AgentModelError.self) {
                _ = try await readTask.value
            }

            // 2. Switch path (`selection != nil`) suspended inside `if-shell`:
            // mutating codex settings throws with ZERO `send-keys` commands.
            captureEntered.setValue(false)
            holdCapture.setValue(true)
            let switchTask = Task { @MainActor in
                try await coordinator.handleAgentModels(
                    .init(workspacePane: identity, runtimeID: "rt-1", selection: .init(model: "stale-a", effort: "low"), expectedConversationID: convID),
                    paneID: "%1"
                )
            }
            for _ in 0..<80 where !captureEntered.value { try await Task.sleep(for: .milliseconds(10)) }
            #expect(captureEntered.value)
            let settingsV3 = try JSONEncoder().encode(CodexSettings(commandPath: bin.path, exportTelemetry: false))
            #expect(await coordinator.setPluginSettings(id: "codex", settingsV3) == nil)
            holdCapture.setValue(false)
            await #expect(throws: AgentModelError.self) {
                _ = try await switchTask.value
            }
            #expect(launchedCount.value == 0)

            // 3. Switch path suspended waiting for `agentConfigWriteLock` after initial capture:
            // mutating codex settings before lock release aborts before `selectModel` with zero keys.
            let lockAcquired = LockIsolated(false)
            let holdLock = LockIsolated(true)
            let blocker = Task {
                try await coordinator.agentConfigWriteLock.withLock(paneID: "%1", deadline: ContinuousClock.now + .seconds(5)) {
                    lockAcquired.setValue(true)
                    while holdLock.value { try await Task.sleep(for: .milliseconds(10)) }
                }
            }
            for _ in 0..<80 where !lockAcquired.value { try await Task.sleep(for: .milliseconds(10)) }
            let lockedSwitch = Task { @MainActor in
                try await coordinator.handleAgentModels(
                    .init(workspacePane: identity, runtimeID: "rt-1", selection: .init(model: "stale-a", effort: "low"), expectedConversationID: convID),
                    paneID: "%1"
                )
            }
            try await Task.sleep(for: .milliseconds(80))
            let settingsV4 = try JSONEncoder().encode(CodexSettings(commandPath: bin.path, exportTelemetry: true))
            #expect(await coordinator.setPluginSettings(id: "codex", settingsV4) == nil)
            holdLock.setValue(false)
            try await blocker.value
            await #expect(throws: AgentModelError.self) {
                _ = try await lockedSwitch.value
            }
            #expect(launchedCount.value == 0)

            await registry.disable("codex")
        }
    }

    @Test("R05: Saving unrelated plugin settings does not interrupt in-flight discovery, Settings reads, or error fallback while global invalidation still rejects")
    func savingUnrelatedPluginSettingsDoesNotInterruptOtherPluginReads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r05-cross-plugin-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent("codex")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        let identity = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sep = String(PaneInfo.fieldSeparator)
        let basePaneFields = [
            "%1", "work", "0", "0", "codex", root.path, "80", "5", "1", "", "", "dev", "1",
            "", "", "", "@1", identity.serverID,
            identity.sessionID.uuidString, identity.windowID.uuidString, identity.paneID.uuidString,
            "$1", "", "0", "", "", "",
        ]
        let paneRow = basePaneFields.joined(separator: sep)
        let singlePaneRow = (basePaneFields + ["100", "0"]).joined(separator: sep)
        let terminal = ["80", "5", "2", "1", "1", "1", "0", "codex"].joined(separator: sep) + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  Model A low · \(root.path)\n\n"
        let validJSON = Data(#"{"models":[{"slug":"model-a","display_name":"Model A","supported_reasoning_levels":[{"effort":"low"}],"default_reasoning_level":"low","visibility":"list"}]}"#.utf8)

        let cliStarted = LockIsolated(false)
        let holdCLI = LockIsolated(true)
        let failCLI = LockIsolated(false)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[LoginShellPath.self] = .testValue
            $0[AgentCLIClient.self].inspect = { _, _ in .available(path: bin.path, version: "codex-cli 0.180.1") }
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "rt-1" }
            $0[WorkspaceAgentProcessClient.self].modelContext = { _, _, _, _ in
                AgentModelContext(
                    invocation: .init(executable: bin.path, arguments: [], version: "codex-cli 0.180.1"),
                    environment: [:],
                    directory: root.path,
                    discoveryExecutable: bin.path,
                    discoveryVersion: "codex-cli 0.180.1"
                )
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "100 1 zsh\n101 100 codex\n"
                } else if args.contains("list-panes") {
                    output = "%1\(sep)100\(sep)\(root.path)\n"
                } else if args.first == "display-message" {
                    output = (args.last?.contains("#{pane_pid}") == true) ? singlePaneRow : paneRow
                } else if args.first == "if-shell" {
                    output = terminal
                } else {
                    throw AgentModelError("Unexpected command")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                cliStarted.setValue(true)
                while holdCLI.value { try await Task.sleep(for: .milliseconds(10)) }
                if failCLI.value {
                    throw AgentModelError("Transient CLI outage")
                }
                return .init(exitCode: 0, stdout: validJSON, stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            let codexSettings = try JSONEncoder().encode(CodexSettings(commandPath: bin.path, exportTelemetry: false))
            #expect(await coordinator.setPluginSettings(id: "codex", codexSettings) == nil)
            await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: codexSettings, marketplaceSource: root))
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([
                .init(paneId: "%1", agentSession: .init(paneId: "%1", pluginID: "codex"), workspaceIdentity: identity),
            ])

            // 1. In-flight handleAgentModels for codex succeeds even when unrelated claude-code settings are saved.
            let paneRead = Task { @MainActor in
                try await coordinator.handleAgentModels(.init(workspacePane: identity), paneID: "%1")
            }
            for _ in 0..<80 where !cliStarted.value { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await coordinator.setPluginSettings(id: "claude-code", Data("{}".utf8)) == nil)
            holdCLI.setValue(false)
            let snap = try await paneRead.value
            #expect(snap.models.map(\.id) == ["model-a"])

            // 2. Refresh failure for codex while unrelated claude-code settings are saved STILL falls back
            // to codex's previous list with catalogWarning.
            cliStarted.setValue(false)
            holdCLI.setValue(true)
            failCLI.setValue(true)
            let fallbackRead = Task { @MainActor in
                try await coordinator.handleAgentModels(.init(workspacePane: identity, refresh: true), paneID: "%1")
            }
            for _ in 0..<80 where !cliStarted.value { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await coordinator.setPluginSettings(id: "claude-code", Data("{}".utf8)) == nil)
            holdCLI.setValue(false)
            let fallbackSnap = try await fallbackRead.value
            #expect(fallbackSnap.models.map(\.id) == ["model-a"])
            #expect(fallbackSnap.catalogWarning?.contains("previous list") == true)

            // 3. Settings read (`agentProviderModels`) for codex succeeds when unrelated claude-code settings change.
            cliStarted.setValue(false)
            holdCLI.setValue(true)
            failCLI.setValue(false)
            let settingsRead = Task { @MainActor in
                try await coordinator.agentProviderModels(pluginID: "codex", providerID: nil, refresh: true)
            }
            for _ in 0..<80 where !cliStarted.value { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await coordinator.setPluginSettings(id: "claude-code", Data("{}".utf8)) == nil)
            holdCLI.setValue(false)
            let providerModels = try await settingsRead.value
            #expect(providerModels.map(\.id) == ["model-a"])

            // 4. True global invalidation (`bumpPluginSettingsAndRepublish`) still rejects in-flight reads!
            cliStarted.setValue(false)
            holdCLI.setValue(true)
            let globalInvalidated = Task { @MainActor in
                try await coordinator.agentProviderModels(pluginID: "codex", providerID: nil, refresh: true)
            }
            for _ in 0..<80 where !cliStarted.value { try await Task.sleep(for: .milliseconds(10)) }
            await coordinator.bumpPluginSettingsAndRepublish()
            holdCLI.setValue(false)
            await #expect(throws: AgentModelError.self) {
                _ = try await globalInvalidated.value
            }

            await registry.disable("codex")
        }
    }

    @Test("R04/R05: Catalog generation guard runs at runWithLaunch authorization boundary for first submit, zero-write retry, and key sends while preserving unchanged and post-first-byte completions")
    func catalogGenerationCheckedAtRunWithLaunchAuthorizationBoundary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r04-launch-boundary-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent("codex")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        let identity = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let convID = "01a29d8c-0000-70f0-a00e-1234567890ab"
        let sep = String(PaneInfo.fieldSeparator)
        let basePaneFields = [
            "%1", "work", "0", "0", "codex", root.path, "80", "5", "1", "", "", "dev", "1",
            "", "", "", "@1", identity.serverID,
            identity.sessionID.uuidString, identity.windowID.uuidString, identity.paneID.uuidString,
            "$1", "", "0", "", "", "",
        ]
        let paneRow = basePaneFields.joined(separator: sep)
        let singlePaneRow = (basePaneFields + ["100", "0"]).joined(separator: sep)
        let header = ["80", "5", "2", "1", "1", "1", "0", "codex"].joined(separator: sep)
        let terminalA = header + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  Model A low · \(root.path)\n\n"
        let terminalB = header + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  Model B high · \(root.path)\n\n"
        let catalogJSON = Data(#"{"models":[{"slug":"model-a","display_name":"Model A","supported_reasoning_levels":[{"effort":"low"}],"default_reasoning_level":"low","visibility":"list"},{"slug":"model-b","display_name":"Model B","supported_reasoning_levels":[{"effort":"high"}],"default_reasoning_level":"high","visibility":"list"}]}"#.utf8)

        let activeTerminal = LockIsolated(terminalA)
        let enteredLaunchIndex = LockIsolated(0)
        let pauseOnAttempt = LockIsolated<Int?>(nil)
        let holdLaunch = LockIsolated(false)
        let rejectFirstLaunch = LockIsolated(false)
        let launchedCount = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[CodexNativeChatClient.self].binding = { _, _ in nil }
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "rt-1" }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in convID }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in convID }
            $0[WorkspaceAgentProcessClient.self].modelContext = { _, _, _, _ in
                AgentModelContext(
                    invocation: .init(executable: bin.path, arguments: [], version: "codex-cli 0.180.1"),
                    environment: [:],
                    directory: root.path,
                    discoveryExecutable: bin.path,
                    discoveryVersion: "codex-cli 0.180.1"
                )
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                let callIndex = enteredLaunchIndex.withValue { $0 += 1; return $0 }
                if pauseOnAttempt.value == callIndex {
                    while holdLaunch.value {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
                try await MainActor.run {
                    try launch {
                        launchedCount.withValue { $0 += 1 }
                    }
                }
                if rejectFirstLaunch.value, callIndex == 1 {
                    return .init(exitCode: 0, stdout: Data(AgentModelTmuxSubmission.rejection.utf8), stderr: Data())
                }
                activeTerminal.setValue(terminalB)
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "100 1 zsh\n101 100 codex\n"
                } else if args.contains("list-panes") {
                    output = "%1\(sep)100\(sep)\(root.path)\n"
                } else if args.first == "display-message" {
                    output = (args.last?.contains("#{pane_pid}") == true) ? singlePaneRow : paneRow
                } else if args.first == "if-shell" {
                    output = activeTerminal.value
                } else {
                    throw AgentModelError("Unexpected command")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                .init(exitCode: 0, stdout: catalogJSON, stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            let settingsV1 = try JSONEncoder().encode(CodexSettings(commandPath: bin.path, exportTelemetry: false))
            #expect(await coordinator.setPluginSettings(id: "codex", settingsV1) == nil)
            await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: settingsV1, marketplaceSource: root))
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([
                .init(paneId: "%1", agentSession: .init(paneId: "%1", pluginID: "codex", processRuntimeID: "rt-1"), claudeSessionID: convID, workspaceIdentity: identity),
            ])

            // 1. First submit: suspend inside `runWithLaunch` BEFORE calling `launch`, mutate codex settings -> 0 launches!
            pauseOnAttempt.setValue(1)
            holdLaunch.setValue(true)
            let firstBlocked = Task { @MainActor in
                try await coordinator.handleAgentModels(
                    .init(workspacePane: identity, runtimeID: "rt-1", selection: .init(model: "model-b", effort: "high"), expectedConversationID: convID),
                    paneID: "%1"
                )
            }
            for _ in 0..<80 where enteredLaunchIndex.value < 1 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(enteredLaunchIndex.value == 1)
            let settingsV2 = try JSONEncoder().encode(CodexSettings(commandPath: bin.path, exportTelemetry: true))
            #expect(await coordinator.setPluginSettings(id: "codex", settingsV2) == nil)
            holdLaunch.setValue(false)
            do {
                _ = try await firstBlocked.value
                Issue.record("Expected first submit to fail after settings changed")
            } catch let error as AgentModelError {
                #expect(error.localizedDescription.contains("Agent settings changed"))
            }
            #expect(launchedCount.value == 0)

            // 2. Zero-write retry: attempt 1 returns tmux rejection (zero bytes sent), attempt 2 pauses before `launch`
            // while codex settings change -> retry does NOT launch (total launches stays 1)!
            activeTerminal.setValue(terminalA)
            enteredLaunchIndex.setValue(0)
            launchedCount.setValue(0)
            rejectFirstLaunch.setValue(true)
            pauseOnAttempt.setValue(2)
            holdLaunch.setValue(true)
            let retryBlocked = Task { @MainActor in
                try await coordinator.handleAgentModels(
                    .init(workspacePane: identity, runtimeID: "rt-1", selection: .init(model: "model-b", effort: "high"), expectedConversationID: convID),
                    paneID: "%1"
                )
            }
            for _ in 0..<120 where enteredLaunchIndex.value < 2 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(enteredLaunchIndex.value == 2)
            #expect(launchedCount.value == 1)
            let settingsV3 = try JSONEncoder().encode(CodexSettings(commandPath: bin.path, exportTelemetry: false))
            #expect(await coordinator.setPluginSettings(id: "codex", settingsV3) == nil)
            holdLaunch.setValue(false)
            do {
                _ = try await retryBlocked.value
                Issue.record("Expected zero-write retry to fail after settings changed")
            } catch let error as AgentModelError {
                #expect(error.localizedDescription.contains("Agent settings changed"))
            }
            #expect(launchedCount.value == 1)

            // 3. Control (preserved path): unchanged codex settings (plus concurrent unrelated claude-code save)
            // executes `launch()` once and confirms switch to Model B high!
            activeTerminal.setValue(terminalA)
            enteredLaunchIndex.setValue(0)
            launchedCount.setValue(0)
            rejectFirstLaunch.setValue(false)
            pauseOnAttempt.setValue(1)
            holdLaunch.setValue(true)
            let controlSwitch = Task { @MainActor in
                try await coordinator.handleAgentModels(
                    .init(workspacePane: identity, runtimeID: "rt-1", selection: .init(model: "model-b", effort: "high"), expectedConversationID: convID),
                    paneID: "%1"
                )
            }
            for _ in 0..<80 where enteredLaunchIndex.value < 1 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await coordinator.setPluginSettings(id: "claude-code", Data("{}".utf8)) == nil)
            holdLaunch.setValue(false)
            let controlSnap = try await controlSwitch.value
            #expect(launchedCount.value == 1)
            #expect(controlSnap.selection == .init(model: "model-b", effort: "high"))

            await registry.disable("codex")

            // 4. `sendAgentModelKeys` path (before first key vs after first key):
            // Install a lightweight key-sending model provider under "codex" to test `sendAgentModelKeys`.
            let keyRegistry = PluginRegistry()
            keyRegistry.installCoreForTesting("codex", core: KeySendingTestModelPlugin())
            coordinator.pluginRegistry = keyRegistry
            coordinator.agentModelCatalogs.removeAll()
            coordinator.agentModelCatalogCache.invalidateAll()

            // 4a. Settings change before FIRST key's `launch` -> 0 launches!
            activeTerminal.setValue(terminalA)
            enteredLaunchIndex.setValue(0)
            launchedCount.setValue(0)
            pauseOnAttempt.setValue(1)
            holdLaunch.setValue(true)
            let firstKeyBlocked = Task { @MainActor in
                try await coordinator.handleAgentModels(
                    .init(workspacePane: identity, runtimeID: "rt-1", selection: .init(model: "model-b", effort: "high"), expectedConversationID: convID),
                    paneID: "%1"
                )
            }
            for _ in 0..<80 where enteredLaunchIndex.value < 1 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(enteredLaunchIndex.value == 1)
            coordinator.agentModelCatalogCache.invalidate(pluginID: "codex")
            holdLaunch.setValue(false)
            do {
                _ = try await firstKeyBlocked.value
                Issue.record("Expected first key send to fail after settings changed")
            } catch let error as AgentModelError {
                #expect(error.localizedDescription.contains("Agent settings changed"))
            }
            #expect(launchedCount.value == 0)

            // 4b. Preserved post-first-byte completion: first key launches, then settings change before SECOND key
            // -> second key STILL completes cleanly (2 launches) and stale catalog is NOT written back to pane cache.
            activeTerminal.setValue(terminalA)
            enteredLaunchIndex.setValue(0)
            launchedCount.setValue(0)
            pauseOnAttempt.setValue(2)
            holdLaunch.setValue(true)
            coordinator.agentModelCatalogs.removeAll()
            let postFirstKey = Task { @MainActor in
                try await coordinator.handleAgentModels(
                    .init(workspacePane: identity, runtimeID: "rt-1", selection: .init(model: "model-b", effort: "high"), expectedConversationID: convID),
                    paneID: "%1"
                )
            }
            for _ in 0..<80 where enteredLaunchIndex.value < 2 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(enteredLaunchIndex.value == 2)
            #expect(launchedCount.value == 1)
            coordinator.agentModelCatalogCache.invalidate(pluginID: "codex")
            holdLaunch.setValue(false)
            let completedSnap = try await postFirstKey.value
            #expect(launchedCount.value == 2)
            #expect(completedSnap.selection == .init(model: "model-b", effort: "high"))
            // Final writeback skipped because catalog generation changed before return;
            // pre-switch cache entry carries the old generation and will re-resolve on next read.
            #expect(coordinator.agentModelCatalogs["%1"]?.selection == nil)
            #expect(coordinator.agentModelCatalogs["%1"]?.catalogGeneration != coordinator.agentModelCatalogCache.generationToken(forPluginID: "codex"))
        }
    }

    @Test("Non-blocking cold catalog read (Checking source) returns immediately while kicking off single-flight warm-up joined by subsequent blocking reads")
    func nonBlockingColdCatalogWarmUpAndSingleFlightJoin() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-nonblock-cold-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent("codex")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        let identity = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sep = String(PaneInfo.fieldSeparator)
        let basePaneFields = [
            "%1", "work", "0", "0", "codex", root.path, "80", "5", "1", "", "", "dev", "1",
            "", "", "", "@1", identity.serverID,
            identity.sessionID.uuidString, identity.windowID.uuidString, identity.paneID.uuidString,
            "$1", "", "0", "", "", "",
        ]
        let paneRow = basePaneFields.joined(separator: sep)
        let singlePaneRow = (basePaneFields + ["100", "0"]).joined(separator: sep)
        let terminal = ["80", "5", "2", "1", "1", "1", "0", "codex"].joined(separator: sep) + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  Model A low · \(root.path)\n\n"
        let validJSON = Data(#"{"models":[{"slug":"model-a","display_name":"Model A","supported_reasoning_levels":[{"effort":"low"}],"default_reasoning_level":"low","visibility":"list"}]}"#.utf8)

        let cliCalls = LockIsolated(0)
        let cliStarted = LockIsolated(false)
        let cliFinished = LockIsolated(false)
        let holdCLI = LockIsolated(true)
        defer { holdCLI.setValue(false) }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[LoginShellPath.self] = .testValue
            $0[AgentCLIClient.self].inspect = { _, _ in .available(path: bin.path, version: "codex-cli 0.180.1") }
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "rt-1" }
            $0[WorkspaceAgentProcessClient.self].modelContext = { _, _, _, _ in
                AgentModelContext(
                    invocation: .init(executable: bin.path, arguments: [], version: "codex-cli 0.180.1"),
                    environment: [:],
                    directory: root.path,
                    discoveryExecutable: bin.path,
                    discoveryVersion: "codex-cli 0.180.1"
                )
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "100 1 zsh\n101 100 codex\n"
                } else if args.contains("list-panes") {
                    output = "%1\(sep)100\(sep)\(root.path)\n"
                } else if args.first == "display-message" {
                    output = (args.last?.contains("#{pane_pid}") == true) ? singlePaneRow : paneRow
                } else if args.first == "if-shell" {
                    output = terminal
                } else {
                    throw AgentModelError("Unexpected command")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                cliCalls.withValue { $0 += 1 }
                cliStarted.setValue(true)
                let deadline = ContinuousClock.now + .seconds(5)
                while holdCLI.value && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                cliFinished.setValue(true)
                return .init(exitCode: 0, stdout: validJSON, stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            let codexSettings = try JSONEncoder().encode(CodexSettings(commandPath: bin.path, exportTelemetry: false))
            #expect(await coordinator.setPluginSettings(id: "codex", codexSettings) == nil)
            await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: codexSettings, marketplaceSource: root))
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([
                .init(paneId: "%1", agentSession: .init(paneId: "%1", pluginID: "codex"), workspaceIdentity: identity),
            ])

            // 1. Cold read with `nonBlockingColdCatalog: true` returns while slow CLI is still held
            //    (never waiting for discovery to finish) and without polluting `agentModelCatalogs["%1"]`.
            let coldSnap = try await coordinator.handleAgentModels(
                .init(workspacePane: identity),
                paneID: "%1",
                nonBlockingColdCatalog: true
            )
            #expect(!cliFinished.value)
            #expect(coldSnap.models.isEmpty)
            #expect(coordinator.agentModelCatalogs["%1"] == nil)

            // Wait until the kicked-off background warm-up reaches the CLI stub.
            for _ in 0..<80 where !cliStarted.value { try await Task.sleep(for: .milliseconds(10)) }
            #expect(cliCalls.value == 1)

            // 2. Subsequent blocking read (`fork()` / deferred `awaitModelCatalog: true`) joins that EXACT single-flight task (zero duplicate spawns).
            let blockingTask = Task { @MainActor in
                try await coordinator.handleAgentModels(.init(workspacePane: identity), paneID: "%1")
            }
            try await Task.sleep(for: .milliseconds(40))
            holdCLI.setValue(false)
            let fullSnap = try await blockingTask.value
            #expect(cliCalls.value == 1)
            #expect(fullSnap.models.map(\.id) == ["model-a"])

            // 3. Once warm, `nonBlockingColdCatalog: true` immediately returns the full cached catalog.
            let warmSnap = try await coordinator.handleAgentModels(
                .init(workspacePane: identity),
                paneID: "%1",
                nonBlockingColdCatalog: true
            )
            #expect(cliCalls.value == 1)
            #expect(warmSnap.models.map(\.id) == ["model-a"])

            // 4. R04 (Round 2): Default `prepareAgentForkSourceContext` (`awaitModelCatalog: true`,
            //    matching legacy Viewer `PrepareAgentFork.awaitModelCatalog == nil`) waits for cold
            //    catalog and returns populated `modelOptions`, while explicit `false` stays non-blocking.
            coordinator.agentModelCatalogs.removeAll()
            coordinator.agentModelCatalogCache.invalidateAll()
            cliStarted.setValue(false)
            cliFinished.setValue(false)
            holdCLI.setValue(true)

            let convID = UUID().uuidString.lowercased()
            let forkPane = PaneState(
                paneId: "%1",
                sessionName: "work",
                tmuxWindowId: "@1",
                currentPath: root.path,
                agentSession: .init(paneId: "%1", pluginID: "codex", processRuntimeID: "rt-1"),
                claudeSessionID: convID,
                workspaceIdentity: identity
            )
            let forkSource = try #require(AgentForkSource(pane: forkPane))
            let savedIdentity = AgentSessionIdentity(source: forkSource, processID: "101", runtimeID: "rt-1")
            let preloaded: [String: TmuxService.DetectedAgentPane] = [
                "%1": .init(path: root.path, pluginID: "codex", processIDs: ["101"], serverID: identity.serverID, serverProcessID: 1),
            ]
            coordinator.windowManager.setPaneStatesForPreview([forkPane])

            try await withDependencies {
                $0[AgentSessionIdentityClient.self].load = { paneID in paneID == "%1" ? savedIdentity : nil }
                $0[AgentSessionIdentityClient.self].runtimeID = { _ in "rt-1" }
                $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in convID }
                $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                    .init(executable: bin.path, arguments: [], version: "codex-cli 0.180.1")
                }
            } operation: {
                // Default (`awaitModelCatalog: true`, legacy Viewer nil) awaits cold catalog and returns models.
                let legacyTask = Task { @MainActor in
                    try await coordinator.prepareAgentForkSourceContext(forkSource, scanMode: .preloaded(preloaded))
                }
                for _ in 0..<80 where !cliStarted.value { try await Task.sleep(for: .milliseconds(10)) }
                #expect(!cliFinished.value)
                holdCLI.setValue(false)
                let legacyContext = try await legacyTask.value
                #expect(legacyContext.settings.modelOptions?.map(\.id) == ["model-a"])
            }

            await registry.disable("codex")
        }
    }

    @Test("R03: Non-blocking Fork warm-cache read enforces validateModelDiscoveryPrerequisites before hitting cache and isolates Codex --profile in scope key")
    func nonBlockingWarmCatalogEnforcesPrerequisitesBeforeCacheHit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r03-prereq-warm-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent("codex")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        let identity1 = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let identity2 = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sep = String(PaneInfo.fieldSeparator)
        let paneRow1 = ["%1", "work", "0", "0", "codex", root.path, "80", "5", "1", "", "", "dev", "1", "", "", "", "@1", identity1.serverID, identity1.sessionID.uuidString, identity1.windowID.uuidString, identity1.paneID.uuidString, "$1", "0"].joined(separator: sep)
        let paneRow2 = ["%2", "work", "0", "1", "codex", root.path, "80", "5", "1", "", "", "dev", "1", "", "", "", "@1", identity2.serverID, identity2.sessionID.uuidString, identity2.windowID.uuidString, identity2.paneID.uuidString, "$1", "0"].joined(separator: sep)
        let terminal = ["80", "5", "2", "1", "1", "1", "0", "codex"].joined(separator: sep) + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  Model A low · \(root.path)\n\n"
        let validJSON = Data(#"{"models":[{"slug":"model-a","display_name":"Model A","supported_reasoning_levels":[{"effort":"low"}],"default_reasoning_level":"low","visibility":"list"}]}"#.utf8)

        // 1. Scope key differentiates `--profile` / `-p` arguments for Codex.
        let normalCtx = AgentModelContext(
            invocation: .init(executable: bin.path, arguments: [], version: "codex-cli 0.180.1"),
            environment: [:],
            directory: root.path,
            discoveryExecutable: bin.path,
            discoveryVersion: "codex-cli 0.180.1"
        )
        let profileCtx = AgentModelContext(
            invocation: .init(executable: bin.path, arguments: ["--profile", "work"], version: "codex-cli 0.180.1"),
            environment: [:],
            directory: root.path,
            discoveryExecutable: bin.path,
            discoveryVersion: "codex-cli 0.180.1"
        )
        let normalKey = AgentModelCatalogScopeKey.make(pluginID: "codex", context: normalCtx, pluginSettingsData: Data())
        let profileKey = AgentModelCatalogScopeKey.make(pluginID: "codex", context: profileCtx, pluginSettingsData: Data())
        #expect(normalKey != profileKey)

        // 2. Warm cache on pane %1 (normal), then query pane %2 (`--profile work`) with `nonBlockingColdCatalog: true`
        //    -> MUST fail prerequisites BEFORE consulting warm cache and MUST NOT pollute `agentModelCatalogs["%2"]`.
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[LoginShellPath.self] = .testValue
            $0[AgentCLIClient.self].inspect = { _, _ in .available(path: bin.path, version: "codex-cli 0.180.1") }
            $0[AgentSessionIdentityClient.self].runtimeID = { pid in "rt-\(pid)" }
            $0[WorkspaceAgentProcessClient.self].modelContext = { pid, _, _, _ in
                pid == "102" ? profileCtx : normalCtx
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "100 1 zsh\n101 100 codex\n200 1 zsh\n102 200 codex\n"
                } else if args.contains("list-panes") {
                    output = "%1\(sep)100\(sep)\(root.path)\n%2\(sep)200\(sep)\(root.path)\n"
                } else if args.first == "display-message" {
                    output = args.contains("%2") ? paneRow2 : paneRow1
                } else if args.first == "if-shell" {
                    output = terminal
                } else {
                    throw AgentModelError("Unexpected command")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                .init(exitCode: 0, stdout: validJSON, stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            let codexSettings = try JSONEncoder().encode(CodexSettings(commandPath: bin.path, exportTelemetry: false))
            #expect(await coordinator.setPluginSettings(id: "codex", codexSettings) == nil)
            await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: codexSettings, marketplaceSource: root))
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([
                .init(paneId: "%1", agentSession: .init(paneId: "%1", pluginID: "codex"), workspaceIdentity: identity1),
                .init(paneId: "%2", agentSession: .init(paneId: "%2", pluginID: "codex"), workspaceIdentity: identity2),
            ])

            let warmSnap = try await coordinator.handleAgentModels(.init(workspacePane: identity1), paneID: "%1")
            #expect(warmSnap.models.map(\.id) == ["model-a"])

            await #expect(throws: AgentModelError.self) {
                _ = try await coordinator.handleAgentModels(
                    .init(workspacePane: identity2),
                    paneID: "%2",
                    nonBlockingColdCatalog: true
                )
            }
            #expect(coordinator.agentModelCatalogs["%2"] == nil)

            await registry.disable("codex")
        }

        // 3. Antigravity prerequisite failure (missing custom Gemini API key) rejects on a second pane
        //    with `nonBlockingColdCatalog: true` even when warm shared cache already exists.
        let agyBin = root.appendingPathComponent("agy")
        try Data("#!/bin/sh\n".utf8).write(to: agyBin)
        let agyIdentity3 = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let agyIdentity4 = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let agyPaneRow3 = ["%3", "work", "0", "2", "agy", root.path, "80", "5", "1", "", "", "dev", "1", "", "", "", "@1", agyIdentity3.serverID, agyIdentity3.sessionID.uuidString, agyIdentity3.windowID.uuidString, agyIdentity3.paneID.uuidString, "$1", "0"].joined(separator: sep)
        let agyPaneRow4 = ["%4", "work", "0", "3", "agy", root.path, "80", "5", "1", "", "", "dev", "1", "", "", "", "@1", agyIdentity4.serverID, agyIdentity4.sessionID.uuidString, agyIdentity4.windowID.uuidString, agyIdentity4.paneID.uuidString, "$1", "0"].joined(separator: sep)
        let agyTerminal = ["80", "5", "2", "1", "1", "1", "0", "agy"].joined(separator: sep) + "\n\n? for shortcuts  auto · Gemini 4 Neon · low\n\n"
        let agyModelsOutput = Data("gemini-4-neon-low\tGemini 4 Neon (Low)\n".utf8)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[LoginShellPath.self] = .testValue
            $0[AgentCLIClient.self].inspect = { _, _ in .available(path: agyBin.path, version: "1.6.4") }
            $0[AgentSessionIdentityClient.self].runtimeID = { pid in "rt-\(pid)" }
            $0[WorkspaceAgentProcessClient.self].modelContext = { pid, _, _, _ in
                AgentModelContext(
                    invocation: .init(
                        executable: agyBin.path,
                        arguments: [],
                        providerID: pid == "401" ? AntigravitySettings.legacyGeminiProviderID : nil,
                        version: "1.6.4",
                        processVersion: "1.6.4"
                    ),
                    environment: [:],
                    directory: root.path,
                    discoveryExecutable: agyBin.path,
                    discoveryVersion: "1.6.4"
                )
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "300 1 zsh\n301 300 agy\n400 1 zsh\n401 400 agy\n"
                } else if args.contains("list-panes") {
                    output = "%3\(sep)300\(sep)\(root.path)\n%4\(sep)400\(sep)\(root.path)\n"
                } else if args.first == "display-message" {
                    output = args.contains("%4") ? agyPaneRow4 : agyPaneRow3
                } else if args.first == "if-shell" {
                    output = agyTerminal
                } else {
                    throw AgentModelError("Unexpected command \(args)")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                .init(exitCode: 0, stdout: agyModelsOutput, stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            let agyCore = AntigravityPluginCore(sidecar: MinimalAntigravitySidecar())
            registry.installCoreForTesting("antigravity", core: agyCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([
                .init(paneId: "%3", agentSession: .init(paneId: "%3", pluginID: "antigravity"), workspaceIdentity: agyIdentity3),
                .init(paneId: "%4", agentSession: .init(paneId: "%4", pluginID: "antigravity"), workspaceIdentity: agyIdentity4),
            ])

            let warmAgy = try await coordinator.handleAgentModels(.init(workspacePane: agyIdentity3), paneID: "%3")
            #expect(!warmAgy.models.isEmpty)

            // Pane %4 uses custom Gemini API provider without GEMINI_API_KEY -> prerequisite fails BEFORE warm cache lookup.
            await #expect(throws: AgentModelError.self) {
                _ = try await coordinator.handleAgentModels(
                    .init(workspacePane: agyIdentity4),
                    paneID: "%4",
                    nonBlockingColdCatalog: true
                )
            }
            #expect(coordinator.agentModelCatalogs["%4"] == nil)
        }
    }

    @Test("Live Antigravity pane reads models via loopback LS when agy models CLI times out, populates cache, and scopes inline --settings")
    func antigravityLivePaneUsesLoopbackLSAndScopesInlineSettings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-live-ls-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let agyBin = root.appendingPathComponent("agy")
        try Data("#!/bin/sh\n".utf8).write(to: agyBin)

        // 1. Scope key shares UI-only `--settings` with plain `agy`, isolates `modelProvider`,
        //    and marks non-JSON `--settings` file paths as non-disk-eligible.
        let bareKey = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: .init(
                invocation: .init(executable: agyBin.path, arguments: ["--no-server"], version: "1.6.6"),
                environment: [:],
                directory: root.path,
                discoveryExecutable: agyBin.path,
                discoveryVersion: "1.6.6"
            ),
            pluginSettingsData: Data()
        )
        let uiSettingsKey = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: .init(
                invocation: .init(
                    executable: agyBin.path,
                    arguments: ["--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#, "--no-server"],
                    version: "1.6.6"
                ),
                environment: [:],
                directory: root.path,
                discoveryExecutable: agyBin.path,
                discoveryVersion: "1.6.6"
            ),
            pluginSettingsData: Data()
        )
        let geminiSettingsKey = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: .init(
                invocation: .init(
                    executable: agyBin.path,
                    arguments: ["--settings", #"{"modelProvider":"gemini"}"#, "--no-server"],
                    version: "1.6.6"
                ),
                environment: [:],
                directory: root.path,
                discoveryExecutable: agyBin.path,
                discoveryVersion: "1.6.6"
            ),
            pluginSettingsData: Data()
        )
        let fileSettingsKey = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: .init(
                invocation: .init(
                    executable: agyBin.path,
                    arguments: ["--settings", "/tmp/custom-agy-settings.json"],
                    version: "1.6.6"
                ),
                environment: [:],
                directory: root.path,
                discoveryExecutable: agyBin.path,
                discoveryVersion: "1.6.6"
            ),
            pluginSettingsData: Data()
        )
        // R02: Repeated `--settings` obeys last-wins semantics; a trailing UI-only
        // `--settings` overrides an earlier `modelProvider:"gemini"` back to native default.
        let geminiThenUIKey = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: .init(
                invocation: .init(
                    executable: agyBin.path,
                    arguments: ["--settings", #"{"modelProvider":"gemini"}"#, "--settings", #"{"agentViewOnStart":false}"#],
                    version: "1.6.6"
                ),
                environment: [:],
                directory: root.path,
                discoveryExecutable: agyBin.path,
                discoveryVersion: "1.6.6"
            ),
            pluginSettingsData: Data()
        )
        let uiThenGeminiKey = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: .init(
                invocation: .init(
                    executable: agyBin.path,
                    arguments: ["--settings", #"{"agentViewOnStart":false}"#, "--settings", #"{"modelProvider":"gemini"}"#],
                    version: "1.6.6"
                ),
                environment: [:],
                directory: root.path,
                discoveryExecutable: agyBin.path,
                discoveryVersion: "1.6.6"
            ),
            pluginSettingsData: Data()
        )
        let fileThenUIKey = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: .init(
                invocation: .init(
                    executable: agyBin.path,
                    arguments: ["--settings", "/tmp/custom-agy-settings.json", "--settings", #"{"agentViewOnStart":false}"#],
                    version: "1.6.6"
                ),
                environment: [:],
                directory: root.path,
                discoveryExecutable: agyBin.path,
                discoveryVersion: "1.6.6"
            ),
            pluginSettingsData: Data()
        )
        #expect(bareKey.digest == uiSettingsKey.digest)
        #expect(bareKey.diskEligible)
        #expect(geminiSettingsKey.digest != bareKey.digest)
        #expect(!fileSettingsKey.diskEligible)
        #expect(geminiThenUIKey.digest == bareKey.digest)
        #expect(geminiThenUIKey.digest != geminiSettingsKey.digest)
        #expect(uiThenGeminiKey.digest == geminiSettingsKey.digest)
        #expect(fileThenUIKey.diskEligible)
        #expect(fileThenUIKey.digest == bareKey.digest)

        // R02: Unreplayable / file-backed `--settings` (such as relative `./agy.json` across
        // different directories or unknown inline JSON keys) must never share RAM cache across
        // distinct processes, while preserving same-process RAM reuse (`runtimeID`) and
        // disabling cross-call reuse when `liveSession == nil`.
        let relFilePaneA = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: .init(
                invocation: .init(executable: agyBin.path, arguments: ["--settings", "./agy.json"], version: "1.6.6"),
                environment: [:],
                directory: root.appendingPathComponent("proj-a").path,
                discoveryExecutable: agyBin.path,
                discoveryVersion: "1.6.6",
                liveSession: .init(paneID: "%87", processID: "75890", runtimeID: "rt-75890", conversationID: nil)
            ),
            pluginSettingsData: Data()
        )
        let relFilePaneARepeat = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: .init(
                invocation: .init(executable: agyBin.path, arguments: ["--settings", "./agy.json"], version: "1.6.6"),
                environment: [:],
                directory: root.appendingPathComponent("proj-a").path,
                discoveryExecutable: agyBin.path,
                discoveryVersion: "1.6.6",
                liveSession: .init(paneID: "%87", processID: "75890", runtimeID: "rt-75890", conversationID: nil)
            ),
            pluginSettingsData: Data()
        )
        let relFilePaneB = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: .init(
                invocation: .init(executable: agyBin.path, arguments: ["--settings", "./agy.json"], version: "1.6.6"),
                environment: [:],
                directory: root.appendingPathComponent("proj-b").path,
                discoveryExecutable: agyBin.path,
                discoveryVersion: "1.6.6",
                liveSession: .init(paneID: "%88", processID: "75901", runtimeID: "rt-75901", conversationID: nil)
            ),
            pluginSettingsData: Data()
        )
        let relFileCold1 = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: .init(
                invocation: .init(executable: agyBin.path, arguments: ["--settings", "./agy.json"], version: "1.6.6"),
                environment: [:],
                directory: root.path,
                discoveryExecutable: agyBin.path,
                discoveryVersion: "1.6.6"
            ),
            pluginSettingsData: Data()
        )
        let relFileCold2 = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: .init(
                invocation: .init(executable: agyBin.path, arguments: ["--settings", "./agy.json"], version: "1.6.6"),
                environment: [:],
                directory: root.path,
                discoveryExecutable: agyBin.path,
                discoveryVersion: "1.6.6"
            ),
            pluginSettingsData: Data()
        )
        let unknownKeyPaneA = AgentModelCatalogScopeKey.make(
            pluginID: "antigravity",
            context: .init(
                invocation: .init(executable: agyBin.path, arguments: ["--settings", #"{"apiEndpoint":"https://proxy.example"}"#], version: "1.6.6"),
                environment: [:],
                directory: root.path,
                discoveryExecutable: agyBin.path,
                discoveryVersion: "1.6.6",
                liveSession: .init(paneID: "%87", processID: "75890", runtimeID: "rt-75890", conversationID: nil)
            ),
            pluginSettingsData: Data()
        )
        #expect(!relFilePaneA.diskEligible)
        #expect(!relFilePaneB.diskEligible)
        #expect(relFilePaneA.digest == relFilePaneARepeat.digest)
        #expect(relFilePaneA.digest != relFilePaneB.digest)
        #expect(relFileCold1.digest != relFileCold2.digest)
        #expect(!unknownKeyPaneA.diskEligible)
        #expect(unknownKeyPaneA.digest != bareKey.digest)

        let isolationCache = AgentModelCatalogCache()
        let isolatedModelsA = try await isolationCache.resolve(key: relFilePaneA, forceRefresh: false, diskURL: nil, flightLane: "rt-75890") {
            [.init(id: "model-a", name: "Model A", efforts: [], defaultEffort: nil)]
        }
        let isolatedModelsB = try await isolationCache.resolve(key: relFilePaneB, forceRefresh: false, diskURL: nil, flightLane: "rt-75901") {
            [.init(id: "model-b", name: "Model B", efforts: [], defaultEffort: nil)]
        }
        let isolatedModelsAReuse = try await isolationCache.resolve(key: relFilePaneARepeat, forceRefresh: false, diskURL: nil, flightLane: "rt-75890") {
            Issue.record("Expected same-process unreplayable --settings read to hit RAM cache")
            return []
        }
        #expect(isolatedModelsA.models.map(\.id) == ["model-a"])
        #expect(isolatedModelsB.models.map(\.id) == ["model-b"])
        #expect(isolatedModelsAReuse.models.map(\.id) == ["model-a"])

        // 2. End-to-end AppCoordinator.handleAgentModels modeling `ctrlx` room `ux dev` (%87):
        //    cold `agy models` times out, live LS returns the catalog in ms, footer selection
        //    `auto · Gemini Neon · xhigh` parses, and a second same-scope pane hits RAM cache.
        let sep = String(PaneInfo.fieldSeparator)
        let id1 = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let id2 = WorkspacePaneIdentity(serverID: "1:1", sessionID: id1.sessionID, windowID: UUID(), paneID: UUID())
        let conv1 = UUID().uuidString.lowercased()
        let conv2 = UUID().uuidString.lowercased()
        let paneRow1 = ["%87", "ctrlx", "15", "0", "agy", root.path, "227", "66", "1", "", "", "ux dev", "1", "", "", "", "@15", id1.serverID, id1.sessionID.uuidString, id1.windowID.uuidString, id1.paneID.uuidString, "$1", "0"].joined(separator: sep)
        let paneRow2 = ["%88", "ctrlx", "16", "0", "agy", root.path, "227", "66", "1", "", "", "ux review", "1", "", "", "", "@16", id2.serverID, id2.sessionID.uuidString, id2.windowID.uuidString, id2.paneID.uuidString, "$1", "0"].joined(separator: sep)
        let uxTerminal = ["227", "66", "2", "1", "1", "1", "0", "agy"].joined(separator: sep) + "\n\n? for shortcuts                                         auto · Gemini Neon · xhigh\n\n"
        let liveEndpoint = try #require(AntigravityLSEndpoint(address: "127.0.0.1:62498", csrfToken: "test-csrf"))
        let liveJSON = Data(#"""
        {
          "response": {
            "models": {
              "gemini-4-neon-high": {"displayName": "Gemini Neon (High)", "maxTokens": 1048576},
              "gemini-4-neon-xhigh": {"displayName": "Gemini Neon (XHigh)", "maxTokens": 1048576},
              "gemini-4-neon-low": {"displayName": "Gemini Neon (Low)", "maxTokens": 1048576}
            },
            "agentModelSorts": [
              {"groups": [{"modelIds": ["gemini-4-neon-high", "gemini-4-neon-xhigh", "gemini-4-neon-low"]}]}
            ]
          }
        }
        """#.utf8)
        let lsCalls = LockIsolated(0)
        let cliCalls = LockIsolated(0)
        let seenPIDs = LockIsolated<[String]>([])

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[LoginShellPath.self] = .testValue
            $0[AgentCLIClient.self].inspect = { _, _ in .available(path: agyBin.path, version: "1.6.6") }
            $0[AgentSessionIdentityClient.self].runtimeID = { pid in "rt-\(pid)" }
            $0[AntigravityProcessSessionClient.self].sessionID = { pid, _ in pid == "75890" ? conv1 : conv2 }
            $0[AntigravityLSEndpointDiscoveryClient.self].discoverProcess = { pid, _, _ in
                seenPIDs.withValue { $0.append(pid) }
                return .found(liveEndpoint)
            }
            $0[AntigravityLSEndpointDiscoveryClient.self].isProcessAlive = { _, _ in true }
            $0[AntigravityLSModelClient.self].availableModels = { _, _ in
                lsCalls.withValue { $0 += 1 }
                return liveJSON
            }
            $0[WorkspaceAgentProcessClient.self].modelContext = { _, _, _, _ in
                AgentModelContext(
                    invocation: .init(
                        executable: agyBin.path,
                        arguments: ["--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#, "--no-server"],
                        version: "1.6.6",
                        processVersion: "1.6.4"
                    ),
                    environment: [:],
                    directory: root.path,
                    discoveryExecutable: agyBin.path,
                    discoveryVersion: "1.6.6"
                )
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "75868 1 zsh\n75890 75868 agy\n75900 1 zsh\n75901 75900 agy\n"
                } else if args.contains("list-panes") {
                    output = "%87\(sep)75868\(sep)\(root.path)\n%88\(sep)75900\(sep)\(root.path)\n"
                } else if args.first == "display-message" {
                    output = args.contains("%88") ? paneRow2 : paneRow1
                } else if args.first == "if-shell" {
                    output = uxTerminal
                } else {
                    throw AgentModelError("Unexpected command \(args)")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                cliCalls.withValue { $0 += 1 }
                return .init(exitCode: 1, stdout: Data(), stderr: Data("Error: timed out waiting for available models\n".utf8))
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            let agyCore = AntigravityPluginCore(sidecar: MinimalAntigravitySidecar())
            registry.installCoreForTesting("antigravity", core: agyCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([
                .init(paneId: "%87", agentSession: .init(paneId: "%87", pluginID: "antigravity"), claudeSessionID: conv1, workspaceIdentity: id1),
                .init(paneId: "%88", agentSession: .init(paneId: "%88", pluginID: "antigravity"), claudeSessionID: conv2, workspaceIdentity: id2),
            ])

            let first = try await coordinator.handleAgentModels(.init(workspacePane: id1), paneID: "%87")
            #expect(first.models.map(\.name) == ["Gemini Neon"])
            #expect(first.models.first?.efforts == ["low", "high", "xhigh"])
            #expect(first.models.first?.contextWindowTokens == 1_048_576)
            #expect(first.selection == .init(model: "gemini-4-neon-low", effort: "xhigh"))
            #expect(first.conversationID == conv1)
            #expect(lsCalls.value == 1)
            #expect(cliCalls.value == 0)
            #expect(seenPIDs.value == ["75890"])

            // Second same-scope Antigravity pane reuses the warm shared RAM catalog with 0 additional LS or CLI calls.
            let second = try await coordinator.handleAgentModels(.init(workspacePane: id2), paneID: "%88")
            #expect(second.models == first.models)
            #expect(second.selection == .init(model: "gemini-4-neon-low", effort: "xhigh"))
            #expect(lsCalls.value == 1)
            #expect(cliCalls.value == 0)

            // Verify the catalog was persisted to disk SWR cache.
            await coordinator.agentModelCatalogCache.flushDiskPersistenceForTesting()
            let diskPath = root.appendingPathComponent("agent-model-catalogs-v1.json")
            #expect(FileManager.default.fileExists(atPath: diskPath.path))
        }
    }

    @Test("R01: Concurrent same-scope Antigravity panes isolate an unready pane's slow CLI fallback from a sibling pane's ready loopback LS")
    func antigravityConcurrentPanesIsolateSlowCLIFromReadyLS() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-r01-concurrent-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let agyBin = root.appendingPathComponent("agy")
        try Data("#!/bin/sh\n".utf8).write(to: agyBin)

        let sep = String(PaneInfo.fieldSeparator)
        let sessionID = UUID()
        let idA = WorkspacePaneIdentity(serverID: "1:1", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let idB = WorkspacePaneIdentity(serverID: "1:1", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let idC = WorkspacePaneIdentity(serverID: "1:1", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let convA = UUID().uuidString.lowercased()
        let convB = UUID().uuidString.lowercased()
        let convC = UUID().uuidString.lowercased()
        let rowA = ["%87", "ctrlx", "15", "0", "agy", root.path, "227", "66", "1", "", "", "booting", "1", "", "", "", "@15", idA.serverID, idA.sessionID.uuidString, idA.windowID.uuidString, idA.paneID.uuidString, "$1", "0"].joined(separator: sep)
        let rowB = ["%88", "ctrlx", "16", "0", "agy", root.path, "227", "66", "1", "", "", "ux dev", "1", "", "", "", "@16", idB.serverID, idB.sessionID.uuidString, idB.windowID.uuidString, idB.paneID.uuidString, "$1", "0"].joined(separator: sep)
        let rowC = ["%89", "ctrlx", "17", "0", "agy", root.path, "227", "66", "1", "", "", "ux review", "1", "", "", "", "@17", idC.serverID, idC.sessionID.uuidString, idC.windowID.uuidString, idC.paneID.uuidString, "$1", "0"].joined(separator: sep)
        let terminal = ["227", "66", "2", "1", "1", "1", "0", "agy"].joined(separator: sep) + "\n\n? for shortcuts                                         auto · Gemini Neon · xhigh\n\n"
        let endpointA = try #require(AntigravityLSEndpoint(address: "127.0.0.1:62401", csrfToken: "csrf-a"))
        let endpointB = try #require(AntigravityLSEndpoint(address: "127.0.0.1:62402", csrfToken: "csrf-b"))
        let liveJSON = Data(#"""
        {
          "response": {
            "models": {
              "gemini-4-neon-high": {"displayName": "Gemini Neon (High)", "maxTokens": 1048576},
              "gemini-4-neon-xhigh": {"displayName": "Gemini Neon (XHigh)", "maxTokens": 1048576},
              "gemini-4-neon-low": {"displayName": "Gemini Neon (Low)", "maxTokens": 1048576}
            },
            "agentModelSorts": [
              {"groups": [{"modelIds": ["gemini-4-neon-high", "gemini-4-neon-xhigh", "gemini-4-neon-low"]}]}
            ]
          }
        }
        """#.utf8)

        let cliEntered = LockIsolated(false)
        let releaseCLI = LockIsolated(false)
        let lsCallsByPort = LockIsolated<[String: Int]>([:])
        let cliCalls = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[LoginShellPath.self] = .testValue
            $0[AgentCLIClient.self].inspect = { _, _ in .available(path: agyBin.path, version: "1.6.6") }
            $0[AgentSessionIdentityClient.self].runtimeID = { pid in "rt-\(pid)" }
            $0[AntigravityProcessSessionClient.self].sessionID = { pid, _ in
                switch pid {
                case "75890": convA
                case "75901": convB
                default: convC
                }
            }
            $0[AntigravityLSEndpointDiscoveryClient.self].discoverProcess = { pid, _, _ in
                pid == "75890" ? .found(endpointA) : .found(endpointB)
            }
            $0[AntigravityLSEndpointDiscoveryClient.self].isProcessAlive = { _, _ in true }
            $0[AntigravityLSModelClient.self].availableModels = { endpoint, _ in
                lsCallsByPort.withValue { $0[endpoint.address, default: 0] += 1 }
                if endpoint == endpointA {
                    // Pane A's LS is still starting up -> empty catalog forces CLI fallback.
                    return Data(#"{"response":{"models":{},"agentModelSorts":[]}}"#.utf8)
                }
                return liveJSON
            }
            $0[WorkspaceAgentProcessClient.self].modelContext = { _, _, _, _ in
                AgentModelContext(
                    invocation: .init(
                        executable: agyBin.path,
                        arguments: ["--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#, "--no-server"],
                        version: "1.6.6"
                    ),
                    environment: [:],
                    directory: root.path,
                    discoveryExecutable: agyBin.path,
                    discoveryVersion: "1.6.6"
                )
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "75868 1 zsh\n75890 75868 agy\n75900 1 zsh\n75901 75900 agy\n75910 1 zsh\n75911 75910 agy\n"
                } else if args.contains("list-panes") {
                    output = "%87\(sep)75868\(sep)\(root.path)\n%88\(sep)75900\(sep)\(root.path)\n%89\(sep)75910\(sep)\(root.path)\n"
                } else if args.first == "display-message" {
                    if args.contains("%88") {
                        output = rowB
                    } else if args.contains("%89") {
                        output = rowC
                    } else {
                        output = rowA
                    }
                } else if args.first == "if-shell" {
                    output = terminal
                } else {
                    throw AgentModelError("Unexpected command \(args)")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                cliCalls.withValue { $0 += 1 }
                cliEntered.setValue(true)
                let waitDeadline = ContinuousClock.now + .seconds(5)
                while !releaseCLI.value, ContinuousClock.now < waitDeadline {
                    try await Task.sleep(for: .milliseconds(15))
                }
                return .init(exitCode: 1, stdout: Data(), stderr: Data("Error: timed out waiting for available models\n".utf8))
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            let agyCore = AntigravityPluginCore(sidecar: MinimalAntigravitySidecar())
            registry.installCoreForTesting("antigravity", core: agyCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([
                .init(paneId: "%87", agentSession: .init(paneId: "%87", pluginID: "antigravity"), claudeSessionID: convA, workspaceIdentity: idA),
                .init(paneId: "%88", agentSession: .init(paneId: "%88", pluginID: "antigravity"), claudeSessionID: convB, workspaceIdentity: idB),
                .init(paneId: "%89", agentSession: .init(paneId: "%89", pluginID: "antigravity"), claudeSessionID: convC, workspaceIdentity: idC),
            ])

            // 1. Start Pane A (%87) and wait until it is blocked inside the slow `agy models` CLI fallback.
            let paneATask = Task { @MainActor in
                try await coordinator.handleAgentModels(.init(workspacePane: idA), paneID: "%87")
            }
            defer {
                releaseCLI.setValue(true)
                paneATask.cancel()
            }
            for _ in 0..<100 where !cliEntered.value {
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(cliEntered.value)

            // 2. While Pane A is still blocked in CLI fallback, Pane B (%88) reads models independently
            //    from its own ready loopback LS and populates the shared cache.
            let snapB = try await coordinator.handleAgentModels(.init(workspacePane: idB), paneID: "%88")
            #expect(snapB.models.map(\.name) == ["Gemini Neon"])
            #expect(snapB.selection == .init(model: "gemini-4-neon-low", effort: "xhigh"))
            #expect(lsCallsByPort.value[endpointB.address] == 1)

            // 3. Pane C (%89) reuses the warm shared cache populated by Pane B with zero new LS/CLI calls.
            let snapC = try await coordinator.handleAgentModels(.init(workspacePane: idC), paneID: "%89")
            #expect(snapC.models == snapB.models)
            #expect(lsCallsByPort.value[endpointB.address] == 1)
            #expect(cliCalls.value == 1)

            // 4. Release Pane A's slow failing CLI -> A receives its timeout error without evicting B's warm cache,
            //    and a subsequent read on Pane A immediately succeeds from the shared cache.
            releaseCLI.setValue(true)
            await #expect(throws: AgentModelError.self) {
                _ = try await paneATask.value
            }
            let snapARecovered = try await coordinator.handleAgentModels(.init(workspacePane: idA), paneID: "%87")
            #expect(snapARecovered.models == snapB.models)
            #expect(cliCalls.value == 1)
        }
    }

    @Test("R01: Forced refresh on one Antigravity lane does not cancel another lane's in-flight warm-up or fail its waiters while preserving same-lane superseding")
    func antigravityForcedRefreshDoesNotCancelOtherPaneWarmup() async throws {
        let cache = AgentModelCatalogCache()
        let key = AgentModelCatalogScopeKey(pluginID: "antigravity", digest: "agy-shared-scope", diskEligible: true)

        let paneAEntered = LockIsolated(false)
        let releasePaneA = LockIsolated(false)
        let paneACancelled = LockIsolated(false)

        // 1. Pane A starts a cold background warm-up (e.g. Fork Checking source) and a foreground
        //    reader on Pane A joins that same in-flight task.
        let warm = cache.resolveCachedOrWarm(key: key, diskURL: nil, flightLane: "rt-A") {
            paneAEntered.setValue(true)
            let deadline = ContinuousClock.now + .seconds(5)
            do {
                while !releasePaneA.value, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(15))
                }
            } catch is CancellationError {
                paneACancelled.setValue(true)
                throw CancellationError()
            }
            return [.init(id: "model-a-older", name: "Model A Older", efforts: [], defaultEffort: nil)]
        }
        guard case .warming = warm else {
            Issue.record("Expected cold resolveCachedOrWarm to start warming")
            return
        }
        let paneAWaiterStarted = LockIsolated(false)
        let paneAWaiter = Task { @MainActor in
            paneAWaiterStarted.setValue(true)
            return try await cache.resolve(key: key, forceRefresh: false, diskURL: nil, flightLane: "rt-A") {
                Issue.record("Foreground reader on Pane A should coalesce onto Pane A's in-flight warm-up")
                return []
            }
        }
        defer {
            releasePaneA.setValue(true)
            paneAWaiter.cancel()
        }
        for _ in 0..<100 where !paneAEntered.value || !paneAWaiterStarted.value {
            try await Task.sleep(for: .milliseconds(15))
        }
        // Yield once on MainActor so `paneAWaiter` enters `withCheckedThrowingContinuation`
        // and registers on Pane A's in-flight task before Pane B triggers `forceRefresh`.
        await Task.yield()
        #expect(paneAEntered.value)
        #expect(paneAWaiterStarted.value)

        // 2. Same-scope Pane B performs a forced refresh on its own lane ("rt-B").
        //    It must succeed and publish fresh models without cancelling Pane A's warm-up.
        let paneBResult = try await cache.resolve(key: key, forceRefresh: true, diskURL: nil, flightLane: "rt-B") {
            [.init(id: "model-b-fresh", name: "Model B Fresh", efforts: [], defaultEffort: nil)]
        }
        #expect(paneBResult.models.map(\.id) == ["model-b-fresh"])
        #expect(!paneACancelled.value)

        // 3. Releasing Pane A's older flight finishes cleanly (no CancellationError) and returns
        //    Pane B's fresher published catalog without overwriting the shared cache.
        releasePaneA.setValue(true)
        let paneAResult = try await paneAWaiter.value
        #expect(!paneACancelled.value)
        #expect(paneAResult.models.map(\.id) == ["model-b-fresh"])
        #expect(cache.currentEntry(forDigest: key.digest, flightLane: "rt-A")?.models.map(\.id) == ["model-b-fresh"])

        // 4. Preserved path: a forced refresh on the SAME lane ("rt-C") still cancels that lane's
        //    older background warm-up.
        let sameLaneKey = AgentModelCatalogScopeKey(pluginID: "antigravity", digest: "agy-same-lane-scope", diskEligible: true)
        let sameLaneEntered = LockIsolated(false)
        let sameLaneCancelled = LockIsolated(false)
        let releaseSameLane = LockIsolated(false)
        defer { releaseSameLane.setValue(true) }

        _ = cache.resolveCachedOrWarm(key: sameLaneKey, diskURL: nil, flightLane: "rt-C") {
            sameLaneEntered.setValue(true)
            let deadline = ContinuousClock.now + .seconds(5)
            do {
                while !releaseSameLane.value, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(15))
                }
            } catch is CancellationError {
                sameLaneCancelled.setValue(true)
                throw CancellationError()
            }
            return [.init(id: "stale", name: "Stale", efforts: [], defaultEffort: nil)]
        }
        for _ in 0..<100 where !sameLaneEntered.value {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(sameLaneEntered.value)

        let sameLaneForced = try await cache.resolve(key: sameLaneKey, forceRefresh: true, diskURL: nil, flightLane: "rt-C") {
            [.init(id: "fresh", name: "Fresh", efforts: [], defaultEffort: nil)]
        }
        #expect(sameLaneForced.models.map(\.id) == ["fresh"])
        for _ in 0..<50 where !sameLaneCancelled.value {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(sameLaneCancelled.value)
    }
}

private actor KeySendingTestModelPlugin: AgentModelProviding {
    nonisolated let modelDiscoveryCommand: String? = "codex"
    nonisolated let modelComposer = CodexPluginCore().modelComposer
    nonisolated let supportsLaunchModelSelection = false

    func initialize(_: PluginEnv, host _: any PluginHost) {}
    func handleIngress(_: IngressFrame) -> PluginEvent? { nil }
    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) {}
    func refreshProjects() {}
    func commandForLaunch(projectPath _: String) -> LaunchCommand? { nil }
    func install(configRoot _: String?) -> InstallResult { .alreadyInstalled }
    func uninstall(configRoot _: String?) {}
    func installStatus(configRoot _: String?) -> PluginInstallStatus { .installed(version: "test") }
    func applySettings(_: Data) -> SettingsResult { .applied }
    func shutdown() {}
    nonisolated func modelRuntimeIssue(_: AgentModelContext) -> String? { nil }
    func modelOptions(_: AgentModelContext) async throws -> [AgentModelOption] {
        [
            .init(id: "model-a", name: "Model A", efforts: ["low"], defaultEffort: "low"),
            .init(id: "model-b", name: "Model B", efforts: ["high"], defaultEffort: "high"),
        ]
    }
    nonisolated func modelSelection(lines _: [String], models _: [AgentModelOption]) -> AgentModelSelection? {
        .init(model: "model-a", effort: "low")
    }
    nonisolated func modelSwitchIssue(lines _: [String], models _: [AgentModelOption]) -> String? { nil }
    nonisolated func isModelPicker(lines _: [String], models _: [AgentModelOption]) -> Bool { false }
    func selectModel(_ selection: AgentModelSelection, models _: [AgentModelOption], terminal: AgentModelTerminal) async throws -> AgentModelSelection {
        try await terminal.send([.down, .enter])
        return selection
    }
    nonisolated func applyingLaunchModel(_: AgentModelSelection, to command: LaunchCommand) throws -> LaunchCommand { command }
    func readNativeModels(_: AgentSessionControlContext, forceRefresh _: Bool) async throws -> AgentNativeModelState? { nil }
    func selectModelNative(
        _: AgentModelSelection,
        expectedSelection _: AgentModelSelection?,
        context _: AgentSessionControlContext,
        beforeWrite _: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<AgentModelSelection> {
        .notSent(reason: "fallback", fallbackEligible: true)
    }
}

private actor MinimalAntigravitySidecar: PluginCore {
    func initialize(_: PluginEnv, host _: any PluginHost) {}
    func handleIngress(_: IngressFrame) -> PluginEvent? { nil }
    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) {}
    func refreshProjects() {}
    func commandForLaunch(projectPath _: String) -> LaunchCommand? { nil }
    func install(configRoot _: String?) -> InstallResult { .alreadyInstalled }
    func uninstall(configRoot _: String?) {}
    func installStatus(configRoot _: String?) -> PluginInstallStatus { .installed(version: "0.2.17") }
    func applySettings(_: Data) -> SettingsResult { .applied }
    func shutdown() {}
}
