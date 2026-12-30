import ArgumentParser
@testable import CtrlxVaultCore
import CtrlxVaultProtocol
import Foundation
import Security
import Testing
@testable import CtrlxCLI

@Suite(.serialized)
struct AccountVaultCommandTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test
    func accountVaultAndAgentRunParseCleanlyWithPassthroughAndLeadingGlobalOptions() throws {
        let add = try #require(CtrlxCLI.parseNormalized(["account", "add", "codex", "work", "--json"]) as? AccountAddCommand)
        #expect(add.pluginID == "codex")
        #expect(add.alias == "work")
        #expect(add.options.json)

        let ls = try #require(CtrlxCLI.parseNormalized(["--json", "account", "ls", "--plugin", "codex", "--refresh"]) as? AccountListCommand)
        #expect(ls.plugin == "codex")
        #expect(ls.refresh)
        #expect(ls.options.json)

        let use = try #require(CtrlxCLI.parseNormalized(["account", "use", "claude-code", "k1", "--here"]) as? AccountUseCommand)
        #expect(use.pluginID == "claude-code")
        #expect(use.target == "k1")
        #expect(use.here)

        let rm = try #require(CtrlxCLI.parseNormalized(["account", "rm", "codex", "work", "--purge-dir"]) as? AccountRemoveCommand)
        #expect(rm.purgeDir)

        #expect(try CtrlxCLI.parseNormalized(["vault", "status", "--json"]) is VaultStatusCommand)
        let vaultSet = try #require(CtrlxCLI.parseNormalized([
            "vault", "set", "--plugin", "codex", "--provider", "openrouter",
            "--url", "https://openrouter.ai/api/v1", "--auth", "bearer",
        ]) as? VaultSetCommand)
        #expect(vaultSet.plugin == "codex")
        #expect(vaultSet.provider == "openrouter")
        #expect(vaultSet.auth == "bearer")

        #expect(try CtrlxCLI.parseNormalized(["vault", "ls", "--plugin", "claude-code", "--json"]) is VaultListCommand)
        #expect(try CtrlxCLI.parseNormalized(["vault", "rm", "--plugin", "codex", "--provider", "openrouter"]) is VaultRemoveCommand)
        #expect(try CtrlxCLI.parseNormalized(["vault", "migrate", "--plugin", "codex"]) is VaultMigrateCommand)

        // Ensure `-- --json` after passthrough is passed through to the child and NOT treated as CtrlX `--json`.
        let rawRunArgs = ["agent", "run", "codex", "-a", "work", "--", "--model", "gpt-5.4", "--json"]
        let normalizedRun = CtrlxCLI.normalizeLeadingGlobalOptions(rawRunArgs)
        #expect(!CtrlxCLI.argumentsBeforePassthrough(normalizedRun).contains("--json"))
        let runCmd = try #require(CtrlxCLI.parseNormalized(rawRunArgs) as? AgentRunCommand)
        #expect(runCmd.pluginID == "codex")
        #expect(runCmd.account == "work")
        #expect(runCmd.passthrough.contains("--json"))
        #expect(!runCmd.options.json)
    }

    @Test
    func offlineLocalCommandsRejectRemoteHostFlag() async throws {
        let cases: [[String]] = [
            ["--host", "remote-pair", "account", "ls"],
            ["account", "add", "codex", "work", "--host", "remote-pair"],
            ["account", "use", "codex", "c1", "--host", "remote-pair"],
            ["account", "rm", "codex", "c1", "--host", "remote-pair"],
            ["--host", "remote-pair", "vault", "status"],
            ["vault", "ls", "--host", "remote-pair"],
            ["vault", "set", "--plugin", "codex", "--provider", "or", "--url", "https://openrouter.ai/api/v1", "--auth", "bearer", "--host", "remote-pair"],
            ["vault", "rm", "--plugin", "codex", "--provider", "or", "--host", "remote-pair"],
            ["vault", "migrate", "--host", "remote-pair"],
            ["--host", "remote-pair", "agent", "run", "codex"],
        ]
        for args in cases {
            let parsed = try CtrlxCLI.parseNormalized(args)
            var asyncCmd = try #require(parsed as? AsyncParsableCommand)
            await #expect(throws: ValidationError.self, "Expected --host rejection for \(args.joined(separator: " "))") {
                try await asyncCmd.run()
            }
        }
    }

    @Test
    func agentRunRejectsConflictingAccountAndProviderAndUnsupportedPlugins() async throws {
        let conflict = try #require(CtrlxCLI.parseNormalized(["agent", "run", "codex", "-a", "work", "--provider", "openrouter"]) as? AgentRunCommand)
        await #expect(throws: ValidationError.self) {
            try await conflict.run()
        }

        let unsupported = try #require(CtrlxCLI.parseNormalized(["agent", "run", "traex"]) as? AgentRunCommand)
        await #expect(throws: ValidationError.self) {
            try await unsupported.run()
        }

        let reservedVault = try #require(CtrlxCLI.parseNormalized([
            "vault", "set", "--plugin", "codex", "--provider", "openai:c1",
            "--url", "https://openrouter.ai/api/v1", "--auth", "bearer",
        ]) as? VaultSetCommand)
        await #expect(throws: ValidationError.self) {
            try await reservedVault.run()
        }

        // R19: Codex rejects non-bearer auth flags in `vault set`.
        let badCodexAuth = try #require(CtrlxCLI.parseNormalized([
            "vault", "set", "--plugin", "codex", "--provider", "openrouter",
            "--url", "https://openrouter.ai/api/v1", "--auth", "api-key",
        ]) as? VaultSetCommand)
        await #expect(throws: ValidationError.self) {
            try await badCodexAuth.run()
        }
    }

    @Test
    func probeAccountIdentityUsesAppServerForKeyringCodexWithoutAuthJSON() throws {
        // R14: Mock codex CLI with NO auth.json responds to `app-server --stdio`
        // with signed-in email (keyring mode) or signed-out null account.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cx-cli-r14-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mockCodex = dir.appendingPathComponent("mock-codex")
        let script = #"""
        #!/usr/bin/env python3
        import json, os, sys
        if len(sys.argv) >= 2 and sys.argv[1] == "app-server":
            for raw in sys.stdin:
                msg = json.loads(raw)
                mid = msg.get("id")
                method = msg.get("method")
                if method == "initialize":
                    print(json.dumps({"id": mid, "result": {}}), flush=True)
                elif method == "account/read":
                    if os.environ.get("CODEX_HOME", "").endswith("signed-out"):
                        print(json.dumps({"id": mid, "result": {"account": None}}), flush=True)
                    else:
                        print(json.dumps({"id": mid, "result": {"account": {"type": "chatgpt", "email": "keyring@example.test"}}}), flush=True)
                elif method == "account/rateLimits/read":
                    print(json.dumps({"id": mid, "result": {"accountId": "ws-kr", "rateLimits": {"primary": {"usedPercent": 20, "windowDurationMins": 10080}}, "rateLimitResetCredits": {"availableCount": 2}}}), flush=True)
        """#
        try Data(script.utf8).write(to: mockCodex)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCodex.path)

        let signedInRoot = dir.appendingPathComponent("signed-in", isDirectory: true)
        let signedOutRoot = dir.appendingPathComponent("signed-out", isDirectory: true)
        try FileManager.default.createDirectory(at: signedInRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: signedOutRoot, withIntermediateDirectories: true)

        let probed = probeAccountIdentity(
            plugin: .codex,
            command: mockCodex.path,
            configRoot: signedInRoot.path,
            isDefault: false,
            includeQuotas: true
        )
        #expect(probed.loggedIn)
        #expect(probed.hint == "keyring@example.test")
        #expect(probed.identityKey == "openai:ws-kr:keyring@example.test")
        #expect(probed.resetCreditsAvailableCount == 2)
        #expect(probed.quotaSummary?.contains("80% left (7d)") == true)

        let signedOut = probeAccountIdentity(
            plugin: .codex,
            command: mockCodex.path,
            configRoot: signedOutRoot.path,
            isDefault: false,
            includeQuotas: false
        )
        #expect(!signedOut.loggedIn)
        #expect(signedOut.identityKey == nil)
    }

    @Test
    func humanFormatterForAgentInspectDisplaysProviderAndAccountAlias() {
        let formatted = formatHumanResult([
            "pane_id": .string("%5"),
            "plugin_id": .string("codex"),
            "provider_id": .string("openai:c1"),
            "account_alias": .string("Work Pro"),
            "agent_state": .string("working"),
        ], method: "agent.inspect")
        #expect(formatted?.contains("provider: openai:c1") == true)
        #expect(formatted?.contains("account: Work Pro") == true)
    }

    // MARK: - R05c: Offline CLI Launch Precedence Matches Host (Custom API Global Default vs --here vs Explicit)

    @Test(arguments: [ManagedAccountPlugin.codex, ManagedAccountPlugin.claudeCode])
    func agentRunCommandMatchesHostPrecedenceForCustomAPIGlobalDefault(plugin: ManagedAccountPlugin) throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r05c-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
        let a1 = try registry.allocateAccount(pluginID: plugin.pluginID, alias: "Primary")
        try registry.registerAccount(a1)
        let a2 = try registry.allocateAccount(pluginID: plugin.pluginID, alias: "ProjectSub")
        try registry.registerAccount(a2)
        let boundDir = root.appendingPathComponent("bound-project").path
        try registry.bindProject(pluginID: plugin.pluginID, directory: boundDir, identifier: a2.id)

        let pluginSettings: [String: Any] = [
            "default_provider_id": "openrouter",
            "providers": [
                ["id": "openrouter", "name": "OpenRouter", "base_url": "https://openrouter.ai/api/v1"],
            ],
        ]

        // 1. No explicit arg, unbound directory -> global custom API default wins!
        let unbound = try AgentRunCommand.resolveLaunchSelection(
            plugin: plugin,
            explicitAccount: nil,
            explicitProvider: nil,
            workingDirectory: root.appendingPathComponent("other").path,
            pluginSettings: pluginSettings,
            registry: registry
        )
        #expect(unbound == .customProvider("openrouter"))

        // 2. No explicit arg, `--here` bound project -> project binding beats custom API global default!
        let bound = try AgentRunCommand.resolveLaunchSelection(
            plugin: plugin,
            explicitAccount: nil,
            explicitProvider: nil,
            workingDirectory: boundDir,
            pluginSettings: pluginSettings,
            registry: registry
        )
        if case let .subscription(sub) = bound {
            #expect(sub.accountID == a2.id)
            #expect(sub.matchedProjectBinding)
        } else {
            Issue.record("Expected project-bound subscription, got \(bound)")
        }

        // 3. Explicit `-a` beats everything!
        let explicit = try AgentRunCommand.resolveLaunchSelection(
            plugin: plugin,
            explicitAccount: a1.alias,
            explicitProvider: nil,
            workingDirectory: boundDir,
            pluginSettings: pluginSettings,
            registry: registry
        )
        if case let .subscription(sub) = explicit {
            #expect(sub.accountID == a1.id)
        } else {
            Issue.record("Expected explicit subscription, got \(explicit)")
        }
    }

    // MARK: - R23 & R36: Vault Migration Conflict Guard & Concurrent Settings Preservation

    @Test
    func vaultMigrationRejectsStaleOrMismatchedMetadataAndPreservesConcurrentSettingsEdits() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r23-r36-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let settingsURL = root.appendingPathComponent("claude-settings.json")
        let checkpointURL = root.appendingPathComponent(".migrate-pending.json")
        let metadataStore = VaultMetadataStore(ctrlxRootDirectory: root)
        let initialSettings: [String: Any] = [
            "auto_run": true,
            "providers": [
                ["id": "diff-url", "name": "DiffURL", "base_url": "https://a.example/v1", "auth_kind": "api_key"],
                ["id": "diff-auth", "name": "DiffAuth", "base_url": "https://auth.example/v1", "auth_kind": "api_key"],
                ["id": "meta-only", "name": "MetaOnly", "base_url": "https://meta.example/v1", "auth_kind": "api_key"],
                ["id": "independent-set", "name": "IndependentSet", "base_url": "https://shared.example/v1", "auth_kind": "api_key"],
                ["id": "superseded-resume", "name": "SupersededResume", "base_url": "https://superseded.example/v1", "auth_kind": "api_key"],
                ["id": "local-stale", "name": "LocalStale", "base_url": "http://127.0.0.1:11434/v1", "auth_kind": "api_key"],
                ["id": "valid-resume", "name": "ValidResume", "base_url": "https://resume.example/v1", "auth_kind": "auth_token"],
                ["id": "fresh-ok", "name": "FreshOK", "base_url": "https://fresh.example/v1", "auth_kind": "api_key"],
                ["id": "fresh-legacy-rotated", "name": "FreshLegacyRotated", "base_url": "https://rotated.example/v1", "auth_kind": "api_key"],
                ["id": "concurrent-changed", "name": "ConcChanged", "base_url": "https://old-target.example/v1", "auth_kind": "api_key"],
                ["id": "concurrent-same-url-vault", "name": "ConcSameURLVault", "base_url": "https://same-v.example/v1", "auth_kind": "api_key"],
            ],
        ]
        try JSONSerialization.data(withJSONObject: initialSettings, options: [.prettyPrinted, .sortedKeys]).write(to: settingsURL)

        let keychain = VaultKeychainClient.inMemory()
        for (prov, url, auth, rev, secret) in [
            ("diff-url", "https://other.example/v1", VaultAuthHeader.xAPIKey, "rev-diff-url", "vk-1"),
            ("diff-auth", "https://auth.example/v1", VaultAuthHeader.anthropicAuthToken, "rev-diff-auth", "vk-2"),
            ("independent-set", "https://shared.example/v1", VaultAuthHeader.xAPIKey, "rev-ind", "vk-ind"),
            // R23: Checkpoint recorded `rev-old-mig`, but an independent `vault set` overwrote
            // the same endpoint with `rev-new-ind` (secret B)!
            ("superseded-resume", "https://superseded.example/v1", VaultAuthHeader.xAPIKey, "rev-new-ind", "vk-B"),
            ("local-stale", "https://stale.example/v1", VaultAuthHeader.xAPIKey, "rev-local", "vk-local"),
            ("valid-resume", "https://resume.example/v1", VaultAuthHeader.anthropicAuthToken, "rev-valid-resume", "sk-5"),
        ] {
            _ = try await metadataStore.storeSecretAtomically(
                record: .init(pluginID: "claude-code", providerID: prov, allowedBaseUrl: url, authHeader: auth, secret: secret),
                reason: "seed",
                keychain: keychain,
                revision: rev
            )
        }
        // Orphan metadata (no Keychain item) for `meta-only`.
        try metadataStore.upsert(.init(
            pluginID: "claude-code",
            providerID: "meta-only",
            allowedBaseUrl: "https://meta.example/v1",
            authHeader: .xAPIKey,
            revision: "rev-meta-only"
        ))

        // Seed migration checkpoints for `valid-resume` (matching `rev-valid-resume`) AND
        // `superseded-resume` (pointing at stale `rev-old-mig` that was overwritten by `rev-new-ind`).
        let resumeEntry = VaultMigrationEngine.PendingMigrationEntry(
            pluginID: "claude-code",
            providerID: "valid-resume",
            allowedBaseURL: "https://resume.example/v1",
            authHeader: .anthropicAuthToken,
            legacySecretSHA256: VaultMigrationEngine.sha256Hex("sk-5"),
            vaultRevision: "rev-valid-resume"
        )
        let supersededEntry = VaultMigrationEngine.PendingMigrationEntry(
            pluginID: "claude-code",
            providerID: "superseded-resume",
            allowedBaseURL: "https://superseded.example/v1",
            authHeader: .xAPIKey,
            legacySecretSHA256: VaultMigrationEngine.sha256Hex("sk-superseded-A"),
            vaultRevision: "rev-old-mig"
        )
        try JSONEncoder().encode([
            resumeEntry.key: resumeEntry,
            supersededEntry.key: supersededEntry,
        ]).write(to: checkpointURL, options: .atomic)

        final class LegacyState: @unchecked Sendable {
            let lock = NSLock()
            var secrets: [String: String] = [
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "diff-url"): "sk-1",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "diff-auth"): "sk-2",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "meta-only"): "sk-3",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "independent-set"): "sk-independent-legacy",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "superseded-resume"): "sk-superseded-A",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "local-stale"): "sk-4",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "valid-resume"): "sk-5",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "fresh-ok"): "sk-6",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "fresh-legacy-rotated"): "sk-rot-A",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "concurrent-changed"): "sk-7",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "concurrent-same-url-vault"): "sk-8",
            ]
            var deleted: Set<String> = []
            var removedVaultIDs: Set<String> = []
        }
        let legacy = LegacyState()

        let engine = VaultMigrationEngine(
            settingsURLForPlugin: { _ in settingsURL },
            metadataForProvider: { plugin, prov in metadataStore.metadata(pluginID: plugin, providerID: prov) },
            verifyVaultExists: { plugin, prov, url, auth, expectedRev in
                guard keychain.exists(plugin, prov),
                      let meta = metadataStore.metadata(pluginID: plugin, providerID: prov),
                      (try? VaultLaunchSpec.normalizedBaseURLString(meta.allowedBaseUrl)) == url,
                      meta.authHeader == auth else {
                    return false
                }
                if let expectedRev {
                    return meta.revision == expectedRev
                }
                return true
            },
            storeVaultSecret: { plugin, prov, url, auth, secret in
                let committed = try await metadataStore.storeSecretAtomically(
                    record: .init(pluginID: plugin, providerID: prov, allowedBaseUrl: url, authHeader: auth, secret: secret),
                    reason: "migrate",
                    keychain: keychain
                )
                if prov == "fresh-ok" {
                    // R36: Simulate GUI concurrently adding a new provider and setting default_provider_id during Touch ID wait!
                    let data = try Data(contentsOf: settingsURL)
                    var doc = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    doc["default_provider_id"] = "gui-added"
                    var list = try #require(doc["providers"] as? [[String: Any]])
                    list.append(["id": "gui-added", "name": "GUI Added", "base_url": "https://gui.example/v1", "auth_kind": "api_key"])
                    doc["providers"] = list
                    try JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys]).write(to: settingsURL, options: .atomic)
                } else if prov == "fresh-legacy-rotated" {
                    // R48: Simulate legacy Keychain updated from A -> B during Touch ID wait while URL/auth stayed identical!
                    legacy.lock.withLock {
                        legacy.secrets[VaultLaunchSpec.keychainAccount(pluginID: plugin, providerID: prov)] = "sk-rot-B-uncopied"
                    }
                } else if prov == "concurrent-changed" {
                    // R36: Simulate GUI concurrently changing target's URL from A -> B (still non-Vault)!
                    let data = try Data(contentsOf: settingsURL)
                    var doc = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    var list = try #require(doc["providers"] as? [[String: Any]])
                    if let idx = list.firstIndex(where: { ($0["id"] as? String) == "concurrent-changed" }) {
                        list[idx]["base_url"] = "https://new-target.example/v1"
                    }
                    doc["providers"] = list
                    try JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys]).write(to: settingsURL, options: .atomic)
                } else if prov == "concurrent-same-url-vault" {
                    // R36: Simulate settings concurrently changing URL -> B AND another Vault write
                    // saving a NEWER secret for the EXACT SAME URL A (`rev2 != rev1`)!
                    let data = try Data(contentsOf: settingsURL)
                    var doc = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    var list = try #require(doc["providers"] as? [[String: Any]])
                    if let idx = list.firstIndex(where: { ($0["id"] as? String) == "concurrent-same-url-vault" }) {
                        list[idx]["base_url"] = "https://changed-settings.example/v1"
                    }
                    doc["providers"] = list
                    try JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys]).write(to: settingsURL, options: .atomic)
                    _ = try await metadataStore.storeSecretAtomically(
                        record: .init(pluginID: plugin, providerID: prov, allowedBaseUrl: url, authHeader: auth, secret: "sk-newer-same-url"),
                        reason: "concurrent-same-url-write",
                        keychain: keychain
                    )
                }
                return committed
            },
            removeVaultSecretIfRevision: { plugin, prov, expectedRev in
                do {
                    try await metadataStore.removeSecretAtomically(
                        pluginID: plugin,
                        providerID: prov,
                        reason: "rollback",
                        keychain: keychain,
                        expectedRevision: expectedRev
                    )
                    legacy.lock.withLock { _ = legacy.removedVaultIDs.insert(prov) }
                    return true
                } catch VaultError.revisionMismatch {
                    return false
                }
            },
            readLegacySecret: { account in
                legacy.lock.withLock { legacy.secrets[account] }
            },
            deleteLegacySecret: { account in
                legacy.lock.withLock {
                    legacy.deleted.insert(account)
                    legacy.secrets.removeValue(forKey: account)
                }
                return errSecSuccess
            },
            checkpointFileURL: checkpointURL,
            logProgress: { _ in }
        )

        let outcome = try await engine.migrate(plugins: [.claudeCode], deleteLegacy: true)
        let migratedIDs = Set(outcome.migrated.compactMap { $0.objectValue?["provider_id"]?.stringValue })
        #expect(migratedIDs == ["valid-resume", "fresh-ok", "fresh-legacy-rotated"])

        func skipReason(_ id: String) -> String? {
            outcome.skipped.first(where: { $0.objectValue?["provider_id"]?.stringValue == id })?.objectValue?["reason"]?.stringValue
        }
        #expect(skipReason("diff-url") == "vault_binding_conflict")
        #expect(skipReason("diff-auth") == "vault_binding_conflict")
        #expect(skipReason("meta-only") == "vault_binding_conflict")
        #expect(skipReason("independent-set") == "vault_binding_conflict")
        #expect(skipReason("superseded-resume") == "vault_binding_conflict")
        #expect(skipReason("local-stale") == "loopback_direct")
        #expect(skipReason("concurrent-changed") == "settings_changed_concurrently")
        #expect(skipReason("concurrent-same-url-vault") == "settings_changed_concurrently")

        // R23 & R48: Independent `vault set`, superseded checkpoint `superseded-resume`, AND
        // mid-wait rotated legacy key `fresh-legacy-rotated` MUST ALL preserve their legacy secrets!
        let remaining = legacy.lock.withLock { legacy.secrets }
        #expect(remaining[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "diff-url")] == "sk-1")
        #expect(remaining[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "diff-auth")] == "sk-2")
        #expect(remaining[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "meta-only")] == "sk-3")
        #expect(remaining[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "independent-set")] == "sk-independent-legacy")
        #expect(remaining[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "superseded-resume")] == "sk-superseded-A")
        #expect(remaining[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "local-stale")] == "sk-4")
        #expect(remaining[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "fresh-legacy-rotated")] == "sk-rot-B-uncopied")
        #expect(remaining[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "concurrent-changed")] == "sk-7")
        #expect(remaining[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "concurrent-same-url-vault")] == "sk-8")
        #expect(remaining[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "valid-resume")] == nil)
        #expect(remaining[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "fresh-ok")] == nil)

        let rotatedEntry = outcome.migrated.first(where: { $0.objectValue?["provider_id"]?.stringValue == "fresh-legacy-rotated" })?.objectValue
        #expect(rotatedEntry?["deleted_legacy"]?.boolValue == false)
        #expect(rotatedEntry?["legacy_delete_skipped"]?.stringValue == "legacy_secret_changed")

        // R36: Stale binding rolled back ONLY on `concurrent-changed`; newer same-URL Vault
        // write `sk-newer-same-url` on `concurrent-same-url-vault` was PRESERVED by revision CAS!
        #expect(metadataStore.metadata(pluginID: "claude-code", providerID: "concurrent-changed") == nil)
        #expect(try await keychain.load("claude-code", "concurrent-same-url-vault", "verify").secret == "sk-newer-same-url")
        let removedIDs = legacy.lock.withLock { legacy.removedVaultIDs }
        #expect(removedIDs == ["concurrent-changed"])

        // Concurrent GUI additions & edits survived intact!
        let finalDoc = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
        #expect(finalDoc["default_provider_id"] as? String == "gui-added")
        let finalProviders = try #require(finalDoc["providers"] as? [[String: Any]])
        #expect(finalProviders.contains(where: { ($0["id"] as? String) == "gui-added" }))
        #expect(finalProviders.first(where: { ($0["id"] as? String) == "fresh-ok" })?["storage_mode"] as? String == "vault_data_protection")
        #expect(finalProviders.first(where: { ($0["id"] as? String) == "concurrent-changed" })?["base_url"] as? String == "https://new-target.example/v1")
        #expect(finalProviders.first(where: { ($0["id"] as? String) == "concurrent-changed" })?["storage_mode"] == nil)

        // Confirm `concurrent-changed` (URL B) plans cleanly using legacy Keychain with zero Vault hijacking!
        let planB = try AgentRunCommand.planCustomProviderLaunch(
            plugin: .claudeCode,
            providerID: "concurrent-changed",
            cliExecutable: "claude",
            pluginSettings: finalDoc,
            extraArgs: [],
            metadata: metadataStore.metadata(pluginID: "claude-code", providerID: "concurrent-changed"),
            inheritedEnv: [:],
            jsonErrorFormat: false,
            ensureCleanCodexAPI: { root },
            resolveVaultBinary: { URL(fileURLWithPath: "/fake/CtrlXVault") },
            readLegacySecret: { remaining[$0] }
        )
        #expect(!planB.usesVaultProxy)
        #expect(planB.environment["ANTHROPIC_BASE_URL"] == "https://new-target.example/v1")
        #expect(planB.environment["ANTHROPIC_API_KEY"] == "sk-7")
    }

    // MARK: - R40: File-Mode Codex Probe Verifies auth.json & Live Identity Consistency

    @Test
    func codexFileModeProbeRejectsMismatchedLiveAccountAndAcceptsStableAccount() throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r40-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func makeJWT(email: String) -> String {
            let header = Data(#"{"alg":"none"}"#.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            let payload = Data(#"{"email":"\#(email)"}"#.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            return "\(header).\(payload).sig"
        }

        let authDoc: [String: Any] = [
            "tokens": [
                "account_id": "ws-A",
                "id_token": makeJWT(email: "a@example.test"),
            ],
        ]
        try JSONSerialization.data(withJSONObject: authDoc).write(to: root.appendingPathComponent("auth.json"))

        // 1. Mismatched live app-server returning Account B -> MUST NOT pair A's identityKey with B's hint/quota!
        let mockB = root.appendingPathComponent("codex-b")
        let scriptB = #"""
        #!/usr/bin/env python3
        import json, sys
        for line in sys.stdin:
            msg = json.loads(line)
            mid, method = msg.get("id"), msg.get("method")
            if method == "initialize":
                print(json.dumps({"id": mid, "result": {}}), flush=True)
            elif method == "account/read":
                print(json.dumps({"id": mid, "result": {"account": {"type": "chatgpt", "email": "b@example.test"}}}), flush=True)
            elif method == "account/rateLimits/read":
                print(json.dumps({"id": mid, "result": {"accountId": "ws-B", "rateLimits": {"primary": {"usedPercent": 70, "windowDurationMins": 300}}}}), flush=True)
        """#
        try Data(scriptB.utf8).write(to: mockB)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockB.path)

        let mismatched = probeAccountIdentity(
            plugin: .codex,
            command: mockB.path,
            configRoot: root.path,
            isDefault: false,
            includeQuotas: true
        )
        #expect(mismatched.loggedIn)
        #expect(mismatched.identityKey == "openai:ws-A:a@example.test")
        #expect(mismatched.hint == "a@example.test")
        #expect(mismatched.quotaSummary == nil)

        // 2. Stable matching live app-server returning Account A -> returns A's identity + quota cleanly.
        let mockA = root.appendingPathComponent("codex-a")
        let scriptA = scriptB
            .replacingOccurrences(of: "b@example.test", with: "a@example.test")
            .replacingOccurrences(of: "ws-B", with: "ws-A")
        try Data(scriptA.utf8).write(to: mockA)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockA.path)

        let matched = probeAccountIdentity(
            plugin: .codex,
            command: mockA.path,
            configRoot: root.path,
            isDefault: false,
            includeQuotas: true
        )
        #expect(matched.loggedIn)
        #expect(matched.identityKey == "openai:ws-A:a@example.test")
        #expect(matched.hint == "a@example.test")
        #expect(matched.quotaSummary?.contains("30% left (5h)") == true)
    }

    // MARK: - R42 (CLI): account use Rolls Back Registry When settings.json Cannot Be Updated

    @Test
    func accountUseRollsBackRegistryDefaultWhenSettingsWriteFails() throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r42-cli-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.appendingPathComponent("ro").path)
            try? FileManager.default.removeItem(at: root)
        }

        let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
        let c1 = try registry.allocateAccount(pluginID: "codex", alias: "Work")
        try registry.registerAccount(c1)
        let c2 = try registry.allocateAccount(pluginID: "codex", alias: "Personal")
        try registry.registerAccount(c2)
        try registry.setDefaultAccount(pluginID: "codex", identifier: "c1")

        // Put settings.json inside a read-only directory so clearing default_provider_id fails on write.
        let roDir = root.appendingPathComponent("ro", isDirectory: true)
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        let settingsURL = roDir.appendingPathComponent("settings.json")
        try JSONSerialization.data(withJSONObject: ["default_provider_id": "openrouter"]).write(to: settingsURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roDir.path)

        #expect(throws: VaultError.self) {
            _ = try AccountUseCommand.setGlobalDefault(
                pluginID: "codex",
                target: "c2",
                registry: registry,
                settingsURL: settingsURL
            )
        }
        // AccountRegistry MUST have been rolled back to c1 (not silently left at c2)!
        #expect(try registry.load().defaultAccountID["codex"] == "c1")

        // Once writable, setGlobalDefault updates BOTH AccountRegistry and clears default_provider_id.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roDir.path)
        let resolved = try AccountUseCommand.setGlobalDefault(
            pluginID: "codex",
            target: "c2",
            registry: registry,
            settingsURL: settingsURL
        )
        #expect(resolved.providerID == "openai:c2")
        #expect(try registry.load().defaultAccountID["codex"] == "c2")
        let updatedDoc = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
        #expect(updatedDoc["default_provider_id"] == nil)
    }

    // MARK: - R43: Offline agent run Aligns Storage Modes With Host (Legacy, Loopback With/Without Key, Vault)

    @Test
    func agentRunPlanCustomProviderMatchesHostAcrossLegacyLoopbackAndVaultModes() throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r43-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
        let fakeVaultBin = URL(fileURLWithPath: "/Applications/CtrlX.app/Contents/Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault")

        for plugin in ManagedAccountPlugin.allCases {
            let envKey: String = switch plugin {
            case .codex: "OPENAI_API_KEY"
            case .claudeCode: "ANTHROPIC_API_KEY"
            case .antigravity: "GEMINI_API_KEY"
            }
            let settings: [String: Any] = [
                "default_provider_id": "legacy-ext",
                "providers": [
                    ["id": "legacy-ext", "name": "LegacyExt", "base_url": "https://legacy.example/v1", "model": "m1"],
                    ["id": "local-with-key", "name": "LocalKey", "base_url": "http://127.0.0.1:11434/v1", "model": "m2", "storage_mode": "direct_loopback"],
                    ["id": "local-no-key", "name": "LocalAnon", "base_url": "http://127.0.0.1:11434/v1", "model": "m3", "storage_mode": "direct_loopback"],
                    ["id": "vault-ext", "name": "VaultExt", "base_url": "https://openrouter.ai/api/v1", "model": "m4", "storage_mode": "vault_data_protection"],
                ],
            ]
            let legacyStore: [String: String] = [
                VaultLaunchSpec.keychainAccount(pluginID: plugin.pluginID, providerID: "legacy-ext"): "sk-legacy-secret",
                VaultLaunchSpec.keychainAccount(pluginID: plugin.pluginID, providerID: "local-with-key"): "sk-local-auth",
            ]

            // Default selection picks `legacy-ext` and launches directly with legacy Keychain secret!
            let defaultSel = try AgentRunCommand.resolveLaunchSelection(
                plugin: plugin,
                explicitAccount: nil,
                explicitProvider: nil,
                workingDirectory: root.path,
                pluginSettings: settings,
                registry: registry
            )
            #expect(defaultSel == .customProvider("legacy-ext"))
            let fakeCatalog = root.appendingPathComponent("catalog.json")
            let stubCatalog: (String, String, [String], String?) throws -> URL = { _, _, _, _ in fakeCatalog }

            let legacyPlan = try AgentRunCommand.planCustomProviderLaunch(
                plugin: plugin,
                providerID: "legacy-ext",
                cliExecutable: plugin.defaultCommand,
                pluginSettings: settings,
                extraArgs: [],
                metadata: nil,
                inheritedEnv: [:],
                jsonErrorFormat: false,
                ensureCleanCodexAPI: { try registry.ensureCleanCodexAPIDirectory() },
                resolveVaultBinary: { nil },
                readLegacySecret: { legacyStore[$0] },
                prepareCodexModelCatalog: stubCatalog
            )
            #expect(!legacyPlan.usesVaultProxy)
            #expect(legacyPlan.environment[envKey] == "sk-legacy-secret")

            // Loopback with saved Keychain key uses the saved key!
            let localWithKeyPlan = try AgentRunCommand.planCustomProviderLaunch(
                plugin: plugin,
                providerID: "local-with-key",
                cliExecutable: plugin.defaultCommand,
                pluginSettings: settings,
                extraArgs: [],
                metadata: nil,
                inheritedEnv: [envKey: "sk-env-fallback"],
                jsonErrorFormat: false,
                ensureCleanCodexAPI: { try registry.ensureCleanCodexAPIDirectory() },
                resolveVaultBinary: { nil },
                readLegacySecret: { legacyStore[$0] },
                prepareCodexModelCatalog: stubCatalog
            )
            #expect(!localWithKeyPlan.usesVaultProxy)
            #expect(localWithKeyPlan.environment[envKey] == "sk-local-auth")

            // Loopback without saved Keychain key falls back to local-loopback.
            let localNoKeyPlan = try AgentRunCommand.planCustomProviderLaunch(
                plugin: plugin,
                providerID: "local-no-key",
                cliExecutable: plugin.defaultCommand,
                pluginSettings: settings,
                extraArgs: [],
                metadata: nil,
                inheritedEnv: [:],
                jsonErrorFormat: false,
                ensureCleanCodexAPI: { try registry.ensureCleanCodexAPIDirectory() },
                resolveVaultBinary: { nil },
                readLegacySecret: { legacyStore[$0] },
                prepareCodexModelCatalog: stubCatalog
            )
            #expect(!localNoKeyPlan.usesVaultProxy)
            #expect(localNoKeyPlan.environment[envKey] == "local-loopback")

            // Explicit Vault provider MUST use CtrlXVault proxy (and fails if helper unavailable — never downgrades!).
            #expect(throws: VaultError.unavailable(.helperNotFound)) {
                _ = try AgentRunCommand.planCustomProviderLaunch(
                    plugin: plugin,
                    providerID: "vault-ext",
                    cliExecutable: plugin.defaultCommand,
                    pluginSettings: settings,
                    extraArgs: [],
                    metadata: nil,
                    inheritedEnv: [:],
                    jsonErrorFormat: false,
                    ensureCleanCodexAPI: { try registry.ensureCleanCodexAPIDirectory() },
                    resolveVaultBinary: { nil },
                    readLegacySecret: { _ in "should-not-downgrade" },
                    prepareCodexModelCatalog: stubCatalog
                )
            }
            let vaultPlan = try AgentRunCommand.planCustomProviderLaunch(
                plugin: plugin,
                providerID: "vault-ext",
                cliExecutable: plugin.defaultCommand,
                pluginSettings: settings,
                extraArgs: [],
                metadata: nil,
                inheritedEnv: [:],
                jsonErrorFormat: false,
                ensureCleanCodexAPI: { try registry.ensureCleanCodexAPIDirectory() },
                resolveVaultBinary: { fakeVaultBin },
                readLegacySecret: { _ in "should-not-leak" },
                prepareCodexModelCatalog: stubCatalog
            )
            #expect(vaultPlan.usesVaultProxy)
            #expect(vaultPlan.command == fakeVaultBin.path)
            #expect(vaultPlan.environment[envKey] == nil)
        }
    }

    // MARK: - R32: Cross-Plugin Non-Colon Legacy IDs Accepted by Protocol Validation

    @Test
    func vaultSetValidationAllowsLegacyCrossPluginIDsAndRejectsOwnBuiltInOrColon() {
        #expect(!ManagedSubscriptionProviderID.isReservedCustomProviderID("anthropic", pluginID: "codex"))
        #expect(!ManagedSubscriptionProviderID.isReservedCustomProviderID("openai", pluginID: "claude-code"))
        #expect(!ManagedSubscriptionProviderID.isReservedCustomProviderID("account", pluginID: "codex"))
        #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("openai", pluginID: "codex"))
        #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("anthropic", pluginID: "claude-code"))
        #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("openai:c1", pluginID: "codex"))
        #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("account:x", pluginID: "codex"))
    }

    // MARK: - R50, R53, R54 & R56: Alias Resolution, Codex Passthrough Dedup, Claude Effort/Settings & account ls Truth

    @Test
    func agentRunResolvesAccountAliasesConsistentlyAndDeduplicatesCodexAndClaudeArguments() throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r50-54-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
        let fakeVault = URL(fileURLWithPath: "/Applications/CtrlX.app/Contents/Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault")

        // R50: Managed accounts aliased `openai` / `anthropic` resolve identically in `account use` and `agent run -a`.
        let c1 = try registry.allocateAccount(pluginID: "codex", alias: "work")
        try registry.registerAccount(c1)
        let c2 = try registry.allocateAccount(pluginID: "codex", alias: "openai")
        try registry.registerAccount(c2)
        let k1 = try registry.allocateAccount(pluginID: "claude-code", alias: "work")
        try registry.registerAccount(k1)
        let k2 = try registry.allocateAccount(pluginID: "claude-code", alias: "anthropic")
        try registry.registerAccount(k2)

        let selCodexAlias = try AgentRunCommand.resolveLaunchSelection(
            plugin: .codex, explicitAccount: "openai", explicitProvider: nil,
            workingDirectory: root.path, pluginSettings: nil, registry: registry
        )
        if case let .subscription(sub) = selCodexAlias {
            #expect(sub.providerID == "openai:c2")
        } else {
            Issue.record("Expected managed subscription openai:c2")
        }
        let selCodexBuiltIn = try AgentRunCommand.resolveLaunchSelection(
            plugin: .codex, explicitAccount: nil, explicitProvider: "openai",
            workingDirectory: root.path, pluginSettings: nil, registry: registry
        )
        if case let .subscription(sub) = selCodexBuiltIn {
            #expect(sub.providerID == "openai")
        } else {
            Issue.record("Expected built-in openai")
        }
        let selClaudeAlias = try AgentRunCommand.resolveLaunchSelection(
            plugin: .claudeCode, explicitAccount: "anthropic", explicitProvider: nil,
            workingDirectory: root.path, pluginSettings: nil, registry: registry
        )
        if case let .subscription(sub) = selClaudeAlias {
            #expect(sub.providerID == "anthropic:k2")
        } else {
            Issue.record("Expected managed subscription anthropic:k2")
        }

        // R53: Codex passthrough `--model`, `-m`, `-m<val>`, `--model=`, `-m=`, `-c model=`, `--no-daemon` must never duplicate.
        let codexSettings: [String: Any] = [
            "providers": [
                ["id": "or", "name": "OR", "base_url": "https://openrouter.ai/api/v1", "model": "default-m", "storage_mode": "vault_data_protection"],
            ],
        ]
        let stubCatalog: (String, String, [String], String?) throws -> URL = { _, _, _, _ in
            root.appendingPathComponent("or.json")
        }
        for extra in [
            ["--model", "override-m", "--no-daemon"],
            ["--model=override-m"],
            ["-m", "override-m"],
            ["-m=override-m"],
            ["-moverride-m"],
            ["-c", "model=\"override-m\""],
            ["-cmodel=\"override-m\""],
        ] {
            let plan = try AgentRunCommand.planCustomProviderLaunch(
                plugin: .codex, providerID: "or", cliExecutable: "codex",
                pluginSettings: codexSettings, extraArgs: extra, metadata: nil,
                inheritedEnv: [:], jsonErrorFormat: false,
                ensureCleanCodexAPI: { try registry.ensureCleanCodexAPIDirectory() },
                resolveVaultBinary: { fakeVault }, readLegacySecret: { _ in nil },
                prepareCodexModelCatalog: stubCatalog
            )
            let sep = try #require(plan.arguments.firstIndex(of: "--"))
            let inner = Array(plan.arguments[(sep + 2)...])
            #expect(inner.filter { $0 == "--no-daemon" }.count == 1)
            #expect(!inner.contains("default-m"))
        }
        // Positional `-m` after `--` MUST NOT suppress the default model!
        let postTerminatorPlan = try AgentRunCommand.planCustomProviderLaunch(
            plugin: .codex, providerID: "or", cliExecutable: "codex",
            pluginSettings: codexSettings, extraArgs: ["--", "-moverride-m"], metadata: nil,
            inheritedEnv: [:], jsonErrorFormat: false,
            ensureCleanCodexAPI: { try registry.ensureCleanCodexAPIDirectory() },
            resolveVaultBinary: { fakeVault }, readLegacySecret: { _ in nil },
            prepareCodexModelCatalog: stubCatalog
        )
        let ptSep = try #require(postTerminatorPlan.arguments.firstIndex(of: "--"))
        let ptInner = Array(postTerminatorPlan.arguments[(ptSep + 2)...])
        #expect(ptInner.contains("--model"))
        #expect(ptInner.contains("default-m"))

        let defaultCodexPlan = try AgentRunCommand.planCustomProviderLaunch(
            plugin: .codex, providerID: "or", cliExecutable: "codex",
            pluginSettings: codexSettings, extraArgs: [], metadata: nil,
            inheritedEnv: [:], jsonErrorFormat: false,
            ensureCleanCodexAPI: { try registry.ensureCleanCodexAPIDirectory() },
            resolveVaultBinary: { fakeVault }, readLegacySecret: { _ in nil },
            prepareCodexModelCatalog: stubCatalog
        )
        let defSep = try #require(defaultCodexPlan.arguments.firstIndex(of: "--"))
        let defInner = Array(defaultCodexPlan.arguments[(defSep + 2)...])
        #expect(defInner.contains("--no-daemon"))
        #expect(defInner.contains("--model"))
        #expect(defInner.contains("default-m"))

        // R54: Claude Code custom provider emits `--effort` and `--settings` (matching Host) and respects overrides.
        let claudeSettings: [String: Any] = [
            "providers": [
                [
                    "id": "or-claude",
                    "name": "OR Claude",
                    "base_url": "https://openrouter.ai/api",
                    "model": "claude-sonnet",
                    "models": ["claude-sonnet", "claude-opus"],
                    "auth_kind": "auth_token",
                    "reasoning_effort": "high",
                    "context_window_tokens": 200_000,
                    "storage_mode": "vault_data_protection",
                ],
            ],
        ]
        let claudeVaultPlan = try AgentRunCommand.planCustomProviderLaunch(
            plugin: .claudeCode, providerID: "or-claude", cliExecutable: "claude",
            pluginSettings: claudeSettings, extraArgs: [], metadata: nil,
            inheritedEnv: [:], jsonErrorFormat: false,
            ensureCleanCodexAPI: { try registry.ensureCleanCodexAPIDirectory() },
            resolveVaultBinary: { fakeVault }, readLegacySecret: { _ in nil }
        )
        let cSep = try #require(claudeVaultPlan.arguments.firstIndex(of: "--"))
        let cInner = Array(claudeVaultPlan.arguments[(cSep + 2)...])
        #expect(cInner.contains("--effort"))
        #expect(cInner.contains("high"))
        let settingsIdx = try #require(cInner.firstIndex(of: "--settings"))
        let settingsJSON = cInner[settingsIdx + 1]
        #expect(settingsJSON.contains("\"replaceBuiltInOptions\":true"))
        #expect(settingsJSON.contains("claude-sonnet"))
        #expect(settingsJSON.contains("claude-opus"))
        #expect(claudeVaultPlan.environment["CLAUDE_CODE_MAX_CONTEXT_TOKENS"] == "200000")

        // Explicit passthrough `--effort` and `--settings` are not duplicated.
        let claudeOverridePlan = try AgentRunCommand.planCustomProviderLaunch(
            plugin: .claudeCode, providerID: "or-claude", cliExecutable: "claude",
            pluginSettings: claudeSettings, extraArgs: ["--effort", "low", "--settings", "{}"], metadata: nil,
            inheritedEnv: [:], jsonErrorFormat: false,
            ensureCleanCodexAPI: { try registry.ensureCleanCodexAPIDirectory() },
            resolveVaultBinary: { fakeVault }, readLegacySecret: { _ in nil }
        )
        let coSep = try #require(claudeOverridePlan.arguments.firstIndex(of: "--"))
        let coInner = Array(claudeOverridePlan.arguments[(coSep + 2)...])
        #expect(coInner.filter { $0 == "--effort" }.count == 1)
        #expect(coInner.filter { $0 == "--settings" }.count == 1)
    }

    @Test
    func accountListDoesNotMarkOfficialSubscriptionActiveWhenCustomAPIGlobalDefaultWins() throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r56-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let unboundDir = root.appendingPathComponent("unbound", isDirectory: true)
        let boundDir = root.appendingPathComponent("bound", isDirectory: true)
        try FileManager.default.createDirectory(at: unboundDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: boundDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
        let k1 = try registry.allocateAccount(pluginID: "claude-code", alias: "Work")
        try registry.registerAccount(k1)
        try registry.bindProject(pluginID: "claude-code", directory: boundDir.path, identifier: "k1")

        let customSettings: [String: Any] = [
            "default_provider_id": "sample",
            "providers": [
                ["id": "sample", "name": "Sample", "base_url": "https://sample.example", "model": "m1"],
            ],
        ]
        let store = try registry.load()

        // 1. Unbound dir with custom API default -> NO subscription row is default or active (`*`)!
        let unbound = AccountListCommand.buildPluginRows(
            plugin: .claudeCode, store: store, pluginSettings: customSettings,
            registry: registry, workingDirectory: unboundDir.path
        )
        for row in unbound.rows {
            #expect(row.objectValue?["is_default"]?.boolValue == false)
            #expect(row.objectValue?["is_active_here"]?.boolValue == false)
        }
        #expect(unbound.humanLines.allSatisfy { !$0.hasPrefix("*") })

        // 2. Bound dir (`--here k1`) overrides custom API default -> k1 is active (`*`), `is_default` stays false.
        let bound = AccountListCommand.buildPluginRows(
            plugin: .claudeCode, store: store, pluginSettings: customSettings,
            registry: registry, workingDirectory: boundDir.path
        )
        let k1Row = bound.rows.first(where: { $0.objectValue?["id"]?.stringValue == "k1" })?.objectValue
        #expect(k1Row?["is_default"]?.boolValue == false)
        #expect(k1Row?["is_active_here"]?.boolValue == true)
        #expect(bound.humanLines.contains(where: { $0.hasPrefix("* claude-code\tWork") }))

        // 3. Switch back to official subscription default (`k1`, no custom API default) -> k1 is both default and active.
        try registry.setDefaultAccount(pluginID: "claude-code", identifier: "k1")
        let switchedStore = try registry.load()
        let official = AccountListCommand.buildPluginRows(
            plugin: .claudeCode, store: switchedStore, pluginSettings: ["providers": []],
            registry: registry, workingDirectory: unboundDir.path
        )
        let officialK1 = official.rows.first(where: { $0.objectValue?["id"]?.stringValue == "k1" })?.objectValue
        #expect(officialK1?["is_default"]?.boolValue == true)
        #expect(officialK1?["is_active_here"]?.boolValue == true)
    }

    // MARK: - R23 & R36: Fresh Migration Verifies Committed Revision Before Flipping Settings or Deleting Legacy

    @Test
    func freshMigrationRejectsDeletedOrReplacedRevisionAndHandlesIfAbsentLockConflict() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r23-36-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let metadataStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
        let keychain = VaultKeychainClient.inMemory()
        let settingsURL = root.appendingPathComponent("settings.json")
        let checkpointURL = root.appendingPathComponent("pending.json")

        let providers: [[String: Any]] = [
            ["id": "fresh-deleted", "name": "Del", "base_url": "https://del.example/v1", "auth_kind": "api_key"],
            ["id": "fresh-replaced-same", "name": "RepSame", "base_url": "https://same.example/v1", "auth_kind": "api_key"],
            ["id": "fresh-replaced-diff", "name": "RepDiff", "base_url": "https://diff.example/v1", "auth_kind": "api_key"],
            ["id": "fresh-lock-conflict", "name": "LockConf", "base_url": "https://lock.example/v1", "auth_kind": "api_key"],
        ]
        try JSONSerialization.data(withJSONObject: ["providers": providers], options: [.sortedKeys]).write(to: settingsURL)

        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var secrets: [String: String] = [
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "fresh-deleted"): "sk-del-A",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "fresh-replaced-same"): "sk-same-A",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "fresh-replaced-diff"): "sk-diff-A",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "fresh-lock-conflict"): "sk-lock-A",
            ]
        }
        let legacy = Box()

        let engine = VaultMigrationEngine(
            settingsURLForPlugin: { _ in settingsURL },
            metadataForProvider: { p, id in metadataStore.metadata(pluginID: p, providerID: id) },
            verifyVaultExists: { p, id, url, auth, expectedRev in
                guard keychain.exists(p, id),
                      let meta = metadataStore.metadata(pluginID: p, providerID: id),
                      (try? VaultLaunchSpec.normalizedBaseURLString(meta.allowedBaseUrl)) == url,
                      meta.authHeader == auth else {
                    return false
                }
                return expectedRev == nil || meta.revision == expectedRev
            },
            storeVaultSecret: { p, id, url, auth, secret in
                if id == "fresh-lock-conflict" {
                    // Simulate R36: independent `vault set` committed B while we waited for `providers.lock`.
                    _ = try await metadataStore.storeSecretAtomically(
                        record: .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth, secret: "sk-independent-B"),
                        reason: "independent",
                        keychain: keychain
                    )
                    return try await metadataStore.storeSecretAtomically(
                        record: .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth, secret: secret),
                        reason: "migrate",
                        keychain: keychain,
                        ifAbsent: true
                    )
                }
                let committed = try await metadataStore.storeSecretAtomically(
                    record: .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth, secret: secret),
                    reason: "migrate",
                    keychain: keychain,
                    ifAbsent: true
                )
                // Simulate R23: another operation removes or replaces our freshly written entry
                // while settings.json URL & auth header remain unchanged!
                switch id {
                case "fresh-deleted":
                    try await metadataStore.removeSecretAtomically(pluginID: p, providerID: id, reason: "rm", keychain: keychain)
                case "fresh-replaced-same":
                    _ = try await metadataStore.storeSecretAtomically(
                        record: .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth, secret: "sk-same-B"),
                        reason: "replace-same",
                        keychain: keychain
                    )
                case "fresh-replaced-diff":
                    _ = try await metadataStore.storeSecretAtomically(
                        record: .init(pluginID: p, providerID: id, allowedBaseUrl: "https://other.example/v1", authHeader: auth, secret: "sk-diff-B"),
                        reason: "replace-diff",
                        keychain: keychain
                    )
                default:
                    break
                }
                return committed
            },
            removeVaultSecretIfRevision: { p, id, rev in
                do {
                    try await metadataStore.removeSecretAtomically(pluginID: p, providerID: id, reason: "rb", keychain: keychain, expectedRevision: rev)
                    return true
                } catch VaultError.revisionMismatch {
                    return false
                }
            },
            readLegacySecret: { acc in legacy.lock.withLock { legacy.secrets[acc] } },
            deleteLegacySecret: { acc in
                legacy.lock.withLock { _ = legacy.secrets.removeValue(forKey: acc) }
                return errSecSuccess
            },
            checkpointFileURL: checkpointURL,
            logProgress: { _ in }
        )

        let outcome = try await engine.migrate(plugins: [.claudeCode], deleteLegacy: true)
        #expect(outcome.migrated.isEmpty)
        #expect(outcome.skipped.count == 4)
        for id in ["fresh-deleted", "fresh-replaced-same", "fresh-replaced-diff", "fresh-lock-conflict"] {
            let reason = outcome.skipped.first(where: { $0.objectValue?["provider_id"]?.stringValue == id })?.objectValue?["reason"]?.stringValue
            #expect(reason == "vault_binding_conflict")
        }

        // ALL 4 legacy secrets MUST be preserved (never deleted!), and settings.json MUST NOT flip to vault_data_protection!
        let remaining = legacy.lock.withLock { legacy.secrets }
        #expect(remaining[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "fresh-deleted")] == "sk-del-A")
        #expect(remaining[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "fresh-replaced-same")] == "sk-same-A")
        #expect(remaining[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "fresh-replaced-diff")] == "sk-diff-A")
        #expect(remaining[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "fresh-lock-conflict")] == "sk-lock-A")

        let finalDoc = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
        let finalProviders = try #require(finalDoc["providers"] as? [[String: Any]])
        for entry in finalProviders {
            #expect(entry["storage_mode"] == nil)
        }
        // Independent/newer Vault writes MUST remain intact; deleted entry remains absent.
        #expect(metadataStore.metadata(pluginID: "claude-code", providerID: "fresh-deleted") == nil)
        #expect(try await keychain.load("claude-code", "fresh-replaced-same", "v").secret == "sk-same-B")
        #expect(try await keychain.load("claude-code", "fresh-replaced-diff", "v").secret == "sk-diff-B")
        #expect(try await keychain.load("claude-code", "fresh-lock-conflict", "v").secret == "sk-independent-B")
    }

    // MARK: - AC-5 / D2: Offline `ctrlx agent run` Official Default Fallback, Codex Explicit Override Exception & Fail-Closed Resolution

    @Test
    func codexSubscriptionLaunchPinsOpenAIProviderOnlyWhenExplicitBoundOrDefaultAndNeverAffectsClaude() throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r58-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let proj = root.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
        let c1 = try registry.allocateAccount(pluginID: "codex", alias: "work")
        try registry.registerAccount(c1)
        let k1 = try registry.allocateAccount(pluginID: "claude-code", alias: "work")
        try registry.registerAccount(k1)

        // 1. AC-5: Untouched bare `ctrlx agent run codex` (no selector, no binding, no default) -> Official default ("openai"):
        //    pins `-c model_provider="openai"`, scrubs conflicting API env & CODEX_HOME, and sets CTRLX_AGENT_PROVIDER_ID="openai".
        let bareSel = try AgentRunCommand.resolveLaunchSelection(
            plugin: .codex, explicitAccount: nil, explicitProvider: nil,
            workingDirectory: root.path, pluginSettings: nil, registry: registry
        )
        guard case let .subscription(bareSub) = bareSel else {
            Issue.record("Expected subscription fallback")
            return
        }
        #expect(!bareSub.isExplicitOrConfigured)
        let barePlan = try AgentRunCommand.planSubscriptionLaunch(
            plugin: .codex, resolved: bareSub, cliExecutable: "codex", extraArgs: [],
            inheritedEnv: [
                "OPENAI_API_KEY": "native-key",
                "OPENAI_BASE_URL": "https://external.example/v1",
                "CODEX_API_KEY": "codex-key",
                "CODEX_HOME": "/tmp/external-codex",
            ]
        )
        #expect(barePlan.arguments == ["-c", #"model_provider="openai""#])
        #expect(barePlan.environment["OPENAI_API_KEY"] == nil)
        #expect(barePlan.environment["OPENAI_BASE_URL"] == nil)
        #expect(barePlan.environment["CODEX_API_KEY"] == nil)
        #expect(barePlan.environment["CODEX_HOME"] == nil)
        #expect(barePlan.environment["CTRLX_AGENT_PROVIDER_ID"] == "openai")

        // Decision 2: Untouched bare `ctrlx agent run codex -- -c model_provider="custom"` preserves the user override,
        // scrubs conflicting official env vars, and leaves CTRLX_AGENT_PROVIDER_ID unset (removing any stale inherited marker).
        let bareOverridePlan = try AgentRunCommand.planSubscriptionLaunch(
            plugin: .codex, resolved: bareSub, cliExecutable: "codex",
            extraArgs: ["-c", #"model_provider="custom""#, "--search"],
            inheritedEnv: [
                "OPENAI_API_KEY": "should-scrub",
                "CODEX_HOME": "/tmp/stale-home",
                "CTRLX_AGENT_PROVIDER_ID": "openai:c1",
            ]
        )
        #expect(bareOverridePlan.arguments == ["-c", #"model_provider="custom""#, "--search"])
        #expect(bareOverridePlan.environment["OPENAI_API_KEY"] == nil)
        #expect(bareOverridePlan.environment["CODEX_HOME"] == nil)
        #expect(bareOverridePlan.environment["CTRLX_AGENT_PROVIDER_ID"] == nil)

        // AC-5: Untouched bare `ctrlx agent run claude-code` and `antigravity` ALSO use Official defaults.
        let bareClaudeSel = try AgentRunCommand.resolveLaunchSelection(
            plugin: .claudeCode, explicitAccount: nil, explicitProvider: nil,
            workingDirectory: root.path, pluginSettings: nil, registry: registry
        )
        if case let .subscription(claudeSub) = bareClaudeSel {
            let claudePlan = try AgentRunCommand.planSubscriptionLaunch(
                plugin: .claudeCode, resolved: claudeSub, cliExecutable: "claude", extraArgs: [],
                inheritedEnv: [
                    "ANTHROPIC_API_KEY": "external-key",
                    "ANTHROPIC_BASE_URL": "https://proxy.example",
                    "CLAUDE_CONFIG_DIR": "/tmp/external-claude",
                ]
            )
            #expect(claudePlan.arguments.isEmpty)
            #expect(claudePlan.environment["ANTHROPIC_API_KEY"] == nil)
            #expect(claudePlan.environment["ANTHROPIC_BASE_URL"] == nil)
            #expect(claudePlan.environment["CLAUDE_CONFIG_DIR"] == nil)
            #expect(claudePlan.environment["CTRLX_AGENT_PROVIDER_ID"] == "anthropic")
        } else {
            Issue.record("Expected Claude subscription fallback")
        }

        let bareAgySel = try AgentRunCommand.resolveLaunchSelection(
            plugin: .antigravity, explicitAccount: nil, explicitProvider: nil,
            workingDirectory: root.path, pluginSettings: nil, registry: registry
        )
        if case let .subscription(agySub) = bareAgySel {
            let agyPlan = try AgentRunCommand.planSubscriptionLaunch(
                plugin: .antigravity, resolved: agySub, cliExecutable: "agy", extraArgs: [],
                inheritedEnv: [
                    "GEMINI_API_KEY": "external-gemini",
                    "GOOGLE_GEMINI_BASE_URL": "https://gemini-proxy.example",
                    "AGY_ADC_AUTH": "true",
                    "ANTIGRAVITY_GEMINI_DIR": "/tmp/stale-agy",
                ]
            )
            #expect(agyPlan.arguments.contains(where: { $0.contains(#""modelProvider":"""#) }))
            #expect(agyPlan.environment["GEMINI_API_KEY"] == nil)
            #expect(agyPlan.environment["GOOGLE_GEMINI_BASE_URL"] == nil)
            #expect(agyPlan.environment["AGY_ADC_AUTH"] == nil)
            #expect(agyPlan.environment["ANTIGRAVITY_GEMINI_DIR"] == nil)
            #expect(agyPlan.environment["CTRLX_AGENT_PROVIDER_ID"] == "google")
        } else {
            Issue.record("Expected Antigravity subscription fallback")
        }

        // Preserved legacy Antigravity native_authentication ("adc" / "gemini") still outranks Official fallback.
        let legacyADCSel = try AgentRunCommand.resolveLaunchSelection(
            plugin: .antigravity, explicitAccount: nil, explicitProvider: nil,
            workingDirectory: root.path, pluginSettings: ["native_authentication": "adc"], registry: registry
        )
        #expect(legacyADCSel == .customProvider("adc"))

        // Fail-closed: Deleted custom default_provider_id in plugin settings throws instead of silently using Official.
        #expect(throws: VaultError.self) {
            _ = try AgentRunCommand.resolveLaunchSelection(
                plugin: .codex, explicitAccount: nil, explicitProvider: nil,
                workingDirectory: root.path,
                pluginSettings: ["default_provider_id": "removed-custom", "providers": []],
                registry: registry
            )
        }

        // Fail-closed: Corrupt plugin settings.json throws VaultError.ioError, while missing file returns nil.
        let missingSettingsURL = root.appendingPathComponent("missing-settings.json")
        #expect(try AgentRunCommand.loadPluginSettingsJSONThrowing(pluginID: "codex", settingsURL: missingSettingsURL) == nil)
        let corruptSettingsURL = root.appendingPathComponent("corrupt-settings.json")
        try Data("{ invalid json".utf8).write(to: corruptSettingsURL)
        #expect(throws: VaultError.self) {
            _ = try AgentRunCommand.loadPluginSettingsJSONThrowing(pluginID: "codex", settingsURL: corruptSettingsURL)
        }

        // 2. Explicit `-a default`, `-a work`, `--provider openai`, `--provider openai:c1` ALL pin `-c model_provider="openai"`!
        for (acc, prov) in [("default", nil as String?), ("work", nil), (nil, "openai"), (nil, "openai:c1")] {
            let sel = try AgentRunCommand.resolveLaunchSelection(
                plugin: .codex, explicitAccount: acc, explicitProvider: prov,
                workingDirectory: root.path, pluginSettings: nil, registry: registry
            )
            guard case let .subscription(sub) = sel else {
                Issue.record("Expected subscription")
                continue
            }
            #expect(sub.isExplicitOrConfigured)
            let plan = try AgentRunCommand.planSubscriptionLaunch(
                plugin: .codex, resolved: sub, cliExecutable: "codex", extraArgs: [],
                inheritedEnv: ["OPENAI_API_KEY": "should-scrub"]
            )
            #expect(plan.arguments == ["-c", #"model_provider="openai""#])
            #expect(plan.environment["OPENAI_API_KEY"] == nil)
        }

        // 3. Project binding `--here` and registry default ALSO pin `-c model_provider="openai"`.
        try registry.bindProject(pluginID: "codex", directory: proj.path, identifier: "c1")
        let boundSel = try AgentRunCommand.resolveLaunchSelection(
            plugin: .codex, explicitAccount: nil, explicitProvider: nil,
            workingDirectory: proj.path, pluginSettings: nil, registry: registry
        )
        if case let .subscription(sub) = boundSel {
            let plan = try AgentRunCommand.planSubscriptionLaunch(plugin: .codex, resolved: sub, cliExecutable: "codex", extraArgs: [], inheritedEnv: [:])
            #expect(plan.arguments == ["-c", #"model_provider="openai""#])
        }
        try registry.setDefaultAccount(pluginID: "codex", identifier: "default")
        let defSel = try AgentRunCommand.resolveLaunchSelection(
            plugin: .codex, explicitAccount: nil, explicitProvider: nil,
            workingDirectory: root.path, pluginSettings: nil, registry: registry
        )
        if case let .subscription(sub) = defSel {
            #expect(sub.isExplicitOrConfigured)
            let plan = try AgentRunCommand.planSubscriptionLaunch(plugin: .codex, resolved: sub, cliExecutable: "codex", extraArgs: [], inheritedEnv: [:])
            #expect(plan.arguments == ["-c", #"model_provider="openai""#])
            // Explicit user passthrough `-c model_provider=...` is respected without duplicating!
            let overridePlan = try AgentRunCommand.planSubscriptionLaunch(
                plugin: .codex, resolved: sub, cliExecutable: "codex",
                extraArgs: ["-c", #"model_provider="custom""#], inheritedEnv: [:]
            )
            #expect(overridePlan.arguments == ["-c", #"model_provider="custom""#])
        }

        // 4. Claude Code subscription launches are unaffected (never get Codex `-c model_provider="openai"`).
        let claudeSel = try AgentRunCommand.resolveLaunchSelection(
            plugin: .claudeCode, explicitAccount: "work", explicitProvider: nil,
            workingDirectory: root.path, pluginSettings: nil, registry: registry
        )
        if case let .subscription(sub) = claudeSel {
            let plan = try AgentRunCommand.planSubscriptionLaunch(plugin: .claudeCode, resolved: sub, cliExecutable: "claude", extraArgs: [], inheritedEnv: [:])
            #expect(plan.arguments.isEmpty)
            #expect(plan.environment["CLAUDE_CONFIG_DIR"] == k1.path)
        }
    }

    // MARK: - R60: Offline Codex Custom Provider Applies Reasoning Effort and Generates Model Catalog Across All 3 Storage Modes

    @Test
    func offlineCodexCustomProviderEmitsReasoningEffortAndModelCatalogAcrossLegacyLoopbackAndVault() throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r60-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
        let stateDir = root.appendingPathComponent("codex-state", isDirectory: true)
        let fakeVault = URL(fileURLWithPath: "/Applications/CtrlX.app/Contents/Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault")
        let bundledCatalog = Data(#"{"models":[{"slug":"gpt-5.4","display_name":"GPT-5.4","base_instructions":"You are a helpful coding assistant.","visibility":"list"}]}"#.utf8)

        let settings: [String: Any] = [
            "providers": [
                [
                    "id": "legacy-p", "name": "Legacy P", "base_url": "https://legacy.example/v1",
                    "model": "m-primary", "models": ["m-primary", "m-secondary"],
                    "reasoning_effort": "high", "storage_mode": "legacy_login_keychain",
                ],
                [
                    "id": "loop-p", "name": "Loop P", "base_url": "http://127.0.0.1:11434/v1",
                    "model": "qwen-1", "models": ["qwen-1", "qwen-2"],
                    "reasoning_effort": "high", "storage_mode": "direct_loopback",
                ],
                [
                    "id": "vault-p", "name": "Vault P", "base_url": "https://vault.example/v1",
                    "model": "v-primary", "models": ["v-primary", "v-extra"],
                    "reasoning_effort": "high", "storage_mode": "vault_data_protection",
                ],
                [
                    "id": "no-effort", "name": "No Effort", "base_url": "http://127.0.0.1:11434/v1",
                    "model": "plain-m", "storage_mode": "direct_loopback",
                ],
            ],
        ]
        let legacySecrets = [
            VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "legacy-p"): "sk-legacy",
        ]

        let writeRealCatalog: (String, String, [String], String?) throws -> URL = { id, name, models, effort in
            try CodexProviderModelCatalogBuilder.writeCatalog(
                fromBundledCatalog: bundledCatalog,
                providerID: id,
                providerName: name,
                modelIDs: models,
                defaultReasoningEffort: effort,
                stateDirectory: stateDir
            )
        }

        for (id, expectedModels) in [
            ("legacy-p", ["m-primary", "m-secondary"]),
            ("loop-p", ["qwen-1", "qwen-2"]),
            ("vault-p", ["v-primary", "v-extra"]),
        ] {
            let plan = try AgentRunCommand.planCustomProviderLaunch(
                plugin: .codex, providerID: id, cliExecutable: "codex",
                pluginSettings: settings, extraArgs: [], metadata: nil,
                inheritedEnv: [:], jsonErrorFormat: false,
                ensureCleanCodexAPI: { try registry.ensureCleanCodexAPIDirectory() },
                resolveVaultBinary: { fakeVault },
                readLegacySecret: { legacySecrets[$0] },
                prepareCodexModelCatalog: writeRealCatalog
            )
            let args: [String] = if plan.usesVaultProxy {
                Array(plan.arguments[(try #require(plan.arguments.firstIndex(of: "--")) + 2)...])
            } else {
                plan.arguments
            }
            #expect(args.contains(#"model_reasoning_effort="high""#))
            let expectedCatalogPath = stateDir.appendingPathComponent("model-catalogs/\(id).json").path
            #expect(args.contains("model_catalog_json=\(CodexPassthroughArguments.tomlString(expectedCatalogPath))"))
            #expect(args.contains("--model"))
            #expect(args.contains(expectedModels[0]))

            // Verify generated catalog JSON matches Codex schema and contains all models + reasoning effort!
            let written = try Data(contentsOf: URL(fileURLWithPath: expectedCatalogPath))
            let doc = try #require(JSONSerialization.jsonObject(with: written) as? [String: Any])
            let models = try #require(doc["models"] as? [[String: Any]])
            #expect(models.compactMap { $0["slug"] as? String } == expectedModels)
            #expect(models.first?["default_reasoning_level"] as? String == "high")
        }

        // Explicit passthrough overrides suppress duplicate `model_reasoning_effort` and `model_catalog_json`.
        let overridden = try AgentRunCommand.planCustomProviderLaunch(
            plugin: .codex, providerID: "loop-p", cliExecutable: "codex",
            pluginSettings: settings,
            extraArgs: ["-c", #"model_reasoning_effort="low""#, "-c", #"model_catalog_json="/tmp/custom.json""#],
            metadata: nil, inheritedEnv: [:], jsonErrorFormat: false,
            ensureCleanCodexAPI: { try registry.ensureCleanCodexAPIDirectory() },
            resolveVaultBinary: { fakeVault }, readLegacySecret: { _ in nil },
            prepareCodexModelCatalog: { _, _, _, _ in Issue.record("Should not generate catalog when overridden"); return root }
        )
        #expect(!overridden.arguments.contains(#"model_reasoning_effort="high""#))
        #expect(overridden.arguments.contains(#"model_reasoning_effort="low""#))
        #expect(overridden.arguments.contains(#"model_catalog_json="/tmp/custom.json""#))

        // Provider without configured `reasoning_effort` does NOT emit `model_reasoning_effort`.
        let noEffort = try AgentRunCommand.planCustomProviderLaunch(
            plugin: .codex, providerID: "no-effort", cliExecutable: "codex",
            pluginSettings: settings, extraArgs: [], metadata: nil,
            inheritedEnv: [:], jsonErrorFormat: false,
            ensureCleanCodexAPI: { try registry.ensureCleanCodexAPIDirectory() },
            resolveVaultBinary: { fakeVault }, readLegacySecret: { _ in nil },
            prepareCodexModelCatalog: writeRealCatalog
        )
        #expect(!noEffort.arguments.contains(where: { $0.hasPrefix("model_reasoning_effort=") }))
    }

    // MARK: - R23: Transient Helper Verification Failure Preserves Checkpoint for Clean Resume (Pre-Merge & Post-Merge)

    @Test
    func transientVerificationFailurePreservesCheckpointAndResumesCleanlyOnRetry() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r23-retry-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let metadataStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
        let keychain = VaultKeychainClient.inMemory()
        let settingsURL = root.appendingPathComponent("settings.json")
        let checkpointURL = root.appendingPathComponent("pending.json")

        let providers: [[String: Any]] = [
            ["id": "pre-fail", "name": "PreFail", "base_url": "https://pre.example/v1", "auth_kind": "api_key"],
            ["id": "post-fail", "name": "PostFail", "base_url": "https://post.example/v1", "auth_kind": "api_key"],
        ]
        try JSONSerialization.data(withJSONObject: ["providers": providers], options: [.sortedKeys]).write(to: settingsURL)

        final class State: @unchecked Sendable {
            let lock = NSLock()
            var secrets: [String: String] = [
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "pre-fail"): "sk-pre-A",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "post-fail"): "sk-post-A",
            ]
            var verifyCalls: [String: Int] = [:]
        }
        let state = State()

        let engine = VaultMigrationEngine(
            settingsURLForPlugin: { _ in settingsURL },
            metadataForProvider: { p, id in metadataStore.metadata(pluginID: p, providerID: id) },
            verifyVaultExists: { p, id, url, auth, expectedRev in
                let callNum = state.lock.withLock { () -> Int in
                    let n = (state.verifyCalls[id] ?? 0) + 1
                    state.verifyCalls[id] = n
                    return n
                }
                // `pre-fail` throws on 1st call (pre-merge verification); succeeds on 2nd+!
                if id == "pre-fail" && callNum == 1 {
                    throw VaultError.processFailure("transient helper error during pre-merge verify")
                }
                // `post-fail` succeeds on 1st call (pre-merge), throws on 2nd call (post-merge), succeeds on 3rd!
                if id == "post-fail" && callNum == 2 {
                    throw VaultError.processFailure("transient helper error during post-merge verify")
                }
                guard keychain.exists(p, id),
                      let meta = metadataStore.metadata(pluginID: p, providerID: id),
                      (try? VaultLaunchSpec.normalizedBaseURLString(meta.allowedBaseUrl)) == url,
                      meta.authHeader == auth else {
                    return false
                }
                return expectedRev == nil || meta.revision == expectedRev
            },
            storeVaultSecret: { p, id, url, auth, secret in
                try await metadataStore.storeSecretAtomically(
                    record: .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth, secret: secret),
                    reason: "migrate",
                    keychain: keychain,
                    ifAbsent: true
                )
            },
            removeVaultSecretIfRevision: { p, id, rev in
                do {
                    try await metadataStore.removeSecretAtomically(pluginID: p, providerID: id, reason: "rb", keychain: keychain, expectedRevision: rev)
                    return true
                } catch VaultError.revisionMismatch {
                    return false
                }
            },
            readLegacySecret: { acc in state.lock.withLock { state.secrets[acc] } },
            deleteLegacySecret: { acc in
                state.lock.withLock { _ = state.secrets.removeValue(forKey: acc) }
                return errSecSuccess
            },
            checkpointFileURL: checkpointURL,
            logProgress: { _ in }
        )

        // Run 1:
        // - `pre-fail`: Vault written + checkpoint saved, pre-merge verify throws -> skipped as `vault_verification_failed`, checkpoint KEPT, settings still legacy, legacy secret KEPT!
        // - `post-fail`: pre-merge ok, settings flipped to Vault, post-merge verify throws -> migrated with `deleted_legacy=false`, `legacy_delete_skipped=vault_verification_failed`, checkpoint KEPT, legacy secret KEPT!
        let run1 = try await engine.migrate(plugins: [.claudeCode], deleteLegacy: true)
        let preSkip = run1.skipped.first(where: { $0.objectValue?["provider_id"]?.stringValue == "pre-fail" })?.objectValue
        #expect(preSkip?["reason"]?.stringValue == "vault_verification_failed")
        let postMig = run1.migrated.first(where: { $0.objectValue?["provider_id"]?.stringValue == "post-fail" })?.objectValue
        #expect(postMig?["deleted_legacy"]?.boolValue == false)
        #expect(postMig?["legacy_delete_skipped"]?.stringValue == "vault_verification_failed")

        #expect(FileManager.default.fileExists(atPath: checkpointURL.path))
        let afterRun1Secrets = state.lock.withLock { state.secrets }
        #expect(afterRun1Secrets[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "pre-fail")] == "sk-pre-A")
        #expect(afterRun1Secrets[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "post-fail")] == "sk-post-A")

        let docAfterRun1 = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
        let providersAfterRun1 = try #require(docAfterRun1["providers"] as? [[String: Any]])
        #expect(providersAfterRun1.first(where: { ($0["id"] as? String) == "pre-fail" })?["storage_mode"] == nil)
        #expect(providersAfterRun1.first(where: { ($0["id"] as? String) == "post-fail" })?["storage_mode"] as? String == "vault_data_protection")

        // Run 2 (helper recovered): BOTH resume cleanly using their preserved checkpoints!
        let run2 = try await engine.migrate(plugins: [.claudeCode], deleteLegacy: true)
        let preResumed = run2.migrated.first(where: { $0.objectValue?["provider_id"]?.stringValue == "pre-fail" })?.objectValue
        #expect(preResumed?["deleted_legacy"]?.boolValue == true)
        #expect(preResumed?["repaired_settings"]?.boolValue == true)
        let postCleaned = run2.migrated.first(where: { $0.objectValue?["provider_id"]?.stringValue == "post-fail" })?.objectValue
        #expect(postCleaned?["deleted_legacy"]?.boolValue == true)
        #expect(postCleaned?["completed_legacy_cleanup"]?.boolValue == true)

        let afterRun2Secrets = state.lock.withLock { state.secrets }
        #expect(afterRun2Secrets.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: checkpointURL.path))

        let docAfterRun2 = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
        let providersAfterRun2 = try #require(docAfterRun2["providers"] as? [[String: Any]])
        #expect(providersAfterRun2.first(where: { ($0["id"] as? String) == "pre-fail" })?["storage_mode"] as? String == "vault_data_protection")

        // Run 3: Both are now fully migrated with no pending checkpoints -> cleanly skipped as `already_in_vault`.
        let run3 = try await engine.migrate(plugins: [.claudeCode], deleteLegacy: true)
        #expect(run3.migrated.isEmpty)
        #expect(run3.skipped.count == 2)
        for item in run3.skipped {
            #expect(item.objectValue?["reason"]?.stringValue == "already_in_vault")
        }
    }

    // MARK: - R23 (Fault Injection): Malformed Helper `{}` Reply & Unreadable Index Preserve Checkpoint for Resume

    @Test
    func migrationPreservesCheckpointOnMalformedHelperReplyAndUnreadableIndexAndResumesAfterRecovery() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r23-fault-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let metadataStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metadataStore.fileURL.path)
            try? FileManager.default.removeItem(at: root)
        }

        let keychain = VaultKeychainClient.inMemory()
        let settingsURL = root.appendingPathComponent("settings.json")
        let checkpointURL = root.appendingPathComponent("pending.json")

        let replyFile = root.appendingPathComponent("helper-reply.json")
        let mockHelper = root.appendingPathComponent("mock-vault")
        try Data("""
        #!/bin/sh
        cat '\(replyFile.path)'
        exit 0
        """.utf8).write(to: mockHelper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockHelper.path)
        let liveClient = VaultHelperClient.makeLive(binaryURL: { mockHelper }, metadataStore: { metadataStore })

        let providers: [[String: Any]] = [
            ["id": "malformed-reply", "name": "Malformed", "base_url": "https://mal.example/v1", "auth_kind": "api_key"],
            ["id": "unreadable-idx", "name": "Unreadable", "base_url": "https://unr.example/v1", "auth_kind": "api_key"],
        ]
        try JSONSerialization.data(withJSONObject: ["providers": providers], options: [.sortedKeys]).write(to: settingsURL)

        final class LegacyBox: @unchecked Sendable {
            let lock = NSLock()
            var secrets: [String: String] = [
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "malformed-reply"): "sk-mal-A",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "unreadable-idx"): "sk-unr-A",
            ]
            var lockIndexOnStore = true
        }
        let box = LegacyBox()

        // Case 1: Helper exits 0 with `{}` on Run 1; `unreadable-idx` makes `providers.json` unreadable right after store!
        try Data("{}".utf8).write(to: replyFile)

        let engine = VaultMigrationEngine(
            settingsURLForPlugin: { _ in settingsURL },
            metadataForProvider: { p, id in try metadataStore.metadataThrowing(pluginID: p, providerID: id) },
            verifyVaultExists: { p, id, url, auth, rev in
                try await liveClient.existsWithRevision(p, id, url, auth, rev)
            },
            storeVaultSecret: { p, id, url, auth, secret in
                let committed = try await metadataStore.storeSecretAtomically(
                    record: .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth, secret: secret),
                    reason: "migrate",
                    keychain: keychain,
                    ifAbsent: true
                )
                if id == "unreadable-idx", box.lock.withLock({ box.lockIndexOnStore }) {
                    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: metadataStore.fileURL.path)
                }
                return committed
            },
            removeVaultSecretIfRevision: { p, id, rev in
                do {
                    try await metadataStore.removeSecretAtomically(pluginID: p, providerID: id, reason: "rb", keychain: keychain, expectedRevision: rev)
                    return true
                } catch VaultError.revisionMismatch {
                    return false
                }
            },
            readLegacySecret: { acc in box.lock.withLock { box.secrets[acc] } },
            deleteLegacySecret: { acc in
                box.lock.withLock { _ = box.secrets.removeValue(forKey: acc) }
                return errSecSuccess
            },
            checkpointFileURL: checkpointURL,
            logProgress: { _ in }
        )

        let run1 = try await engine.migrate(plugins: [.claudeCode], deleteLegacy: true)
        #expect(run1.migrated.isEmpty)
        #expect(run1.skipped.count == 2)
        for id in ["malformed-reply", "unreadable-idx"] {
            let reason = run1.skipped.first(where: { $0.objectValue?["provider_id"]?.stringValue == id })?.objectValue?["reason"]?.stringValue
            #expect(reason == "vault_verification_failed")
        }
        // Checkpoints preserved, settings untouched, both legacy secrets intact!
        #expect(FileManager.default.fileExists(atPath: checkpointURL.path))
        #expect(box.lock.withLock { box.secrets.count } == 2)

        // Recover BOTH helper reply AND index readability, then retry!
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metadataStore.fileURL.path)
        try Data(#"{"exists":true,"metadata_matches":true}"#.utf8).write(to: replyFile)
        box.lock.withLock { box.lockIndexOnStore = false }

        let run2 = try await engine.migrate(plugins: [.claudeCode], deleteLegacy: true)
        #expect(run2.migrated.count == 2)
        #expect(run2.skipped.isEmpty)
        #expect(box.lock.withLock { box.secrets.isEmpty })
        #expect(!FileManager.default.fileExists(atPath: checkpointURL.path))
    }

    // MARK: - R62: Legacy Delete/Read Failure Keeps Checkpoint for Retry, Rotation Never Claims Cleanup Complete, Text Summary Warns

    @Test
    func legacyDeleteAndReadFailuresRemainRetryableAndRotationNeverClaimsCompletedCleanup() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r62-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let metadataStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
        let keychain = VaultKeychainClient.inMemory()
        let settingsURL = root.appendingPathComponent("settings.json")
        let checkpointURL = root.appendingPathComponent("pending.json")

        let providers: [[String: Any]] = [
            ["id": "fresh-del-fail", "name": "FreshDelFail", "base_url": "https://fdel.example/v1", "auth_kind": "api_key"],
            ["id": "deferred-del-fail", "name": "DefDelFail", "base_url": "https://ddel.example/v1", "auth_kind": "api_key"],
            ["id": "deferred-read-fail", "name": "DefReadFail", "base_url": "https://dread.example/v1", "auth_kind": "api_key"],
            ["id": "deferred-rotated", "name": "DefRotated", "base_url": "https://drot.example/v1", "auth_kind": "api_key"],
        ]
        try JSONSerialization.data(withJSONObject: ["providers": providers], options: [.sortedKeys]).write(to: settingsURL)

        final class MockKeychainState: @unchecked Sendable {
            let lock = NSLock()
            var secrets: [String: String] = [
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "fresh-del-fail"): "sk-fdel-A",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "deferred-del-fail"): "sk-ddel-A",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "deferred-read-fail"): "sk-dread-A",
                VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "deferred-rotated"): "sk-drot-A",
            ]
            var verifyCalls: [String: Int] = [:]
            var deleteAttempts: [String: Int] = [:]
            var failReadForAccounts: Set<String> = []
        }
        let state = MockKeychainState()

        let engine = VaultMigrationEngine(
            settingsURLForPlugin: { _ in settingsURL },
            metadataForProvider: { p, id in try metadataStore.metadataThrowing(pluginID: p, providerID: id) },
            verifyVaultExists: { p, id, url, auth, expectedRev in
                let n = state.lock.withLock { () -> Int in
                    let next = (state.verifyCalls[id] ?? 0) + 1
                    state.verifyCalls[id] = next
                    return next
                }
                // Force deferred cleanup path for the three `deferred-*` providers on Run 1's post-merge check (call #2).
                if id.hasPrefix("deferred-") && n == 2 {
                    throw VaultError.processFailure("transient post-merge verify error")
                }
                guard keychain.exists(p, id),
                      let meta = try metadataStore.metadataThrowing(pluginID: p, providerID: id),
                      (try? VaultLaunchSpec.normalizedBaseURLString(meta.allowedBaseUrl)) == url,
                      meta.authHeader == auth else {
                    return false
                }
                return expectedRev == nil || meta.revision == expectedRev
            },
            storeVaultSecret: { p, id, url, auth, secret in
                try await metadataStore.storeSecretAtomically(
                    record: .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth, secret: secret),
                    reason: "migrate",
                    keychain: keychain,
                    ifAbsent: true
                )
            },
            removeVaultSecretIfRevision: { p, id, rev in
                do {
                    try await metadataStore.removeSecretAtomically(pluginID: p, providerID: id, reason: "rb", keychain: keychain, expectedRevision: rev)
                    return true
                } catch VaultError.revisionMismatch {
                    return false
                }
            },
            readLegacySecret: { acc in state.lock.withLock { state.secrets[acc] } },
            readLegacySecretResult: { acc in
                state.lock.withLock {
                    if state.failReadForAccounts.contains(acc) {
                        return .failed(errSecInteractionNotAllowed)
                    }
                    if let val = state.secrets[acc] {
                        return .found(val)
                    }
                    return .notFound
                }
            },
            deleteLegacySecret: { acc in
                state.lock.withLock {
                    let count = (state.deleteAttempts[acc] ?? 0) + 1
                    state.deleteAttempts[acc] = count
                    // Fail first delete attempt on `fresh-del-fail` & `deferred-del-fail` with -25308!
                    if (acc.hasSuffix("fresh-del-fail") || acc.hasSuffix("deferred-del-fail")) && count == 1 {
                        return errSecInteractionNotAllowed
                    }
                    guard state.secrets.removeValue(forKey: acc) != nil else {
                        return errSecItemNotFound
                    }
                    return errSecSuccess
                }
            },
            checkpointFileURL: checkpointURL,
            logProgress: { _ in }
        )

        // Run 1:
        // - `fresh-del-fail`: Vault & settings updated, delete fails with -25308 -> checkpoint KEPT!
        // - `deferred-*`: post-merge verify throws -> checkpoint KEPT!
        let run1 = try await engine.migrate(plugins: [.claudeCode], deleteLegacy: true)
        #expect(run1.migrated.count == 4)
        let fdel1 = run1.migrated.first(where: { $0.objectValue?["provider_id"]?.stringValue == "fresh-del-fail" })?.objectValue
        #expect(fdel1?["deleted_legacy"]?.boolValue == false)
        #expect(fdel1?["legacy_delete_error"]?.stringValue == "OSStatus -25308")
        #expect(VaultMigrateCommand.formatTextSummary(run1).contains("Warning:"))
        #expect(FileManager.default.fileExists(atPath: checkpointURL.path))

        // Prepare Run 2:
        // - `fresh-del-fail`: delete now succeeds!
        // - `deferred-del-fail`: delete fails with -25308 (1st delete attempt) -> MUST keep checkpoint & NOT claim completed_legacy_cleanup!
        // - `deferred-read-fail`: Keychain read returns -25308 -> MUST keep checkpoint (NOT treat as absent)!
        // - `deferred-rotated`: legacy rotated to B -> MUST protect B, retire checkpoint, & NOT claim completed_legacy_cleanup!
        state.lock.withLock {
            state.failReadForAccounts.insert(VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "deferred-read-fail"))
            state.secrets[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "deferred-rotated")] = "sk-drot-B-new"
        }

        let run2 = try await engine.migrate(plugins: [.claudeCode], deleteLegacy: true)
        let fdel2 = run2.migrated.first(where: { $0.objectValue?["provider_id"]?.stringValue == "fresh-del-fail" })?.objectValue
        #expect(fdel2?["deleted_legacy"]?.boolValue == true)
        #expect(fdel2?["completed_legacy_cleanup"]?.boolValue == true)

        let ddel2 = run2.skipped.first(where: { $0.objectValue?["provider_id"]?.stringValue == "deferred-del-fail" })?.objectValue
        #expect(ddel2?["reason"]?.stringValue == "legacy_delete_failed")
        #expect(ddel2?["deleted_legacy"]?.boolValue == false)
        #expect(ddel2?["legacy_delete_error"]?.stringValue == "OSStatus -25308")
        #expect(ddel2?["completed_legacy_cleanup"] == nil)

        let dread2 = run2.skipped.first(where: { $0.objectValue?["provider_id"]?.stringValue == "deferred-read-fail" })?.objectValue
        #expect(dread2?["reason"]?.stringValue == "legacy_delete_failed")
        #expect(dread2?["deleted_legacy"]?.boolValue == false)
        #expect(dread2?["completed_legacy_cleanup"] == nil)

        let drot2 = run2.skipped.first(where: { $0.objectValue?["provider_id"]?.stringValue == "deferred-rotated" })?.objectValue
        #expect(drot2?["reason"]?.stringValue == "legacy_secret_changed")
        #expect(drot2?["legacy_delete_skipped"]?.stringValue == "legacy_secret_changed")
        #expect(drot2?["completed_legacy_cleanup"] == nil)
        #expect(state.lock.withLock { state.secrets[VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "deferred-rotated")] } == "sk-drot-B-new")

        let summary2 = VaultMigrateCommand.formatTextSummary(run2)
        #expect(summary2.contains("Warning:"))
        #expect(summary2.contains("Note:"))

        // Run 3 (Keychain unlocked -> read & delete succeed): `deferred-del-fail` & `deferred-read-fail` BOTH complete cleanup!
        state.lock.withLock { state.failReadForAccounts.removeAll() }
        let run3 = try await engine.migrate(plugins: [.claudeCode], deleteLegacy: true)
        let cleanedIDs = Set(run3.migrated.compactMap { $0.objectValue?["provider_id"]?.stringValue })
        #expect(cleanedIDs == ["deferred-del-fail", "deferred-read-fail"])
        for item in run3.migrated {
            #expect(item.objectValue?["deleted_legacy"]?.boolValue == true)
            #expect(item.objectValue?["completed_legacy_cleanup"]?.boolValue == true)
        }
        // Only the protected rotated secret remains; checkpoint file is cleanly removed!
        #expect(state.lock.withLock { Array(state.secrets.keys) } == [
            VaultLaunchSpec.keychainAccount(pluginID: "claude-code", providerID: "deferred-rotated"),
        ])
        #expect(!FileManager.default.fileExists(atPath: checkpointURL.path))

        // Run 4: All 4 now skip cleanly as `already_in_vault`, and text summary has no warning/note!
        let run4 = try await engine.migrate(plugins: [.claudeCode], deleteLegacy: true)
        #expect(run4.migrated.isEmpty)
        #expect(run4.skipped.count == 4)
        for item in run4.skipped {
            #expect(item.objectValue?["reason"]?.stringValue == "already_in_vault")
        }
        #expect(VaultMigrateCommand.formatTextSummary(run4) == "Migrated 0 provider(s), skipped 4.")
    }

    // MARK: - R37 (0-Byte Truncated Index), R23 (Transient Keychain -25291), & R63 (Scoped Retry Command Hint)

    @Test
    func zeroByteIndexProtectsExistingVaultAndPreservesCheckpointAndKeychainUnavailableResumesAndRetryHintPreservesScope() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r37-23-63-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let metadataStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
        let keychain = VaultKeychainClient.inMemory()
        let settingsURL = root.appendingPathComponent("settings.json")
        let checkpointURL = root.appendingPathComponent("pending.json")

        // 1. R37: Independent Vault secret B exists, then `providers.json` is truncated to 0 bytes.
        //    Fresh migration MUST fail verification without calling store or overwriting B!
        let recordB = VaultProviderSecretRecord(
            pluginID: "codex",
            providerID: "or",
            allowedBaseUrl: "https://api.example/v1",
            authHeader: .authorizationBearer,
            secret: "sk-independent-B"
        )
        _ = try await metadataStore.storeSecretAtomically(record: recordB, reason: "independent", keychain: keychain)
        let savedIndexBytes = try Data(contentsOf: metadataStore.fileURL)
        try Data().write(to: metadataStore.fileURL, options: .atomic)

        try JSONSerialization.data(
            withJSONObject: ["providers": [["id": "or", "name": "OR", "base_url": "https://api.example/v1", "model": "m"]]],
            options: [.sortedKeys]
        ).write(to: settingsURL)

        final class CounterBox: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            func inc() { lock.withLock { count += 1 } }
            var value: Int { lock.withLock { count } }
        }
        let storeCalls = CounterBox()
        let zeroEngine = VaultMigrationEngine(
            settingsURLForPlugin: { _ in settingsURL },
            metadataForProvider: { p, id in try metadataStore.metadataThrowing(pluginID: p, providerID: id) },
            verifyVaultExists: { _, _, _, _, _ in true },
            storeVaultSecret: { p, id, url, auth, secret in
                storeCalls.inc()
                return try await metadataStore.storeSecretAtomically(
                    record: .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth, secret: secret),
                    reason: "migrate",
                    keychain: keychain,
                    ifAbsent: true
                )
            },
            removeVaultSecretIfRevision: { _, _, _ in false },
            readLegacySecret: { _ in "sk-legacy-A" },
            deleteLegacySecret: { _ in errSecSuccess },
            checkpointFileURL: checkpointURL,
            logProgress: { _ in }
        )
        let zeroOutcome = try await zeroEngine.migrate(plugins: [.codex], deleteLegacy: false)
        #expect(zeroOutcome.migrated.isEmpty)
        #expect(zeroOutcome.skipped.first?.objectValue?["reason"]?.stringValue == "vault_verification_failed")
        #expect(storeCalls.value == 0)
        #expect(try await keychain.load("codex", "or", "verify").secret == "sk-independent-B")
        #expect(try Data(contentsOf: metadataStore.fileURL).isEmpty)

        // 1b. R37 (post-store 0-byte read): truncate `providers.json` to 0 bytes right after store commits
        //     -> MUST report `vault_verification_failed`, preserve checkpoint, and resume cleanly once restored!
        try savedIndexBytes.write(to: metadataStore.fileURL, options: .atomic)
        try JSONSerialization.data(
            withJSONObject: ["providers": [["id": "p-zero-verify", "name": "ZV", "base_url": "https://zv.example/v1", "model": "m"]]],
            options: [.sortedKeys]
        ).write(to: settingsURL)
        final class ZeroVerifyState: @unchecked Sendable {
            let lock = NSLock()
            var savedPostStoreBytes: Data?
            var truncateOnce = true
        }
        let zvState = ZeroVerifyState()
        let zvEngine = VaultMigrationEngine(
            settingsURLForPlugin: { _ in settingsURL },
            metadataForProvider: { p, id in try metadataStore.metadataThrowing(pluginID: p, providerID: id) },
            verifyVaultExists: { p, id, url, auth, rev in
                guard try keychain.existsThrowing(p, id),
                      let meta = try metadataStore.metadataThrowing(pluginID: p, providerID: id),
                      (try? VaultLaunchSpec.normalizedBaseURLString(meta.allowedBaseUrl)) == url,
                      meta.authHeader == auth else {
                    return false
                }
                return rev == nil || meta.revision == rev
            },
            storeVaultSecret: { p, id, url, auth, secret in
                let committed = try await metadataStore.storeSecretAtomically(
                    record: .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth, secret: secret),
                    reason: "migrate",
                    keychain: keychain,
                    ifAbsent: true
                )
                if zvState.lock.withLock({ zvState.truncateOnce }) {
                    let goodBytes = try Data(contentsOf: metadataStore.fileURL)
                    zvState.lock.withLock {
                        zvState.savedPostStoreBytes = goodBytes
                        zvState.truncateOnce = false
                    }
                    try Data().write(to: metadataStore.fileURL, options: .atomic)
                }
                return committed
            },
            removeVaultSecretIfRevision: { _, _, _ in false },
            readLegacySecret: { _ in "sk-zv-A" },
            deleteLegacySecret: { _ in errSecSuccess },
            checkpointFileURL: checkpointURL,
            logProgress: { _ in }
        )
        let zvRun1 = try await zvEngine.migrate(plugins: [.codex], deleteLegacy: false)
        #expect(zvRun1.migrated.isEmpty)
        #expect(zvRun1.skipped.first?.objectValue?["reason"]?.stringValue == "vault_verification_failed")
        #expect(FileManager.default.fileExists(atPath: checkpointURL.path))
        // Restore committed index bytes and retry -> resumes cleanly using preserved checkpoint!
        try (try #require(zvState.lock.withLock { zvState.savedPostStoreBytes })).write(to: metadataStore.fileURL, options: .atomic)
        let zvRun2 = try await zvEngine.migrate(plugins: [.codex], deleteLegacy: false)
        #expect(zvRun2.migrated.count == 1)
        #expect(zvRun2.migrated.first?.objectValue?["repaired_settings"]?.boolValue == true)
        #expect(!FileManager.default.fileExists(atPath: checkpointURL.path))

        // Restore valid index for clean R23 test below (with a fresh provider `p-kc`).
        try savedIndexBytes.write(to: metadataStore.fileURL, options: .atomic)
        try JSONSerialization.data(
            withJSONObject: ["providers": [
                ["id": "p-kc-pre", "name": "Pre", "base_url": "https://pre.example/v1", "model": "m"],
                ["id": "p-kc-post", "name": "Post", "base_url": "https://post.example/v1", "model": "m"],
                ["id": "p-kc-missing", "name": "Missing", "base_url": "https://miss.example/v1", "model": "m"],
            ]],
            options: [.sortedKeys]
        ).write(to: settingsURL)

        final class KCState: @unchecked Sendable {
            let lock = NSLock()
            var secrets: [String: String] = [
                VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "p-kc-pre"): "sk-pre",
                VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "p-kc-post"): "sk-post",
                VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "p-kc-missing"): "sk-miss",
            ]
            var verifyCalls: [String: Int] = [:]
        }
        let kcState = KCState()

        // 2. R23: `errSecNotAvailable` (-25291) at pre-merge AND post-merge preserves checkpoint & recovers on retry;
        //    confirmed `errSecItemNotFound` (`false`) retires stale checkpoint as `vault_binding_conflict`!
        let kcEngine = VaultMigrationEngine(
            settingsURLForPlugin: { _ in settingsURL },
            metadataForProvider: { p, id in try metadataStore.metadataThrowing(pluginID: p, providerID: id) },
            verifyVaultExists: { p, id, url, auth, rev in
                let callNum = kcState.lock.withLock { () -> Int in
                    let n = (kcState.verifyCalls[id] ?? 0) + 1
                    kcState.verifyCalls[id] = n
                    return n
                }
                if id == "p-kc-pre" && callNum == 1 {
                    throw VaultError.keychainFailure(errSecNotAvailable)
                }
                if id == "p-kc-post" && callNum == 2 {
                    throw VaultError.keychainFailure(errSecNotAvailable)
                }
                if id == "p-kc-missing" {
                    return false
                }
                guard try keychain.existsThrowing(p, id),
                      let meta = try metadataStore.metadataThrowing(pluginID: p, providerID: id),
                      (try? VaultLaunchSpec.normalizedBaseURLString(meta.allowedBaseUrl)) == url,
                      meta.authHeader == auth else {
                    return false
                }
                return rev == nil || meta.revision == rev
            },
            storeVaultSecret: { p, id, url, auth, secret in
                try await metadataStore.storeSecretAtomically(
                    record: .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth, secret: secret),
                    reason: "migrate",
                    keychain: keychain,
                    ifAbsent: true
                )
            },
            removeVaultSecretIfRevision: { _, _, _ in false },
            readLegacySecret: { acc in kcState.lock.withLock { kcState.secrets[acc] } },
            deleteLegacySecret: { acc in
                kcState.lock.withLock { _ = kcState.secrets.removeValue(forKey: acc) }
                return errSecSuccess
            },
            checkpointFileURL: checkpointURL,
            logProgress: { _ in }
        )

        let r1 = try await kcEngine.migrate(plugins: [.codex], deleteLegacy: true)
        #expect(r1.skipped.first(where: { $0.objectValue?["provider_id"]?.stringValue == "p-kc-pre" })?.objectValue?["reason"]?.stringValue == "vault_verification_failed")
        #expect(r1.skipped.first(where: { $0.objectValue?["provider_id"]?.stringValue == "p-kc-missing" })?.objectValue?["reason"]?.stringValue == "vault_binding_conflict")
        let postR1 = r1.migrated.first(where: { $0.objectValue?["provider_id"]?.stringValue == "p-kc-post" })?.objectValue
        #expect(postR1?["deleted_legacy"]?.boolValue == false)
        #expect(postR1?["legacy_delete_skipped"]?.stringValue == "vault_verification_failed")
        #expect(FileManager.default.fileExists(atPath: checkpointURL.path))

        let r2 = try await kcEngine.migrate(plugins: [.codex], deleteLegacy: true)
        let r2MigratedIDs = Set(r2.migrated.compactMap { $0.objectValue?["provider_id"]?.stringValue })
        #expect(r2MigratedIDs == ["p-kc-pre", "p-kc-post"])
        #expect(r2.skipped.first(where: { $0.objectValue?["provider_id"]?.stringValue == "p-kc-missing" })?.objectValue?["reason"]?.stringValue == "vault_binding_conflict")
        // Both transient-error providers completed & cleaned up; missing provider's legacy secret stayed protected!
        #expect(kcState.lock.withLock { Array(kcState.secrets.keys) } == [
            VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "p-kc-missing"),
        ])

        // 3. R63: `formatTextSummary` preserves exact caller scope (`--plugin` & `--delete-legacy`) across all 4 combinations!
        let retryableOutcome = VaultMigrationEngine.Outcome(
            migrated: [],
            skipped: [.object(["plugin_id": .string("codex"), "provider_id": .string("or"), "reason": .string("vault_verification_failed")])]
        )
        let sNoPluginKeep = VaultMigrateCommand.formatTextSummary(retryableOutcome, pluginFilter: nil, deleteLegacy: false)
        #expect(sNoPluginKeep.contains("`ctrlx vault migrate`"))
        #expect(!sNoPluginKeep.contains("--delete-legacy"))
        #expect(!sNoPluginKeep.contains("--plugin"))

        let sCodexKeep = VaultMigrateCommand.formatTextSummary(retryableOutcome, pluginFilter: "codex", deleteLegacy: false)
        #expect(sCodexKeep.contains("`ctrlx vault migrate --plugin codex`"))
        #expect(!sCodexKeep.contains("--delete-legacy"))

        let sNoPluginDel = VaultMigrateCommand.formatTextSummary(retryableOutcome, pluginFilter: nil, deleteLegacy: true)
        #expect(sNoPluginDel.contains("`ctrlx vault migrate --delete-legacy`"))
        #expect(!sNoPluginDel.contains("--plugin"))

        let sCodexDel = VaultMigrateCommand.formatTextSummary(retryableOutcome, pluginFilter: "codex", deleteLegacy: true)
        #expect(sCodexDel.contains("`ctrlx vault migrate --plugin codex --delete-legacy`"))
    }

    // MARK: - D01: Independent Provider & Model Policy Flags on `ctrlx agent fork start`

    @Test
    func agentForkStartCommandDecouplesProviderAndModelPolicyFlags() throws {
        let reqID = UUID().uuidString
        let convID = UUID().uuidString

        // 1. `--provider openai:c2 --default-configuration` expresses BOTH independently
        //    without blindly injecting `model_policy` (preserving R05 plugin compatibility).
        let providerDefault = try #require(CtrlxCLI.parseAsRoot([
            "agent", "fork", "start",
            "--request-id", reqID,
            "--conversation", convID,
            "--provider", "openai:c2",
            "--default-configuration",
        ]) as? AgentForkStartCommand)
        let pDefault = try providerDefault.parameters()
        #expect(pDefault["provider"]?.stringValue == "openai:c2")
        #expect(pDefault["default_configuration"]?.boolValue == true)
        #expect(pDefault["model_policy"] == nil)
        #expect(pDefault["inherit_configuration"]?.boolValue == false)

        // 2. `--provider openai:c2` alone leaves `model_policy` to Host plugin resolution (R05).
        let providerInherit = try #require(CtrlxCLI.parseAsRoot([
            "agent", "fork", "start",
            "--request-id", reqID,
            "--conversation", convID,
            "--provider", "openai:c2",
        ]) as? AgentForkStartCommand)
        let pInherit = try providerInherit.parameters()
        #expect(pInherit["provider"]?.stringValue == "openai:c2")
        #expect(pInherit["model_policy"] == nil)
        #expect(pInherit["inherit_configuration"]?.boolValue == false)

        // 2b. `--default-configuration` alone omits `model_policy` so Traex/Antigravity/Pi stay compatible.
        let defaultOnly = try #require(CtrlxCLI.parseAsRoot([
            "agent", "fork", "start",
            "--request-id", reqID,
            "--conversation", convID,
            "--default-configuration",
        ]) as? AgentForkStartCommand)
        let pDefaultOnly = try defaultOnly.parameters()
        #expect(pDefaultOnly["default_configuration"]?.boolValue == true)
        #expect(pDefaultOnly["model_policy"] == nil)
        #expect(pDefaultOnly["inherit_configuration"]?.boolValue == false)

        // 3. `--provider openai:c2 --model gpt-5.4 --effort high` uses `custom`.
        let customModel = try #require(CtrlxCLI.parseAsRoot([
            "agent", "fork", "start",
            "--request-id", reqID,
            "--conversation", convID,
            "--provider", "openai:c2",
            "--model", "gpt-5.4",
            "--effort", "high",
        ]) as? AgentForkStartCommand)
        let pCustom = try customModel.parameters()
        #expect(pCustom["model_policy"]?.stringValue == "custom")
        #expect(pCustom["model"]?.stringValue == "gpt-5.4")
        #expect(pCustom["effort"]?.stringValue == "high")

        // 4. `--effort xhigh` without `--model` uses `inherit_source` + `effort`.
        let effortOnly = try #require(CtrlxCLI.parseAsRoot([
            "agent", "fork", "start",
            "--request-id", reqID,
            "--conversation", convID,
            "--provider", "openai:c2",
            "--effort", "xhigh",
        ]) as? AgentForkStartCommand)
        let pEffort = try effortOnly.parameters()
        #expect(pEffort["model_policy"]?.stringValue == "inherit_source")
        #expect(pEffort["model"] == nil)
        #expect(pEffort["effort"]?.stringValue == "xhigh")

        // 5. Rejects conflicting `--default-configuration --model ...` and `--context --model ...`.
        let conflictDefaultModel = try #require(CtrlxCLI.parseAsRoot([
            "agent", "fork", "start",
            "--request-id", reqID,
            "--conversation", convID,
            "--default-configuration",
            "--model", "gpt-5.4",
        ]) as? AgentForkStartCommand)
        #expect(throws: Error.self) { _ = try conflictDefaultModel.parameters() }

        let conflictContextEffort = try #require(CtrlxCLI.parseAsRoot([
            "agent", "fork", "start",
            "--request-id", reqID,
            "--conversation", convID,
            "--context",
            "--effort", "high",
        ]) as? AgentForkStartCommand)
        #expect(throws: Error.self) { _ = try conflictContextEffort.parameters() }

        // 6. R15: Explicit `--target-agent` forwards model policy / default-configuration to Host
        //    so same-type native Fork (e.g. `--target-agent codex`) works identically to omitting it,
        //    while bare `--target-agent` omits `inherit_configuration` for Host adjudication.
        let sameTargetDefault = try #require(CtrlxCLI.parseAsRoot([
            "agent", "fork", "start",
            "--request-id", reqID,
            "--conversation", convID,
            "--target-agent", "codex",
            "--provider", "openai:c2",
            "--default-configuration",
        ]) as? AgentForkStartCommand)
        let pTargetDefault = try sameTargetDefault.parameters()
        #expect(pTargetDefault["target_agent"]?.stringValue == "codex")
        #expect(pTargetDefault["provider"]?.stringValue == "openai:c2")
        #expect(pTargetDefault["default_configuration"]?.boolValue == true)
        #expect(pTargetDefault["inherit_configuration"]?.boolValue == false)

        let sameTargetModel = try #require(CtrlxCLI.parseAsRoot([
            "agent", "fork", "start",
            "--request-id", reqID,
            "--conversation", convID,
            "--target-agent", "codex",
            "--model", "gpt-5.4",
            "--effort", "high",
        ]) as? AgentForkStartCommand)
        let pTargetModel = try sameTargetModel.parameters()
        #expect(pTargetModel["target_agent"]?.stringValue == "codex")
        #expect(pTargetModel["model_policy"]?.stringValue == "custom")
        #expect(pTargetModel["model"]?.stringValue == "gpt-5.4")
        #expect(pTargetModel["effort"]?.stringValue == "high")
        #expect(pTargetModel["inherit_configuration"]?.boolValue == false)

        let bareTargetAgent = try #require(CtrlxCLI.parseAsRoot([
            "agent", "fork", "start",
            "--request-id", reqID,
            "--conversation", convID,
            "--target-agent", "codex",
        ]) as? AgentForkStartCommand)
        let pBareTarget = try bareTargetAgent.parameters()
        #expect(pBareTarget["target_agent"]?.stringValue == "codex")
        #expect(pBareTarget["inherit_configuration"] == nil)
    }

    // MARK: - Antigravity CLI Account, Agent Run & Legacy Gemini Migration (D01, D02, D03, D04)

    @Test("Antigravity account use clears both default_provider_id and legacy native_authentication (D02)")
    func antigravityAccountUseClearsLegacyNativeAuth() throws {
        let root = try makeTempDir("cx-cli-agy-use")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
        let g1 = try registry.allocateAccount(pluginID: "antigravity", alias: "Work")
        try registry.registerAccount(g1)

        let settingsURL = root.appendingPathComponent("settings.json")
        try Data(#"{"command_path":"agy","default_provider_id":"gw","native_authentication":"gemini"}"#.utf8).write(to: settingsURL)

        let resolved = try AccountUseCommand.setGlobalDefault(
            pluginID: "antigravity",
            target: "Work",
            registry: registry,
            settingsURL: settingsURL
        )
        #expect(resolved.providerID == "google:g1")
        let updated = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
        #expect(updated["default_provider_id"] == nil)
        #expect(updated["native_authentication"] == nil)
        #expect(updated["command_path"] as? String == "agy")
    }

    @Test("Antigravity agent run plans managed Google, Default, ADC and Tier-3 Vault launches and rejects passthrough conflicts (D01/D02/D03)")
    func antigravityAgentRunLaunchPlans() throws {
        let root = try makeTempDir("cx-cli-agy-run")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
        let g1 = try registry.allocateAccount(pluginID: "antigravity", alias: "Work")
        try registry.registerAccount(g1)
        let helper = root.appendingPathComponent("CtrlXVault")

        // 1. Managed subscription g1 verifies isolation, prepends --gemini_dir + --no-server, scrubs API keys.
        let g1Sel = try AgentRunCommand.resolveLaunchSelection(
            plugin: .antigravity,
            explicitAccount: "Work",
            explicitProvider: nil,
            workingDirectory: root.path,
            pluginSettings: nil,
            registry: registry
        )
        guard case let .subscription(g1Sub) = g1Sel else {
            Issue.record("Expected subscription selection")
            return
        }
        var verifiedExecutable: String?
        let g1Plan = try AgentRunCommand.planSubscriptionLaunch(
            plugin: .antigravity,
            resolved: g1Sub,
            cliExecutable: "/fixture/agy",
            extraArgs: ["--mode", "plan"],
            inheritedEnv: ["GEMINI_API_KEY": "leaked", "GOOGLE_API_KEY": "leaked2", "AGY_ADC_AUTH": "true"],
            verifyAntigravityIsolation: { exec, _ in verifiedExecutable = exec }
        )
        #expect(verifiedExecutable == "/fixture/agy")
        #expect(g1Plan.arguments.prefix(3) == ["--gemini_dir", g1.path, "--no-server"])
        #expect(g1Plan.arguments.contains("--mode") && g1Plan.arguments.contains("plan"))
        #expect(g1Plan.environment["ANTIGRAVITY_GEMINI_DIR"] == g1.path)
        #expect(g1Plan.environment["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1")
        #expect(g1Plan.environment["GEMINI_API_KEY"] == nil)
        #expect(g1Plan.environment["GOOGLE_API_KEY"] == nil)
        #expect(g1Plan.environment["AGY_ADC_AUTH"] == nil)
        #expect(g1Plan.environment["CTRLX_AGENT_PROVIDER_ID"] == "google:g1")

        // Failed isolation probe blocks launch.
        #expect(throws: VaultError.self) {
            _ = try AgentRunCommand.planSubscriptionLaunch(
                plugin: .antigravity,
                resolved: g1Sub,
                cliExecutable: "/fixture/agy",
                extraArgs: [],
                inheritedEnv: [:],
                verifyAntigravityIsolation: { _, _ in throw VaultError.processFailure("unsupported") }
            )
        }

        // Conflicting passthrough --gemini_dir rejected (D03).
        #expect(throws: VaultError.self) {
            _ = try AgentRunCommand.planSubscriptionLaunch(
                plugin: .antigravity,
                resolved: g1Sub,
                cliExecutable: "/fixture/agy",
                extraArgs: ["--gemini_dir", "/tmp/evil"],
                inheritedEnv: [:],
                verifyAntigravityIsolation: { _, _ in }
            )
        }

        // 2. Legacy native_authentication == "adc" resolves to ADC and scrubs managed env vars.
        let adcSel = try AgentRunCommand.resolveLaunchSelection(
            plugin: .antigravity,
            explicitAccount: nil,
            explicitProvider: nil,
            workingDirectory: root.path,
            pluginSettings: ["native_authentication": "adc"],
            registry: registry
        )
        #expect(adcSel == .customProvider("adc"))
        let adcPlan = try AgentRunCommand.planCustomProviderLaunch(
            plugin: .antigravity,
            providerID: "adc",
            cliExecutable: "/fixture/agy",
            pluginSettings: nil,
            extraArgs: [],
            metadata: nil,
            inheritedEnv: ["ANTIGRAVITY_GEMINI_DIR": g1.path, "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1", "GEMINI_API_KEY": "leaked"],
            jsonErrorFormat: false,
            ensureCleanCodexAPI: { root },
            resolveVaultBinary: { helper },
            readLegacySecret: { _ in nil }
        )
        #expect(!adcPlan.usesVaultProxy)
        #expect(adcPlan.environment["AGY_ADC_AUTH"] == "true")
        #expect(adcPlan.environment["ANTIGRAVITY_GEMINI_DIR"] == nil)
        #expect(adcPlan.environment["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == nil)
        #expect(adcPlan.environment["GEMINI_API_KEY"] == nil)

        // 3. Tier-3 Vault custom Gemini API provider wraps in CtrlXVault proxy with customModelsConfig placeholder.
        let pluginSettings: [String: Any] = [
            "providers": [[
                "id": "gw",
                "name": "Gateway",
                "base_url": "https://gemini-gw.example",
                "model": "gemini-2.5-pro",
                "models": ["gemini-2.5-flash"],
                "environment_key": "GEMINI_API_KEY",
                "storage_mode": "vault_data_protection",
                "custom_models_enabled": true,
            ]],
        ]
        let meta = VaultProviderMetadata(
            pluginID: "antigravity",
            providerID: "gw",
            allowedBaseUrl: "https://gemini-gw.example",
            authHeader: .xGoogAPIKey
        )
        let vaultPlan = try AgentRunCommand.planCustomProviderLaunch(
            plugin: .antigravity,
            providerID: "gw",
            cliExecutable: "/fixture/agy",
            pluginSettings: pluginSettings,
            extraArgs: [],
            metadata: meta,
            inheritedEnv: ["ANTIGRAVITY_GEMINI_DIR": g1.path],
            jsonErrorFormat: true,
            ensureCleanCodexAPI: { root },
            resolveVaultBinary: { helper },
            readLegacySecret: { _ in nil }
        )
        #expect(vaultPlan.usesVaultProxy)
        #expect(vaultPlan.command == helper.path)
        #expect(vaultPlan.arguments.contains("--base-url-env") && vaultPlan.arguments.contains("GOOGLE_GEMINI_BASE_URL"))
        #expect(vaultPlan.arguments.contains("--env-key") && vaultPlan.arguments.contains("GEMINI_API_KEY"))
        #expect(vaultPlan.arguments.contains(where: { $0.contains("customModelsConfig") && $0.contains("gemini-api:\\/\\/gemini-2.5-pro") }))
        #expect(vaultPlan.environment["ANTIGRAVITY_GEMINI_DIR"] == nil)
    }

    @Test("D04: VaultMigrationEngine synthesizes legacy single Antigravity gemini key without providers[], guards concurrent conflict, and resumes checkpoints")
    func antigravityLegacyGeminiMigrationWithoutProvidersArray() async throws {
        let root = try makeTempDir("cx-cli-agy-mig")
        defer { try? FileManager.default.removeItem(at: root) }
        let settingsURL = root.appendingPathComponent("state/antigravity/settings.json")
        let checkpointURL = root.appendingPathComponent(".migrate-pending.json")
        try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Legacy settings file with NO providers[] array and native_authentication == "gemini".
        try Data(#"{"command_path":"agy","native_authentication":"gemini"}"#.utf8).write(to: settingsURL)

        final class MigrationState: @unchecked Sendable {
            private let lock = NSLock()
            var storedMeta: VaultProviderMetadata?
            var legacySecret: String? = "AIza-LEGACY-KEY-1"
            var deletedAccounts: [String] = []
            var rolledBackRevisions: [String] = []
            func withLock<T>(_ body: (MigrationState) -> T) -> T {
                lock.withLock { body(self) }
            }
        }
        let state = MigrationState()

        let engine = VaultMigrationEngine(
            settingsURLForPlugin: { _ in settingsURL },
            metadataForProvider: { _, _ in state.withLock { $0.storedMeta } },
            verifyVaultExists: { _, _, url, auth, rev in
                state.withLock { s in
                    guard let m = s.storedMeta else { return false }
                    return m.allowedBaseUrl == url && m.authHeader == auth && m.revision == rev
                }
            },
            storeVaultSecret: { pluginID, providerID, url, auth, _ in
                let m = VaultProviderMetadata(
                    pluginID: pluginID,
                    providerID: providerID,
                    allowedBaseUrl: url,
                    authHeader: auth,
                    revision: "rev-agy-1"
                )
                state.withLock { $0.storedMeta = m }
                return m
            },
            removeVaultSecretIfRevision: { _, _, rev in
                state.withLock { s in
                    s.rolledBackRevisions.append(rev)
                    if s.storedMeta?.revision == rev {
                        s.storedMeta = nil
                        return true
                    }
                    return false
                }
            },
            readLegacySecret: { _ in state.withLock { $0.legacySecret } },
            deleteLegacySecret: { account in
                state.withLock { s in
                    s.deletedAccounts.append(account)
                    s.legacySecret = nil
                }
                return errSecSuccess
            },
            checkpointFileURL: checkpointURL,
            logProgress: { _ in }
        )

        let outcome = try await engine.migrate(plugins: [ManagedAccountPlugin.antigravity], deleteLegacy: true)
        #expect(outcome.migrated.count == 1)
        #expect(outcome.skipped.isEmpty)
        #expect(state.withLock { $0.deletedAccounts } == ["agent-provider.antigravity.gemini"])
        let committedMeta = try #require(state.withLock { $0.storedMeta })
        #expect(committedMeta.allowedBaseUrl == "https://generativelanguage.googleapis.com")
        #expect(committedMeta.authHeader == .xGoogAPIKey)

        // settings.json now has synthesized "gemini" provider in providers[] and default_provider_id migrated!
        let savedData = try Data(contentsOf: settingsURL)
        let saved = try #require(try JSONSerialization.jsonObject(with: savedData) as? [String: Any])
        #expect(saved["default_provider_id"] as? String == "gemini")
        #expect(saved["native_authentication"] == nil)
        let providers = try #require(saved["providers"] as? [[String: Any]])
        #expect(providers.count == 1)
        #expect(providers[0]["id"] as? String == "gemini")
        #expect(providers[0]["base_url"] as? String == "https://generativelanguage.googleapis.com")
        #expect(providers[0]["storage_mode"] as? String == "vault_data_protection")
        #expect(!FileManager.default.fileExists(atPath: checkpointURL.path))

        // Concurrent conflict: while migrating a fresh legacy key (no providers[]), another writer adds
        // a custom "gemini" profile pointing to a different gateway -> CAS rollback preserves legacy secret!
        let settingsURL2 = root.appendingPathComponent("state/antigravity-conflict/settings.json")
        try FileManager.default.createDirectory(at: settingsURL2.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"command_path":"agy"}"#.utf8).write(to: settingsURL2)
        state.withLock { s in
            s.storedMeta = nil
            s.legacySecret = "AIza-LEGACY-KEY-2"
            s.deletedAccounts.removeAll()
            s.rolledBackRevisions.removeAll()
        }
        let conflictEngine = VaultMigrationEngine(
            settingsURLForPlugin: { _ in settingsURL2 },
            metadataForProvider: { _, _ in state.withLock { $0.storedMeta } },
            verifyVaultExists: { _, _, url, auth, rev in
                state.withLock { s in
                    guard let m = s.storedMeta else { return false }
                    return m.allowedBaseUrl == url && m.authHeader == auth && m.revision == rev
                }
            },
            storeVaultSecret: { pluginID, providerID, url, auth, _ in
                let m = VaultProviderMetadata(
                    pluginID: pluginID,
                    providerID: providerID,
                    allowedBaseUrl: url,
                    authHeader: auth,
                    revision: "rev-agy-conflict"
                )
                state.withLock { $0.storedMeta = m }
                // Simulate concurrent edit adding custom gateway under ID "gemini" during Touch ID.
                try Data(#"{"providers":[{"id":"gemini","name":"Custom GW","base_url":"https://other-gw.example","environment_key":"GEMINI_API_KEY"}]}"#.utf8)
                    .write(to: settingsURL2, options: .atomic)
                return m
            },
            removeVaultSecretIfRevision: { _, _, rev in
                state.withLock { s in
                    s.rolledBackRevisions.append(rev)
                    s.storedMeta = nil
                    return true
                }
            },
            readLegacySecret: { _ in state.withLock { $0.legacySecret } },
            deleteLegacySecret: { _ in Issue.record("Must never delete legacy secret on conflict"); return errSecSuccess },
            checkpointFileURL: checkpointURL,
            logProgress: { _ in }
        )
        let conflictOutcome = try await conflictEngine.migrate(plugins: [ManagedAccountPlugin.antigravity], deleteLegacy: true)
        #expect(conflictOutcome.migrated.isEmpty)
        #expect(conflictOutcome.skipped.count == 1)
        #expect(conflictOutcome.skipped[0].objectValue?["reason"]?.stringValue == "settings_changed_concurrently")
        #expect(state.withLock { $0.rolledBackRevisions } == ["rev-agy-conflict"])
        #expect(state.withLock { $0.legacySecret } == "AIza-LEGACY-KEY-2")
    }

    @Test("R06/R07/R08/R12: CLI merges Antigravity --settings safely, omits --gemini_dir on Default, emits 1.6+ standalone flags, enforces remote HTTPS, and reads command_path")
    func antigravityCLISettingsMergeStandaloneHTTPSAndCommandPath() throws {
        let root = try makeTempDir("cx-cli-r0612")
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("CtrlXVault")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
        let g1 = try registry.allocateAccount(pluginID: "antigravity", alias: "Work")
        try registry.registerAccount(g1)

        // R08: Explicit Default ("google") MUST NOT emit --gemini_dir, and MUST emit --no-server + agentViewOnStart:false + modelProvider:"" on 1.6+.
        let defaultSel = try AgentRunCommand.resolveLaunchSelection(
            plugin: .antigravity,
            explicitAccount: nil,
            explicitProvider: "google",
            workingDirectory: root.path,
            pluginSettings: nil,
            registry: registry
        )
        guard case let .subscription(defaultSub) = defaultSel else {
            Issue.record("Expected default subscription")
            return
        }
        let defaultPlan = try AgentRunCommand.planSubscriptionLaunch(
            plugin: .antigravity,
            resolved: defaultSub,
            cliExecutable: "/fixture/agy",
            extraArgs: ["--settings", #"{"altScreenMode":"never"}"#],
            inheritedEnv: [:],
            antigravityStandalone16Mode: true
        )
        #expect(!defaultPlan.arguments.contains("--gemini_dir"))
        #expect(defaultPlan.arguments.contains("--no-server"))
        let defSettingsArg = try #require(defaultPlan.arguments.first(where: { $0.hasPrefix("{") }))
        #expect(defSettingsArg.contains(#""altScreenMode":"never""#))
        #expect(defSettingsArg.contains(#""modelProvider":"""#))
        #expect(defSettingsArg.contains(#""agentViewOnStart":false"#))

        // R07/R08: Managed account merges display --settings AND emits --no-server + agentViewOnStart:false; 1.5.x omits standalone flags.
        let g1Sel = try AgentRunCommand.resolveLaunchSelection(
            plugin: .antigravity,
            explicitAccount: "g1",
            explicitProvider: nil,
            workingDirectory: root.path,
            pluginSettings: nil,
            registry: registry
        )
        guard case let .subscription(g1Sub) = g1Sel else {
            Issue.record("Expected g1 subscription")
            return
        }
        let g1Plan16 = try AgentRunCommand.planSubscriptionLaunch(
            plugin: .antigravity,
            resolved: g1Sub,
            cliExecutable: "/fixture/agy",
            extraArgs: ["--settings", #"{"showFeedbackSurvey":false}"#],
            inheritedEnv: [:],
            antigravityStandalone16Mode: true,
            verifyAntigravityIsolation: { _, _ in }
        )
        #expect(g1Plan16.arguments.prefix(3) == ["--gemini_dir", g1.path, "--no-server"])
        let g1SettingsArg = try #require(g1Plan16.arguments.first(where: { $0.hasPrefix("{") }))
        #expect(g1SettingsArg.contains(#""agentViewOnStart":false"#))
        #expect(g1SettingsArg.contains(#""modelProvider":"""#))
        #expect(g1SettingsArg.contains(#""showFeedbackSurvey":false"#))

        let g1Plan15 = try AgentRunCommand.planSubscriptionLaunch(
            plugin: .antigravity,
            resolved: g1Sub,
            cliExecutable: "/fixture/agy",
            extraArgs: [],
            inheritedEnv: [:],
            antigravityStandalone16Mode: false,
            verifyAntigravityIsolation: { _, _ in }
        )
        #expect(!g1Plan15.arguments.contains("--no-server"))
        #expect(!g1Plan15.arguments.contains(where: { $0.contains("agentViewOnStart") }))

        // R07: Malformed --settings JSON or agentViewOnStart:true rejected.
        #expect(throws: VaultError.self) {
            _ = try AgentRunCommand.planSubscriptionLaunch(
                plugin: .antigravity,
                resolved: g1Sub,
                cliExecutable: "/fixture/agy",
                extraArgs: ["--settings", "{not-json"],
                inheritedEnv: [:],
                verifyAntigravityIsolation: { _, _ in }
            )
        }
        #expect(throws: VaultError.self) {
            _ = try AgentRunCommand.planSubscriptionLaunch(
                plugin: .antigravity,
                resolved: g1Sub,
                cliExecutable: "/fixture/agy",
                extraArgs: ["--settings", #"{"agentViewOnStart":true}"#],
                inheritedEnv: [:],
                verifyAntigravityIsolation: { _, _ in }
            )
        }

        // R07/R08: Custom Vault provider merges user display --settings WITHOUT dropping modelProvider:"gemini" or customModelsConfig, and adds --no-server + agentViewOnStart:false.
        let pluginSettings: [String: Any] = [
            "providers": [
                [
                    "id": "gw",
                    "name": "Gateway",
                    "base_url": "https://gemini-gw.example",
                    "model": "gemini-2.5-pro",
                    "environment_key": "GEMINI_API_KEY",
                    "storage_mode": "vault_data_protection",
                    "custom_models_enabled": true,
                ],
                [
                    "id": "bad-http",
                    "name": "Bad Remote HTTP",
                    "base_url": "http://remote-gw.example",
                    "model": "gemini-2.5-pro",
                    "environment_key": "GEMINI_API_KEY",
                    "storage_mode": "legacy_login_keychain",
                ],
            ],
        ]
        let meta = VaultProviderMetadata(
            pluginID: "antigravity",
            providerID: "gw",
            allowedBaseUrl: "https://gemini-gw.example",
            authHeader: .xGoogAPIKey
        )
        let vaultPlan = try AgentRunCommand.planCustomProviderLaunch(
            plugin: .antigravity,
            providerID: "gw",
            cliExecutable: "/fixture/agy",
            pluginSettings: pluginSettings,
            extraArgs: ["--settings", #"{"altScreenMode":"never"}"#],
            metadata: meta,
            inheritedEnv: [:],
            jsonErrorFormat: false,
            antigravityStandalone16Mode: true,
            ensureCleanCodexAPI: { root },
            resolveVaultBinary: { helper },
            readLegacySecret: { _ in nil }
        )
        #expect(vaultPlan.arguments.contains("--no-server"))
        let vaultSettingsArg = try #require(vaultPlan.arguments.first(where: { $0.hasPrefix("{") }))
        #expect(vaultSettingsArg.contains(#""altScreenMode":"never""#))
        #expect(vaultSettingsArg.contains(#""modelProvider":"gemini""#))
        #expect(vaultSettingsArg.contains(#""agentViewOnStart":false"#))
        #expect(vaultSettingsArg.contains("customModelsConfig"))

        // R07/R08: ADC merges user --settings and emits --no-server + agentViewOnStart:false + modelProvider:"".
        let adcPlan = try AgentRunCommand.planCustomProviderLaunch(
            plugin: .antigravity,
            providerID: "adc",
            cliExecutable: "/fixture/agy",
            pluginSettings: nil,
            extraArgs: ["--settings", #"{"altScreenMode":"never"}"#],
            metadata: nil,
            inheritedEnv: [:],
            jsonErrorFormat: false,
            antigravityStandalone16Mode: true,
            ensureCleanCodexAPI: { root },
            resolveVaultBinary: { helper },
            readLegacySecret: { _ in nil }
        )
        #expect(adcPlan.arguments.contains("--no-server"))
        let adcSettingsArg = try #require(adcPlan.arguments.first(where: { $0.hasPrefix("{") }))
        #expect(adcSettingsArg.contains(#""altScreenMode":"never""#))
        #expect(adcSettingsArg.contains(#""modelProvider":"""#))
        #expect(adcSettingsArg.contains(#""agentViewOnStart":false"#))

        // R06: Non-loopback HTTP remote Gemini provider rejected even without Vault.
        #expect(throws: VaultError.self) {
            _ = try AgentRunCommand.planCustomProviderLaunch(
                plugin: .antigravity,
                providerID: "bad-http",
                cliExecutable: "/fixture/agy",
                pluginSettings: pluginSettings,
                extraArgs: [],
                metadata: nil,
                inheritedEnv: [:],
                jsonErrorFormat: false,
                ensureCleanCodexAPI: { root },
                resolveVaultBinary: { nil },
                readLegacySecret: { _ in "AIza-LOCAL" }
            )
        }

        // R05/R17 (CLI): Under a corrupt providers.json, Antigravity ADC bypasses Vault metadata
        // lookup and plans cleanly, while Gemini API & custom providers still fail closed.
        let corruptStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx-corrupt"))
        try FileManager.default.createDirectory(at: corruptStore.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{ invalid json".utf8).write(to: corruptStore.fileURL)
        let adcMeta = try AgentRunCommand.resolveCustomProviderMetadata(
            store: corruptStore,
            plugin: .antigravity,
            providerID: "adc"
        )
        #expect(adcMeta == nil)
        let adcUnderCorruptVault = try AgentRunCommand.planCustomProviderLaunch(
            plugin: .antigravity,
            providerID: "adc",
            cliExecutable: "/fixture/agy",
            pluginSettings: nil,
            extraArgs: [],
            metadata: adcMeta,
            inheritedEnv: [:],
            jsonErrorFormat: false,
            antigravityStandalone16Mode: true,
            ensureCleanCodexAPI: { root },
            resolveVaultBinary: { nil },
            readLegacySecret: { _ in nil }
        )
        #expect(adcUnderCorruptVault.environment["AGY_ADC_AUTH"] == "true")
        #expect(throws: VaultError.self) {
            _ = try AgentRunCommand.resolveCustomProviderMetadata(
                store: corruptStore,
                plugin: .antigravity,
                providerID: "gemini"
            )
        }
        #expect(throws: VaultError.self) {
            _ = try AgentRunCommand.resolveCustomProviderMetadata(
                store: corruptStore,
                plugin: .codex,
                providerID: "openrouter"
            )
        }

        // R04 (CLI): Implicit unconfigured `ctrlx agent run antigravity` strips inherited
        // managed-account markers while preserving native API key & ADC credentials.
        let implicitAgySel = try AgentRunCommand.resolveLaunchSelection(
            plugin: .antigravity,
            explicitAccount: nil,
            explicitProvider: nil,
            workingDirectory: root.path,
            pluginSettings: nil,
            registry: registry
        )
        guard case let .subscription(implicitAgySub) = implicitAgySel else {
            Issue.record("Expected implicit subscription fallback")
            return
        }
        #expect(!implicitAgySub.isExplicitOrConfigured)
        let implicitAgyPlan = try AgentRunCommand.planSubscriptionLaunch(
            plugin: .antigravity,
            resolved: implicitAgySub,
            cliExecutable: "/fixture/agy",
            extraArgs: [],
            inheritedEnv: [
                "CTRLX_AGENT_PROVIDER_ID": "google:g1",
                "ANTIGRAVITY_GEMINI_DIR": g1.path,
                ManagedAccountPlugin.antigravityForceFileTokenStorageKey: "1",
                "GEMINI_API_KEY": "native-key",
                "AGY_ADC_AUTH": "true",
            ],
            antigravityStandalone16Mode: true
        )
        // AC-5: Untouched bare `ctrlx agent run antigravity` now falls back to Official Google default:
        // scrubs stale managed isolation & conflicting API/ADC env, pins modelProvider:"", and sets google marker.
        #expect(implicitAgyPlan.environment["CTRLX_AGENT_PROVIDER_ID"] == "google")
        #expect(implicitAgyPlan.environment["ANTIGRAVITY_GEMINI_DIR"] == nil)
        #expect(implicitAgyPlan.environment[ManagedAccountPlugin.antigravityForceFileTokenStorageKey] == nil)
        #expect(implicitAgyPlan.environment["GEMINI_API_KEY"] == nil)
        #expect(implicitAgyPlan.environment["AGY_ADC_AUTH"] == nil)
        #expect(implicitAgyPlan.arguments.contains(where: { $0.contains(#""modelProvider":"""#) }))

        // R06 (CLI): Stale storage_mode="direct_loopback" with a non-loopback HTTP URL MUST be rejected!
        let staleLoopbackSettings: [String: Any] = [
            "providers": [
                [
                    "id": "stale-local",
                    "name": "Stale Local",
                    "base_url": "http://remote-gw.example",
                    "model": "gemini-2.5-pro",
                    "environment_key": "GEMINI_API_KEY",
                    "storage_mode": "direct_loopback",
                ],
            ],
        ]
        #expect(throws: VaultError.self) {
            _ = try AgentRunCommand.planCustomProviderLaunch(
                plugin: .antigravity,
                providerID: "stale-local",
                cliExecutable: "/fixture/agy",
                pluginSettings: staleLoopbackSettings,
                extraArgs: [],
                metadata: nil,
                inheritedEnv: [:],
                jsonErrorFormat: false,
                ensureCleanCodexAPI: { root },
                resolveVaultBinary: { nil },
                readLegacySecret: { _ in "AIza-SHOULD-NOT-SEND-OVER-HTTP" }
            )
        }

        // R08 (CLI): Disabling standalone mode via --no-server=false / --server is rejected on 1.6+,
        // while positive variants deduplicate to a single canonical --no-server.
        for badFlag in ["--no-server=false", "--no-server=0", "--no_server=false", "--server", "--server=true", "--server=1"] {
            #expect(throws: VaultError.self) {
                _ = try AgentRunCommand.planSubscriptionLaunch(
                    plugin: .antigravity,
                    resolved: g1Sub,
                    cliExecutable: "/fixture/agy",
                    extraArgs: [badFlag],
                    inheritedEnv: [:],
                    antigravityStandalone16Mode: true,
                    verifyAntigravityIsolation: { _, _ in }
                )
            }
        }
        for okFlag in ["--no-server", "--no-server=true", "--no-server=1", "--server=false"] {
            let dedupPlan = try AgentRunCommand.planSubscriptionLaunch(
                plugin: .antigravity,
                resolved: g1Sub,
                cliExecutable: "/fixture/agy",
                extraArgs: [okFlag, "--mode", "plan"],
                inheritedEnv: [:],
                antigravityStandalone16Mode: true,
                verifyAntigravityIsolation: { _, _ in }
            )
            #expect(dedupPlan.arguments.filter { $0 == "--no-server" }.count == 1)
            #expect(!dedupPlan.arguments.contains(where: { $0.hasPrefix("--no-server=") || $0.hasPrefix("--server") }))
            #expect(dedupPlan.arguments.contains("plan"))
        }

        // R12: configuredCLICommand reads "command_path" (ignoring stale "command") across all 3 plugins.
        for plugin in ManagedAccountPlugin.allCases {
            #expect(AgentRunCommand.configuredCLICommand(
                plugin: plugin,
                pluginSettings: ["command_path": "/opt/custom/\(plugin.defaultCommand)", "command": "/wrong/path"]
            ) == "/opt/custom/\(plugin.defaultCommand)")
            #expect(AgentRunCommand.configuredCLICommand(
                plugin: plugin,
                pluginSettings: ["command_path": "  "]
            ) == plugin.defaultCommand)
        }
    }

    @Test
    func antigravityAccountAddSupportsNoUnifiedLoginFlagForFreeAccounts() async throws {
        let parsed = try CtrlxCLI.parseNormalized(["account", "add", "antigravity", "Gravtice", "--no-unified-login"])
        let add = try #require(parsed as? AccountAddCommand)
        #expect(add.pluginID == "antigravity")
        #expect(add.alias == "Gravtice")
        #expect(add.noUnifiedLogin)

        // Default Antigravity add (without flag) preserves normal unified login behavior.
        let defaultAdd = try #require(CtrlxCLI.parseNormalized(["account", "add", "antigravity", "Work"]) as? AccountAddCommand)
        #expect(!defaultAdd.noUnifiedLogin)

        // Other plugins reject --no-unified-login with a clear ValidationError.
        for plugin in ["codex", "claude-code"] {
            let badCmd = try #require(CtrlxCLI.parseNormalized(["account", "add", plugin, "work", "--no-unified-login"]) as? AccountAddCommand)
            await #expect(throws: ValidationError.self) {
                try await badCmd.run()
            }
        }

        // Legacy consumer login resolution honors flag and explicit env AGY_UNIFIED_LOGIN=0/false/no/off.
        #expect(AccountAddCommand.shouldUseAntigravityLegacyConsumerLogin(plugin: .antigravity, noUnifiedLogin: true, environment: [:]))
        for disableValue in ["0", "false", "FALSE", "no", "off"] {
            #expect(AccountAddCommand.shouldUseAntigravityLegacyConsumerLogin(
                plugin: .antigravity,
                noUnifiedLogin: false,
                environment: [ManagedAccountPlugin.antigravityUnifiedLoginKey: disableValue]
            ))
        }
        #expect(!AccountAddCommand.shouldUseAntigravityLegacyConsumerLogin(plugin: .antigravity, noUnifiedLogin: false, environment: [:]))
        #expect(!AccountAddCommand.shouldUseAntigravityLegacyConsumerLogin(
            plugin: .codex,
            noUnifiedLogin: true,
            environment: [ManagedAccountPlugin.antigravityUnifiedLoginKey: "0"]
        ))

        // Login environment sets AGY_UNIFIED_LOGIN=0 only on legacy mode and scrubs API/ADC vars in both modes.
        let legacyEnv = AccountAddCommand.buildLoginEnvironment(
            plugin: .antigravity,
            configDirectoryPath: "/tmp/agy-g1",
            baseEnvironment: ["GEMINI_API_KEY": "secret", "AGY_ADC_AUTH": "true"],
            useAntigravityLegacyConsumerLogin: true
        )
        #expect(legacyEnv[ManagedAccountPlugin.antigravityUnifiedLoginKey] == "0")
        #expect(legacyEnv[ManagedAccountPlugin.antigravityForceFileTokenStorageKey] == "1")
        #expect(legacyEnv["ANTIGRAVITY_GEMINI_DIR"] == "/tmp/agy-g1")
        #expect(legacyEnv["GEMINI_API_KEY"] == nil)
        #expect(legacyEnv["AGY_ADC_AUTH"] == nil)

        let defaultEnv = AccountAddCommand.buildLoginEnvironment(
            plugin: .antigravity,
            configDirectoryPath: "/tmp/agy-g2",
            baseEnvironment: [ManagedAccountPlugin.antigravityUnifiedLoginKey: "1", "GEMINI_API_KEY": "secret"],
            useAntigravityLegacyConsumerLogin: false
        )
        #expect(defaultEnv[ManagedAccountPlugin.antigravityUnifiedLoginKey] == nil)
        #expect(defaultEnv[ManagedAccountPlugin.antigravityForceFileTokenStorageKey] == "1")
        #expect(defaultEnv["ANTIGRAVITY_GEMINI_DIR"] == "/tmp/agy-g2")
        #expect(defaultEnv["GEMINI_API_KEY"] == nil)

        // Failure message suggests --no-unified-login on default Antigravity login failure only.
        let defaultFail = AccountAddCommand.loginFailureMessage(
            plugin: .antigravity,
            exitCode: 1,
            usedAntigravityLegacyConsumerLogin: false
        )
        #expect(defaultFail.contains("--no-unified-login"))
        let legacyFail = AccountAddCommand.loginFailureMessage(
            plugin: .antigravity,
            exitCode: 1,
            usedAntigravityLegacyConsumerLogin: true
        )
        #expect(!legacyFail.contains("--no-unified-login"))
        let codexFail = AccountAddCommand.loginFailureMessage(
            plugin: .codex,
            exitCode: 1,
            usedAntigravityLegacyConsumerLogin: false
        )
        #expect(!codexFail.contains("--no-unified-login"))

        // R01: Offline `ctrlx agent run antigravity` passes target managed directory to isolation probe,
        // blocking a binary that leaks free-account runtime (no -unified-session) while still allowing
        // a paid unified directory (has -unified-session).
        let root = URL(fileURLWithPath: "/tmp/cx-agy-r01-cli-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
        let paidAcct = try registry.allocateAccount(pluginID: "antigravity", alias: "Paid")
        try registry.registerAccount(paidAcct)
        let paidAppDir = URL(fileURLWithPath: paidAcct.path).appendingPathComponent("antigravity-cli", isDirectory: true)
        try FileManager.default.createDirectory(at: paidAppDir, withIntermediateDirectories: true)
        try Data("1\n".utf8).write(to: paidAppDir.appendingPathComponent("antigravity-oauth-token-unified-session"))

        let freeAcct = try registry.allocateAccount(pluginID: "antigravity", alias: "Free")
        try registry.registerAccount(freeAcct)
        let freeAppDir = URL(fileURLWithPath: freeAcct.path).appendingPathComponent("antigravity-cli", isDirectory: true)
        try FileManager.default.createDirectory(at: freeAppDir, withIntermediateDirectories: true)
        try Data("{\"token\":\"free\"}\n".utf8).write(to: freeAppDir.appendingPathComponent("antigravity-oauth-token"))

        let leakingConsumerBin = root.appendingPathComponent("leaking-consumer-agy")
        try Data("""
        #!/bin/sh
        if [ "$1" = "--gemini_dir" ]; then DIR="$2"; shift 2; fi
        if [ "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = "1" ] && [ "$AGY_UNIFIED_LOGIN" = "0" ] && [ -d "$DIR/antigravity-cli/antigravity-oauth-token" ]; then
          printf 'Error: read %s/antigravity-cli/antigravity-oauth-token: is a directory\\n' "$DIR" >&2
          exit 1
        fi
        if [ "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = "1" ] && [ -f "$DIR/antigravity-cli/antigravity-oauth-token-unified-session" ] && [ -d "$DIR/antigravity-cli/antigravity-oauth-token-unified" ]; then
          printf 'Error: read %s/antigravity-cli/antigravity-oauth-token-unified: is a directory\\n' "$DIR" >&2
          exit 1
        fi
        printf 'Signed in as leaked@example.test.\\n'
        exit 0
        """.utf8).write(to: leakingConsumerBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: leakingConsumerBin.path)

        let paidSub = try registry.resolveLaunchTarget(
            pluginID: "antigravity",
            explicitSelector: paidAcct.providerID,
            explicitSelectorKind: .providerID,
            workingDirectory: root.path
        )
        let paidPlan = try AgentRunCommand.planSubscriptionLaunch(
            plugin: .antigravity,
            resolved: paidSub,
            cliExecutable: leakingConsumerBin.path,
            extraArgs: [],
            inheritedEnv: ["PATH": "/usr/bin:/bin"]
        )
        #expect(paidPlan.arguments.prefix(2) == ["--gemini_dir", paidAcct.path])

        let freeSub = try registry.resolveLaunchTarget(
            pluginID: "antigravity",
            explicitSelector: freeAcct.providerID,
            explicitSelectorKind: .providerID,
            workingDirectory: root.path
        )
        #expect(throws: VaultError.self) {
            _ = try AgentRunCommand.planSubscriptionLaunch(
                plugin: .antigravity,
                resolved: freeSub,
                cliExecutable: leakingConsumerBin.path,
                extraArgs: [],
                inheritedEnv: ["PATH": "/usr/bin:/bin"]
            )
        }
    }

    @Test
    func antigravityAccountAddInteractiveTTYFallbackAndCleanupGuards() async throws {
        // 1. Prompt gating matrix: ONLY Antigravity default login failure on interactive TTY without --json,
        //    excluding 0, 126/127 (exec/launch failure), and >= 128 (signal exits such as SIGHUP/SIGINT/SIGKILL/SIGTERM).
        #expect(AccountAddCommand.shouldPromptForAntigravityLegacyFallback(
            plugin: .antigravity, exitCode: 1, usedLegacyConsumerLogin: false,
            jsonOutput: false, stdinIsTTY: true, stderrIsTTY: true
        ))
        for blockedCode in [Int32(0), 126, 127, 129, 130, 137, 143] {
            #expect(!AccountAddCommand.shouldPromptForAntigravityLegacyFallback(
                plugin: .antigravity, exitCode: blockedCode, usedLegacyConsumerLogin: false,
                jsonOutput: false, stdinIsTTY: true, stderrIsTTY: true
            ))
        }
        #expect(!AccountAddCommand.shouldPromptForAntigravityLegacyFallback(
            plugin: .antigravity, exitCode: 1, usedLegacyConsumerLogin: true,
            jsonOutput: false, stdinIsTTY: true, stderrIsTTY: true
        ))
        #expect(!AccountAddCommand.shouldPromptForAntigravityLegacyFallback(
            plugin: .antigravity, exitCode: 1, usedLegacyConsumerLogin: false,
            jsonOutput: true, stdinIsTTY: true, stderrIsTTY: true
        ))
        #expect(!AccountAddCommand.shouldPromptForAntigravityLegacyFallback(
            plugin: .antigravity, exitCode: 1, usedLegacyConsumerLogin: false,
            jsonOutput: false, stdinIsTTY: false, stderrIsTTY: true
        ))
        #expect(!AccountAddCommand.shouldPromptForAntigravityLegacyFallback(
            plugin: .antigravity, exitCode: 1, usedLegacyConsumerLogin: false,
            jsonOutput: false, stdinIsTTY: true, stderrIsTTY: false
        ))
        for otherPlugin in [ManagedAccountPlugin.codex, .claudeCode] {
            #expect(!AccountAddCommand.shouldPromptForAntigravityLegacyFallback(
                plugin: otherPlugin, exitCode: 1, usedLegacyConsumerLogin: false,
                jsonOutput: false, stdinIsTTY: true, stderrIsTTY: true
            ))
        }

        // Yes/No parser: plain Enter, "n", EOF, garbage all decline; only explicit y/yes accept.
        #expect(AccountAddCommand.parseYesNoConfirmation("y"))
        #expect(AccountAddCommand.parseYesNoConfirmation(" YES \n"))
        #expect(!AccountAddCommand.parseYesNoConfirmation(""))
        #expect(!AccountAddCommand.parseYesNoConfirmation("\n"))
        #expect(!AccountAddCommand.parseYesNoConfirmation(nil))
        #expect(!AccountAddCommand.parseYesNoConfirmation("n"))
        #expect(!AccountAddCommand.parseYesNoConfirmation("maybe"))

        let root = URL(fileURLWithPath: "/tmp/cx-agy-cli-tty-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 2. TTY failure + user presses Enter (empty) -> cleans up first dir BEFORE prompt, no retry!
        let regDecline = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx-dec"), homeDirectory: root)
        var declineAllocs = 0
        var declineRuns = 0
        var dirExistedAtPrompt = true
        let declineOutcome = try await AccountAddCommand.performLoginWithOptionalFallback(
            plugin: .antigravity,
            cliCommand: "/fixture/agy",
            inheritedEnv: ["PATH": "/usr/bin:/bin"],
            initialUseLegacyConsumerLogin: false,
            jsonOutput: false,
            stdinIsTTY: true,
            stderrIsTTY: true,
            allocateAccount: {
                declineAllocs += 1
                return try regDecline.allocateAccount(pluginID: "antigravity", alias: "Gravtice")
            },
            runLogin: { _, _, _ in
                declineRuns += 1
                return 1
            },
            verifyLegacyConsumerIsolation: { _, _ in
                Issue.record("Must not run legacy isolation probe when user declines")
            },
            promptConfirmation: { _ in
                dirExistedAtPrompt = FileManager.default.fileExists(
                    atPath: root.appendingPathComponent(".cx-dec/a/g1").path
                )
                return ""
            }
        )
        #expect(!dirExistedAtPrompt)
        #expect(declineAllocs == 1)
        #expect(declineRuns == 1)
        if case let .failed(code, message) = declineOutcome {
            #expect(code == "login_failed")
            #expect(message.contains("--no-unified-login"))
        } else {
            Issue.record("Expected failed outcome when declining fallback")
        }

        // 3. TTY failure + user confirms "y" -> cleans up first dir, verifies legacy isolation (stripping
        //    ANTIGRAVITY_GEMINI_DIR), allocates fresh dir, retries ONCE with AGY_UNIFIED_LOGIN=0, succeeds!
        let regAccept = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx-acc"), homeDirectory: root)
        var acceptAllocs = 0
        var observedUnifiedEnvValues: [String?] = []
        var legacyProbeEnvDir: String? = "sentinel"
        var legacyProbeCalls = 0
        let acceptOutcome = try await AccountAddCommand.performLoginWithOptionalFallback(
            plugin: .antigravity,
            cliCommand: "/fixture/agy",
            inheritedEnv: ["PATH": "/usr/bin:/bin", "ANTIGRAVITY_GEMINI_DIR": "/stale/dir"],
            initialUseLegacyConsumerLogin: false,
            jsonOutput: false,
            stdinIsTTY: true,
            stderrIsTTY: true,
            allocateAccount: {
                acceptAllocs += 1
                return try regAccept.allocateAccount(pluginID: "antigravity", alias: "Gravtice")
            },
            runLogin: { _, _, env in
                observedUnifiedEnvValues.append(env[ManagedAccountPlugin.antigravityUnifiedLoginKey])
                return observedUnifiedEnvValues.count == 1 ? 1 : 0
            },
            verifyLegacyConsumerIsolation: { _, env in
                legacyProbeCalls += 1
                legacyProbeEnvDir = env["ANTIGRAVITY_GEMINI_DIR"]
            },
            promptConfirmation: { _ in "y" }
        )
        #expect(acceptAllocs == 2)
        #expect(legacyProbeCalls == 1)
        #expect(legacyProbeEnvDir == nil)
        #expect(observedUnifiedEnvValues == [nil, "0"])
        if case let .succeeded(profile, usedLegacy) = acceptOutcome {
            #expect(usedLegacy)
            #expect(FileManager.default.fileExists(atPath: profile.path))
        } else {
            Issue.record("Expected succeeded outcome after accepting TTY fallback")
        }

        // 4. TTY failure + user confirms "y" + legacy isolation fails -> blocks BEFORE second allocation!
        let regIsoFail = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx-isofail"), homeDirectory: root)
        var isoFailAllocs = 0
        let isoFailOutcome = try await AccountAddCommand.performLoginWithOptionalFallback(
            plugin: .antigravity,
            cliCommand: "/fixture/agy",
            inheritedEnv: ["PATH": "/usr/bin:/bin"],
            initialUseLegacyConsumerLogin: false,
            jsonOutput: false,
            stdinIsTTY: true,
            stderrIsTTY: true,
            allocateAccount: {
                isoFailAllocs += 1
                return try regIsoFail.allocateAccount(pluginID: "antigravity", alias: "Gravtice")
            },
            runLogin: { _, _, _ in 1 },
            verifyLegacyConsumerIsolation: { _, _ in
                throw VaultError.processFailure("legacy consumer isolation failed")
            },
            promptConfirmation: { _ in "yes" }
        )
        #expect(isoFailAllocs == 1)
        if case let .failed(code, message) = isoFailOutcome {
            #expect(code == VaultError.processFailure("").errorCode)
            #expect(code == "vault_process_error")
            #expect(message.contains("legacy consumer isolation failed"))
        } else {
            Issue.record("Expected isolation failure to block fallback allocation")
        }

        // 5. TTY failure + user confirms "y" + retry ALSO fails -> cleans up retry dir, strictly 1 retry (no loop)!
        let regRetryFail = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx-rf"), homeDirectory: root)
        var retryFailRuns = 0
        var promptCalls = 0
        let retryFailOutcome = try await AccountAddCommand.performLoginWithOptionalFallback(
            plugin: .antigravity,
            cliCommand: "/fixture/agy",
            inheritedEnv: ["PATH": "/usr/bin:/bin"],
            initialUseLegacyConsumerLogin: false,
            jsonOutput: false,
            stdinIsTTY: true,
            stderrIsTTY: true,
            allocateAccount: { try regRetryFail.allocateAccount(pluginID: "antigravity", alias: "Gravtice") },
            runLogin: { _, _, _ in
                retryFailRuns += 1
                return 1
            },
            verifyLegacyConsumerIsolation: { _, _ in },
            promptConfirmation: { _ in
                promptCalls += 1
                return "y"
            }
        )
        #expect(promptCalls == 1)
        #expect(retryFailRuns == 2)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".cx-rf/a/g1").path))
        if case let .failed(code, message) = retryFailOutcome {
            #expect(code == "login_failed")
            #expect(!message.contains("--no-unified-login"))
        } else {
            Issue.record("Expected failed outcome when retry fails")
        }

        // 6. Cleanup failure after first attempt MUST stop immediately without prompting or retrying!
        let regCleanupFail = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx-cf"), homeDirectory: root)
        var cleanupFailAllocs = 0
        var cleanupFailPrompts = 0
        var cleanupFailRuns = 0
        let cleanupFailOutcome = try await AccountAddCommand.performLoginWithOptionalFallback(
            plugin: .antigravity,
            cliCommand: "/fixture/agy",
            inheritedEnv: ["PATH": "/usr/bin:/bin"],
            initialUseLegacyConsumerLogin: false,
            jsonOutput: false,
            stdinIsTTY: true,
            stderrIsTTY: true,
            allocateAccount: {
                cleanupFailAllocs += 1
                return try regCleanupFail.allocateAccount(pluginID: "antigravity", alias: "Gravtice")
            },
            runLogin: { _, _, _ in
                cleanupFailRuns += 1
                return 1
            },
            verifyLegacyConsumerIsolation: { _, _ in
                Issue.record("Must not verify or retry after cleanup failure")
            },
            cleanupDirectory: { _ in "Operation not permitted" },
            promptConfirmation: { _ in
                cleanupFailPrompts += 1
                return "y"
            }
        )
        #expect(cleanupFailAllocs == 1)
        #expect(cleanupFailRuns == 1)
        #expect(cleanupFailPrompts == 0)
        if case let .failed(code, message) = cleanupFailOutcome {
            #expect(code == "login_failed")
            #expect(message.contains("Operation not permitted"))
            #expect(message.contains("Remove it manually"))
        } else {
            Issue.record("Expected failed outcome on cleanup error")
        }

        // 6b. Thrown launch error + cleanup failure also surfaces the leftover path cleanly without retrying.
        let regThrowCleanup = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx-tc"), homeDirectory: root)
        let throwCleanupOutcome = try await AccountAddCommand.performLoginWithOptionalFallback(
            plugin: .antigravity,
            cliCommand: "/fixture/agy",
            inheritedEnv: ["PATH": "/usr/bin:/bin"],
            initialUseLegacyConsumerLogin: false,
            jsonOutput: false,
            stdinIsTTY: true,
            stderrIsTTY: true,
            allocateAccount: { try regThrowCleanup.allocateAccount(pluginID: "antigravity", alias: "Gravtice") },
            runLogin: { _, _, _ in throw VaultError.processFailure("spawn failed") },
            verifyLegacyConsumerIsolation: { _, _ in Issue.record("Must not verify after launch error") },
            cleanupDirectory: { _ in "Directory busy" },
            promptConfirmation: { _ in Issue.record("Must not prompt after launch error"); return "y" }
        )
        if case let .failed(code, message) = throwCleanupOutcome {
            #expect(code == "login_failed")
            #expect(message.contains("spawn failed"))
            #expect(message.contains("Directory busy"))
            #expect(message.contains("Remove it manually"))
        } else {
            Issue.record("Expected failed outcome surfacing cleanup error after thrown launch error")
        }

        // 7. Non-TTY and --json modes NEVER prompt even on Antigravity exit code 1.
        for (isJSON, isTTY) in [(true, true), (false, false)] {
            let regNoPrompt = AccountRegistry(
                ctrlxRootDirectory: root.appendingPathComponent(".cx-np-\(isJSON)-\(isTTY)"),
                homeDirectory: root
            )
            var prompts = 0
            let noPromptOutcome = try await AccountAddCommand.performLoginWithOptionalFallback(
                plugin: .antigravity,
                cliCommand: "/fixture/agy",
                inheritedEnv: ["PATH": "/usr/bin:/bin"],
                initialUseLegacyConsumerLogin: false,
                jsonOutput: isJSON,
                stdinIsTTY: isTTY,
                stderrIsTTY: isTTY,
                allocateAccount: { try regNoPrompt.allocateAccount(pluginID: "antigravity", alias: "Gravtice") },
                runLogin: { _, _, _ in 1 },
                verifyLegacyConsumerIsolation: { _, _ in },
                promptConfirmation: { _ in
                    prompts += 1
                    return "y"
                }
            )
            #expect(prompts == 0)
            if case let .failed(code, _) = noPromptOutcome {
                #expect(code == "login_failed")
            } else {
                Issue.record("Expected failed outcome without prompt")
            }
        }

        // 8. R01: Registration failure for BOTH non-VaultError (Foundation I/O / DecodingError) and VaultError
        //    surfaces the original error, leftover directory path, and cleanup failure reason without swallowing it,
        //    while preserving clean VaultError codes and single cleanup on !probe.loggedIn.
        let regProfile = ManagedAccountProfile(
            id: "g9",
            pluginID: "antigravity",
            alias: "Gravtice",
            path: root.appendingPathComponent("reg-dir").path
        )
        let signedInProbe = ProbedAccountIdentity(
            loggedIn: true,
            hint: "org-free@example.test",
            identityKey: "google::org-free@example.test"
        )
        let defaultProbe = ProbedAccountIdentity(loggedIn: false, hint: nil, identityKey: nil)

        // 8a. Non-VaultError (e.g. corrupt accounts.json DecodingError / I/O error) + cleanup failure.
        var nonVaultCleanups = 0
        let nonVaultOutcome = AccountAddCommand.finalizeAccountRegistration(
            plugin: .antigravity,
            profile: regProfile,
            skipLogin: false,
            probeProfile: { signedInProbe },
            probeDefault: { defaultProbe },
            register: { _, _ in
                throw NSError(
                    domain: NSCocoaErrorDomain,
                    code: NSFileWriteNoPermissionError,
                    userInfo: [NSLocalizedDescriptionKey: "accounts.json is read-only"]
                )
            },
            cleanupDirectory: { path in
                nonVaultCleanups += 1
                #expect(path == regProfile.path)
                return "Operation not permitted"
            }
        )
        #expect(nonVaultCleanups == 1)
        if case let .failed(code, message) = nonVaultOutcome {
            #expect(code == "account_registration_failed")
            #expect(message.contains("accounts.json is read-only"))
            #expect(message.contains(regProfile.path))
            #expect(message.contains("Operation not permitted"))
        } else {
            Issue.record("Expected non-VaultError registration failure to surface cleanup error")
        }

        // 8b. Non-VaultError with clean removal reports original error cleanly.
        let nonVaultCleanOutcome = AccountAddCommand.finalizeAccountRegistration(
            plugin: .antigravity,
            profile: regProfile,
            skipLogin: true,
            probeProfile: { signedInProbe },
            probeDefault: { defaultProbe },
            register: { _, _ in
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "corrupt accounts.json"))
            },
            cleanupDirectory: { _ in nil }
        )
        if case let .failed(code, message) = nonVaultCleanOutcome {
            #expect(code == "account_registration_failed")
            #expect(!message.contains("could not clean up"))
        } else {
            Issue.record("Expected failed outcome on corrupt accounts.json")
        }

        // 8c. Preserved paths: VaultError.duplicateAccount keeps its exact errorCode,
        //     and !probe.loggedIn cleans up exactly once with code "login_not_verified".
        let dupOutcome = AccountAddCommand.finalizeAccountRegistration(
            plugin: .antigravity,
            profile: regProfile,
            skipLogin: false,
            probeProfile: { signedInProbe },
            probeDefault: { defaultProbe },
            register: { _, _ in
                throw VaultError.duplicateAccount(existingAlias: "Default", existingPath: "/tmp/default")
            },
            cleanupDirectory: { _ in "Directory busy" }
        )
        if case let .failed(code, message) = dupOutcome {
            #expect(code == VaultError.duplicateAccount(existingAlias: "Default", existingPath: "/tmp/default").errorCode)
            #expect(message.contains(regProfile.path))
            #expect(message.contains("Directory busy"))
        } else {
            Issue.record("Expected duplicateAccount failure")
        }

        var unverifiedCleanups = 0
        let unverifiedOutcome = AccountAddCommand.finalizeAccountRegistration(
            plugin: .antigravity,
            profile: regProfile,
            skipLogin: false,
            probeProfile: { ProbedAccountIdentity(loggedIn: false, hint: nil, identityKey: nil) },
            probeDefault: { defaultProbe },
            register: { _, _ in Issue.record("Must not register when not logged in") },
            cleanupDirectory: { _ in
                unverifiedCleanups += 1
                return nil
            }
        )
        #expect(unverifiedCleanups == 1)
        if case let .failed(code, _) = unverifiedOutcome {
            #expect(code == "login_not_verified")
        } else {
            Issue.record("Expected login_not_verified outcome")
        }
    }

    @Test("Vault CLI supports --policy on set/migrate, vault policy subcommand, and remote-host rejection")
    func vaultCLIPolicyCommandsAndMigrationDefaultPolicy() async throws {
        // 1. Parse `vault policy` subcommand.
        let parsedPolicyCmd = try VaultCommand.parseAsRoot([
            "policy",
            "--plugin", "codex",
            "--provider", "openrouter",
            "--policy", "touch-id",
            "--json",
        ])
        let policyCmd = try #require(parsedPolicyCmd as? VaultPolicyCommand)
        #expect(policyCmd.plugin == "codex")
        #expect(policyCmd.provider == "openrouter")
        #expect(policyCmd.policy == "touch-id")
        #expect(policyCmd.options.json == true)

        // 2. `vault policy` MUST reject `--host` (all mutations stay strictly local).
        let remotePolicyCmd = try VaultCommand.parseAsRoot([
            "policy",
            "--plugin", "codex",
            "--provider", "openrouter",
            "--policy", "unattended",
            "--host", "remote-mac",
        ])
        let remotePolicy = try #require(remotePolicyCmd as? VaultPolicyCommand)
        await #expect(throws: Error.self) {
            try await remotePolicy.run()
        }

        // 3. `vault set` accepts optional `--policy` (omitted preserves existing / defaults new to unattended).
        let setDefault = try #require(try VaultCommand.parseAsRoot([
            "set", "--plugin", "codex", "--provider", "openrouter", "--url", "https://openrouter.ai/api/v1", "--auth", "bearer",
        ]) as? VaultSetCommand)
        #expect(setDefault.policy == nil)

        let setStrict = try #require(try VaultCommand.parseAsRoot([
            "set", "--plugin", "codex", "--provider", "openrouter", "--url", "https://openrouter.ai/api/v1", "--auth", "bearer", "--policy", "touch-id",
        ]) as? VaultSetCommand)
        #expect(setStrict.policy == "touch-id")

        // 4. `vault migrate` parses optional `--policy` and emits `access_policy` in migration outcome.
        let migrateCmd = try #require(try VaultCommand.parseAsRoot([
            "migrate", "--plugin", "codex", "--policy", "touch-id",
        ]) as? VaultMigrateCommand)
        #expect(migrateCmd.policy == "touch-id")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-cli-policy-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let settingsURL = root.appendingPathComponent("codex-settings.json")
        try Data(#"""
        {
          "providers": [
            {
              "id": "openrouter",
              "name": "OpenRouter",
              "base_url": "https://openrouter.ai/api/v1",
              "model": "gpt-5",
              "environment_key": "OPENROUTER_API_KEY"
            }
          ]
        }
        """#.utf8).write(to: settingsURL)

        let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root)
        let keychain = VaultKeychainClient.inMemory()
        let engine = VaultMigrationEngine(
            settingsURLForPlugin: { _ in settingsURL },
            metadataForProvider: { pluginID, providerID in
                try vaultStore.metadataThrowing(pluginID: pluginID, providerID: providerID)
            },
            verifyVaultExists: { pluginID, providerID, url, auth, expectedRev in
                guard let meta = try vaultStore.metadataThrowing(pluginID: pluginID, providerID: providerID) else {
                    return false
                }
                return try keychain.existsThrowing(pluginID, providerID)
                    && meta.allowedBaseUrl == url
                    && meta.authHeader == auth
                    && (expectedRev == nil || meta.revision == expectedRev)
            },
            storeVaultSecret: { pluginID, providerID, url, auth, secret in
                try await vaultStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: pluginID,
                        providerID: providerID,
                        allowedBaseUrl: url,
                        authHeader: auth,
                        secret: secret,
                        accessPolicy: nil
                    ),
                    reason: "migrate",
                    keychain: keychain,
                    ifAbsent: true,
                    defaultNewPolicyWhenUnset: .unattended
                )
            },
            readLegacySecret: { _ in "sk-legacy-migrate" },
            deleteLegacySecret: { _ in errSecSuccess },
            checkpointFileURL: root.appendingPathComponent(".migrate-pending.json"),
            logProgress: { _ in }
        )

        let outcome = try await engine.migrate(plugins: [.codex], deleteLegacy: false)
        #expect(outcome.migrated.count == 1)
        #expect(outcome.migrated.first?.objectValue?["access_policy"]?.stringValue == "unattended")
        #expect(try keychain.storedPolicyThrowing("codex", "openrouter") == .unattended)
        #expect(vaultStore.metadata(pluginID: "codex", providerID: "openrouter")?.effectiveAccessPolicy == .unattended)
    }

    @Test("R03, R05 & R08: Migration preserves --policy across retries/checkpoints, vault sync rejects --host, and vault ls surfaces index desync")
    func r03R05R08MigrationPolicyCheckpointsVaultSyncAndDesyncListing() async throws {
        // 1. R03: Retry summary MUST preserve `--policy touch-id` and R08 sibling warns on `vault_rollback_failed`.
        let retryOutcome = VaultMigrationEngine.Outcome(
            migrated: [],
            skipped: [
                .object([
                    "plugin_id": .string("codex"),
                    "provider_id": .string("openrouter"),
                    "reason": .string("vault_verification_failed"),
                ]),
                .object([
                    "plugin_id": .string("codex"),
                    "provider_id": .string("other"),
                    "reason": .string("settings_changed_concurrently"),
                    "rolled_back_vault": .bool(false),
                    "vault_rollback_failed": .bool(true),
                ]),
            ]
        )
        let summary = VaultMigrateCommand.formatTextSummary(
            retryOutcome,
            pluginFilter: "codex",
            policy: .touchID,
            deleteLegacy: true
        )
        #expect(summary.contains("ctrlx vault migrate --plugin codex --policy touch-id --delete-legacy"))
        #expect(summary.contains("failed to roll back"))

        // 2. R03: Resuming an interrupted `.unattended` checkpoint under `--policy touch-id`
        //    MUST skip as `vault_binding_conflict` and preserve the legacy Keychain secret!
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-cli-r03-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let settingsURL = root.appendingPathComponent("codex-settings.json")
        try Data(#"""
        {
          "providers": [
            {
              "id": "openrouter",
              "name": "OpenRouter",
              "base_url": "https://openrouter.ai/api/v1",
              "model": "gpt-5",
              "environment_key": "OPENROUTER_API_KEY"
            }
          ]
        }
        """#.utf8).write(to: settingsURL)

        let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root)
        let keychain = VaultKeychainClient.inMemory()
        let committedRemote = try await vaultStore.storeSecretAtomically(
            record: VaultProviderSecretRecord(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                secret: "sk-legacy-r03",
                accessPolicy: .unattended
            ),
            reason: "interrupted-remote",
            keychain: keychain
        )
        let checkpointURL = root.appendingPathComponent(".migrate-pending.json")
        let checkpoint = VaultMigrationEngine.PendingMigrationEntry(
            pluginID: "codex",
            providerID: "openrouter",
            allowedBaseURL: "https://openrouter.ai/api/v1",
            authHeader: .authorizationBearer,
            legacySecretSHA256: VaultMigrationEngine.sha256Hex("sk-legacy-r03"),
            vaultRevision: try #require(committedRemote.revision),
            accessPolicy: .unattended
        )
        let cpData = try JSONEncoder().encode([checkpoint.key: checkpoint])
        try cpData.write(to: checkpointURL)

        final class ResumeProbeState: @unchecked Sendable {
            private let lock = NSLock()
            private var deleted = false
            private var policies: [VaultAccessPolicy?] = []
            func markDeleted() { lock.withLock { deleted = true } }
            func appendPolicy(_ p: VaultAccessPolicy?) { lock.withLock { policies.append(p) } }
            var legacyDeleted: Bool { lock.withLock { deleted } }
            var verifiedPolicies: [VaultAccessPolicy?] { lock.withLock { policies } }
        }
        let probeState = ResumeProbeState()
        let strictResumeEngine = VaultMigrationEngine(
            settingsURLForPlugin: { _ in settingsURL },
            metadataForProvider: { pluginID, providerID in
                try vaultStore.metadataThrowing(pluginID: pluginID, providerID: providerID)
            },
            verifyVaultExists: { _, _, _, _, _ in true },
            verifyVaultExistsWithPolicy: { pluginID, providerID, url, auth, expectedRev, expectedPolicy in
                probeState.appendPolicy(expectedPolicy)
                guard let meta = try vaultStore.metadataThrowing(pluginID: pluginID, providerID: providerID),
                      let livePolicy = try keychain.storedPolicyThrowing(pluginID, providerID) else {
                    return false
                }
                return meta.allowedBaseUrl == url
                    && meta.authHeader == auth
                    && (expectedRev == nil || meta.revision == expectedRev)
                    && (expectedPolicy == nil || (livePolicy == expectedPolicy && meta.effectiveAccessPolicy == expectedPolicy))
            },
            storeVaultSecret: { _, _, _, _, _ in
                Issue.record("Should not store new secret on checkpoint conflict")
                throw VaultError.entryAlreadyExists("unexpected")
            },
            readLegacySecret: { _ in "sk-legacy-r03" },
            deleteLegacySecret: { _ in
                probeState.markDeleted()
                return errSecSuccess
            },
            targetPolicy: .touchID,
            explicitPolicyRequested: true,
            checkpointFileURL: checkpointURL,
            logProgress: { _ in }
        )

        let conflictOutcome = try await strictResumeEngine.migrate(plugins: [.codex], deleteLegacy: true)
        #expect(conflictOutcome.migrated.isEmpty)
        #expect(conflictOutcome.skipped.first?.objectValue?["reason"]?.stringValue == "vault_binding_conflict")
        #expect(probeState.legacyDeleted == false)

        // Matching policy (`--policy unattended`) resumes cleanly and passes `.unattended` to `verifyVaultExistsWithPolicy`!
        let matchingResumeEngine = VaultMigrationEngine(
            settingsURLForPlugin: { _ in settingsURL },
            metadataForProvider: { pluginID, providerID in
                try vaultStore.metadataThrowing(pluginID: pluginID, providerID: providerID)
            },
            verifyVaultExists: { _, _, _, _, _ in true },
            verifyVaultExistsWithPolicy: { pluginID, providerID, url, auth, expectedRev, expectedPolicy in
                probeState.appendPolicy(expectedPolicy)
                guard let meta = try vaultStore.metadataThrowing(pluginID: pluginID, providerID: providerID),
                      let livePolicy = try keychain.storedPolicyThrowing(pluginID, providerID) else {
                    return false
                }
                return meta.allowedBaseUrl == url
                    && meta.authHeader == auth
                    && (expectedRev == nil || meta.revision == expectedRev)
                    && (expectedPolicy == nil || (livePolicy == expectedPolicy && meta.effectiveAccessPolicy == expectedPolicy))
            },
            storeVaultSecret: { _, _, _, _, _ in throw VaultError.entryAlreadyExists("unexpected") },
            readLegacySecret: { _ in "sk-legacy-r03" },
            deleteLegacySecret: { _ in
                probeState.markDeleted()
                return errSecSuccess
            },
            targetPolicy: .unattended,
            explicitPolicyRequested: true,
            checkpointFileURL: checkpointURL,
            logProgress: { _ in }
        )
        let resumed = try await matchingResumeEngine.migrate(plugins: [.codex], deleteLegacy: true)
        #expect(resumed.migrated.count == 1)
        #expect(resumed.migrated.first?.objectValue?["access_policy"]?.stringValue == "unattended")
        #expect(probeState.legacyDeleted == true)
        #expect(probeState.verifiedPolicies.contains(.unattended))

        // 3. R05: `ctrlx vault sync` parses cleanly and rejects `--host`; `vault ls` flags out-of-sync index.
        let syncCmd = try #require(try VaultCommand.parseAsRoot(["sync", "--plugin", "codex", "--host", "remote"]) as? VaultSyncCommand)
        await #expect(throws: Error.self) {
            try await syncCmd.run()
        }

        let staleMeta = VaultProviderMetadata(
            pluginID: "codex",
            providerID: "openrouter",
            allowedBaseUrl: "https://openrouter.ai/api/v1",
            authHeader: .authorizationBearer,
            accessPolicy: .touchID
        )
        let mismatch = VaultPolicySyncEntry(
            pluginID: "codex",
            providerID: "openrouter",
            indexPolicy: .touchID,
            keychainPolicy: .unattended
        )
        let listing = VaultListCommand.formatListing(entries: [staleMeta], livePolicies: [mismatch])
        #expect(listing.hasOutOfSync == true)
        let listedObj = try #require(listing.items.first?.objectValue)
        #expect(listedObj["access_policy"]?.stringValue == "unattended")
        #expect(listedObj["index_access_policy"]?.stringValue == "touch_id")
        #expect(listedObj["keychain_access_policy"]?.stringValue == "unattended")
        #expect(listedObj["index_out_of_sync"]?.boolValue == true)
        #expect(listing.textLines.joined(separator: "\n").contains("out_of_sync(keychain=unattended,index=touch_id)"))
        #expect(listing.textLines.joined(separator: "\n").contains("ctrlx vault sync"))
    }

    @Test("R03, R05 & R11: Deferred legacy-delete checkpoint survives policy conflict, vault sync reports unresolved entries honestly, and vault ls handles missing-index and duplicate live policies safely")
    func r03R05R11Round2CLIRegressions() async throws {
        // 1. R03: When `storage_mode` is ALREADY `vault_data_protection` and a deferred `--delete-legacy`
        //    checkpoint exists, retrying with a conflicting `--policy` MUST preserve the checkpoint so
        //    retrying with the matching `--policy` succeeds and cleans up the legacy key!
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-cli-r2-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let settingsURL = root.appendingPathComponent("codex/settings.json")
        try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"""
        {
          "providers": [
            {
              "id": "openrouter",
              "name": "OpenRouter",
              "base_url": "https://openrouter.ai/api/v1",
              "model": "gpt-5",
              "environment_key": "OPENROUTER_API_KEY",
              "storage_mode": "vault_data_protection"
            }
          ]
        }
        """#.utf8).write(to: settingsURL)

        let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root)
        let keychain = VaultKeychainClient.inMemory()
        let committedRemote = try await vaultStore.storeSecretAtomically(
            record: VaultProviderSecretRecord(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                secret: "sk-deferred-legacy",
                accessPolicy: .unattended
            ),
            reason: "deferred-cleanup-seed",
            keychain: keychain
        )
        let checkpointURL = root.appendingPathComponent(".migrate-pending.json")
        let checkpoint = VaultMigrationEngine.PendingMigrationEntry(
            pluginID: "codex",
            providerID: "openrouter",
            allowedBaseURL: "https://openrouter.ai/api/v1",
            authHeader: .authorizationBearer,
            legacySecretSHA256: VaultMigrationEngine.sha256Hex("sk-deferred-legacy"),
            vaultRevision: try #require(committedRemote.revision),
            accessPolicy: .unattended
        )
        try JSONEncoder().encode([checkpoint.key: checkpoint]).write(to: checkpointURL)

        final class DeferredProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var deleted = false
            func markDeleted() { lock.withLock { deleted = true } }
            var legacyDeleted: Bool { lock.withLock { deleted } }
        }
        let deferredProbe = DeferredProbe()

        let makeEngine: (VaultAccessPolicy) -> VaultMigrationEngine = { requestedPolicy in
            VaultMigrationEngine(
                settingsURLForPlugin: { _ in settingsURL },
                metadataForProvider: { pluginID, providerID in
                    try vaultStore.metadataThrowing(pluginID: pluginID, providerID: providerID)
                },
                verifyVaultExists: { _, _, _, _, _ in true },
                verifyVaultExistsWithPolicy: { pluginID, providerID, url, auth, expectedRev, expectedPolicy in
                    guard let meta = try vaultStore.metadataThrowing(pluginID: pluginID, providerID: providerID),
                          let livePolicy = try keychain.storedPolicyThrowing(pluginID, providerID) else {
                        return false
                    }
                    return meta.allowedBaseUrl == url
                        && meta.authHeader == auth
                        && (expectedRev == nil || meta.revision == expectedRev)
                        && (expectedPolicy == nil || (livePolicy == expectedPolicy && meta.effectiveAccessPolicy == expectedPolicy))
                },
                storeVaultSecret: { _, _, _, _, _ in throw VaultError.entryAlreadyExists("unexpected") },
                readLegacySecret: { _ in deferredProbe.legacyDeleted ? nil : "sk-deferred-legacy" },
                deleteLegacySecret: { _ in
                    deferredProbe.markDeleted()
                    return errSecSuccess
                },
                targetPolicy: requestedPolicy,
                explicitPolicyRequested: true,
                checkpointFileURL: checkpointURL,
                logProgress: { _ in }
            )
        }

        // Wrong `--policy touch-id` skips with `vault_binding_conflict`, keeps legacy secret, AND keeps checkpoint!
        let wrongPolicyOutcome = try await makeEngine(.touchID).migrate(plugins: [.codex], deleteLegacy: true)
        #expect(wrongPolicyOutcome.migrated.isEmpty)
        #expect(wrongPolicyOutcome.skipped.first?.objectValue?["reason"]?.stringValue == "vault_binding_conflict")
        #expect(deferredProbe.legacyDeleted == false)
        #expect(FileManager.default.fileExists(atPath: checkpointURL.path))

        // Retrying with matching `--policy unattended` STILL finds the preserved checkpoint and deletes legacy secret!
        let matchedOutcome = try await makeEngine(.unattended).migrate(plugins: [.codex], deleteLegacy: true)
        #expect(matchedOutcome.migrated.count == 1)
        #expect(matchedOutcome.migrated.first?.objectValue?["completed_legacy_cleanup"]?.boolValue == true)
        #expect(matchedOutcome.migrated.first?.objectValue?["deleted_legacy"]?.boolValue == true)
        #expect(deferredProbe.legacyDeleted == true)

        // 2. R05: `configuredVaultProviders` finds configured Vault providers, and `formatSyncOutcome`
        //    reports `synced: false` + `unresolved` when entries are missing in Keychain or missing in index!
        let configured = VaultSyncCommand.configuredVaultProviders(pluginFilter: "codex", stateRoot: root)
        #expect(configured.count == 1)
        #expect(configured.first?.pluginID == "codex")
        #expect(configured.first?.providerID == "openrouter")

        let partialSync = VaultPolicySyncResult(
            synced: [],
            unresolved: [
                VaultPolicySyncEntry(pluginID: "codex", providerID: "missing-kc", indexPolicy: .touchID, keychainPolicy: nil),
                VaultPolicySyncEntry(pluginID: "codex", providerID: "missing-idx", indexPolicy: nil, keychainPolicy: .unattended),
            ]
        )
        let formattedSync = VaultSyncCommand.formatSyncOutcome(partialSync)
        #expect(formattedSync.payload["synced"]?.boolValue == false)
        let unresolvedPayload = try #require(formattedSync.payload["unresolved"]?.arrayValue)
        #expect(unresolvedPayload.count == 2)
        #expect(unresolvedPayload[0].objectValue?["reason"]?.stringValue == "missing_in_keychain")
        #expect(unresolvedPayload[1].objectValue?["reason"]?.stringValue == "missing_in_index")
        #expect(formattedSync.text.contains("missing in Keychain"))
        #expect(formattedSync.text.contains("missing in providers.json"))

        // 3. R05 + R11: `formatListing` surfaces missing-in-index entries AND never crashes on duplicate `livePolicies`!
        let missingIndexLive = VaultPolicySyncEntry(
            pluginID: "codex",
            providerID: "missing-idx",
            indexPolicy: nil,
            keychainPolicy: .unattended
        )
        let dupLiveA = VaultPolicySyncEntry(pluginID: "codex", providerID: "dup", indexPolicy: .touchID, keychainPolicy: .touchID)
        let dupLiveB = VaultPolicySyncEntry(pluginID: "codex", providerID: "dup", indexPolicy: .unattended, keychainPolicy: .unattended)
        let dupMeta = VaultProviderMetadata(
            pluginID: "codex",
            providerID: "dup",
            allowedBaseUrl: "https://openrouter.ai/api/v1",
            authHeader: .authorizationBearer,
            accessPolicy: .touchID
        )
        let listing = VaultListCommand.formatListing(entries: [dupMeta], livePolicies: [dupLiveA, dupLiveB, missingIndexLive])
        #expect(listing.hasOutOfSync == true)
        #expect(listing.items.count == 2)
        let missingObj = try #require(listing.items.first(where: { $0.objectValue?["provider_id"]?.stringValue == "missing-idx" })?.objectValue)
        #expect(missingObj["index_access_policy"] == .null)
        #expect(missingObj["keychain_access_policy"]?.stringValue == "unattended")
        #expect(missingObj["index_out_of_sync"]?.boolValue == true)
        #expect(listing.textLines.joined(separator: "\n").contains("out_of_sync(keychain=unattended,index=missing)"))
    }

    @Test("R05 & R08 (Round 3): Unverified vault ls never promises touch_id, and CLI rollback partialCommit reports stale index without vault rm guidance")
    func r05R08Round3CLIUnverifiedListingAndRollbackPartialCommit() async throws {
        // 1. R05: When `inspectPolicies` fails (`livePolicies == nil`), `vault ls` MUST mark entries
        //    as `unverified` (`keychain_verified: false`) instead of echoing `touch_id`!
        let indexedTouchID = VaultProviderMetadata(
            pluginID: "codex",
            providerID: "openrouter",
            allowedBaseUrl: "https://openrouter.ai/api/v1",
            authHeader: .authorizationBearer,
            accessPolicy: .touchID
        )
        let unverified = VaultListCommand.formatListing(
            entries: [indexedTouchID],
            livePolicies: nil,
            verificationError: "helper unavailable"
        )
        #expect(unverified.isUnverified == true)
        #expect(unverified.hasOutOfSync == false)
        let unverifiedObj = try #require(unverified.items.first?.objectValue)
        #expect(unverifiedObj["access_policy"]?.stringValue == "unverified")
        #expect(unverifiedObj["index_access_policy"]?.stringValue == "touch_id")
        #expect(unverifiedObj["keychain_access_policy"] == .null)
        #expect(unverifiedObj["keychain_verified"]?.boolValue == false)
        let unverifiedText = unverified.textLines.joined(separator: "\n")
        #expect(unverifiedText.contains("unverified(index=touch_id)"))
        #expect(unverifiedText.contains("Could not verify Keychain policies"))
        #expect(unverifiedText.contains("helper unavailable"))

        // Preserved path: verified matching entry still reports `touch_id` with `keychain_verified: true`.
        let verified = VaultListCommand.formatListing(
            entries: [indexedTouchID],
            livePolicies: [VaultPolicySyncEntry(pluginID: "codex", providerID: "openrouter", indexPolicy: .touchID, keychainPolicy: .touchID)]
        )
        #expect(verified.isUnverified == false)
        #expect(verified.hasOutOfSync == false)
        #expect(verified.items.first?.objectValue?["access_policy"]?.stringValue == "touch_id")
        #expect(verified.items.first?.objectValue?["keychain_verified"]?.boolValue == true)

        // 2. R08 (CLI sibling): Migration rollback hitting `removeSecretAtomically` `partialCommit`
        //    (Keychain deleted, `providers.json` rename failed) reports `vault_rollback_index_stale`
        //    and avoids instructing `ctrlx vault rm`!
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-cli-r3-r08-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let settingsURL = root.appendingPathComponent("codex-settings.json")
        try Data(#"""
        {
          "providers": [
            {
              "id": "or-rollback",
              "name": "OpenRouter",
              "base_url": "https://openrouter.ai/api/v1",
              "model": "gpt-5",
              "environment_key": "OPENROUTER_API_KEY"
            }
          ]
        }
        """#.utf8).write(to: settingsURL)

        let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root)
        let keychain = VaultKeychainClient.inMemory()
        let engine = VaultMigrationEngine(
            settingsURLForPlugin: { _ in settingsURL },
            metadataForProvider: { pluginID, providerID in
                try vaultStore.metadataThrowing(pluginID: pluginID, providerID: providerID)
            },
            verifyVaultExists: { _, _, _, _, _ in true },
            storeVaultSecret: { pluginID, providerID, url, auth, secret in
                let written = try await vaultStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: pluginID,
                        providerID: providerID,
                        allowedBaseUrl: url,
                        authHeader: auth,
                        secret: secret,
                        accessPolicy: .unattended
                    ),
                    reason: "migrate-r08",
                    keychain: keychain,
                    ifAbsent: true
                )
                // Simulate concurrent settings edit changing URL so engine triggers rollback!
                try Data(#"""
                {
                  "providers": [
                    {
                      "id": "or-rollback",
                      "name": "OpenRouter",
                      "base_url": "https://other.example/v1",
                      "model": "gpt-5",
                      "environment_key": "OPENROUTER_API_KEY"
                    }
                  ]
                }
                """#.utf8).write(to: settingsURL)
                return written
            },
            removeVaultSecretIfRevision: { pluginID, providerID, expectedRev in
                try await vaultStore.removeSecretAtomically(
                    pluginID: pluginID,
                    providerID: providerID,
                    reason: "rollback-partial",
                    keychain: keychain,
                    expectedRevision: expectedRev,
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
                return true
            },
            readLegacySecret: { _ in "sk-legacy-r08" },
            deleteLegacySecret: { _ in errSecSuccess },
            checkpointFileURL: root.appendingPathComponent(".migrate-pending.json"),
            logProgress: { _ in }
        )

        let outcome = try await engine.migrate(plugins: [.codex], deleteLegacy: false)
        #expect(outcome.migrated.isEmpty)
        let skippedObj = try #require(outcome.skipped.first?.objectValue)
        #expect(skippedObj["reason"]?.stringValue == "settings_changed_concurrently")
        #expect(skippedObj["vault_rollback_index_stale"]?.boolValue == true)
        #expect(skippedObj["vault_rollback_failed"] == nil)
        #expect(try keychain.storedPolicyThrowing("codex", "or-rollback") == nil)

        let summary = VaultMigrateCommand.formatTextSummary(outcome, pluginFilter: "codex", policy: .unattended, deleteLegacy: false)
        #expect(summary.contains("removed the rolled-back Keychain credential"))
        #expect(summary.contains("providers.json"))
        #expect(summary.contains("ctrlx vault ls"))
        #expect(!summary.contains("ctrlx vault rm"))
    }

    @Test("R05 (Round 4): vault ls keeps missing-index configured providers visible when helper verification fails, and cross-plugin sync formats missing_in_keychain_and_index")
    func r05Round4UnverifiedMissingIndexListingAndCrossPluginSyncFormat() throws {
        // 1. R05 (Item 3): When `inspectPolicies` fails (`livePolicies == nil`), a configured Vault provider
        //    missing from `providers.json` MUST still appear as unverified + out-of-sync (never disappear)!
        let listing = VaultListCommand.formatListing(
            entries: [],
            livePolicies: nil,
            configuredProviders: [(pluginID: "codex", providerID: "missing-idx")],
            verificationError: "helper crashed"
        )
        #expect(listing.isUnverified == true)
        #expect(listing.hasOutOfSync == true)
        #expect(listing.items.count == 1)
        let obj = try #require(listing.items.first?.objectValue)
        #expect(obj["plugin_id"]?.stringValue == "codex")
        #expect(obj["provider_id"]?.stringValue == "missing-idx")
        #expect(obj["access_policy"]?.stringValue == "unverified")
        #expect(obj["index_access_policy"] == .null)
        #expect(obj["keychain_access_policy"] == .null)
        #expect(obj["index_out_of_sync"]?.boolValue == true)
        #expect(obj["keychain_verified"]?.boolValue == false)
        let text = listing.textLines.joined(separator: "\n")
        #expect(text.contains("codex\tmissing-idx\t-\tunverified(keychain=unverified,index=missing)\t-"))
        #expect(text.contains("Could not verify Keychain policies"))

        // Preserved path: when `livePolicies` succeeds, passing `configuredProviders` does NOT duplicate the entry.
        let verifiedMissing = VaultListCommand.formatListing(
            entries: [],
            livePolicies: [VaultPolicySyncEntry(pluginID: "codex", providerID: "missing-idx", indexPolicy: nil, keychainPolicy: .unattended)],
            configuredProviders: [(pluginID: "codex", providerID: "missing-idx")]
        )
        #expect(verifiedMissing.isUnverified == false)
        #expect(verifiedMissing.hasOutOfSync == true)
        #expect(verifiedMissing.items.count == 1)
        #expect(verifiedMissing.items.first?.objectValue?["keychain_verified"]?.boolValue == true)

        // 2. R05 (Item 2): Cross-plugin sync outcome with Codex synced + Claude Code missing in both Keychain & index
        //    reports `synced: false` and `reason: "missing_in_keychain_and_index"`.
        let crossResult = VaultPolicySyncResult(
            synced: [
                VaultProviderMetadata(
                    pluginID: "codex",
                    providerID: "openrouter",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    accessPolicy: .unattended
                ),
            ],
            unresolved: [
                VaultPolicySyncEntry(pluginID: "claude-code", providerID: "openrouter", indexPolicy: nil, keychainPolicy: nil),
            ]
        )
        let formatted = VaultSyncCommand.formatSyncOutcome(crossResult)
        #expect(formatted.payload["synced"]?.boolValue == false)
        let unresolvedObj = try #require(formatted.payload["unresolved"]?.arrayValue?.first?.objectValue)
        #expect(unresolvedObj["plugin_id"]?.stringValue == "claude-code")
        #expect(unresolvedObj["reason"]?.stringValue == "missing_in_keychain_and_index")
        #expect(formatted.text.contains("missing in both Keychain and providers.json"))
    }

    @Test("R03, R05 & R06 (Round 5): Both migration resume paths preserve Legacy Key after same-policy partialCommit swap, and vault ls surfaces same-policy revision mismatch")
    func r03R05Round5MigrationSamePolicyPartialCommitAndRevisionDesyncListing() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-cli-r5-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        final class LegacyState: @unchecked Sendable {
            private let lock = NSLock()
            private var deletedCount = 0
            func markDeleted() { lock.withLock { deletedCount += 1 } }
            var count: Int { lock.withLock { deletedCount } }
        }

        // Test BOTH migration resume paths (`storage_mode == vault_data_protection` deferred `--delete-legacy`
        // AND `storage_mode == nil` interrupted pre-settings-merge resume) when CLI swapped A -> B (same policy)
        // with `beforeCommit` failure (`partialCommit` -> index still holds `rev-A`).
        for (caseName, storageModeLine) in [
            ("deferred-cleanup", #""storage_mode": "vault_data_protection""#),
            ("interrupted-merge", #""storage_mode": "legacy_login_keychain""#),
        ] {
            let subRoot = root.appendingPathComponent(caseName, isDirectory: true)
            try FileManager.default.createDirectory(at: subRoot, withIntermediateDirectories: true)
            let settingsURL = subRoot.appendingPathComponent("codex-settings.json")
            try Data("""
            {
              "providers": [
                {
                  "id": "openrouter",
                  "name": "OpenRouter",
                  "base_url": "https://openrouter.ai/api/v1",
                  "model": "gpt-5",
                  "environment_key": "OPENROUTER_API_KEY",
                  \(storageModeLine)
                }
              ]
            }
            """.utf8).write(to: settingsURL)

            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: subRoot)
            let keychain = VaultKeychainClient.inMemory()
            let committedA = try await vaultStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "openrouter",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-legacy-A",
                    accessPolicy: .unattended
                ),
                reason: "migrate-A",
                keychain: keychain,
                revision: "rev-A"
            )
            let checkpointURL = subRoot.appendingPathComponent(".migrate-pending.json")
            let cp = VaultMigrationEngine.PendingMigrationEntry(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseURL: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                legacySecretSHA256: VaultMigrationEngine.sha256Hex("sk-legacy-A"),
                vaultRevision: try #require(committedA.revision),
                accessPolicy: .unattended
            )
            try JSONEncoder().encode([cp.key: cp]).write(to: checkpointURL)

            // Concurrently CLI swaps A -> B (same `.unattended` policy) with `partialCommit` (index STILL has `rev-A`)!
            do {
                _ = try await vaultStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "openrouter",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-new-B",
                        accessPolicy: .unattended
                    ),
                    reason: "cli-swap-B",
                    keychain: keychain,
                    revision: "rev-B",
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
            } catch VaultError.partialCommit {
                // Expected
            }

            let legacyState = LegacyState()
            let engine = VaultMigrationEngine(
                settingsURLForPlugin: { _ in settingsURL },
                metadataForProvider: { pluginID, providerID in
                    try vaultStore.metadataThrowing(pluginID: pluginID, providerID: providerID)
                },
                verifyVaultExists: { _, _, _, _, _ in true },
                verifyVaultExistsWithPolicy: { pluginID, providerID, url, auth, expectedRev, expectedPolicy in
                    let eval = try VaultExistsEvaluator.evaluate(
                        pluginID: pluginID,
                        providerID: providerID,
                        expectedURL: url,
                        expectedAuth: auth,
                        expectedRevision: expectedRev,
                        expectedPolicy: expectedPolicy,
                        keychain: keychain,
                        metadataStore: vaultStore
                    )
                    return eval.exists && eval.metadataMatches
                },
                storeVaultSecret: { _, _, _, _, _ in throw VaultError.entryAlreadyExists("unexpected") },
                readLegacySecret: { _ in "sk-legacy-A" },
                deleteLegacySecret: { _ in
                    legacyState.markDeleted()
                    return errSecSuccess
                },
                targetPolicy: .unattended,
                explicitPolicyRequested: true,
                checkpointFileURL: checkpointURL,
                logProgress: { _ in }
            )

            let outcome = try await engine.migrate(plugins: [.codex], deleteLegacy: true)
            #expect(outcome.migrated.isEmpty)
            #expect(outcome.skipped.first?.objectValue?["reason"]?.stringValue == "vault_binding_conflict")
            #expect(legacyState.count == 0)
            #expect(try await keychain.load("codex", "openrouter", "verify").secret == "sk-new-B")
        }

        // 2. R05: `vault ls` surfaces same-policy revision mismatch (`rev-A` vs `rev-B`) with `ctrlx vault sync` recovery hint!
        let metaA = VaultProviderMetadata(
            pluginID: "codex",
            providerID: "openrouter",
            allowedBaseUrl: "https://openrouter.ai/api/v1",
            authHeader: .authorizationBearer,
            revision: "rev-A",
            accessPolicy: .touchID
        )
        let drift = VaultPolicySyncEntry(
            pluginID: "codex",
            providerID: "openrouter",
            indexPolicy: .touchID,
            keychainPolicy: .touchID,
            indexRevision: "rev-A",
            keychainRevision: "rev-B"
        )
        let listing = VaultListCommand.formatListing(entries: [metaA], livePolicies: [drift])
        #expect(listing.hasOutOfSync == true)
        #expect(listing.isUnverified == false)
        let obj = try #require(listing.items.first?.objectValue)
        #expect(obj["index_out_of_sync"]?.boolValue == true)
        #expect(obj["index_revision"]?.stringValue == "rev-A")
        #expect(obj["keychain_revision"]?.stringValue == "rev-B")
        let text = listing.textLines.joined(separator: "\n")
        #expect(text.contains("out_of_sync(keychain=touch_id,index=touch_id,revision_mismatch)"))
        #expect(text.contains("ctrlx vault sync"))
    }

    @Test("R03, R05 & R06 (Round 6): Transient Keychain revision unreadability preserves migration checkpoint across both resume paths, and vault sync/ls report binding mismatch")
    func r03R05Round6MigrationUnreadableRetryAndBindingMismatchFormatting() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-cli-r6-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Bool
            init(_ initial: Bool) { self.value = initial }
            func get() -> Bool { lock.withLock { value } }
            func set(_ next: Bool) { lock.withLock { value = next } }
        }
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() { lock.withLock { count += 1 } }
            var value: Int { lock.withLock { count } }
        }

        // 1. R03 / R06: Inject ONE transient `.unreadable` on BOTH resume paths (`deferred-cleanup`
        //    and `interrupted-merge`), verify checkpoint + Legacy Key stay intact (`vault_verification_failed`),
        //    then restore readable matching revision and verify retry completes cleanly!
        for (caseName, storageModeLine) in [
            ("deferred-cleanup", #""storage_mode": "vault_data_protection""#),
            ("interrupted-merge", #""storage_mode": "legacy_login_keychain""#),
        ] {
            let subRoot = root.appendingPathComponent(caseName, isDirectory: true)
            try FileManager.default.createDirectory(at: subRoot, withIntermediateDirectories: true)
            let settingsURL = subRoot.appendingPathComponent("codex-settings.json")
            try Data("""
            {
              "providers": [
                {
                  "id": "openrouter",
                  "name": "OpenRouter",
                  "base_url": "https://openrouter.ai/api/v1",
                  "model": "gpt-5",
                  "environment_key": "OPENROUTER_API_KEY",
                  \(storageModeLine)
                }
              ]
            }
            """.utf8).write(to: settingsURL)

            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: subRoot)
            let baseKeychain = VaultKeychainClient.inMemory()
            let committed = try await vaultStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "openrouter",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-legacy-A",
                    accessPolicy: .touchID
                ),
                reason: "migrate-A",
                keychain: baseKeychain,
                revision: "rev-A"
            )
            let checkpointURL = subRoot.appendingPathComponent(".migrate-pending.json")
            let cp = VaultMigrationEngine.PendingMigrationEntry(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseURL: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                legacySecretSHA256: VaultMigrationEngine.sha256Hex("sk-legacy-A"),
                vaultRevision: try #require(committed.revision),
                accessPolicy: .touchID
            )
            try JSONEncoder().encode([cp.key: cp]).write(to: checkpointURL)

            let unreadableFlag = FlagBox(true)
            let legacyDeleted = CounterBox()
            var mutableKeychain = baseKeychain
            mutableKeychain.storedRevisionStateThrowing = { pluginID, providerID in
                if unreadableFlag.get() {
                    return .unreadable
                }
                return try baseKeychain.storedRevisionStateThrowing(pluginID, providerID)
            }
            mutableKeychain.storedBindingStateThrowing = { pluginID, providerID in
                if unreadableFlag.get() {
                    return .unreadable
                }
                return try baseKeychain.storedBindingStateThrowing(pluginID, providerID)
            }
            let togglingKeychain = mutableKeychain

            let engine = VaultMigrationEngine(
                settingsURLForPlugin: { _ in settingsURL },
                metadataForProvider: { pluginID, providerID in
                    try vaultStore.metadataThrowing(pluginID: pluginID, providerID: providerID)
                },
                verifyVaultExists: { _, _, _, _, _ in true },
                verifyVaultExistsWithPolicy: { pluginID, providerID, url, auth, expectedRev, expectedPolicy in
                    let eval = try VaultExistsEvaluator.evaluate(
                        pluginID: pluginID,
                        providerID: providerID,
                        expectedURL: url,
                        expectedAuth: auth,
                        expectedRevision: expectedRev,
                        expectedPolicy: expectedPolicy,
                        keychain: togglingKeychain,
                        metadataStore: vaultStore
                    )
                    return try eval.requireVerifiedMatch(pluginID: pluginID, providerID: providerID)
                },
                storeVaultSecret: { _, _, _, _, _ in throw VaultError.entryAlreadyExists("unexpected") },
                readLegacySecret: { _ in legacyDeleted.value > 0 ? nil : "sk-legacy-A" },
                deleteLegacySecret: { _ in
                    legacyDeleted.increment()
                    return errSecSuccess
                },
                targetPolicy: .touchID,
                explicitPolicyRequested: true,
                checkpointFileURL: checkpointURL,
                logProgress: { _ in }
            )

            // Attempt 1: Keychain attributes transiently unreadable -> retryable `vault_verification_failed`,
            // Legacy Key untouched, and checkpoint file preserved!
            let attempt1 = try await engine.migrate(plugins: [.codex], deleteLegacy: true)
            #expect(attempt1.migrated.isEmpty)
            #expect(attempt1.skipped.first?.objectValue?["reason"]?.stringValue == "vault_verification_failed")
            #expect(legacyDeleted.value == 0)
            #expect(FileManager.default.fileExists(atPath: checkpointURL.path) == true)

            // Attempt 2: Keychain attributes readable again (same `rev-A`) -> succeeds and deletes Legacy Key!
            unreadableFlag.set(false)
            let attempt2 = try await engine.migrate(plugins: [.codex], deleteLegacy: true)
            #expect(attempt2.migrated.count == 1)
            #expect(attempt2.migrated.first?.objectValue?["deleted_legacy"]?.boolValue == true)
            #expect(legacyDeleted.value == 1)
        }

        // 2. R05: `vault sync` and `vault ls` formatters accurately surface `binding_mismatch` & `binding_unverifiable`.
        let mismatchEntry = VaultPolicySyncEntry(
            pluginID: "codex",
            providerID: "url-rebind",
            indexPolicy: .unattended,
            keychainPolicy: .unattended,
            indexRevision: "rev-A",
            keychainRevision: "rev-B",
            bindingMismatch: true
        )
        let syncFormatted = VaultSyncCommand.formatSyncOutcome(
            VaultPolicySyncResult(synced: [], unresolved: [mismatchEntry])
        )
        #expect(syncFormatted.payload["synced"]?.boolValue == false)
        let unresolvedObj = try #require(syncFormatted.payload["unresolved"]?.arrayValue?.first?.objectValue)
        #expect(unresolvedObj["reason"]?.stringValue == "binding_mismatch")
        #expect(syncFormatted.text.contains("different Base URL or auth header"))

        let meta = VaultProviderMetadata(
            pluginID: "codex",
            providerID: "url-rebind",
            allowedBaseUrl: "https://url-a.example/v1",
            authHeader: .authorizationBearer,
            revision: "rev-A",
            accessPolicy: .unattended
        )
        let lsFormatted = VaultListCommand.formatListing(entries: [meta], livePolicies: [mismatchEntry])
        #expect(lsFormatted.hasOutOfSync == true)
        #expect(lsFormatted.items.first?.objectValue?["binding_mismatch"]?.boolValue == true)
        #expect(lsFormatted.textLines.joined(separator: "\n").contains("out_of_sync(keychain=unattended,index=unattended,binding_mismatch)"))
    }

    @Test("R04 & R08 (Round 8): Migration rollback distinguishes companion metadata cleanup failure from providers.json commit failure")
    func r04R08Round8MigrationRollbackMetadataCleanupDistinction() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-cli-r8-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for (caseName, rollbackError, expectedKey, expectedSummarySnippet) in [
            (
                "companion-meta-cleanup",
                VaultError.partialCommit("Deleted Keychain secret for codex/openrouter, but cleaning up its companion metadata failed (OSStatus -36). Retry delete to complete cleanup."),
                "vault_rollback_metadata_cleanup_failed",
                "companion Keychain metadata failed; run `ctrlx vault rm --plugin codex --provider openrouter --if-revision rev-written`"
            ),
            (
                "providers-json-stale",
                VaultError.partialCommit("Keychain was already modified to remove codex/openrouter, but committing providers.json failed: EIO."),
                "vault_rollback_index_stale",
                "updating providers.json failed"
            ),
        ] {
            let subRoot = root.appendingPathComponent(caseName, isDirectory: true)
            try FileManager.default.createDirectory(at: subRoot, withIntermediateDirectories: true)
            let settingsURL = subRoot.appendingPathComponent("codex-settings.json")
            try Data("""
            {
              "providers": [
                {
                  "id": "openrouter",
                  "name": "OpenRouter",
                  "base_url": "https://openrouter.ai/api/v1",
                  "model": "gpt-5",
                  "environment_key": "OPENROUTER_API_KEY",
                  "storage_mode": "legacy_login_keychain"
                }
              ]
            }
            """.utf8).write(to: settingsURL)

            let engine = VaultMigrationEngine(
                settingsURLForPlugin: { _ in settingsURL },
                metadataForProvider: { _, _ in nil },
                verifyVaultExists: { _, _, _, _, _ in false },
                storeVaultSecret: { pluginID, providerID, url, auth, _ in
                    // Concurrently modify settings URL while Vault store ran -> triggers `.conflict` rollback!
                    try Data("""
                    {
                      "providers": [
                        {
                          "id": "openrouter",
                          "name": "OpenRouter",
                          "base_url": "https://changed.example/v1",
                          "model": "gpt-5",
                          "environment_key": "OPENROUTER_API_KEY",
                          "storage_mode": "legacy_login_keychain"
                        }
                      ]
                    }
                    """.utf8).write(to: settingsURL)
                    return VaultProviderMetadata(
                        pluginID: pluginID,
                        providerID: providerID,
                        allowedBaseUrl: url,
                        authHeader: auth,
                        revision: "rev-written",
                        accessPolicy: .unattended
                    )
                },
                removeVaultSecretIfRevision: { _, _, _ in
                    throw rollbackError
                },
                readLegacySecret: { _ in "sk-legacy" },
                deleteLegacySecret: { _ in errSecSuccess },
                checkpointFileURL: subRoot.appendingPathComponent(".migrate-pending.json"),
                logProgress: { _ in }
            )

            let outcome = try await engine.migrate(plugins: [.codex], deleteLegacy: false)
            let skippedObj = try #require(outcome.skipped.first?.objectValue)
            #expect(skippedObj["reason"]?.stringValue == "settings_changed_concurrently")
            #expect(skippedObj[expectedKey]?.boolValue == true)
            let otherKey = expectedKey == "vault_rollback_index_stale"
                ? "vault_rollback_metadata_cleanup_failed"
                : "vault_rollback_index_stale"
            #expect(skippedObj[otherKey] == nil)
            let summary = VaultMigrateCommand.formatTextSummary(outcome)
            #expect(summary.contains(expectedSummarySnippet))
        }
    }

    @Test("R03, R06 & R08 (Round 9): Outer operation.lock serializes migration exists+deleteLegacy against concurrent Vault swap on both resume paths, and real parseHelperError classifies rollback metadata cleanup")
    func r03R06R08Round9OperationLockSerializesMigrationDeleteAndParsedHelperError() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-cli-r9-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        actor AsyncGate {
            private var signaled = false
            private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

            func signal() {
                guard !signaled else { return }
                signaled = true
                let pending = waiters.values
                waiters.removeAll()
                for w in pending { w.resume(returning: true) }
            }

            private func cancelWaiter(_ id: UUID) {
                if let waiter = waiters.removeValue(forKey: id) {
                    waiter.resume(returning: false)
                }
            }

            func wait(timeout: Duration = .seconds(5)) async throws {
                if signaled { return }
                let id = UUID()
                let timeoutTask = Task {
                    try? await Task.sleep(for: timeout)
                    self.cancelWaiter(id)
                }
                defer { timeoutTask.cancel() }
                let didSignal = await withTaskCancellationHandler {
                    await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                        if signaled {
                            cont.resume(returning: true)
                        } else {
                            waiters[id] = cont
                        }
                    }
                } onCancel: {
                    Task { await self.cancelWaiter(id) }
                }
                if !didSignal {
                    throw VaultError.processFailure("Timed out or cancelled waiting on AsyncGate.")
                }
            }
        }
        final class EventRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [String] = []
            func append(_ event: String) { lock.withLock { events.append(event) } }
            var value: [String] { lock.withLock { events } }
        }

        // 1a. Migration enters critical section (`operation.lock`) first on BOTH resume paths
        //     (`deferred-cleanup` AND `interrupted-merge`). After `exists` confirms `rev-A`,
        //     pause inside the critical section and fire a concurrent `storeSecretAtomically`
        //     swapping A -> B. The writer MUST block on `operation.lock` until `deleteLegacySecret`
        //     completes (Vault still holds A at deletion time; zero deadlock with inner `providers.lock`!).
        for (caseName, storageModeLine) in [
            ("deferred-cleanup-first", #""storage_mode": "vault_data_protection""#),
            ("interrupted-merge-first", #""storage_mode": "legacy_login_keychain""#),
        ] {
            let subRoot = root.appendingPathComponent(caseName, isDirectory: true)
            try FileManager.default.createDirectory(at: subRoot, withIntermediateDirectories: true)
            let settingsURL = subRoot.appendingPathComponent("codex-settings.json")
            try Data("""
            {
              "providers": [
                {
                  "id": "openrouter",
                  "name": "OpenRouter",
                  "base_url": "https://openrouter.ai/api/v1",
                  "model": "gpt-5",
                  "environment_key": "OPENROUTER_API_KEY",
                  \(storageModeLine)
                }
              ]
            }
            """.utf8).write(to: settingsURL)

            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: subRoot)
            let keychain = VaultKeychainClient.inMemory()
            let committedA = try await vaultStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "openrouter",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-A",
                    accessPolicy: .unattended
                ),
                reason: "seed-A",
                keychain: keychain,
                revision: "rev-A"
            )
            let checkpointURL = subRoot.appendingPathComponent(".migrate-pending.json")
            let cp = VaultMigrationEngine.PendingMigrationEntry(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseURL: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                legacySecretSHA256: VaultMigrationEngine.sha256Hex("sk-A"),
                vaultRevision: try #require(committedA.revision),
                accessPolicy: .unattended
            )
            try JSONEncoder().encode([cp.key: cp]).write(to: checkpointURL)

            let verifiedGate = AsyncGate()
            let allowLegacyDelete = AsyncGate()
            let events = EventRecorder()
            let writerFinished = EventRecorder()
            let verifyCallCount = EventRecorder()

            let engine = VaultMigrationEngine(
                settingsURLForPlugin: { _ in settingsURL },
                metadataForProvider: { pluginID, providerID in
                    try vaultStore.metadataThrowing(pluginID: pluginID, providerID: providerID)
                },
                verifyVaultExists: { _, _, _, _, _ in true },
                verifyVaultExistsWithPolicy: { pluginID, providerID, url, auth, expectedRev, expectedPolicy in
                    let eval = try VaultExistsEvaluator.evaluate(
                        pluginID: pluginID,
                        providerID: providerID,
                        expectedURL: url,
                        expectedAuth: auth,
                        expectedRevision: expectedRev,
                        expectedPolicy: expectedPolicy,
                        keychain: keychain,
                        metadataStore: vaultStore
                    )
                    let ok = try eval.requireVerifiedMatch(pluginID: pluginID, providerID: providerID)
                    verifyCallCount.append("v")
                    // For `interrupted-merge`, the first `verifyCommittedRevision` runs BEFORE settings merge;
                    // the second runs inside `verifyAndDeleteLegacyAtomically` holding `operation.lock`!
                    let isFinalCheck = (caseName == "deferred-cleanup-first") || (verifyCallCount.value.count >= 2)
                    if ok && isFinalCheck {
                        events.append("exists-confirmed")
                        await verifiedGate.signal()
                        try await allowLegacyDelete.wait()
                    }
                    return ok
                },
                storeVaultSecret: { _, _, _, _, _ in throw VaultError.entryAlreadyExists("unexpected") },
                readLegacySecret: { _ in "sk-A" },
                deleteLegacySecret: { _ in
                    events.append("legacy-deleted")
                    return errSecSuccess
                },
                targetPolicy: .unattended,
                explicitPolicyRequested: true,
                checkpointFileURL: checkpointURL,
                operationLockDirectoryURL: vaultStore.fileURL.deletingLastPathComponent(),
                logProgress: { _ in }
            )

            let migrateTask = Task.detached {
                defer { Task { await verifiedGate.signal() } }
                return try await engine.migrate(plugins: [.codex], deleteLegacy: true)
            }
            defer { Task { await allowLegacyDelete.signal() } }

            try await verifiedGate.wait()
            // Start concurrent writer swapping A -> B while migration holds `operation.lock`.
            let writerTask = Task.detached {
                _ = try await vaultStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "openrouter",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-B",
                        accessPolicy: .unattended
                    ),
                    reason: "concurrent-swap-B",
                    keychain: keychain,
                    revision: "rev-B"
                )
                events.append("writer-committed-B")
                writerFinished.append("done")
            }

            // Writer MUST stay blocked on `operation.lock` until migration completes `deleteLegacySecret`!
            try await Task.sleep(for: .milliseconds(60))
            #expect(writerFinished.value.isEmpty)
            #expect(try await keychain.load("codex", "openrouter", "verify").secret == "sk-A")

            await allowLegacyDelete.signal()
            let outcome = try await migrateTask.value
            try await writerTask.value
            #expect(outcome.migrated.count == 1)
            #expect(events.value == ["exists-confirmed", "legacy-deleted", "writer-committed-B"])
        }

        // 1b. Writer enters `operation.lock` first, swaps A -> B with `beforeCommit` failure (index stays `rev-A`),
        //     and concurrent migration waits on `operation.lock` -> then observes `rev-B` and preserves Legacy Key A!
        do {
            let subRoot = root.appendingPathComponent("writer-first", isDirectory: true)
            try FileManager.default.createDirectory(at: subRoot, withIntermediateDirectories: true)
            let settingsURL = subRoot.appendingPathComponent("codex-settings.json")
            try Data("""
            {
              "providers": [
                {
                  "id": "openrouter",
                  "name": "OpenRouter",
                  "base_url": "https://openrouter.ai/api/v1",
                  "model": "gpt-5",
                  "environment_key": "OPENROUTER_API_KEY",
                  "storage_mode": "vault_data_protection"
                }
              ]
            }
            """.utf8).write(to: settingsURL)

            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: subRoot)
            let memKeychain = VaultKeychainClient.inMemory()
            let committedA = try await vaultStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "openrouter",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-A",
                    accessPolicy: .unattended
                ),
                reason: "seed-A",
                keychain: memKeychain,
                revision: "rev-A"
            )
            let checkpointURL = subRoot.appendingPathComponent(".migrate-pending.json")
            let cp = VaultMigrationEngine.PendingMigrationEntry(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseURL: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                legacySecretSHA256: VaultMigrationEngine.sha256Hex("sk-A"),
                vaultRevision: try #require(committedA.revision),
                accessPolicy: .unattended
            )
            try JSONEncoder().encode([cp.key: cp]).write(to: checkpointURL)

            let writerEntered = AsyncGate()
            let releaseWriter = AsyncGate()
            var gatedKC = memKeychain
            gatedKC.store = { record, reason in
                await writerEntered.signal()
                try await releaseWriter.wait()
                try await memKeychain.store(record, reason)
            }
            let gatedSnapshot = gatedKC

            let writerTask = Task.detached {
                defer { Task { await writerEntered.signal() } }
                do {
                    _ = try await vaultStore.storeSecretAtomically(
                        record: VaultProviderSecretRecord(
                            pluginID: "codex",
                            providerID: "openrouter",
                            allowedBaseUrl: "https://openrouter.ai/api/v1",
                            authHeader: .authorizationBearer,
                            secret: "sk-B",
                            accessPolicy: .unattended
                        ),
                        reason: "writer-first-B",
                        keychain: gatedSnapshot,
                        revision: "rev-B",
                        beforeCommit: { throw VaultError.processFailure("rename failed") }
                    )
                } catch VaultError.partialCommit {
                    // Expected
                }
            }
            defer { Task { await releaseWriter.signal() } }
            try await writerEntered.wait()

            let legacyDeletes = EventRecorder()
            let engine = VaultMigrationEngine(
                settingsURLForPlugin: { _ in settingsURL },
                metadataForProvider: { pluginID, providerID in
                    try vaultStore.metadataThrowing(pluginID: pluginID, providerID: providerID)
                },
                verifyVaultExists: { _, _, _, _, _ in true },
                verifyVaultExistsWithPolicy: { pluginID, providerID, url, auth, expectedRev, expectedPolicy in
                    let eval = try VaultExistsEvaluator.evaluate(
                        pluginID: pluginID,
                        providerID: providerID,
                        expectedURL: url,
                        expectedAuth: auth,
                        expectedRevision: expectedRev,
                        expectedPolicy: expectedPolicy,
                        keychain: memKeychain,
                        metadataStore: vaultStore
                    )
                    return try eval.requireVerifiedMatch(pluginID: pluginID, providerID: providerID)
                },
                storeVaultSecret: { _, _, _, _, _ in throw VaultError.entryAlreadyExists("unexpected") },
                readLegacySecret: { _ in "sk-A" },
                deleteLegacySecret: { _ in
                    legacyDeletes.append("deleted")
                    return errSecSuccess
                },
                targetPolicy: .unattended,
                explicitPolicyRequested: true,
                checkpointFileURL: checkpointURL,
                operationLockDirectoryURL: vaultStore.fileURL.deletingLastPathComponent(),
                logProgress: { _ in }
            )

            let migrateTask = Task.detached {
                try await engine.migrate(plugins: [.codex], deleteLegacy: true)
            }
            try await Task.sleep(for: .milliseconds(50))
            await releaseWriter.signal()
            try await writerTask.value
            let outcome = try await migrateTask.value
            #expect(outcome.migrated.isEmpty)
            #expect(outcome.skipped.first?.objectValue?["reason"]?.stringValue == "vault_binding_conflict")
            #expect(legacyDeletes.value.isEmpty)
        }

        // 2. R04 / R08 P3: Real `VaultHelperClient.parseHelperError` output with `[vault_partial_commit]` prefix
        //    is accurately classified as `vault_rollback_metadata_cleanup_failed` in `VaultMigrationEngine`!
        let parsedSubRoot = root.appendingPathComponent("parsed-helper-err", isDirectory: true)
        try FileManager.default.createDirectory(at: parsedSubRoot, withIntermediateDirectories: true)
        let parsedSettingsURL = parsedSubRoot.appendingPathComponent("codex-settings.json")
        try Data("""
        {
          "providers": [
            {
              "id": "openrouter",
              "name": "OpenRouter",
              "base_url": "https://openrouter.ai/api/v1",
              "model": "gpt-5",
              "environment_key": "OPENROUTER_API_KEY",
              "storage_mode": "legacy_login_keychain"
            }
          ]
        }
        """.utf8).write(to: parsedSettingsURL)

        let parsedRollbackError = VaultHelperClient.parseHelperError(
            stderr: Data("[vault_partial_commit] Deleted Keychain secret for codex/openrouter, but cleaning up its companion metadata failed (OSStatus -36). Retry delete to complete cleanup.\n".utf8),
            stdout: Data(),
            exitCode: 1
        )
        let parsedEngine = VaultMigrationEngine(
            settingsURLForPlugin: { _ in parsedSettingsURL },
            metadataForProvider: { _, _ in nil },
            verifyVaultExists: { _, _, _, _, _ in false },
            storeVaultSecret: { pluginID, providerID, url, auth, _ in
                try Data("""
                {
                  "providers": [
                    {
                      "id": "openrouter",
                      "name": "OpenRouter",
                      "base_url": "https://changed.example/v1",
                      "model": "gpt-5",
                      "environment_key": "OPENROUTER_API_KEY",
                      "storage_mode": "legacy_login_keychain"
                    }
                  ]
                }
                """.utf8).write(to: parsedSettingsURL)
                return VaultProviderMetadata(
                    pluginID: pluginID,
                    providerID: providerID,
                    allowedBaseUrl: url,
                    authHeader: auth,
                    revision: "rev-w",
                    accessPolicy: .unattended
                )
            },
            removeVaultSecretIfRevision: { _, _, _ in
                throw parsedRollbackError
            },
            readLegacySecret: { _ in "sk-legacy" },
            deleteLegacySecret: { _ in errSecSuccess },
            checkpointFileURL: parsedSubRoot.appendingPathComponent(".migrate-pending.json"),
            logProgress: { _ in }
        )
        let parsedOutcome = try await parsedEngine.migrate(plugins: [.codex], deleteLegacy: false)
        let parsedSkipped = try #require(parsedOutcome.skipped.first?.objectValue)
        #expect(parsedSkipped["vault_rollback_metadata_cleanup_failed"]?.boolValue == true)
        #expect(parsedSkipped["vault_rollback_revision"]?.stringValue == "rev-w")
        #expect(parsedSkipped["vault_rollback_index_stale"] == nil)
        #expect(VaultMigrateCommand.formatTextSummary(parsedOutcome).contains("ctrlx vault rm --plugin codex --provider openrouter --if-revision rev-w"))
    }

    @Test("R04 & R08 (Round 10): Revision-guarded `ctrlx vault rm --if-revision` cleans orphaned metadata safely and protects concurrently written credentials")
    func r04R08Round10RevisionGuardedVaultRemoveProtectsConcurrentReplacement() async throws {
        // 1. CLI parsing for `--if-revision` and rejection of blank revision flag.
        let parsedConditional = try #require(try VaultCommand.parseAsRoot([
            "rm", "--plugin", "codex", "--provider", "openrouter", "--if-revision", "rev-A",
        ]) as? VaultRemoveCommand)
        #expect(parsedConditional.ifRevision == "rev-A")

        let parsedUnconditional = try #require(try VaultCommand.parseAsRoot([
            "rm", "--plugin", "codex", "--provider", "openrouter",
        ]) as? VaultRemoveCommand)
        #expect(parsedUnconditional.ifRevision == nil)

        await #expect(throws: ValidationError.self) {
            try await VaultRemoveCommand.executeRemove(
                plugin: "codex",
                provider: "openrouter",
                ifRevision: "   ",
                removeSecret: { _, _ in Issue.record("Blank --if-revision must not fall back to unconditional delete") },
                removeSecretIfRevision: { _, _, _ in Issue.record("Blank --if-revision must fail validation"); return false }
            )
        }

        // 2. End-to-end against real `VaultMetadataStore.removeSecretAtomically`:
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-cli-r10-rm-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VaultMetadataStore(ctrlxRootDirectory: root)
        let keychain = VaultKeychainClient.inMemory()

        // 2a. Idempotent cleanup when secret A was already deleted (only stale index `rev-A` left, no concurrent replacement).
        try store.upsert(.init(
            pluginID: "codex",
            providerID: "openrouter",
            allowedBaseUrl: "https://openrouter.ai/api/v1",
            authHeader: .authorizationBearer,
            revision: "rev-A",
            accessPolicy: .unattended
        ))
        try await VaultRemoveCommand.executeRemove(
            plugin: "codex",
            provider: "openrouter",
            ifRevision: "rev-A",
            removeSecret: { _, _ in Issue.record("Must use conditional remove when --if-revision is provided") },
            removeSecretIfRevision: { plugin, provider, expectedRev in
                do {
                    try await store.removeSecretAtomically(
                        pluginID: plugin,
                        providerID: provider,
                        reason: "cli-rm-conditional",
                        keychain: keychain,
                        expectedRevision: expectedRev
                    )
                    return true
                } catch VaultError.revisionMismatch {
                    return false
                }
            }
        )
        #expect(store.metadata(pluginID: "codex", providerID: "openrouter") == nil)

        // 2b. Concurrent replacement B (`rev-B`, committed) before user runs guided `ctrlx vault rm --if-revision rev-A`
        //     MUST throw `revisionMismatch` and leave credential B untouched!
        _ = try await store.storeSecretAtomically(
            record: VaultProviderSecretRecord(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                secret: "sk-B-live",
                accessPolicy: .touchID
            ),
            reason: "concurrent-B",
            keychain: keychain,
            revision: "rev-B"
        )
        do {
            try await VaultRemoveCommand.executeRemove(
                plugin: "codex",
                provider: "openrouter",
                ifRevision: "rev-A",
                removeSecret: { _, _ in Issue.record("Must not delete unconditionally") },
                removeSecretIfRevision: { plugin, provider, expectedRev in
                    do {
                        try await store.removeSecretAtomically(
                            pluginID: plugin,
                            providerID: provider,
                            reason: "cli-rm-stale",
                            keychain: keychain,
                            expectedRevision: expectedRev
                        )
                        return true
                    } catch VaultError.revisionMismatch {
                        return false
                    }
                }
            )
            Issue.record("Expected VaultError.revisionMismatch protecting concurrent credential B")
        } catch VaultError.revisionMismatch {
            // Expected
        }
        #expect(try await keychain.load("codex", "openrouter", "verify").secret == "sk-B-live")
        #expect(store.metadata(pluginID: "codex", providerID: "openrouter")?.revision == "rev-B")

        // 2c. Even if concurrent B hit `beforeCommit` failure (index still `rev-A`, Keychain holds `rev-B`),
        //     `--if-revision rev-A` MUST still reject and keep Keychain secret B intact!
        try store.upsert(.init(
            pluginID: "codex",
            providerID: "openrouter",
            allowedBaseUrl: "https://openrouter.ai/api/v1",
            authHeader: .authorizationBearer,
            revision: "rev-A",
            accessPolicy: .touchID
        ))
        do {
            try await VaultRemoveCommand.executeRemove(
                plugin: "codex",
                provider: "openrouter",
                ifRevision: "rev-A",
                removeSecret: { _, _ in Issue.record("Must not delete unconditionally") },
                removeSecretIfRevision: { plugin, provider, expectedRev in
                    do {
                        try await store.removeSecretAtomically(
                            pluginID: plugin,
                            providerID: provider,
                            reason: "cli-rm-stale-partial-index",
                            keychain: keychain,
                            expectedRevision: expectedRev
                        )
                        return true
                    } catch VaultError.revisionMismatch {
                        return false
                    }
                }
            )
            Issue.record("Expected revisionMismatch when Keychain holds rev-B despite stale index rev-A")
        } catch VaultError.revisionMismatch {
            // Expected
        }
        #expect(try await keychain.load("codex", "openrouter", "verify").secret == "sk-B-live")

        // 2d. Preserved path: omitting `--if-revision` invokes unconditional `removeSecret`.
        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var flag = false
            func set() { lock.withLock { flag = true } }
            var value: Bool { lock.withLock { flag } }
        }
        let unconditionalCalled = FlagBox()
        try await VaultRemoveCommand.executeRemove(
            plugin: "codex",
            provider: "openrouter",
            ifRevision: nil,
            removeSecret: { _, _ in unconditionalCalled.set() },
            removeSecretIfRevision: { _, _, _ in Issue.record("Should not call conditional path when nil"); return false }
        )
        #expect(unconditionalCalled.value == true)

        // 3. `VaultMigrateCommand.formatTextSummary` emits `--if-revision` for rollback failures with revision,
        //    and NEVER recommends unconditional `ctrlx vault rm` when revision is absent!
        let withRevSummary = VaultMigrateCommand.formatTextSummary(.init(
            migrated: [],
            skipped: [
                .object([
                    "plugin_id": .string("codex"),
                    "provider_id": .string("p1"),
                    "reason": .string("settings_changed_concurrently"),
                    "vault_rollback_failed": .bool(true),
                    "vault_rollback_revision": .string("rev-fail-1"),
                ]),
            ]
        ))
        #expect(withRevSummary.contains("ctrlx vault rm --plugin codex --provider p1 --if-revision rev-fail-1"))

        let withoutRevSummary = VaultMigrateCommand.formatTextSummary(.init(
            migrated: [],
            skipped: [
                .object([
                    "plugin_id": .string("codex"),
                    "provider_id": .string("p2"),
                    "reason": .string("settings_changed_concurrently"),
                    "vault_rollback_metadata_cleanup_failed": .bool(true),
                ]),
            ]
        ))
        #expect(withoutRevSummary.contains("ctrlx vault ls"))
        #expect(!withoutRevSummary.contains("ctrlx vault rm"))
    }

    @Test("R01 / R03: CLI settings loader rejects 0-byte and malformed schema while missing file returns nil; workflow launch-catalog forwards --working-directory")
    func r01AndR03CLISettingsStrictAndWorkflowLaunchCatalogDir() throws {
        let root = try makeTempDir("cx-cli-r01-r03")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Missing settings.json (ENOENT) -> nil -> Official default.
        let missingURL = root.appendingPathComponent("missing.json")
        #expect(try AgentRunCommand.loadPluginSettingsJSONThrowing(pluginID: "codex", settingsURL: missingURL) == nil)
        let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
        let freshSelection = try AgentRunCommand.resolveLaunchSelection(
            plugin: .codex,
            explicitAccount: nil,
            explicitProvider: nil,
            workingDirectory: root.path,
            pluginSettings: nil,
            registry: registry
        )
        if case let .subscription(sub) = freshSelection {
            #expect(sub.providerID == "openai")
            #expect(!sub.isExplicitOrConfigured)
        } else {
            Issue.record("Expected built-in Official default subscription for fresh install")
        }

        // 2. Existing 0-byte file -> throws VaultError.processFailure (must NOT treat as unconfigured).
        let zeroByteURL = root.appendingPathComponent("empty.json")
        try Data().write(to: zeroByteURL)
        #expect(throws: VaultError.self) {
            _ = try AgentRunCommand.loadPluginSettingsJSONThrowing(pluginID: "codex", settingsURL: zeroByteURL)
        }

        // 3. Malformed `providers: {}`, malformed provider array elements (`{"providers":[{"id":123}]}`),
        //    non-string `default_provider_id` / `native_authentication` / `command_path` -> fail closed across all 3 plugins.
        let badPayloads: [(plugin: String, body: String)] = [
            ("codex", #"{"default_provider_id":"team","providers":{}}"#),
            ("codex", #"{"providers":[{"id":123}]}"#),
            ("claude-code", #"{"providers":[{"id":123}]}"#),
            ("antigravity", #"{"providers":[{"id":123}]}"#),
            ("codex", #"{"providers":[{"id":"p1","name":123,"base_url":"https://api.example","model":"m","environment_key":"OPENAI_API_KEY"}]}"#),
            ("codex", #"{"providers":[{"id":"p1","name":"Team","base_url":"https://api.example","model":"m","models":"bad","environment_key":"OPENAI_API_KEY"}]}"#),
            ("claude-code", #"{"providers":[{"id":"p1","name":"Team","base_url":"https://api.example","model":"m","auth_kind":"bad","environment_key":"ANTHROPIC_API_KEY"}]}"#),
            ("antigravity", #"{"providers":[{"id":"p1","name":"Team","base_url":42}]}"#),
            ("codex", #"{"default_provider_id":123}"#),
            ("antigravity", #"{"native_authentication":false}"#),
            ("codex", #"{"command_path":123}"#),
            ("codex", #"[]"#),
        ]
        for (idx, item) in badPayloads.enumerated() {
            let url = root.appendingPathComponent("bad-\(idx).json")
            try Data(item.body.utf8).write(to: url)
            #expect(throws: VaultError.self) {
                _ = try AgentRunCommand.loadPluginSettingsJSONThrowing(pluginID: item.plugin, settingsURL: url)
            }
        }

        // 4. Valid settings.json parses cleanly for all 3 plugins (preserved path).
        let validCodexURL = root.appendingPathComponent("valid-codex.json")
        try Data(#"{"default_provider_id":"team","providers":[{"id":"team","name":"Team","base_url":"https://api.example","model":"gpt-5.4","environment_key":"OPENAI_API_KEY"}]}"#.utf8)
            .write(to: validCodexURL)
        let parsedCodex = try #require(try AgentRunCommand.loadPluginSettingsJSONThrowing(pluginID: "codex", settingsURL: validCodexURL))
        #expect(parsedCodex["default_provider_id"] as? String == "team")

        let validClaudeURL = root.appendingPathComponent("valid-claude.json")
        try Data(#"{"default_provider_id":"team","providers":[{"id":"team","name":"Team","base_url":"https://api.example","model":"claude-sonnet-4","auth_kind":"api_key","environment_key":"ANTHROPIC_API_KEY"}]}"#.utf8)
            .write(to: validClaudeURL)
        let parsedClaude = try #require(try AgentRunCommand.loadPluginSettingsJSONThrowing(pluginID: "claude-code", settingsURL: validClaudeURL))
        #expect(parsedClaude["default_provider_id"] as? String == "team")

        let validAgyURL = root.appendingPathComponent("valid-agy.json")
        try Data(#"{"native_authentication":"gemini","providers":[{"id":"gw","name":"Gateway","base_url":"https://api.example"}]}"#.utf8)
            .write(to: validAgyURL)
        let parsedAgy = try #require(try AgentRunCommand.loadPluginSettingsJSONThrowing(pluginID: "antigravity", settingsURL: validAgyURL))
        #expect(parsedAgy["native_authentication"] as? String == "gemini")

        // 5. R03: `workflow launch-catalog --working-directory` forwards directory and rejects blank string.
        let cmd = try #require(
            CtrlxCLI.parseNormalized(["workflow", "launch-catalog", "--plugin-id", "codex", "--working-directory", "/work/bound", "--refresh"])
                as? WorkflowLaunchCatalogCommand
        )
        let params = try cmd.parameters()
        #expect(params["plugin_id"] == .string("codex"))
        #expect(params["working_directory"] == .string("/work/bound"))
        #expect(params["refresh"] == .bool(true))

        let blankCmd = try #require(
            CtrlxCLI.parseNormalized(["workflow", "launch-catalog", "--plugin-id", "codex", "--working-directory", "   "])
                as? WorkflowLaunchCatalogCommand
        )
        #expect(throws: ValidationError.self) {
            _ = try blankCmd.parameters()
        }
    }
}
