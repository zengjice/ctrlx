#if os(macOS)
    import CtrlxLoopbackTestSupport
    import AntigravityPluginCore
    import AppKit
    import ClaudeCodePluginCore
    @testable import CodexPluginCore
    @testable import CtrlxCommon
    @testable import CtrlxCore
    import CtrlxEncryption
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import CtrlxVaultCore
    import CtrlxVaultProtocol
    import Dependencies
    import Foundation
    import SwiftUI
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows
    @testable import CtrlxServerRuntime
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
            let providers: [AgentProviderOption] = [
                .init(id: "openai", name: "OpenAI (official login)", kind: .officialSubscription, subtitle: "98% left (7d)"),
                .init(id: "openai:c1", name: "OpenAI · Work", kind: .officialSubscription, subtitle: "84% left (7d)"),
                .init(id: "openrouter", name: "OpenRouter", kind: .customAPI, storageBadge: "Vault · Touch ID"),
            ]
            let withManagedDefault = RoomLaunchAgent(
                id: "codex",
                name: "Codex",
                providers: providers,
                defaultProviderID: "openai:c1",
                defaultsToOfficialProvider: true
            )
            let autoWithDefault = AgentLaunchProviderPicker.autoMenuLabel(for: withManagedDefault)
            #expect(autoWithDefault == "Auto (Project binding or OpenAI · Work)")
            #expect(!autoWithDefault.contains("84% left"))

            // New Host (defaultsToOfficialProvider: true): both nil and built-in official use "Official default".
            let unconfiguredNewHost = RoomLaunchAgent(
                id: "codex",
                name: "Codex",
                providers: providers,
                defaultProviderID: nil,
                defaultsToOfficialProvider: true
            )
            #expect(AgentLaunchProviderPicker.autoMenuLabel(for: unconfiguredNewHost) == "Auto (Project binding / Official default)")
            let explicitOfficialNewHost = RoomLaunchAgent(
                id: "codex",
                name: "Codex",
                providers: providers,
                defaultProviderID: "openai",
                defaultsToOfficialProvider: true
            )
            #expect(AgentLaunchProviderPicker.autoMenuLabel(for: explicitOfficialNewHost) == "Auto (Project binding / Official default)")

            // Older Host (defaultsToOfficialProvider: false) preserves "CLI default" wording.
            let unconfiguredOldHost = RoomLaunchAgent(
                id: "codex",
                name: "Codex",
                providers: providers,
                defaultProviderID: nil,
                defaultsToOfficialProvider: false
            )
            #expect(AgentLaunchProviderPicker.autoMenuLabel(for: unconfiguredOldHost) == "Auto (Project binding / CLI default)")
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

                // 1. Enriched presentation exposes google, google:g1, and legacy gemini (ADC hidden when not configured).
                let initial = coordinator.enrichedProviderPresentation(id: "antigravity")
                #expect(initial.options.contains(where: { $0.id == "google" && $0.kind == .officialSubscription }))
                #expect(initial.options.contains(where: { $0.id == "google:g1" && $0.name == "Google · Work Google" }))
                #expect(!initial.options.contains(where: { $0.id == "adc" }))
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

                // 1. Fresh Antigravity with zero custom providers must NOT expose legacy "gemini", unconfigured "adc", or a phantom Custom API section.
                try JSONEncoder().encode(AntigravitySettings()).write(to: agySettingsURL)
                let fresh = coordinator.enrichedProviderPresentation(id: "antigravity")
                #expect(fresh.options.map(\.id) == ["google"])
                let freshAgent = RoomLaunchAgent(id: "antigravity", name: "Antigravity CLI", providers: fresh.options, defaultProviderID: fresh.defaultProviderID)
                #expect(AgentLaunchProviderPicker.groupedSections(for: freshAgent) == nil)

                // 2. Reproducing screenshot: user added custom Vault provider "Gemini API" (UUID id) with NO legacy key.
                //    Custom API section must show ONLY the user's "Gemini API [Vault · Touch ID]", never "Gemini API key [Legacy]" or "ADC" ("Other").
                try JSONEncoder().encode(AntigravitySettings(providers: [userProfile])).write(to: agySettingsURL)
                let withUserCustom = coordinator.enrichedProviderPresentation(id: "antigravity")
                #expect(!withUserCustom.options.contains(where: { $0.id == "gemini" }))
                #expect(!withUserCustom.options.contains(where: { $0.id == "adc" }))
                let launchAgent = RoomLaunchAgent(
                    id: "antigravity",
                    name: "Antigravity CLI",
                    providers: withUserCustom.options,
                    defaultProviderID: withUserCustom.defaultProviderID
                )
                let sections = try #require(AgentLaunchProviderPicker.groupedSections(for: launchAgent))
                #expect(sections.map(\.title) == ["Subscriptions", "Custom API"])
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

        @Test("Provider-level access policy badges and AgentProviderSaveWorkflow policy switching")
        func providerAccessPolicyBadgesAndSaveWorkflowPolicySwitching() async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-policy-host-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state", isDirectory: true))
            for pluginID in ["codex", "claude-code", "antigravity"] {
                let dir = root.appendingPathComponent("state/plugins/\(pluginID)", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)

            // 1. Badges across all 3 plugins reflect `.unattended` ("Vault · Remote") vs `.touchID` / nil ("Vault · Touch ID").
            let codexRemote = CodexProviderProfile(
                id: "or-remote",
                name: "OpenRouter Remote",
                baseURL: "https://openrouter.ai/api/v1",
                model: "gpt-5",
                environmentKey: "OPENROUTER_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let codexStrict = CodexProviderProfile(
                id: "or-strict",
                name: "OpenRouter Strict",
                baseURL: "https://openrouter.ai/api/v1",
                model: "gpt-5",
                environmentKey: "OPENROUTER_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            try JSONEncoder().encode(CodexSettings(providers: [codexRemote, codexStrict]))
                .write(to: root.appendingPathComponent("state/plugins/codex/settings.json"))

            let agyRemote = AntigravityProviderProfile(
                id: "agy-remote",
                name: "Gemini Remote",
                baseURL: AntigravitySettings.officialGeminiBaseURL,
                model: "gemini-2.5-pro",
                environmentKey: "GEMINI_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            try JSONEncoder().encode(AntigravitySettings(providers: [agyRemote]))
                .write(to: root.appendingPathComponent("state/plugins/antigravity/settings.json"))

            try vaultStore.upsert(.init(
                pluginID: "codex",
                providerID: "or-remote",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                accessPolicy: .unattended
            ))
            // Legacy metadata without `accessPolicy` must show "Vault · Touch ID".
            try vaultStore.upsert(.init(
                pluginID: "codex",
                providerID: "or-strict",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                accessPolicy: nil
            ))
            try vaultStore.upsert(.init(
                pluginID: "antigravity",
                providerID: "agy-remote",
                allowedBaseUrl: AntigravitySettings.officialGeminiBaseURL,
                authHeader: .xGoogAPIKey,
                accessPolicy: .unattended
            ))

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[SecretsService.self] = .inMemory()
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths

                let codexPres = coordinator.enrichedProviderPresentation(id: "codex")
                let remoteOpt = try #require(codexPres.options.first(where: { $0.id == "or-remote" }))
                let strictOpt = try #require(codexPres.options.first(where: { $0.id == "or-strict" }))
                #expect(remoteOpt.storageBadge == "Vault · Remote")
                #expect(strictOpt.storageBadge == "Vault · Touch ID")
                #expect(AgentLaunchProviderPicker.menuLabel(for: remoteOpt) == "OpenRouter Remote [Vault · Remote]")
                #expect(AgentLaunchProviderPicker.menuLabel(for: strictOpt) == "OpenRouter Strict [Vault · Touch ID]")

                let agyPres = coordinator.enrichedProviderPresentation(id: "antigravity")
                let agyOpt = try #require(agyPres.options.first(where: { $0.id == "agy-remote" }))
                #expect(agyOpt.storageBadge == "Vault · Remote")
            }

            // 2. AgentProviderSaveWorkflow: new HTTPS provider passes `.unattended` to `setSecretWithPolicy`.
            let recordedSetPolicy = LockIsolated<VaultAccessPolicy?>(nil)
            let recordedSetWithPolicyCalls = LockIsolated<Int>(0)
            let recordedSetWithPolicyValue = LockIsolated<VaultAccessPolicy??>(nil)
            let recordedSetWithPolicyRevision = LockIsolated<VaultRevisionExpectation?>(nil)
            let recordedPolicySwitchCalls = LockIsolated<Int>(0)
            let recordedPolicySwitchRevision = LockIsolated<VaultRevisionExpectation?>(nil)
            let recordedPolicySwitchURL = LockIsolated<String?>(nil)
            let failPolicySwitch = LockIsolated<VaultError?>(nil)
            let partialCommitNotified = LockIsolated<Int>(0)
            let rollbackCount = LockIsolated<Int>(0)

            var helper = VaultHelperClient.testValue
            helper.setSecretWithPolicyChecked = { pluginID, providerID, url, auth, _, policy, expectedRev, _, _ in
                recordedSetWithPolicyCalls.withValue { $0 += 1 }
                recordedSetWithPolicyValue.setValue(policy)
                recordedSetWithPolicyRevision.setValue(expectedRev)
                return VaultProviderMetadata(
                    pluginID: pluginID,
                    providerID: providerID,
                    allowedBaseUrl: url,
                    authHeader: auth,
                    accessPolicy: policy ?? .unattended
                )
            }
            helper.setPolicyChecked = { pluginID, providerID, policy, expectedRev, _, _, expectedURL, auth in
                recordedPolicySwitchCalls.withValue { $0 += 1 }
                recordedPolicySwitchRevision.setValue(expectedRev)
                recordedPolicySwitchURL.setValue(expectedURL)
                if let forced = failPolicySwitch.value {
                    throw forced
                }
                recordedSetPolicy.setValue(policy)
                return VaultProviderMetadata(
                    pluginID: pluginID,
                    providerID: providerID,
                    allowedBaseUrl: expectedURL ?? "https://openrouter.ai/api/v1",
                    authHeader: auth ?? .authorizationBearer,
                    accessPolicy: policy
                )
            }

            var newDraft = AgentProviderDraft(pluginID: "codex")
            newDraft.name = "OpenRouter"
            newDraft.baseURL = "https://openrouter.ai/api/v1"
            newDraft.model = "gpt-5"
            newDraft.environmentKey = "OPENROUTER_API_KEY"

            let errCreate = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: nil,
                draft: newDraft,
                trimmedKey: "sk-new-key",
                usesWriteOnlyVault: true,
                isExistingVaultManaged: false,
                isLoopback: false,
                isClaude: false,
                desiredAccessPolicy: .unattended,
                existingAccessPolicy: nil,
                secrets: .inMemory(),
                vaultHelper: helper,
                persistSettings: { _ in nil },
                rollbackSettings: { _, _ in rollbackCount.withValue { $0 += 1 } }
            )
            #expect(errCreate == nil)
            #expect(recordedSetWithPolicyCalls.value == 1)
            #expect(recordedSetWithPolicyValue.value == .some(.unattended))

            // 3. Existing Vault provider switching policy (`touchID -> unattended`) with BLANK key calls `setPolicyChecked` with CAS revision/URL without re-entering key!
            var existingDraft = newDraft
            existingDraft.storageMode = VaultProviderStorageMode.vaultDataProtection.rawValue
            let errSwitch = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: existingDraft,
                draft: existingDraft,
                trimmedKey: "",
                usesWriteOnlyVault: true,
                isExistingVaultManaged: true,
                isLoopback: false,
                isClaude: false,
                desiredAccessPolicy: .unattended,
                existingAccessPolicy: .touchID,
                expectedVaultRevision: .exact("rev-open-1"),
                secrets: .inMemory(),
                vaultHelper: helper,
                persistSettings: { _ in nil },
                rollbackSettings: { _, _ in rollbackCount.withValue { $0 += 1 } }
            )
            #expect(errSwitch == nil)
            #expect(recordedPolicySwitchCalls.value == 1)
            #expect(recordedSetPolicy.value == .unattended)
            #expect(recordedPolicySwitchRevision.value == .exact("rev-open-1"))
            #expect(recordedPolicySwitchURL.value == "https://openrouter.ai/api/v1")
            #expect(rollbackCount.value == 0)

            // 4. Touch ID cancellation during policy switch rolls back settings cleanly!
            failPolicySwitch.setValue(.userCancelled)
            let errCancel = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: existingDraft,
                draft: existingDraft,
                trimmedKey: "",
                usesWriteOnlyVault: true,
                isExistingVaultManaged: true,
                isLoopback: false,
                isClaude: false,
                desiredAccessPolicy: .touchID,
                existingAccessPolicy: .unattended,
                expectedVaultRevision: .exact("rev-open-2"),
                secrets: .inMemory(),
                vaultHelper: helper,
                persistSettings: { _ in nil },
                rollbackSettings: { _, _ in rollbackCount.withValue { $0 += 1 } }
            )
            #expect(errCancel != nil)
            #expect(rollbackCount.value == 1)

            // 4b. R06: Concurrent replacement (`revisionMismatch`) rolls back settings and prompts reload!
            failPolicySwitch.setValue(.revisionMismatch("stale revision"))
            let errStale = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: existingDraft,
                draft: existingDraft,
                trimmedKey: "",
                usesWriteOnlyVault: true,
                isExistingVaultManaged: true,
                isLoopback: false,
                isClaude: false,
                desiredAccessPolicy: .unattended,
                existingAccessPolicy: .touchID,
                expectedVaultRevision: .exact("rev-stale"),
                secrets: .inMemory(),
                vaultHelper: helper,
                persistSettings: { _ in nil },
                rollbackSettings: { _, _ in rollbackCount.withValue { $0 += 1 } }
            )
            #expect(errStale?.contains("Close and reopen Edit") == true)
            #expect(rollbackCount.value == 2)

            // 4c. R05: `partialCommit` triggers `onPartialCommit` callback so Host flags badge Out of Sync!
            failPolicySwitch.setValue(.partialCommit("rename failed"))
            let errPartial = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: existingDraft,
                draft: existingDraft,
                trimmedKey: "",
                usesWriteOnlyVault: true,
                isExistingVaultManaged: true,
                isLoopback: false,
                isClaude: false,
                desiredAccessPolicy: .unattended,
                existingAccessPolicy: .touchID,
                expectedVaultRevision: .exact("rev-open-3"),
                onPartialCommit: { _, _ in partialCommitNotified.withValue { $0 += 1 } },
                secrets: .inMemory(),
                vaultHelper: helper,
                persistSettings: { _ in nil },
                rollbackSettings: { _, _ in rollbackCount.withValue { $0 += 1 } }
            )
            #expect(errPartial != nil)
            #expect(partialCommitNotified.value == 1)
            failPolicySwitch.setValue(nil)

            // 5. R02: Re-entering a key in GUI on a Vault-configured provider (e.g. after `ctrlx vault rm`
            //    removed Keychain + metadata while keeping `storage_mode`) MUST honor the displayed `.touchID`
            //    policy explicitly — never passing `nil` that would fall back to `.unattended`!
            let errReenterTouchID = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: existingDraft,
                draft: existingDraft,
                trimmedKey: "sk-reentered",
                usesWriteOnlyVault: true,
                isExistingVaultManaged: true,
                isLoopback: false,
                isClaude: false,
                desiredAccessPolicy: .touchID,
                existingAccessPolicy: .touchID,
                secrets: .inMemory(),
                vaultHelper: helper,
                persistSettings: { _ in nil },
                rollbackSettings: { _, _ in rollbackCount.withValue { $0 += 1 } }
            )
            #expect(errReenterTouchID == nil)
            #expect(recordedSetWithPolicyCalls.value == 2)
            #expect(recordedSetWithPolicyValue.value == .some(.touchID))

            // 6. Rotating key AND explicitly changing policy passes the new target policy!
            let errRotateNewPolicy = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: existingDraft,
                draft: existingDraft,
                trimmedKey: "sk-rotated-2",
                usesWriteOnlyVault: true,
                isExistingVaultManaged: true,
                isLoopback: false,
                isClaude: false,
                desiredAccessPolicy: .unattended,
                existingAccessPolicy: .touchID,
                secrets: .inMemory(),
                vaultHelper: helper,
                persistSettings: { _ in nil },
                rollbackSettings: { _, _ in rollbackCount.withValue { $0 += 1 } }
            )
            #expect(errRotateNewPolicy == nil)
            #expect(recordedSetWithPolicyCalls.value == 3)
            #expect(recordedSetWithPolicyValue.value == .some(.unattended))

            // 7. Changing Base URL with blank key is STILL blocked even if policy picker changed!
            var changedURLDraft = existingDraft
            changedURLDraft.baseURL = "https://other.example/api/v1"
            let errURLChange = await AgentProviderSaveWorkflow.commit(
                pluginID: "codex",
                original: existingDraft,
                draft: changedURLDraft,
                trimmedKey: "",
                usesWriteOnlyVault: true,
                isExistingVaultManaged: true,
                isLoopback: false,
                isClaude: false,
                desiredAccessPolicy: .unattended,
                existingAccessPolicy: .touchID,
                secrets: .inMemory(),
                vaultHelper: helper,
                persistSettings: { _ in nil },
                rollbackSettings: { _, _ in rollbackCount.withValue { $0 += 1 } }
            )
            #expect(errURLChange != nil)
            #expect(recordedPolicySwitchCalls.value == 4)
        }

        @Test("R05, R08 & R09: Host desync badges/sync recovery, migration rollback failure reporting, and standalone Gemini policy switch")
        func r05R08R09HostDesyncMigrationRollbackFailureAndStandaloneGeminiSwitch() async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-r05-r08-r09-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state", isDirectory: true))
            for pluginID in ["codex", "antigravity"] {
                try FileManager.default.createDirectory(
                    at: root.appendingPathComponent("state/plugins/\(pluginID)", isDirectory: true),
                    withIntermediateDirectories: true
                )
            }
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let secrets = SecretsService.inMemory()
            let keychain = VaultKeychainClient.inMemory()

            // Seed Codex provider (stale index `touch_id` vs Keychain `unattended`) and standalone Antigravity `gemini` (`touch_id`).
            let codexProfile = CodexProviderProfile(
                id: "or-1",
                name: "OpenRouter",
                baseURL: "https://openrouter.ai/api/v1",
                model: "gpt-5",
                environmentKey: "OPENROUTER_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            try JSONEncoder().encode(CodexSettings(providers: [codexProfile]))
                .write(to: root.appendingPathComponent("state/plugins/codex/settings.json"))
            try JSONEncoder().encode(AntigravitySettings())
                .write(to: root.appendingPathComponent("state/plugins/antigravity/settings.json"))

            _ = try await vaultStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "or-1",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-or",
                    accessPolicy: .unattended
                ),
                reason: "init",
                keychain: keychain
            )
            // Corrupt index back to stale `.touchID` to simulate post-`partialCommit` restart.
            try vaultStore.upsert(.init(
                pluginID: "codex",
                providerID: "or-1",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                revision: "rev-stale",
                accessPolicy: .touchID
            ))
            let standaloneGemini = try await vaultStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "antigravity",
                    providerID: "gemini",
                    allowedBaseUrl: AntigravitySettings.officialGeminiBaseURL,
                    authHeader: .xGoogAPIKey,
                    secret: "AIza-standalone",
                    accessPolicy: .touchID
                ),
                reason: "init-gemini",
                keychain: keychain
            )

            // Seed legacy secret for R08 migration test (missing from codex settings so `markProviderStorageMode` fails!).
            let missingLegacyAccount = AgentProviderKeychainAccount.account(pluginID: "codex", providerID: "orphan-mig")
            try await secrets.storeSecret("sk-legacy-orphan", missingLegacyAccount)

            var mockVault = VaultHelperClient.testValue
            mockVault.inspectPolicies = { pluginID, additional in
                try vaultStore.inspectPolicies(keychain: keychain, pluginID: pluginID, additionalProviders: additional)
            }
            mockVault.syncPolicies = { pluginID, providerID, additional in
                try vaultStore.syncPoliciesFromKeychain(
                    keychain: keychain,
                    pluginID: pluginID,
                    providerID: providerID,
                    additionalProviders: additional
                )
            }
            mockVault.setPolicyChecked = { pluginID, providerID, policy, expectedRev, expectedKCRev, expectedCurrentPolicy, expectedURL, expectedAuth in
                try await vaultStore.updatePolicyAtomically(
                    pluginID: pluginID,
                    providerID: providerID,
                    newPolicy: policy,
                    reason: "switch",
                    keychain: keychain,
                    revisionExpectation: expectedRev,
                    expectedKeychainRevision: expectedKCRev,
                    expectedCurrentPolicy: expectedCurrentPolicy,
                    expectedBaseURL: expectedURL,
                    expectedAuthHeader: expectedAuth
                )
            }
            mockVault.setSecretIfAbsent = { pluginID, providerID, url, auth, secret in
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
            }
            mockVault.removeSecretIfRevision = { _, _, _ in
                throw VaultError.userCancelled
            }

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self] = mockVault
                $0[SecretsService.self] = secrets
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths

                // R05: `refreshVaultPolicySyncStatus` detects stale index and replaces `Vault · Touch ID` with `Vault · Out of Sync`!
                await coordinator.refreshVaultPolicySyncStatus()
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "codex", providerID: "or-1") == true)
                let desyncedOpt = try #require(
                    coordinator.enrichedProviderPresentation(id: "codex").options.first(where: { $0.id == "or-1" })
                )
                #expect(desyncedOpt.storageBadge == "Vault · Out of Sync")

                // `syncVaultPolicyIndex` heals `providers.json` and restores accurate `Vault · Remote` badge!
                try await coordinator.syncVaultPolicyIndex(pluginID: "codex", providerID: "or-1")
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "codex", providerID: "or-1") == false)
                let syncedOpt = try #require(
                    coordinator.enrichedProviderPresentation(id: "codex").options.first(where: { $0.id == "or-1" })
                )
                #expect(syncedOpt.storageBadge == "Vault · Remote")

                // R09: Standalone Antigravity `gemini` policy switch via CAS updates Keychain + badge without re-entering key!
                let beforeSwitch = try #require(
                    coordinator.enrichedProviderPresentation(id: "antigravity").options.first(where: { $0.id == "gemini" })
                )
                #expect(beforeSwitch.storageBadge == "Vault · Touch ID")

                _ = try await coordinator.switchVaultProviderPolicy(
                    pluginID: "antigravity",
                    providerID: "gemini",
                    targetPolicy: .unattended,
                    expectedRevision: standaloneGemini.revision.map { .exact($0) } ?? .legacyWithoutRevision,
                    expectedBaseURL: standaloneGemini.allowedBaseUrl,
                    expectedAuthHeader: standaloneGemini.authHeader
                )
                let afterSwitch = try #require(
                    coordinator.enrichedProviderPresentation(id: "antigravity").options.first(where: { $0.id == "gemini" })
                )
                #expect(afterSwitch.storageBadge == "Vault · Remote")
                #expect(try keychain.storedPolicyThrowing("antigravity", "gemini") == .unattended)

                // R08: `migrateLegacyProviderToVault` when settings update fails AND rollback delete is cancelled
                // MUST surface the lingering Vault credential & actual policy (`Vault · Remote`) and bump UI revision!
                let revBefore = coordinator.pluginSettingsRevision
                do {
                    try await coordinator.migrateLegacyProviderToVault(
                        pluginID: "codex",
                        providerID: "orphan-mig",
                        baseURL: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        deleteLegacy: false
                    )
                    Issue.record("Expected migrateLegacyProviderToVault to throw when settings update fails")
                } catch {
                    let message = error.localizedDescription
                    #expect(message.contains("orphan-mig"))
                    #expect(message.contains("Vault · Remote"))
                    #expect(message.contains("ctrlx vault rm --plugin codex --provider orphan-mig --if-revision "))
                }
                #expect(coordinator.pluginSettingsRevision > revBefore)
                #expect(vaultStore.metadata(pluginID: "codex", providerID: "orphan-mig")?.effectiveAccessPolicy == .unattended)
            }
        }

        @Test("R02, R05, R06 & R08 (Round 2): Stale key rotation blocked by CAS, rename-only preserves desync, unilateral missing never shows Touch ID, and concurrent migration conflict avoids rm guidance")
        func r02R05R06R08Round2HostRegressions() async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-r2-host-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state", isDirectory: true))
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("state/plugins/codex", isDirectory: true),
                withIntermediateDirectories: true
            )
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let secrets = SecretsService.inMemory()
            let keychain = VaultKeychainClient.inMemory()

            // Seed three Codex providers:
            // 1) `desync-rename`: Keychain `.unattended`, stale index `.touchID` (tests rename-only preserves desync & stale rotation CAS)
            // 2) `missing-index`: `storage_mode == vault_data_protection`, Keychain `.unattended`, NO index entry
            // 3) `missing-kc`: `storage_mode == vault_data_protection`, index `.touchID`, NO Keychain item
            let p1 = CodexProviderProfile(
                id: "desync-rename",
                name: "OpenRouter",
                baseURL: "https://openrouter.ai/api/v1",
                model: "gpt-5",
                environmentKey: "OPENROUTER_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let p2 = CodexProviderProfile(
                id: "missing-index",
                name: "Missing Index Remote",
                baseURL: "https://openrouter.ai/api/v1",
                model: "gpt-5",
                environmentKey: "OPENROUTER_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let p3 = CodexProviderProfile(
                id: "missing-kc",
                name: "Missing Keychain",
                baseURL: "https://openrouter.ai/api/v1",
                model: "gpt-5",
                environmentKey: "OPENROUTER_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            try JSONEncoder().encode(CodexSettings(providers: [p1, p2, p3]))
                .write(to: root.appendingPathComponent("state/plugins/codex/settings.json"))

            let p1Meta = try await vaultStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "desync-rename",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-p1-initial",
                    accessPolicy: .unattended
                ),
                reason: "seed-p1",
                keychain: keychain
            )
            try vaultStore.upsert(.init(
                pluginID: "codex",
                providerID: "desync-rename",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                revision: p1Meta.revision,
                accessPolicy: .touchID
            ))
            try await keychain.store(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "missing-index",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-p2-remote",
                    accessPolicy: .unattended
                ),
                "seed-p2"
            )
            try vaultStore.upsert(.init(
                pluginID: "codex",
                providerID: "missing-kc",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                revision: "rev-p3",
                accessPolicy: .touchID
            ))

            // Seed legacy secret for R08 concurrent conflict migration test (not in codex settings -> markProviderStorageMode fails).
            let conflictMigAccount = AgentProviderKeychainAccount.account(pluginID: "codex", providerID: "conflict-mig")
            try await secrets.storeSecret("sk-legacy-conflict", conflictMigAccount)

            var mockVault = VaultHelperClient.testValue
            mockVault.inspectPolicies = { pluginID, additional in
                try vaultStore.inspectPolicies(keychain: keychain, pluginID: pluginID, additionalProviders: additional)
            }
            mockVault.syncPolicies = { pluginID, providerID, additional in
                try vaultStore.syncPoliciesFromKeychain(
                    keychain: keychain,
                    pluginID: pluginID,
                    providerID: providerID,
                    additionalProviders: additional
                )
            }
            mockVault.setSecretWithPolicyChecked = { pluginID, providerID, url, auth, secret, policy, expectedRev, expectedKCRev, expectedCurrentPolicy in
                try await vaultStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: pluginID,
                        providerID: providerID,
                        allowedBaseUrl: url,
                        authHeader: auth,
                        secret: secret,
                        accessPolicy: policy
                    ),
                    reason: "gui-save",
                    keychain: keychain,
                    expectedRevision: expectedRev,
                    expectedKeychainRevision: expectedKCRev,
                    expectedCurrentPolicy: expectedCurrentPolicy
                )
            }
            mockVault.setPolicyChecked = { pluginID, providerID, policy, expectedRev, expectedKCRev, expectedCurrentPolicy, expectedURL, expectedAuth in
                try await vaultStore.updatePolicyAtomically(
                    pluginID: pluginID,
                    providerID: providerID,
                    newPolicy: policy,
                    reason: "gui-switch",
                    keychain: keychain,
                    revisionExpectation: expectedRev,
                    expectedKeychainRevision: expectedKCRev,
                    expectedCurrentPolicy: expectedCurrentPolicy,
                    expectedBaseURL: expectedURL,
                    expectedAuthHeader: expectedAuth
                )
            }
            mockVault.setSecretIfAbsent = { pluginID, providerID, url, auth, secret in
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
            }
            mockVault.removeSecretIfRevision = { _, _, _ in
                // Simulate another operation replacing the Vault credential concurrently (`R08`)!
                false
            }

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self] = mockVault
                $0[SecretsService.self] = secrets
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths

                // 1. R05 (unilateral missing): Even BEFORE refresh, `missing-index` NEVER falls back to `Vault · Touch ID`!
                let preRefreshMissingIdx = try #require(
                    coordinator.enrichedProviderPresentation(id: "codex").options.first(where: { $0.id == "missing-index" })
                )
                #expect(preRefreshMissingIdx.storageBadge == "Vault · Out of Sync")

                // After refresh, ALL THREE desynced/missing providers show `Vault · Out of Sync`!
                await coordinator.refreshVaultPolicySyncStatus()
                for id in ["desync-rename", "missing-index", "missing-kc"] {
                    #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "codex", providerID: id) == true)
                    let opt = try #require(coordinator.enrichedProviderPresentation(id: "codex").options.first(where: { $0.id == id }))
                    #expect(opt.storageBadge == "Vault · Out of Sync")
                }

                // `syncVaultPolicyIndex` MUST throw for `missing-index` AND `missing-kc` while keeping both flagged Out of Sync!
                do {
                    try await coordinator.syncVaultPolicyIndex(pluginID: "codex", providerID: "missing-index")
                    Issue.record("Expected syncVaultPolicyIndex to fail for missing-in-index entry")
                } catch {
                    #expect(error.localizedDescription.contains("missing in providers.json"))
                }
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "codex", providerID: "missing-index") == true)

                do {
                    try await coordinator.syncVaultPolicyIndex(pluginID: "codex", providerID: "missing-kc")
                    Issue.record("Expected syncVaultPolicyIndex to fail for missing-in-keychain entry")
                } catch {
                    #expect(error.localizedDescription.contains("missing in Keychain"))
                }
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "codex", providerID: "missing-kc") == true)

                // 2. R05 (rename-only edit): Editing ONLY name on `desync-rename` (blank key, unchanged policy `.unattended`)
                //    MUST NOT call `onVaultMutated` and MUST keep `Vault · Out of Sync` instead of reverting to fake `Vault · Touch ID`!
                let originalDraft = AgentProviderDraft(profile: p1, pluginID: "codex")
                var renamedDraft = originalDraft
                renamedDraft.name = "OpenRouter Renamed"
                var vaultMutated = false
                let renameErr = await AgentProviderSaveWorkflow.commit(
                    pluginID: "codex",
                    original: originalDraft,
                    draft: renamedDraft,
                    trimmedKey: "",
                    usesWriteOnlyVault: true,
                    isExistingVaultManaged: true,
                    isLoopback: false,
                    isClaude: false,
                    desiredAccessPolicy: .unattended,
                    existingAccessPolicy: .unattended,
                    expectedVaultRevision: p1Meta.revision.map { .exact($0) } ?? .legacyWithoutRevision,
                    onVaultMutated: { vaultMutated = true },
                    secrets: secrets,
                    vaultHelper: mockVault,
                    persistSettings: { _ in nil },
                    rollbackSettings: { _, _ in }
                )
                #expect(renameErr == nil)
                #expect(vaultMutated == false)
                // Mirror `AgentsSettingsView` `onCommitted(didMutateVault ? id : nil)`
                if vaultMutated {
                    coordinator.clearVaultPolicyDesync(pluginID: "codex", providerID: "desync-rename")
                }
                await coordinator.refreshVaultPolicySyncStatus(republish: false)
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "codex", providerID: "desync-rename") == true)
                let afterRenameOpt = try #require(
                    coordinator.enrichedProviderPresentation(id: "codex").options.first(where: { $0.id == "desync-rename" })
                )
                #expect(afterRenameOpt.storageBadge == "Vault · Out of Sync")

                // 3. R02 / R06: Stale GUI form rotating Key with `.unattended` after CLI upgraded `desync-rename` to `.touchID`
                //    MUST fail with reload message, roll back settings, and preserve CLI's `.touchID` credential!
                let staleRevision = try #require(p1Meta.revision)
                _ = try await vaultStore.updatePolicyAtomically(
                    pluginID: "codex",
                    providerID: "desync-rename",
                    newPolicy: .touchID,
                    reason: "cli-upgrade-concurrent",
                    keychain: keychain,
                    revisionExpectation: .exact(staleRevision)
                )
                var rolledBack = false
                var staleMutated = false
                let staleRotateErr = await AgentProviderSaveWorkflow.commit(
                    pluginID: "codex",
                    original: originalDraft,
                    draft: originalDraft,
                    trimmedKey: "sk-stale-rotated",
                    usesWriteOnlyVault: true,
                    isExistingVaultManaged: true,
                    isLoopback: false,
                    isClaude: false,
                    desiredAccessPolicy: .unattended,
                    existingAccessPolicy: .unattended,
                    expectedVaultRevision: .exact(staleRevision),
                    onVaultMutated: { staleMutated = true },
                    secrets: secrets,
                    vaultHelper: mockVault,
                    persistSettings: { _ in nil },
                    rollbackSettings: { _, _ in rolledBack = true }
                )
                #expect(staleRotateErr?.contains("Close and reopen Edit") == true)
                #expect(rolledBack == true)
                #expect(staleMutated == false)
                #expect(try keychain.storedPolicyThrowing("codex", "desync-rename") == .touchID)
                #expect(try await keychain.load("codex", "desync-rename", "verify").secret == "sk-p1-initial")

                // 4. R08: `migrateLegacyProviderToVault` when `removeSecretIfRevision` returns `false`
                //    MUST report concurrent modification WITHOUT asserting stale `Vault · Remote` or suggesting `ctrlx vault rm`!
                let revBefore = coordinator.pluginSettingsRevision
                do {
                    try await coordinator.migrateLegacyProviderToVault(
                        pluginID: "codex",
                        providerID: "conflict-mig",
                        baseURL: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        deleteLegacy: false
                    )
                    Issue.record("Expected migrateLegacyProviderToVault to throw on settings failure")
                } catch {
                    let message = error.localizedDescription
                    #expect(message.contains("conflict-mig"))
                    #expect(message.contains("concurrently modified"))
                    #expect(message.contains("ctrlx vault ls"))
                    #expect(!message.contains("Vault · Remote"))
                    #expect(!message.contains("ctrlx vault rm"))
                }
                #expect(coordinator.pluginSettingsRevision > revBefore)
            }
        }

        @Test("R02, R05, R06 & R08 (Round 3): PartialCommit/missing-index GUI downgrade blocked, CLI-bound provider flagged on inspect failure, and rollback partialCommit distinguishes stale index")
        func r02R05R06R08Round3HostRegressions() async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-r3-host-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state", isDirectory: true))
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("state/plugins/codex", isDirectory: true),
                withIntermediateDirectories: true
            )
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let secrets = SecretsService.inMemory()
            let keychain = VaultKeychainClient.inMemory()

            // Provider `cli-bound` has `storageMode == nil` in settings.json, but IS bound in `providers.json` (CLI `vault set`).
            let cliBoundProfile = CodexProviderProfile(
                id: "cli-bound",
                name: "CLI Bound Provider",
                baseURL: "https://openrouter.ai/api/v1",
                model: "gpt-5",
                environmentKey: "OPENROUTER_API_KEY",
                storageMode: nil
            )
            let partialProfile = CodexProviderProfile(
                id: "partial-gui",
                name: "Partial GUI",
                baseURL: "https://openrouter.ai/api/v1",
                model: "gpt-5",
                environmentKey: "OPENROUTER_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            try JSONEncoder().encode(CodexSettings(providers: [cliBoundProfile, partialProfile]))
                .write(to: root.appendingPathComponent("state/plugins/codex/settings.json"))

            _ = try await vaultStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "cli-bound",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-cli-bound",
                    accessPolicy: .touchID
                ),
                reason: "seed-cli-bound",
                keychain: keychain
            )
            let partialSeed = try await vaultStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "partial-gui",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-partial-gui",
                    accessPolicy: .unattended
                ),
                reason: "seed-partial-gui",
                keychain: keychain
            )
            let partialRev = try #require(partialSeed.revision)

            // Seed legacy secret for R08 rollback partialCommit test (missing from settings.json -> markProviderStorageMode fails).
            let partialRollbackAccount = AgentProviderKeychainAccount.account(pluginID: "codex", providerID: "mig-partial-del")
            try await secrets.storeSecret("sk-mig-partial", partialRollbackAccount)

            let failInspect = LockIsolated(true)
            var mockVault = VaultHelperClient.testValue
            mockVault.inspectPolicies = { pluginID, additional in
                if failInspect.value {
                    throw VaultError.processFailure("helper crashed")
                }
                return try vaultStore.inspectPolicies(keychain: keychain, pluginID: pluginID, additionalProviders: additional)
            }
            mockVault.setSecretWithPolicyChecked = { pluginID, providerID, url, auth, secret, policy, expectedRev, expectedKCRev, expectedCurrentPolicy in
                try await vaultStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: pluginID,
                        providerID: providerID,
                        allowedBaseUrl: url,
                        authHeader: auth,
                        secret: secret,
                        accessPolicy: policy
                    ),
                    reason: "gui-save",
                    keychain: keychain,
                    expectedRevision: expectedRev,
                    expectedKeychainRevision: expectedKCRev,
                    expectedCurrentPolicy: expectedCurrentPolicy
                )
            }
            mockVault.setSecretIfAbsent = { pluginID, providerID, url, auth, secret in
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
            }
            mockVault.removeSecretIfRevision = { pluginID, providerID, expectedRev in
                // Inject real `removeSecretAtomically` `beforeCommit` rename failure (`VaultError.partialCommit`)!
                try await vaultStore.removeSecretAtomically(
                    pluginID: pluginID,
                    providerID: providerID,
                    reason: "rollback-partial",
                    keychain: keychain,
                    expectedRevision: expectedRev,
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
                return true
            }

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self] = mockVault
                $0[SecretsService.self] = secrets
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths

                // 1. R05: When `inspectPolicies` fails, CLI-bound provider (`storageMode == nil`, indexed in `providers.json`)
                //    MUST ALSO be marked `Vault · Out of Sync` (never falsely showing `Vault · Touch ID`)!
                await coordinator.refreshVaultPolicySyncStatus()
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "codex", providerID: "cli-bound") == true)
                let failedInspectOpt = try #require(
                    coordinator.enrichedProviderPresentation(id: "codex").options.first(where: { $0.id == "cli-bound" })
                )
                #expect(failedInspectOpt.storageBadge == "Vault · Out of Sync")

                // Preserved path: once helper recovers, `cli-bound` returns to accurate `Vault · Touch ID`.
                failInspect.setValue(false)
                await coordinator.refreshVaultPolicySyncStatus()
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "codex", providerID: "cli-bound") == false)
                let recoveredOpt = try #require(
                    coordinator.enrichedProviderPresentation(id: "codex").options.first(where: { $0.id == "cli-bound" })
                )
                #expect(recoveredOpt.storageBadge == "Vault · Touch ID")

                // 2. R02 / R06: CLI upgrades `partial-gui` to `.touchID` with index `partialCommit` (revision stays `partialRev`).
                //    Stale GUI rotating key with `(.exact(partialRev), .exact(.unattended))` MUST be rejected!
                do {
                    _ = try await vaultStore.updatePolicyAtomically(
                        pluginID: "codex",
                        providerID: "partial-gui",
                        newPolicy: .touchID,
                        reason: "cli-partial-upgrade",
                        keychain: keychain,
                        beforeCommit: { throw VaultError.processFailure("rename failed") }
                    )
                } catch VaultError.partialCommit {
                    // Expected
                }
                let partialDraft = AgentProviderDraft(profile: partialProfile, pluginID: "codex")
                var rolledBack = false
                let errStalePartial = await AgentProviderSaveWorkflow.commit(
                    pluginID: "codex",
                    original: partialDraft,
                    draft: partialDraft,
                    trimmedKey: "sk-stale-downgrade",
                    usesWriteOnlyVault: true,
                    isExistingVaultManaged: true,
                    isLoopback: false,
                    isClaude: false,
                    desiredAccessPolicy: .unattended,
                    existingAccessPolicy: .unattended,
                    expectedVaultRevision: .exact(partialRev),
                    expectedCurrentPolicy: .exact(.unattended),
                    secrets: secrets,
                    vaultHelper: mockVault,
                    persistSettings: { _ in nil },
                    rollbackSettings: { _, _ in rolledBack = true }
                )
                #expect(errStalePartial?.contains("Close and reopen Edit") == true)
                #expect(rolledBack == true)
                #expect(try keychain.storedPolicyThrowing("codex", "partial-gui") == .touchID)
                #expect(try await keychain.load("codex", "partial-gui", "verify").secret == "sk-partial-gui")

                // 3. R08: `migrateLegacyProviderToVault` rollback hitting `removeSecretAtomically` `partialCommit`
                //    MUST report that Keychain secret was already removed (stale index only) WITHOUT claiming
                //    `Vault · Remote` remains or telling the user to run `ctrlx vault rm`!
                let revBefore = coordinator.pluginSettingsRevision
                do {
                    try await coordinator.migrateLegacyProviderToVault(
                        pluginID: "codex",
                        providerID: "mig-partial-del",
                        baseURL: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        deleteLegacy: false
                    )
                    Issue.record("Expected migrateLegacyProviderToVault to throw on settings failure")
                } catch {
                    let message = error.localizedDescription
                    #expect(message.contains("mig-partial-del"))
                    #expect(message.contains("removed the CtrlXVault Keychain credential"))
                    #expect(message.contains("providers.json"))
                    #expect(message.contains("ctrlx vault ls"))
                    #expect(!message.contains("Vault · Remote"))
                    #expect(!message.contains("ctrlx vault rm"))
                }
                #expect(try keychain.storedPolicyThrowing("codex", "mig-partial-del") == nil)
                #expect(coordinator.pluginSettingsRevision > revBefore)
            }
        }

        @Test("R02, R05 & R06 (Round 5): Host flags same-policy revision drift for Sync Index recovery, allows reopened Edit recovery, and enforces Keychain revision on missing-index edits")
        func r02R05R06Round5HostSamePolicyRevisionDesyncAndMissingIndexRecovery() async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-r5-host-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state", isDirectory: true))
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("state/plugins/codex", isDirectory: true),
                withIntermediateDirectories: true
            )
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let secrets = SecretsService.inMemory()
            let keychain = VaultKeychainClient.inMemory()

            let pDrift = CodexProviderProfile(
                id: "rev-desync",
                name: "Revision Drift",
                baseURL: "https://openrouter.ai/api/v1",
                model: "gpt-5",
                environmentKey: "OPENROUTER_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let pMissing = CodexProviderProfile(
                id: "missing-rev",
                name: "Missing Index Rev",
                baseURL: "https://openrouter.ai/api/v1",
                model: "gpt-5",
                environmentKey: "OPENROUTER_API_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            try JSONEncoder().encode(CodexSettings(providers: [pDrift, pMissing]))
                .write(to: root.appendingPathComponent("state/plugins/codex/settings.json"))

            // 1. Same-policy `rev-A -> rev-B` partialCommit on `rev-desync`.
            _ = try await vaultStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "rev-desync",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-A",
                    accessPolicy: .touchID
                ),
                reason: "seed-A",
                keychain: keychain,
                revision: "rev-A"
            )
            do {
                _ = try await vaultStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "rev-desync",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-B",
                        accessPolicy: .touchID
                    ),
                    reason: "swap-B",
                    keychain: keychain,
                    revision: "rev-B",
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
            } catch VaultError.partialCommit {
                // Expected
            }

            // 2. Missing index with Keychain `rev-M1` -> CLI swaps to `rev-M2` (same `.touchID`) with `partialCommit`.
            try await keychain.store(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "missing-rev",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-M2",
                    accessPolicy: .touchID,
                    revision: "rev-M2"
                ),
                "seed-M2"
            )

            var mockVault = VaultHelperClient.testValue
            mockVault.inspectPolicies = { pluginID, additional in
                try vaultStore.inspectPolicies(keychain: keychain, pluginID: pluginID, additionalProviders: additional)
            }
            mockVault.syncPolicies = { pluginID, providerID, additional in
                try vaultStore.syncPoliciesFromKeychain(
                    keychain: keychain,
                    pluginID: pluginID,
                    providerID: providerID,
                    additionalProviders: additional
                )
            }
            mockVault.setSecretWithPolicyChecked = { pluginID, providerID, url, auth, secret, policy, expectedRev, expectedKCRev, expectedCurrentPolicy in
                try await vaultStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: pluginID,
                        providerID: providerID,
                        allowedBaseUrl: url,
                        authHeader: auth,
                        secret: secret,
                        accessPolicy: policy
                    ),
                    reason: "gui-save",
                    keychain: keychain,
                    expectedRevision: expectedRev,
                    expectedKeychainRevision: expectedKCRev,
                    expectedCurrentPolicy: expectedCurrentPolicy
                )
            }
            mockVault.setPolicyChecked = { pluginID, providerID, policy, expectedRev, expectedKCRev, expectedCurrentPolicy, expectedURL, expectedAuth in
                try await vaultStore.updatePolicyAtomically(
                    pluginID: pluginID,
                    providerID: providerID,
                    newPolicy: policy,
                    reason: "gui-switch",
                    keychain: keychain,
                    revisionExpectation: expectedRev,
                    expectedKeychainRevision: expectedKCRev,
                    expectedCurrentPolicy: expectedCurrentPolicy,
                    expectedBaseURL: expectedURL,
                    expectedAuthHeader: expectedAuth
                )
            }

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self] = mockVault
                $0[SecretsService.self] = secrets
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths

                // R05: Host detects same-policy revision drift and keeps `Vault · Out of Sync` (Sync Index visible)!
                await coordinator.refreshVaultPolicySyncStatus()
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "codex", providerID: "rev-desync") == true)
                let driftOpt = try #require(
                    coordinator.enrichedProviderPresentation(id: "codex").options.first(where: { $0.id == "rev-desync" })
                )
                #expect(driftOpt.storageBadge == "Vault · Out of Sync")

                // Sync Index heals `providers.json` to `rev-B` and restores `Vault · Touch ID`!
                try await coordinator.syncVaultPolicyIndex(pluginID: "codex", providerID: "rev-desync")
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "codex", providerID: "rev-desync") == false)
                #expect(vaultStore.metadata(pluginID: "codex", providerID: "rev-desync")?.revision == "rev-B")
                let healedOpt = try #require(
                    coordinator.enrichedProviderPresentation(id: "codex").options.first(where: { $0.id == "rev-desync" })
                )
                #expect(healedOpt.storageBadge == "Vault · Touch ID")

                // Re-introduce `rev-B -> rev-C` drift and verify reopened Edit carrying `(index: rev-B, kc: rev-C)` recovers directly!
                do {
                    _ = try await vaultStore.storeSecretAtomically(
                        record: VaultProviderSecretRecord(
                            pluginID: "codex",
                            providerID: "rev-desync",
                            allowedBaseUrl: "https://openrouter.ai/api/v1",
                            authHeader: .authorizationBearer,
                            secret: "sk-C",
                            accessPolicy: .touchID
                        ),
                        reason: "swap-C",
                        keychain: keychain,
                        revision: "rev-C",
                        beforeCommit: { throw VaultError.processFailure("rename failed") }
                    )
                } catch VaultError.partialCommit {
                    // Expected
                }
                let driftDraft = AgentProviderDraft(profile: pDrift, pluginID: "codex")
                let directRecoverErr = await AgentProviderSaveWorkflow.commit(
                    pluginID: "codex",
                    original: driftDraft,
                    draft: driftDraft,
                    trimmedKey: "",
                    usesWriteOnlyVault: true,
                    isExistingVaultManaged: true,
                    isLoopback: false,
                    isClaude: false,
                    desiredAccessPolicy: .unattended,
                    existingAccessPolicy: .touchID,
                    expectedVaultRevision: .exact("rev-B"),
                    expectedKeychainRevision: .exact("rev-C"),
                    expectedCurrentPolicy: .exact(.touchID),
                    secrets: secrets,
                    vaultHelper: mockVault,
                    persistSettings: { _ in nil },
                    rollbackSettings: { _, _ in }
                )
                #expect(directRecoverErr == nil)
                #expect(try keychain.storedPolicyThrowing("codex", "rev-desync") == .unattended)

                // R02 / R06: Missing-index Edit opened on `rev-M1` is blocked after CLI swapped to `rev-M2`!
                let missingDraft = AgentProviderDraft(profile: pMissing, pluginID: "codex")
                let errMissingSwitch = await AgentProviderSaveWorkflow.commit(
                    pluginID: "codex",
                    original: missingDraft,
                    draft: missingDraft,
                    trimmedKey: "",
                    usesWriteOnlyVault: true,
                    isExistingVaultManaged: true,
                    isLoopback: false,
                    isClaude: false,
                    desiredAccessPolicy: .unattended,
                    existingAccessPolicy: .touchID,
                    expectedVaultRevision: .absent,
                    expectedKeychainRevision: .exact("rev-M1"),
                    expectedCurrentPolicy: .exact(.touchID),
                    secrets: secrets,
                    vaultHelper: mockVault,
                    persistSettings: { _ in nil },
                    rollbackSettings: { _, _ in }
                )
                #expect(errMissingSwitch?.contains("Close and reopen Edit") == true)
                let errMissingRotate = await AgentProviderSaveWorkflow.commit(
                    pluginID: "codex",
                    original: missingDraft,
                    draft: missingDraft,
                    trimmedKey: "sk-stale-missing",
                    usesWriteOnlyVault: true,
                    isExistingVaultManaged: true,
                    isLoopback: false,
                    isClaude: false,
                    desiredAccessPolicy: .unattended,
                    existingAccessPolicy: .touchID,
                    expectedVaultRevision: .absent,
                    expectedKeychainRevision: .exact("rev-M1"),
                    expectedCurrentPolicy: .exact(.touchID),
                    secrets: secrets,
                    vaultHelper: mockVault,
                    persistSettings: { _ in nil },
                    rollbackSettings: { _, _ in }
                )
                #expect(errMissingRotate?.contains("Close and reopen Edit") == true)
                #expect(try keychain.storedPolicyThrowing("codex", "missing-rev") == .touchID)
                #expect(try await keychain.load("codex", "missing-rev", "verify").secret == "sk-M2")
            }
        }

        @Test("R05 (Round 6): Host keeps Vault Out of Sync and rejects Sync Index after URL re-bind partialCommit, then heals on re-entered key")
        func r05Round6HostBindingMismatchKeepsOutOfSyncAndRejectsSyncIndex() async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-host-r6-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state", isDirectory: true))
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("state/plugins/codex", isDirectory: true),
                withIntermediateDirectories: true
            )
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let keychain = VaultKeychainClient.inMemory()
            let secrets = SecretsService.inMemory()

            let originalProfile = CodexProviderProfile(
                id: "rebind-gw",
                name: "Rebind GW",
                baseURL: "https://url-a.example/v1",
                model: "gpt-5",
                models: ["gpt-5"],
                environmentKey: "REBIND_GW_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            try JSONEncoder().encode(CodexSettings(providers: [originalProfile]))
                .write(to: root.appendingPathComponent("state/plugins/codex/settings.json"))

            // Seed `(URL A, rev-A, .unattended)`, then trigger URL A -> URL B `partialCommit`!
            _ = try await vaultStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "rebind-gw",
                    allowedBaseUrl: "https://url-a.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-A",
                    accessPolicy: .unattended
                ),
                reason: "seed-A",
                keychain: keychain,
                revision: "rev-A"
            )
            do {
                _ = try await vaultStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "rebind-gw",
                        allowedBaseUrl: "https://url-b.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-B",
                        accessPolicy: .unattended
                    ),
                    reason: "rebind-B-partial",
                    keychain: keychain,
                    revision: "rev-B",
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
            } catch VaultError.partialCommit {
                // Expected
            }

            var mockVault = VaultHelperClient.testValue
            mockVault.status = { .available(accessGroup: "TEST.vault", teamID: "TEST") }
            mockVault.inspectPolicies = { pluginID, additional in
                try vaultStore.inspectPolicies(keychain: keychain, pluginID: pluginID, additionalProviders: additional)
            }
            mockVault.syncPolicies = { pluginID, providerID, additional in
                try vaultStore.syncPoliciesFromKeychain(
                    keychain: keychain,
                    pluginID: pluginID,
                    providerID: providerID,
                    additionalProviders: additional
                )
            }
            mockVault.setSecretWithPolicyChecked = { pluginID, providerID, url, auth, secret, policy, expectedRev, expectedKCRev, expectedCurrentPolicy in
                try await vaultStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: pluginID,
                        providerID: providerID,
                        allowedBaseUrl: url,
                        authHeader: auth,
                        secret: secret,
                        accessPolicy: policy ?? .defaultForNewProvider
                    ),
                    reason: "rebind-heal",
                    keychain: keychain,
                    expectedRevision: expectedRev,
                    expectedKeychainRevision: expectedKCRev,
                    expectedCurrentPolicy: expectedCurrentPolicy
                )
            }

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self] = mockVault
                $0[SecretsService.self] = secrets
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths

                await coordinator.refreshVaultPolicySyncStatus()
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "codex", providerID: "rebind-gw") == true)
                let beforeSyncOpt = try #require(
                    coordinator.enrichedProviderPresentation(id: "codex").options.first(where: { $0.id == "rebind-gw" })
                )
                #expect(beforeSyncOpt.storageBadge == "Vault · Out of Sync")

                // Clicking Sync Index MUST fail, preserve `Vault · Out of Sync`, and NOT overwrite `rev-A`!
                var syncErrorMessage: String?
                do {
                    try await coordinator.syncVaultPolicyIndex(pluginID: "codex", providerID: "rebind-gw")
                    Issue.record("Expected syncVaultPolicyIndex to reject URL binding mismatch")
                } catch {
                    syncErrorMessage = error.localizedDescription
                }
                #expect(syncErrorMessage?.contains("different Base URL or auth header") == true)
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "codex", providerID: "rebind-gw") == true)
                #expect(vaultStore.metadata(pluginID: "codex", providerID: "rebind-gw")?.revision == "rev-A")
                let afterFailedSyncOpt = try #require(
                    coordinator.enrichedProviderPresentation(id: "codex").options.first(where: { $0.id == "rebind-gw" })
                )
                #expect(afterFailedSyncOpt.storageBadge == "Vault · Out of Sync")

                // Re-entering key from reopened Edit (`index: rev-A, kc: rev-B`) re-binds cleanly & clears Out of Sync!
                let draft = AgentProviderDraft(profile: originalProfile, pluginID: "codex")
                let healErr = await AgentProviderSaveWorkflow.commit(
                    pluginID: "codex",
                    original: draft,
                    draft: draft,
                    trimmedKey: "sk-rebound-clean",
                    usesWriteOnlyVault: true,
                    isExistingVaultManaged: true,
                    isLoopback: false,
                    isClaude: false,
                    desiredAccessPolicy: .unattended,
                    existingAccessPolicy: .unattended,
                    expectedVaultRevision: .exact("rev-A"),
                    expectedKeychainRevision: .exact("rev-B"),
                    expectedCurrentPolicy: .exact(.unattended),
                    secrets: secrets,
                    vaultHelper: mockVault,
                    persistSettings: { _ in nil },
                    rollbackSettings: { _, _ in }
                )
                #expect(healErr == nil)
                await coordinator.refreshVaultPolicySyncStatus()
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "codex", providerID: "rebind-gw") == false)
                let healedOpt = try #require(
                    coordinator.enrichedProviderPresentation(id: "codex").options.first(where: { $0.id == "rebind-gw" })
                )
                #expect(healedOpt.storageBadge == "Vault · Remote")
            }
        }

        @Test("R04, R05, R06 & R08 (Round 8): Host recovers pending dual-write via GUI editor expectation and distinguishes rollback companion metadata cleanup failure")
        func r04R05R06R08Round8HostPendingGUIRecoveryAndRollbackMetadataCleanupMessage() async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-host-r8-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state", isDirectory: true))
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("state/plugins/codex", isDirectory: true),
                withIntermediateDirectories: true
            )
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let secrets = SecretsService.inMemory()

            let pendingProfile = CodexProviderProfile(
                id: "pending-gw",
                name: "Pending GW",
                baseURL: "https://url-a.example/v1",
                model: "gpt-5",
                models: ["gpt-5"],
                environmentKey: "PENDING_GW_KEY",
                storageMode: VaultProviderStorageMode.vaultDataProtection.rawValue
            )
            let migrateProfile = CodexProviderProfile(
                id: "mig-meta-err",
                name: "Mig Meta Err",
                baseURL: "https://mig.example/v1",
                model: "gpt-5",
                models: ["gpt-5"],
                environmentKey: "MIG_META_KEY",
                storageMode: VaultProviderStorageMode.legacyLoginKeychain.rawValue
            )
            try JSONEncoder().encode(CodexSettings(providers: [pendingProfile, migrateProfile]))
                .write(to: root.appendingPathComponent("state/plugins/codex/settings.json"))
            try await secrets.storeSecret(
                "sk-legacy-mig",
                AgentProviderKeychainAccount.account(pluginID: "codex", providerID: "mig-meta-err")
            )

            // Simulate pending dual-write: index holds `rev-A`, Keychain reports `.pending(target: "rev-B", prior: "rev-A")`
            // while encrypted secret holds `rev-B`.
            try vaultStore.upsert(.init(
                pluginID: "codex",
                providerID: "pending-gw",
                allowedBaseUrl: "https://url-a.example/v1",
                authHeader: .authorizationBearer,
                revision: "rev-A",
                accessPolicy: .touchID
            ))
            let baseKeychain = VaultKeychainClient.inMemory()
            try await baseKeychain.store(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "pending-gw",
                    allowedBaseUrl: "https://url-a.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-B",
                    accessPolicy: .touchID,
                    revision: "rev-B"
                ),
                "seed-B"
            )
            let isPending = LockIsolated(true)
            var pendingKeychain = baseKeychain
            pendingKeychain.storedRevisionStateThrowing = { pluginID, providerID in
                if pluginID == "codex", providerID == "pending-gw", isPending.value {
                    return .pending(targetRevision: "rev-B", priorRevision: "rev-A")
                }
                return try baseKeychain.storedRevisionStateThrowing(pluginID, providerID)
            }
            pendingKeychain.storedBindingStateThrowing = { pluginID, providerID in
                if pluginID == "codex", providerID == "pending-gw", isPending.value {
                    return .unreadable
                }
                return try baseKeychain.storedBindingStateThrowing(pluginID, providerID)
            }
            pendingKeychain.storeChecked = { record, expectedRev, reason in
                try await baseKeychain.storeChecked(record, expectedRev, reason)
                if record.pluginID == "codex", record.providerID == "pending-gw" {
                    isPending.setValue(false)
                }
            }
            let kcSnapshot = pendingKeychain

            var mockVault = VaultHelperClient.testValue
            mockVault.status = { .available(accessGroup: "TEST.vault", teamID: "TEST") }
            mockVault.inspectPolicies = { pluginID, additional in
                try vaultStore.inspectPolicies(keychain: kcSnapshot, pluginID: pluginID, additionalProviders: additional)
            }
            mockVault.setSecretWithPolicyChecked = { pluginID, providerID, url, auth, secret, policy, expectedRev, expectedKCRev, expectedCurrentPolicy in
                try await vaultStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: pluginID,
                        providerID: providerID,
                        allowedBaseUrl: url,
                        authHeader: auth,
                        secret: secret,
                        accessPolicy: policy ?? .defaultForNewProvider
                    ),
                    reason: "host-gui-recover",
                    keychain: kcSnapshot,
                    expectedRevision: expectedRev,
                    expectedKeychainRevision: expectedKCRev,
                    expectedCurrentPolicy: expectedCurrentPolicy
                )
            }
            mockVault.setSecretIfAbsent = { pluginID, providerID, url, auth, _ in
                VaultProviderMetadata(
                    pluginID: pluginID,
                    providerID: providerID,
                    allowedBaseUrl: url,
                    authHeader: auth,
                    revision: "rev-mig-1",
                    accessPolicy: .defaultForNewProvider
                )
            }
            mockVault.removeSecretIfRevision = { pluginID, providerID, _ in
                throw VaultHelperClient.parseHelperError(
                    stderr: Data("[vault_partial_commit] Deleted Keychain secret for \(pluginID)/\(providerID), but cleaning up its companion metadata failed (OSStatus -36). Retry delete to complete cleanup.\n".utf8),
                    stdout: Data(),
                    exitCode: 1
                )
            }

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self] = mockVault
                $0[SecretsService.self] = secrets
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths

                // 1. R05 / R06 P2: Host surfaces `Vault · Out of Sync` for pending dual-write,
                //    and reopening Edit using `editorKeychainRevisionExpectation` heals cleanly!
                await coordinator.refreshVaultPolicySyncStatus()
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "codex", providerID: "pending-gw") == true)
                let inspected = try await mockVault.inspectPolicies("codex", [("codex", "pending-gw")])
                let match = try #require(inspected.first(where: { $0.providerID == "pending-gw" }))
                #expect(match.keychainPendingRevision == "rev-B")
                let editorKCExp = match.editorKeychainRevisionExpectation(
                    indexMetadata: vaultStore.metadata(pluginID: "codex", providerID: "pending-gw")
                )
                #expect(editorKCExp == .exact("rev-B"))

                let draft = AgentProviderDraft(profile: pendingProfile, pluginID: "codex")
                let recoverErr = await AgentProviderSaveWorkflow.commit(
                    pluginID: "codex",
                    original: draft,
                    draft: draft,
                    trimmedKey: "sk-recovered-gui",
                    usesWriteOnlyVault: true,
                    isExistingVaultManaged: true,
                    isLoopback: false,
                    isClaude: false,
                    desiredAccessPolicy: .touchID,
                    existingAccessPolicy: .touchID,
                    expectedVaultRevision: .exact("rev-A"),
                    expectedKeychainRevision: editorKCExp,
                    expectedCurrentPolicy: .exact(.touchID),
                    secrets: secrets,
                    vaultHelper: mockVault,
                    persistSettings: { _ in nil },
                    rollbackSettings: { _, _ in }
                )
                #expect(recoverErr == nil)
                await coordinator.refreshVaultPolicySyncStatus()
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "codex", providerID: "pending-gw") == false)
                let healedOpt = try #require(
                    coordinator.enrichedProviderPresentation(id: "codex").options.first(where: { $0.id == "pending-gw" })
                )
                #expect(healedOpt.storageBadge == "Vault · Touch ID")

                // 2. R04 / R08 P3: Host `migrateLegacyProviderToVault` distinguishes companion metadata cleanup
                //    failure from `providers.json` commit failure and directs user to idempotent `ctrlx vault rm`!
                //    Make settings directory unwritable so `markProviderStorageMode` fails and triggers rollback.
                let settingsDir = root.appendingPathComponent("state/plugins/codex")
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: settingsDir.path)
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: settingsDir.path) }
                var migErrMsg: String?
                do {
                    try await coordinator.migrateLegacyProviderToVault(
                        pluginID: "codex",
                        providerID: "mig-meta-err",
                        baseURL: "https://mig.example/v1",
                        authHeader: .authorizationBearer,
                        deleteLegacy: false
                    )
                    Issue.record("Expected migrateLegacyProviderToVault to fail and report rollback companion metadata cleanup failure")
                } catch {
                    migErrMsg = error.localizedDescription
                }
                #expect(migErrMsg?.contains("cleaning up its companion metadata failed") == true)
                #expect(migErrMsg?.contains("ctrlx vault rm --plugin codex --provider mig-meta-err --if-revision rev-mig-1") == true)
                #expect(migErrMsg?.contains("updating providers.json failed") == false)
            }
        }

        @Test("R05, R06 & R09 (Round 10): Standalone Antigravity Gemini recovers pending(B,A) via Settings switch snapshot and rejects concurrent CLI replacement")
        func r05R06R09Round10StandaloneGeminiPendingRecoveryAndConcurrentRejection() async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-r10-gemini-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state", isDirectory: true))
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("state/plugins/antigravity", isDirectory: true),
                withIntermediateDirectories: true
            )
            // Standalone Gemini: NO providers[] entry in antigravity settings.json.
            try JSONEncoder().encode(AntigravitySettings())
                .write(to: root.appendingPathComponent("state/plugins/antigravity/settings.json"))

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            let baseKeychain = VaultKeychainClient.inMemory()
            let secrets = SecretsService.inMemory()

            // Seed standalone `antigravity/gemini` at `rev-A` (.touchID), then simulate same-policy
            // rotation A -> B where Phase 3 finalize failed (secret is `rev-B`, companion meta is `pending(B, A)`, index is `rev-A`).
            _ = try await vaultStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "antigravity",
                    providerID: "gemini",
                    allowedBaseUrl: AntigravitySettings.officialGeminiBaseURL,
                    authHeader: .xGoogAPIKey,
                    secret: "AIza-A",
                    accessPolicy: .touchID
                ),
                reason: "seed-A",
                keychain: baseKeychain,
                revision: "rev-A"
            )
            try await baseKeychain.store(
                VaultProviderSecretRecord(
                    pluginID: "antigravity",
                    providerID: "gemini",
                    allowedBaseUrl: AntigravitySettings.officialGeminiBaseURL,
                    authHeader: .xGoogAPIKey,
                    secret: "AIza-B",
                    accessPolicy: .touchID,
                    revision: "rev-B"
                ),
                "phase2-B"
            )
            let pendingState = LockIsolated<(target: String, prior: String)?>(("rev-B", "rev-A"))
            var pendingKeychain = baseKeychain
            pendingKeychain.storedRevisionStateThrowing = { pluginID, providerID in
                if pluginID == "antigravity", providerID == "gemini", let p = pendingState.value {
                    return .pending(targetRevision: p.target, priorRevision: p.prior)
                }
                return try baseKeychain.storedRevisionStateThrowing(pluginID, providerID)
            }
            pendingKeychain.storedBindingStateThrowing = { pluginID, providerID in
                if pluginID == "antigravity", providerID == "gemini", pendingState.value != nil {
                    return .unreadable
                }
                return try baseKeychain.storedBindingStateThrowing(pluginID, providerID)
            }
            pendingKeychain.updatePolicyChecked = { pluginID, providerID, newPolicy, expectedURL, expectedAuth, expectedRev, newRev, reason in
                let binding = try await baseKeychain.updatePolicyChecked(
                    pluginID,
                    providerID,
                    newPolicy,
                    expectedURL,
                    expectedAuth,
                    expectedRev,
                    newRev,
                    reason
                )
                if pluginID == "antigravity", providerID == "gemini" {
                    pendingState.setValue(nil)
                }
                return binding
            }
            let kcSnapshot = pendingKeychain

            var mockVault = VaultHelperClient.testValue
            mockVault.status = { .available(accessGroup: "TEST.vault", teamID: "TEST") }
            mockVault.inspectPolicies = { pluginID, additional in
                try vaultStore.inspectPolicies(keychain: kcSnapshot, pluginID: pluginID, additionalProviders: additional)
            }
            mockVault.syncPolicies = { pluginID, providerID, additional in
                try vaultStore.syncPoliciesFromKeychain(
                    keychain: kcSnapshot,
                    pluginID: pluginID,
                    providerID: providerID,
                    additionalProviders: additional
                )
            }
            mockVault.setPolicyChecked = { pluginID, providerID, policy, expectedRev, expectedKCRev, expectedCurrentPolicy, expectedURL, expectedAuth in
                try await vaultStore.updatePolicyAtomically(
                    pluginID: pluginID,
                    providerID: providerID,
                    newPolicy: policy,
                    reason: "standalone-gemini-switch",
                    keychain: kcSnapshot,
                    revisionExpectation: expectedRev,
                    expectedKeychainRevision: expectedKCRev,
                    expectedCurrentPolicy: expectedCurrentPolicy,
                    expectedBaseURL: expectedURL,
                    expectedAuthHeader: expectedAuth
                )
            }

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[VaultHelperClient.self] = mockVault
                $0[SecretsService.self] = secrets
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths

                // 1. Settings loads and refreshes Vault sync status: standalone Gemini shows `Out of Sync`,
                //    `Sync Index` refuses pending state, and `standaloneVaultSwitchExpectations` computes `.exact("rev-B")`!
                await coordinator.refreshVaultPolicySyncStatus()
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "antigravity", providerID: "gemini") == true)
                await #expect(throws: AgentProviderError.self) {
                    try await coordinator.syncVaultPolicyIndex(pluginID: "antigravity", providerID: "gemini")
                }

                let metaA = try #require(coordinator.vaultProviderMetadata(pluginID: "antigravity", providerID: "gemini"))
                // Reproducer contrast: passing only index revision `rev-A` (prior bug) fails on `pending(B, A)`!
                await #expect(throws: VaultError.self) {
                    _ = try await coordinator.switchVaultProviderPolicy(
                        pluginID: "antigravity",
                        providerID: "gemini",
                        targetPolicy: .unattended,
                        expectedRevision: .exact("rev-A"),
                        expectedCurrentPolicy: .exact(.touchID),
                        expectedBaseURL: metaA.allowedBaseUrl,
                        expectedAuthHeader: metaA.authHeader
                    )
                }
                let plan1 = coordinator.standaloneVaultSwitchExpectations(for: metaA)
                #expect(plan1.targetPolicy == .unattended)
                #expect(plan1.expectedRevision == .exact("rev-A"))
                #expect(plan1.expectedKeychainRevision == .exact("rev-B"))
                #expect(plan1.expectedCurrentPolicy == .exact(.touchID))

                // Clicking Switch in Settings uses `plan1` -> heals pending(B, A), switches to Remote, and clears Out of Sync!
                let healed = try await coordinator.switchVaultProviderPolicy(
                    pluginID: "antigravity",
                    providerID: "gemini",
                    targetPolicy: plan1.targetPolicy,
                    expectedRevision: plan1.expectedRevision,
                    expectedKeychainRevision: plan1.expectedKeychainRevision,
                    expectedCurrentPolicy: plan1.expectedCurrentPolicy,
                    expectedBaseURL: metaA.allowedBaseUrl,
                    expectedAuthHeader: metaA.authHeader
                )
                #expect(healed.effectiveAccessPolicy == .unattended)
                #expect(coordinator.isVaultPolicyOutOfSync(pluginID: "antigravity", providerID: "gemini") == false)
                let healedOpt = try #require(
                    coordinator.enrichedProviderPresentation(id: "antigravity").options.first(where: { $0.id == "gemini" })
                )
                #expect(healedOpt.storageBadge == "Vault · Remote")
                #expect(try await baseKeychain.load("antigravity", "gemini", "verify").secret == "AIza-B")

                // 2. Concurrent CLI replacement after Settings loaded MUST still be rejected by CAS!
                //    Re-enter a pending state (`rev-C` in Keychain, `pending(rev-C, healed.revision)`),
                //    load Settings snapshot (`plan2` expects `rev-C`), then CLI replaces with `rev-CLI`
                //    (keeping index unchanged via `beforeCommit` fail) -> clicking Switch with stale `plan2` MUST fail!
                let healedRev = try #require(healed.revision)
                try await baseKeychain.store(
                    VaultProviderSecretRecord(
                        pluginID: "antigravity",
                        providerID: "gemini",
                        allowedBaseUrl: AntigravitySettings.officialGeminiBaseURL,
                        authHeader: .xGoogAPIKey,
                        secret: "AIza-C",
                        accessPolicy: .unattended,
                        revision: "rev-C"
                    ),
                    "phase2-C"
                )
                pendingState.setValue(("rev-C", healedRev))
                await coordinator.refreshVaultPolicySyncStatus()
                let metaHealed = try #require(coordinator.vaultProviderMetadata(pluginID: "antigravity", providerID: "gemini"))
                let plan2 = coordinator.standaloneVaultSwitchExpectations(for: metaHealed)
                #expect(plan2.targetPolicy == .touchID)
                #expect(plan2.expectedKeychainRevision == .exact("rev-C"))

                // Concurrent CLI writes `AIza-CLI` (`rev-CLI`, clears pending), index commit fails so index stays `healedRev`.
                try await baseKeychain.store(
                    VaultProviderSecretRecord(
                        pluginID: "antigravity",
                        providerID: "gemini",
                        allowedBaseUrl: AntigravitySettings.officialGeminiBaseURL,
                        authHeader: .xGoogAPIKey,
                        secret: "AIza-CLI-wins",
                        accessPolicy: .unattended,
                        revision: "rev-CLI"
                    ),
                    "cli-concurrent-replace"
                )
                pendingState.setValue(nil)

                do {
                    _ = try await coordinator.switchVaultProviderPolicy(
                        pluginID: "antigravity",
                        providerID: "gemini",
                        targetPolicy: plan2.targetPolicy,
                        expectedRevision: plan2.expectedRevision,
                        expectedKeychainRevision: plan2.expectedKeychainRevision,
                        expectedCurrentPolicy: plan2.expectedCurrentPolicy,
                        expectedBaseURL: metaHealed.allowedBaseUrl,
                        expectedAuthHeader: metaHealed.authHeader
                    )
                    Issue.record("Expected stale standalone Gemini switch snapshot to fail after concurrent CLI replacement")
                } catch VaultError.revisionMismatch {
                    // Expected
                }
                #expect(try await baseKeychain.load("antigravity", "gemini", "verify").secret == "AIza-CLI-wins")
                #expect(try baseKeychain.storedPolicyThrowing("antigravity", "gemini") == .unattended)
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

        @Test("AC-1/AC-2/AC-6/AC-7: Antigravity Settings hides ADC & CLI config, avoids disk writes on open, keeps implicit native vs explicit official with rollback, and Traex keeps CLI config")
        func settingsHidesADCAndRedundantCLIConfigWithImplicitNativeRollbackAndTraexPreservation() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("ctrlx-settings-provider-ui-\(UUID())")
            let paths = CtrlxPaths(stateRootOverride: root)
            let ctrlxRoot = root.appendingPathComponent(".cx", isDirectory: true)
            let agySettingsDir = root.appendingPathComponent("plugins/antigravity", isDirectory: true)
            let agySettingsURL = agySettingsDir.appendingPathComponent("settings.json")
            try fm.createDirectory(at: agySettingsDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: ctrlxRoot, homeDirectory: root)
            let vaultStore = VaultMetadataStore(ctrlxRootDirectory: ctrlxRoot)
            let failSetDefault = LockIsolated(true)
            var registryClient = AccountRegistryClient.backed(by: registry)
            let realSetDefault = registryClient.setDefaultAccount
            registryClient.setDefaultAccount = { pluginID, accountID in
                if failSetDefault.value {
                    throw VaultError.processFailure("Injected registry write failure")
                }
                try realSetDefault(pluginID, accountID)
            }

            func allNodes(_ rootNode: NSObject) -> [NSObject] {
                var queue = [rootNode], result: [NSObject] = [], seen = Set<ObjectIdentifier>()
                while !queue.isEmpty {
                    let node = queue.removeFirst()
                    guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                    if let view = node as? NSView, view.isHiddenOrHasHiddenAncestor { continue }
                    result.append(node)
                    let childrenSel = NSSelectorFromString("accessibilityChildren")
                    if node.responds(to: childrenSel), let kids = node.perform(childrenSel)?.takeUnretainedValue() as? [NSObject] {
                        queue += kids
                    }
                    queue += (node as? NSView)?.subviews.filter { !$0.isHidden } ?? []
                }
                return result
            }
            func accessibilityNodes(_ rootNode: NSObject) -> [NSObject] {
                var queue = [rootNode], result: [NSObject] = [], seen = Set<ObjectIdentifier>()
                while !queue.isEmpty {
                    let node = queue.removeFirst()
                    guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                    result.append(node)
                    let childrenSel = NSSelectorFromString("accessibilityChildren")
                    if node.responds(to: childrenSel), let kids = node.perform(childrenSel)?.takeUnretainedValue() as? [NSObject] {
                        queue += kids
                    }
                }
                return result
            }
            func attr(_ name: String, _ node: NSObject) -> String? {
                let sel = NSSelectorFromString(name)
                return node.responds(to: sel) ? node.perform(sel)?.takeUnretainedValue() as? String : nil
            }
            func allTextValues(_ rootNode: NSObject) -> [String] {
                allNodes(rootNode).flatMap { [attr("accessibilityValue", $0), attr("accessibilityLabel", $0), attr("accessibilityTitle", $0)].compactMap { $0 } }
            }
            func press(_ node: NSObject) -> Bool {
                let sel = NSSelectorFromString("accessibilityPerformPress")
                guard node.responds(to: sel), let imp = node.method(for: sel) else { return false }
                return unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, sel)
            }

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = registryClient
                $0[VaultMetadataClient.self] = .backed(by: vaultStore)
                $0[SecretsService.self] = .inMemory()
                $0[VaultHelperClient.self] = .testValue
                $0[StopFinalityClassifier.self].availability = { .unsupported }
                $0[ProcessRunner.self].run = { _, _, _, _ in ProcessResult(exitCode: 0, stdout: Data(), stderr: Data()) }
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths
                let pluginReg = PluginRegistry()
                pluginReg.installCoreForTesting("antigravity", core: AntigravityPluginCore(sidecar: StubAntigravitySidecar()))
                pluginReg.installCoreForTesting("codex", core: CodexPluginCore(distribution: .codex))
                pluginReg.installCoreForTesting("claude-code", core: ClaudeCodePluginCore())
                pluginReg.installCoreForTesting("traex", core: CodexPluginCore(distribution: .traex))
                coordinator.pluginRegistry = pluginReg
                defer {
                    Task {
                        await pluginReg.disable("antigravity")
                        await pluginReg.disable("codex")
                        await pluginReg.disable("claude-code")
                        await pluginReg.disable("traex")
                    }
                }

                // 1. Fresh Antigravity: ADC hidden; explicit default_provider_id or native_authentication == "adc" exposes it.
                #expect(coordinator.enrichedProviderPresentation(id: "antigravity").options.map(\.id) == ["google"])
                try JSONEncoder().encode(AntigravitySettings(nativeAuthentication: "adc")).write(to: agySettingsURL)
                let withLegacyADC = coordinator.enrichedProviderPresentation(id: "antigravity")
                #expect(withLegacyADC.options.map(\.id) == ["google", "adc"])
                #expect(withLegacyADC.defaultProviderID == "adc")
                try fm.removeItem(at: agySettingsURL)
                #expect(!fm.fileExists(atPath: agySettingsURL.path))

                // 2. Open AgentsSettingsView on untouched Antigravity (defaultProviderID == nil):
                //    zero disk writes on open, Picker hides "Current CLI configuration" & "ADC",
                //    shows Official login directly without redundant native-CLI notice/button,
                //    and hides "Current CLI configuration" Model Shortcuts row.
                let drafts = SettingsDrafts()
                drafts.selectedPluginID = "antigravity"
                let host = NSHostingView(rootView: AgentsSettingsView(drafts: drafts).environment(coordinator).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 680, height: 1000), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer { window.close() }

                for _ in 0..<80 {
                    host.layoutSubtreeIfNeeded()
                    host.window?.layoutIfNeeded()
                    let values = allTextValues(host)
                    if allNodes(host).contains(where: { attr("accessibilityIdentifier", $0) == "agentDefaultProvider-antigravity" })
                        && (values.contains("Available") || values.contains("Not found")) {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(25))
                }
                #expect(!fm.fileExists(atPath: agySettingsURL.path))
                #expect(!fm.fileExists(atPath: registry.accountsFileURL.path))

                // Verify Launch Default Provider option lists directly via the view's single-source-of-truth builder.
                let freshAgyEntries = AgentsSettingsView.launchDefaultProviderEntries(
                    pluginID: "antigravity",
                    builtInProvider: AntigravitySettings.builtInProvider,
                    managedOptions: [.init(id: "google:g1", name: "Google · Work", kind: .officialSubscription)],
                    customProviders: [("gw", "Gemini API")],
                    currentDefaultProviderID: nil,
                    showLegacyGeminiEntry: false
                )
                #expect(freshAgyEntries.map(\.providerID) == ["google", "google:g1", "gw"])
                #expect(!freshAgyEntries.contains { $0.providerID == nil || $0.providerID == "adc" })

                let configuredADCAgyEntries = AgentsSettingsView.launchDefaultProviderEntries(
                    pluginID: "antigravity",
                    builtInProvider: AntigravitySettings.builtInProvider,
                    managedOptions: [],
                    customProviders: [],
                    currentDefaultProviderID: "adc",
                    showLegacyGeminiEntry: false
                )
                #expect(configuredADCAgyEntries.map(\.providerID) == ["google", "adc"])

                let codexEntries = AgentsSettingsView.launchDefaultProviderEntries(
                    pluginID: "codex",
                    builtInProvider: CodexSettings.builtInProvider,
                    managedOptions: [],
                    customProviders: [("or", "OpenRouter")],
                    currentDefaultProviderID: nil,
                    showLegacyGeminiEntry: false
                )
                #expect(codexEntries.map(\.providerID) == ["openai", "or"])
                #expect(!codexEntries.contains { $0.providerID == nil })

                let claudeEntries = AgentsSettingsView.launchDefaultProviderEntries(
                    pluginID: "claude-code",
                    builtInProvider: ClaudeCodeSettings.builtInProvider,
                    managedOptions: [],
                    customProviders: [],
                    currentDefaultProviderID: nil,
                    showLegacyGeminiEntry: false
                )
                #expect(claudeEntries.map(\.providerID) == ["anthropic"])
                #expect(!claudeEntries.contains { $0.providerID == nil })

                let traexEntries = AgentsSettingsView.launchDefaultProviderEntries(
                    pluginID: "traex",
                    builtInProvider: nil,
                    managedOptions: [],
                    customProviders: [("team", "Team")],
                    currentDefaultProviderID: nil,
                    showLegacyGeminiEntry: false
                )
                #expect(traexEntries.map(\.providerID) == [nil, "team"])
                #expect(traexEntries.first?.title == "Current CLI configuration")

                // Verify live rendered accessibility values in NSHostingView.
                let agyPickerNode = try #require(accessibilityNodes(host).first { attr("accessibilityIdentifier", $0) == "agentDefaultProvider-antigravity" })
                #expect(attr("accessibilityValue", agyPickerNode) == "Google (official login)")
                // Exclusion: Antigravity "Execution mode" keeps "Current CLI configuration".
                #expect(accessibilityNodes(host).contains {
                    attr("accessibilityRole", $0) == NSAccessibility.Role.popUpButton.rawValue
                        && attr("accessibilityIdentifier", $0) != "agentDefaultProvider-antigravity"
                        && attr("accessibilityValue", $0) == "Current CLI configuration"
                })

                let textsBefore = allTextValues(host)
                #expect(!textsBefore.contains { $0.contains("Not explicitly configured") })
                #expect(!accessibilityNodes(host).contains { attr("accessibilityIdentifier", $0) == "agentUseOfficialDefault-antigravity" })
                #expect(!textsBefore.contains { $0.contains("Application Default Credentials (ADC)") })
                #expect(!textsBefore.contains("Default model shortcuts for Current CLI configuration"))
                #expect(textsBefore.contains("Default model shortcuts for Google (official login)"))

                // 3. Failure rollback when persisting a default provider switch keeps prior committed default untouched.
                await #expect(throws: Error.self) {
                    try await coordinator.setDefaultProviderSelection(pluginID: "antigravity", providerID: "google")
                }
                #expect(coordinator.enrichedProviderPresentation(id: "antigravity").defaultProviderID == nil)

                // 4. Success: persisting default == "google" succeeds cleanly once registry is writable.
                failSetDefault.setValue(false)
                try await coordinator.setDefaultProviderSelection(pluginID: "antigravity", providerID: "google")
                #expect(coordinator.enrichedProviderPresentation(id: "antigravity").defaultProviderID == "google")

                // 5. AC-6: Delete-default-provider confirmation copy references Official login for built-in Official
                //    agents and keeps "the current CLI configuration" for Traex.
                #expect(AgentsSettingsView.deleteProviderConfirmationMessage(
                    providerName: "OpenRouter",
                    pluginID: "codex",
                    builtInProvider: CodexSettings.builtInProvider
                ).contains("OpenAI (official login)"))
                #expect(AgentsSettingsView.deleteProviderConfirmationMessage(
                    providerName: "DeepSeek",
                    pluginID: "claude-code",
                    builtInProvider: ClaudeCodeSettings.builtInProvider
                ).contains("Anthropic (official login)"))
                #expect(AgentsSettingsView.deleteProviderConfirmationMessage(
                    providerName: "Gateway",
                    pluginID: "antigravity",
                    builtInProvider: AntigravitySettings.builtInProvider
                ).contains("Google (official login)"))
                #expect(AgentsSettingsView.deleteProviderConfirmationMessage(
                    providerName: "Team",
                    pluginID: "traex",
                    builtInProvider: nil
                ).contains("the current CLI configuration"))

                // Codex and Claude Code open with zero disk writes, display Official login directly,
                // and do not render the removed native-CLI notice or redundant Official button.
                for (targetPluginID, expectedTitle) in [
                    ("codex", "OpenAI (official login)"),
                    ("claude-code", "Anthropic (official login)"),
                ] {
                    let pluginSettingsURL = root.appendingPathComponent("plugins/\(targetPluginID)/settings.json")
                    #expect(!fm.fileExists(atPath: pluginSettingsURL.path))
                    drafts.selectedPluginID = targetPluginID
                    for _ in 0..<120 {
                        host.layoutSubtreeIfNeeded()
                        host.window?.layoutIfNeeded()
                        let values = allTextValues(host)
                        if accessibilityNodes(host).contains(where: { attr("accessibilityIdentifier", $0) == "agentDefaultProvider-\(targetPluginID)" })
                            && (values.contains("Available") || values.contains("Not found")) {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(25))
                    }
                    #expect(!fm.fileExists(atPath: pluginSettingsURL.path))
                    let picker = try #require(accessibilityNodes(host).first { attr("accessibilityIdentifier", $0) == "agentDefaultProvider-\(targetPluginID)" })
                    #expect(attr("accessibilityValue", picker) == expectedTitle)
                    #expect(!allTextValues(host).contains { $0.contains("Not explicitly configured") })
                    #expect(!accessibilityNodes(host).contains { attr("accessibilityIdentifier", $0) == "agentUseOfficialDefault-\(targetPluginID)" })
                    #expect(coordinator.enrichedProviderPresentation(id: targetPluginID).defaultProviderID == nil)
                }

                // 6. Traex (no built-in Official) retains "Current CLI configuration" in both Launch Default Provider and Model Shortcuts
                //    and does NOT show the Official default button.
                drafts.selectedPluginID = "traex"
                for _ in 0..<60 {
                    host.layoutSubtreeIfNeeded()
                    if accessibilityNodes(host).contains(where: { attr("accessibilityIdentifier", $0) == "agentDefaultProvider-traex" }) {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(25))
                }
                let traexPickerNode = try #require(accessibilityNodes(host).first { attr("accessibilityIdentifier", $0) == "agentDefaultProvider-traex" })
                #expect(attr("accessibilityValue", traexPickerNode) == "Current CLI configuration")
                #expect(!accessibilityNodes(host).contains { attr("accessibilityIdentifier", $0) == "agentUseOfficialDefault-traex" })
                #expect(allTextValues(host).contains("Default model shortcuts for Current CLI configuration"))
            }
        }

        @Test("D1 / D3 / Model catalog: Host advertises official-default capability, non-POSIX shells report offline CLI hint, and pre-launch model queries match actual launch account")
        func officialDefaultHostCapabilityNonPosixShellAndPrelaunchModels() async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-offdef-\(UUID().uuidString.prefix(6))", isDirectory: true)
            let boundDir = root.appendingPathComponent("bound", isDirectory: true)
            try FileManager.default.createDirectory(at: boundDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "Work")
            try registry.registerAccount(c1)
            try registry.bindProject(pluginID: "codex", directory: boundDir.path, identifier: c1.id)

            let seenCodexDiscoveryArgs = LockIsolated<[[String]]>([])
            let seenCodexDiscoveryEnv = LockIsolated<[[String: String]]>([])

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[RoomDirectoryClient.self].resolve = { $0 }
                $0[LoginShellPath.self] = .testValue
                $0[WorkspaceAgentProcessClient.self].version = { path in
                    path.contains("codex") ? "codex-cli 0.165.1" : "1.6.4"
                }
                $0[AgentResumeExecutableClient.self].resolve = { _, configured in "/fixture/\(configured)" }
                $0[AgentCLIClient.self].inspect = { agent, _ in
                    .available(
                        path: "/fixture/\(agent.rawValue)",
                        version: agent == .codex ? "codex-cli 0.165.1" : "1.6.4"
                    )
                }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args == ["--version"] {
                        return ProcessResult(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[ProcessRunner.self].runWithExactEnvironment = { _, arguments, environment, _, _, _ in
                    if arguments.contains("/fixture/codex") {
                        seenCodexDiscoveryArgs.withValue { $0.append(arguments) }
                        seenCodexDiscoveryEnv.withValue { $0.append(environment) }
                        return ProcessResult(
                            exitCode: 0,
                            stdout: Data(#"{"models":[{"slug":"gpt-5.4","display_name":"GPT-5.4","visibility":"list","supported_reasoning_levels":[{"effort":"high"}]}]}"#.utf8),
                            stderr: Data()
                        )
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state"))
                let pluginReg = PluginRegistry()
                pluginReg.installCoreForTesting("antigravity", core: AntigravityPluginCore(sidecar: StubAntigravitySidecar()))
                for id in ["codex", "claude-code", "traex"] {
                    await pluginReg.enable(id, host: MockPluginHost(), env: PluginEnv(
                        pluginRoot: root.appendingPathComponent("plugin-\(id)"),
                        stateDir: root.appendingPathComponent("state-\(id)"),
                        appVersion: "test",
                        settings: Data("{}".utf8),
                        marketplaceSource: root
                    ))
                }
                coordinator.pluginRegistry = pluginReg
                defer {
                    Task {
                        for id in ["codex", "claude-code", "antigravity", "traex"] {
                            await pluginReg.disable(id)
                        }
                    }
                }

                // 1. Decision 1: Host advertises `defaultsToOfficialProvider` strictly for built-in Official plugins.
                let agents = coordinator.localAgentLaunchAgents()
                #expect(agents.first { $0.id == "codex" }?.defaultsToOfficialProvider == true)
                #expect(agents.first { $0.id == "claude-code" }?.defaultsToOfficialProvider == true)
                #expect(agents.first { $0.id == "antigravity" }?.defaultsToOfficialProvider == true)
                #expect(agents.first { $0.id == "traex" }?.defaultsToOfficialProvider == false)

                // 2. Decision 3: Non-POSIX shells (fish, nu) fail before launch on Official default with offline `ctrlx agent run` hint.
                let codexCore = try #require(pluginReg.core("codex"))
                let codexPrep = try await RoomLaunchPreparation.prepare(
                    path: root.path,
                    pluginID: "codex",
                    requireAgentLaunch: true,
                    core: codexCore,
                    providerID: nil
                )
                for shell in ["/opt/homebrew/bin/fish", "/opt/homebrew/bin/nu"] {
                    do {
                        _ = try codexPrep.agentLaunch(shell: shell, tmuxExecutable: "/opt/homebrew/bin/tmux")
                        Issue.record("Expected unsupportedShell error for \(shell)")
                    } catch let error as RoomLaunchPreparation.LaunchError {
                        let message = error.localizedDescription
                        #expect(message.contains(shell))
                        #expect(message.contains("ctrlx agent run"))
                    }
                }

                // 3. Model catalog consistency: unconfigured pre-launch resolution maps Codex/Claude/Antigravity to
                //    built-in Official ("openai"/"anthropic"/"google"), honors `--here` bindings, leaves Traex at nil,
                //    and fails closed on deleted custom default or corrupt accounts.json.
                #expect(try coordinator.resolvedPrelaunchModelProviderID(pluginID: "codex", requestedProviderID: nil) == "openai")
                #expect(try coordinator.resolvedPrelaunchModelProviderID(pluginID: "claude-code", requestedProviderID: nil) == "anthropic")
                #expect(try coordinator.resolvedPrelaunchModelProviderID(pluginID: "antigravity", requestedProviderID: nil) == "google")
                #expect(try coordinator.resolvedPrelaunchModelProviderID(pluginID: "traex", requestedProviderID: nil) == nil)
                #expect(try coordinator.resolvedPrelaunchModelProviderID(
                    pluginID: "codex",
                    requestedProviderID: nil,
                    workingDirectory: boundDir.path
                ) == c1.providerID)

                // Verify workflowLaunchCatalog & validateOrbieLaunchModel actually query Codex Official (`-c model_provider="openai"`).
                let catalog = try await coordinator.workflowLaunchCatalog(pluginID: "codex", providerID: nil, refresh: true)
                #expect(catalog.models?.map(\.id) == ["gpt-5.4"])
                let lastArgs = try #require(seenCodexDiscoveryArgs.value.last)
                #expect(lastArgs.contains(#"model_provider="openai""#))
                let validated = try await coordinator.validateOrbieLaunchModel(
                    pluginID: "codex",
                    providerID: nil,
                    workingDirectory: boundDir.path,
                    selection: .init(model: "gpt-5.4", effort: "high")
                )
                #expect(validated == .init(model: "gpt-5.4", effort: "high"))
                #expect(seenCodexDiscoveryEnv.value.last?["CODEX_HOME"] == c1.path)

                // Fail-closed: Deleted custom defaultProviderID fails validation instead of silently querying Official.
                #expect(await coordinator.setPluginSettings(
                    id: "codex",
                    try JSONEncoder().encode(CodexSettings(defaultProviderID: "removed-custom"))
                ) == nil)
                await #expect(throws: Error.self) {
                    _ = try await coordinator.validateOrbieLaunchModel(
                        pluginID: "codex",
                        providerID: nil,
                        selection: .init(model: "gpt-5.4", effort: "high")
                    )
                }

                // Fail-closed: Corrupt accounts.json fails pre-launch model resolution.
                #expect(await coordinator.setPluginSettings(id: "codex", Data("{}".utf8)) == nil)
                try Data("{ bad json".utf8).write(to: registry.accountsFileURL, options: .atomic)
                #expect(throws: Error.self) {
                    _ = try coordinator.resolvedPrelaunchModelProviderID(
                        pluginID: "codex",
                        requestedProviderID: nil,
                        workingDirectory: boundDir.path
                    )
                }
            }
        }

        @Test("R01 / R03 / R04: Host fails closed on 0-byte/corrupt settings, workflow launch catalog honors bound workingDirectory, and Traex warms nil-provider cache")
        func r01R03R04HostCorruptSettingsWorkflowBoundCatalogAndTraexCacheWarming() async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-r0134-\(UUID().uuidString.prefix(6))", isDirectory: true)
            let boundDir = root.appendingPathComponent("bound", isDirectory: true)
            try FileManager.default.createDirectory(at: boundDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "BoundWork")
            try registry.registerAccount(c1)
            try registry.bindProject(pluginID: "codex", directory: boundDir.path, identifier: c1.id)

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[RoomDirectoryClient.self].resolve = { $0 }
                $0[LoginShellPath.self] = .testValue
                $0[WorkspaceAgentProcessClient.self].version = { path in
                    (path.contains("codex") || path.contains("traex")) ? "codex-cli 0.165.1" : "1.6.4"
                }
                $0[AgentResumeExecutableClient.self].resolve = { _, configured in "/fixture/\(configured)" }
                $0[AgentCLIClient.self].inspect = { agent, _ in
                    .available(
                        path: "/fixture/\(agent.rawValue)",
                        version: agent == .codex ? "codex-cli 0.165.1" : "1.6.4"
                    )
                }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args == ["--version"] {
                        return ProcessResult(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[ProcessRunner.self].runWithExactEnvironment = { _, arguments, environment, _, _, _ in
                    if arguments.contains("/fixture/codex") {
                        let slug = (environment["CODEX_HOME"] == c1.path) ? "bound-c1-model" : "official-model"
                        return ProcessResult(
                            exitCode: 0,
                            stdout: Data(#"{"models":[{"slug":"\#(slug)","display_name":"\#(slug)","visibility":"list","supported_reasoning_levels":[{"effort":"high"}]}]}"#.utf8),
                            stderr: Data()
                        )
                    }
                    if arguments.contains("/fixture/traex") {
                        return ProcessResult(
                            exitCode: 0,
                            stdout: Data(#"{"models":[{"slug":"traex-model-1","display_name":"Traex Model","visibility":"list","supported_reasoning_levels":[{"effort":"high"}]}]}"#.utf8),
                            stderr: Data()
                        )
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state"))
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths
                let pluginReg = PluginRegistry()
                pluginReg.installCoreForTesting("antigravity", core: AntigravityPluginCore(sidecar: StubAntigravitySidecar()))
                for id in ["codex", "claude-code", "traex"] {
                    await pluginReg.enable(id, host: MockPluginHost(), env: PluginEnv(
                        pluginRoot: root.appendingPathComponent("plugin-\(id)"),
                        stateDir: root.appendingPathComponent("state-\(id)"),
                        appVersion: "test",
                        settings: Data(),
                        marketplaceSource: root
                    ))
                }
                coordinator.pluginRegistry = pluginReg
                defer {
                    Task {
                        for id in ["codex", "claude-code", "antigravity", "traex"] {
                            await pluginReg.disable(id)
                        }
                    }
                }

                // --- R03: workflowLaunchCatalog honors bound workingDirectory ---
                let boundCatalog = try await coordinator.workflowLaunchCatalog(
                    pluginID: "codex",
                    providerID: nil,
                    workingDirectory: boundDir.path,
                    refresh: true
                )
                #expect(boundCatalog.models?.map(\.id) == ["bound-c1-model"])

                let unboundCatalog = try await coordinator.workflowLaunchCatalog(
                    pluginID: "codex",
                    providerID: nil,
                    workingDirectory: nil,
                    refresh: true
                )
                #expect(unboundCatalog.models?.map(\.id) == ["official-model"])

                // Explicit providerID still overrides project binding.
                let explicitCatalog = try await coordinator.workflowLaunchCatalog(
                    pluginID: "codex",
                    providerID: "openai",
                    workingDirectory: boundDir.path,
                    refresh: true
                )
                #expect(explicitCatalog.models?.map(\.id) == ["official-model"])

                // Operator CLI `workflow.launch_catalog` forwards `working_directory` and validates non-empty string.
                let hostID = UUID()
                let operatorPeer = try #require(PluginIngressPeer.capture(peerPID: 991, userID: 501) { pid in
                    pid == 991 ? .init(processID: 991, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0) : nil
                })
                let authorizer = CLICallerAuthorizer(
                    isOperatorCLIEnabled: { true },
                    managedAgents: { ManagedAgentProcessSnapshot(agents: []) },
                    confirmOperator: { _, _, _ in .approved }
                )
                var capturedCommandDir: String?
                let rpcResp = await WorkflowOperatorCLIService.handle(
                    JSONRPCRequest(id: "r03-cat", method: "workflow.launch_catalog", params: [
                        "plugin_id": .string("codex"),
                        "working_directory": .string(boundDir.path),
                        "refresh": .bool(true),
                    ]),
                    peer: operatorPeer,
                    authorizer: authorizer,
                    hostLabel: nil,
                    resolveHostID: { hostID },
                    perform: { command, _ in
                        if case let .launchCatalog(pluginID, providerID, refresh, workingDirectory) = command.operation {
                            capturedCommandDir = workingDirectory
                            var resp = AgentWorkflowResponse(hostID: hostID)
                            resp.launchCatalog = try await coordinator.workflowLaunchCatalog(
                                pluginID: pluginID,
                                providerID: providerID,
                                workingDirectory: workingDirectory,
                                refresh: refresh
                            )
                            return resp
                        }
                        throw AgentWorkflowError("Unexpected operation")
                    }
                )
                #expect(rpcResp.error == nil)
                #expect(capturedCommandDir == boundDir.path)
                let decodedRPC = try rpcResp.result?["launchCatalog"]?.decode(AgentWorkflowLaunchCatalog.self)
                #expect(decodedRPC?.models?.map(\.id) == ["bound-c1-model"])

                let badDirType = await WorkflowOperatorCLIService.handle(
                    JSONRPCRequest(id: "r03-bad", method: "workflow.launch_catalog", params: [
                        "plugin_id": .string("codex"),
                        "working_directory": .int(42),
                    ]),
                    peer: operatorPeer,
                    authorizer: authorizer,
                    hostLabel: nil,
                    resolveHostID: { hostID },
                    perform: { _, _ in throw AgentWorkflowError("Should not run") }
                )
                #expect(badDirType.error != nil)

                let emptyDirResp = await WorkflowOperatorCLIService.handle(
                    JSONRPCRequest(id: "r03-empty", method: "workflow.launch_catalog", params: [
                        "plugin_id": .string("codex"),
                        "working_directory": .string("   "),
                    ]),
                    peer: operatorPeer,
                    authorizer: authorizer,
                    hostLabel: nil,
                    resolveHostID: { hostID },
                    perform: { _, _ in throw AgentWorkflowError("Should not run") }
                )
                #expect(emptyDirResp.error != nil)

                // --- R04: Traex unconfigured nil provider warms orbieEnginesPayload(includeModels: false) ---
                #expect(try coordinator.resolvedPrelaunchModelProviderID(pluginID: "traex", requestedProviderID: nil) == nil)
                let now = Date()
                let traexWarmModels = [AgentModelOption(id: "traex-model-1", name: "Traex Model", efforts: ["high"], defaultEffort: "high")]
                coordinator.orbieModelCatalogCache["traex|"] = OrbieModelCatalogCacheEntry(
                    settingsRevision: coordinator.pluginSettingsRevision,
                    fetchedAt: now,
                    models: traexWarmModels
                )
                let traexPayload = await coordinator.orbieEnginesPayload(
                    .init(includeModels: false, pluginID: "traex", providerID: nil, refresh: false),
                    at: now
                )
                let traexEntry = try #require(traexPayload.arrayValue?.first?.objectValue)
                #expect(traexEntry["id"] == .string("traex"))
                let returnedTraexIDs = traexEntry["models"]?.arrayValue?.compactMap { $0.objectValue?["id"]?.stringValue }
                #expect(returnedTraexIDs == ["traex-model-1"])

                // --- R01: Host distinguishes absent settings (ENOENT) from existing 0-byte or corrupt settings.json ---
                for (pluginID, expectedOfficial) in [
                    ("codex", "openai"),
                    ("claude-code", "anthropic"),
                    ("antigravity", "google"),
                ] {
                    let settingsURL = paths.pluginSettingsPath(pluginID)
                    try? FileManager.default.removeItem(at: settingsURL)

                    // Absent file -> empty Data() runtime payload & Official default.
                    #expect(coordinator.pluginSettingsPayloadForRuntime(id: pluginID, paths: paths).isEmpty)
                    #expect(try coordinator.resolvedPrelaunchModelProviderID(pluginID: pluginID, requestedProviderID: nil) == expectedOfficial)

                    // Existing 0-byte file -> non-empty sentinel payload & strict resolution throws!
                    try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data().write(to: settingsURL)
                    #expect(!coordinator.pluginSettingsPayloadForRuntime(id: pluginID, paths: paths).isEmpty)
                    #expect(throws: Error.self) {
                        _ = try coordinator.resolvedPrelaunchModelProviderID(pluginID: pluginID, requestedProviderID: nil)
                    }

                    // Malformed schema `{"default_provider_id":"team","providers":{}}` -> throws!
                    try Data(#"{"default_provider_id":"team","providers":{}}"#.utf8).write(to: settingsURL)
                    #expect(throws: Error.self) {
                        _ = try coordinator.resolvedPrelaunchModelProviderID(pluginID: pluginID, requestedProviderID: nil)
                    }
                }

                // Corrupt codex settings must also prevent leaking stale warm cache in orbieEnginesPayload(includeModels: false).
                coordinator.orbieModelCatalogCache["codex|openai"] = OrbieModelCatalogCacheEntry(
                    settingsRevision: coordinator.pluginSettingsRevision,
                    fetchedAt: now,
                    models: [.init(id: "stale-official", name: "Stale", efforts: [], defaultEffort: nil)]
                )
                let corruptCodexPayload = await coordinator.orbieEnginesPayload(
                    .init(includeModels: false, pluginID: "codex", providerID: nil, refresh: false),
                    at: now
                )
                let corruptCodexEntry = try #require(corruptCodexPayload.arrayValue?.first?.objectValue)
                #expect(corruptCodexEntry["models"] == nil)

                // AntigravityPluginCore.initialize also fails closed on the 0-byte runtime sentinel.
                let agyCore = AntigravityPluginCore(sidecar: StubAntigravitySidecar())
                await #expect(throws: AgentProviderError.self) {
                    try await agyCore.initialize(
                        PluginEnv(
                            pluginRoot: root,
                            stateDir: root,
                            appVersion: "test",
                            settings: Data(" ".utf8),
                            marketplaceSource: root
                        ),
                        host: MockPluginHost()
                    )
                }
            }
        }

        @Test("R01 (Round 2): External settings.json corruption during runtime reload blocks launch across Codex, Claude, and Antigravity while GUI save rollback keeps active settings working")
        func r01Round2HostExternalVaultMutationCorruptionBlocksLaunchAcrossAllManagedPlugins() async throws {
            let root = URL(fileURLWithPath: "/tmp/cx-r01-r2-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
                $0[AccountRegistryClient.self] = .backed(by: registry)
                $0[AgentResumeExecutableClient.self].resolve = { _, configured in "/fixture/\(configured)" }
                $0[CodexProviderConfigurationClient.self].synchronize = { _, _, profiles in
                    if profiles.contains(where: { $0.baseURL.hasPrefix("ftp://") }) {
                        throw AgentProviderError("Invalid Codex provider base_url scheme.")
                    }
                }
                $0[ProcessRunner.self].run = { _, args, _, _ in
                    if args == ["--version"] {
                        return ProcessResult(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[ProcessRunner.self].runWithExactEnvironment = { _, args, _, _, _, _ in
                    if args == ["--version"] {
                        return ProcessResult(exitCode: 0, stdout: Data("1.6.4\n".utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
            } operation: {
                let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state"))
                let coordinator = AppCoordinator()
                coordinator.ctrlxPaths = paths
                let pluginReg = PluginRegistry()
                pluginReg.installCoreForTesting("antigravity", core: AntigravityPluginCore(sidecar: ControlledAntigravitySidecar { raw in
                    if let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                       obj["native_mode"] as? String == "unsupported" {
                        return .error(field: "native_mode", message: "Unsupported native_mode")
                    }
                    return .applied
                }))
                for id in ["codex", "claude-code", "antigravity"] {
                    await pluginReg.enable(id, host: MockPluginHost(), env: PluginEnv(
                        pluginRoot: root.appendingPathComponent("plugin-\(id)"),
                        stateDir: root.appendingPathComponent("state-\(id)"),
                        appVersion: "test",
                        settings: Data(),
                        marketplaceSource: root
                    ))
                }
                coordinator.pluginRegistry = pluginReg
                defer {
                    Task {
                        for id in ["codex", "claude-code", "antigravity"] {
                            await pluginReg.disable(id)
                        }
                    }
                }

                let codexCore = try #require(pluginReg.core("codex") as? CodexPluginCore)
                let claudeCore = try #require(pluginReg.core("claude-code") as? ClaudeCodePluginCore)
                let agyCore = try #require(pluginReg.core("antigravity") as? AntigravityPluginCore)

                // 1. Clean baseline: all three launch Official default.
                #expect(try await codexCore.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "openai")
                #expect(try await claudeCore.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "anthropic")
                #expect(try await agyCore.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "google")

                // 2. Preserved path: GUI `setPluginSettings` rejects invalid payload (decode, provider-sync, and sidecar errors),
                //    rolls back disk, and does NOT block launch.
                let badCodexSyncPayload = try JSONEncoder().encode(CodexSettings(
                    commandPath: "codex",
                    exportTelemetry: false,
                    providers: [.init(id: "bad-sync", name: "Bad Sync", baseURL: "ftp://bad.example", model: "gpt-5.4", environmentKey: "OPENAI_API_KEY")],
                    defaultProviderID: "bad-sync"
                ))
                let badAgySidecarPayload = Data(#"{"native_mode":"unsupported"}"#.utf8)
                #expect(await coordinator.setPluginSettings(id: "codex", Data(#"{"default_provider_id":"team","providers":{}}"#.utf8)) != nil)
                #expect(await coordinator.setPluginSettings(id: "codex", badCodexSyncPayload) != nil)
                #expect(await coordinator.setPluginSettings(id: "antigravity", badAgySidecarPayload) != nil)
                #expect(try await codexCore.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "openai")
                #expect(try await agyCore.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "google")

                // 3. External corruption on disk + reload -> all three plugins immediately fail closed!
                for (id, badPayload) in [
                    ("codex", Data(#"{"default_provider_id":"team","providers":{}}"#.utf8)),
                    ("claude-code", Data()),
                    ("antigravity", Data(#"{"default_provider_id":"team","providers":{}}"#.utf8)),
                ] {
                    let url = paths.pluginSettingsPath(id)
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try badPayload.write(to: url, options: .atomic)
                }
                await coordinator.handleExternalVaultDirectoryMutation()

                await #expect(throws: AgentProviderError.self) {
                    _ = try await codexCore.commandForLaunch(projectPath: root.path, providerID: nil)
                }
                await #expect(throws: AgentProviderError.self) {
                    _ = try await claudeCore.commandForLaunch(projectPath: root.path, providerID: nil)
                }
                await #expect(throws: AgentProviderError.self) {
                    _ = try await agyCore.commandForLaunch(projectPath: root.path, providerID: nil)
                }

                // 4. Repair disk files + external reload -> all three recover cleanly!
                for id in ["codex", "claude-code", "antigravity"] {
                    let url = paths.pluginSettingsPath(id)
                    try Data("{}".utf8).write(to: url, options: .atomic)
                }
                await coordinator.handleExternalVaultDirectoryMutation()

                #expect(try await codexCore.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "openai")
                #expect(try await claudeCore.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "anthropic")
                #expect(try await agyCore.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "google")

                // 5. R01 (Round 3): External reload passing decode but failing apply (Codex provider sync & Antigravity sidecar)
                //    MUST also fail closed until valid settings are reloaded.
                try badCodexSyncPayload.write(to: paths.pluginSettingsPath("codex"), options: .atomic)
                try badAgySidecarPayload.write(to: paths.pluginSettingsPath("antigravity"), options: .atomic)
                await coordinator.handleExternalVaultDirectoryMutation()

                await #expect(throws: AgentProviderError.self) {
                    _ = try await codexCore.commandForLaunch(projectPath: root.path, providerID: nil)
                }
                await #expect(throws: AgentProviderError.self) {
                    _ = try await agyCore.commandForLaunch(projectPath: root.path, providerID: nil)
                }

                try Data("{}".utf8).write(to: paths.pluginSettingsPath("codex"), options: .atomic)
                try Data("{}".utf8).write(to: paths.pluginSettingsPath("antigravity"), options: .atomic)
                await coordinator.handleExternalVaultDirectoryMutation()

                #expect(try await codexCore.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "openai")
                #expect(try await agyCore.commandForLaunch(projectPath: root.path, providerID: nil)?.env[AgentProviderEnvironment.markerKey] == "google")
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
