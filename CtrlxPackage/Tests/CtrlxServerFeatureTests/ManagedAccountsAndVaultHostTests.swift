#if os(macOS)
    import AntigravityPluginCore
    import ClaudeCodePluginCore
    import CodexPluginCore
    @testable import CtrlxCommon
    import CtrlxEncryption
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import CtrlxVaultCore
    import CtrlxVaultProtocol
    import Dependencies
    import Foundation
    import Testing
    @testable import CtrlxServerFeature

    @MainActor
    struct ManagedAccountsAndVaultHostTests {
        @Test
        func pickerMenuLabelFormatsQuotaLimitWarningAndVaultBadge() {
            let normal = AgentProviderOption(
                id: "openai:c1",
                name: "OpenAI · Work Pro",
                kind: .officialSubscription,
                subtitle: "84% left (7d)",
                isLimitReached: false
            )
            #expect(AgentLaunchProviderPicker.menuLabel(for: normal) == "OpenAI · Work Pro — 84% left (7d)")

            let limited = AgentProviderOption(
                id: "openai:c2",
                name: "OpenAI · Personal",
                kind: .officialSubscription,
                subtitle: "Limit reached · resets in 2h",
                isLimitReached: true
            )
            #expect(AgentLaunchProviderPicker.menuLabel(for: limited) == "⚠ OpenAI · Personal — Limit reached · resets in 2h")

            let vault = AgentProviderOption(
                id: "openrouter",
                name: "OpenRouter",
                kind: .customAPI,
                storageBadge: "Vault · Touch ID"
            )
            #expect(AgentLaunchProviderPicker.menuLabel(for: vault) == "OpenRouter [Vault · Touch ID]")
        }

        @Test
        func apiPaneInfoEncodesNonSecretProviderAndAccountAlias() {
            let info = APIPaneInfo(
                id: "%12",
                index: 0,
                isActive: true,
                command: "codex",
                cwd: "/tmp/proj",
                width: 120,
                height: 40,
                windowId: "@1",
                hasAgentSession: true,
                pluginID: "codex",
                agentState: "working",
                providerID: "openai:c1",
                accountAlias: "Work Pro"
            )
            let json = info.toJSONValue()
            #expect(json["provider_id"] == .string("openai:c1"))
            #expect(json["account_alias"] == .string("Work Pro"))
        }

        @Test
        func vaultProviderPresetsCoverCodexAndClaudeAndMarkLoopback() {
            let codexPresets = VaultProviderPreset.presets(for: "codex")
            #expect(codexPresets.contains(where: { $0.id == "codex-openrouter" && !$0.isLoopbackDirect }))
            #expect(codexPresets.contains(where: { $0.id == "codex-ollama" && $0.isLoopbackDirect }))

            let claudePresets = VaultProviderPreset.presets(for: "claude-code")
            #expect(claudePresets.contains(where: { $0.id == "claude-deepseek" && $0.authHeader == .anthropicAuthToken }))
            #expect(claudePresets.contains(where: { $0.id == "claude-openrouter" }))

            #expect(VaultProviderPreset.presets(for: "traex").isEmpty)
        }

        @Test
        func agentProviderOptionBackwardCompatibilityDecodesOldWirePayload() throws {
            let legacyJSON = Data(#"{"id":"openrouter","name":"OpenRouter"}"#.utf8)
            let decoded = try JSONDecoder().decode(AgentProviderOption.self, from: legacyJSON)
            #expect(decoded.id == "openrouter")
            #expect(decoded.name == "OpenRouter")
            #expect(decoded.kind == nil)
            #expect(decoded.subtitle == nil)
            #expect(decoded.isLimitReached == nil)
            #expect(decoded.storageBadge == nil)
        }

        // MARK: - R08: Cross-Host Dashboard Toolbar Restricts Local Actions to Local Host

        @Test
        func dashboardToolbarAccountIsolatesLocalSourceFromRemoteSamePathAccounts() throws {
            let now = Date(timeIntervalSince1970: 1_792_500_000)
            let sharedIdentity = DashboardAccountIdentity(
                providerID: "openai",
                accountID: "u-shared",
                workspaceID: "ws-shared",
                poolID: "codex"
            )
            let remoteOnlyIdentity = DashboardAccountIdentity(
                providerID: "openai",
                accountID: "u-remote",
                workspaceID: "ws-remote",
                poolID: "codex"
            )
            let localAccount = DashboardAccount(
                id: "/Users/alice/.ctrlx/a/c2:codex",
                pluginID: "codex",
                providerName: "Codex",
                label: "shared@example.test",
                configurationLabel: "LocalWork",
                identity: sharedIdentity,
                authentication: .signedIn,
                availability: .available,
                quotaObservedAt: now.addingTimeInterval(-30),
                windows: [.init(id: "primary", title: "7 days", usedPercent: 30, durationMinutes: 10_080, resetsAt: now.addingTimeInterval(3_600))]
            )
            let remoteMergedAccount = DashboardAccount(
                id: "/Users/alice/.ctrlx/a/c1:codex",
                pluginID: "codex",
                providerName: "Codex",
                label: "shared@example.test",
                configurationLabel: "RemoteWork",
                identity: sharedIdentity,
                authentication: .signedIn,
                availability: .available,
                quotaObservedAt: now,
                windows: [.init(id: "primary", title: "7 days", usedPercent: 25, durationMinutes: 10_080, resetsAt: now.addingTimeInterval(3_600))]
            )
            let remoteOnlyAccount = DashboardAccount(
                id: "/Users/alice/.ctrlx/a/c1:codex",
                pluginID: "codex",
                providerName: "Codex",
                label: "remote-only@example.test",
                configurationLabel: "OtherMac",
                identity: remoteOnlyIdentity,
                authentication: .signedIn,
                availability: .available,
                quotaObservedAt: now,
                windows: [.init(id: "primary", title: "7 days", usedPercent: 10, durationMinutes: 10_080, resetsAt: now.addingTimeInterval(3_600))]
            )
            let localHost = DashboardHost(
                id: "local",
                name: "This Mac",
                isLocal: true,
                isConnected: true,
                isSupported: true,
                snapshot: DashboardSnapshot(
                    hostID: UUID(),
                    generatedAt: now,
                    timeZoneIdentifier: "UTC",
                    accounts: [localAccount]
                )
            )
            let remoteHost = DashboardHost(
                id: "remote-mac",
                name: "Office Mac",
                isLocal: false,
                isConnected: true,
                isSupported: true,
                snapshot: DashboardSnapshot(
                    hostID: UUID(),
                    generatedAt: now,
                    timeZoneIdentifier: "UTC",
                    accounts: [remoteMergedAccount, remoteOnlyAccount]
                )
            )

            let toolbarAccounts = DashboardToolbarAccount.accounts(in: [localHost, remoteHost], at: now)
            let merged = try #require(toolbarAccounts.first(where: { $0.account.label == "shared@example.test" }))
            // Even if remote snapshot is fresher, localAccount strictly resolves the local Mac's c2!
            #expect(merged.localAccount?.id == "/Users/alice/.ctrlx/a/c2:codex")

            let remoteOnly = try #require(toolbarAccounts.first(where: { $0.account.label == "remote-only@example.test" }))
            // Purely remote account MUST NOT expose any localAccount even if its path matches a local directory!
            #expect(remoteOnly.localAccount == nil)
        }

        // MARK: - R11: VaultDirectoryWatcher Fires on External Index Replacement

        @Test
        func vaultDirectoryWatcherNotifiesOnExternalIndexWrite() async throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cx-watch-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let stream = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let watcher = VaultDirectoryWatcher(directoryURL: dir, debounceInterval: 0.05) {
                stream.continuation.yield(())
            }
            watcher.start()
            defer { watcher.stop() }

            try await Task.sleep(for: .milliseconds(80))
            let indexFile = dir.appendingPathComponent("accounts.json")
            try Data("{}".utf8).write(to: indexFile, options: .atomic)

            let notified = await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    var iter = stream.stream.makeAsyncIterator()
                    return await iter.next() != nil
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(2))
                    return false
                }
                let result = await group.next() ?? false
                group.cancelAll()
                return result
            }
            #expect(notified)
        }

        // MARK: - R13 & R14: ManagedAccountLoginSheet Uses Login Shell PATH & Keyring Probe

        @Test
        func managedAccountLoginSheetProbesKeyringIdentityFromLoginPathAndRejectsSignedOut() throws {
            let binDir = FileManager.default.temporaryDirectory.appendingPathComponent("cx-gui-bin-\(UUID().uuidString.prefix(6))", isDirectory: true)
            let homeA = binDir.appendingPathComponent("a", isDirectory: true)
            let homeOut = binDir.appendingPathComponent("out", isDirectory: true)
            try FileManager.default.createDirectory(at: homeA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: homeOut, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: binDir) }

            let fakeCodex = binDir.appendingPathComponent("codex-loginpath-test")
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
                        if os.environ.get("CODEX_HOME", "").endswith("/out"):
                            print(json.dumps({"id": mid, "result": {"account": None}}), flush=True)
                        else:
                            print(json.dumps({"id": mid, "result": {"account": {"type": "chatgpt", "email": "gui-keyring@example.test"}}}), flush=True)
                    elif method == "account/rateLimits/read":
                        print(json.dumps({"id": mid, "result": {"accountId": "ws-gui"}}), flush=True)
            """#
            try Data(script.utf8).write(to: fakeCodex)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCodex.path)

            let effectivePath = "\(binDir.path):/usr/bin:/bin"
            let signedIn = ManagedAccountLoginSheet.probeIdentity(
                plugin: .codex,
                command: "codex-loginpath-test",
                configRoot: homeA.path,
                isDefault: false,
                effectivePath: effectivePath
            )
            #expect(signedIn.loggedIn)
            #expect(signedIn.hint == "gui-keyring@example.test")
            #expect(signedIn.identityKey == "openai:ws-gui:gui-keyring@example.test")

            let signedOut = ManagedAccountLoginSheet.probeIdentity(
                plugin: .codex,
                command: "codex-loginpath-test",
                configRoot: homeOut.path,
                isDefault: false,
                effectivePath: effectivePath
            )
            #expect(!signedOut.loggedIn)
        }

        @Test
        func managedAccountLoginSheetHandlesAntigravityNoPlanFreeFallbackAndInteractivePlanSelection() async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("cx-agy-login-sheet-\(UUID().uuidString.prefix(6))", isDirectory: true)
            let freeDir = root.appendingPathComponent("g-free", isDirectory: true)
            let multiDir = root.appendingPathComponent("g-multi", isDirectory: true)
            let paidDir = root.appendingPathComponent("g-paid", isDirectory: true)
            try FileManager.default.createDirectory(at: freeDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: multiDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: paidDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            // Fake agy 1.6+ binary covering all three real flows:
            // 1. Free Google account (mode=free): default unified login fails with exact
            //    "Error: no plan found for this account; launch 'agy' for other billing options",
            //    while AGY_UNIFIED_LOGIN=0 succeeds and writes the legacy file token slot
            //    that normal runtime `login --status` (WITHOUT AGY_UNIFIED_LOGIN=0) verifies.
            // 2. Multi-plan Google account (mode=multi): prints interactive plan prompt on stdout
            //    without trailing newline and reads the selected plan number from stdin.
            // 3. Paid single-plan Google account (mode=paid): default unified login succeeds immediately.
            let fakeAgy = root.appendingPathComponent("fake-agy")
            let script = #"""
            #!/bin/sh
            GEMINI_DIR=""
            if [ "$1" = "--gemini_dir" ]; then
              GEMINI_DIR="$2"
              shift 2
            fi

            APP_DIR="$GEMINI_DIR/antigravity-cli"
            UNIFIED_FLAG="$APP_DIR/antigravity-oauth-token-unified-session"
            UNIFIED_TOKEN="$APP_DIR/antigravity-oauth-token-unified"
            LEGACY_TOKEN="$APP_DIR/antigravity-oauth-token"

            if [ "$1" = "login" ] && [ "$2" = "--status" ]; then
              if [ "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" != "1" ]; then
                printf 'Error: missing file token isolation\n' >&2
                exit 1
              fi
              if [ "$AGY_UNIFIED_LOGIN" = "0" ]; then
                if [ -d "$LEGACY_TOKEN" ]; then
                  printf 'Error: read %s: is a directory\n' "$LEGACY_TOKEN" >&2
                  exit 1
                fi
              else
                if [ -f "$UNIFIED_FLAG" ]; then
                  if [ -d "$UNIFIED_TOKEN" ]; then
                    printf 'Error: read %s: is a directory\n' "$UNIFIED_TOKEN" >&2
                    exit 1
                  fi
                  EMAIL="$(cat "$UNIFIED_TOKEN")"
                  printf 'Signed in as %s.\n' "$EMAIL"
                  exit 0
                fi
                if [ -d "$LEGACY_TOKEN" ]; then
                  printf 'Error: read %s: is a directory\n' "$LEGACY_TOKEN" >&2
                  exit 1
                fi
                if [ -f "$LEGACY_TOKEN" ]; then
                  EMAIL="$(cat "$LEGACY_TOKEN")"
                  printf 'Signed in as %s.\n' "$EMAIL"
                  exit 0
                fi
              fi
              printf 'Error: not signed in\n' >&2
              exit 1
            fi

            if [ "$1" = "login" ]; then
              MODE="${TEST_AGY_MODE:-free}"
              printf 'Opening your browser to sign in with Google...\n'
              printf "If the browser doesn't open automatically, visit:\n\n"
              printf '  https://accounts.google.com/o/oauth2/auth?scope=flexible-api\n\n'
              printf 'Waiting for sign-in to complete...\n'
              mkdir -p "$APP_DIR"
              if [ "$MODE" = "free" ]; then
                if [ "$AGY_UNIFIED_LOGIN" != "0" ]; then
                  printf "Error: no plan found for this account; launch 'agy' for other billing options\n" >&2
                  exit 1
                fi
                printf 'free-user@example.test\n' > "$LEGACY_TOKEN"
                printf 'Signed in as free-user@example.test.\n'
                exit 0
              elif [ "$MODE" = "orgplan" ]; then
                if [ "$AGY_UNIFIED_LOGIN" != "0" ]; then
                  printf "Error: We couldn't load the plans from your organization.\n" >&2
                  exit 1
                fi
                printf 'org-free@example.test\n' > "$LEGACY_TOKEN"
                printf 'Signed in as org-free@example.test.\n'
                exit 0
              elif [ "$MODE" = "multi" ]; then
                printf 'Select a plan for multi@example.test:\n'
                printf '  1. Google AI Pro\n'
                printf '  2. Team Standard\n'
                printf 'Enter plan number (1-2, or q to cancel): '
                IFS= read -r CHOICE || CHOICE=""
                if [ "$CHOICE" != "2" ]; then
                  printf 'Error: login cancelled: no input was entered\n' >&2
                  exit 1
                fi
                printf '1\n' > "$UNIFIED_FLAG"
                printf 'multi@example.test\n' > "$UNIFIED_TOKEN"
                printf 'Signed in as multi@example.test (Team Standard).\n'
                exit 0
              elif [ "$MODE" = "authcode" ]; then
                printf 'Paste the authorization code here: '
                IFS= read -r CODE || CODE=""
                if [ "$CODE" != "4/0ASecretAuthCodeXYZ" ]; then
                  printf 'Error: invalid authorization code\n' >&2
                  exit 1
                fi
                printf '1\n' > "$UNIFIED_FLAG"
                printf 'code-user@example.test\n' > "$UNIFIED_TOKEN"
                printf 'Signed in as code-user@example.test.\n'
                exit 0
              elif [ "$MODE" = "paid" ]; then
                if [ "$AGY_UNIFIED_LOGIN" = "0" ]; then
                  printf 'Error: expected default unified login\n' >&2
                  exit 1
                fi
                printf '1\n' > "$UNIFIED_FLAG"
                printf 'paid-pro@example.test\n' > "$UNIFIED_TOKEN"
                printf 'Signed in as paid-pro@example.test (Google AI Pro).\n'
                exit 0
              fi
            fi
            exit 1
            """#
            try Data(script.utf8).write(to: fakeAgy)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

            let effectivePath = "\(root.path):/usr/bin:/bin"
            try AntigravityAccountProbe.verifyManagedIsolation(
                executable: fakeAgy.path,
                environment: ["PATH": effectivePath]
            )

            // 1. Failing case (free account under default unified login):
            //    Output tail is captured completely (no race) and diagnosis offers Free Google Login.
            let defaultFreeEnv = ManagedAccountLoginSheet.prepareLoginEnvironment(
                plugin: .antigravity,
                configDirectoryPath: freeDir.path,
                effectivePath: effectivePath,
                baseEnvironment: ["TEST_AGY_MODE": "free", ManagedAccountPlugin.antigravityUnifiedLoginKey: "0"],
                useAntigravityLegacyConsumerLogin: false
            )
            #expect(defaultFreeEnv[ManagedAccountPlugin.antigravityUnifiedLoginKey] == nil)
            let streamedFreeChunks = LockIsolated("")
            let defaultFreeResult = await ManagedAccountLoginSheet.runLoginProcess(
                command: fakeAgy.path,
                arguments: ManagedAccountPlugin.antigravity.managedDirectoryPrefixArguments(configDirectoryPath: freeDir.path) + ["login"],
                environment: defaultFreeEnv,
                onOutputChunk: { chunk in
                    streamedFreeChunks.withValue { $0 += chunk }
                }
            )
            #expect(defaultFreeResult.exitCode == 1)
            #expect(defaultFreeResult.output.contains("Error: no plan found for this account; launch 'agy' for other billing options"))
            #expect(streamedFreeChunks.value == defaultFreeResult.output)

            let freeDiagnosis = ManagedAccountLoginSheet.diagnoseLoginFailure(
                plugin: .antigravity,
                exitCode: defaultFreeResult.exitCode,
                output: defaultFreeResult.output,
                usedLegacyConsumerLogin: false
            )
            #expect(freeDiagnosis.antigravityFallbackOffer == .primary)
            #expect(freeDiagnosis.offerAntigravityFreeLogin)
            #expect(ManagedAccountLoginSheet.shouldUseLegacyConsumerLoginOnAliasSubmit(offer: freeDiagnosis.antigravityFallbackOffer))
            #expect(freeDiagnosis.errorMessage.contains("no plan found for this account"))
            #expect(freeDiagnosis.errorMessage.contains("Continue with Standard Google Login"))

            // 1b. Exact live Workspace/custom-domain error ("We couldn't load the plans from your organization.")
            //     promotes Standard Google Login as primary, matches alias Return submit (R04),
            //     and succeeds via AGY_UNIFIED_LOGIN=0 + normal runtime probe!
            let orgDir = root.appendingPathComponent("g-org", isDirectory: true)
            try FileManager.default.createDirectory(at: orgDir, withIntermediateDirectories: true)
            let defaultOrgEnv = ManagedAccountLoginSheet.prepareLoginEnvironment(
                plugin: .antigravity,
                configDirectoryPath: orgDir.path,
                effectivePath: effectivePath,
                baseEnvironment: ["TEST_AGY_MODE": "orgplan"],
                useAntigravityLegacyConsumerLogin: false
            )
            let defaultOrgResult = await ManagedAccountLoginSheet.runLoginProcess(
                command: fakeAgy.path,
                arguments: ManagedAccountPlugin.antigravity.managedDirectoryPrefixArguments(configDirectoryPath: orgDir.path) + ["login"],
                environment: defaultOrgEnv
            )
            #expect(defaultOrgResult.exitCode == 1)
            let orgDiagnosis = ManagedAccountLoginSheet.diagnoseLoginFailure(
                plugin: .antigravity,
                exitCode: defaultOrgResult.exitCode,
                output: defaultOrgResult.output,
                usedLegacyConsumerLogin: false
            )
            #expect(orgDiagnosis.antigravityFallbackOffer == .primary)
            #expect(orgDiagnosis.errorMessage.contains("We couldn't load the plans from your organization."))
            #expect(orgDiagnosis.errorMessage.contains("Continue with Standard Google Login"))
            #expect(ManagedAccountLoginSheet.shouldUseLegacyConsumerLoginOnAliasSubmit(offer: orgDiagnosis.antigravityFallbackOffer))

            let legacyOrgEnv = ManagedAccountLoginSheet.prepareLoginEnvironment(
                plugin: .antigravity,
                configDirectoryPath: orgDir.path,
                effectivePath: effectivePath,
                baseEnvironment: ["TEST_AGY_MODE": "orgplan"],
                useAntigravityLegacyConsumerLogin: true
            )
            let legacyOrgResult = await ManagedAccountLoginSheet.runLoginProcess(
                command: fakeAgy.path,
                arguments: ManagedAccountPlugin.antigravity.managedDirectoryPrefixArguments(configDirectoryPath: orgDir.path) + ["login"],
                environment: legacyOrgEnv
            )
            #expect(legacyOrgResult.exitCode == 0)
            let orgProbed = ManagedAccountLoginSheet.probeIdentity(
                plugin: .antigravity,
                command: fakeAgy.path,
                configRoot: orgDir.path,
                isDefault: false,
                effectivePath: effectivePath
            )
            #expect(orgProbed.loggedIn)
            #expect(orgProbed.hint == "org-free@example.test")
            #expect(orgProbed.identityKey == "google::org-free@example.test")

            // Other non-cancelled Unified Login failure keeps Retry primary and offers secondary Standard Google Login escape hatch.
            let genericDiagnosis = ManagedAccountLoginSheet.diagnoseLoginFailure(
                plugin: .antigravity,
                exitCode: 1,
                output: "Waiting for sign-in to complete...\nError: token exchange failed: timeout\n",
                usedLegacyConsumerLogin: false
            )
            #expect(genericDiagnosis.antigravityFallbackOffer == .secondary)
            #expect(!genericDiagnosis.offerAntigravityFreeLogin)
            #expect(!ManagedAccountLoginSheet.shouldUseLegacyConsumerLoginOnAliasSubmit(offer: genericDiagnosis.antigravityFallbackOffer))
            #expect(genericDiagnosis.errorMessage.contains("Error: token exchange failed: timeout"))
            #expect(genericDiagnosis.errorMessage.contains("Try Standard Google Login"))

            // Cancellation (even alongside a plan error), launch failure (127), already-legacy retry,
            // and other plugins MUST return .none!
            let mixedCancelDiagnosis = ManagedAccountLoginSheet.diagnoseLoginFailure(
                plugin: .antigravity,
                exitCode: 1,
                output: "Error: We couldn't load the plans from your organization.\nError: login cancelled: user aborted\n",
                usedLegacyConsumerLogin: false
            )
            #expect(mixedCancelDiagnosis.antigravityFallbackOffer == .none)
            #expect(!ManagedAccountLoginSheet.shouldUseLegacyConsumerLoginOnAliasSubmit(offer: .none))
            for blockedCode in [Int32(126), 127, 130, 143] {
                let blockedCodeDiagnosis = ManagedAccountLoginSheet.diagnoseLoginFailure(
                    plugin: .antigravity,
                    exitCode: blockedCode,
                    output: "Error: We couldn't load the plans from your organization.\n",
                    usedLegacyConsumerLogin: false
                )
                #expect(blockedCodeDiagnosis.antigravityFallbackOffer == .none)
            }
            let alreadyLegacyDiagnosis = ManagedAccountLoginSheet.diagnoseLoginFailure(
                plugin: .antigravity,
                exitCode: 1,
                output: "Error: We couldn't load the plans from your organization.\n",
                usedLegacyConsumerLogin: true
            )
            #expect(alreadyLegacyDiagnosis.antigravityFallbackOffer == .none)
            let codexDiagnosis = ManagedAccountLoginSheet.diagnoseLoginFailure(
                plugin: .codex,
                exitCode: 1,
                output: "Error: no plan found for this account\n",
                usedLegacyConsumerLogin: false
            )
            #expect(codexDiagnosis.antigravityFallbackOffer == .none)

            // Cleanup helper treats nonexistent path as clean and reports real removal failures.
            let missingPath = root.appendingPathComponent("missing-dir").path
            #expect(ManagedAccountLoginSheet.cleanupFailedLoginDirectory(at: missingPath) == nil)
            let fakeCleanupErr = ManagedAccountLoginSheet.cleanupFailedLoginDirectory(
                at: "/tmp/locked-dir",
                removeItem: { _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [NSLocalizedDescriptionKey: "Permission denied"]) }
            )
            #expect(fakeCleanupErr?.contains("Permission denied") == true)

            // R03: Editing alias clears stale fallback button guidance on .primary/.secondary,
            // while preserving the cleanup-blocked warning when cleanup is still pending.
            let afterPrimaryEdit = ManagedAccountLoginSheet.stateAfterAliasEdit(
                currentOffer: .primary,
                currentErrorMessage: orgDiagnosis.errorMessage,
                blockedCleanupDirectoryPath: nil
            )
            #expect(afterPrimaryEdit.fallbackOffer == .none)
            #expect(afterPrimaryEdit.errorMessage == nil)

            let afterSecondaryEdit = ManagedAccountLoginSheet.stateAfterAliasEdit(
                currentOffer: .secondary,
                currentErrorMessage: genericDiagnosis.errorMessage,
                blockedCleanupDirectoryPath: nil
            )
            #expect(afterSecondaryEdit.fallbackOffer == .none)
            #expect(afterSecondaryEdit.errorMessage == nil)

            let cleanupWarning = "CtrlX could not clean up /tmp/locked-dir (Permission denied)."
            let afterBlockedEdit = ManagedAccountLoginSheet.stateAfterAliasEdit(
                currentOffer: .none,
                currentErrorMessage: cleanupWarning,
                blockedCleanupDirectoryPath: "/tmp/locked-dir"
            )
            #expect(afterBlockedEdit.fallbackOffer == .none)
            #expect(afterBlockedEdit.errorMessage == cleanupWarning)

            // R02: Cancel waits for a delayed-exit child process BEFORE removing its temporary directory
            // (so files written during SIGTERM teardown are completely deleted), and cleanup failures
            // across cancellation / mid-verification dismissal stay enforced by ManagedAccountLoginCleanupGate.
            let delayedDir = root.appendingPathComponent("g-delayed-cancel", isDirectory: true)
            let delayedMarker = root.appendingPathComponent("delayed-wrote-late-file")
            try FileManager.default.createDirectory(at: delayedDir, withIntermediateDirectories: true)
            let delayedScript = root.appendingPathComponent("delayed-exit-agy")
            try Data("""
            #!/bin/sh
            DIR="$1"
            MARKER="$2"
            trap 'sleep 0.15; printf "late-token\\n" > "$DIR/late-token"; printf "wrote\\n" > "$MARKER"; exit 0' TERM
            printf 'READY\\n'
            while true; do sleep 0.05; done
            """.utf8).write(to: delayedScript)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: delayedScript.path)

            let cleanupGate = ManagedAccountLoginCleanupGate()
            let processReady = AsyncStream<Bool>.makeStream()
            let readyBuffer = LockIsolated("")
            let delayedProcBox = LockIsolated<Process?>(nil)
            var killWatch: Task<Void, Never>?
            defer {
                killWatch?.cancel()
                if let proc = delayedProcBox.value, proc.isRunning {
                    proc.terminate()
                    kill(proc.processIdentifier, SIGKILL)
                }
            }
            _ = cleanupGate.enqueueAttempt(for: "antigravity") { predecessor in
                _ = await cleanupGate.ensureReadyForNewAttempt(for: "antigravity", after: predecessor)
                defer { processReady.continuation.finish() }
                _ = await ManagedAccountLoginSheet.runLoginProcess(
                    command: delayedScript.path,
                    arguments: [delayedDir.path, delayedMarker.path],
                    environment: ["PATH": "/usr/bin:/bin"],
                    onProcessStarted: { proc, _ in
                        delayedProcBox.setValue(proc)
                    },
                    onOutputChunk: { chunk in
                        let isReady = readyBuffer.withValue { buf -> Bool in
                            buf += chunk
                            return buf.contains("READY")
                        }
                        if isReady {
                            processReady.continuation.yield(true)
                            processReady.continuation.finish()
                        }
                    }
                )
                _ = cleanupGate.cleanupFailedDirectory(at: delayedDir.path, for: "antigravity")
            }

            let gotReady = await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    var readyIter = processReady.stream.makeAsyncIterator()
                    return await readyIter.next() == true
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(5))
                    return false
                }
                let result = await group.next() ?? false
                group.cancelAll()
                return result
            }
            #expect(gotReady)
            let runningDelayed = try #require(delayedProcBox.value)
            killWatch = ManagedAccountLoginSheet.terminateProcess(runningDelayed, sigkillGrace: .seconds(5))

            // A second attempt starting immediately MUST wait for the exiting process + cleanup first!
            let blockedAfterCancelBox = LockIsolated<(path: String, error: String)?>(nil)
            let retryTask = cleanupGate.enqueueAttempt(for: "antigravity") { predecessor in
                let result = await cleanupGate.ensureReadyForNewAttempt(for: "antigravity", after: predecessor)
                blockedAfterCancelBox.setValue(result)
            }
            await retryTask.value
            killWatch?.cancel()
            #expect(blockedAfterCancelBox.value == nil)
            #expect(FileManager.default.fileExists(atPath: delayedMarker.path))
            #expect(!FileManager.default.fileExists(atPath: delayedDir.path))
            #expect(!cleanupGate.hasInFlightAttempt(for: "antigravity"))

            // R02 (Round 2): Rapid A -> B -> C close/reopen sequences serialize strictly in FIFO order
            // without circular wait (B waiting on C while C waits on B).
            let releaseA = AsyncStream<Void>.makeStream()
            let aStarted = AsyncStream<Void>.makeStream()
            let order = LockIsolated<[String]>([])
            _ = cleanupGate.enqueueAttempt(for: "antigravity") { predecessor in
                _ = await cleanupGate.ensureReadyForNewAttempt(for: "antigravity", after: predecessor)
                order.withValue { $0.append("A-start") }
                aStarted.continuation.yield(())
                aStarted.continuation.finish()
                var iter = releaseA.stream.makeAsyncIterator()
                _ = await iter.next()
                order.withValue { $0.append("A-end") }
            }
            var aStartedIter = aStarted.stream.makeAsyncIterator()
            _ = await aStartedIter.next()

            let taskB = cleanupGate.enqueueAttempt(for: "antigravity") { predecessor in
                _ = await cleanupGate.ensureReadyForNewAttempt(for: "antigravity", after: predecessor)
                order.withValue { $0.append("B-cancelled") }
            }
            let taskC = cleanupGate.enqueueAttempt(for: "antigravity") { predecessor in
                _ = await cleanupGate.ensureReadyForNewAttempt(for: "antigravity", after: predecessor)
                order.withValue { $0.append("C-start") }
                order.withValue { $0.append("C-end") }
            }
            #expect(cleanupGate.hasInFlightAttempt(for: "antigravity"))
            releaseA.continuation.yield(())
            releaseA.continuation.finish()

            let abcCompleted = await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    await taskB.value
                    await taskC.value
                    return true
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(5))
                    return false
                }
                let result = await group.next() ?? false
                group.cancelAll()
                return result
            }
            #expect(abcCompleted)
            #expect(order.value == ["A-start", "A-end", "B-cancelled", "C-start", "C-end"])
            #expect(!cleanupGate.hasInFlightAttempt(for: "antigravity"))

            // R02b: When a cancelled/dismissed attempt's cleanup fails, ManagedAccountLoginCleanupGate
            // records the path and blocks a subsequent retry (even on a reopened sheet) until removal succeeds.
            let stuckDir = root.appendingPathComponent("g-stuck-cleanup", isDirectory: true)
            try FileManager.default.createDirectory(at: stuckDir, withIntermediateDirectories: true)
            let allowRemoval = LockIsolated(false)
            _ = cleanupGate.enqueueAttempt(for: "antigravity") { predecessor in
                _ = await cleanupGate.ensureReadyForNewAttempt(for: "antigravity", after: predecessor)
                try? await Task.sleep(for: .milliseconds(50))
                _ = cleanupGate.cleanupFailedDirectory(
                    at: stuckDir.path,
                    for: "antigravity",
                    removeItem: { path in
                        if allowRemoval.value {
                            try FileManager.default.removeItem(atPath: path)
                        } else {
                            throw NSError(
                                domain: NSPOSIXErrorDomain,
                                code: Int(EACCES),
                                userInfo: [NSLocalizedDescriptionKey: "Directory locked"]
                            )
                        }
                    }
                )
            }

            let stillLockedBox = LockIsolated<(path: String, error: String)?>(nil)
            let checkLockedTask = cleanupGate.enqueueAttempt(for: "antigravity") { predecessor in
                let result = await cleanupGate.ensureReadyForNewAttempt(
                    for: "antigravity",
                    after: predecessor,
                    removeItem: { path in
                        if allowRemoval.value {
                            try FileManager.default.removeItem(atPath: path)
                        } else {
                            throw NSError(
                                domain: NSPOSIXErrorDomain,
                                code: Int(EACCES),
                                userInfo: [NSLocalizedDescriptionKey: "Directory locked"]
                            )
                        }
                    }
                )
                stillLockedBox.setValue(result)
            }
            await checkLockedTask.value
            #expect(stillLockedBox.value?.path == stuckDir.path)
            #expect(stillLockedBox.value?.error.contains("Directory locked") == true)
            #expect(cleanupGate.blockedPath(for: "antigravity") == stuckDir.path)

            // Once removal succeeds (e.g. user cleared the directory), the gate auto-recovers cleanly.
            allowRemoval.setValue(true)
            let recoveredBox = LockIsolated<(path: String, error: String)?>(nil)
            let recoverTask = cleanupGate.enqueueAttempt(for: "antigravity") { predecessor in
                let result = await cleanupGate.ensureReadyForNewAttempt(for: "antigravity", after: predecessor)
                recoveredBox.setValue(result)
            }
            await recoverTask.value
            #expect(recoveredBox.value == nil)
            #expect(cleanupGate.blockedPath(for: "antigravity") == nil)
            #expect(!FileManager.default.fileExists(atPath: stuckDir.path))
            #expect(!cleanupGate.hasInFlightAttempt(for: "antigravity"))

            // 2. Retry with Free Google Login (AGY_UNIFIED_LOGIN=0) succeeds and normal runtime probe verifies it!
            try AntigravityAccountProbe.verifyLegacyConsumerIsolation(
                executable: fakeAgy.path,
                environment: ["PATH": effectivePath]
            )
            let legacyFreeEnv = ManagedAccountLoginSheet.prepareLoginEnvironment(
                plugin: .antigravity,
                configDirectoryPath: freeDir.path,
                effectivePath: effectivePath,
                baseEnvironment: ["TEST_AGY_MODE": "free"],
                useAntigravityLegacyConsumerLogin: true
            )
            #expect(legacyFreeEnv[ManagedAccountPlugin.antigravityUnifiedLoginKey] == "0")
            let legacyFreeResult = await ManagedAccountLoginSheet.runLoginProcess(
                command: fakeAgy.path,
                arguments: ManagedAccountPlugin.antigravity.managedDirectoryPrefixArguments(configDirectoryPath: freeDir.path) + ["login"],
                environment: legacyFreeEnv
            )
            #expect(legacyFreeResult.exitCode == 0)
            let freeProbed = ManagedAccountLoginSheet.probeIdentity(
                plugin: .antigravity,
                command: fakeAgy.path,
                configRoot: freeDir.path,
                isDefault: false,
                effectivePath: effectivePath
            )
            #expect(freeProbed.loggedIn)
            #expect(freeProbed.hint == "free-user@example.test")
            #expect(freeProbed.identityKey == "google::free-user@example.test")

            // 3. Multi-plan interactive prompt: open stdin channel receives selection live without EOF cancel!
            let multiEnv = ManagedAccountLoginSheet.prepareLoginEnvironment(
                plugin: .antigravity,
                configDirectoryPath: multiDir.path,
                effectivePath: effectivePath,
                baseEnvironment: ["TEST_AGY_MODE": "multi"],
                useAntigravityLegacyConsumerLogin: false
            )
            let inputChannelBox = LockIsolated<ManagedAccountLoginSheet.LoginInputChannel?>(nil)
            let multiBuffer = LockIsolated("")
            let sentReply = LockIsolated(false)
            let multiResult = await ManagedAccountLoginSheet.runLoginProcess(
                command: fakeAgy.path,
                arguments: ManagedAccountPlugin.antigravity.managedDirectoryPrefixArguments(configDirectoryPath: multiDir.path) + ["login"],
                environment: multiEnv,
                onProcessStarted: { _, channel in
                    inputChannelBox.setValue(channel)
                    if !sentReply.value, AntigravityAccountProbe.loginOutputIndicatesInteractivePrompt(multiBuffer.value) {
                        sentReply.setValue(true)
                        _ = channel.sendLine("2")
                    }
                },
                onOutputChunk: { chunk in
                    let accumulated = multiBuffer.withValue { buf -> String in
                        buf += chunk
                        return buf
                    }
                    if !sentReply.value,
                       AntigravityAccountProbe.loginOutputIndicatesInteractivePrompt(accumulated),
                       let channel = inputChannelBox.value {
                        sentReply.setValue(true)
                        _ = channel.sendLine("2")
                    }
                }
            )
            #expect(sentReply.value)
            #expect(multiResult.exitCode == 0)
            #expect(multiResult.output.contains("Signed in as multi@example.test"))
            // Writing after process exit must fail cleanly without crashing (SIGPIPE safe).
            #expect(inputChannelBox.value?.sendLine("late") == false)
            let multiProbed = ManagedAccountLoginSheet.probeIdentity(
                plugin: .antigravity,
                command: fakeAgy.path,
                configRoot: multiDir.path,
                isDefault: false,
                effectivePath: effectivePath
            )
            #expect(multiProbed.loggedIn)
            #expect(multiProbed.hint == "multi@example.test")

            // 3b. R02 & R03: InteractivePromptState hides submitted prompts immediately (blocking
            //     duplicate submission across whitespace/ANSI chunks), re-opens only on a new prompt,
            //     and NEVER echoes sensitive authorization/verification codes into copyable outputLog.
            var promptState = ManagedAccountLoginSheet.InteractivePromptState()
            var simulatedLog = "Select a plan:\nEnter plan number (1-2, or q to cancel): "
            promptState.recordCLIOutputChunk(simulatedLog)
            #expect(promptState.activePromptKind(for: simulatedLog) == .selection)
            simulatedLog += promptState.recordSubmission(
                input: "2",
                promptKind: .selection,
                currentOutputLog: simulatedLog
            )
            // Immediately after submission (before CLI prints anything new), input must hide!
            #expect(promptState.activePromptKind(for: simulatedLog) == nil)
            // Whitespace or ANSI control noise must not re-open the already-answered prompt.
            promptState.recordCLIOutputChunk("  \n")
            #expect(promptState.activePromptKind(for: simulatedLog) == nil)
            promptState.recordCLIOutputChunk("\u{001B}[2K")
            simulatedLog += "\u{001B}[2K"
            #expect(promptState.activePromptKind(for: simulatedLog) == nil)
            // A genuine new CLI prompt cleanly re-enables input.
            let retryPrompt = "Invalid selection.\nEnter plan number (1-2, or q to cancel): "
            promptState.recordCLIOutputChunk(retryPrompt)
            simulatedLog += retryPrompt
            #expect(promptState.activePromptKind(for: simulatedLog) == .selection)

            // R02: End-to-end sensitive auth-code prompt sends exact secret to CLI stdin
            // while keeping the secret completely absent from outputLog.
            let authCodeDir = root.appendingPathComponent("g-authcode", isDirectory: true)
            try FileManager.default.createDirectory(at: authCodeDir, withIntermediateDirectories: true)
            let authCodeEnv = ManagedAccountLoginSheet.prepareLoginEnvironment(
                plugin: .antigravity,
                configDirectoryPath: authCodeDir.path,
                effectivePath: effectivePath,
                baseEnvironment: ["TEST_AGY_MODE": "authcode"],
                useAntigravityLegacyConsumerLogin: false
            )
            let secretCode = "4/0ASecretAuthCodeXYZ"
            let authChannelBox = LockIsolated<ManagedAccountLoginSheet.LoginInputChannel?>(nil)
            let authPromptBox = LockIsolated((state: ManagedAccountLoginSheet.InteractivePromptState(), log: "", sent: false))
            let authCodeResult = await ManagedAccountLoginSheet.runLoginProcess(
                command: fakeAgy.path,
                arguments: ManagedAccountPlugin.antigravity.managedDirectoryPrefixArguments(configDirectoryPath: authCodeDir.path) + ["login"],
                environment: authCodeEnv,
                onProcessStarted: { _, channel in
                    authChannelBox.setValue(channel)
                    authPromptBox.withValue { box in
                        guard !box.sent,
                              let kind = box.state.activePromptKind(for: box.log) else { return }
                        #expect(kind == .sensitiveCode)
                        if channel.sendLine(secretCode) {
                            box.sent = true
                            box.log += box.state.recordSubmission(
                                input: secretCode,
                                promptKind: kind,
                                currentOutputLog: box.log
                            )
                            #expect(box.state.activePromptKind(for: box.log) == nil)
                        }
                    }
                },
                onOutputChunk: { chunk in
                    authPromptBox.withValue { box in
                        box.state.recordCLIOutputChunk(chunk)
                        box.log += chunk
                        guard !box.sent,
                              let channel = authChannelBox.value,
                              let kind = box.state.activePromptKind(for: box.log) else { return }
                        #expect(kind == .sensitiveCode)
                        if channel.sendLine(secretCode) {
                            box.sent = true
                            box.log += box.state.recordSubmission(
                                input: secretCode,
                                promptKind: kind,
                                currentOutputLog: box.log
                            )
                            #expect(box.state.activePromptKind(for: box.log) == nil)
                        }
                    }
                }
            )
            #expect(authCodeResult.exitCode == 0)
            let finalAuthSnapshot = authPromptBox.value
            #expect(finalAuthSnapshot.sent)
            #expect(finalAuthSnapshot.log.contains("[response sent]"))
            #expect(!finalAuthSnapshot.log.contains(secretCode))

            // 4. Working path preserved: single-plan paid account succeeds directly under default unified login.
            let paidEnv = ManagedAccountLoginSheet.prepareLoginEnvironment(
                plugin: .antigravity,
                configDirectoryPath: paidDir.path,
                effectivePath: effectivePath,
                baseEnvironment: ["TEST_AGY_MODE": "paid"],
                useAntigravityLegacyConsumerLogin: false
            )
            let paidResult = await ManagedAccountLoginSheet.runLoginProcess(
                command: fakeAgy.path,
                arguments: ManagedAccountPlugin.antigravity.managedDirectoryPrefixArguments(configDirectoryPath: paidDir.path) + ["login"],
                environment: paidEnv
            )
            #expect(paidResult.exitCode == 0)
            let paidProbed = ManagedAccountLoginSheet.probeIdentity(
                plugin: .antigravity,
                command: fakeAgy.path,
                configRoot: paidDir.path,
                isDefault: false,
                effectivePath: effectivePath
            )
            #expect(paidProbed.loggedIn)
            #expect(paidProbed.hint == "paid-pro@example.test")
            #expect(paidProbed.identityKey == "google::paid-pro@example.test")
        }

        // MARK: - R17: HostDashboardService Force Refresh Bypasses 60s TTL Cache

        @Test
        func hostDashboardServiceForceRefreshBypassesCacheAndReturnsFreshQuotas() async {
            let reporter = StubAccountReporter()
            let hostID = UUID()
            let now = Date()
            let source = HostDashboardService.Source(id: "codex", name: "Codex", reporter: reporter)

            await withDependencies {
                $0[HostResourceClient.self] = .init(
                    cpuTicks: { [1, 0, 1, 0] },
                    memory: { .init(totalBytes: 1_024, usedBytes: 512, compressedBytes: 0, swapBytes: 0, pressure: .normal) },
                    disk: { path in .init(id: path, name: "Disk", totalBytes: 1_024, availableBytes: 512) }
                )
            } operation: {
                let service = HostDashboardService()

                // First force refresh loads initial count 1.
                let first = await service.snapshot(
                    hostID: hostID, paths: [], sources: [source], usage: nil, workingAgentCount: 0, at: now, forceRefresh: true
                )
                #expect(first.accounts.first?.label == "obs-1@example.test")

                // Passive read 5s later reuses cached value without querying reporter again.
                let cached = await service.snapshot(
                    hostID: hostID, paths: [], sources: [source], usage: nil, workingAgentCount: 0, at: now.addingTimeInterval(5), forceRefresh: false
                )
                #expect(cached.accounts.first?.label == "obs-1@example.test")
                #expect(await reporter.calls == 1)

                // Explicit forceRefresh 6s later bypasses 60s TTL and returns obs-2 immediately.
                let refreshed = await service.snapshot(
                    hostID: hostID, paths: [], sources: [source], usage: nil, workingAgentCount: 0, at: now.addingTimeInterval(6), forceRefresh: true
                )
                #expect(refreshed.accounts.first?.label == "obs-2@example.test")
                #expect(await reporter.calls == 2)
            }
        }

        // MARK: - R07: Vault Restart Preflight Blocks Before Terminating Running Agent

        @Test
        func restartAgentVaultPreflightFailsBeforeTerminatingOldProcess() async throws {
            let terminated = LockIsolated(false)
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%9", sessionName: "work", tmuxWindowId: "@1", currentPath: "/tmp",
                agentSession: .init(paneId: "%9", pluginID: "codex"), claudeSessionID: UUID().uuidString,
                workspaceIdentity: .init(serverID: "12:34", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            )))
            let proof = AgentSessionIdentity(source: source, processID: "4242", runtimeID: "rt-1")
            let proxyArgs = VaultLaunchSpec.buildProxyArguments(
                pluginID: "codex",
                providerID: "openrouter",
                expectURL: "https://openrouter.ai/api/v1",
                envKey: "OPENROUTER_API_KEY",
                targetCommand: "codex",
                targetArguments: []
            )
            let launch = AgentRestartLaunch(
                resume: AgentForkLaunch(command: LaunchCommand(command: "/Applications/CtrlX.app/Contents/Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault", args: proxyArgs))
            )

            await withDependencies {
                $0[VaultHelperClient.self].preflight = { _, _, _ in
                    throw VaultError.touchIDRequired("Mac is locked.")
                }
                $0[AgentRestartProcessClient.self].terminate = { _, _ in
                    terminated.setValue(true)
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                tmux.workflowInputGate = AgentWorkflowInputGate()
                await #expect(throws: VaultError.touchIDRequired("Mac is locked.")) {
                    try await tmux.restartAgent(proof, command: launch, validate: { })
                }
                #expect(!terminated.value)
            }
        }

        // MARK: - R07b: Authorize BEFORE SIGTERM (User Cancel, Timeout, and Pre-Authorized Unwrap)

        @Test(arguments: [VaultError.userCancelled, VaultError.touchIDRequired("Timed out waiting for Touch ID.")])
        func restartAgentVaultAuthorizationFailureAfterPreflightPreservesRunningProcess(authFailure: VaultError) async throws {
            let terminated = LockIsolated(false)
            let preflightRan = LockIsolated(false)
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%10", sessionName: "work", tmuxWindowId: "@2", currentPath: "/tmp",
                agentSession: .init(paneId: "%10", pluginID: "codex"), claudeSessionID: UUID().uuidString,
                workspaceIdentity: .init(serverID: "12:34", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            )))
            let proof = AgentSessionIdentity(source: source, processID: "4343", runtimeID: "rt-2")
            let proxyArgs = VaultLaunchSpec.buildProxyArguments(
                pluginID: "codex",
                providerID: "openrouter",
                expectURL: "https://openrouter.ai/api/v1",
                envKey: "OPENROUTER_API_KEY",
                targetCommand: "codex",
                targetArguments: ["-c", "model_providers.openrouter.base_url=\"\(VaultLaunchSpec.baseURLPlaceholder)\""]
            )
            let launch = AgentRestartLaunch(
                resume: AgentForkLaunch(command: LaunchCommand(command: "/Applications/CtrlX.app/Contents/Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault", args: proxyArgs))
            )

            await withDependencies {
                $0[VaultHelperClient.self].preflight = { _, _, _ in
                    preflightRan.setValue(true)
                }
                $0[VaultHelperClient.self].authorizeSession = { _, _, _, _ in
                    throw authFailure
                }
                $0[AgentRestartProcessClient.self].terminate = { _, _ in
                    terminated.setValue(true)
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                tmux.workflowInputGate = AgentWorkflowInputGate()
                await #expect(throws: authFailure) {
                    try await tmux.restartAgent(proof, command: launch, validate: { })
                }
                #expect(preflightRan.value)
                #expect(!terminated.value)
            }
        }

        @Test
        func restartAgentVaultSuccessUnwrapsProxyOnceAndCancelsSessionIfRespawnFails() async throws {
            let authCalls = LockIsolated(0)
            let cancelled = LockIsolated(false)
            let terminated = LockIsolated(false)
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%11", sessionName: "work", tmuxWindowId: "@3", currentPath: "/tmp",
                agentSession: .init(paneId: "%11", pluginID: "codex"), claudeSessionID: UUID().uuidString,
                workspaceIdentity: .init(serverID: "12:34", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            )))
            let proof = AgentSessionIdentity(source: source, processID: "4444", runtimeID: "rt-3")
            let proxyArgs = VaultLaunchSpec.buildProxyArguments(
                pluginID: "codex",
                providerID: "openrouter",
                expectURL: "https://openrouter.ai/api/v1",
                envKey: "OPENROUTER_API_KEY",
                targetCommand: "codex",
                targetArguments: ["-c", "model_providers.openrouter.base_url=\"\(VaultLaunchSpec.baseURLPlaceholder)\""]
            )
            let launch = AgentRestartLaunch(
                resume: AgentForkLaunch(command: LaunchCommand(command: "/Applications/CtrlX.app/Contents/Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault", args: proxyArgs))
            )

            await withDependencies {
                $0[VaultHelperClient.self].preflight = { _, _, _ in }
                $0[VaultHelperClient.self].authorizeSession = { _, _, _, _ in
                    authCalls.withValue { $0 += 1 }
                    return VaultAuthorizedSession(
                        localBaseURL: "http://127.0.0.1:49999",
                        placeholderToken: "ctrlx-tok-test",
                        sessionSocketPath: "/tmp/mock-vault.sock",
                        awaitAttach: {},
                        cancel: { cancelled.setValue(true) }
                    )
                }
                $0[AgentRestartProcessClient.self].terminate = { _, _ in
                    terminated.setValue(true)
                }
                // Make tmux inspection fail cleanly so we verify session.cancel() runs and no SIGTERM happens.
                $0[ProcessRunner.self].run = { _, _, _, _ in
                    ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("no tmux server".utf8))
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                tmux.workflowInputGate = AgentWorkflowInputGate()
                await #expect(throws: Error.self) {
                    try await tmux.restartAgent(proof, command: launch, validate: { })
                }
                #expect(authCalls.value == 1)
                #expect(!terminated.value)
                #expect(cancelled.value)
            }
        }

        // MARK: - R07a: New Session / Remote Create / Workflow / Fork / Handoff All Gate on Vault Preflight

        @Test
        func vaultLaunchPreflightBlocksHandleCreateSessionAndPrepareVaultLaunchConsistently() async throws {
            let proxyArgs = VaultLaunchSpec.buildProxyArguments(
                pluginID: "codex",
                providerID: "openrouter",
                expectURL: "https://openrouter.ai/api/v1",
                envKey: "OPENROUTER_API_KEY",
                targetCommand: "codex",
                targetArguments: []
            )
            let vaultPrep = RoomLaunchPreparation(
                workingDirectory: "/tmp",
                launch: LaunchCommand(
                    command: "/Applications/CtrlX.app/Contents/Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault",
                    args: proxyArgs
                )
            )

            await withDependencies {
                $0[VaultHelperClient.self].preflight = { _, _, _ in
                    throw VaultError.touchIDRequired("Mac is locked for Vault.")
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")

                // Shared prepareVaultLaunch (used by Workflow new session, local GUI, local Room, Fork, Handoff, TmuxWindowCreation)
                await #expect(throws: VaultError.touchIDRequired("Mac is locked for Vault.")) {
                    _ = try await tmux.prepareVaultLaunch(vaultPrep)
                }

                // Remote createTmuxSession (`handleCreateSession`) returns structured failure with NO success ack.
                let spec = CreateTmuxSession(
                    sessionName: "vault-room",
                    width: 120,
                    height: 40,
                    workingDirectory: "/tmp",
                    pluginID: "codex",
                    requireAgentLaunch: true,
                    providerID: "openrouter"
                )
                let cmd = CommandMessage(
                    id: UUID(),
                    paneId: "",
                    command: .createTmuxSession(spec)
                )
                let response = await AppCoordinator.handleCreateSession(
                    command: cmd,
                    spec: spec,
                    preparation: vaultPrep,
                    defaultCommand: "codex",
                    modelShortcutDefaults: nil,
                    modelPreferences: nil,
                    hostID: UUID(),
                    tmuxService: tmux
                )
                #expect(!response.success)
                #expect(response.error?.contains("vault_touch_id_required") == true)
            }
        }

        // MARK: - R05a: Untouched Forms Honor Project Binding While Explicit Pick Overrides

        @Test
        func formSubmissionEndToEndRespectsProjectBindingWhenUntouchedAndAllowsExplicitOverride() async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-r05a-\(UUID().uuidString.prefix(6))", isDirectory: true)
            let boundDir = root.appendingPathComponent("bound-repo", isDirectory: true)
            let unboundDir = root.appendingPathComponent("unbound-repo", isDirectory: true)
            try FileManager.default.createDirectory(at: boundDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: unboundDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "GlobalA")
            try registry.registerAccount(c1)
            let c2 = try registry.allocateAccount(pluginID: "codex", alias: "ProjectB")
            try registry.registerAccount(c2)
            try registry.setDefaultAccount(pluginID: "codex", identifier: c1.id)
            try registry.bindProject(pluginID: "codex", directory: boundDir.path, identifier: c2.id)

            let launchAgent = RoomLaunchAgent(
                id: "codex",
                name: "Codex",
                providers: [
                    .init(id: "openai", name: "OpenAI"),
                    .init(id: "openai:c1", name: "OpenAI · GlobalA"),
                    .init(id: "openai:c2", name: "OpenAI · ProjectB"),
                ],
                defaultProviderID: "openai:c1"
            )
            let tabConfig = NewAgentTabConfiguration(
                id: .init(hostID: nil, sessionName: "work"),
                initialDirectory: boundDir.path,
                agents: [launchAgent],
                directorySource: .init(id: "local") { _ in
                    RoomDirectoryListing(directory: "/tmp", parentDirectory: "/", isExactDirectory: true, entries: [], isTruncated: false)
                },
                unavailableReason: nil,
                start: { _ in }
            )

            try await withDependencies {
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[RoomDirectoryClient.self].resolve = { $0 }
            } operation: {
                let core = CodexPluginCore(distribution: .codex)
                try await core.initialize(
                    PluginEnv(pluginRoot: root, stateDir: root, appVersion: "1.0.0", settings: Data(), marketplaceSource: root),
                    host: DummyHostForTests()
                )

                // 1. Untouched New Agent Tab on bound directory -> submits nil -> launches ProjectB (`openai:c2`)!
                let untouchedReq = try tabConfig.request(pluginID: "codex", directory: boundDir.path, providerID: launchAgent.initialProviderID)
                #expect(untouchedReq.providerID == nil)
                let boundPrep = try await TmuxWindowCreation.prepare(untouchedReq, core: core)
                #expect(boundPrep.launch?.env["CODEX_HOME"] == c2.path)
                #expect(boundPrep.launch?.env[AgentProviderEnvironment.markerKey] == "openai:c2")

                // 2. Explicit selection of GlobalA on bound directory -> overrides project binding -> launches GlobalA (`openai:c1`)!
                let explicitReq = try tabConfig.request(pluginID: "codex", directory: boundDir.path, providerID: "openai:c1")
                #expect(explicitReq.providerID == "openai:c1")
                let overridePrep = try await TmuxWindowCreation.prepare(explicitReq, core: core)
                #expect(overridePrep.launch?.env["CODEX_HOME"] == c1.path)
                #expect(overridePrep.launch?.env[AgentProviderEnvironment.markerKey] == "openai:c1")

                // 3. Untouched form on unbound directory -> falls back to GlobalA (`openai:c1`)!
                let unboundReq = try tabConfig.request(pluginID: "codex", directory: unboundDir.path, providerID: launchAgent.initialProviderID)
                let unboundPrep = try await TmuxWindowCreation.prepare(unboundReq, core: core)
                #expect(unboundPrep.launch?.env["CODEX_HOME"] == c1.path)
                #expect(unboundPrep.launch?.env[AgentProviderEnvironment.markerKey] == "openai:c1")
            }
        }

        // MARK: - R05b & R34: Unified Default Provider Mutation & Resolved Model Shortcuts

        @Test
        func unifiedDefaultProviderMutationAndModelShortcutsStayConsistentAcrossTransitions() async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-r05b-r34-\(UUID().uuidString.prefix(6))", isDirectory: true)
            let boundDir = root.appendingPathComponent("bound", isDirectory: true)
            try FileManager.default.createDirectory(at: boundDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "One")
            try registry.registerAccount(c1)
            let c2 = try registry.allocateAccount(pluginID: "codex", alias: "Two")
            try registry.registerAccount(c2)
            try registry.setDefaultAccount(pluginID: "codex", identifier: c1.id)
            try registry.bindProject(pluginID: "codex", directory: boundDir.path, identifier: c2.id)

            let apiProfile = CodexProviderProfile(
                id: "openrouter",
                name: "OpenRouter",
                baseURL: "https://openrouter.ai/api/v1",
                model: "openai/gpt-5.4",
                environmentKey: "OPENROUTER_API_KEY"
            )
            let initialSettings = CodexSettings(
                providers: [apiProfile],
                modelShortcutDefaults: [
                    "": .init(models: ["cli-default-model"]),
                    "openai": .init(models: ["gpt-5.4-official"]),
                    "openrouter": .init(models: ["or-only-model"]),
                ]
            )
            let initialData = try JSONEncoder().encode(initialSettings)

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state"))
                #expect(await coordinator.setPluginSettings(id: "codex", initialData) == nil)

                // Initial c1 default
                #expect(coordinator.enrichedProviderPresentation(id: "codex").defaultProviderID == "openai:c1")

                // c1 -> c2
                try await coordinator.setDefaultProviderSelection(pluginID: "codex", providerID: "openai:c2")
                #expect(try registry.load().defaultAccountID["codex"] == "c2")
                #expect(CodexSettings.decode(from: coordinator.pluginSettingsData(id: "codex")).defaultProviderID == nil)
                #expect(coordinator.enrichedProviderPresentation(id: "codex").defaultProviderID == "openai:c2")

                // c2 -> built-in openai
                try await coordinator.setDefaultProviderSelection(pluginID: "codex", providerID: "openai")
                #expect(try registry.load().defaultAccountID["codex"] == AccountRegistry.defaultSlotID)
                #expect(CodexSettings.decode(from: coordinator.pluginSettingsData(id: "codex")).defaultProviderID == nil)
                #expect(coordinator.enrichedProviderPresentation(id: "codex").defaultProviderID == "openai")

                // built-in -> custom API openrouter
                try await coordinator.setDefaultProviderSelection(pluginID: "codex", providerID: "openrouter")
                #expect(try registry.load().defaultAccountID["codex"] == nil)
                #expect(CodexSettings.decode(from: coordinator.pluginSettingsData(id: "codex")).defaultProviderID == "openrouter")
                #expect(coordinator.enrichedProviderPresentation(id: "codex").defaultProviderID == "openrouter")

                // R34: Even when global default is custom API `openrouter`, nil provider in `boundDir` resolves to `openai:c2` -> official shortcuts!
                let boundShortcuts = coordinator.newAgentModelShortcuts(pluginID: "codex", providerID: nil, workingDirectory: boundDir.path)
                #expect(boundShortcuts.models == ["gpt-5.4-official"])

                // Explicit custom API gets custom API shortcuts!
                let apiShortcuts = coordinator.newAgentModelShortcuts(pluginID: "codex", providerID: "openrouter", workingDirectory: boundDir.path)
                #expect(apiShortcuts.models == ["or-only-model"])

                // Fork omitted target preserves empty-key `""` semantics!
                let forkOmitted = coordinator.forkAgentModelShortcuts(pluginID: "codex", providerID: nil)
                #expect(forkOmitted.models == ["cli-default-model"])

                // Clear default -> nil
                try await coordinator.setDefaultProviderSelection(pluginID: "codex", providerID: nil)
                #expect(try registry.load().defaultAccountID["codex"] == nil)
                #expect(CodexSettings.decode(from: coordinator.pluginSettingsData(id: "codex")).defaultProviderID == nil)
                #expect(coordinator.enrichedProviderPresentation(id: "codex").defaultProviderID == nil)
            }
        }

        // MARK: - R10/R12: VaultDirectoryWatcher Monitors ~/.ctrlx/a/ for External c-api Creation

        @Test
        func vaultDirectoryWatcherFiresWhenCleanAPIDirectoryCreatedUnderAccountsRoot() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("cx-watch-a-\(UUID().uuidString.prefix(6))", isDirectory: true)
            let vaultDir = root.appendingPathComponent("vault", isDirectory: true)
            let accountsDir = root.appendingPathComponent("a", isDirectory: true)
            try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: accountsDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let stream = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let watcher = VaultDirectoryWatcher(directoryURLs: [vaultDir, accountsDir], debounceInterval: 0.05) {
                stream.continuation.yield(())
            }
            watcher.start()
            defer { watcher.stop() }

            try await Task.sleep(for: .milliseconds(80))
            // Only create `c-api` under `a/` without touching `vault/accounts.json`!
            try FileManager.default.createDirectory(at: accountsDir.appendingPathComponent("c-api"), withIntermediateDirectories: true)

            let notified = await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    var iter = stream.stream.makeAsyncIterator()
                    return await iter.next() != nil
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(2))
                    return false
                }
                let result = await group.next() ?? false
                group.cancelAll()
                return result
            }
            #expect(notified)
        }

        // MARK: - R17: Overlapping Forced Refreshes Coalesce Without Cancelling In-Flight Query

        @Test
        func overlappingDashboardRefreshesCoalesceAndPublishLatestObservation() async {
            let reporter = SuspendedStubAccountReporter()
            let hostID = UUID()
            let source = HostDashboardService.Source(id: "codex", name: "Codex", reporter: reporter)
            let service = HostDashboardService()
            let coalescer = DashboardRefreshCoalescer()

            await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[HostResourceClient.self] = .init(
                    cpuTicks: { [1, 0, 1, 0] },
                    memory: { .init(totalBytes: 1_024, usedBytes: 512, compressedBytes: 0, swapBytes: 0, pressure: .normal) },
                    disk: { path in .init(id: path, name: "Disk", totalBytes: 1_024, availableBytes: 512) }
                )
            } operation: {
                let store = DashboardStore()
                let endpoint: @MainActor (Bool) -> [DashboardEndpoint] = { force in
                    [DashboardEndpoint(
                        host: DashboardHost(id: "local", name: "This Mac", isLocal: true, isConnected: true, isSupported: true),
                        read: {
                            await service.snapshot(
                                hostID: hostID, paths: [], sources: [source], usage: nil, workingAgentCount: 0, forceRefresh: force
                            )
                        }
                    )]
                }

                let first = Task { @MainActor in
                    await coalescer.run(force: true, pluginIDs: ["codex"]) { f, ids in
                        if f { await service.invalidate(sourceIDs: ids) }
                        await store.refresh(endpoint(f))
                    }
                }
                await reporter.waitUntilFirstCallEntered()

                // Trigger overlapping forced refresh while first query is suspended!
                let second = Task { @MainActor in
                    await coalescer.run(force: true, pluginIDs: nil) { f, ids in
                        if f { await service.invalidate(sourceIDs: ids) }
                        await store.refresh(endpoint(f))
                    }
                }
                // Brief yield so second enters coalescer before first finishes.
                try? await Task.sleep(for: .milliseconds(30))
                await reporter.releaseFirstCall()

                await first.value
                await second.value

                #expect(await reporter.cancelledCount == 0)
                #expect(await reporter.calls == 2)
                #expect(store.hosts.first?.snapshot?.accounts.first?.label == "obs-2@example.test")
            }
        }

        // MARK: - R21: Safe Provider Save Order Preserves Vault Credential on Every Failure Path

        @Test
        func providerSaveWorkflowPreservesOldVaultCredentialOnLocalFailureSettingsRejectionAndVaultCancel() async {
            let originalProfile = CodexProviderProfile(
                id: "openrouter",
                name: "OpenRouter",
                baseURL: "https://openrouter.ai/api/v1",
                model: "openai/gpt-5.4",
                models: ["openai/gpt-5.4"],
                environmentKey: "OPENROUTER_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let original = AgentProviderDraft(profile: originalProfile, pluginID: "codex")
            var loopbackDraft = original
            loopbackDraft.baseURL = "http://127.0.0.1:11434/v1"

            let vaultRemoved = LockIsolated(false)
            let vaultStored = LockIsolated(false)
            let rolledBackTo = LockIsolated<AgentProviderDraft?>(nil)

            // 1. Local Keychain store fails -> Vault removeSecret NEVER called!
            var failingSecrets = SecretsService.inMemory()
            failingSecrets.storeSecret = { _, _ in throw VaultError.processFailure("keychain locked") }
            let trackingVault = VaultHelperClient(
                resolveBinaryURL: { nil },
                status: { .available(accessGroup: "T.vault", teamID: "T") },
                setSecret: { p, id, url, auth, _ in
                    vaultStored.setValue(true)
                    return .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth)
                },
                setSecretIfAbsent: { p, id, url, auth, _ in
                    vaultStored.setValue(true)
                    return .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth)
                },
                removeSecret: { _, _ in vaultRemoved.setValue(true) },
                removeSecretIfRevision: { _, _, _ in vaultRemoved.setValue(true); return true },
                preflight: { _, _, _ in },
                exists: { _, _, _, _ in true },
                existsWithRevision: { _, _, _, _, _ in true },
                authorizeSession: { _, _, _, _ in throw VaultError.unavailable(.helperNotFound) }
            )
            let err1 = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: original,
                draft: loopbackDraft,
                trimmedKey: "local-key",
                usesWriteOnlyVault: false,
                isExistingVaultManaged: true,
                isLoopback: true,
                isClaude: false,
                secrets: failingSecrets,
                vaultHelper: trackingVault,
                persistSettings: { _ in nil },
                rollbackSettings: { orig, _ in rolledBackTo.setValue(orig) }
            )
            #expect(err1 != nil)
            #expect(!vaultRemoved.value)

            // 2. Host rejects settings -> Vault removeSecret NEVER called!
            let okSecrets = SecretsService.inMemory()
            let err2 = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: original,
                draft: loopbackDraft,
                trimmedKey: "",
                usesWriteOnlyVault: false,
                isExistingVaultManaged: true,
                isLoopback: true,
                isClaude: false,
                secrets: okSecrets,
                vaultHelper: trackingVault,
                persistSettings: { _ in "Host rejected settings" },
                rollbackSettings: { orig, _ in rolledBackTo.setValue(orig) }
            )
            #expect(err2 == "Host rejected settings")
            #expect(!vaultRemoved.value)

            // 3. Vault unbind cancelled -> settings rolled back to original!
            let cancellingVault = VaultHelperClient(
                resolveBinaryURL: { nil },
                status: { .available(accessGroup: "T.vault", teamID: "T") },
                setSecret: { _, _, _, _, _ in throw VaultError.userCancelled },
                setSecretIfAbsent: { _, _, _, _, _ in throw VaultError.userCancelled },
                removeSecret: { _, _ in throw VaultError.userCancelled },
                removeSecretIfRevision: { _, _, _ in throw VaultError.userCancelled },
                preflight: { _, _, _ in },
                exists: { _, _, _, _ in true },
                existsWithRevision: { _, _, _, _, _ in true },
                authorizeSession: { _, _, _, _ in throw VaultError.userCancelled }
            )
            let err3 = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: original,
                draft: loopbackDraft,
                trimmedKey: "",
                usesWriteOnlyVault: false,
                isExistingVaultManaged: true,
                isLoopback: true,
                isClaude: false,
                secrets: okSecrets,
                vaultHelper: cancellingVault,
                persistSettings: { _ in nil },
                rollbackSettings: { orig, _ in rolledBackTo.setValue(orig) }
            )
            #expect(err3 != nil)
            #expect(rolledBackTo.value?.baseURL == original.baseURL)

            // 4. In-place HTTPS URL change rejected by Host -> Vault setSecret NEVER called!
            var changedHTTPS = original
            changedHTTPS.baseURL = "https://other.example/v1"
            let err4 = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: original,
                draft: changedHTTPS,
                trimmedKey: "sk-new",
                usesWriteOnlyVault: true,
                isExistingVaultManaged: true,
                isLoopback: false,
                isClaude: false,
                secrets: okSecrets,
                vaultHelper: trackingVault,
                persistSettings: { _ in "Host rejected URL edit" },
                rollbackSettings: { _, _ in }
            )
            #expect(err4 == "Host rejected URL edit")
            #expect(!vaultStored.value)
        }

        // MARK: - R33: AgentForkService Enriches Provider Options with Quotas & Storage Badges

        @Test
        func agentForkServicePrepareCarriesEnrichedProviderQuotasAndStorageBadges() async throws {
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%20", sessionName: "work", tmuxWindowId: "@4", currentPath: "/tmp",
                agentSession: .init(paneId: "%20", pluginID: "codex"), claudeSessionID: UUID().uuidString,
                workspaceIdentity: .init(serverID: "12:34", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            )))
            let enriched: [AgentProviderOption] = [
                .init(id: "openai:c1", name: "OpenAI · Work", kind: .officialSubscription, subtitle: "Limit reached", isLimitReached: true),
                .init(id: "openrouter", name: "OpenRouter", kind: .customAPI, storageBadge: "Vault · Touch ID"),
                .init(id: "legacy", name: "Legacy"),
            ]
            let sourceSettings = AgentForkPreparation.SourceSettings(providerID: "openai:c1", modelSelection: nil, modelName: "gpt-5.4")
            let service = AgentForkService(
                source: { _ in source },
                core: { _ in StubForkableCore() },
                refresh: { },
                sourceSettings: { _ in sourceSettings },
                providerOptions: { _ in enriched },
                launch: { _, _, _, _, _, _ in "%21" }
            )
            let prep = try await withDependencies {
                $0[AgentForkWorktreeClient.self].inspect = { _ in throw AgentForkError("not git") }
            } operation: {
                try await service.prepare(source)
            }
            #expect(prep.sourceSettings == sourceSettings)
            #expect(prep.providers == enriched)
            #expect(AgentLaunchProviderPicker.menuLabel(for: enriched[0]) == "⚠ OpenAI · Work — Limit reached")
            #expect(AgentLaunchProviderPicker.menuLabel(for: enriched[1]) == "OpenRouter [Vault · Touch ID]")
            #expect(AgentLaunchProviderPicker.menuLabel(for: enriched[2]) == "Legacy")
        }

        // MARK: - R38 & R41: Save Workflow Rolls Back SecretsService on Failure & Preserves Legacy Mode on Blank Edit

        @Test
        func agentProviderSaveWorkflowRollsBackLocalSecretAndKeepsLegacyModeWhenKeyBlank() async throws {
            let originalVaultProfile = CodexProviderProfile(
                id: "openrouter",
                name: "OpenRouter",
                baseURL: "https://openrouter.ai/api/v1",
                model: "openai/gpt-4.1",
                models: ["openai/gpt-4.1"],
                environmentKey: "OPENROUTER_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let originalVault = AgentProviderDraft(profile: originalVaultProfile, pluginID: "codex")
            let account = AgentProviderKeychainAccount.account(pluginID: "codex", providerID: "openrouter")

            // 1. R38 (pre-existing legacy secret preserved): switching to loopback with a new key,
            //    Host rejects settings -> SecretsService MUST restore the previous legacy value!
            let secretsWithPrev = SecretsService.inMemory()
            try await secretsWithPrev.storeSecret("sk-preserved-legacy", account)
            var loopbackDraft = originalVault
            loopbackDraft.baseURL = "http://127.0.0.1:11434/v1"
            let rejectErr = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: originalVault,
                draft: loopbackDraft,
                trimmedKey: "sk-new-local",
                usesWriteOnlyVault: false,
                isExistingVaultManaged: true,
                isLoopback: true,
                isClaude: false,
                secrets: secretsWithPrev,
                vaultHelper: .testValue,
                persistSettings: { _ in "Host rejected settings" },
                rollbackSettings: { _, _ in }
            )
            #expect(rejectErr == "Host rejected settings")
            #expect(try await secretsWithPrev.loadSecret(account) == "sk-preserved-legacy")

            // 2. R38 (pre-existing legacy secret preserved): user cancels Vault unbind Touch ID ->
            //    SecretsService MUST restore the previous legacy value AND rollbackSettings runs!
            let cancelVault = VaultHelperClient(
                resolveBinaryURL: { nil },
                status: { .available(accessGroup: "T.vault", teamID: "T") },
                setSecret: { _, _, _, _, _ in throw VaultError.userCancelled },
                setSecretIfAbsent: { _, _, _, _, _ in throw VaultError.userCancelled },
                removeSecret: { _, _ in throw VaultError.userCancelled },
                removeSecretIfRevision: { _, _, _ in throw VaultError.userCancelled },
                preflight: { _, _, _ in },
                exists: { _, _, _, _ in true },
                existsWithRevision: { _, _, _, _, _ in true },
                authorizeSession: { _, _, _, _ in throw VaultError.userCancelled }
            )
            let rolledBack = LockIsolated<AgentProviderDraft?>(nil)
            let cancelErr = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: originalVault,
                draft: loopbackDraft,
                trimmedKey: "sk-new-local",
                usesWriteOnlyVault: false,
                isExistingVaultManaged: true,
                isLoopback: true,
                isClaude: false,
                secrets: secretsWithPrev,
                vaultHelper: cancelVault,
                persistSettings: { _ in nil },
                rollbackSettings: { orig, _ in rolledBack.setValue(orig) }
            )
            #expect(cancelErr != nil)
            #expect(rolledBack.value?.baseURL == originalVault.baseURL)
            #expect(try await secretsWithPrev.loadSecret(account) == "sk-preserved-legacy")

            // 3. R38 (previously absent secret): Host rejects settings -> SecretsService returns to nil!
            let emptySecrets = SecretsService.inMemory()
            let absentErr = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: nil,
                draft: loopbackDraft,
                trimmedKey: "sk-temp-local",
                usesWriteOnlyVault: false,
                isExistingVaultManaged: false,
                isLoopback: true,
                isClaude: false,
                secrets: emptySecrets,
                vaultHelper: .testValue,
                persistSettings: { _ in "Duplicate name" },
                rollbackSettings: { _, _ in }
            )
            #expect(absentErr == "Duplicate name")
            #expect(try await emptySecrets.loadSecret(account) == nil)

            // 4. R41: Editing an existing legacy HTTPS provider with blank key when Vault is available
            //    MUST keep `legacy_login_keychain` and MUST NOT mark `vault_data_protection`!
            let legacyProfile = CodexProviderProfile(
                id: "legacy1",
                name: "Legacy",
                baseURL: "https://api.legacy.example/v1",
                model: "gpt-4.1",
                models: ["gpt-4.1"],
                environmentKey: "OPENAI_API_KEY",
                storageMode: VaultProviderStorageMode.legacyLoginKeychain.rawValue
            )
            let legacyOriginal = AgentProviderDraft(profile: legacyProfile, pluginID: "codex")
            let vaultStored = LockIsolated(false)
            let trackingVault = VaultHelperClient(
                resolveBinaryURL: { nil },
                status: { .available(accessGroup: "T.vault", teamID: "T") },
                setSecret: { pluginID, providerID, url, auth, _ in
                    vaultStored.setValue(true)
                    return VaultProviderMetadata(pluginID: pluginID, providerID: providerID, allowedBaseUrl: url, authHeader: auth)
                },
                setSecretIfAbsent: { pluginID, providerID, url, auth, _ in
                    vaultStored.setValue(true)
                    return VaultProviderMetadata(pluginID: pluginID, providerID: providerID, allowedBaseUrl: url, authHeader: auth)
                },
                removeSecret: { _, _ in },
                removeSecretIfRevision: { _, _, _ in true },
                preflight: { _, _, _ in },
                exists: { _, _, _, _ in true },
                existsWithRevision: { _, _, _, _, _ in true },
                authorizeSession: { _, _, _, _ in throw VaultError.userCancelled }
            )
            let persistedBlank = LockIsolated<AgentProviderDraft?>(nil)
            let errBlank = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: legacyOriginal,
                draft: legacyOriginal,
                trimmedKey: "",
                usesWriteOnlyVault: true,
                isExistingVaultManaged: false,
                isLoopback: false,
                isClaude: false,
                secrets: emptySecrets,
                vaultHelper: trackingVault,
                persistSettings: { d in persistedBlank.setValue(d); return nil },
                rollbackSettings: { _, _ in }
            )
            #expect(errBlank == nil)
            #expect(!vaultStored.value)
            #expect(persistedBlank.value?.storageMode == VaultProviderStorageMode.legacyLoginKeychain.rawValue)

            // 5. R41 preserved path: Existing legacy provider WITH explicit new key upgrades to Vault cleanly.
            let persistedUpgraded = LockIsolated<AgentProviderDraft?>(nil)
            let errUpgrade = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: legacyOriginal,
                draft: legacyOriginal,
                trimmedKey: "sk-explicit-upgrade",
                usesWriteOnlyVault: true,
                isExistingVaultManaged: false,
                isLoopback: false,
                isClaude: false,
                secrets: emptySecrets,
                vaultHelper: trackingVault,
                persistSettings: { d in persistedUpgraded.setValue(d); return nil },
                rollbackSettings: { _, _ in }
            )
            #expect(errUpgrade == nil)
            #expect(vaultStored.value)
            #expect(persistedUpgraded.value?.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue)
        }

        // MARK: - R05b & R05c: Live Plugins Honor Explicit Built-In Default & External CLI Disk Mutations Without Restart

        @Test
        func externalVaultMutationAppliesFreshDiskSettingsAndBuiltInDefaultToLivePlugins() async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-r05bc-\(UUID().uuidString.prefix(6))", isDirectory: true)
            let projectDir = root.appendingPathComponent("proj", isDirectory: true)
            let boundDir = root.appendingPathComponent("bound", isDirectory: true)
            try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: boundDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let k1 = try registry.allocateAccount(pluginID: "claude-code", alias: "WorkClaude")
            try registry.registerAccount(k1)
            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "WorkCodex")
            try registry.registerAccount(c1)
            try registry.bindProject(pluginID: "claude-code", directory: boundDir.path, identifier: "k1")

            let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state"))
            let claudeLocal = ClaudeProviderProfile(
                id: "local",
                name: "Local",
                baseURL: "http://127.0.0.1:11434",
                model: "llama3",
                authKind: .apiKey,
                environmentKey: "ANTHROPIC_API_KEY",
                storageMode: "direct_loopback"
            )
            let initialClaudeSettings = ClaudeCodeSettings(providers: [claudeLocal], defaultProviderID: "local")
            let initialClaudeData = try JSONEncoder().encode(initialClaudeSettings)

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths
                let pluginRegistry = PluginRegistry()
                let env = PluginEnv(
                    pluginRoot: root,
                    stateDir: paths.pluginStateDir("claude-code"),
                    appVersion: "1.0.0",
                    settings: initialClaudeData,
                    marketplaceSource: root
                )
                await pluginRegistry.enable("claude-code", host: DummyHostForTests(), env: env)
                let claudeCore = try #require(pluginRegistry.core("claude-code") as? ClaudeCodePluginCore)
                coordinator.pluginRegistry = pluginRegistry

                #expect(await coordinator.setPluginSettings(id: "claude-code", initialClaudeData) == nil)
                let beforeLaunch = try await claudeCore.commandForLaunch(projectPath: projectDir.path, providerID: nil)
                #expect(beforeLaunch?.env[AgentProviderEnvironment.markerKey] == "local")

                // R05c: Simulate offline `ctrlx account use claude-code k1` writing accounts.json
                //       and clearing `default_provider_id` in disk settings.json!
                try registry.setDefaultAccount(pluginID: "claude-code", identifier: "k1")
                let clearedData = try JSONEncoder().encode(ClaudeCodeSettings(providers: [claudeLocal], defaultProviderID: nil))
                try clearedData.write(to: paths.pluginSettingsPath("claude-code"), options: .atomic)

                await coordinator.handleExternalVaultDirectoryMutation()

                let afterLaunch = try await claudeCore.commandForLaunch(projectPath: projectDir.path, providerID: nil)
                #expect(afterLaunch?.env[AgentProviderEnvironment.markerKey] == "anthropic:k1")
                #expect(afterLaunch?.env["CLAUDE_CONFIG_DIR"] == k1.path)
                #expect(coordinator.enrichedProviderPresentation(id: "claude-code").defaultProviderID == "anthropic:k1")

                // R05b: Switch global default to built-in `default` (`anthropic`) -> auto-launch MUST emit
                //       CTRLX_AGENT_PROVIDER_ID=anthropic and unset CLAUDE_CONFIG_DIR!
                try registry.setDefaultAccount(pluginID: "claude-code", identifier: AccountRegistry.defaultSlotID)
                await coordinator.handleExternalVaultDirectoryMutation()

                let builtInLaunch = try await claudeCore.commandForLaunch(projectPath: projectDir.path, providerID: nil)
                #expect(builtInLaunch?.env[AgentProviderEnvironment.markerKey] == "anthropic")
                #expect(builtInLaunch?.unsetEnvironment.contains("CLAUDE_CONFIG_DIR") == true)

                // Project binding still overrides built-in default slot.
                let boundLaunch = try await claudeCore.commandForLaunch(projectPath: boundDir.path, providerID: nil)
                #expect(boundLaunch?.env[AgentProviderEnvironment.markerKey] == "anthropic:k1")
            }
        }

        // MARK: - R07a: Workspace Recovery & Stopped-Role Resume Gate on Vault Preflight

        @Test
        func workspaceRecoveryAndStoppedRoleResumeBlockBeforeTmuxOnVaultPreflightFailure() async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("cx-r07a-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let proxyArgs = VaultLaunchSpec.buildProxyArguments(
                pluginID: "codex",
                providerID: "openrouter",
                expectURL: "https://openrouter.ai/api/v1",
                envKey: "OPENROUTER_API_KEY",
                targetCommand: "codex",
                targetArguments: []
            )
            let vaultFork = AgentForkLaunch(
                command: LaunchCommand(
                    command: "/Applications/CtrlX.app/Contents/Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault",
                    args: proxyArgs
                )
            )
            let tmuxCalls = LockIsolated(0)
            let preflightCalls = LockIsolated(0)

            await withDependencies {
                $0[VaultHelperClient.self].preflight = { _, _, _ in
                    preflightCalls.withValue { $0 += 1 }
                    throw VaultError.touchIDRequired("Mac is locked.")
                }
                $0[WorkspaceRecoverySystem.self].directoryExists = { _ in true }
                $0[RoomDirectoryClient.self].resolve = { $0 }
                $0[ProcessRunner.self].run = { _, _, _, _ in
                    tmuxCalls.withValue { $0 += 1 }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[ProcessRunner.self].runWithInput = { _, _, _, _, _ in
                    tmuxCalls.withValue { $0 += 1 }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                tmux.workflowInputGate = AgentWorkflowInputGate()

                let recoveryPane = WorkspaceRecoveryPane(
                    id: UUID(),
                    runtimeID: "%50",
                    directory: root.path
                )
                let record = WorkspaceRecoveryAgentLaunch(
                    serverID: "12:34",
                    runtimePaneID: "%50",
                    kind: .resume
                )
                await #expect(throws: VaultError.self) {
                    try await tmux.launchWorkspaceAgent(
                        runtimeID: "%50",
                        pane: recoveryPane,
                        record: record,
                        command: vaultFork
                    )
                }

                let stoppedPane = PaneInfo(
                    paneId: "%51",
                    target: "orbie:0.0",
                    sessionName: "orbie",
                    windowIndex: 0,
                    tmuxWindowId: "@2",
                    paneIndex: 0,
                    command: "zsh",
                    currentPath: root.path,
                    width: 120,
                    height: 40,
                    isActive: true,
                    workspaceIdentity: .init(serverID: "12:34", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                )
                await #expect(throws: AgentRoleRecovery.NotLaunched.self) {
                    try await tmux.resumeStoppedRole(stoppedPane, directory: root.path, command: vaultFork, intentID: UUID())
                }

                #expect(preflightCalls.value == 2)
                #expect(tmuxCalls.value == 0)
            }
        }

        // MARK: - R17: Forced Refresh Queues Behind Active Background DashboardStore.refresh Instead of Dropping

        @Test
        func dashboardStoreRefreshForcedQueuesBehindInFlightMonitorRefreshAndPublishesFreshSnapshot() async throws {
            let reporter = SuspendedStubAccountReporter()
            let hostUUID = UUID()
            let invalidations = LockIsolated(0)
            let store = withDependencies {
                $0[PreferencesService.self] = .inMemory()
            } operation: {
                DashboardStore()
            }

            func makeEndpoints(force: Bool) -> [DashboardEndpoint] {
                [
                    DashboardEndpoint(
                        host: DashboardHost(id: "local", name: "Local", isConnected: true, isSupported: true)
                    ) {
                        let accounts = await reporter.dashboardAccounts()
                        return DashboardSnapshot(
                            hostID: hostUUID,
                            generatedAt: Date(),
                            timeZoneIdentifier: "UTC",
                            accounts: accounts
                        )
                    },
                ]
            }

            // 1. Start a normal background refresh (e.g. from `DashboardStore.monitor`) that blocks inside read.
            let bgTask = Task {
                await store.refresh(makeEndpoints(force: false))
            }
            await reporter.waitUntilFirstCallEntered()
            #expect(store.isRefreshing)

            // 2. While background refresh is in flight, trigger a forced refresh via coalescer + refreshForced.
            let coalescer = DashboardRefreshCoalescer()
            let forcedTask = Task {
                await coalescer.run(force: true, pluginIDs: ["codex"]) { effectiveForce, _ in
                    await store.refreshForced(
                        prepare: {
                            if effectiveForce {
                                invalidations.withValue { $0 += 1 }
                            }
                        },
                        endpoints: { makeEndpoints(force: effectiveForce) }
                    )
                }
            }
            try await Task.sleep(for: .milliseconds(30))
            // Cache invalidation MUST NOT fire prematurely while background pass is still running!
            #expect(invalidations.value == 0)

            // 3. Release background pass -> forced follow-up MUST run automatically once and publish obs-2!
            await reporter.releaseFirstCall()
            await bgTask.value
            await forcedTask.value

            #expect(invalidations.value == 1)
            #expect(await reporter.calls == 2)
            #expect(store.hosts.first?.snapshot?.accounts.first?.label == "obs-2@example.test")
        }

        // MARK: - R42 (Host): setDefaultProviderSelection Propagates Settings Failure & Rolls Back AccountRegistry

        @Test
        func setDefaultProviderSelectionRollsBackAccountRegistryWhenSettingsPersistFails() async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-r42-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "Work")
            try registry.registerAccount(c1)
            try registry.setDefaultAccount(pluginID: "codex", identifier: "c1")

            await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
            } operation: {
                let coordinator = AppCoordinator()
                // Leave ctrlxPaths nil so setPluginSettings fails deterministically.
                coordinator.ctrlxPaths = nil
                await #expect(throws: AgentProviderError.self) {
                    try await coordinator.setDefaultProviderSelection(pluginID: "codex", providerID: "openrouter")
                }
                // AccountRegistry default MUST be restored to `c1` (not cleared)!
                #expect((try? registry.load().defaultAccountID["codex"]) == "c1")
            }
        }

        // MARK: - R45: AgentLaunchProviderPicker Auto Row Uses Neutral Label Without Global Quota

        @Test
        func agentLaunchProviderPickerAutoLabelDoesNotShowGlobalDefaultQuota() {
            let withDefault = RoomLaunchAgent(
                id: "codex",
                name: "Codex",
                providers: [
                    .init(id: "openai:c1", name: "OpenAI · Work", kind: .officialSubscription, subtitle: "84% left (7d)"),
                    .init(id: "openrouter", name: "OpenRouter", kind: .customAPI, storageBadge: "Vault · Touch ID"),
                ],
                defaultProviderID: "openai:c1"
            )
            let autoWithDefault = AgentLaunchProviderPicker.autoMenuLabel(for: withDefault)
            #expect(autoWithDefault == "Auto (Project binding or OpenAI · Work)")
            #expect(!autoWithDefault.contains("84% left"))

            let withoutDefault = RoomLaunchAgent(
                id: "codex",
                name: "Codex",
                providers: withDefault.providers,
                defaultProviderID: nil
            )
            #expect(AgentLaunchProviderPicker.autoMenuLabel(for: withoutDefault) == "Auto (Project binding / CLI default)")
        }

        // MARK: - R05c: Open Settings Form Ordinary Edit Preserves Externally Cleared CLI Default

        @Test
        func openSettingsFormOrdinaryEditPreservesCLISwitchedSubscriptionDefault() throws {
            let clearedDiskSettings = try JSONEncoder().encode(ClaudeCodeSettings(defaultProviderID: nil))
            // Form still holds stale custom API default `"sample"` from before CLI ran `account use`.
            let persistedDefault = PluginAgentSettingsPersistence.resolvedPersistedDefaultProviderID(
                pluginID: ClaudeCodePluginCore.pluginID,
                committedSettingsData: clearedDiskSettings,
                formDefaultProviderID: "sample"
            )
            #expect(persistedDefault == nil)

            // Same protection for Codex.
            let clearedCodex = try JSONEncoder().encode(CodexSettings(defaultProviderID: nil))
            #expect(PluginAgentSettingsPersistence.resolvedPersistedDefaultProviderID(
                pluginID: CodexPluginCore.pluginID,
                committedSettingsData: clearedCodex,
                formDefaultProviderID: "openrouter"
            ) == nil)

            // When disk actually has a custom API default, unrelated toggle keeps it intact.
            let apiDiskSettings = try JSONEncoder().encode(ClaudeCodeSettings(defaultProviderID: "sample"))
            #expect(PluginAgentSettingsPersistence.resolvedPersistedDefaultProviderID(
                pluginID: ClaudeCodePluginCore.pluginID,
                committedSettingsData: apiDiskSettings,
                formDefaultProviderID: nil
            ) == "sample")

            // Explicit override (e.g. deleting the active custom default) clears it cleanly.
            #expect(PluginAgentSettingsPersistence.resolvedPersistedDefaultProviderID(
                pluginID: ClaudeCodePluginCore.pluginID,
                committedSettingsData: apiDiskSettings,
                formDefaultProviderID: "sample",
                explicitDefaultOverride: .some(nil)
            ) == nil)

            // Non-managed Traex keeps form-driven default semantics.
            #expect(PluginAgentSettingsPersistence.resolvedPersistedDefaultProviderID(
                pluginID: "traex",
                committedSettingsData: clearedCodex,
                formDefaultProviderID: "custom-traex"
            ) == "custom-traex")
        }

        // MARK: - R07a: Worktree Launch Preserves Vault Error Codes & Retained Worktree Path

        @Test
        func worktreeAwareErrorPreservesVaultErrorCodesAndWorktreePathInRouter() async throws {
            let prepWithWorktree = RoomLaunchPreparation(
                workingDirectory: "/tmp/wt",
                launch: nil,
                createdWorktreeDirectory: "/tmp/wt"
            )
            let wrappedCancel = prepWithWorktree.worktreeAwareError(VaultError.userCancelled)
            let vaultWrapped = try #require(wrappedCancel as? WorktreeVaultLaunchError)
            #expect(vaultWrapped.vaultError == .userCancelled)
            #expect(vaultWrapped.descriptionText.contains("/tmp/wt"))

            let wrappedNonVault = prepWithWorktree.worktreeAwareError(AgentProviderError("plain failure"))
            #expect(wrappedNonVault is APIError)

            let prepWithoutWorktree = RoomLaunchPreparation(workingDirectory: "/tmp/plain", launch: nil)
            #expect((prepWithoutWorktree.worktreeAwareError(VaultError.touchIDRequired("locked")) as? VaultError)?.errorCode == "vault_touch_id_required")

            // Verify LiveAPIRequestRouter emits `vault_cancelled` JSON error code AND retains worktree message!
            let router = LiveAPIRequestRouter(
                onProjectStartExtended: { _ in throw wrappedCancel }
            )
            let req = JSONRPCRequest(id: "r07a-1", method: "project.start", params: [
                "path": .string("/tmp/repo"),
                "worktree": .object(["name": .string("wt")]),
            ])
            let resp = await router.handleRequest(req)
            #expect(resp.error?.code == "vault_cancelled")
            #expect(resp.error?.message.contains("/tmp/wt") == true)
        }

        // MARK: - R17: Dashboard Manual Refresh Forces Fresh Read & Queued Non-Fresh Cannot Downgrade Host Force

        @Test
        func dashboardManualRefreshBypassesCacheAndQueuedNonFreshDoesNotDowngradeHostForceRefresh() async throws {
            let reporter = SuspendedStubAccountReporter()
            let hostID = UUID()
            let source = HostDashboardService.Source(id: "codex", name: "Codex", reporter: reporter)
            let service = HostDashboardService()
            let hostForceCalls = LockIsolated(0)
            let pageNonFreshCalls = LockIsolated(0)

            await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[HostResourceClient.self] = .init(
                    cpuTicks: { [1, 0, 1, 0] },
                    memory: { .init(totalBytes: 1_024, usedBytes: 512, compressedBytes: 0, swapBytes: 0, pressure: .normal) },
                    disk: { path in .init(id: path, name: "Disk", totalBytes: 1_024, availableBytes: 512) }
                )
            } operation: {
                let store = DashboardStore()
                let freshEndpoint: @MainActor () -> [DashboardEndpoint] = {
                    hostForceCalls.withValue { $0 += 1 }
                    return [DashboardEndpoint(
                        host: DashboardHost(id: "local", name: "This Mac", isLocal: true, isConnected: true, isSupported: true),
                        read: {
                            await service.snapshot(
                                hostID: hostID, paths: [], sources: [source], usage: nil, workingAgentCount: 0, forceRefresh: true
                            )
                        }
                    )]
                }
                let cachedEndpoint: @MainActor () -> [DashboardEndpoint] = {
                    pageNonFreshCalls.withValue { $0 += 1 }
                    return [DashboardEndpoint(
                        host: DashboardHost(id: "local", name: "This Mac", isLocal: true, isConnected: true, isSupported: true),
                        read: {
                            await service.snapshot(
                                hostID: hostID, paths: [], sources: [source], usage: nil, workingAgentCount: 0, forceRefresh: false
                            )
                        }
                    )]
                }

                // 1. Start a suspended initial refresh (obs-1).
                let bgTask = Task {
                    await store.refresh(cachedEndpoint())
                }
                await reporter.waitUntilFirstCallEntered()

                // 2. While suspended, enqueue Host fresh refresh FIRST, then a non-fresh page refresh SECOND.
                let hostForced = Task {
                    await store.refreshForced(requiresFresh: true, endpoints: freshEndpoint)
                }
                try? await Task.sleep(for: .milliseconds(15))
                let pageCached = Task {
                    await store.refreshForced(requiresFresh: false, endpoints: cachedEndpoint)
                }
                try? await Task.sleep(for: .milliseconds(15))
                await reporter.releaseFirstCall()

                await bgTask.value
                await hostForced.value
                await pageCached.value

                // Non-fresh caller MUST NOT downgrade the queued fresh endpoint!
                #expect(hostForceCalls.value == 1)
                #expect(await reporter.calls == 2)
                #expect(store.hosts.first?.snapshot?.accounts.first?.label == "obs-2@example.test")

                // 3. Immediately within 5s cache window, manual Dashboard refresh with `freshEndpoint`
                //    bypasses the 60s cache and queries obs-3!
                await store.refreshForced(requiresFresh: true, endpoints: freshEndpoint)
                #expect(await reporter.calls == 3)
                #expect(store.hosts.first?.snapshot?.accounts.first?.label == "obs-3@example.test")
            }
        }

        // MARK: - R51: Provider Delete Commits Host Settings First & Preserves Vault/Legacy Credentials on Failure

        @Test
        func agentProviderDeleteWorkflowPreservesCredentialsOnSettingsFailureAndVaultCancel() async throws {
            let account = AgentProviderKeychainAccount.account(pluginID: "codex", providerID: "openrouter")
            let secrets = SecretsService.inMemory()
            try await secrets.storeSecret("sk-legacy-backup", account)

            let vaultRemoved = LockIsolated(0)
            let trackingVault = VaultHelperClient(
                resolveBinaryURL: { nil },
                status: { .available(accessGroup: "T.vault", teamID: "T") },
                setSecret: { p, id, url, auth, _ in .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth) },
                setSecretIfAbsent: { p, id, url, auth, _ in .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth) },
                removeSecret: { _, _ in vaultRemoved.withValue { $0 += 1 } },
                removeSecretIfRevision: { _, _, _ in vaultRemoved.withValue { $0 += 1 }; return true },
                preflight: { _, _, _ in },
                exists: { _, _, _, _ in true },
                existsWithRevision: { _, _, _, _, _ in true },
                authorizeSession: { _, _, _, _ in throw VaultError.userCancelled }
            )

            // 1. Settings persistence rejected / disk read-only -> Vault & legacy Keychain UNTOUCHED!
            let err1 = await AgentProviderDeleteWorkflow.commit(
                pluginID: "codex",
                providerID: "openrouter",
                providerName: "OpenRouter",
                wasVaultManaged: true,
                secrets: secrets,
                vaultHelper: trackingVault,
                persistRemoval: { "Disk is read-only" },
                rollbackRemoval: { Issue.record("rollbackRemoval should not run when persistRemoval failed") }
            )
            #expect(err1 == "Disk is read-only")
            #expect(vaultRemoved.value == 0)
            #expect(try await secrets.loadSecret(account) == "sk-legacy-backup")

            // 2. Settings accepted, Vault unbind cancelled -> settings rolled back & legacy secret INTACT!
            let rolledBack = LockIsolated(false)
            let cancelVault = VaultHelperClient(
                resolveBinaryURL: { nil },
                status: { .available(accessGroup: "T.vault", teamID: "T") },
                setSecret: { p, id, url, auth, _ in .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth) },
                setSecretIfAbsent: { p, id, url, auth, _ in .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth) },
                removeSecret: { _, _ in throw VaultError.userCancelled },
                removeSecretIfRevision: { _, _, _ in throw VaultError.userCancelled },
                preflight: { _, _, _ in },
                exists: { _, _, _, _ in true },
                existsWithRevision: { _, _, _, _, _ in true },
                authorizeSession: { _, _, _, _ in throw VaultError.userCancelled }
            )
            let err2 = await AgentProviderDeleteWorkflow.commit(
                pluginID: "codex",
                providerID: "openrouter",
                providerName: "OpenRouter",
                wasVaultManaged: true,
                secrets: secrets,
                vaultHelper: cancelVault,
                persistRemoval: { nil },
                rollbackRemoval: { rolledBack.setValue(true) }
            )
            #expect(err2 != nil)
            #expect(rolledBack.value)
            #expect(try await secrets.loadSecret(account) == "sk-legacy-backup")

            // 3. Settings accepted AND Vault removed -> legacy secret cleanly deleted.
            let err3 = await AgentProviderDeleteWorkflow.commit(
                pluginID: "codex",
                providerID: "openrouter",
                providerName: "OpenRouter",
                wasVaultManaged: true,
                secrets: secrets,
                vaultHelper: trackingVault,
                persistRemoval: { nil },
                rollbackRemoval: { Issue.record("Unexpected rollback") }
            )
            #expect(err3 == nil)
            #expect(vaultRemoved.value == 1)
            #expect(try await secrets.loadSecret(account) == nil)
        }

        // MARK: - R52: Renaming Legacy HTTPS Provider Without Modifying Key Does Not Implicitly Migrate to Vault

        @Test
        func legacyProviderRenameWithoutEditingKeyDoesNotImplicitlyMigrateToVault() async throws {
            let loadedKey = "sk-existing-legacy-key"
            // Unchanged pre-filled legacy input resolves to "" (no key change).
            let unchanged = AgentProviderSaveWorkflow.effectiveSubmittedKey(
                isNew: false,
                isExistingVaultManaged: false,
                currentInput: loadedKey,
                originalLoadedLegacyKey: loadedKey
            )
            #expect(unchanged.isEmpty)

            // Typing a new key produces the new key for explicit Vault upgrade.
            let rotated = AgentProviderSaveWorkflow.effectiveSubmittedKey(
                isNew: false,
                isExistingVaultManaged: false,
                currentInput: "sk-new-rotated-key",
                originalLoadedLegacyKey: loadedKey
            )
            #expect(rotated == "sk-new-rotated-key")

            // Brand-new provider with key keeps the key for direct Vault save.
            let freshNew = AgentProviderSaveWorkflow.effectiveSubmittedKey(
                isNew: true,
                isExistingVaultManaged: false,
                currentInput: loadedKey,
                originalLoadedLegacyKey: nil
            )
            #expect(freshNew == loadedKey)

            // End-to-end save workflow: renaming legacy provider with unchanged key keeps legacy mode & skips Vault!
            let legacyProfile = CodexProviderProfile(
                id: "legacy-rename",
                name: "Old Name",
                baseURL: "https://legacy.example/v1",
                model: "gpt-4.1",
                models: ["gpt-4.1"],
                environmentKey: "OPENAI_API_KEY",
                storageMode: VaultProviderStorageMode.legacyLoginKeychain.rawValue
            )
            let original = AgentProviderDraft(profile: legacyProfile, pluginID: "codex")
            var renamed = original
            renamed.name = "New Name"

            let vaultSetCalled = LockIsolated(false)
            let trackingVault = VaultHelperClient(
                resolveBinaryURL: { nil },
                status: { .available(accessGroup: "T.vault", teamID: "T") },
                setSecret: { p, id, url, auth, _ in
                    vaultSetCalled.setValue(true)
                    return .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth)
                },
                setSecretIfAbsent: { p, id, url, auth, _ in
                    vaultSetCalled.setValue(true)
                    return .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth)
                },
                removeSecret: { _, _ in },
                removeSecretIfRevision: { _, _, _ in true },
                preflight: { _, _, _ in },
                exists: { _, _, _, _ in true },
                existsWithRevision: { _, _, _, _, _ in true },
                authorizeSession: { _, _, _, _ in throw VaultError.userCancelled }
            )
            let persisted = LockIsolated<AgentProviderDraft?>(nil)
            let err = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: original,
                draft: renamed,
                trimmedKey: unchanged,
                usesWriteOnlyVault: true,
                isExistingVaultManaged: false,
                isLoopback: false,
                isClaude: false,
                secrets: SecretsService.inMemory(),
                vaultHelper: trackingVault,
                persistSettings: { d in persisted.setValue(d); return nil },
                rollbackSettings: { _, _ in }
            )
            #expect(err == nil)
            #expect(!vaultSetCalled.value)
            #expect(persisted.value?.name == "New Name")
            #expect(persisted.value?.storageMode == VaultProviderStorageMode.legacyLoginKeychain.rawValue)

            // R52 (external vault set while editor stayed open): `isExistingVaultManaged` flips to true,
            // yet untouched pre-filled legacy input MUST still resolve to "" and NEVER overwrite Vault secret B!
            let unchangedAfterExternalVaultSet = AgentProviderSaveWorkflow.effectiveSubmittedKey(
                isNew: false,
                isExistingVaultManaged: true,
                currentInput: loadedKey,
                originalLoadedLegacyKey: loadedKey
            )
            #expect(unchangedAfterExternalVaultSet.isEmpty)
            let persistedAfterExternal = LockIsolated<AgentProviderDraft?>(nil)
            let errExternal = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: original,
                draft: renamed,
                trimmedKey: unchangedAfterExternalVaultSet,
                usesWriteOnlyVault: true,
                isExistingVaultManaged: true,
                isLoopback: false,
                isClaude: false,
                secrets: SecretsService.inMemory(),
                vaultHelper: trackingVault,
                persistSettings: { d in persistedAfterExternal.setValue(d); return nil },
                rollbackSettings: { _, _ in }
            )
            #expect(errExternal == nil)
            #expect(!vaultSetCalled.value)
            #expect(persistedAfterExternal.value?.name == "New Name")
            #expect(persistedAfterExternal.value?.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue)
        }

        // MARK: - R59: Open Settings Ordinary Toggle Preserves CLI-Migrated Provider `storage_mode`

        @Test
        func openSettingsOrdinaryTogglePreservesCLIMigratedVaultStorageModeWhileExplicitUpsertMergesTargetOnly() throws {
            let migratedCodex = CodexSettings(
                providers: [
                    CodexProviderProfile(
                        id: "p1", name: "Migrated", baseURL: "https://api.example/v1",
                        model: "gpt-5", environmentKey: "OPENAI_API_KEY",
                        storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
                    ),
                    CodexProviderProfile(
                        id: "p2", name: "Other", baseURL: "https://other.example/v1",
                        model: "gpt-4", environmentKey: "OPENAI_API_KEY",
                        storageMode: VaultProviderStorageMode.legacyLoginKeychain.rawValue
                    ),
                ]
            )
            let codexDiskData = try JSONEncoder().encode(migratedCodex)

            // 1. Ordinary toggle (`mutation == nil`) keeps CLI-migrated `vault_data_protection` intact!
            let ordinaryCodex = PluginAgentSettingsPersistence.resolvedCodexProviders(
                pluginID: "codex",
                committedSettingsData: codexDiskData,
                mutation: nil
            )
            #expect(ordinaryCodex.first(where: { $0.id == "p1" })?.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue)

            // 2. Explicitly editing `p2` merges ONLY `p2`, keeping `p1`'s disk `vault_data_protection`!
            var editedP2 = AgentProviderDraft(profile: migratedCodex.providers[1], pluginID: "codex")
            editedP2.name = "Other Renamed"
            let mergedCodex = PluginAgentSettingsPersistence.resolvedCodexProviders(
                pluginID: "codex",
                committedSettingsData: codexDiskData,
                mutation: .upsert(editedP2)
            )
            #expect(mergedCodex.first(where: { $0.id == "p1" })?.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue)
            #expect(mergedCodex.first(where: { $0.id == "p2" })?.name == "Other Renamed")

            // 3. Same invariant for Claude Code!
            let migratedClaude = ClaudeCodeSettings(
                providers: [
                    ClaudeProviderProfile(
                        id: "cp1", name: "Migrated Claude", baseURL: "https://api.claude.example",
                        model: "claude-sonnet", authKind: .apiKey,
                        environmentKey: "ANTHROPIC_API_KEY",
                        storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
                    ),
                ]
            )
            let claudeDiskData = try JSONEncoder().encode(migratedClaude)
            let ordinaryClaude = PluginAgentSettingsPersistence.resolvedClaudeProviders(
                committedSettingsData: claudeDiskData,
                mutation: nil
            )
            #expect(ordinaryClaude.first?.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue)
        }

        // MARK: - R07a (Remote): Remote Existing-Room and New-Room Worktree Launches Preserve Both Vault Error Code and Worktree Path

        @Test
        func remoteWorktreeLaunchPreservesVaultErrorCodeAndRetainedPathAcrossExistingAndNewRooms() {
            let prepWithWorktree = RoomLaunchPreparation(
                workingDirectory: "/tmp/wt-r07a",
                launch: nil,
                createdWorktreeDirectory: "/tmp/wt-r07a"
            )
            let prepPlain = RoomLaunchPreparation(workingDirectory: "/tmp/plain", launch: nil)

            for vaultErr in [VaultError.userCancelled, VaultError.touchIDRequired("Mac is locked")] {
                // 1. Existing Room (`--room` via `handleCreateWindow`): throws `WorktreeVaultLaunchError`.
                let existingWrapped = prepWithWorktree.worktreeAwareError(vaultErr)
                let existingMsg = RoomLaunchPreparation.remoteFailureMessage(for: existingWrapped)
                do {
                    _ = try CLIRemoteHostBridge.unwrapCommandResult(.success(.failure(for: UUID(), error: existingMsg)))
                    Issue.record("Expected bridge error")
                } catch let bridgeErr as CLIRemoteHostBridge.BridgeError {
                    #expect(bridgeErr.code == vaultErr.errorCode)
                    #expect(bridgeErr.message.contains("/tmp/wt-r07a"))
                } catch {
                    Issue.record("Unexpected error type: \(error)")
                }

                // 2. New Room (`handleCreateSession`): throws raw `VaultError` formatted with `preparation.remoteFailureMessage`.
                let newRoomMsg = prepWithWorktree.remoteFailureMessage(for: vaultErr)
                do {
                    _ = try CLIRemoteHostBridge.unwrapCommandResult(.success(.failure(for: UUID(), error: newRoomMsg)))
                    Issue.record("Expected bridge error")
                } catch let bridgeErr as CLIRemoteHostBridge.BridgeError {
                    #expect(bridgeErr.code == vaultErr.errorCode)
                    #expect(bridgeErr.message.contains("/tmp/wt-r07a"))
                } catch {
                    Issue.record("Unexpected error type: \(error)")
                }

                // 3. Control (no worktree): preserves exact Vault error code with no spurious worktree path.
                let plainMsg = prepPlain.remoteFailureMessage(for: vaultErr)
                do {
                    _ = try CLIRemoteHostBridge.unwrapCommandResult(.success(.failure(for: UUID(), error: plainMsg)))
                    Issue.record("Expected bridge error")
                } catch let bridgeErr as CLIRemoteHostBridge.BridgeError {
                    #expect(bridgeErr.code == vaultErr.errorCode)
                    #expect(!bridgeErr.message.contains("worktree"))
                } catch {
                    Issue.record("Unexpected error type: \(error)")
                }
            }
        }

        // MARK: - R36 (Settings GUI): `migrateLegacyProviderToVault` Uses `setSecretIfAbsent` and Refuses Concurrent Overwrite

        @Test
        func settingsMigrateLegacyProviderUsesSetSecretIfAbsentAndPreservesBothCredentialsOnConflict() async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-r36-gui-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state", isDirectory: true))
            let settingsDir = root.appendingPathComponent("state/plugins/codex", isDirectory: true)
            try FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)

            let legacyProfile = CodexProviderProfile(
                id: "or",
                name: "OpenRouter",
                baseURL: "https://openrouter.ai/api/v1",
                model: "gpt-5",
                environmentKey: "OPENAI_API_KEY",
                storageMode: VaultProviderStorageMode.legacyLoginKeychain.rawValue
            )
            let settingsURL = settingsDir.appendingPathComponent("settings.json")
            try JSONEncoder().encode(CodexSettings(providers: [legacyProfile])).write(to: settingsURL, options: .atomic)

            let secrets = SecretsService.inMemory()
            let legacyAccount = AgentProviderKeychainAccount.account(pluginID: "codex", providerID: "or")
            try await secrets.storeSecret("sk-legacy-A", legacyAccount)

            let setSecretCalled = LockIsolated(false)
            let ifAbsentCalls = LockIsolated(0)
            let shouldConflict = LockIsolated(true)
            let mockVault = VaultHelperClient(
                resolveBinaryURL: { nil },
                status: { .available(accessGroup: "T.vault", teamID: "T") },
                setSecret: { _, _, _, _, _ in
                    setSecretCalled.setValue(true)
                    Issue.record("migrateLegacyProviderToVault MUST use setSecretIfAbsent, never plain setSecret!")
                    throw VaultError.processFailure("unexpected setSecret")
                },
                setSecretIfAbsent: { p, id, url, auth, _ in
                    ifAbsentCalls.withValue { $0 += 1 }
                    if shouldConflict.value {
                        throw VaultError.entryAlreadyExists("entry already exists")
                    }
                    return .init(pluginID: p, providerID: id, allowedBaseUrl: url, authHeader: auth, revision: "rev-ok")
                },
                removeSecret: { _, _ in },
                removeSecretIfRevision: { _, _, _ in true },
                preflight: { _, _, _ in },
                exists: { _, _, _, _ in true },
                existsWithRevision: { _, _, _, _, _ in true },
                authorizeSession: { _, _, _, _ in throw VaultError.userCancelled }
            )

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[SecretsService.self] = secrets
                $0[VaultHelperClient.self] = mockVault
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths

                // 1. Concurrent independent `vault set` committed B first -> migration rejects overwrite,
                //    keeps `legacy_login_keychain` in settings, and preserves legacy secret A!
                await #expect(throws: AgentProviderError.self) {
                    try await coordinator.migrateLegacyProviderToVault(
                        pluginID: "codex",
                        providerID: "or",
                        baseURL: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        deleteLegacy: true
                    )
                }
                #expect(!setSecretCalled.value)
                #expect(ifAbsentCalls.value == 1)
                let afterConflict = CodexSettings.decode(from: coordinator.pluginSettingsData(id: "codex"))
                #expect(afterConflict.providers.first?.storageMode == VaultProviderStorageMode.legacyLoginKeychain.rawValue)
                #expect(try await secrets.loadSecret(legacyAccount) == "sk-legacy-A")

                // 2. Control: when no concurrent entry exists, `setSecretIfAbsent` succeeds and flips mode to Vault.
                shouldConflict.setValue(false)
                try await coordinator.migrateLegacyProviderToVault(
                    pluginID: "codex",
                    providerID: "or",
                    baseURL: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    deleteLegacy: false
                )
                #expect(!setSecretCalled.value)
                #expect(ifAbsentCalls.value == 2)
                let afterSuccess = CodexSettings.decode(from: coordinator.pluginSettingsData(id: "codex"))
                #expect(afterSuccess.providers.first?.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue)
                #expect(try await secrets.loadSecret(legacyAccount) == "sk-legacy-A")
            }
        }

        // MARK: - Antigravity Host Managed Accounts, Legacy Gemini Migration (D02/D04/D08)

        @Test("Antigravity Host enriched presentation, default clearing native_authentication, and legacy gemini migration synthesis")
        func antigravityHostEnrichedPresentationDefaultSwitchAndLegacyMigration() async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-agy-host-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state", isDirectory: true))
            let agySettingsURL = root.appendingPathComponent("state/plugins/antigravity/settings.json")
            try FileManager.default.createDirectory(at: agySettingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Legacy settings with NO providers[] and native_authentication == "gemini".
            try Data(#"{"command_path":"agy","native_authentication":"gemini"}"#.utf8).write(to: agySettingsURL)

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let g1 = try registry.allocateAccount(pluginID: "antigravity", alias: "Work Google")
            try registry.registerAccount(g1)

            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            let secrets = SecretsService.inMemory()
            try await secrets.storeSecret("AIza-HOST-LEGACY", AntigravityAuthentication.geminiKeychainAccount)

            let capturedAuth = LockIsolated<VaultAuthHeader?>(nil)
            let mockVault = VaultHelperClient(
                resolveBinaryURL: { URL(fileURLWithPath: "/tmp/CtrlXVault") },
                status: { .available(accessGroup: "TEAM.com.gravtice.ctrlx.vault", teamID: "TEAM") },
                setSecret: { plugin, provider, url, auth, _ in
                    capturedAuth.setValue(auth)
                    return VaultProviderMetadata(pluginID: plugin, providerID: provider, allowedBaseUrl: url, authHeader: auth, revision: "rev-set")
                },
                setSecretIfAbsent: { plugin, provider, url, auth, _ in
                    capturedAuth.setValue(auth)
                    return VaultProviderMetadata(pluginID: plugin, providerID: provider, allowedBaseUrl: url, authHeader: auth, revision: "rev-mig")
                },
                removeSecret: { _, _ in },
                removeSecretIfRevision: { _, _, _ in true },
                preflight: { _, _, _ in },
                exists: { _, _, _, _ in true },
                existsWithRevision: { _, _, _, _, _ in true },
                authorizeSession: { _, _, _, _ in throw VaultError.userCancelled }
            )

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[SecretsService.self] = secrets
                $0[VaultHelperClient.self] = mockVault
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths

                // 1. Enriched presentation exposes google, google:g1, adc, and legacy gemini with legacy default resolved.
                let initial = coordinator.enrichedProviderPresentation(id: "antigravity")
                #expect(initial.options.contains(where: { $0.id == "google" && $0.kind == .officialSubscription }))
                #expect(initial.options.contains(where: { $0.id == "google:g1" && $0.name == "Google · Work Google" }))
                #expect(initial.options.contains(where: { $0.id == "adc" && $0.kind == nil }))
                #expect(initial.options.contains(where: { $0.id == "gemini" && $0.kind == .customAPI }))
                #expect(initial.defaultProviderID == "gemini")

                // 2. D04: Migrating legacy "gemini" without providers[] synthesizes official Gemini profile with x-goog-api-key.
                try await coordinator.migrateLegacyProviderToVault(
                    pluginID: "antigravity",
                    providerID: "gemini",
                    baseURL: AntigravitySettings.officialGeminiBaseURL,
                    authHeader: .xGoogAPIKey,
                    deleteLegacy: false
                )
                #expect(capturedAuth.value == .xGoogAPIKey)
                let afterMigrate = AntigravitySettings.decode(from: coordinator.pluginSettingsData(id: "antigravity"))
                #expect(afterMigrate.providers.contains(where: {
                    $0.id == "gemini"
                        && $0.baseURL == AntigravitySettings.officialGeminiBaseURL
                        && $0.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue
                }))
                #expect(afterMigrate.defaultProviderID == "gemini")
                #expect(afterMigrate.nativeAuthentication.isEmpty)

                // 3. D02: Switching default to managed subscription clears both defaultProviderID & nativeAuthentication.
                try await coordinator.setDefaultProviderSelection(pluginID: "antigravity", providerID: "google:g1")
                let afterSwitch = AntigravitySettings.decode(from: coordinator.pluginSettingsData(id: "antigravity"))
                #expect(afterSwitch.defaultProviderID == nil)
                #expect(afterSwitch.nativeAuthentication.isEmpty)
                #expect(coordinator.enrichedProviderPresentation(id: "antigravity").defaultProviderID == "google:g1")

                // 4. AgentProviderSaveWorkflow stores x-goog-api-key for new Antigravity Vault providers.
                capturedAuth.setValue(nil)
                var draft = AgentProviderDraft(pluginID: "antigravity")
                draft.name = "Custom Gemini GW"
                draft.baseURL = "https://custom-gemini.example"
                draft.model = "gemini-2.5-pro"
                let saveErr = await AgentProviderSaveWorkflow.commit(
                    pluginID: "antigravity",
                    original: nil,
                    draft: draft,
                    trimmedKey: "AIza-NEW-KEY",
                    usesWriteOnlyVault: true,
                    isExistingVaultManaged: false,
                    isLoopback: false,
                    isClaude: false,
                    secrets: secrets,
                    vaultHelper: mockVault,
                    persistSettings: { _ in nil },
                    rollbackSettings: { _, _ in }
                )
                #expect(saveErr == nil)
                #expect(capturedAuth.value == .xGoogAPIKey)

                // 5. R03: Removing g1 and adding g2 with alias "g1" must NOT let stale "google:g1" hijack g2!
                _ = try registry.removeAccount(pluginID: "antigravity", id: g1.id, expectedPath: g1.path, purgeDirectory: true)
                let g2 = try registry.allocateAccount(pluginID: "antigravity", alias: "g1")
                try registry.registerAccount(g2)
                await #expect(throws: VaultError.self) {
                    try await coordinator.setDefaultProviderSelection(pluginID: "antigravity", providerID: "google:g1")
                }
            }
        }

        // MARK: - R15 & R16: Orbie / Provider Model Discovery Propagates Managed Config Root & Uses Async Version Probe

        @Test
        func orbieAndProviderModelDiscoveryPropagatesManagedConfigRootAndCachesSeparately() async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-r16-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let g1 = try registry.allocateAccount(pluginID: "antigravity", alias: "Enterprise")
            try registry.registerAccount(g1)

            // Unit check of root extraction from env + CLI flags across plugins.
            let extracted = AppCoordinator.modelConfigurationRoots(
                from: ["CODEX_HOME": "/tmp/c1", "CLAUDE_CONFIG_DIR": "/tmp/k1"],
                arguments: ["--gemini_dir", g1.path, "--no-server"]
            )
            #expect(extracted["CODEX_HOME"] == "/tmp/c1")
            #expect(extracted["CLAUDE_CONFIG_DIR"] == "/tmp/k1")
            #expect(extracted["ANTIGRAVITY_GEMINI_DIR"] == g1.path)

            // End-to-end AppCoordinator.cachedOrbieProviderModels / agentProviderModels:
            // Default (`google`) vs managed (`google:g1`) query distinct config roots and return distinct catalogs!
            let defaultCatalog = Data("gemini-default-pro\tDefault Pro\n".utf8)
            let g1Catalog = Data("gemini-enterprise-ultra\tEnterprise Ultra\n".utf8)

            let observedG1Env = LockIsolated<String?>(nil)
            let observedDefaultArgs = LockIsolated<[String]>([])
            let observedG1Args = LockIsolated<[String]>([])
            let probeRanOffMainThread = LockIsolated<Bool>(false)

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentCLIClient.self].inspect = { _, _ in
                    .available(path: "/fixture/agy", version: "1.7.0")
                }
                $0[AgentResumeExecutableClient.self].resolve = { _, _ in "/fixture/agy" }
                $0[WorkspaceAgentProcessClient.self].version = { _ in "1.7.0" }
                $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
                $0[AntigravityAccountProbeClient.self].verifyManagedIsolation = { _, _ in }
                $0[AntigravityAccountProbeClient.self].isIsolatedNewerVersionCached = { _, _ in false }
                $0[AntigravityAccountProbeClient.self].supportsIsolatedNewerVersion = { _, _ in
                    if !Thread.isMainThread {
                        probeRanOffMainThread.setValue(true)
                    }
                    return true
                }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args == ["--version"] {
                        return ProcessResult(exitCode: 0, stdout: Data("1.7.0\n".utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("unexpected run \(args)".utf8))
                }
                $0[ProcessRunner.self].runWithExactEnvironment = { _, args, env, _, _, _ in
                    if args.contains("--gemini_dir"), args.contains(g1.path) {
                        observedG1Args.setValue(args)
                        observedG1Env.setValue(env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"])
                        return ProcessResult(exitCode: 0, stdout: g1Catalog, stderr: Data())
                    }
                    observedDefaultArgs.setValue(args)
                    return ProcessResult(exitCode: 0, stdout: defaultCatalog, stderr: Data())
                }
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state"))
                let pluginRegistry = PluginRegistry()
                let agyCore = AntigravityPluginCore(sidecar: StubAntigravitySidecar())
                pluginRegistry.installCoreForTesting("antigravity", core: agyCore)
                coordinator.pluginRegistry = pluginRegistry

                let g1Models = try await coordinator.cachedOrbieProviderModels(
                    pluginID: "antigravity",
                    providerID: "google:g1",
                    refresh: true
                )
                #expect(g1Models.map(\.id) == ["gemini-enterprise-ultra"])
                #expect(observedG1Args.value.contains("--gemini_dir"))
                #expect(observedG1Args.value.contains(g1.path))
                #expect(observedG1Args.value.contains("--settings"))
                #expect(observedG1Args.value.contains(#"{"modelProvider":""}"#))
                #expect(observedG1Env.value == "1")
                #expect(probeRanOffMainThread.value)

                let defaultModels = try await coordinator.cachedOrbieProviderModels(
                    pluginID: "antigravity",
                    providerID: "google",
                    refresh: true
                )
                #expect(defaultModels.map(\.id) == ["gemini-default-pro"])
                #expect(!observedDefaultArgs.value.contains("--gemini_dir"))
                #expect(observedDefaultArgs.value.contains("--settings"))
                #expect(observedDefaultArgs.value.contains(#"{"modelProvider":""}"#))

                // Implicit CLI configuration (`providerID: nil`) must NOT inject modelProvider:"".
                let implicitModels = try await coordinator.agentProviderModels(
                    pluginID: "antigravity",
                    providerID: nil
                )
                #expect(implicitModels.map(\.id) == ["gemini-default-pro"])
                #expect(!observedDefaultArgs.value.contains("--settings"))
            }
        }

        @Test("Antigravity Host omits unconfigured legacy Gemini API key in launch picker while preserving configured legacy/Vault entries")
        func antigravityHostOmitsUnconfiguredLegacyGeminiInLaunchPicker() async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-agy-no-legacy-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state", isDirectory: true))
            let agySettingsURL = root.appendingPathComponent("state/plugins/antigravity/settings.json")
            try FileManager.default.createDirectory(at: agySettingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            let userProfile = AntigravityProviderProfile(
                id: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                name: "Gemini API",
                baseURL: AntigravitySettings.officialGeminiBaseURL,
                model: "gemini-2.5-pro",
                environmentKey: "GEMINI_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            try vaultStore.upsert(.init(
                pluginID: "antigravity",
                providerID: userProfile.id,
                allowedBaseUrl: AntigravitySettings.officialGeminiBaseURL,
                authHeader: .xGoogAPIKey
            ))
            let secrets = SecretsService.inMemory()

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[SecretsService.self] = secrets
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths

                // 1. Fresh Antigravity with zero custom providers must NOT expose legacy "gemini" or a phantom Custom API section.
                try JSONEncoder().encode(AntigravitySettings()).write(to: agySettingsURL)
                let fresh = coordinator.enrichedProviderPresentation(id: "antigravity")
                #expect(fresh.options.map(\.id) == ["google", "adc"])
                let freshAgent = RoomLaunchAgent(id: "antigravity", name: "Antigravity CLI", providers: fresh.options, defaultProviderID: fresh.defaultProviderID)
                #expect(AgentLaunchProviderPicker.groupedSections(for: freshAgent) == nil)

                // 2. Reproducing screenshot: user added custom Vault provider "Gemini API" (UUID id) with NO legacy key.
                //    Custom API section must show ONLY the user's "Gemini API [Vault · Touch ID]", never "Gemini API key [Legacy]".
                try JSONEncoder().encode(AntigravitySettings(providers: [userProfile])).write(to: agySettingsURL)
                let withUserCustom = coordinator.enrichedProviderPresentation(id: "antigravity")
                #expect(!withUserCustom.options.contains(where: { $0.id == "gemini" }))
                let launchAgent = RoomLaunchAgent(
                    id: "antigravity",
                    name: "Antigravity CLI",
                    providers: withUserCustom.options,
                    defaultProviderID: withUserCustom.defaultProviderID
                )
                let sections = try #require(AgentLaunchProviderPicker.groupedSections(for: launchAgent))
                #expect(sections.map(\.title) == ["Subscriptions", "Custom API", "Other"])
                let customSection = try #require(sections.first(where: { $0.title == "Custom API" }))
                #expect(customSection.providers.count == 1)
                #expect(customSection.providers.first?.id == userProfile.id)
                #expect(customSection.providers.first?.name == "Gemini API")
                #expect(customSection.providers.first?.storageBadge == "Vault · Touch ID")

                // 3. Standalone Vault binding for "gemini" (without providers[] entry) exposes it with Vault badge.
                try vaultStore.upsert(.init(
                    pluginID: "antigravity",
                    providerID: "gemini",
                    allowedBaseUrl: AntigravitySettings.officialGeminiBaseURL,
                    authHeader: .xGoogAPIKey
                ))
                let withStandaloneVault = coordinator.enrichedProviderPresentation(id: "antigravity")
                let vaultLegacy = try #require(withStandaloneVault.options.first(where: { $0.id == "gemini" }))
                #expect(vaultLegacy.storageBadge == "Vault · Touch ID")

                // 4. Removing standalone Vault binding hides "gemini" again.
                try vaultStore.remove(pluginID: "antigravity", providerID: "gemini")
                #expect(!coordinator.enrichedProviderPresentation(id: "antigravity").options.contains(where: { $0.id == "gemini" }))

                // 5. Real legacy Keychain key exposes "gemini" after refresh; removing it hides "gemini"
                //    and clears matching legacy native_authentication default immediately.
                try await secrets.storeSecret("AIza-REAL-LEGACY", AntigravityAuthentication.geminiKeychainAccount)
                await coordinator.refreshLegacyAntigravityGeminiKeyState()
                let withLegacyKey = coordinator.enrichedProviderPresentation(id: "antigravity")
                let legacyOption = try #require(withLegacyKey.options.first(where: { $0.id == "gemini" }))
                #expect(legacyOption.storageBadge == "Legacy")

                try Data(#"{"command_path":"agy","native_authentication":"gemini"}"#.utf8).write(to: agySettingsURL)
                #expect(coordinator.enrichedProviderPresentation(id: "antigravity").defaultProviderID == "gemini")
                try await coordinator.removeLegacyAntigravityGeminiKey()
                let afterRemoval = coordinator.enrichedProviderPresentation(id: "antigravity")
                #expect(!afterRemoval.options.contains(where: { $0.id == "gemini" }))
                #expect(afterRemoval.defaultProviderID == nil)
                let cleanedSettings = AntigravitySettings.decode(from: coordinator.pluginSettingsData(id: "antigravity"))
                #expect(cleanedSettings.nativeAuthentication.isEmpty)

                // 6. When Vault providers.json is corrupt/unreadable during legacy key removal,
                //    do NOT clobber default_provider_id == "gemini" because Vault absence is unproven.
                try await secrets.storeSecret("AIza-REAL-LEGACY-2", AntigravityAuthentication.geminiKeychainAccount)
                try Data(#"{"command_path":"agy","default_provider_id":"gemini"}"#.utf8).write(to: agySettingsURL)
                try Data("{ corrupt json".utf8).write(to: vaultStore.fileURL)
                try await coordinator.removeLegacyAntigravityGeminiKey()
                let preservedSettings = AntigravitySettings.decode(from: coordinator.pluginSettingsData(id: "antigravity"))
                #expect(preservedSettings.defaultProviderID == "gemini")
                #expect(await secrets.hasSecret(AntigravityAuthentication.geminiKeychainAccount) == false)
            }
        }

        @Test("R01 & R02: removeLegacyAntigravityGeminiKey preserves key on save failure, rolls back on Keychain failure, and serializes with concurrent default switch")
        func removeLegacyAntigravityGeminiKeyFailureRollbackAndConcurrentSwitch() async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-agy-r01-r02-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state", isDirectory: true))
            let agySettingsURL = root.appendingPathComponent("state/plugins/antigravity/settings.json")
            try FileManager.default.createDirectory(at: agySettingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))

            // Helper to register an AntigravityPluginCore backed by a programmable sidecar.
            func makeHarness(
                onApplySettings: @escaping @Sendable (Data) async -> SettingsResult
            ) async -> AppCoordinator {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths
                let pluginRegistry = PluginRegistry()
                let sidecar = ControlledAntigravitySidecar(onApplySettings: onApplySettings)
                let core = AntigravityPluginCore(sidecar: sidecar)
                pluginRegistry.installCoreForTesting("antigravity", core: core)
                coordinator.pluginRegistry = pluginRegistry
                await coordinator.refreshLegacyAntigravityGeminiKeyState(republish: false)
                return coordinator
            }

            // R01a: Settings apply failure rejects removal BEFORE touching Keychain and preserves legacy default + secret.
            let initialLegacyJSON = Data(#"{"command_path":"agy","native_authentication":"gemini"}"#.utf8)
            try initialLegacyJSON.write(to: agySettingsURL)
            let secretsR01a = SecretsService.inMemory()
            try await secretsR01a.storeSecret("AIza-KEEP-ME", AntigravityAuthentication.geminiKeychainAccount)
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[SecretsService.self] = secretsR01a
            } operation: {
                let coordinator = await makeHarness { _ in
                    .error(field: "settings", message: "sidecar rejected clear")
                }
                do {
                    try await coordinator.removeLegacyAntigravityGeminiKey()
                    Issue.record("Expected settings save rejection to throw")
                } catch let error as AgentProviderError {
                    #expect(error.localizedDescription.contains("sidecar rejected clear"))
                }
                #expect(try await secretsR01a.loadSecret(AntigravityAuthentication.geminiKeychainAccount) == "AIza-KEEP-ME")
                #expect(coordinator.hasLegacyAntigravityGeminiKey == true)
                let afterReject = coordinator.enrichedProviderPresentation(id: "antigravity")
                #expect(afterReject.defaultProviderID == "gemini")
                #expect(afterReject.options.contains(where: { $0.id == "gemini" }))
            }

            // R01b: Keychain deletion failure AFTER settings cleared rolls back settings.json to legacy default.
            try initialLegacyJSON.write(to: agySettingsURL)
            var secretsR01b = SecretsService.inMemory()
            try await secretsR01b.storeSecret("AIza-LOCKED-KEY", AntigravityAuthentication.geminiKeychainAccount)
            secretsR01b.deleteSecret = { _ in
                throw AgentProviderError("keychain locked")
            }
            let r01bSecrets = secretsR01b
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[SecretsService.self] = r01bSecrets
            } operation: {
                let coordinator = await makeHarness { _ in .applied }
                do {
                    try await coordinator.removeLegacyAntigravityGeminiKey()
                    Issue.record("Expected Keychain delete failure to throw")
                } catch let error as AgentProviderError {
                    #expect(error.localizedDescription.contains("keychain locked"))
                }
                #expect(coordinator.hasLegacyAntigravityGeminiKey == true)
                let rolledBack = AntigravitySettings.decode(from: coordinator.pluginSettingsData(id: "antigravity"))
                #expect(rolledBack.effectiveSettingsDefaultProviderID() == "gemini")
                #expect(coordinator.enrichedProviderPresentation(id: "antigravity").defaultProviderID == "gemini")
            }

            // R02: Concurrent switch from "gemini" to "adc" suspended mid-apply is NOT overwritten by
            //      removeLegacyAntigravityGeminiKey(); key is removed while final default stays "adc".
            try initialLegacyJSON.write(to: agySettingsURL)
            let secretsR02 = SecretsService.inMemory()
            try await secretsR02.storeSecret("AIza-CONCURRENT", AntigravityAuthentication.geminiKeychainAccount)
            let applyCount = LockIsolated(0)
            let firstApplyStarted = AsyncStream<Void>.makeStream()
            let releaseFirstApply = AsyncStream<Void>.makeStream()
            let removeQueued = AsyncStream<Void>.makeStream()
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[SecretsService.self] = secretsR02
            } operation: {
                let coordinator = await makeHarness { _ in
                    let call = applyCount.withValue { count -> Int in
                        count += 1
                        return count
                    }
                    if call == 1 {
                        firstApplyStarted.continuation.yield(())
                        var iterator = releaseFirstApply.stream.makeAsyncIterator()
                        _ = await iterator.next()
                    }
                    return .applied
                }

                let switchTask = Task {
                    try await coordinator.setDefaultProviderSelection(pluginID: "antigravity", providerID: "adc")
                }
                var startedIter = firstApplyStarted.stream.makeAsyncIterator()
                _ = await startedIter.next()

                // While switchTask is suspended inside sidecar.applySettings, pendingPluginSettings
                // still reports "gemini". removeLegacyAntigravityGeminiKey must serialize behind it.
                #expect(coordinator.enrichedProviderPresentation(id: "antigravity").defaultProviderID == "gemini")
                let removeTask = Task {
                    removeQueued.continuation.yield(())
                    try await coordinator.removeLegacyAntigravityGeminiKey()
                }
                var queuedIter = removeQueued.stream.makeAsyncIterator()
                _ = await queuedIter.next()
                await Task.yield()
                releaseFirstApply.continuation.yield(())

                try await switchTask.value
                try await removeTask.value

                #expect(applyCount.value == 1)
                #expect(await secretsR02.hasSecret(AntigravityAuthentication.geminiKeychainAccount) == false)
                #expect(coordinator.hasLegacyAntigravityGeminiKey == false)
                let finalPresentation = coordinator.enrichedProviderPresentation(id: "antigravity")
                #expect(finalPresentation.defaultProviderID == "adc")
                #expect(!finalPresentation.options.contains(where: { $0.id == "gemini" }))
                let finalSettings = AntigravitySettings.decode(from: coordinator.pluginSettingsData(id: "antigravity"))
                #expect(finalSettings.defaultProviderID == "adc")
                #expect(finalSettings.nativeAuthentication.isEmpty)
            }

            // R01c (Round 2): Unreadable (0o000) or corrupt settings.json MUST NOT be mistaken for
            //                 empty defaults and MUST preserve the legacy Keychain secret; genuinely
            //                 absent settings.json (ENOENT) deletes the key cleanly.
            try initialLegacyJSON.write(to: agySettingsURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: agySettingsURL.path)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: agySettingsURL.path)
            }
            let secretsR01c = SecretsService.inMemory()
            try await secretsR01c.storeSecret("AIza-UNREADABLE-SETTINGS", AntigravityAuthentication.geminiKeychainAccount)
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[SecretsService.self] = secretsR01c
            } operation: {
                let coordinator = await makeHarness { _ in .applied }
                do {
                    try await coordinator.removeLegacyAntigravityGeminiKey()
                    Issue.record("Expected unreadable settings.json to abort legacy key removal")
                } catch let error as AgentProviderError {
                    #expect(error.localizedDescription.contains("Could not read Antigravity settings"))
                }
                #expect(try await secretsR01c.loadSecret(AntigravityAuthentication.geminiKeychainAccount) == "AIza-UNREADABLE-SETTINGS")
                #expect(coordinator.hasLegacyAntigravityGeminiKey == true)

                // Corrupt JSON settings.json also aborts without touching Keychain.
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: agySettingsURL.path)
                try Data("{ not-valid-json".utf8).write(to: agySettingsURL)
                do {
                    try await coordinator.removeLegacyAntigravityGeminiKey()
                    Issue.record("Expected corrupt settings.json to abort legacy key removal")
                } catch let error as AgentProviderError {
                    #expect(error.localizedDescription.contains("could not be decoded"))
                }
                #expect(try await secretsR01c.loadSecret(AntigravityAuthentication.geminiKeychainAccount) == "AIza-UNREADABLE-SETTINGS")
                #expect(coordinator.hasLegacyAntigravityGeminiKey == true)

                // Genuinely absent settings.json (ENOENT) removes the legacy key cleanly.
                try FileManager.default.removeItem(at: agySettingsURL)
                try await coordinator.removeLegacyAntigravityGeminiKey()
                #expect(await secretsR01c.hasSecret(AntigravityAuthentication.geminiKeychainAccount) == false)
                #expect(coordinator.hasLegacyAntigravityGeminiKey == false)
            }

            // R02b (Round 2): Reverse concurrent order — removeLegacyAntigravityGeminiKey() clears
            //                 "gemini" default and suspends mid-apply while ordinary Auto-run toggle
            //                 is queued via updatePluginSettings; the ordinary edit MUST apply autoRun=false
            //                 WITHOUT resurrecting the deleted legacy "gemini" default.
            try Data(#"{"auto_run":true,"command_path":"agy","native_authentication":"gemini"}"#.utf8).write(to: agySettingsURL)
            let secretsR02b = SecretsService.inMemory()
            try await secretsR02b.storeSecret("AIza-REVERSE-CONCURRENT", AntigravityAuthentication.geminiKeychainAccount)
            let reverseApplyCount = LockIsolated(0)
            let removeApplyStarted = AsyncStream<Void>.makeStream()
            let releaseRemoveApply = AsyncStream<Void>.makeStream()
            let toggleQueued = AsyncStream<Void>.makeStream()
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[SecretsService.self] = secretsR02b
            } operation: {
                let coordinator = await makeHarness { _ in
                    let call = reverseApplyCount.withValue { count -> Int in
                        count += 1
                        return count
                    }
                    if call == 1 {
                        removeApplyStarted.continuation.yield(())
                        var iterator = releaseRemoveApply.stream.makeAsyncIterator()
                        _ = await iterator.next()
                    }
                    return .applied
                }

                let removeTask = Task {
                    try await coordinator.removeLegacyAntigravityGeminiKey()
                }
                var startedIter = removeApplyStarted.stream.makeAsyncIterator()
                _ = await startedIter.next()

                // While removeTask is suspended clearing "gemini", pendingPluginSettings still holds
                // the old "gemini" default and the open form's snapshot still carries formDefault="gemini".
                #expect(coordinator.enrichedProviderPresentation(id: "antigravity").defaultProviderID == "gemini")
                let staleFormSnapshot = PluginAgentSettingsPersistence.FormSnapshot(
                    commandPath: "agy",
                    autoRun: false,
                    logLevel: .info,
                    additionalConfigFolders: [],
                    closePaneOnSessionEnd: false,
                    exportTelemetry: true,
                    detectFalseStops: true,
                    nativeMode: "",
                    nativeAgent: "",
                    nativeAuthentication: "gemini",
                    formDefaultProviderID: "gemini",
                    modelShortcutDefaults: [:]
                )
                let toggleTask = Task {
                    toggleQueued.continuation.yield(())
                    return await coordinator.updatePluginSettings(id: "antigravity") { committedData in
                        PluginAgentSettingsPersistence.encode(
                            pluginID: "antigravity",
                            form: staleFormSnapshot,
                            committedSettingsData: committedData
                        )
                    }
                }
                var queuedIter = toggleQueued.stream.makeAsyncIterator()
                _ = await queuedIter.next()
                await Task.yield()
                releaseRemoveApply.continuation.yield(())

                try await removeTask.value
                let toggleError = await toggleTask.value
                #expect(toggleError == nil)
                #expect(reverseApplyCount.value == 2)
                #expect(await secretsR02b.hasSecret(AntigravityAuthentication.geminiKeychainAccount) == false)
                #expect(coordinator.hasLegacyAntigravityGeminiKey == false)

                let finalPresentation = coordinator.enrichedProviderPresentation(id: "antigravity")
                #expect(finalPresentation.defaultProviderID == nil)
                #expect(!finalPresentation.options.contains(where: { $0.id == "gemini" }))
                let finalSettings = AntigravitySettings.decode(from: coordinator.pluginSettingsData(id: "antigravity"))
                #expect(finalSettings.autoRun == false)
                #expect(finalSettings.defaultProviderID == nil)
                #expect(finalSettings.nativeAuthentication.isEmpty)

                // Preserved normal path: ordinary toggle keeps an existing custom default Provider intact.
                let customID = "22222222-3333-4444-5555-666666666666"
                let customProfile = AntigravityProviderProfile(
                    id: customID,
                    name: "Gemini API",
                    baseURL: AntigravitySettings.officialGeminiBaseURL,
                    model: "gemini-2.5-pro",
                    environmentKey: "GEMINI_API_KEY",
                    storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
                )
                try JSONEncoder().encode(AntigravitySettings(
                    autoRun: false,
                    providers: [customProfile],
                    defaultProviderID: customID
                )).write(to: agySettingsURL)
                var reEnableAutoRun = staleFormSnapshot
                reEnableAutoRun.autoRun = true
                let preservedError = await coordinator.updatePluginSettings(id: "antigravity") { committedData in
                    PluginAgentSettingsPersistence.encode(
                        pluginID: "antigravity",
                        form: reEnableAutoRun,
                        committedSettingsData: committedData
                    )
                }
                #expect(preservedError == nil)
                let preserved = AntigravitySettings.decode(from: coordinator.pluginSettingsData(id: "antigravity"))
                #expect(preserved.autoRun == true)
                #expect(preserved.defaultProviderID == customID)
                #expect(preserved.providers.map(\.id) == [customID])
            }
        }
    }

    private actor StubAntigravitySidecar: PluginCore {
        func initialize(_: PluginEnv, host _: any PluginHost) { }
        func handleIngress(_: IngressFrame) -> PluginEvent? { nil }
        func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
        func refreshProjects() { }
        func commandForLaunch(projectPath _: String) -> LaunchCommand? {
            LaunchCommand(command: "/fixture/agy", args: AntigravityPluginCore.terminalLaunchArguments, env: [:])
        }
        func install(configRoot _: String?) -> InstallResult { .alreadyInstalled }
        func uninstall(configRoot _: String?) { }
        func installStatus(configRoot _: String?) -> PluginInstallStatus { .installed(version: "0.2.17") }
        func applySettings(_: Data) -> SettingsResult { .applied }
        func shutdown() { }
    }

    private actor ControlledAntigravitySidecar: PluginCore {
        private let onApplySettings: @Sendable (Data) async -> SettingsResult

        init(onApplySettings: @escaping @Sendable (Data) async -> SettingsResult) {
            self.onApplySettings = onApplySettings
        }

        func initialize(_: PluginEnv, host _: any PluginHost) { }
        func handleIngress(_: IngressFrame) -> PluginEvent? { nil }
        func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
        func refreshProjects() { }
        func commandForLaunch(projectPath _: String) -> LaunchCommand? {
            LaunchCommand(command: "/fixture/agy", args: AntigravityPluginCore.terminalLaunchArguments, env: [:])
        }
        func install(configRoot _: String?) -> InstallResult { .alreadyInstalled }
        func uninstall(configRoot _: String?) { }
        func installStatus(configRoot _: String?) -> PluginInstallStatus { .installed(version: "0.2.17") }
        func applySettings(_ data: Data) async -> SettingsResult {
            await onApplySettings(data)
        }
        func shutdown() { }
    }

    private actor DummyHostForTests: PluginHost {
        func emit(_: PluginEvent) async { }
        func emit(_: PluginEvent, origin _: PluginEventOrigin?) async { }
        func setProjects(_: [AgentProject]) async { }
        func sendText(sessionID _: String, _: String) async { }
        func sendKeys(sessionID _: String, _: [TmuxKey]) async { }
        func log(_: LogLine) async { }
        func agentPanesIfAvailable() async -> [String]? { nil }
        func eventOrigin(paneID _: String) async -> PluginEventOrigin? { nil }
    }

    private actor StubForkableCore: AgentSessionForking, AgentProviderSelecting {
        func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
        func handleIngress(_: IngressFrame) async -> PluginEvent? { nil }
        func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
        func refreshProjects() async { }
        func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
        func commandForLaunch(projectPath _: String, providerID _: String?) async throws -> LaunchCommand? { nil }
        func providerOptions() async -> [AgentProviderOption] { [.init(id: "raw", name: "Raw Unenriched")] }
        func commandForFork(sessionID _: String, projectPath _: String) async throws -> AgentForkLaunch {
            AgentForkLaunch(command: LaunchCommand(command: "codex"))
        }
        func install(configRoot _: String?) async throws -> InstallResult { .installed(message: "") }
        func uninstall(configRoot _: String?) async throws { }
        func installStatus(configRoot _: String?) async -> PluginInstallStatus { .notInstalled }
        func applySettings(_: Data) async -> SettingsResult { .applied }
        func shutdown() async { }
    }

    private actor SuspendedStubAccountReporter: AgentAccountReporting {
        private(set) var calls = 0
        private(set) var cancelledCount = 0
        private var enteredFirst = false
        private var enteredWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Never>?
        private var released = false

        func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
        func handleIngress(_: IngressFrame) async -> PluginEvent? { nil }
        func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
        func refreshProjects() async { }
        func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
        func install(configRoot _: String?) async throws -> InstallResult { .installed(message: "") }
        func uninstall(configRoot _: String?) async throws { }
        func installStatus(configRoot _: String?) async -> PluginInstallStatus { .notInstalled }
        func applySettings(_: Data) async -> SettingsResult { .applied }
        func shutdown() async { }

        func waitUntilFirstCallEntered() async {
            if enteredFirst { return }
            await withCheckedContinuation { enteredWaiter = $0 }
        }

        func releaseFirstCall() {
            released = true
            releaseWaiter?.resume()
            releaseWaiter = nil
        }

        func dashboardAccounts() async -> [DashboardAccount] {
            calls += 1
            let n = calls
            if n == 1 {
                enteredFirst = true
                enteredWaiter?.resume()
                enteredWaiter = nil
                if !released {
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                            if released {
                                cont.resume()
                            } else {
                                releaseWaiter = cont
                            }
                        }
                    } onCancel: {
                        Task { await self.markCancelled() }
                    }
                }
            }
            if Task.isCancelled {
                cancelledCount += 1
            }
            return [
                DashboardAccount(
                    id: "/Users/demo/.codex:codex",
                    pluginID: "codex",
                    providerName: "Codex",
                    label: "obs-\(n)@example.test",
                    configurationLabel: "Default",
                    authentication: .signedIn,
                    availability: .available
                ),
            ]
        }

        private func markCancelled() {
            cancelledCount += 1
            releaseFirstCall()
        }
    }

    private actor StubAccountReporter: AgentAccountReporting {
        private(set) var calls = 0

        func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
        func handleIngress(_: IngressFrame) async -> PluginEvent? { nil }
        func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
        func refreshProjects() async { }
        func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
        func install(configRoot _: String?) async throws -> InstallResult { .installed(message: "") }
        func uninstall(configRoot _: String?) async throws { }
        func installStatus(configRoot _: String?) async -> PluginInstallStatus { .notInstalled }
        func applySettings(_: Data) async -> SettingsResult { .applied }
        func shutdown() async { }

        func dashboardAccounts() async -> [DashboardAccount] {
            calls += 1
            return [
                DashboardAccount(
                    id: "/Users/demo/.codex:codex",
                    pluginID: "codex",
                    providerName: "Codex",
                    label: "obs-\(calls)@example.test",
                    configurationLabel: "Default",
                    authentication: .signedIn,
                    availability: .available
                ),
            ]
        }
    }
#endif
