#if os(macOS)
    import CtrlxVaultProtocol
    import Darwin
    import Foundation
    import LocalAuthentication
    import Network
    import Security
    import Testing
    @testable import CtrlxVaultCore

    struct CtrlxVaultCoreTests {
        private func makeTempDir(_ prefix: String) throws -> URL {
            let dir = URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        // MARK: - Unified Subscription Provider ID

        @Test
        func unifiedSubscriptionProviderIDCodecAndReservations() {
            #expect(ManagedSubscriptionProviderID.make(plugin: .codex, shortID: "c1") == "openai:c1")
            #expect(ManagedSubscriptionProviderID.make(plugin: .claudeCode, shortID: "k2") == "anthropic:k2")

            #expect(ManagedSubscriptionProviderID.parse(nil, pluginID: "codex") == .defaultAccount)
            #expect(ManagedSubscriptionProviderID.parse("openai", pluginID: "codex") == .defaultAccount)
            #expect(ManagedSubscriptionProviderID.parse("openai:c1", pluginID: "codex") == .managed(shortID: "c1"))
            #expect(ManagedSubscriptionProviderID.parse("openai:k1", pluginID: "codex") == nil)
            #expect(ManagedSubscriptionProviderID.parse("openrouter", pluginID: "codex") == nil)

            #expect(ManagedSubscriptionProviderID.isOfficialSubscription(nil, pluginID: "codex"))
            #expect(ManagedSubscriptionProviderID.isOfficialSubscription("openai", pluginID: "codex"))
            #expect(ManagedSubscriptionProviderID.isOfficialSubscription("openai:c3", pluginID: "codex"))
            #expect(!ManagedSubscriptionProviderID.isOfficialSubscription("openrouter", pluginID: "codex"))

            #expect(ManagedSubscriptionProviderID.isOfficialSubscription(nil, pluginID: "claude-code"))
            #expect(ManagedSubscriptionProviderID.isOfficialSubscription("anthropic", pluginID: "claude-code"))
            #expect(ManagedSubscriptionProviderID.isOfficialSubscription("anthropic:k1", pluginID: "claude-code"))
            #expect(!ManagedSubscriptionProviderID.isOfficialSubscription("deepseek", pluginID: "claude-code"))

            #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("openai"))
            #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("anthropic"))
            #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("openai:c1"))
            #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("account:c1"))
            #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("custom:foo"))
            #expect(!ManagedSubscriptionProviderID.isReservedCustomProviderID("openrouter"))
        }

        // MARK: - URL, SUN_LEN & Path Traversal Guards

        @Test
        func urlValidationAndNormalization() throws {
            #expect(try VaultLaunchSpec.normalizedBaseURLString("HTTPS://OpenRouter.AI:443/api/v1/") == "https://openrouter.ai/api/v1")
            #expect(try VaultLaunchSpec.normalizedBaseURLString("https://api.example.com/") == "https://api.example.com")
            #expect(VaultLaunchSpec.isLoopbackBaseURL("http://127.0.0.1:11434/v1"))
            #expect(VaultLaunchSpec.isLoopbackBaseURL("http://localhost:11434"))
            #expect(!VaultLaunchSpec.isLoopbackBaseURL("https://openrouter.ai/api/v1"))

            #expect(throws: VaultError.self) {
                try VaultLaunchSpec.normalizedBaseURLString("http://openrouter.ai/api/v1")
            }
            #expect(throws: VaultError.self) {
                try VaultLaunchSpec.normalizedBaseURLString("https://user:pass@openrouter.ai/api/v1")
            }
            #expect(throws: VaultError.self) {
                try VaultLaunchSpec.normalizedBaseURLString("https://openrouter.ai/api/v1?foo=bar")
            }
        }

        @Test
        func sunLenValidationEnforcesMacOSSocketLimit() throws {
            try VaultLaunchSpec.validateCodexSocketPathLimit("/Users/demo/.ctrlx/a/c1")
            let tooLong = "/Users/demo/" + String(repeating: "a", count: 55)
            #expect(throws: VaultError.self) {
                try VaultLaunchSpec.validateCodexSocketPathLimit(tooLong)
            }
        }

        @Test
        func pathTraversalBlockedAndBasePrefixPreserved() throws {
            #expect(try VaultLaunchSpec.resolveUpstreamRequestTarget(basePath: "/api/v1", requestTarget: "/responses") == "/api/v1/responses")
            #expect(try VaultLaunchSpec.resolveUpstreamRequestTarget(basePath: "/api/v1", requestTarget: "/api/v1/responses?stream=true") == "/api/v1/responses?stream=true")
            #expect(try VaultLaunchSpec.resolveUpstreamRequestTarget(basePath: "", requestTarget: "/v1/messages") == "/v1/messages")

            for bad in [
                "/../other/secret",
                "/%2e%2e/other/secret",
                "/api/%2e%2e/secret",
                "/foo%2fbar",
                "/foo\\bar",
                "//evil.example/v1",
                "http://evil.example/v1",
                "/v1\r\nInjected: 1",
            ] {
                #expect(throws: VaultError.self, "Expected path traversal rejection for \(bad)") {
                    try VaultLaunchSpec.resolveUpstreamRequestTarget(basePath: "/api/v1", requestTarget: bad)
                }
            }
        }

        // MARK: - AccountRegistry

        @Test
        func accountRegistryLifecyclePrecedenceAndDuplicateDetection() throws {
            let root = URL(fileURLWithPath: "/tmp/cxv-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let shortCtrlx = root.appendingPathComponent(".cx", isDirectory: true)
            let registry = AccountRegistry(ctrlxRootDirectory: shortCtrlx, homeDirectory: root)

            var c1 = try registry.allocateAccount(pluginID: "codex", alias: "Work Pro")
            #expect(c1.id == "c1")
            #expect(FileManager.default.fileExists(atPath: c1.path))
            c1.accountHint = "work@example.test"
            c1.accountIdentityKey = "openai:ws1:user1"
            try registry.registerAccount(c1, defaultIdentityKey: "openai:ws0:user0")

            // Duplicate official account identity against existing managed account must fail.
            var dup = try registry.allocateAccount(pluginID: "codex", alias: "Work Clone")
            #expect(dup.id == "c2")
            dup.accountIdentityKey = "openai:ws1:user1"
            #expect(throws: VaultError.duplicateAccount(existingAlias: "Work Pro", existingPath: c1.path)) {
                try registry.registerAccount(dup, defaultIdentityKey: "openai:ws0:user0")
            }

            // Duplicate against default directory must fail too.
            dup.accountIdentityKey = "openai:ws0:user0"
            #expect(throws: VaultError.duplicateAccount(existingAlias: "Default", existingPath: root.appendingPathComponent(".codex").path)) {
                try registry.registerAccount(dup, defaultIdentityKey: "openai:ws0:user0")
            }

            // Distinct identity registers cleanly.
            dup.accountIdentityKey = "openai:ws2:user2"
            try registry.registerAccount(dup, defaultIdentityKey: "openai:ws0:user0")

            // Rename updates alias only, NEVER moves directory path.
            let renamed = try registry.renameAccount(pluginID: "codex", identifier: "c2", newAlias: "Personal")
            #expect(renamed.path == dup.path)
            #expect(renamed.alias == "Personal")
            #expect(registry.aliasByPath(for: "codex")[URL(fileURLWithPath: dup.path).standardizedFileURL.path] == "Personal")

            // Resolution precedence: explicit > longest-prefix project binding > default > ~/.codex
            try registry.setDefaultAccount(pluginID: "codex", identifier: "Work Pro")
            try registry.bindProject(pluginID: "codex", directory: "/tmp/proj", identifier: "Personal")
            try registry.bindProject(pluginID: "codex", directory: "/tmp/proj/sub", identifier: "default")

            #expect(try registry.resolveLaunchTarget(pluginID: "codex", workingDirectory: "/other").accountID == "c1")
            #expect(try registry.resolveLaunchTarget(pluginID: "codex", workingDirectory: "/tmp/proj/a").accountID == "c2")
            #expect(try registry.resolveLaunchTarget(pluginID: "codex", workingDirectory: "/tmp/proj/sub/deep").usesDefaultDirectory == true)
            #expect(try registry.resolveLaunchTarget(pluginID: "codex", explicitSelector: "openai:c1", workingDirectory: "/tmp/proj/sub/deep").accountID == "c1")

            // Remove without purge preserves directory; remove with purge removes directory.
            _ = try registry.removeAccount(pluginID: "codex", identifier: "Work Pro", purgeDirectory: false)
            #expect(FileManager.default.fileExists(atPath: c1.path))
            _ = try registry.removeAccount(pluginID: "codex", identifier: "Personal", purgeDirectory: true)
            #expect(!FileManager.default.fileExists(atPath: dup.path))
        }

        // MARK: - R01: Conflicting Alias Cannot Misdelete or Misrename

        @Test
        func conflictingAliasNeverMisdeletesOrMisrenamesConfirmedAccount() throws {
            let root = URL(fileURLWithPath: "/tmp/cxr01-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "c2")
            try registry.registerAccount(c1)
            let c2 = try registry.allocateAccount(pluginID: "codex", alias: "Work")
            try registry.registerAccount(c2)

            // ID/providerID precedence beats conflicting alias "c2" on c1.
            #expect(registry.account(pluginID: "codex", matching: "c2")?.id == "c2")
            #expect(registry.account(pluginID: "codex", matching: "Work")?.id == "c2")

            // Mismatched expectedPath refuses deletion.
            #expect(throws: VaultError.self) {
                try registry.removeAccount(pluginID: "codex", id: c2.id, expectedPath: c1.path, purgeDirectory: true)
            }
            #expect(FileManager.default.fileExists(atPath: c1.path))
            #expect(FileManager.default.fileExists(atPath: c2.path))

            // Confirmed strict-ID removal with purge deletes ONLY c2 and c2.path, leaving c1 intact.
            let removed = try registry.removeAccount(pluginID: "codex", id: c2.id, expectedPath: c2.path, purgeDirectory: true)
            #expect(removed.id == "c2")
            #expect(!FileManager.default.fileExists(atPath: c2.path))
            #expect(FileManager.default.fileExists(atPath: c1.path))
            #expect(registry.accounts(for: "codex").map(\.id) == ["c1"])

            // Strict-ID rename renames c1 without touching its directory.
            let renamed = try registry.renameAccount(pluginID: "codex", id: c1.id, newAlias: "Primary")
            #expect(renamed.id == "c1")
            #expect(renamed.alias == "Primary")
            #expect(renamed.path == c1.path)
        }

        // MARK: - R02: Locked Refresh Merge Never Clobbers Concurrent Mutations

        @Test
        func mergeVerifiedIdentitiesPreservesConcurrentDefaultRenameAddAndRemove() throws {
            let root = URL(fileURLWithPath: "/tmp/cxr02-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "First")
            try registry.registerAccount(c1)
            let c2 = try registry.allocateAccount(pluginID: "codex", alias: "Temporary")
            try registry.registerAccount(c2)

            // Simulate concurrent mutations happening while `account ls --refresh` was probing c1 & c2.
            let c3 = try registry.allocateAccount(pluginID: "codex", alias: "Work")
            try registry.registerAccount(c3)
            try registry.setDefaultAccount(pluginID: "codex", identifier: "Work")
            _ = try registry.renameAccount(pluginID: "codex", id: c1.id, newAlias: "FirstRenamed")
            _ = try registry.removeAccount(pluginID: "codex", id: c2.id, purgeDirectory: false)

            // Merge probe updates captured before the concurrent mutations.
            let verifiedAt = Date(timeIntervalSince1970: 1_792_500_000)
            let merged = try registry.mergeVerifiedIdentities(pluginID: "codex", updates: [
                .init(id: c1.id, path: c1.path, hint: "first@example.test", identityKey: "openai:w1:u1", verifiedAt: verifiedAt),
                .init(id: c2.id, path: c2.path, hint: "deleted@example.test", identityKey: "openai:w2:u2", verifiedAt: verifiedAt),
            ])

            #expect(merged.defaultAccountID["codex"] == c3.id)
            let remaining = merged.accounts["codex"] ?? []
            #expect(remaining.map(\.id) == [c1.id, c3.id])
            #expect(remaining.first(where: { $0.id == c1.id })?.alias == "FirstRenamed")
            #expect(remaining.first(where: { $0.id == c1.id })?.accountHint == "first@example.test")
            #expect(remaining.first(where: { $0.id == c1.id })?.lastVerifiedAt == verifiedAt)
        }

        // MARK: - R03: Keychain Store Uses In-Place Update and Preserves Old Secret on Failure

        @Test
        func liveKeychainStoreUsesInPlaceUpdateAndPreservesExistingOnFailure() throws {
            let stored = LockedBox<[String: Data]>([:])
            let metaStored = LockedBox<[String: Data]>([:])
            let addCalls = LockedBox<Int>(0)
            let updateCalls = LockedBox<Int>(0)
            let failNextUpdate = LockedBox<OSStatus?>(nil)

            let ops = LiveVaultKeychain.KeychainOperations(
                update: { query, attrs in
                    let q = query as NSDictionary
                    let a = attrs as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let acct = q[kSecAttrAccount as String] as? String,
                          let data = a[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaStored.withValue { dict in
                            guard dict[acct] != nil else { return errSecItemNotFound }
                            dict[acct] = data
                            return errSecSuccess
                        }
                    }
                    updateCalls.withValue { $0 += 1 }
                    if let forced = failNextUpdate.value {
                        return forced
                    }
                    return stored.withValue { dict in
                        guard dict[acct] != nil else { return errSecItemNotFound }
                        dict[acct] = data
                        return errSecSuccess
                    }
                },
                add: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let acct = q[kSecAttrAccount as String] as? String,
                          let data = q[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaStored.withValue { dict in
                            guard dict[acct] == nil else { return errSecDuplicateItem }
                            dict[acct] = data
                            return errSecSuccess
                        }
                    }
                    addCalls.withValue { $0 += 1 }
                    return stored.withValue { dict in
                        guard dict[acct] == nil else { return errSecDuplicateItem }
                        dict[acct] = data
                        return errSecSuccess
                    }
                }
            )

            let context = LAContext()
            let initial = VaultProviderSecretRecord(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                secret: "sk-old-secret"
            )
            try LiveVaultKeychain.storeAuthenticated(initial, accessGroup: "TEAM.com.gravtice.ctrlx.vault", context: context, operations: ops)
            #expect(updateCalls.value == 1)
            #expect(addCalls.value == 1)

            // Failed rotation (e.g. user cancelled or Keychain IO error) MUST preserve old secret intact.
            let rotated = VaultProviderSecretRecord(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                secret: "sk-new-secret"
            )
            failNextUpdate.withValue { $0 = errSecUserCanceled }
            #expect(throws: VaultError.userCancelled) {
                try LiveVaultKeychain.storeAuthenticated(rotated, accessGroup: "TEAM.com.gravtice.ctrlx.vault", context: context, operations: ops)
            }
            let acctKey = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "openrouter")
            let persistedAfterCancel = try #require(stored.value[acctKey])
            let decodedAfterCancel = try JSONDecoder().decode(VaultProviderSecretRecord.self, from: persistedAfterCancel)
            #expect(decodedAfterCancel.secret == "sk-old-secret")
            #expect(addCalls.value == 1)

            // Successful in-place update replaces secret without calling SecItemAdd.
            failNextUpdate.withValue { $0 = nil }
            try LiveVaultKeychain.storeAuthenticated(rotated, accessGroup: "TEAM.com.gravtice.ctrlx.vault", context: context, operations: ops)
            let persistedAfterRotate = try #require(stored.value[acctKey])
            let decodedAfterRotate = try JSONDecoder().decode(VaultProviderSecretRecord.self, from: persistedAfterRotate)
            #expect(decodedAfterRotate.secret == "sk-new-secret")
            #expect(addCalls.value == 1)
        }

        // MARK: - R04 & R25: Foreground PTY Execution & Async-Signal-Safe Signal Forwarding

        @Test
        func foregroundProcessLauncherReadsInteractivePTYWithoutSIGTTINAndHandlesSignalBurst() async throws {
            // Spawn a real isolated PTY via Python `pty.openpty()` running a Swift-like
            // posix_spawn foreground read check, plus direct ForegroundProcessLauncher test
            // for signal bursts and exit-code propagation.
            let script = #"""
            import os, pty, select, signal, subprocess, sys, time
            master, slave = pty.openpty()
            def preexec():
                os.setsid()
                import fcntl, termios
                fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
            child_code = (
                "import os, sys; "
                "assert os.isatty(0), 'not tty'; "
                "assert os.tcgetpgrp(0) == os.getpgrp(), f'pgrp mismatch {os.tcgetpgrp(0)} != {os.getpgrp()}'; "
                "line = sys.stdin.readline().strip(); "
                "print('READ:' + line, flush=True)"
            )
            proc = subprocess.Popen(
                [sys.executable, "-c", child_code],
                stdin=slave, stdout=slave, stderr=slave,
                preexec_fn=preexec, close_fds=True
            )
            os.close(slave)
            os.write(master, b"hello-pty\n")
            buf = b""
            deadline = time.time() + 5
            while time.time() < deadline:
                r, _, _ = select.select([master], [], [], 0.1)
                if r:
                    try:
                        chunk = os.read(master, 4096)
                        if not chunk:
                            break
                        buf += chunk
                        if b"READ:hello-pty" in buf:
                            break
                    except OSError:
                        break
            rc = proc.wait(timeout=5)
            os.close(master)
            assert rc == 0, f"rc={rc} buf={buf!r}"
            assert b"READ:hello-pty" in buf, f"missing output: {buf!r}"
            """#
            let exitCode = try await ForegroundProcessLauncher.runAndWait(
                command: "/usr/bin/python3",
                arguments: ["-c", script],
                environment: ProcessInfo.processInfo.environment
            )
            #expect(exitCode == 0)

            // Verify SIGWINCH burst during exit never deadlocks DispatchSignalForwarder (R25).
            let launcherTask = Task {
                try await ForegroundProcessLauncher.runAndWait(
                    command: "/bin/sh",
                    arguments: ["-c", "sleep 0.15; exit 0"],
                    environment: ProcessInfo.processInfo.environment
                )
            }
            for _ in 0..<8 {
                _ = kill(getpid(), SIGWINCH)
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(try await launcherTask.value == 0)
        }

        // MARK: - R07: Launch Status Handshake File Protocol

        @Test
        func vaultLaunchHandshakeHandlesReadyErrorAndTimeout() async throws {
            let proxyArgs = VaultLaunchSpec.buildProxyArguments(
                pluginID: "codex",
                providerID: "openrouter",
                expectURL: "https://openrouter.ai/api/v1",
                envKey: "OPENROUTER_API_KEY",
                targetCommand: "codex",
                targetArguments: []
            )
            let info = try #require(VaultLaunchSpec.parseProxyLaunchInfo(command: "/tmp/CtrlXVault", arguments: proxyArgs))
            #expect(info == .init(
                pluginID: "codex",
                providerID: "openrouter",
                expectURL: "https://openrouter.ai/api/v1",
                envKey: "OPENROUTER_API_KEY"
            ))
            let withStatus = VaultLaunchSpec.insertingProxyStatusFile("/tmp/s.json", into: proxyArgs)
            let sep = try #require(withStatus.firstIndex(of: "--"))
            #expect(withStatus[..<sep].contains("--status-file"))
            #expect(withStatus[..<sep].contains("/tmp/s.json"))

            // 1. Ready event succeeds (written off the Swift cooperative pool,
            // mirroring the out-of-process CtrlXVault helper).
            let readyHandle = try VaultLaunchHandshake.prepare()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.03) {
                if let data = try? JSONEncoder().encode(VaultLaunchStatusEvent(state: "ready")) {
                    try? data.write(to: readyHandle.statusFileURL, options: .atomic)
                }
            }
            try await VaultLaunchHandshake.waitForResult(readyHandle, timeout: .seconds(5))

            // 2. Touch ID error event propagates structured VaultError.touchIDRequired.
            let lockedHandle = try VaultLaunchHandshake.prepare()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.03) {
                if let data = try? JSONEncoder().encode(
                    VaultLaunchStatusEvent(state: "error", code: "vault_touch_id_required", message: "Mac is locked.")
                ) {
                    try? data.write(to: lockedHandle.statusFileURL, options: .atomic)
                }
            }
            await #expect(throws: VaultError.touchIDRequired("Mac is locked.")) {
                try await VaultLaunchHandshake.waitForResult(lockedHandle, timeout: .seconds(5))
            }

            // 3. Timeout without event returns VaultError.touchIDRequired.
            let timeoutHandle = try VaultLaunchHandshake.prepare()
            await #expect(throws: VaultError.self) {
                try await VaultLaunchHandshake.waitForResult(timeoutHandle, timeout: .milliseconds(120))
            }
        }

        // MARK: - R24: Chunked Transfer Tracker & Single-Side Upgrade Close

        @Test
        func chunkedTransferTrackerAndChunkedKeepAliveAndUpgradeFinishCleanly() async throws {
            // Pure tracker: payload containing literal "0\r\n\r\n" must not terminate early.
            var tracker = ChunkedTransferTracker()
            let trickyPayload = Data("5\r\n0\r\n\r\n\r\n".utf8)
            let finishedFirst = tracker.feed(trickyPayload)
            #expect(!finishedFirst)
            let finishedSecond = tracker.feed(Data("0\r\nX-Trailer: ok\r\n\r\n".utf8))
            #expect(finishedSecond)

            let mockUpstream = MockHTTPUpstream()
            let upstreamPort = try await mockUpstream.start()
            defer { Task { await mockUpstream.stop() } }

            let proxy = try EphemeralSecretProxy(
                configuration: .init(
                    allowedBaseURL: "http://127.0.0.1:\(upstreamPort)/api/v1",
                    authHeader: .authorizationBearer,
                    allowLoopbackHTTPForTesting: true
                ),
                secret: "sk-chunked-secret"
            )
            let proxyPort = try await proxy.start()
            defer { Task { await proxy.stop() } }
            let placeholder = proxy.placeholderToken

            // Chunked upload where client keeps TCP socket open after `0\r\n\r\n` until response finishes.
            let chunkedResp = try await sendRawHTTP(
                port: proxyPort,
                raw: "POST /responses HTTP/1.1\r\nHost: 127.0.0.1:\(proxyPort)\r\nAuthorization: Bearer \(placeholder)\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
            )
            #expect(chunkedResp.hasPrefix("HTTP/1.1 200 OK"))
            #expect(chunkedResp.contains("data: chunk-1"))

            // WebSocket Upgrade where server echoes 101 and client closes first while server stays open.
            let upgradeResp = try await sendUpgradeAndCloseClient(
                port: proxyPort,
                raw: "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:\(proxyPort)\r\nAuthorization: Bearer \(placeholder)\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n"
            )
            #expect(upgradeResp.hasPrefix("HTTP/1.1 101"))
        }

        // MARK: - Supervisor Origin Binding & Nested native_chat.py Substitution

        @Test
        func supervisorVerifiesOriginBindingAndPreservesNestedNativeChatLayout() throws {
            let record = VaultProviderSecretRecord(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                secret: "sk-real-secret"
            )
            try VaultProcessSupervisor.verifyOriginBinding(expectURL: "https://OPENROUTER.AI:443/api/v1/", record: record)
            #expect(throws: VaultError.urlMismatch(expected: "https://evil.example/api/v1", bound: "https://openrouter.ai/api/v1")) {
                try VaultProcessSupervisor.verifyOriginBinding(expectURL: "https://evil.example/api/v1", record: record)
            }

            let request = VaultProcessSupervisor.ProxyLaunchRequest(
                pluginID: "codex",
                providerID: "openrouter",
                expectURL: "https://openrouter.ai/api/v1",
                envKey: "OPENROUTER_API_KEY",
                unsetKeys: ["OPENAI_API_KEY", "CODEX_API_KEY"],
                targetCommand: "/usr/bin/python3",
                targetArguments: [
                    "-I", "/tmp/native_chat.py", "launch", "/opt/homebrew/bin/codex",
                    "-c", #"model_providers.openrouter.base_url="__CTRLX_VAULT_BASE_URL__""#,
                    "--no-daemon",
                ]
            )
            let prepared = VaultProcessSupervisor.prepareChildInvocation(
                request: request,
                localBaseURL: "http://127.0.0.1:54321",
                placeholderToken: "ctrlx-tok-fake",
                inheritedEnvironment: [
                    "OPENAI_API_KEY": "leaked-host-key",
                    "CTRLX_AGENT_PROVIDER_ID": "openrouter",
                    "PATH": "/usr/bin",
                ]
            )
            #expect(prepared.executable == "/usr/bin/python3")
            #expect(prepared.arguments[5] == #"model_providers.openrouter.base_url="http://127.0.0.1:54321""#)
            #expect(prepared.environment["OPENAI_API_KEY"] == nil)
            #expect(prepared.environment["OPENROUTER_API_KEY"] == "ctrlx-tok-fake")
            #expect(prepared.environment["CTRLX_AGENT_PROVIDER_ID"] == "openrouter")
            #expect(!prepared.environment.values.contains("sk-real-secret"))

            let proxyArgs = VaultLaunchSpec.buildProxyArguments(
                pluginID: "codex",
                providerID: "openrouter",
                expectURL: "https://openrouter.ai/api/v1",
                envKey: "OPENROUTER_API_KEY",
                unsetKeys: ["OPENAI_API_KEY"],
                targetCommand: "/usr/bin/python3",
                targetArguments: request.targetArguments
            )
            let unwrapped = try #require(VaultLaunchSpec.unwrapProxyInvocation(
                command: "/Applications/CtrlX.app/Contents/Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault",
                arguments: proxyArgs
            ))
            #expect(unwrapped.command == "/usr/bin/python3")
            #expect(unwrapped.arguments == request.targetArguments)
        }

        // MARK: - Live Loopback EphemeralSecretProxy Security & SSE Tests

        @Test
        func ephemeralProxySwapsTokenBlocks401TraversalAndCrossOrigin3xx() async throws {
            let mockUpstream = MockHTTPUpstream()
            let upstreamPort = try await mockUpstream.start()
            defer { Task { await mockUpstream.stop() } }

            let proxy = try EphemeralSecretProxy(
                configuration: .init(
                    allowedBaseURL: "http://127.0.0.1:\(upstreamPort)/api/v1",
                    authHeader: .authorizationBearer,
                    allowLoopbackHTTPForTesting: true
                ),
                secret: "sk-live-real-secret-999"
            )
            let proxyPort = try await proxy.start()
            let placeholder = proxy.placeholderToken
            #expect(placeholder.hasPrefix("ctrlx-tok-"))
            #expect(placeholder.count == "ctrlx-tok-".count + 64)

            // 1. Wrong placeholder -> 401 Unauthorized, never hits upstream.
            let unauthResp = try await sendRawHTTP(
                port: proxyPort,
                raw: "POST /responses HTTP/1.1\r\nHost: 127.0.0.1:\(proxyPort)\r\nAuthorization: Bearer wrong-token\r\nContent-Length: 2\r\n\r\n{}"
            )
            #expect(unauthResp.hasPrefix("HTTP/1.1 401"))
            #expect(await mockUpstream.receivedRequests.isEmpty)

            // 2. Path traversal -> 400 Bad Request, never hits upstream.
            let traversalResp = try await sendRawHTTP(
                port: proxyPort,
                raw: "GET /../admin HTTP/1.1\r\nHost: 127.0.0.1:\(proxyPort)\r\nAuthorization: Bearer \(placeholder)\r\n\r\n"
            )
            #expect(traversalResp.hasPrefix("HTTP/1.1 400"))
            #expect(await mockUpstream.receivedRequests.isEmpty)

            // 3. Valid placeholder -> upstream sees real secret, SSE body streams intact.
            let sseResp = try await sendRawHTTP(
                port: proxyPort,
                raw: "POST /responses HTTP/1.1\r\nHost: 127.0.0.1:\(proxyPort)\r\nAuthorization: Bearer \(placeholder)\r\nContent-Type: application/json\r\nContent-Length: 13\r\n\r\n{\"hello\":123}"
            )
            #expect(sseResp.hasPrefix("HTTP/1.1 200 OK"))
            #expect(sseResp.contains("data: chunk-1"))
            #expect(sseResp.contains("data: chunk-2"))
            let recorded = try #require(await mockUpstream.receivedRequests.last)
            #expect(recorded.contains("POST /api/v1/responses HTTP/1.1"))
            #expect(recorded.contains("Authorization: Bearer sk-live-real-secret-999"))
            #expect(!recorded.contains(placeholder))
            #expect(recorded.contains("{\"hello\":123}"))

            // 4. Cross-origin 302 redirect from upstream -> blocked with 502 Bad Gateway.
            let evilRedirectResp = try await sendRawHTTP(
                port: proxyPort,
                raw: "GET /evil-redirect HTTP/1.1\r\nHost: 127.0.0.1:\(proxyPort)\r\nAuthorization: Bearer \(placeholder)\r\n\r\n"
            )
            #expect(evilRedirectResp.hasPrefix("HTTP/1.1 502"))
            #expect(evilRedirectResp.contains("Cross-origin redirect"))

            // 5. Same-origin relative 302 -> returned directly (proxy does NOT follow redirects).
            let sameOriginResp = try await sendRawHTTP(
                port: proxyPort,
                raw: "GET /same-redirect HTTP/1.1\r\nHost: 127.0.0.1:\(proxyPort)\r\nAuthorization: Bearer \(placeholder)\r\n\r\n"
            )
            #expect(sameOriginResp.hasPrefix("HTTP/1.1 302"))
            #expect(sameOriginResp.contains("Location: /api/v1/next"))

            // 6. Fast stop completes well within Exit-and-Resume budget (< 200ms).
            let startStop = ContinuousClock.now
            await proxy.stop()
            let elapsed = ContinuousClock.now - startStop
            #expect(elapsed < .milliseconds(200))
        }

        // MARK: - Test Network Helpers

        private func sendRawHTTP(port: UInt16, raw: String) async throws -> String {
            let queue = DispatchQueue(label: "test-http-client")
            let conn = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            defer { conn.cancel() }

            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let once = TestOnce()
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if once.tryFire() { cont.resume() }
                    case let .failed(err):
                        if once.tryFire() { cont.resume(throwing: err) }
                    default:
                        break
                    }
                }
                conn.start(queue: queue)
            }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                conn.send(content: Data(raw.utf8), completion: .contentProcessed { err in
                    if let err { cont.resume(throwing: err) } else { cont.resume() }
                })
            }
            var response = Data()
            while true {
                let (chunk, complete): (Data?, Bool) = try await withCheckedThrowingContinuation { cont in
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, err in
                        if let err { cont.resume(throwing: err) } else { cont.resume(returning: (data, isComplete)) }
                    }
                }
                if let chunk { response.append(chunk) }
                if complete || (chunk?.isEmpty ?? true) { break }
            }
            // swiftlint:disable:next optional_data_string_conversion - Preserve partial or malformed wire text in the fixture.
            return String(decoding: response, as: UTF8.self)
        }

        private func sendUpgradeAndCloseClient(port: UInt16, raw: String) async throws -> String {
            let queue = DispatchQueue(label: "test-ws-client")
            let conn = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            defer { conn.cancel() }

            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let once = TestOnce()
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if once.tryFire() { cont.resume() }
                    case let .failed(err):
                        if once.tryFire() { cont.resume(throwing: err) }
                    default:
                        break
                    }
                }
                conn.start(queue: queue)
            }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                conn.send(content: Data(raw.utf8), completion: .contentProcessed { err in
                    if let err { cont.resume(throwing: err) } else { cont.resume() }
                })
            }
            let (firstChunk, _): (Data?, Bool) = try await withCheckedThrowingContinuation { cont in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, err in
                    if let err { cont.resume(throwing: err) } else { cont.resume(returning: (data, complete)) }
                }
            }
            // Client abruptly closes while upstream holds the socket open.
            conn.cancel()
            // swiftlint:disable:next optional_data_string_conversion - Preserve partial or malformed wire text in the fixture.
            return String(decoding: firstChunk ?? Data(), as: UTF8.self)
        }

        // MARK: - R28: Monotonic Non-Reused Short IDs Across Reopen (c & k prefixes)

        @Test(arguments: [("codex", "c", "openai"), ("claude-code", "k", "anthropic")])
        func removedShortIDsAreNeverReusedAcrossReopen(pluginID: String, prefix: String, builtIn: String) throws {
            let root = try makeTempDir("cx-r28-\(prefix)")
            defer { try? FileManager.default.removeItem(at: root) }
            let ctrlxRoot = root.appendingPathComponent(".cx")

            let reg1 = AccountRegistry(ctrlxRootDirectory: ctrlxRoot, homeDirectory: root)
            var a = try reg1.allocateAccount(pluginID: pluginID, alias: "Alpha")
            #expect(a.id == "\(prefix)1")
            a.accountHint = "alpha@example.test"
            a.accountIdentityKey = "\(builtIn):ws-a:alpha@example.test"
            try reg1.registerAccount(a)

            // Remove & purge A completely.
            _ = try reg1.removeAccount(pluginID: pluginID, id: a.id, expectedPath: a.path, purgeDirectory: true)
            #expect(!FileManager.default.fileExists(atPath: a.path))

            // Reopen a fresh registry instance (simulating another process) and allocate B.
            let reg2 = AccountRegistry(ctrlxRootDirectory: ctrlxRoot, homeDirectory: root)
            var b = try reg2.allocateAccount(pluginID: pluginID, alias: "Beta")
            #expect(b.id == "\(prefix)2")
            #expect(b.path != a.path)
            b.accountHint = "beta@example.test"
            b.accountIdentityKey = "\(builtIn):ws-b:beta@example.test"
            try reg2.registerAccount(b)

            // Stale references to A (`c1`/`k1`) must NEVER hit B!
            #expect(throws: VaultError.self) {
                _ = try reg2.resolveLaunchTarget(pluginID: pluginID, explicitSelector: "\(builtIn):\(prefix)1")
            }
            _ = try reg2.mergeVerifiedIdentities(pluginID: pluginID, updates: [
                AccountIdentityRefreshUpdate(
                    id: a.id,
                    path: a.path,
                    hint: "stale-alpha@example.test",
                    identityKey: "\(builtIn):ws-a:stale-alpha@example.test",
                    verifiedAt: Date()
                ),
            ])
            #expect(reg2.account(pluginID: pluginID, matching: b.id)?.accountHint == "beta@example.test")

            #expect(throws: VaultError.self) {
                _ = try reg2.renameAccount(pluginID: pluginID, id: a.id, newAlias: "Hijacked")
            }
            #expect(throws: VaultError.self) {
                _ = try reg2.removeAccount(pluginID: pluginID, id: a.id, expectedPath: a.path, purgeDirectory: true)
            }
            #expect(reg2.accounts(for: pluginID).map(\.id) == ["\(prefix)2"])
            #expect(FileManager.default.fileExists(atPath: b.path))
        }

        // MARK: - R29: Unmasked SIGTERM / SIGINT Delivery to Spawned Child

        @Test(arguments: [(SIGTERM, Int32(128 + SIGTERM)), (SIGINT, Int32(128 + SIGINT))])
        func foregroundProcessLauncherClearsSignalMaskSoChildReceivesTerminationSignals(sig: Int32, expectedExit: Int32) async throws {
            let root = try makeTempDir("cx-r29-\(sig)")
            defer { try? FileManager.default.removeItem(at: root) }
            let pidFile = root.appendingPathComponent("child.pid")

            let task = Task {
                try await ForegroundProcessLauncher.runAndWait(
                    command: "/bin/sh",
                    arguments: ["-c", "echo $$ > '\(pidFile.path)'; exec /bin/sleep 30"],
                    environment: ProcessInfo.processInfo.environment
                )
            }

            var childPID: pid_t = 0
            for _ in 0..<100 {
                if
                    let text = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                    let parsed = pid_t(text), parsed > 0 {
                    childPID = parsed
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(childPID > 0)
            // Brief settle so `exec /bin/sleep` has replaced `/bin/sh`.
            try await Task.sleep(for: .milliseconds(50))
            _ = kill(childPID, sig)

            let exitCode = try await task.value
            #expect(exitCode == expectedExit)
        }

        // MARK: - R30 & R31: Post-Spawn Ready Callback & Late-Auth Abort After Timeout/Cancel

        @Test
        func vaultProcessSupervisorReportsReadyOnlyAfterSpawnAndStopsProxyOnFailure() async throws {
            let root = try makeTempDir("cx-r30")
            defer { try? FileManager.default.removeItem(at: root) }

            let keychain = VaultKeychainClient.inMemory()
            try await keychain.store(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "openrouter",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-r30"
                ),
                "test"
            )

            // 1. Non-existent binary -> onReady MUST NOT fire!
            let readyNonExistent = LockedBox(false)
            await #expect(throws: VaultError.self) {
                _ = try await VaultProcessSupervisor().run(
                    .init(
                        pluginID: "codex",
                        providerID: "openrouter",
                        expectURL: "https://openrouter.ai/api/v1",
                        envKey: "OPENROUTER_API_KEY",
                        targetCommand: root.appendingPathComponent("does-not-exist").path,
                        targetArguments: []
                    ),
                    keychain: keychain,
                    onReady: { _ in readyNonExistent.withValue { $0 = true } }
                )
            }
            #expect(!readyNonExistent.value)

            // 2. Non-executable file (0644) -> onReady MUST NOT fire!
            let nonExec = root.appendingPathComponent("not-exec.sh")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: nonExec)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExec.path)
            let readyNonExec = LockedBox(false)
            await #expect(throws: VaultError.self) {
                _ = try await VaultProcessSupervisor().run(
                    .init(
                        pluginID: "codex",
                        providerID: "openrouter",
                        expectURL: "https://openrouter.ai/api/v1",
                        envKey: "OPENROUTER_API_KEY",
                        targetCommand: nonExec.path,
                        targetArguments: []
                    ),
                    keychain: keychain,
                    onReady: { _ in readyNonExec.withValue { $0 = true } }
                )
            }
            #expect(!readyNonExec.value)

            // 3. Valid command exiting 0 -> onReady fires once.
            let readyOK = LockedBox(0)
            let codeOK = try await VaultProcessSupervisor().run(
                .init(
                    pluginID: "codex",
                    providerID: "openrouter",
                    expectURL: "https://openrouter.ai/api/v1",
                    envKey: "OPENROUTER_API_KEY",
                    targetCommand: "/bin/sh",
                    targetArguments: ["-c", "exit 0"]
                ),
                keychain: keychain,
                onReady: { _ in readyOK.withValue { $0 += 1 } }
            )
            #expect(readyOK.value == 1)
            #expect(codeOK == 0)

            // 4. Valid command that exits non-zero (42) -> onReady fires once & exit code 42 returned.
            let readyNonZero = LockedBox(0)
            let code42 = try await VaultProcessSupervisor().run(
                .init(
                    pluginID: "codex",
                    providerID: "openrouter",
                    expectURL: "https://openrouter.ai/api/v1",
                    envKey: "OPENROUTER_API_KEY",
                    targetCommand: "/bin/sh",
                    targetArguments: ["-c", "exit 42"]
                ),
                keychain: keychain,
                onReady: { _ in readyNonZero.withValue { $0 += 1 } }
            )
            #expect(readyNonZero.value == 1)
            #expect(code42 == 42)
        }

        @Test(arguments: [false, true])
        func delayedVaultAuthCannotSpawnChildAfterHostTimeoutOrCancellation(cancelHost: Bool) async throws {
            let root = try makeTempDir("cx-r31-\(cancelHost)")
            defer { try? FileManager.default.removeItem(at: root) }
            let sentinel = root.appendingPathComponent("spawned.txt")

            let handle = try VaultLaunchHandshake.prepare()
            let delayedKeychain = VaultKeychainClient(
                capabilityStatus: { .available(accessGroup: "TEST.vault", teamID: "TEST") },
                store: { _, _ in },
                load: { _, _, _ in
                    try await Task.sleep(for: .milliseconds(250))
                    return VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "openrouter",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-delayed"
                    )
                },
                delete: { _, _, _ in },
                exists: { _, _ in true },
                existsThrowing: { _, _ in true }
            )

            let helperTask = Task {
                try await VaultProcessSupervisor().run(
                    .init(
                        pluginID: "codex",
                        providerID: "openrouter",
                        expectURL: "https://openrouter.ai/api/v1",
                        envKey: "OPENROUTER_API_KEY",
                        targetCommand: "/bin/sh",
                        targetArguments: ["-c", "echo spawned > '\(sentinel.path)'"]
                    ),
                    keychain: delayedKeychain,
                    beforeSpawn: {
                        try VaultLaunchHandshake.verifyActive(statusFilePath: handle.statusFileURL.path)
                    },
                    onReady: { childPID in
                        try VaultLaunchHandshake.writeStatusStrict(
                            VaultLaunchStatusEvent(state: "ready", childPID: childPID),
                            to: handle.statusFileURL.path
                        )
                    }
                )
            }

            if cancelHost {
                let waitTask = Task {
                    try await VaultLaunchHandshake.waitForResult(handle, timeout: .seconds(5), pollInterval: .milliseconds(10))
                }
                try await Task.sleep(for: .milliseconds(40))
                waitTask.cancel()
                await #expect(throws: CancellationError.self) {
                    try await waitTask.value
                }
            } else {
                await #expect(throws: VaultError.self) {
                    try await VaultLaunchHandshake.waitForResult(handle, timeout: .milliseconds(60), pollInterval: .milliseconds(10))
                }
            }

            // Late Keychain approval MUST fail before spawning the child!
            await #expect(throws: VaultError.userCancelled) {
                _ = try await helperTask.value
            }
            #expect(!FileManager.default.fileExists(atPath: sentinel.path))
        }

        // MARK: - R35: Helper Sole Ownership of Metadata (Out-of-Order Caller Return)

        @Test
        func vaultHelperClientDoesNotOverwriteNewerMetadataWhenEarlierCallReturnsLate() async throws {
            let root = try makeTempDir("cx-r35")
            defer { try? FileManager.default.removeItem(at: root) }
            let ctrlxRoot = root.appendingPathComponent(".cx", isDirectory: true)
            let store = VaultMetadataStore(ctrlxRootDirectory: ctrlxRoot)
            let providersFile = store.fileURL
            let gateFile = root.appendingPathComponent("release-first")
            let committedFirstFile = root.appendingPathComponent("first-committed")

            // Fake CtrlXVault binary: writes providers.json (just like real helper),
            // and when secret == "SLOW-A" pauses until `gateFile` appears before exiting!
            // Embed temp paths directly in the script instead of calling thread-unsafe setenv().
            let fakeHelper = root.appendingPathComponent("CtrlXVault")
            let script = """
            #!/usr/bin/env python3
            import json, sys, time
            from pathlib import Path

            providers_path = Path(\(String(reflecting: providersFile.path)))
            gate_path = Path(\(String(reflecting: gateFile.path)))
            committed_path = Path(\(String(reflecting: committedFirstFile.path)))
            cmd = sys.argv[1]
            args = {}
            i = 2
            while i < len(sys.argv):
                if sys.argv[i].startswith("--") and sys.argv[i] != "--secret-stdin" and i + 1 < len(sys.argv):
                    args[sys.argv[i]] = sys.argv[i + 1]
                    i += 2
                else:
                    i += 1
            providers_path.parent.mkdir(parents=True, exist_ok=True)
            doc = json.loads(providers_path.read_text()) if providers_path.exists() else {"version": 1, "providers": []}
            data = doc.get("providers", [])
            pid = args.get("--plugin")
            prov = args.get("--provider")
            if cmd == "set":
                secret = sys.stdin.read().strip()
                data = [x for x in data if not (x["plugin_id"] == pid and x["provider_id"] == prov)]
                data.append({
                    "plugin_id": pid,
                    "provider_id": prov,
                    "allowed_base_url": args["--url"],
                    "auth_header": args["--auth"],
                    "updated_at": "2026-12-23T00:00:00Z"
                })
                doc["providers"] = data
                providers_path.write_text(json.dumps(doc))
                if secret == "SLOW-A":
                    committed_path.write_text("1")
                    for _ in range(200):
                        if gate_path.exists():
                            break
                        time.sleep(0.02)
            elif cmd == "rm":
                data = [x for x in data if not (x["plugin_id"] == pid and x["provider_id"] == prov)]
                doc["providers"] = data
                providers_path.write_text(json.dumps(doc))
                committed_path.write_text("rm")
                for _ in range(200):
                    if gate_path.exists():
                        break
                    time.sleep(0.02)
            """
            try Data(script.utf8).write(to: fakeHelper)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHelper.path)

            let client = VaultHelperClient.makeLive(
                binaryURL: { fakeHelper },
                metadataStore: { store }
            )

            // 1. Out-of-order set: A writes URL-A and pauses; B writes URL-B and finishes; A resumes & exits -> URL-B MUST win!
            let taskA = Task {
                try await client.setSecret("codex", "p1", "https://a.example/v1", .authorizationBearer, "SLOW-A")
            }
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: committedFirstFile.path) {
                try await Task.sleep(for: .milliseconds(20))
            }
            _ = try await client.setSecret("codex", "p1", "https://b.example/v1", .authorizationBearer, "FAST-B")
            try Data("go".utf8).write(to: gateFile)
            _ = try await taskA.value
            #expect(store.metadata(pluginID: "codex", providerID: "p1")?.allowedBaseUrl == "https://b.example/v1")

            // 2. Late delete followed by fresh set: rm pauses after deleting; set re-creates URL-C; rm returns -> URL-C MUST survive!
            try? FileManager.default.removeItem(at: gateFile)
            try? FileManager.default.removeItem(at: committedFirstFile)
            let rmTask = Task {
                try await client.removeSecret("codex", "p1")
            }
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: committedFirstFile.path) {
                try await Task.sleep(for: .milliseconds(20))
            }
            _ = try await client.setSecret("codex", "p1", "https://c.example/v1", .authorizationBearer, "FAST-C")
            try Data("go".utf8).write(to: gateFile)
            try await rmTask.value
            #expect(store.metadata(pluginID: "codex", providerID: "p1")?.allowedBaseUrl == "https://c.example/v1")
        }

        // MARK: - R37: Corrupt Metadata Index Throws & Preserves Raw Bytes

        @Test
        func vaultMetadataStoreThrowsAndPreservesCorruptFileOnUpsertAndRemove() throws {
            let root = try makeTempDir("cx-r37")
            defer { try? FileManager.default.removeItem(at: root) }
            let store = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))

            // First creation + normal remove still succeed.
            try store.upsert(.init(
                pluginID: "codex",
                providerID: "good",
                allowedBaseUrl: "https://good.example/v1",
                authHeader: .authorizationBearer
            ))
            #expect(try store.list().count == 1)
            try store.remove(pluginID: "codex", providerID: "good")
            #expect(try store.list().isEmpty)

            // Write an index containing one undecodable record.
            let corruptBytes = Data("""
            {
              "version": 1,
              "providers": [
                {"plugin_id":"codex","provider_id":"valid","allowed_base_url":"https://valid.example/v1","auth_header":"authorization_bearer","updated_at":"2026-12-23T00:00:00Z"},
                {"plugin_id":"codex","provider_id":"broken","auth_header":"unknown_mode"}
              ]
            }
            """.utf8)
            try corruptBytes.write(to: store.fileURL, options: .atomic)

            #expect(throws: Error.self) {
                try store.upsert(.init(
                    pluginID: "codex",
                    providerID: "another",
                    allowedBaseUrl: "https://another.example/v1",
                    authHeader: .authorizationBearer
                ))
            }
            #expect(try Data(contentsOf: store.fileURL) == corruptBytes)

            #expect(throws: Error.self) {
                try store.remove(pluginID: "codex", providerID: "valid")
            }
            #expect(try Data(contentsOf: store.fileURL) == corruptBytes)
        }

        // MARK: - R14a, R14b & R15: Shared CodexAppServerProbe (EOF-sensitive Async Stub & Workspace Identity)

        @Test
        func codexAppServerProbeKeepsStdinOpenForAsyncServerAndDistinguishesWorkspaces() async throws {
            let root = try makeTempDir("cx-r14")
            defer { try? FileManager.default.removeItem(at: root) }
            try await Task.detached {
                // Stub that sleeps asynchronously before replying AND exits immediately if stdin hits EOF!
                let mockCodex = root.appendingPathComponent("async-eof-codex")
                let script = #"""
                #!/usr/bin/env python3
                import json, os, select, sys, time
                mode = os.environ.get("MOCK_MODE", "ws-a")
                read_count = 0
                while True:
                    line = sys.stdin.readline()
                    if not line:
                        sys.exit(0)
                    msg = json.loads(line)
                    mid = msg.get("id")
                    method = msg.get("method")
                    if method == "initialized":
                        continue
                    # Simulate async delay and exit immediately if stdin was prematurely closed!
                    time.sleep(0.05)
                    r, _, _ = select.select([sys.stdin], [], [], 0)
                    if r:
                        peek = os.read(sys.stdin.fileno(), 1)
                        if not peek:
                            sys.exit(0)
                    if method == "initialize":
                        print(json.dumps({"id": mid, "result": {}}), flush=True)
                    elif method == "account/read":
                        read_count += 1
                        if mode == "signed-out":
                            print(json.dumps({"id": mid, "result": {"account": None}}), flush=True)
                        elif mode == "post-error" and read_count in (2, 4):
                            print(json.dumps({"id": mid, "error": {"code": -32000, "message": "rpc failed"}}), flush=True)
                        elif mode == "switch-ab" and read_count in (2, 4):
                            print(json.dumps({"id": mid, "result": {"account": {"type": "chatgpt", "email": "b@example.test"}}}), flush=True)
                        else:
                            print(json.dumps({"id": mid, "result": {"account": {"type": "chatgpt", "email": "shared@example.test"}}}), flush=True)
                    elif method == "account/rateLimits/read":
                        ws = "ws-b" if mode == "ws-b" else "ws-a"
                        print(json.dumps({"id": mid, "result": {"accountId": ws, "rateLimits": {"primary": {"usedPercent": 30, "windowDurationMins": 10080}}}}), flush=True)
                """#
                try Data(script.utf8).write(to: mockCodex)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCodex.path)

                var envA = ProcessInfo.processInfo.environment
                envA["MOCK_MODE"] = "ws-a"
                let probedAAdd = try #require(CodexAppServerProbe.probe(command: mockCodex.path, environment: envA, includeQuotas: false))
                let probedARefresh = try #require(CodexAppServerProbe.probe(command: mockCodex.path, environment: envA, includeQuotas: true))
                #expect(probedAAdd.loggedIn)
                #expect(probedAAdd.identityKey == "openai:ws-a:shared@example.test")
                #expect(probedARefresh.identityKey == probedAAdd.identityKey)
                #expect(probedARefresh.quotaSummary?.contains("70% left (7d)") == true)

                var envB = envA
                envB["MOCK_MODE"] = "ws-b"
                let probedB = try #require(CodexAppServerProbe.probe(command: mockCodex.path, environment: envB, includeQuotas: false))
                #expect(probedB.identityKey == "openai:ws-b:shared@example.test")

                // Add -> refresh -> re-add same workspace rejected; same email in DIFFERENT workspace allowed!
                let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
                var a1 = try registry.allocateAccount(pluginID: "codex", alias: "WorkA")
                a1.accountIdentityKey = probedAAdd.identityKey
                try registry.registerAccount(a1)
                _ = try registry.mergeVerifiedIdentities(pluginID: "codex", updates: [
                    AccountIdentityRefreshUpdate(id: a1.id, path: a1.path, hint: probedARefresh.hint, identityKey: probedARefresh.identityKey, verifiedAt: Date()),
                ])
                var dupA = try registry.allocateAccount(pluginID: "codex", alias: "DupA")
                dupA.accountIdentityKey = probedAAdd.identityKey
                #expect(throws: VaultError.self) {
                    try registry.registerAccount(dupA)
                }
                var b1 = try registry.allocateAccount(pluginID: "codex", alias: "WorkB")
                b1.accountIdentityKey = probedB.identityKey
                try registry.registerAccount(b1)
                #expect(registry.accounts(for: "codex").count == 2)

                // Signed out returns loggedIn == false cleanly.
                var envOut = envA
                envOut["MOCK_MODE"] = "signed-out"
                let signedOut = try #require(CodexAppServerProbe.probe(command: mockCodex.path, environment: envOut, includeQuotas: false))
                #expect(!signedOut.loggedIn)

                // R15: Post-limits RPC error OR mid-probe switch returns nil instead of mixing quotas!
                var envPostErr = envA
                envPostErr["MOCK_MODE"] = "post-error"
                #expect(CodexAppServerProbe.probe(command: mockCodex.path, environment: envPostErr, includeQuotas: true, hasFileIdentity: false) == nil)

                var envSwitch = envA
                envSwitch["MOCK_MODE"] = "switch-ab"
                #expect(CodexAppServerProbe.probe(command: mockCodex.path, environment: envSwitch, includeQuotas: true, hasFileIdentity: false) == nil)
            }.value
        }

        // MARK: - R21: Atomic Keychain + Metadata Store/Remove Preserves Old Secret on Corrupt/Unwritable Index

        @Test
        func vaultMetadataStoreAtomicSetAndRemovePreserveKeychainOnCorruptOrUnwritableIndex() async throws {
            let root = try makeTempDir("cx-r21")
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.appendingPathComponent(".cx/vault").path)
                try? FileManager.default.removeItem(at: root)
            }
            let store = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            let keychain = VaultKeychainClient.inMemory()
            let initialRecord = VaultProviderSecretRecord(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://old.example/v1",
                authHeader: .authorizationBearer,
                secret: "sk-old-secret"
            )
            _ = try await store.storeSecretAtomically(record: initialRecord, reason: "init", keychain: keychain)
            #expect(try await keychain.load("codex", "openrouter", "verify").secret == "sk-old-secret")

            // 1. Corrupt providers.json -> BOTH set and rm fail BEFORE mutating Keychain!
            let corruptBytes = Data("{ not valid json".utf8)
            try corruptBytes.write(to: store.fileURL, options: .atomic)

            let updatedRecord = VaultProviderSecretRecord(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://new.example/v1",
                authHeader: .authorizationBearer,
                secret: "sk-new-secret"
            )
            await #expect(throws: Error.self) {
                _ = try await store.storeSecretAtomically(record: updatedRecord, reason: "rotate", keychain: keychain)
            }
            #expect(try await keychain.load("codex", "openrouter", "verify").secret == "sk-old-secret")
            #expect(try Data(contentsOf: store.fileURL) == corruptBytes)

            await #expect(throws: Error.self) {
                try await store.removeSecretAtomically(pluginID: "codex", providerID: "openrouter", reason: "rm", keychain: keychain)
            }
            #expect(try await keychain.load("codex", "openrouter", "verify").secret == "sk-old-secret")
            #expect(try Data(contentsOf: store.fileURL) == corruptBytes)

            // Restore valid metadata, then make vault dir read-only -> staging fails BEFORE Keychain mutation!
            try FileManager.default.removeItem(at: store.fileURL)
            try store.upsert(.init(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://old.example/v1",
                authHeader: .authorizationBearer
            ))
            let vaultDir = store.fileURL.deletingLastPathComponent()
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: vaultDir.path)
            await #expect(throws: Error.self) {
                _ = try await store.storeSecretAtomically(record: updatedRecord, reason: "ro-set", keychain: keychain)
            }
            #expect(try await keychain.load("codex", "openrouter", "verify").secret == "sk-old-secret")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: vaultDir.path)

            // 3. Post-Keychain commit failure surfaces VaultError.partialCommit explicitly.
            do {
                _ = try await store.storeSecretAtomically(
                    record: updatedRecord,
                    reason: "partial",
                    keychain: keychain,
                    beforeCommit: { throw VaultError.processFailure("simulated rename fault") }
                )
                Issue.record("Expected VaultError.partialCommit")
            } catch let error as VaultError {
                #expect(error.errorCode == "vault_partial_commit")
            }

            // 4. Normal atomic set and remove succeed cleanly.
            _ = try await store.storeSecretAtomically(record: updatedRecord, reason: "ok-set", keychain: keychain)
            #expect(try store.list().first?.allowedBaseUrl == "https://new.example/v1")
            try await store.removeSecretAtomically(pluginID: "codex", providerID: "openrouter", reason: "ok-rm", keychain: keychain)
            #expect(try store.list().isEmpty)
            #expect(!keychain.exists("codex", "openrouter"))
        }

        // MARK: - R30: Missing Bare Command Fails Before onSpawned/ready While Real Bare Commands Preserve Exit Codes

        @Test
        func foregroundProcessLauncherRejectsMissingBareCommandBeforeSpawnAndPreservesNonZeroExit() async throws {
            let root = try makeTempDir("cx-r30-bare")
            defer { try? FileManager.default.removeItem(at: root) }

            // Create a directory with +x matching a bare name to prove directories in PATH are rejected.
            let fakeBinDir = root.appendingPathComponent("bin", isDirectory: true)
            let dirNamedCmd = fakeBinDir.appendingPathComponent("not-a-file", isDirectory: true)
            try FileManager.default.createDirectory(at: dirNamedCmd, withIntermediateDirectories: true)
            let customEnv = ["PATH": "\(fakeBinDir.path):/usr/bin:/bin"]

            let spawnedMissing = LockedBox(false)
            await #expect(throws: VaultError.self) {
                _ = try await ForegroundProcessLauncher.runAndWait(
                    command: "definitely-missing-ctrlx-cmd-r30",
                    arguments: [],
                    environment: customEnv,
                    onSpawned: { _ in spawnedMissing.withValue { $0 = true } }
                )
            }
            #expect(!spawnedMissing.value)

            let spawnedDir = LockedBox(false)
            await #expect(throws: VaultError.self) {
                _ = try await ForegroundProcessLauncher.runAndWait(
                    command: "not-a-file",
                    arguments: [],
                    environment: customEnv,
                    onSpawned: { _ in spawnedDir.withValue { $0 = true } }
                )
            }
            #expect(!spawnedDir.value)

            // Real bare commands `true` and `false` resolve cleanly, fire onSpawned, and return 0 / 1.
            let spawnedTrue = LockedBox<pid_t>(0)
            let exitTrue = try await ForegroundProcessLauncher.runAndWait(
                command: "true",
                arguments: [],
                environment: customEnv,
                onSpawned: { pid in spawnedTrue.withValue { $0 = pid } }
            )
            #expect(spawnedTrue.value > 0)
            #expect(exitTrue == 0)

            let spawnedFalse = LockedBox<pid_t>(0)
            let exitFalse = try await ForegroundProcessLauncher.runAndWait(
                command: "false",
                arguments: [],
                environment: customEnv,
                onSpawned: { pid in spawnedFalse.withValue { $0 = pid } }
            )
            #expect(spawnedFalse.value > 0)
            #expect(exitFalse == 1)
        }

        // MARK: - R44 & R57: Cancelling waitForResult After Helper Wrote ready Terminates Child (Single Terminal State)

        @Test
        func vaultLaunchHandshakeCancelAfterReadyReapsSpawnedChildForSingleTerminalState() async throws {
            let root = try makeTempDir("cx-r44")
            defer { try? FileManager.default.removeItem(at: root) }
            let sentinel = root.appendingPathComponent("should-not-run.txt")

            let handle = try VaultLaunchHandshake.prepare()
            let readyWritten = LockedBox(false)

            // R57: Use a long sleep (10s) so CPU contention during parallel test
            // runs can never let the child exit naturally before cancellation;
            // waitForResult kills it immediately so the test still finishes fast.
            let childTask = Task {
                try await ForegroundProcessLauncher.runAndWait(
                    command: "/bin/sh",
                    arguments: ["-c", "sleep 10; echo ran > '\(sentinel.path)'"],
                    environment: ProcessInfo.processInfo.environment,
                    onSpawned: { pid in
                        try VaultLaunchHandshake.writeStatusStrict(
                            VaultLaunchStatusEvent(state: "ready", childPID: pid),
                            to: handle.statusFileURL.path
                        )
                        readyWritten.withValue { $0 = true }
                    }
                )
            }

            // Wait until helper wrote `ready` (including child_pid) while Host wait is between polls!
            for _ in 0..<200 where !readyWritten.value {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(readyWritten.value)

            // Start waitForResult and immediately cancel before/on check: must reap childPID!
            let waitTask = Task {
                try await VaultLaunchHandshake.waitForResult(handle, timeout: .seconds(5), pollInterval: .milliseconds(50))
            }
            waitTask.cancel()
            await #expect(throws: CancellationError.self) {
                try await waitTask.value
            }

            let exitCode = try await childTask.value
            #expect(exitCode != 0)
            #expect(!FileManager.default.fileExists(atPath: sentinel.path))

            // Preserved happy path: uncancelled waitForResult consumes ready and child finishes normally.
            let okSentinel = root.appendingPathComponent("ok.txt")
            let okHandle = try VaultLaunchHandshake.prepare()
            let okChild = Task {
                try await ForegroundProcessLauncher.runAndWait(
                    command: "/bin/sh",
                    arguments: ["-c", "echo ok > '\(okSentinel.path)'"],
                    environment: ProcessInfo.processInfo.environment,
                    onSpawned: { pid in
                        try VaultLaunchHandshake.writeStatusStrict(
                            VaultLaunchStatusEvent(state: "ready", childPID: pid),
                            to: okHandle.statusFileURL.path
                        )
                    }
                )
            }
            try await VaultLaunchHandshake.waitForResult(okHandle, timeout: .seconds(5), pollInterval: .milliseconds(10))
            #expect(try await okChild.value == 0)
            #expect(FileManager.default.fileExists(atPath: okSentinel.path))
        }

        // MARK: - R39, R49 & R57: Session Lifecycle Distinguishes Spawned vs Spawn-Failed & Tears Down < 200ms

        @Test
        func vaultSessionLifecycleTearsDownImmediatelyOnNormalExitAndImmediateFailure() async throws {
            // 1. Normal exit & non-zero exit (and even a child spawning a background sleep does NOT keep FD_CLOEXEC socket open!)
            // R57: Capture timestamps at actual close/EOF callbacks so cooperative pool jitter
            // under 1,000+ parallel tests does not inflate the measured teardown duration.
            for iteration in 0..<2 {
                let server = try VaultSessionLifecycleServer()
                let spawnStatus = LockedBox<Bool?>(nil)
                let exitedAt = LockedBox<ContinuousClock.Instant?>(nil)
                let endedAt = LockedBox<ContinuousClock.Instant?>(nil)
                let serverTask = Task {
                    await server.waitForLifecycleEnd(
                        stdinFD: nil,
                        watchSignals: false,
                        attachTimeout: .seconds(5),
                        onAttached: { spawned in spawnStatus.withValue { $0 = spawned } },
                        onEnded: { endedAt.withValue { $0 = ContinuousClock.now } }
                    )
                }
                let exitCode = try await VaultSessionLifecycleClient.runAndWait(
                    socketPath: server.socketPath,
                    command: "/bin/sh",
                    arguments: ["-c", "(sleep 0.6 >/dev/null 2>&1 &); exit \(iteration)"],
                    environment: ProcessInfo.processInfo.environment,
                    onExited: { exitedAt.withValue { $0 = ContinuousClock.now } }
                )
                #expect(exitCode == Int32(iteration))
                await serverTask.value
                #expect(spawnStatus.value == true)
                let t0 = try #require(exitedAt.value)
                let t1 = try #require(endedAt.value)
                #expect(t1 - t0 < .milliseconds(200))
            }

            // 2. R49: Immediate spawn failure (missing bare command AND missing absolute path)
            //    MUST report `spawned == false` (`spawn_failed`, NEVER `attached`) AND tear down < 200ms!
            for missingCommand in ["definitely-missing-ctrlx-cmd-r49", "/nonexistent/ctrlx-r49-bin"] {
                let failServer = try VaultSessionLifecycleServer()
                let failSpawnStatus = LockedBox<Bool?>(nil)
                let failedAt = LockedBox<ContinuousClock.Instant?>(nil)
                let failEndedAt = LockedBox<ContinuousClock.Instant?>(nil)
                let failServerTask = Task {
                    await failServer.waitForLifecycleEnd(
                        stdinFD: nil,
                        watchSignals: false,
                        attachTimeout: .seconds(5),
                        onAttached: { spawned in failSpawnStatus.withValue { $0 = spawned } },
                        onEnded: { failEndedAt.withValue { $0 = ContinuousClock.now } }
                    )
                }
                await #expect(throws: VaultError.self) {
                    _ = try await VaultSessionLifecycleClient.runAndWait(
                        socketPath: failServer.socketPath,
                        command: missingCommand,
                        arguments: [],
                        environment: ["PATH": "/usr/bin:/bin"],
                        onExited: { failedAt.withValue { $0 = ContinuousClock.now } }
                    )
                }
                await failServerTask.value
                #expect(failSpawnStatus.value == false)
                let t0 = try #require(failedAt.value)
                let t1 = try #require(failEndedAt.value)
                #expect(t1 - t0 < .milliseconds(200))
            }
        }

        // MARK: - R36: Atomic Compare-and-Delete Rejects Stale Revision Even For Same URL & Auth

        @Test
        func vaultMetadataStoreConditionalRemoveRejectsStaleRevisionAndDeletesExactRevision() async throws {
            let root = try makeTempDir("cx-r36-cas")
            defer { try? FileManager.default.removeItem(at: root) }
            let store = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            let keychain = VaultKeychainClient.inMemory()

            let rec1 = VaultProviderSecretRecord(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://same.example/v1",
                authHeader: .authorizationBearer,
                secret: "sk-v1"
            )
            let meta1 = try await store.storeSecretAtomically(record: rec1, reason: "v1", keychain: keychain)
            let rev1 = try #require(meta1.revision)

            let rec2 = VaultProviderSecretRecord(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://same.example/v1",
                authHeader: .authorizationBearer,
                secret: "sk-v2"
            )
            let meta2 = try await store.storeSecretAtomically(record: rec2, reason: "v2", keychain: keychain)
            let rev2 = try #require(meta2.revision)
            #expect(rev1 != rev2)

            // Deleting with stale rev1 MUST throw revisionMismatch and preserve sk-v2!
            do {
                try await store.removeSecretAtomically(
                    pluginID: "codex",
                    providerID: "openrouter",
                    reason: "rollback-v1",
                    keychain: keychain,
                    expectedRevision: rev1
                )
                Issue.record("Expected VaultError.revisionMismatch")
            } catch let error as VaultError {
                #expect(error.errorCode == "vault_revision_mismatch")
            }
            #expect(try await keychain.load("codex", "openrouter", "verify").secret == "sk-v2")
            #expect(store.metadata(pluginID: "codex", providerID: "openrouter")?.revision == rev2)

            // Deleting with exact rev2 succeeds cleanly.
            try await store.removeSecretAtomically(
                pluginID: "codex",
                providerID: "openrouter",
                reason: "delete-v2",
                keychain: keychain,
                expectedRevision: rev2
            )
            #expect(!keychain.exists("codex", "openrouter"))
            #expect(store.metadata(pluginID: "codex", providerID: "openrouter") == nil)
        }

        // MARK: - R50: AccountRegistry Distinguishes Account Alias Selection (-a) From Provider ID Selection (--provider)

        @Test
        func accountRegistryResolvesAccountAliasesConsistentlyBetweenUseAndRun() throws {
            let root = try makeTempDir("cx-r50")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)

            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "work")
            try registry.registerAccount(c1)
            let c2 = try registry.allocateAccount(pluginID: "codex", alias: "openai")
            try registry.registerAccount(c2)
            let c3 = try registry.allocateAccount(pluginID: "codex", alias: "team:alpha")
            try registry.registerAccount(c3)
            let c4 = try registry.allocateAccount(pluginID: "codex", alias: "openai:c99")
            try registry.registerAccount(c4)

            let k1 = try registry.allocateAccount(pluginID: "claude-code", alias: "work")
            try registry.registerAccount(k1)
            let k2 = try registry.allocateAccount(pluginID: "claude-code", alias: "anthropic")
            try registry.registerAccount(k2)

            // `account use` and `agent run -a` (accountIdentifier) MUST resolve identical accounts!
            try registry.setDefaultAccount(pluginID: "codex", identifier: "openai")
            #expect(try registry.load().defaultAccountID["codex"] == c2.id)
            let runAliasCodex = try registry.resolveLaunchTarget(
                pluginID: "codex",
                explicitSelector: "openai",
                explicitSelectorKind: .accountIdentifier
            )
            #expect(runAliasCodex.providerID == "openai:c2")

            try registry.setDefaultAccount(pluginID: "codex", identifier: "team:alpha")
            #expect(try registry.load().defaultAccountID["codex"] == c3.id)
            let runColonAlias = try registry.resolveLaunchTarget(
                pluginID: "codex",
                explicitSelector: "team:alpha",
                explicitSelectorKind: .accountIdentifier
            )
            #expect(runColonAlias.providerID == "openai:c3")

            // R03: A valid scoped subscription Provider ID (`openai:c99`) strictly matches
            // immutable short ID `c99` and NEVER falls back to an account aliased `openai:c99`
            // across `setDefaultAccount`, `bindProject`, or `resolveLaunchTarget`.
            #expect(throws: VaultError.self) {
                try registry.setDefaultAccount(pluginID: "codex", identifier: "openai:c99")
            }
            #expect(throws: VaultError.self) {
                try registry.bindProject(pluginID: "codex", directory: root.path, identifier: "openai:c99")
            }
            #expect(throws: VaultError.self) {
                _ = try registry.resolveLaunchTarget(
                    pluginID: "codex",
                    explicitSelector: "openai:c99",
                    explicitSelectorKind: .accountIdentifier
                )
            }

            let runAliasClaude = try registry.resolveLaunchTarget(
                pluginID: "claude-code",
                explicitSelector: "anthropic",
                explicitSelectorKind: .accountIdentifier
            )
            #expect(runAliasClaude.providerID == "anthropic:k2")

            // `-a default` and `-a c1` still work cleanly.
            #expect(try registry.resolveLaunchTarget(pluginID: "codex", explicitSelector: "default", explicitSelectorKind: .accountIdentifier).providerID == "openai")
            #expect(try registry.resolveLaunchTarget(pluginID: "codex", explicitSelector: "c1", explicitSelectorKind: .accountIdentifier).providerID == "openai:c1")

            // `--provider openai` / `--provider anthropic` (providerID) still resolve to built-in official slots.
            #expect(try registry.resolveLaunchTarget(pluginID: "codex", explicitSelector: "openai", explicitSelectorKind: .providerID).providerID == "openai")
            #expect(try registry.resolveLaunchTarget(pluginID: "claude-code", explicitSelector: "anthropic", explicitSelectorKind: .providerID).providerID == "anthropic")
            #expect(try registry.resolveLaunchTarget(pluginID: "codex", explicitSelector: "openai:c2", explicitSelectorKind: .providerID).providerID == "openai:c2")
        }

        // MARK: - R05b: AccountRegistryClient Distinguishes Explicitly Saved `default` vs Unset Default

        @Test
        func accountRegistryClientPreservesExplicitDefaultSlotWhileKeepingUnsetDefaultNil() throws {
            let root = try makeTempDir("cx-r05b")
            defer { try? FileManager.default.removeItem(at: root) }
            let registry = AccountRegistry(
                ctrlxRootDirectory: root.appendingPathComponent(".cx"),
                homeDirectory: root
            )
            let client = AccountRegistryClient.backed(by: registry)

            // 1. Zero managed accounts & unset default -> nil (keeps unmodified CLI config).
            #expect(try client.resolveLaunchTarget("codex", nil, root.path) == nil)
            #expect(try client.resolveLaunchTarget("claude-code", nil, root.path) == nil)

            // 2. Managed account exists, default unset -> still nil!
            let c1 = try registry.allocateAccount(pluginID: "codex", alias: "Work")
            try registry.registerAccount(c1)
            let k1 = try registry.allocateAccount(pluginID: "claude-code", alias: "Work")
            try registry.registerAccount(k1)
            #expect(try client.resolveLaunchTarget("codex", nil, root.path) == nil)
            #expect(try client.resolveLaunchTarget("claude-code", nil, root.path) == nil)

            // 3. Explicitly save built-in `default` as global default -> MUST return openai / anthropic!
            try registry.setDefaultAccount(pluginID: "codex", identifier: AccountRegistry.defaultSlotID)
            try registry.setDefaultAccount(pluginID: "claude-code", identifier: AccountRegistry.defaultSlotID)
            let codexResolved = try #require(try client.resolveLaunchTarget("codex", nil, root.path))
            #expect(codexResolved.providerID == "openai")
            #expect(codexResolved.usesDefaultDirectory)
            let claudeResolved = try #require(try client.resolveLaunchTarget("claude-code", nil, root.path))
            #expect(claudeResolved.providerID == "anthropic")
            #expect(claudeResolved.usesDefaultDirectory)

            // 4. Project binding still overrides explicit default slot.
            let proj = root.appendingPathComponent("proj", isDirectory: true)
            try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
            try registry.bindProject(pluginID: "codex", directory: proj.path, identifier: "c1")
            let bound = try #require(try client.resolveLaunchTarget("codex", nil, proj.path))
            #expect(bound.providerID == "openai:c1")
            #expect(bound.matchedProjectBinding)
        }

        // MARK: - R36: Conditional `storeSecretAtomically(ifAbsent: true)` Protects Concurrent Independent Writes Under Lock

        @Test
        func vaultMetadataStoreIfAbsentRejectsOverwriteWhenConcurrentWriterCommitsFirstUnderLock() async throws {
            let root = try makeTempDir("cx-r36-lock")
            defer { try? FileManager.default.removeItem(at: root) }
            let store = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))

            actor AsyncGate {
                private var signaled = false
                private var waiters: [CheckedContinuation<Void, Never>] = []
                func signal() {
                    signaled = true
                    let pending = waiters
                    waiters.removeAll()
                    for w in pending { w.resume() }
                }
                func wait() async {
                    if signaled { return }
                    await withCheckedContinuation { waiters.append($0) }
                }
            }

            let backing = VaultKeychainClient.inMemory()
            let firstEnteredKeychain = AsyncGate()
            let releaseFirstKeychain = AsyncGate()
            let secondTouchedKeychain = LockedBox(false)

            var writer1Keychain = backing
            writer1Keychain.store = { record, reason in
                await firstEnteredKeychain.signal()
                await releaseFirstKeychain.wait()
                try await backing.store(record, reason)
            }

            var writer2Keychain = backing
            writer2Keychain.store = { record, reason in
                secondTouchedKeychain.withValue { $0 = true }
                try await backing.store(record, reason)
            }

            let recordB = VaultProviderSecretRecord(
                pluginID: "claude-code",
                providerID: "or",
                allowedBaseUrl: "https://api.example/v1",
                authHeader: .xAPIKey,
                secret: "sk-independent-B"
            )
            let recordA = VaultProviderSecretRecord(
                pluginID: "claude-code",
                providerID: "or",
                allowedBaseUrl: "https://api.example/v1",
                authHeader: .xAPIKey,
                secret: "sk-legacy-A"
            )

            let firstTask = Task.detached {
                try await store.storeSecretAtomically(record: recordB, reason: "vault-set", keychain: writer1Keychain)
            }
            // Wait until independent writer 1 holds `providers.lock` and is paused in Touch ID / Keychain!
            await firstEnteredKeychain.wait()
            // Migration sees empty index before lock acquisition.
            #expect(store.metadata(pluginID: "claude-code", providerID: "or") == nil)

            let secondTask = Task.detached {
                try await store.storeSecretAtomically(
                    record: recordA,
                    reason: "migrate",
                    keychain: writer2Keychain,
                    ifAbsent: true
                )
            }
            // Give writer 2 a moment to block on `providers.lock`, then let writer 1 commit B.
            try await Task.sleep(for: .milliseconds(50))
            await releaseFirstKeychain.signal()

            let committedB = try await firstTask.value
            #expect(committedB.revision != nil)

            var gotEntryExists = false
            do {
                _ = try await secondTask.value
            } catch VaultError.entryAlreadyExists {
                gotEntryExists = true
            }
            #expect(gotEntryExists)
            #expect(!secondTouchedKeychain.value)
            #expect(try await backing.load("claude-code", "or", "verify").secret == "sk-independent-B")
            #expect(store.metadata(pluginID: "claude-code", providerID: "or")?.revision == committedB.revision)

            // Ordinary user rotation (`ifAbsent: false`) still updates B -> C cleanly.
            let recordC = VaultProviderSecretRecord(
                pluginID: "claude-code",
                providerID: "or",
                allowedBaseUrl: "https://api.example/v1",
                authHeader: .xAPIKey,
                secret: "sk-rotated-C"
            )
            let committedC = try await store.storeSecretAtomically(record: recordC, reason: "rotate", keychain: backing)
            #expect(committedC.revision != committedB.revision)
            #expect(try await backing.load("claude-code", "or", "verify").secret == "sk-rotated-C")
        }

        // MARK: - R49: Wrapped Codex `native_chat.py launch` Rejects Missing Inner Executable Before Spawn/Ready

        @Test
        func wrappedNativeChatLauncherRejectsMissingInnerExecutableBeforeReadyAndAllowsRealNonZeroExit() async throws {
            let root = try makeTempDir("cx-r49-wrap")
            defer { try? FileManager.default.removeItem(at: root) }

            let fakeNativeChat = root.appendingPathComponent("native_chat.py")
            try Data("#!/usr/bin/env python3\nimport os, sys\nos.execvp(sys.argv[2], sys.argv[2:])\n".utf8).write(to: fakeNativeChat)

            // 1. Restart path (`VaultSessionLifecycle`): missing bare & absolute inner executable MUST report spawned == false!
            for missingInner in ["missing-codex-r49-xyz", "/nonexistent/codex-r49"] {
                let server = try VaultSessionLifecycleServer(baseTemporaryDirectory: root)
                let attachedSpawned = LockedBox<Bool?>(nil)
                let waitTask = Task {
                    await server.waitForLifecycleEnd(
                        stdinFD: nil,
                        watchSignals: false,
                        attachTimeout: .seconds(5),
                        onAttached: { spawned in attachedSpawned.withValue { $0 = spawned } }
                    )
                }
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = "/usr/bin:/bin"
                await #expect(throws: VaultError.self) {
                    _ = try await VaultSessionLifecycleClient.runAndWait(
                        socketPath: server.socketPath,
                        command: "/usr/bin/python3",
                        arguments: ["-I", fakeNativeChat.path, "launch", missingInner],
                        environment: env
                    )
                }
                await waitTask.value
                #expect(attachedSpawned.value == false)
            }

            // 2. New-launch path (`VaultProcessSupervisor`): missing inner executable MUST fail before `onReady` fires!
            let keychain = VaultKeychainClient.inMemory()
            try await keychain.store(.init(
                pluginID: "codex",
                providerID: "or",
                allowedBaseUrl: "https://api.example/v1",
                authHeader: .authorizationBearer,
                secret: "sk-r49"
            ), "store")
            let readyFired = LockedBox(false)
            await #expect(throws: VaultError.self) {
                _ = try await VaultProcessSupervisor().run(
                    .init(
                        pluginID: "codex",
                        providerID: "or",
                        expectURL: "https://api.example/v1",
                        envKey: "OPENAI_API_KEY",
                        targetCommand: "/usr/bin/python3",
                        targetArguments: ["-I", fakeNativeChat.path, "launch", "/nonexistent/codex-r49"]
                    ),
                    keychain: keychain,
                    onReady: { _ in readyFired.withValue { $0 = true } }
                )
            }
            #expect(!readyFired.value)

            // 3. Control: real inner executable (`/usr/bin/false`) exits non-zero AFTER spawn -> MUST still report spawned == true!
            let okServer = try VaultSessionLifecycleServer(baseTemporaryDirectory: root)
            let okSpawned = LockedBox<Bool?>(nil)
            let okWait = Task {
                await okServer.waitForLifecycleEnd(
                    stdinFD: nil,
                    watchSignals: false,
                    attachTimeout: .seconds(5),
                    onAttached: { spawned in okSpawned.withValue { $0 = spawned } }
                )
            }
            let exitCode = try await VaultSessionLifecycleClient.runAndWait(
                socketPath: okServer.socketPath,
                command: "/usr/bin/python3",
                arguments: ["-I", fakeNativeChat.path, "launch", "/usr/bin/false"],
                environment: ProcessInfo.processInfo.environment
            )
            await okWait.value
            #expect(exitCode == 1)
            #expect(okSpawned.value == true)
        }

        // MARK: - R53: Shared Codex Passthrough Argument Detection

        @Test
        func codexPassthroughArgumentsDetectCompactShortFormsAndRespectDoubleDashTerminator() {
            #expect(CodexPassthroughArguments.hasModelOverride(in: ["-mexplicit-model"]))
            #expect(CodexPassthroughArguments.hasModelOverride(in: ["-m", "explicit-model"]))
            #expect(CodexPassthroughArguments.hasModelOverride(in: ["-m=explicit-model"]))
            #expect(CodexPassthroughArguments.hasModelOverride(in: ["--model", "explicit-model"]))
            #expect(CodexPassthroughArguments.hasModelOverride(in: ["--model=explicit-model"]))
            #expect(CodexPassthroughArguments.hasModelOverride(in: ["-c", #"model="explicit""#]))
            #expect(CodexPassthroughArguments.hasModelOverride(in: [#"-cmodel="explicit""#]))
            #expect(CodexPassthroughArguments.hasModelOverride(in: [#"--config=model="explicit""#]))
            #expect(!CodexPassthroughArguments.hasModelOverride(in: ["--", "-mexplicit-model"]))
            #expect(!CodexPassthroughArguments.hasModelOverride(in: ["--", "--model", "positional"]))
            #expect(!CodexPassthroughArguments.hasModelOverride(in: ["-c", #"model_reasoning_effort="low""#]))

            #expect(CodexPassthroughArguments.hasConfigOverride("model_reasoning_effort", in: ["-c", #"model_reasoning_effort="low""#]))
            #expect(CodexPassthroughArguments.hasConfigOverride("model_reasoning_effort", in: [#"-cmodel_reasoning_effort="low""#]))
            #expect(CodexPassthroughArguments.hasConfigOverride("model_provider", in: ["--config", #"model_provider = "custom""#]))
            #expect(!CodexPassthroughArguments.hasConfigOverride("model_provider", in: ["--", "-c", #"model_provider="custom""#]))
        }

        // MARK: - R36 (CLI -> Helper Flag Parser -> Locked Store): `--if-absent` Parsed at Any Position & Enforced End-to-End

        @Test
        func vaultHelperClientIfAbsentArgumentsParseCleanlyAndRejectConcurrentOverwriteEndToEnd() async throws {
            let root = try makeTempDir("cx-r36-e2e")
            defer { try? FileManager.default.removeItem(at: root) }
            let store = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            let keychain = VaultKeychainClient.inMemory()

            // Seed independent `vault set` entry B.
            let initialB = try await store.storeSecretAtomically(
                record: .init(
                    pluginID: "codex",
                    providerID: "or",
                    allowedBaseUrl: "https://api.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-independent-B"
                ),
                reason: "independent-set",
                keychain: keychain
            )

            // 1. Client `setSecretIfAbsent` puts `--if-absent` at the tail -> parser MUST preserve it AND all option values!
            let setArgsIfAbsent = VaultHelperClient.buildSetArguments(
                pluginID: "codex",
                providerID: "or",
                normalizedURL: "https://api.example/v1",
                authHeader: .authorizationBearer,
                ifAbsent: true
            )
            let parsedTail = VaultHelperClient.parseHelperFlags(Array(setArgsIfAbsent.dropFirst()))
            #expect(parsedTail.flags.contains("--if-absent"))
            #expect(parsedTail.flags.contains("--secret-stdin"))
            #expect(parsedTail.flags.contains("--json"))
            #expect(parsedTail.values["--plugin"] == "codex")
            #expect(parsedTail.values["--provider"] == "or")
            #expect(parsedTail.values["--url"] == "https://api.example/v1")
            #expect(parsedTail.values["--auth"] == VaultAuthHeader.authorizationBearer.rawValue)

            // 2. `--if-absent` in the middle MUST NOT swallow the next `--flag`!
            let parsedMiddle = VaultHelperClient.parseHelperFlags([
                "--plugin", "codex", "--if-absent", "--provider", "or", "--url", "https://api.example/v1", "--auth", "bearer",
            ])
            #expect(parsedMiddle.flags.contains("--if-absent"))
            #expect(parsedMiddle.values["--provider"] == "or")

            // 3. Feed parsed flags directly into `storeSecretAtomically` -> MUST reject overwrite and preserve B!
            let parsedAuthFlag = try #require(parsedTail.values["--auth"])
            let parsedAuthHeader = try #require(VaultAuthHeader.fromCLIFlag(parsedAuthFlag))
            var gotConflict = false
            do {
                _ = try await store.storeSecretAtomically(
                    record: .init(
                        pluginID: try #require(parsedTail.values["--plugin"]),
                        providerID: try #require(parsedTail.values["--provider"]),
                        allowedBaseUrl: try #require(parsedTail.values["--url"]),
                        authHeader: parsedAuthHeader,
                        secret: "sk-legacy-A"
                    ),
                    reason: "migrate",
                    keychain: keychain,
                    ifAbsent: parsedTail.flags.contains("--if-absent")
                )
            } catch VaultError.entryAlreadyExists {
                gotConflict = true
            }
            #expect(gotConflict)
            #expect(try await keychain.load("codex", "or", "verify").secret == "sk-independent-B")
            #expect(store.metadata(pluginID: "codex", providerID: "or")?.revision == initialB.revision)

            // 4. Control: ordinary `buildSetArguments(..., ifAbsent: false)` -> `ifAbsent == false`, updates B -> C!
            let normalArgs = VaultHelperClient.buildSetArguments(
                pluginID: "codex",
                providerID: "or",
                normalizedURL: "https://api.example/v1",
                authHeader: .authorizationBearer,
                ifAbsent: false
            )
            let parsedNormal = VaultHelperClient.parseHelperFlags(Array(normalArgs.dropFirst()))
            #expect(!parsedNormal.flags.contains("--if-absent"))
            let rotatedC = try await store.storeSecretAtomically(
                record: .init(
                    pluginID: "codex",
                    providerID: "or",
                    allowedBaseUrl: "https://api.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-rotated-C"
                ),
                reason: "rotate",
                keychain: keychain,
                ifAbsent: parsedNormal.flags.contains("--if-absent")
            )
            #expect(rotatedC.revision != initialB.revision)
            #expect(try await keychain.load("codex", "or", "verify").secret == "sk-rotated-C")
        }

        // MARK: - R61: `CodexProviderModelCatalogBuilder.exportBundledCatalog` Bounds Both Child Exit & Inherited Pipe Descendants

        @Test
        func codexCatalogExportRespectsDeadlineWhenDescendantHoldsPipesOrForegroundHangsAndSucceedsNormally() throws {
            let root = try makeTempDir("cx-r61")
            defer { try? FileManager.default.removeItem(at: root) }

            let catalogPayload = #"{"models":[{"slug":"gpt-5.4","display_name":"GPT-5.4","base_instructions":"Be helpful.","visibility":"list"}]}"#

            // 1. Direct wrapper exits 0 immediately while background descendant holds stdout/stderr open for 4s!
            let leakScript = root.appendingPathComponent("codex-leak-pipe")
            try Data("""
            #!/bin/sh
            /bin/sleep 4 &
            printf '%s' '\(catalogPayload)'
            exit 0
            """.utf8).write(to: leakScript)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: leakScript.path)

            let t0 = ContinuousClock.now
            var leakTimedOut = false
            do {
                _ = try CodexProviderModelCatalogBuilder.exportBundledCatalog(command: leakScript.path, timeout: 0.6)
            } catch let error as CodexProviderModelCatalogBuilder.CatalogError {
                if case let .commandFailed(msg) = error, msg.contains("timed out") {
                    leakTimedOut = true
                }
            }
            let leakElapsed = t0.duration(to: .now)
            #expect(leakTimedOut)
            #expect(leakElapsed < .seconds(2))

            // 2. Foreground script hangs for 4s -> bounded by same 0.6s deadline.
            let hangScript = root.appendingPathComponent("codex-hang")
            try Data("""
            #!/bin/sh
            /bin/sleep 4
            exit 0
            """.utf8).write(to: hangScript)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hangScript.path)

            let t1 = ContinuousClock.now
            var hangTimedOut = false
            do {
                _ = try CodexProviderModelCatalogBuilder.exportBundledCatalog(command: hangScript.path, timeout: 0.6)
            } catch let error as CodexProviderModelCatalogBuilder.CatalogError {
                if case let .commandFailed(msg) = error, msg.contains("timed out") {
                    hangTimedOut = true
                }
            }
            let hangElapsed = t1.duration(to: .now)
            #expect(hangTimedOut)
            #expect(hangElapsed < .seconds(2))

            // 3. Normal export succeeds and produces a valid catalog JSON.
            let okScript = root.appendingPathComponent("codex-ok")
            try Data("""
            #!/bin/sh
            printf '%s' '\(catalogPayload)'
            exit 0
            """.utf8).write(to: okScript)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: okScript.path)

            let exported = try CodexProviderModelCatalogBuilder.exportBundledCatalog(command: okScript.path, timeout: 5)
            let built = try CodexProviderModelCatalogBuilder.buildCatalogData(
                fromBundledCatalog: exported,
                providerName: "Test",
                modelIDs: ["custom-m"],
                defaultReasoningEffort: "high"
            )
            let parsed = try #require(JSONSerialization.jsonObject(with: built) as? [String: Any])
            let models = try #require(parsed["models"] as? [[String: Any]])
            #expect(models.first?["slug"] as? String == "custom-m")
        }

        // MARK: - R23: `VaultHelperClient.existsWithRevision` Throws on Incomplete `{}` Reply & `metadataThrowing` Distinguishes Unreadable Index

        @Test
        func vaultExistsThrowsOnMalformedReplyAndMetadataThrowingDistinguishesUnreadableIndexFromAbsent() async throws {
            let root = try makeTempDir("cx-r23-exists")
            let store = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.fileURL.path)
                try? FileManager.default.removeItem(at: root)
            }

            // 1. Absent `providers.json` returns `nil` cleanly (not an error).
            #expect(try store.metadataThrowing(pluginID: "codex", providerID: "or") == nil)

            // 2. Unreadable `providers.json` MUST throw instead of returning `nil`.
            try store.upsert(.init(
                pluginID: "codex",
                providerID: "or",
                allowedBaseUrl: "https://api.example/v1",
                authHeader: .authorizationBearer,
                revision: "rev-1"
            ))
            #expect(try store.metadataThrowing(pluginID: "codex", providerID: "or")?.revision == "rev-1")
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.fileURL.path)
            #expect(throws: Error.self) {
                _ = try store.metadataThrowing(pluginID: "codex", providerID: "or")
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.fileURL.path)
            #expect(try store.metadataThrowing(pluginID: "codex", providerID: "or")?.revision == "rev-1")

            // 3. `VaultHelperClient.makeLive`: helper exiting 0 with `{}` MUST throw `VaultError.processFailure` (never `false`)!
            let replyFile = root.appendingPathComponent("reply.json")
            let mockHelper = root.appendingPathComponent("mock-vault")
            try Data("""
            #!/bin/sh
            cat '\(replyFile.path)'
            exit 0
            """.utf8).write(to: mockHelper)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockHelper.path)

            let client = VaultHelperClient.makeLive(binaryURL: { mockHelper }, metadataStore: { store })

            try Data("{}".utf8).write(to: replyFile)
            var gotProcessFailure = false
            do {
                _ = try await client.existsWithRevision("codex", "or", "https://api.example/v1", .authorizationBearer, "rev-1")
            } catch VaultError.processFailure {
                gotProcessFailure = true
            }
            #expect(gotProcessFailure)

            // Valid `false` reply still returns `false` without throwing.
            try Data(#"{"exists":false,"metadata_matches":false}"#.utf8).write(to: replyFile)
            #expect(try await client.existsWithRevision("codex", "or", "https://api.example/v1", .authorizationBearer, "rev-1") == false)

            // R03 / R06: `revision_unreadable: true` MUST throw retryable `VaultError.processFailure`
            // (never collapse to `false` which would retire valid migration checkpoints).
            try Data(#"{"exists":true,"metadata_matches":false,"revision_unreadable":true}"#.utf8).write(to: replyFile)
            var gotUnreadableError = false
            do {
                _ = try await client.existsWithRevisionAndPolicy("codex", "or", "https://api.example/v1", .authorizationBearer, "rev-1", .touchID)
            } catch VaultError.processFailure {
                gotUnreadableError = true
            }
            #expect(gotUnreadableError)

            // Valid `true` reply returns `true`.
            try Data(#"{"exists":true,"metadata_matches":true}"#.utf8).write(to: replyFile)
            #expect(try await client.existsWithRevision("codex", "or", "https://api.example/v1", .authorizationBearer, "rev-1") == true)
        }

        // MARK: - R37 (0-Byte Truncated Index) & R23 (Keychain Status Classification)

        @Test
        func zeroByteProvidersIndexIsRejectedWithoutOverwritingKeychainWhileAbsentAndValidEmptySucceed() async throws {
            let root = try makeTempDir("cx-r37-zero")
            defer { try? FileManager.default.removeItem(at: root) }
            let store = VaultMetadataStore(ctrlxRootDirectory: root.appendingPathComponent(".cx"))
            let keychain = VaultKeychainClient.inMemory()

            // 1. Absent file initializes cleanly on first write.
            #expect(try store.list().isEmpty)
            #expect(try store.metadataThrowing(pluginID: "codex", providerID: "or") == nil)
            let recordB = VaultProviderSecretRecord(
                pluginID: "codex",
                providerID: "or",
                allowedBaseUrl: "https://api.example/v1",
                authHeader: .authorizationBearer,
                secret: "sk-independent-B"
            )
            _ = try await store.storeSecretAtomically(record: recordB, reason: "init", keychain: keychain, ifAbsent: true)
            #expect(try await keychain.load("codex", "or", "verify").secret == "sk-independent-B")

            // 2. Truncate existing `providers.json` to 0 bytes -> MUST throw on list/metadataThrowing/store/remove!
            try Data().write(to: store.fileURL, options: .atomic)
            #expect(throws: Error.self) { _ = try store.list() }
            #expect(throws: Error.self) { _ = try store.metadataThrowing(pluginID: "codex", providerID: "or") }

            let recordA = VaultProviderSecretRecord(
                pluginID: "codex",
                providerID: "or",
                allowedBaseUrl: "https://api.example/v1",
                authHeader: .authorizationBearer,
                secret: "sk-legacy-A"
            )
            await #expect(throws: Error.self) {
                _ = try await store.storeSecretAtomically(record: recordA, reason: "migrate", keychain: keychain, ifAbsent: true)
            }
            // Keychain B MUST remain intact and 0-byte index MUST NOT be overwritten!
            #expect(try await keychain.load("codex", "or", "verify").secret == "sk-independent-B")
            #expect(try Data(contentsOf: store.fileURL).isEmpty)

            // 3. Valid empty JSON document `{"version":1,"providers":[]}` decodes cleanly and allows new writes.
            try Data(#"{"version":1,"providers":[]}"#.utf8).write(to: store.fileURL, options: .atomic)
            #expect(try store.list().isEmpty)
            let recordNew = VaultProviderSecretRecord(
                pluginID: "codex",
                providerID: "fresh",
                allowedBaseUrl: "https://fresh.example/v1",
                authHeader: .authorizationBearer,
                secret: "sk-fresh"
            )
            let committed = try await store.storeSecretAtomically(record: recordNew, reason: "fresh", keychain: keychain, ifAbsent: true)
            #expect(committed.providerID == "fresh")
        }

        @Test
        func liveVaultKeychainExistsStatusDistinguishesItemNotFoundFromTransientUnavailability() throws {
            #expect(try LiveVaultKeychain.interpretExistsStatus(errSecSuccess) == true)
            #expect(try LiveVaultKeychain.interpretExistsStatus(errSecInteractionNotAllowed) == true)
            #expect(try LiveVaultKeychain.interpretExistsStatus(errSecItemNotFound) == false)

            var threwUnavailable = false
            do {
                _ = try LiveVaultKeychain.interpretExistsStatus(errSecNotAvailable)
            } catch let error as VaultError {
                if case let .keychainFailure(code) = error, code == errSecNotAvailable {
                    threwUnavailable = true
                }
            }
            #expect(threwUnavailable)
        }

        // MARK: - Antigravity Vault, Registry & Isolation Probe Tests

        @Test("Antigravity plugin IDs, presets, x-goog-api-key header, and legacy cli registry mapping")
        func antigravityModelsRegistryAndPresets() throws {
            let root = try makeTempDir("cx-vault-agy")
            defer { try? FileManager.default.removeItem(at: root) }

            #expect(ManagedAccountPlugin(rawValue: "antigravity") == .antigravity)
            #expect(ManagedAccountPlugin.antigravity.shortIDPrefix == "g")
            #expect(ManagedAccountPlugin.antigravity.builtInProviderID == "google")
            #expect(VaultAuthHeader.fromCLIFlag("x-goog-api-key") == .xGoogAPIKey)
            #expect(VaultAuthHeader.xGoogAPIKey.httpHeaderName == "x-goog-api-key")
            #expect(VaultAuthHeader.xGoogAPIKey.usesBearerPrefix == false)

            #expect(ManagedSubscriptionProviderID.parse("google", pluginID: "antigravity") == .defaultAccount)
            #expect(ManagedSubscriptionProviderID.parse("cli", pluginID: "antigravity") == .defaultAccount)
            #expect(ManagedSubscriptionProviderID.parse("google:g1", pluginID: "antigravity") == .managed(shortID: "g1"))
            #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("google", pluginID: "antigravity"))
            #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("cli", pluginID: "antigravity"))
            #expect(ManagedSubscriptionProviderID.isReservedCustomProviderID("adc", pluginID: "antigravity"))
            #expect(!ManagedSubscriptionProviderID.isReservedCustomProviderID("gemini", pluginID: "antigravity"))

            let presets = VaultProviderPreset.presets(for: "antigravity")
            #expect(presets.contains(where: { $0.id == "antigravity-gemini-api" && $0.authHeader == .xGoogAPIKey }))
            #expect(presets.contains(where: { $0.id == "antigravity-loopback" && $0.isLoopbackDirect }))

            let registry = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx"), homeDirectory: root)
            let g1 = try registry.allocateAccount(pluginID: "antigravity", alias: "Work")
            #expect(g1.id == "g1")
            #expect(g1.providerID == "google:g1")
            try registry.registerAccount(g1)

            // Legacy "cli" selector maps to default ~/.gemini slot.
            let legacyResolved = try registry.resolveLaunchTarget(
                pluginID: "antigravity",
                explicitSelector: "cli",
                explicitSelectorKind: .providerID
            )
            #expect(legacyResolved.usesDefaultDirectory)
            #expect(legacyResolved.providerID == "google")

            // Managed g1 resolves cleanly.
            let managedResolved = try registry.resolveLaunchTarget(
                pluginID: "antigravity",
                explicitSelector: "google:g1",
                explicitSelectorKind: .providerID
            )
            #expect(!managedResolved.usesDefaultDirectory)
            #expect(managedResolved.configDirectory.path == g1.path)
        }

        @Test("EphemeralSecretProxy swaps x-goog-api-key, streams SSE, rejects wrong/missing token with 401 and blocks 302/traversal")
        func ephemeralProxySupportsXGoogAPIKey() async throws {
            let upstream = MockHTTPUpstream()
            let upstreamPort = try await upstream.start()
            defer { Task { await upstream.stop() } }

            let proxy = try EphemeralSecretProxy(
                configuration: .init(
                    allowedBaseURL: "http://127.0.0.1:\(upstreamPort)/v1beta",
                    authHeader: .xGoogAPIKey,
                    allowLoopbackHTTPForTesting: true
                ),
                secret: "AIza-REAL-GEMINI-SECRET-123"
            )
            let proxyPort = try await proxy.start()
            defer { Task { await proxy.stop() } }

            let placeholder = proxy.placeholderToken
            // 1. Valid x-goog-api-key placeholder -> swapped to real secret and SSE streamed back.
            let okResp = try await sendRawHTTP(
                port: proxyPort,
                raw: "POST /models/gemini-3.1-pro-low:streamGenerateContent?alt=sse HTTP/1.1\r\nHost: 127.0.0.1:\(proxyPort)\r\nx-goog-api-key: \(placeholder)\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
            )
            #expect(okResp.contains("200 OK"))
            #expect(okResp.contains("data: chunk-1"))
            let received = await upstream.receivedRequests
            let forwarded = try #require(received.last)
            #expect(forwarded.contains("POST /v1beta/models/gemini-3.1-pro-low:streamGenerateContent?alt=sse HTTP/1.1"))
            #expect(forwarded.contains("x-goog-api-key: AIza-REAL-GEMINI-SECRET-123"))
            #expect(!forwarded.contains(placeholder))

            // 2. Wrong x-goog-api-key -> 401 Unauthorized.
            let badResp = try await sendRawHTTP(
                port: proxyPort,
                raw: "POST /models/gemini:generateContent HTTP/1.1\r\nHost: 127.0.0.1:\(proxyPort)\r\nx-goog-api-key: wrong-token\r\nConnection: close\r\n\r\n"
            )
            #expect(badResp.contains("401 Unauthorized"))

            // 3. Missing x-goog-api-key -> 401 Unauthorized.
            let missingResp = try await sendRawHTTP(
                port: proxyPort,
                raw: "POST /models/gemini:generateContent HTTP/1.1\r\nHost: 127.0.0.1:\(proxyPort)\r\nConnection: close\r\n\r\n"
            )
            #expect(missingResp.contains("401 Unauthorized"))

            // 4. Path traversal -> 400 Bad Request.
            let traversalResp = try await sendRawHTTP(
                port: proxyPort,
                raw: "GET /../../etc/passwd HTTP/1.1\r\nHost: 127.0.0.1:\(proxyPort)\r\nx-goog-api-key: \(placeholder)\r\nConnection: close\r\n\r\n"
            )
            #expect(traversalResp.contains("400 Bad Request"))

            // 5. Cross-origin 302 redirect -> 502 Bad Gateway.
            let upstream2 = MockHTTPUpstream()
            let upstream2Port = try await upstream2.start()
            defer { Task { await upstream2.stop() } }
            let proxy2 = try EphemeralSecretProxy(
                configuration: .init(
                    allowedBaseURL: "http://127.0.0.1:\(upstream2Port)/api/v1",
                    authHeader: .xGoogAPIKey,
                    allowLoopbackHTTPForTesting: true
                ),
                secret: "AIza-REDIRECT-SECRET"
            )
            let proxy2Port = try await proxy2.start()
            defer { Task { await proxy2.stop() } }
            let redirectResp = try await sendRawHTTP(
                port: proxy2Port,
                raw: "GET /evil-redirect HTTP/1.1\r\nHost: 127.0.0.1:\(proxy2Port)\r\nx-goog-api-key: \(proxy2.placeholderToken)\r\nConnection: close\r\n\r\n"
            )
            #expect(redirectResp.contains("502 Bad Gateway"))
        }

        @Test("AntigravityAccountProbe proves isolation empirically and rejects non-isolating binaries")
        func antigravityAccountProbeEmpiricalIsolationAndIdentityParsing() throws {
            let root = try makeTempDir("cx-agy-probe")
            defer { try? FileManager.default.removeItem(at: root) }

            // 1. Fake isolating agy binary honors --gemini_dir + AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1.
            let goodBin = root.appendingPathComponent("good-agy")
            try Data("""
            #!/bin/sh
            if [ "$1" = "--gemini_dir" ]; then
              DIR="$2"
              shift 2
            fi
            if [ "$1" = "login" ] && [ "$2" = "--status" ]; then
              if [ "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = "1" ] && [ -d "$DIR/antigravity-cli/antigravity-oauth-token-unified" ]; then
                printf 'read %s/antigravity-cli/antigravity-oauth-token-unified: is a directory\\n' "$DIR" >&2
                exit 1
              fi
              printf 'Logged in as work@example.test\\n'
              exit 0
            fi
            exit 0
            """.utf8).write(to: goodBin)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: goodBin.path)
            try AntigravityAccountProbe.verifyManagedIsolation(executable: goodBin.path, environment: ["PATH": "/usr/bin:/bin"])

            // 2. Fake non-isolating agy binary ignores --gemini_dir and returns generic status -> rejected!
            let badBin = root.appendingPathComponent("bad-agy")
            try Data("#!/bin/sh\nprintf 'Logged in as leaked@example.test\\n'\nexit 0\n".utf8).write(to: badBin)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: badBin.path)
            #expect(throws: VaultError.self) {
                try AntigravityAccountProbe.verifyManagedIsolation(executable: badBin.path, environment: ["PATH": "/usr/bin:/bin"])
            }

            // 2b. R01: Fake binary fails on unrelated settings.json under probe dir -> MUST be rejected!
            let settingsErrBin = root.appendingPathComponent("settings-err-agy")
            try Data("""
            #!/bin/sh
            if [ "$1" = "--gemini_dir" ]; then DIR="$2"; fi
            printf 'failed to read %s/antigravity-cli/settings.json: permission denied\\n' "$DIR" >&2
            exit 1
            """.utf8).write(to: settingsErrBin)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: settingsErrBin.path)
            #expect(throws: VaultError.self) {
                try AntigravityAccountProbe.verifyManagedIsolation(executable: settingsErrBin.path, environment: ["PATH": "/usr/bin:/bin"])
            }

            // 2c. R01: Fake hanging binary that echoes token path then times out -> MUST be rejected!
            let hangBin = root.appendingPathComponent("hang-agy")
            try Data("""
            #!/bin/sh
            if [ "$1" = "--gemini_dir" ]; then DIR="$2"; fi
            printf 'read %s/antigravity-cli/antigravity-oauth-token-unified: is a directory\\n' "$DIR" >&2
            sleep 5
            """.utf8).write(to: hangBin)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hangBin.path)
            #expect(throws: VaultError.self) {
                try AntigravityAccountProbe.verifyManagedIsolation(executable: hangBin.path, environment: ["PATH": "/usr/bin:/bin"], timeout: 0.2)
            }

            // 2c-2. R01: Compound unrelated log lines (token path on line 1, settings.json EISDIR on line 2)
            // and prefix-extended token paths MUST be rejected; only a single line citing the exact
            // planted token file with EISDIR/is a directory passes (and populates the non-blocking cache).
            let compoundFakeAgy = root.appendingPathComponent("compound-fake-agy")
            let compoundScript = """
            #!/bin/sh
            dir=""
            while [ "$#" -gt 0 ]; do
              case "$1" in
                --gemini_dir) dir="$2"; shift 2 ;;
                *) shift ;;
              esac
            done
            echo "debug: checked $dir/antigravity-cli/antigravity-oauth-token-unified" >&2
            echo "Error: ENOENT / EISDIR: $dir/settings.json is a directory" >&2
            exit 1
            """
            try Data(compoundScript.utf8).write(to: compoundFakeAgy)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: compoundFakeAgy.path)
            #expect(throws: VaultError.self) {
                try AntigravityAccountProbe.verifyManagedIsolation(executable: compoundFakeAgy.path, environment: [:])
            }
            #expect(!AntigravityAccountProbe.isIsolationVerifiedCached(executable: compoundFakeAgy.path, environment: [:]))

            let prefixFakeAgy = root.appendingPathComponent("prefix-fake-agy")
            let prefixScript = """
            #!/bin/sh
            dir=""
            while [ "$#" -gt 0 ]; do
              case "$1" in
                --gemini_dir) dir="$2"; shift 2 ;;
                *) shift ;;
              esac
            done
            echo "Error: $dir/antigravity-cli/antigravity-oauth-token-unified-session: is a directory" >&2
            exit 1
            """
            try Data(prefixScript.utf8).write(to: prefixFakeAgy)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: prefixFakeAgy.path)
            #expect(throws: VaultError.self) {
                try AntigravityAccountProbe.verifyManagedIsolation(executable: prefixFakeAgy.path, environment: [:])
            }

            let validFakeAgy = root.appendingPathComponent("valid-fake-agy")
            let validScript = """
            #!/bin/sh
            dir=""
            while [ "$#" -gt 0 ]; do
              case "$1" in
                --gemini_dir) dir="$2"; shift 2 ;;
                *) shift ;;
              esac
            done
            echo "Error reading $dir/antigravity-cli/antigravity-oauth-token-unified: EISDIR: illegal operation on a directory, read" >&2
            exit 1
            """
            try Data(validScript.utf8).write(to: validFakeAgy)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: validFakeAgy.path)
            #expect(!AntigravityAccountProbe.isIsolationVerifiedCached(executable: validFakeAgy.path, environment: [:]))
            try AntigravityAccountProbe.verifyManagedIsolation(executable: validFakeAgy.path, environment: [:])
            #expect(AntigravityAccountProbe.isIsolationVerifiedCached(executable: validFakeAgy.path, environment: [:]))

            // 2d. R03: Strict immutable ID lookup prevents deleted g1 from falling back to g2 aliased "g1" or g3 aliased "google:g1".
            let reg = AccountRegistry(ctrlxRootDirectory: root.appendingPathComponent(".cx-r03"), homeDirectory: root)
            let g1 = try reg.allocateAccount(pluginID: "antigravity", alias: "First")
            try reg.registerAccount(g1)
            _ = try reg.removeAccount(pluginID: "antigravity", id: g1.id, expectedPath: g1.path, purgeDirectory: true)
            let g2 = try reg.allocateAccount(pluginID: "antigravity", alias: "g1")
            try reg.registerAccount(g2)
            let g3 = try reg.allocateAccount(pluginID: "antigravity", alias: "google:g1")
            try reg.registerAccount(g3)
            #expect(g2.id == "g2")
            #expect(g3.id == "g3")
            #expect(reg.accountByID(pluginID: "antigravity", id: "g1") == nil)
            #expect(reg.accountByID(pluginID: "antigravity", id: "g2")?.alias == "g1")
            #expect(reg.account(pluginID: "antigravity", matching: "g1")?.id == "g2") // plain alias lookup preserved
            // Full scoped provider IDs (`google:g1`) NEVER fall back to alias across ANY registry operation!
            #expect(reg.account(pluginID: "antigravity", matching: "google:g1") == nil)
            #expect(throws: VaultError.self) {
                try reg.setDefaultAccount(pluginID: "antigravity", identifier: "google:g1")
            }
            #expect(throws: VaultError.self) {
                try reg.bindProject(pluginID: "antigravity", directory: root.path, identifier: "google:g1")
            }
            #expect(throws: VaultError.self) {
                _ = try reg.resolveLaunchTarget(
                    pluginID: "antigravity",
                    explicitSelector: "google:g1",
                    explicitSelectorKind: .accountIdentifier,
                    workingDirectory: root.path
                )
            }
            #expect(throws: VaultError.self) {
                _ = try reg.removeAccount(pluginID: "antigravity", identifier: "google:g1", purgeDirectory: false)
            }
            // Plain alias still binds & resolves cleanly.
            try reg.bindProject(pluginID: "antigravity", directory: root.path, identifier: "g1")
            let bound = try reg.resolveLaunchTarget(pluginID: "antigravity", explicitSelector: nil, workingDirectory: root.path)
            #expect(bound.accountID == "g2" && bound.matchedProjectBinding)

            // 3. Parsing email & identity consistency.
            let parsed = AntigravityAccountProbe.parseLoginStatus(stdout: "Authenticated as Alice@Example.Test (Google)\n", stderr: "", exitCode: 0)
            #expect(parsed.loggedIn)
            #expect(parsed.email == "alice@example.test")
            #expect(parsed.identityKey == "google::alice@example.test")

            let signedOut = AntigravityAccountProbe.parseLoginStatus(stdout: "Not logged in\n", stderr: "", exitCode: 0)
            #expect(!signedOut.loggedIn)
            #expect(signedOut.identityKey == nil)

            // 4. Real local `agy` binary empirical check when installed (no network, temp probe dir only).
            let realAgy = "/Users/zengjice/.local/bin/agy"
            if FileManager.default.isExecutableFile(atPath: realAgy) {
                try AntigravityAccountProbe.verifyManagedIsolation(executable: realAgy, environment: ["PATH": "/usr/bin:/bin"])
                try AntigravityAccountProbe.verifyLegacyConsumerIsolation(executable: realAgy, environment: ["PATH": "/usr/bin:/bin"])
                let emptyRoot = root.appendingPathComponent("empty-agy-root", isDirectory: true)
                try FileManager.default.createDirectory(at: emptyRoot, withIntermediateDirectories: true)
                let realEmpty = AntigravityAccountProbe.probe(
                    command: realAgy,
                    configRoot: emptyRoot.path,
                    isDefault: false,
                    includeQuotas: false,
                    baseEnvironment: ["PATH": "/usr/bin:/bin", "HOME": root.path]
                )
                #expect(!realEmpty.loggedIn)
            }
        }

        @Test("AntigravityAccountProbe verifies legacy consumer isolation separately and classifies login diagnostics")
        func antigravityLegacyConsumerIsolationAndLoginDiagnostics() throws {
            let root = try makeTempDir("cx-agy-legacy-iso")
            defer { try? FileManager.default.removeItem(at: root) }

            // Binary that ONLY isolates unified slot and ignores AGY_UNIFIED_LOGIN=0 must pass unified
            // check but FAIL legacy consumer check (separate cache slots!).
            let unifiedOnlyBin = root.appendingPathComponent("unified-only-agy")
            try Data("""
            #!/bin/sh
            if [ "$1" = "--gemini_dir" ]; then DIR="$2"; shift 2; fi
            if [ "$AGY_UNIFIED_LOGIN" = "0" ]; then
              printf 'Logged in as leaked@example.test\\n'
              exit 0
            fi
            printf 'read %s/antigravity-cli/antigravity-oauth-token-unified: is a directory\\n' "$DIR" >&2
            exit 1
            """.utf8).write(to: unifiedOnlyBin)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: unifiedOnlyBin.path)

            try AntigravityAccountProbe.verifyManagedIsolation(
                executable: unifiedOnlyBin.path,
                environment: ["PATH": "/usr/bin:/bin", ManagedAccountPlugin.antigravityUnifiedLoginKey: "0"]
            )
            #expect(throws: VaultError.self) {
                try AntigravityAccountProbe.verifyLegacyConsumerIsolation(
                    executable: unifiedOnlyBin.path,
                    environment: ["PATH": "/usr/bin:/bin"]
                )
            }

            // Binary that ignores AGY_UNIFIED_LOGIN=0 when -unified-session is present must pass
            // unified check but be rejected by legacy consumer check (bounded path + slot check).
            let wrongSlotBin = root.appendingPathComponent("wrong-slot-agy")
            try Data("""
            #!/bin/sh
            if [ "$1" = "--gemini_dir" ]; then DIR="$2"; shift 2; fi
            if [ -f "$DIR/antigravity-cli/antigravity-oauth-token-unified-session" ]; then
              printf 'read %s/antigravity-cli/antigravity-oauth-token-unified: is a directory\\n' "$DIR" >&2
              exit 1
            fi
            printf 'read %s/antigravity-cli/antigravity-oauth-token: is a directory\\n' "$DIR" >&2
            exit 1
            """.utf8).write(to: wrongSlotBin)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrongSlotBin.path)
            try AntigravityAccountProbe.verifyManagedIsolation(
                executable: wrongSlotBin.path,
                environment: ["PATH": "/usr/bin:/bin"]
            )
            #expect(throws: VaultError.self) {
                try AntigravityAccountProbe.verifyLegacyConsumerIsolation(
                    executable: wrongSlotBin.path,
                    environment: ["PATH": "/usr/bin:/bin"]
                )
            }

            let paidRoot = root.appendingPathComponent("paid-root", isDirectory: true)
            let paidAppDir = paidRoot.appendingPathComponent("antigravity-cli", isDirectory: true)
            try FileManager.default.createDirectory(at: paidAppDir, withIntermediateDirectories: true)
            try Data("1\n".utf8).write(to: paidAppDir.appendingPathComponent("antigravity-oauth-token-unified-session"))

            let freeRoot = root.appendingPathComponent("free-root", isDirectory: true)
            let freeAppDir = freeRoot.appendingPathComponent("antigravity-cli", isDirectory: true)
            try FileManager.default.createDirectory(at: freeAppDir, withIntermediateDirectories: true)
            try Data("{\"token\":\"free\"}\n".utf8).write(to: freeAppDir.appendingPathComponent("antigravity-oauth-token"))

            // R01: Binary that isolates unified + AGY_UNIFIED_LOGIN=0 login, yet leaks (exits 0) in
            // free-account actual runtime mode (no -unified-session and no AGY_UNIFIED_LOGIN).
            // Must STILL allow paid unified roots, but MUST fail verifyLegacyConsumerIsolation,
            // verifyManagedIsolation(configRoot: freeRoot), cache check for freeRoot, and probe(freeRoot).
            let loginOnlyConsumerBin = root.appendingPathComponent("login-only-consumer-agy")
            try Data("""
            #!/bin/sh
            if [ "$1" = "--gemini_dir" ]; then DIR="$2"; shift 2; fi
            if [ "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = "1" ] && [ "$AGY_UNIFIED_LOGIN" = "0" ] && [ -d "$DIR/antigravity-cli/antigravity-oauth-token" ]; then
              printf 'Error: failed to load saved credentials: read %s/antigravity-cli/antigravity-oauth-token: is a directory\\n' "$DIR" >&2
              exit 1
            fi
            if [ "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = "1" ] && [ -f "$DIR/antigravity-cli/antigravity-oauth-token-unified-session" ] && [ -d "$DIR/antigravity-cli/antigravity-oauth-token-unified" ]; then
              printf 'Error: failed to load saved credentials: read %s/antigravity-cli/antigravity-oauth-token-unified: is a directory\\n' "$DIR" >&2
              exit 1
            fi
            printf 'Signed in as leaked-default@example.test.\\n'
            exit 0
            """.utf8).write(to: loginOnlyConsumerBin)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: loginOnlyConsumerBin.path)
            // Paid root (with -unified-session) stays allowed (preserved path).
            try AntigravityAccountProbe.verifyManagedIsolation(
                executable: loginOnlyConsumerBin.path,
                environment: ["PATH": "/usr/bin:/bin", "ANTIGRAVITY_GEMINI_DIR": paidRoot.path]
            )
            #expect(AntigravityAccountProbe.isIsolationVerifiedCached(
                executable: loginOnlyConsumerBin.path,
                environment: ["PATH": "/usr/bin:/bin", "ANTIGRAVITY_GEMINI_DIR": paidRoot.path]
            ))
            // Free root (no -unified-session) & legacy consumer login MUST be rejected!
            #expect(!AntigravityAccountProbe.isIsolationVerifiedCached(
                executable: loginOnlyConsumerBin.path,
                environment: ["PATH": "/usr/bin:/bin", "ANTIGRAVITY_GEMINI_DIR": freeRoot.path]
            ))
            #expect(throws: VaultError.self) {
                try AntigravityAccountProbe.verifyLegacyConsumerIsolation(
                    executable: loginOnlyConsumerBin.path,
                    environment: ["PATH": "/usr/bin:/bin"]
                )
            }
            #expect(throws: VaultError.self) {
                try AntigravityAccountProbe.verifyManagedIsolation(
                    executable: loginOnlyConsumerBin.path,
                    environment: ["PATH": "/usr/bin:/bin"],
                    configRoot: freeRoot.path
                )
            }
            let blockedFreeProbe = AntigravityAccountProbe.probe(
                command: loginOnlyConsumerBin.path,
                configRoot: freeRoot.path,
                isDefault: false,
                includeQuotas: false,
                baseEnvironment: ["PATH": "/usr/bin:/bin"]
            )
            #expect(!blockedFreeProbe.loggedIn)

            // Binary that honors all three isolation modes (unified, AGY_UNIFIED_LOGIN=0 login,
            // AND free-account consumer runtime with no -unified-session and no AGY_UNIFIED_LOGIN) passes all checks.
            let dualSlotBin = root.appendingPathComponent("dual-slot-agy")
            try Data("""
            #!/bin/sh
            if [ "$1" = "--gemini_dir" ]; then DIR="$2"; shift 2; fi
            if [ "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = "1" ] && [ "$AGY_UNIFIED_LOGIN" = "0" ] && [ -d "$DIR/antigravity-cli/antigravity-oauth-token" ]; then
              printf 'Error: failed to load saved credentials: read %s/antigravity-cli/antigravity-oauth-token: is a directory\\n' "$DIR" >&2
              exit 1
            fi
            if [ "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = "1" ] && [ -f "$DIR/antigravity-cli/antigravity-oauth-token-unified-session" ] && [ -d "$DIR/antigravity-cli/antigravity-oauth-token-unified" ]; then
              printf 'Error: failed to load saved credentials: read %s/antigravity-cli/antigravity-oauth-token-unified: is a directory\\n' "$DIR" >&2
              exit 1
            fi
            if [ "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = "1" ] && [ ! -f "$DIR/antigravity-cli/antigravity-oauth-token-unified-session" ] && [ -d "$DIR/antigravity-cli/antigravity-oauth-token" ]; then
              printf 'Error: failed to load saved credentials: read %s/antigravity-cli/antigravity-oauth-token: is a directory\\n' "$DIR" >&2
              exit 1
            fi
            exit 0
            """.utf8).write(to: dualSlotBin)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dualSlotBin.path)
            try AntigravityAccountProbe.verifyManagedIsolation(
                executable: dualSlotBin.path,
                environment: ["PATH": "/usr/bin:/bin"],
                configRoot: freeRoot.path
            )
            try AntigravityAccountProbe.verifyLegacyConsumerIsolation(
                executable: dualSlotBin.path,
                environment: ["PATH": "/usr/bin:/bin"]
            )
            #expect(AntigravityAccountProbe.isIsolationVerifiedCached(
                executable: dualSlotBin.path,
                environment: ["PATH": "/usr/bin:/bin", "ANTIGRAVITY_GEMINI_DIR": freeRoot.path]
            ))

            // isolatedInvocation strips inherited AGY_UNIFIED_LOGIN=0 on managed roots, preserving it on Default.
            let managedInv = AntigravityAccountProbe.isolatedInvocation(
                subcommandArguments: ["login", "--status"],
                configRoot: root.path,
                isDefault: false,
                baseEnvironment: [ManagedAccountPlugin.antigravityUnifiedLoginKey: "0"]
            )
            #expect(managedInv.environment[ManagedAccountPlugin.antigravityUnifiedLoginKey] == nil)
            let defaultInv = AntigravityAccountProbe.isolatedInvocation(
                subcommandArguments: ["login", "--status"],
                configRoot: root.path,
                isDefault: true,
                baseEnvironment: [ManagedAccountPlugin.antigravityUnifiedLoginKey: "0"]
            )
            #expect(defaultInv.environment[ManagedAccountPlugin.antigravityUnifiedLoginKey] == "0")

            // Output classification & error summary extraction.
            let noPlanOutput = """
            Opening your browser to sign in with Google...
            If the browser doesn't open automatically, visit:

              https://accounts.google.com/o/oauth2/auth?access_type=offline&error=ignored

            Waiting for sign-in to complete...
            Error: no plan found for this account; launch 'agy' for other billing options
            """
            #expect(AntigravityAccountProbe.loginOutputIndicatesUnifiedPlanFailure(noPlanOutput))
            #expect(AntigravityAccountProbe.loginOutputIndicatesNoPlanFound(noPlanOutput))
            #expect(!AntigravityAccountProbe.loginOutputIndicatesCancellation(noPlanOutput))
            #expect(!AntigravityAccountProbe.loginOutputIndicatesInteractivePrompt(noPlanOutput))
            #expect(AntigravityAccountProbe.loginInteractivePromptKind(in: noPlanOutput) == nil)
            #expect(
                AntigravityAccountProbe.extractLoginFailureSummary(from: noPlanOutput)
                    == "Error: no plan found for this account; launch 'agy' for other billing options"
            )

            // Exact live DiscoverUnifiedPlans / organization plan lookup failures must all trigger fallback.
            for planFailureLine in [
                "Error: We couldn't load the plans from your organization.",
                "Error: Could not check your plan right now. Please try again later.",
                "Error: Failed to check available plans.",
                "Error: incomplete unified onboarding: no plan selected",
                "Error: billing plan selection is required; run interactively to select a plan",
            ] {
                let sample = "Waiting for sign-in to complete...\n\(planFailureLine)\n"
                #expect(AntigravityAccountProbe.loginOutputIndicatesUnifiedPlanFailure(sample))
                #expect(!AntigravityAccountProbe.loginOutputIndicatesCancellation(sample))
            }

            // URL query strings alone must not falsely trigger plan failure classification.
            let urlOnlyOutput = "https://accounts.google.com/o/oauth2/auth?hint=no+plan+found+for+this+account\nError: network timeout\n"
            #expect(!AntigravityAccountProbe.loginOutputIndicatesUnifiedPlanFailure(urlOnlyOutput))

            // Cancellation always takes precedence over plan errors when both appear in the log.
            for cancelLine in [
                "Error: login cancelled: user aborted",
                "Error: context canceled",
                "Error: user cancelled sign-in",
            ] {
                let mixedCancelAndOrgPlan = """
                Waiting for sign-in to complete...
                Error: We couldn't load the plans from your organization.
                \(cancelLine)
                """
                #expect(AntigravityAccountProbe.loginOutputIndicatesCancellation(mixedCancelAndOrgPlan))
                #expect(!AntigravityAccountProbe.loginOutputIndicatesUnifiedPlanFailure(mixedCancelAndOrgPlan))
            }

            let planPromptOutput = """
            Waiting for sign-in to complete...
            Select a plan for multi@example.test:
              1. Google AI Pro
              2. Team Standard
            Enter plan number (1-2, or q to cancel):
            """
            #expect(AntigravityAccountProbe.loginOutputIndicatesInteractivePrompt(planPromptOutput))
            #expect(AntigravityAccountProbe.loginInteractivePromptKind(in: planPromptOutput) == .selection)
            #expect(!AntigravityAccountProbe.loginOutputIndicatesUnifiedPlanFailure(planPromptOutput))
            #expect(!AntigravityAccountProbe.loginOutputIndicatesNoPlanFound(planPromptOutput))

            // R02: Sensitive authorization/verification code prompts classify distinctly from selection prompts.
            for sensitivePrompt in [
                "Paste the authorization code here:",
                "Enter verification code: ",
                "Enter code:",
            ] {
                #expect(AntigravityAccountProbe.loginInteractivePromptKind(in: sensitivePrompt) == .sensitiveCode)
                #expect(AntigravityAccountProbe.loginOutputIndicatesInteractivePrompt(sensitivePrompt))
            }
            #expect(AntigravityAccountProbe.loginInteractivePromptKind(in: "Continue? [y/n]:") == .selection)

            let eofCancelledOutput = "\u{001B}[31mEnter plan number (1-2, or q to cancel): Error: login cancelled: no input was entered\u{001B}[0m\n"
            #expect(AntigravityAccountProbe.loginOutputIndicatesCancellation(eofCancelledOutput))
            #expect(!AntigravityAccountProbe.loginOutputIndicatesUnifiedPlanFailure(eofCancelledOutput))
            #expect(!AntigravityAccountProbe.loginOutputIndicatesInteractivePrompt(eofCancelledOutput))
            #expect(AntigravityAccountProbe.loginInteractivePromptKind(in: eofCancelledOutput) == nil)
            #expect(
                AntigravityAccountProbe.extractLoginFailureSummary(from: eofCancelledOutput)
                    == "Error: login cancelled: no input was entered"
            )
        }

        // MARK: - Provider-Level Access Policy (Touch ID vs Remote / Unattended)

        @Test
        func vaultAccessPolicyBackwardCompatibilityAndDisjointSlots() throws {
            // Legacy Keychain record & metadata JSON without `access_policy` MUST fail closed to `.touchID`.
            let legacyRecordJSON = Data(#"""
            {
              "version": 1,
              "pluginID": "codex",
              "providerID": "openrouter",
              "allowedBaseUrl": "https://openrouter.ai/api/v1",
              "authHeader": "authorization_bearer",
              "secret": "sk-legacy"
            }
            """#.utf8)
            let decodedRecord = try JSONDecoder().decode(VaultProviderSecretRecord.self, from: legacyRecordJSON)
            #expect(decodedRecord.accessPolicy == nil)
            #expect(decodedRecord.effectiveAccessPolicy == .touchID)

            let legacyMetaJSON = Data(#"""
            {
              "plugin_id": "codex",
              "provider_id": "openrouter",
              "allowed_base_url": "https://openrouter.ai/api/v1",
              "auth_header": "authorization_bearer",
              "updated_at": "2026-12-20T00:00:00Z"
            }
            """#.utf8)
            let metaDecoder = JSONDecoder()
            metaDecoder.dateDecodingStrategy = .iso8601
            let decodedMeta = try metaDecoder.decode(VaultProviderMetadata.self, from: legacyMetaJSON)
            #expect(decodedMeta.accessPolicy == nil)
            #expect(decodedMeta.effectiveAccessPolicy == .touchID)
            #expect(decodedMeta.effectiveAccessPolicy.badgeTitle == "Vault · Touch ID")

            // Disjoint slot namespaces even for adversarial provider IDs containing ".remote".
            let strictFoo = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "foo", policy: .touchID)
            let remoteFoo = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "foo", policy: .unattended)
            let strictFooRemote = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "foo.remote", policy: .touchID)
            #expect(strictFoo == "agent-provider.codex.foo")
            #expect(remoteFoo == "agent-provider-remote.codex.foo")
            #expect(strictFooRemote == "agent-provider.codex.foo.remote")
            #expect(Set([strictFoo, remoteFoo, strictFooRemote]).count == 3)

            // CLI flag parsing.
            #expect(VaultAccessPolicy.fromCLIFlag("touch-id") == .touchID)
            #expect(VaultAccessPolicy.fromCLIFlag("touch_id") == .touchID)
            #expect(VaultAccessPolicy.fromCLIFlag("unattended") == .unattended)
            #expect(VaultAccessPolicy.fromCLIFlag("remote") == .unattended)
            #expect(VaultAccessPolicy.fromCLIFlag("always-open") == nil)
            #expect(VaultAccessPolicy.unattended.badgeTitle == "Vault · Remote")
            #expect(VaultAccessPolicy.touchID.badgeTitle == "Vault · Touch ID")
        }

        @Test
        func twoSlotLiveKeychainBidirectionalSwitchNeverDeletesBeforeAddAndFailsClosed() async throws {
            let stored = LockedBox<[String: Data]>([:])
            let metaStored = LockedBox<[String: Data]>([:])
            let eventLog = LockedBox<[String]>([])
            let failNextAdd = LockedBox<OSStatus?>(nil)
            let failNextDeleteAccount = LockedBox<(account: String, status: OSStatus)?>(nil)

            let ops = LiveVaultKeychain.KeychainOperations(
                copyMatching: { query, result in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let acct = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    let returnData = (q[kSecReturnData as String] as? Bool) ?? false
                    let found = service == VaultLaunchSpec.keychainMetaService
                        ? metaStored.value[acct]
                        : stored.value[acct]
                    guard let found else { return errSecItemNotFound }
                    if returnData, let result {
                        result.pointee = found as CFData
                    }
                    return errSecSuccess
                },
                update: { query, attrs in
                    let q = query as NSDictionary
                    let a = attrs as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let acct = q[kSecAttrAccount as String] as? String,
                          let data = a[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaStored.withValue { dict in
                            guard dict[acct] != nil else { return errSecItemNotFound }
                            dict[acct] = data
                            return errSecSuccess
                        }
                    }
                    // Verify immutable-ACL contract: in-place update never mutates kSecAttrAccessControl.
                    #expect(a[kSecAttrAccessControl as String] == nil)
                    return stored.withValue { dict in
                        guard dict[acct] != nil else { return errSecItemNotFound }
                        eventLog.withValue { $0.append("update:\(acct)") }
                        dict[acct] = data
                        return errSecSuccess
                    }
                },
                add: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let acct = q[kSecAttrAccount as String] as? String,
                          let data = q[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        #expect(q[kSecAttrAccessControl as String] == nil)
                        #expect((q[kSecAttrAccessible as String] as? String) == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
                        return metaStored.withValue { dict in
                            guard dict[acct] == nil else { return errSecDuplicateItem }
                            dict[acct] = data
                            return errSecSuccess
                        }
                    }
                    // Verify exact macOS Data Protection Keychain protection attributes per slot:
                    // - strict slot uses `kSecAttrAccessControl` (`WhenUnlockedThisDeviceOnly` + `.userPresence`)
                    // - remote slot uses `kSecAttrAccessible = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (no `.userPresence`)
                    if acct.hasPrefix("agent-provider-remote.") {
                        #expect(q[kSecAttrAccessControl as String] == nil)
                        #expect((q[kSecAttrAccessible as String] as? String) == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
                    } else {
                        #expect(q[kSecAttrAccessControl as String] != nil)
                        #expect(q[kSecAttrAccessible as String] == nil)
                    }
                    if let forced = failNextAdd.value {
                        failNextAdd.withValue { $0 = nil }
                        eventLog.withValue { $0.append("add-fail:\(acct)") }
                        return forced
                    }
                    return stored.withValue { dict in
                        guard dict[acct] == nil else { return errSecDuplicateItem }
                        eventLog.withValue { $0.append("add:\(acct)") }
                        dict[acct] = data
                        return errSecSuccess
                    }
                },
                delete: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let acct = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaStored.withValue { dict in
                            dict.removeValue(forKey: acct) != nil ? errSecSuccess : errSecItemNotFound
                        }
                    }
                    if let forced = failNextDeleteAccount.value, forced.account == acct {
                        failNextDeleteAccount.withValue { $0 = nil }
                        eventLog.withValue { $0.append("delete-fail:\(acct)") }
                        return forced.status
                    }
                    return stored.withValue { dict in
                        guard dict.removeValue(forKey: acct) != nil else { return errSecItemNotFound }
                        eventLog.withValue { $0.append("delete:\(acct)") }
                        return errSecSuccess
                    }
                }
            )

            let accessGroup = "TESTTEAM.com.gravtice.ctrlx.vault"
            let strictSlot = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "openrouter", policy: .touchID)
            let remoteSlot = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "openrouter", policy: .unattended)
            let context = LAContext()

            // 1. Store initial `.touchID` item.
            try LiveVaultKeychain.storeAuthenticated(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "openrouter",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-switch-secret",
                    accessPolicy: .touchID
                ),
                accessGroup: accessGroup,
                context: context,
                operations: ops
            )
            #expect(stored.value[strictSlot] != nil)
            #expect(stored.value[remoteSlot] == nil)

            // 2. Failed switch `touchID -> unattended` (add fails) MUST preserve original strict slot untouched (zero delete).
            eventLog.withValue { $0.removeAll() }
            failNextAdd.withValue { $0 = errSecIO }
            #expect(throws: VaultError.keychainFailure(errSecIO)) {
                _ = try LiveVaultKeychain.updatePolicyAuthenticated(
                    pluginID: "codex",
                    providerID: "openrouter",
                    newPolicy: .unattended,
                    accessGroup: accessGroup,
                    context: context,
                    operations: ops
                )
            }
            #expect(stored.value[strictSlot] != nil)
            #expect(stored.value[remoteSlot] == nil)
            #expect(!eventLog.value.contains(where: { $0.hasPrefix("delete:") }))

            // 3. Failed delete of old strict slot during `touchID -> unattended` rolls back new remote slot & preserves strict slot.
            eventLog.withValue { $0.removeAll() }
            failNextDeleteAccount.withValue { $0 = (strictSlot, errSecIO) }
            #expect(throws: VaultError.keychainFailure(errSecIO)) {
                _ = try LiveVaultKeychain.updatePolicyAuthenticated(
                    pluginID: "codex",
                    providerID: "openrouter",
                    newPolicy: .unattended,
                    accessGroup: accessGroup,
                    context: context,
                    operations: ops
                )
            }
            #expect(stored.value[strictSlot] != nil)
            #expect(stored.value[remoteSlot] == nil)
            #expect(try LiveVaultKeychain.storedPolicy(pluginID: "codex", providerID: "openrouter", accessGroup: accessGroup, operations: ops) == .touchID)

            // 4. Successful switch `touchID -> unattended`: MUST add remote slot BEFORE deleting strict slot!
            eventLog.withValue { $0.removeAll() }
            let toRemote = try LiveVaultKeychain.updatePolicyAuthenticated(
                pluginID: "codex",
                providerID: "openrouter",
                newPolicy: .unattended,
                accessGroup: accessGroup,
                context: context,
                operations: ops
            )
            #expect(toRemote == VaultStoredBinding(
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                accessPolicy: .unattended
            ))
            #expect(eventLog.value == ["add:\(remoteSlot)", "delete:\(strictSlot)"])
            #expect(stored.value[strictSlot] == nil)
            #expect(stored.value[remoteSlot] != nil)

            // 5. Runtime `loadWithOperations` on `.unattended` succeeds with ZERO presence prompts!
            let presenceCount = LockedBox<Int>(0)
            let remoteLoaded = try await LiveVaultKeychain.loadWithOperations(
                pluginID: "codex",
                providerID: "openrouter",
                accessGroup: accessGroup,
                evaluatePresence: {
                    presenceCount.withValue { $0 += 1 }
                    throw VaultError.touchIDRequired("Mac is locked")
                },
                operations: ops
            )
            #expect(presenceCount.value == 0)
            #expect(remoteLoaded.secret == "sk-switch-secret")
            #expect(remoteLoaded.effectiveAccessPolicy == .unattended)

            // 6. Failed switch `unattended -> touchID` (add fails) MUST preserve original remote slot untouched!
            eventLog.withValue { $0.removeAll() }
            failNextAdd.withValue { $0 = errSecParam }
            #expect(throws: VaultError.keychainFailure(errSecParam)) {
                _ = try LiveVaultKeychain.updatePolicyAuthenticated(
                    pluginID: "codex",
                    providerID: "openrouter",
                    newPolicy: .touchID,
                    accessGroup: accessGroup,
                    context: context,
                    operations: ops
                )
            }
            #expect(stored.value[remoteSlot] != nil)
            #expect(stored.value[strictSlot] == nil)

            // 7. Successful switch `unattended -> touchID`: MUST add strict slot BEFORE deleting remote slot!
            eventLog.withValue { $0.removeAll() }
            let toStrict = try LiveVaultKeychain.updatePolicyAuthenticated(
                pluginID: "codex",
                providerID: "openrouter",
                newPolicy: .touchID,
                accessGroup: accessGroup,
                context: context,
                operations: ops
            )
            #expect(toStrict.accessPolicy == .touchID)
            #expect(eventLog.value == ["add:\(strictSlot)", "delete:\(remoteSlot)"])
            #expect(stored.value[strictSlot] != nil)
            #expect(stored.value[remoteSlot] == nil)

            // 8. Runtime `loadWithOperations` on `.touchID` MUST demand owner presence again!
            await #expect(throws: VaultError.touchIDRequired("Mac is locked")) {
                _ = try await LiveVaultKeychain.loadWithOperations(
                    pluginID: "codex",
                    providerID: "openrouter",
                    accessGroup: accessGroup,
                    evaluatePresence: {
                        presenceCount.withValue { $0 += 1 }
                        throw VaultError.touchIDRequired("Mac is locked")
                    },
                    operations: ops
                )
            }
            #expect(presenceCount.value == 1)

            // 9. Fail-closed precedence when BOTH slots somehow exist simultaneously (interrupted crash):
            //    Keychain ALWAYS resolves `.touchID` and NEVER silently downgrades to `.unattended`!
            stored.withValue { dict in
                dict[remoteSlot] = dict[strictSlot]
            }
            #expect(try LiveVaultKeychain.storedPolicy(pluginID: "codex", providerID: "openrouter", accessGroup: accessGroup, operations: ops) == .touchID)
            await #expect(throws: VaultError.touchIDRequired("Mac is locked")) {
                _ = try await LiveVaultKeychain.loadWithOperations(
                    pluginID: "codex",
                    providerID: "openrouter",
                    accessGroup: accessGroup,
                    evaluatePresence: { throw VaultError.touchIDRequired("Mac is locked") },
                    operations: ops
                )
            }
        }

        @Test
        func preflightAndMetadataStoreEnforceKeychainAsSoleAuthorityAndHandleIndexCorruption() async throws {
            let root = try makeTempDir("cx-policy-auth")
            defer { try? FileManager.default.removeItem(at: root) }
            let store = VaultMetadataStore(ctrlxRootDirectory: root)
            let keychain = VaultKeychainClient.inMemory()

            // 1. Brand-new item with `defaultNewPolicyWhenUnset: .unattended` defaults to Remote (`.unattended`).
            let newMeta = try await store.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "openrouter",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-new-remote",
                    accessPolicy: nil
                ),
                reason: "create",
                keychain: keychain,
                defaultNewPolicyWhenUnset: .unattended
            )
            #expect(newMeta.effectiveAccessPolicy == .unattended)
            #expect(try keychain.storedPolicyThrowing("codex", "openrouter") == .unattended)

            // 2. Rotating an `.unattended` item without explicit policy preserves `.unattended`.
            let rotatedRemote = try await store.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "openrouter",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-rotated-remote",
                    accessPolicy: nil
                ),
                reason: "rotate",
                keychain: keychain,
                defaultNewPolicyWhenUnset: .unattended
            )
            #expect(rotatedRemote.effectiveAccessPolicy == .unattended)

            // 3. Preflight on `.unattended` SUCCEEDS while Mac screen is locked AND verifies Keychain URL even when providers.json is missing/corrupt!
            try FileManager.default.removeItem(at: store.fileURL)
            try VaultPreflightEvaluator.evaluate(
                pluginID: "codex",
                providerID: "openrouter",
                expectURL: "https://openrouter.ai/api/v1",
                keychain: keychain,
                metadataStore: store,
                isScreenLockedOrHeadless: { true },
                canEvaluateOwnerAuthentication: { (false, "locked") }
            )
            #expect(throws: VaultError.urlMismatch(expected: "https://evil.example/v1", bound: "https://openrouter.ai/api/v1")) {
                try VaultPreflightEvaluator.evaluate(
                    pluginID: "codex",
                    providerID: "openrouter",
                    expectURL: "https://evil.example/v1",
                    keychain: keychain,
                    metadataStore: store,
                    isScreenLockedOrHeadless: { true },
                    canEvaluateOwnerAuthentication: { (false, "locked") }
                )
            }

            // 4. `updatePolicyAtomically` switches `.unattended -> .touchID` AND self-heals missing providers.json from Keychain truth!
            let switchedToStrict = try await store.updatePolicyAtomically(
                pluginID: "codex",
                providerID: "openrouter",
                newPolicy: .touchID,
                reason: "tighten",
                keychain: keychain
            )
            #expect(switchedToStrict.effectiveAccessPolicy == .touchID)
            #expect(switchedToStrict.allowedBaseUrl == "https://openrouter.ai/api/v1")
            #expect(store.metadata(pluginID: "codex", providerID: "openrouter")?.effectiveAccessPolicy == .touchID)

            // 5. Tampering `providers.json` to `"access_policy": "unattended"` MUST NOT downgrade a `.touchID` Keychain item!
            try store.upsert(VaultProviderMetadata(
                pluginID: "codex",
                providerID: "openrouter",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                revision: switchedToStrict.revision,
                accessPolicy: .unattended
            ))
            #expect(throws: VaultError.self) {
                try VaultPreflightEvaluator.evaluate(
                    pluginID: "codex",
                    providerID: "openrouter",
                    expectURL: "https://openrouter.ai/api/v1",
                    keychain: keychain,
                    metadataStore: store,
                    isScreenLockedOrHeadless: { true },
                    canEvaluateOwnerAuthentication: { (true, nil) }
                )
            }
            // Rotating without explicit policy preserves Keychain's `.touchID` AND heals `providers.json` back to `.touchID`!
            let healedStrict = try await store.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "openrouter",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-healed",
                    accessPolicy: nil
                ),
                reason: "rotate-strict",
                keychain: keychain,
                defaultNewPolicyWhenUnset: .unattended
            )
            #expect(healedStrict.effectiveAccessPolicy == .touchID)
            #expect(store.metadata(pluginID: "codex", providerID: "openrouter")?.effectiveAccessPolicy == .touchID)

            // 6. Corrupt `providers.json` MUST fail `updatePolicyAtomically` BEFORE touching Keychain (no silent downgrade / mutation).
            try Data("{ not-json".utf8).write(to: store.fileURL)
            await #expect(throws: Error.self) {
                _ = try await store.updatePolicyAtomically(
                    pluginID: "codex",
                    providerID: "openrouter",
                    newPolicy: .unattended,
                    reason: "corrupt-index",
                    keychain: keychain
                )
            }
            #expect(try keychain.storedPolicyThrowing("codex", "openrouter") == .touchID)

            // 7. Restore clean index, then simulate rename failure -> throws `VaultError.partialCommit` (never misreports rollback!).
            try FileManager.default.removeItem(at: store.fileURL)
            try store.upsert(healedStrict)
            do {
                _ = try await store.updatePolicyAtomically(
                    pluginID: "codex",
                    providerID: "openrouter",
                    newPolicy: .unattended,
                    reason: "partial",
                    keychain: keychain,
                    beforeCommit: { throw VaultError.processFailure("simulated rename failure") }
                )
                Issue.record("Expected partialCommit error")
            } catch let error as VaultError {
                guard case .partialCommit = error else {
                    Issue.record("Expected VaultError.partialCommit, got \(error)")
                    return
                }
            }
            // Keychain WAS updated to `.unattended` and caller received explicit `partialCommit`.
            #expect(try keychain.storedPolicyThrowing("codex", "openrouter") == .unattended)
        }

        @Test
        func policySwitchDoesNotDisruptRunningProxyAndLockScreenAllowsUnattendedLaunchOnly() async throws {
            let mockUpstream = MockHTTPUpstream()
            let upstreamPort = try await mockUpstream.start()
            defer { Task { await mockUpstream.stop() } }

            // Start with an `.unattended` item and a proxy launched from it.
            let presenceLocked = LockedBox<Bool>(false)
            let store = VaultKeychainClient.inMemory()
            try await store.store(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "gw",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-live-running",
                    accessPolicy: .unattended
                ),
                "init"
            )
            // Wrap `store` to enforce lock-screen presence failure for mutations & `.touchID` loads.
            let lockedKeychain = VaultKeychainClient.inMemory(
                requirePresenceResult: .failure(.touchIDRequired("Mac is locked"))
            )
            _ = lockedKeychain // Verified separately below.

            let initialRecord = try await store.load("codex", "gw", "launch-1")
            let runningProxy = try EphemeralSecretProxy(
                configuration: .init(
                    allowedBaseURL: "http://127.0.0.1:\(upstreamPort)/api/v1",
                    authHeader: .authorizationBearer,
                    allowLoopbackHTTPForTesting: true
                ),
                secret: initialRecord.secret
            )
            let proxyPort = try await runningProxy.start()
            defer { Task { await runningProxy.stop() } }

            // Switch policy to `.touchID` while proxy is running.
            _ = try await store.updatePolicy("codex", "gw", .touchID, "switch-to-strict")
            #expect(try store.storedPolicyThrowing("codex", "gw") == .touchID)

            // Existing running proxy MUST keep serving until session ends!
            let resp = try await sendRawHTTP(
                port: proxyPort,
                raw: "POST /responses HTTP/1.1\r\nHost: 127.0.0.1:\(proxyPort)\r\nAuthorization: Bearer \(runningProxy.placeholderToken)\r\nContent-Length: 2\r\n\r\n{}"
            )
            #expect(resp.hasPrefix("HTTP/1.1 200 OK"))

            // Under locked-screen presence failure:
            // - `.unattended` load SUCCEEDS (Remote Viewer / Workflow / offline CLI after first unlock)
            // - ALL mutations (`store`, `updatePolicy`, `delete`) STILL FAIL with `.touchIDRequired`!
            let presenceChecks = LockedBox<Int>(0)
            let lockableBacking = VaultKeychainClient.inMemory(
                requirePresenceResult: .success(()),
                onPresenceCheck: { presenceChecks.withValue { $0 += 1 } }
            )
            try await lockableBacking.store(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "remote-gw",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-remote-ok",
                    accessPolicy: .unattended
                ),
                "store-remote"
            )
            let checksAfterStore = presenceChecks.value
            #expect(checksAfterStore == 1)
            let loadedWithoutPrompt = try await lockableBacking.load("codex", "remote-gw", "remote-launch")
            #expect(loadedWithoutPrompt.secret == "sk-remote-ok")
            #expect(presenceChecks.value == checksAfterStore) // ZERO presence prompt on unattended load!

            // Locked-screen Keychain rejects store, updatePolicy, and delete.
            await #expect(throws: VaultError.touchIDRequired("Mac is locked")) {
                try await lockedKeychain.store(
                    VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "remote-gw",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-x",
                        accessPolicy: .unattended
                    ),
                    "locked-store"
                )
            }
            await #expect(throws: VaultError.touchIDRequired("Mac is locked")) {
                _ = try await lockedKeychain.updatePolicy("codex", "remote-gw", .touchID, "locked-policy")
            }
            await #expect(throws: VaultError.touchIDRequired("Mac is locked")) {
                try await lockedKeychain.delete("codex", "remote-gw", "locked-delete")
            }
            _ = presenceLocked
        }

        @Test
        func helperClientPolicyArgumentsAndMockHelperRoundTrip() async throws {
            let setArgs = VaultHelperClient.buildSetArguments(
                pluginID: "codex",
                providerID: "openrouter",
                normalizedURL: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                ifAbsent: true,
                policy: .unattended
            )
            let parsedSet = VaultHelperClient.parseHelperFlags(Array(setArgs.dropFirst()))
            #expect(parsedSet.values["--policy"] == "unattended")
            #expect(parsedSet.flags.contains("--if-absent"))
            #expect(parsedSet.flags.contains("--secret-stdin"))
            #expect(parsedSet.flags.contains("--json"))

            let policyArgs = VaultHelperClient.buildSetPolicyArguments(
                pluginID: "codex",
                providerID: "openrouter",
                policy: .touchID
            )
            let parsedPolicy = VaultHelperClient.parseHelperFlags(Array(policyArgs.dropFirst()))
            #expect(policyArgs.first == "set-policy")
            #expect(parsedPolicy.values["--plugin"] == "codex")
            #expect(parsedPolicy.values["--provider"] == "openrouter")
            #expect(parsedPolicy.values["--policy"] == "touch-id")
            #expect(parsedPolicy.flags.contains("--json"))

            let root = try makeTempDir("cx-policy-helper")
            defer { try? FileManager.default.removeItem(at: root) }
            let mockHelper = root.appendingPathComponent("mock-vault")
            let script = """
            #!/bin/sh
            if [ "$1" = "set-policy" ]; then
              printf '{"access_policy":"touch_id","allowed_base_url":"https://openrouter.ai/api/v1","auth_header":"authorization_bearer","plugin_id":"codex","provider_id":"openrouter","revision":"rev-policy-1","updated_at":"2026-12-27T00:00:00Z"}\\n'
              exit 0
            fi
            if [ "$1" = "set" ]; then
              cat >/dev/null
              printf '{"access_policy":"unattended","allowed_base_url":"https://openrouter.ai/api/v1","auth_header":"authorization_bearer","plugin_id":"codex","provider_id":"openrouter","revision":"rev-set-1","updated_at":"2026-12-27T00:00:00Z"}\\n'
              exit 0
            fi
            exit 1
            """
            try script.write(to: mockHelper, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockHelper.path)

            let store = VaultMetadataStore(ctrlxRootDirectory: root)
            let client = VaultHelperClient.makeLive(binaryURL: { mockHelper }, metadataStore: { store })
            let created = try await client.setSecretWithPolicy(
                "codex",
                "openrouter",
                "https://openrouter.ai/api/v1",
                .authorizationBearer,
                "sk-mock",
                .unattended,
                false
            )
            #expect(created.effectiveAccessPolicy == .unattended)
            #expect(created.revision == "rev-set-1")

            let updated = try await client.setPolicy("codex", "openrouter", .touchID)
            #expect(updated.effectiveAccessPolicy == .touchID)
            #expect(updated.revision == "rev-policy-1")
        }

        // MARK: - Review Round 1 Regressions (R01, R03, R04, R05, R06, R10)

        @Test
        func r01AndR04DualSlotDeleteOrderSameSlotRotationAndPartialCommitReporting() throws {
            let stored = LockedBox<[String: Data]>([:])
            let metaStored = LockedBox<[String: Data]>([:])
            let eventLog = LockedBox<[String]>([])
            let failDeleteAccount = LockedBox<[String: OSStatus]>([:])

            let ops = LiveVaultKeychain.KeychainOperations(
                copyMatching: { query, result in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let acct = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    let found = service == VaultLaunchSpec.keychainMetaService
                        ? metaStored.value[acct]
                        : stored.value[acct]
                    guard let found else { return errSecItemNotFound }
                    if (q[kSecReturnData as String] as? Bool) == true, let result {
                        result.pointee = found as CFData
                    }
                    return errSecSuccess
                },
                update: { query, attrs in
                    let q = query as NSDictionary
                    let a = attrs as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let acct = q[kSecAttrAccount as String] as? String,
                          let data = a[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaStored.withValue { dict in
                            guard dict[acct] != nil else { return errSecItemNotFound }
                            dict[acct] = data
                            return errSecSuccess
                        }
                    }
                    return stored.withValue { dict in
                        guard dict[acct] != nil else { return errSecItemNotFound }
                        eventLog.withValue { $0.append("update:\(acct)") }
                        dict[acct] = data
                        return errSecSuccess
                    }
                },
                add: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let acct = q[kSecAttrAccount as String] as? String,
                          let data = q[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaStored.withValue { dict in
                            guard dict[acct] == nil else { return errSecDuplicateItem }
                            dict[acct] = data
                            return errSecSuccess
                        }
                    }
                    return stored.withValue { dict in
                        guard dict[acct] == nil else { return errSecDuplicateItem }
                        eventLog.withValue { $0.append("add:\(acct)") }
                        dict[acct] = data
                        return errSecSuccess
                    }
                },
                delete: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let acct = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaStored.withValue { dict in
                            dict.removeValue(forKey: acct) != nil ? errSecSuccess : errSecItemNotFound
                        }
                    }
                    if let forced = failDeleteAccount.withValue({ $0.removeValue(forKey: acct) }) {
                        eventLog.withValue { $0.append("delete-fail:\(acct)") }
                        return forced
                    }
                    return stored.withValue { dict in
                        guard dict.removeValue(forKey: acct) != nil else { return errSecItemNotFound }
                        eventLog.withValue { $0.append("delete:\(acct)") }
                        return errSecSuccess
                    }
                }
            )

            let accessGroup = "TESTTEAM.com.gravtice.ctrlx.vault"
            let strictSlot = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "p1", policy: .touchID)
            let remoteSlot = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "p1", policy: .unattended)
            let context = LAContext()

            // R04a: Same-slot rotation makes ZERO `delete` calls when alternate slot is absent.
            try LiveVaultKeychain.storeAuthenticated(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "p1",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-v1",
                    accessPolicy: .touchID
                ),
                accessGroup: accessGroup,
                context: context,
                operations: ops
            )
            eventLog.withValue { $0.removeAll() }
            try LiveVaultKeychain.storeAuthenticated(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "p1",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-v2",
                    accessPolicy: .touchID
                ),
                accessGroup: accessGroup,
                context: context,
                operations: ops
            )
            #expect(eventLog.value == ["update:\(strictSlot)"])
            let rotatedData = try #require(stored.value[strictSlot])
            #expect(try JSONDecoder().decode(VaultProviderSecretRecord.self, from: rotatedData).secret == "sk-v2")

            // R04b: Cross-slot switch where BOTH old-slot delete AND compensating target delete fail
            // throws `VaultError.partialCommit` while original strict slot secret stays intact & fail-closed.
            failDeleteAccount.withValue { $0 = [strictSlot: errSecIO, remoteSlot: errSecIO] }
            do {
                _ = try LiveVaultKeychain.updatePolicyAuthenticated(
                    pluginID: "codex",
                    providerID: "p1",
                    newPolicy: .unattended,
                    accessGroup: accessGroup,
                    context: context,
                    operations: ops
                )
                Issue.record("Expected VaultError.partialCommit when both delete and rollback fail")
            } catch let error as VaultError {
                guard case .partialCommit = error else {
                    Issue.record("Expected partialCommit, got \(error)")
                    return
                }
            }
            #expect(stored.value[strictSlot] != nil)
            #expect(stored.value[remoteSlot] != nil)
            #expect(try LiveVaultKeychain.storedPolicy(pluginID: "codex", providerID: "p1", accessGroup: accessGroup, operations: ops) == .touchID)

            // R04c: In-place update when stale alternate slot fails to delete surfaces `VaultError.partialCommit`.
            failDeleteAccount.withValue { $0 = [remoteSlot: errSecIO] }
            do {
                try LiveVaultKeychain.storeAuthenticated(
                    VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "p1",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-v3",
                        accessPolicy: .touchID
                    ),
                    accessGroup: accessGroup,
                    context: context,
                    operations: ops
                )
                Issue.record("Expected VaultError.partialCommit when alternate cleanup fails after in-place update")
            } catch let error as VaultError {
                guard case .partialCommit = error else {
                    Issue.record("Expected partialCommit, got \(error)")
                    return
                }
            }
            let v3Data = try #require(stored.value[strictSlot])
            #expect(try JSONDecoder().decode(VaultProviderSecretRecord.self, from: v3Data).secret == "sk-v3")

            // R01a: Dual-slot delete failing on 1st delete (Remote slot) preserves strict Touch ID slot (fail-closed!).
            eventLog.withValue { $0.removeAll() }
            failDeleteAccount.withValue { $0 = [remoteSlot: errSecIO] }
            #expect(throws: VaultError.keychainFailure(errSecIO)) {
                try LiveVaultKeychain.deleteAuthenticated(
                    pluginID: "codex",
                    providerID: "p1",
                    accessGroup: accessGroup,
                    context: context,
                    operations: ops
                )
            }
            #expect(eventLog.value == ["delete-fail:\(remoteSlot)"])
            #expect(stored.value[strictSlot] != nil)
            #expect(try LiveVaultKeychain.storedPolicy(pluginID: "codex", providerID: "p1", accessGroup: accessGroup, operations: ops) == .touchID)

            // R01b: Dual-slot delete failing on 2nd delete (Touch ID slot) has ALREADY removed Remote slot
            // so Remote slot is NEVER left behind alone!
            eventLog.withValue { $0.removeAll() }
            failDeleteAccount.withValue { $0 = [strictSlot: errSecIO] }
            #expect(throws: VaultError.keychainFailure(errSecIO)) {
                try LiveVaultKeychain.deleteAuthenticated(
                    pluginID: "codex",
                    providerID: "p1",
                    accessGroup: accessGroup,
                    context: context,
                    operations: ops
                )
            }
            #expect(eventLog.value == ["delete:\(remoteSlot)", "delete-fail:\(strictSlot)"])
            #expect(stored.value[remoteSlot] == nil)
            #expect(stored.value[strictSlot] != nil)
            #expect(try LiveVaultKeychain.storedPolicy(pluginID: "codex", providerID: "p1", accessGroup: accessGroup, operations: ops) == .touchID)

            // Clean delete removes remaining strict slot cleanly.
            try LiveVaultKeychain.deleteAuthenticated(
                pluginID: "codex",
                providerID: "p1",
                accessGroup: accessGroup,
                context: context,
                operations: ops
            )
            #expect(stored.value.isEmpty)
        }

        @Test
        func r05AndR06IndexSyncRecoveryAndPolicySwitchCASRejection() async throws {
            let root = try makeTempDir("cx-r05-r06")
            defer { try? FileManager.default.removeItem(at: root) }
            let store = VaultMetadataStore(ctrlxRootDirectory: root)
            let keychain = VaultKeychainClient.inMemory()

            // Initial strict entry bound to URL A.
            let initial = try await store.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "gw",
                    allowedBaseUrl: "https://url-a.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-a",
                    accessPolicy: .touchID
                ),
                reason: "init-a",
                keychain: keychain
            )

            // R06: Concurrent CLI `vault set` replaces gw with URL B (new revision, still touchID).
            let replaced = try await store.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "gw",
                    allowedBaseUrl: "https://url-b.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-b",
                    accessPolicy: .touchID
                ),
                reason: "cli-replace-b",
                keychain: keychain
            )
            #expect(replaced.revision != initial.revision)

            // Old GUI form submitting initial revision / URL A MUST fail with `revisionMismatch` without changing B's policy!
            do {
                _ = try await store.updatePolicyAtomically(
                    pluginID: "codex",
                    providerID: "gw",
                    newPolicy: .unattended,
                    reason: "stale-gui-switch",
                    keychain: keychain,
                    expectedRevision: initial.revision,
                    expectedBaseURL: "https://url-a.example/v1",
                    expectedAuthHeader: .authorizationBearer
                )
                Issue.record("Expected VaultError.revisionMismatch for stale GUI form")
            } catch let error as VaultError {
                guard case .revisionMismatch = error else {
                    Issue.record("Expected revisionMismatch, got \(error)")
                    return
                }
            }
            #expect(try keychain.storedPolicyThrowing("codex", "gw") == .touchID)

            // Even without revision (legacy pre-revision index), URL mismatch at Keychain layer rejects before mutating!
            do {
                _ = try await store.updatePolicyAtomically(
                    pluginID: "codex",
                    providerID: "gw",
                    newPolicy: .unattended,
                    reason: "url-mismatch-switch",
                    keychain: keychain,
                    expectedRevision: nil,
                    expectedBaseURL: "https://url-a.example/v1",
                    expectedAuthHeader: .authorizationBearer
                )
                Issue.record("Expected VaultError.revisionMismatch for URL mismatch")
            } catch let error as VaultError {
                guard case .revisionMismatch = error else {
                    Issue.record("Expected revisionMismatch, got \(error)")
                    return
                }
            }
            #expect(try keychain.storedPolicyThrowing("codex", "gw") == .touchID)

            // Matching revision + URL + authHeader succeeds cleanly.
            // R05: Simulate `rename` failure (`partialCommit`) leaving Keychain `.unattended` while index stays `.touchID`.
            do {
                _ = try await store.updatePolicyAtomically(
                    pluginID: "codex",
                    providerID: "gw",
                    newPolicy: .unattended,
                    reason: "partial-commit-switch",
                    keychain: keychain,
                    expectedRevision: replaced.revision,
                    expectedBaseURL: "https://url-b.example/v1",
                    expectedAuthHeader: .authorizationBearer,
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
                Issue.record("Expected partialCommit")
            } catch let error as VaultError {
                guard case .partialCommit = error else {
                    Issue.record("Expected partialCommit, got \(error)")
                    return
                }
            }

            // `inspectPolicies` detects mismatch WITHOUT Touch ID!
            let inspected = try store.inspectPolicies(keychain: keychain)
            #expect(inspected.count == 1)
            #expect(inspected[0].indexPolicy == .touchID)
            #expect(inspected[0].keychainPolicy == .unattended)
            #expect(inspected[0].isOutOfSync == true)

            // `syncPoliciesFromKeychain` reconciles index to `.unattended` WITHOUT Touch ID!
            let syncResult = try store.syncPoliciesFromKeychain(keychain: keychain)
            #expect(syncResult.allResolved == true)
            #expect(syncResult.unresolved.isEmpty)
            #expect(syncResult.synced.count == 1)
            #expect(syncResult.synced[0].effectiveAccessPolicy == .unattended)
            #expect(store.metadata(pluginID: "codex", providerID: "gw")?.effectiveAccessPolicy == .unattended)
            let afterSync = try store.inspectPolicies(keychain: keychain)
            #expect(afterSync.allSatisfy { !$0.isOutOfSync })
        }

        @Test
        func r10AndR03StrictHelperFlagParserRejectsMissingDuplicateAndUnknownOptions() throws {
            let setValueFlags: Set<String> = ["--plugin", "--provider", "--url", "--auth", "--policy", "--error-format"]
            let setBoolFlags: Set<String> = ["--secret-stdin", "--if-absent", "--json"]

            // Trailing `--policy` without value MUST fail (never silently default to `.unattended`!).
            #expect(throws: VaultError.self) {
                _ = try VaultHelperClient.parseHelperFlagsStrict(
                    ["--plugin", "codex", "--provider", "p1", "--url", "https://example.com/v1", "--auth", "bearer", "--policy"],
                    allowedValueFlags: setValueFlags,
                    allowedBooleanFlags: setBoolFlags
                )
            }
            // `--policy` followed immediately by another flag (`--json`) MUST fail!
            #expect(throws: VaultError.self) {
                _ = try VaultHelperClient.parseHelperFlagsStrict(
                    ["--plugin", "codex", "--provider", "p1", "--url", "https://example.com/v1", "--auth", "bearer", "--policy", "--json"],
                    allowedValueFlags: setValueFlags,
                    allowedBooleanFlags: setBoolFlags
                )
            }
            // Duplicate `--policy` MUST fail!
            #expect(throws: VaultError.self) {
                _ = try VaultHelperClient.parseHelperFlagsStrict(
                    ["--plugin", "codex", "--provider", "p1", "--url", "https://example.com/v1", "--auth", "bearer", "--policy", "touch-id", "--policy", "unattended"],
                    allowedValueFlags: setValueFlags,
                    allowedBooleanFlags: setBoolFlags
                )
            }
            // Unknown option and stray positional token MUST fail!
            #expect(throws: VaultError.self) {
                _ = try VaultHelperClient.parseHelperFlagsStrict(
                    ["--plugin", "codex", "--bogus", "1"],
                    allowedValueFlags: setValueFlags,
                    allowedBooleanFlags: setBoolFlags
                )
            }
            #expect(throws: VaultError.self) {
                _ = try VaultHelperClient.parseHelperFlagsStrict(
                    ["--plugin", "codex", "stray"],
                    allowedValueFlags: setValueFlags,
                    allowedBooleanFlags: setBoolFlags
                )
            }

            // Valid `set`, `set-policy` (with CAS flags), and `exists` (with `--expect-policy`) parse cleanly.
            let validSet = VaultHelperClient.buildSetArguments(
                pluginID: "codex",
                providerID: "p1",
                normalizedURL: "https://example.com/v1",
                authHeader: .authorizationBearer,
                ifAbsent: true,
                policy: .touchID
            )
            let parsedSet = try VaultHelperClient.parseHelperFlagsStrict(
                Array(validSet.dropFirst()),
                allowedValueFlags: setValueFlags,
                allowedBooleanFlags: setBoolFlags
            )
            #expect(parsedSet.values["--policy"] == "touch-id")
            #expect(parsedSet.flags.contains("--if-absent"))

            let validPolicy = VaultHelperClient.buildSetPolicyArguments(
                pluginID: "codex",
                providerID: "p1",
                policy: .unattended,
                expectedRevision: .exact("rev-1"),
                expectedBaseURL: "https://example.com/v1",
                expectedAuthHeader: .authorizationBearer
            )
            let parsedPolicy = try VaultHelperClient.parseHelperFlagsStrict(
                Array(validPolicy.dropFirst()),
                allowedValueFlags: ["--plugin", "--provider", "--policy", "--if-revision", "--expect-url", "--expect-auth"],
                allowedBooleanFlags: ["--json", "--if-absent", "--if-legacy-no-revision"]
            )
            #expect(parsedPolicy.values["--if-revision"] == "rev-1")
            #expect(parsedPolicy.values["--expect-url"] == "https://example.com/v1")
            #expect(parsedPolicy.values["--expect-auth"] == "authorization_bearer")

            let validExists = VaultHelperClient.buildExistsArguments(
                pluginID: "codex",
                providerID: "p1",
                normalizedURL: "https://example.com/v1",
                authHeader: .authorizationBearer,
                expectedRevision: "rev-1",
                expectedPolicy: .touchID
            )
            let parsedExists = try VaultHelperClient.parseHelperFlagsStrict(
                Array(validExists.dropFirst()),
                allowedValueFlags: ["--plugin", "--provider", "--url", "--auth", "--expect-revision", "--expect-policy"]
            )
            #expect(parsedExists.values["--expect-policy"] == "touch-id")
            #expect(parsedExists.values["--expect-revision"] == "rev-1")
        }

        @Test("R02, R04, R05, R06 & R11: 4-state CAS across rotation & switch, cross-process partialCommit parsing, unilateral missing detection, and duplicate index rejection")
        func r02R04R05R06R11Round2VaultCoreRegressions() async throws {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-r2-core-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let store = VaultMetadataStore(ctrlxRootDirectory: dir)
            let keychain = VaultKeychainClient.inMemory()

            // 1. R02 / R06: Stale Remote rotation rejected after CLI upgraded policy to Touch ID!
            let initial = try await store.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "or-cas",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-initial",
                    accessPolicy: .unattended
                ),
                reason: "init",
                keychain: keychain
            )
            let initialRev = try #require(initial.revision)
            let upgraded = try await store.updatePolicyAtomically(
                pluginID: "codex",
                providerID: "or-cas",
                newPolicy: .touchID,
                reason: "cli-upgrade",
                keychain: keychain,
                revisionExpectation: .exact(initialRev)
            )
            #expect(upgraded.revision != initialRev)

            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "or-cas",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-stale-overwrite",
                        accessPolicy: .unattended
                    ),
                    reason: "stale-rotate",
                    keychain: keychain,
                    expectedRevision: .exact(initialRev)
                )
                Issue.record("Expected revisionMismatch for stale key rotation")
            } catch let error as VaultError {
                guard case .revisionMismatch = error else {
                    Issue.record("Expected revisionMismatch, got \(error)")
                    return
                }
            }
            #expect(try keychain.storedPolicyThrowing("codex", "or-cas") == .touchID)
            #expect(try await keychain.load("codex", "or-cas", "verify").secret == "sk-initial")

            // 2. R02 / R06: Legacy metadata with `revision == nil` enforces `.legacyWithoutRevision`
            //    on both key rotation AND policy switch!
            try store.upsert(.init(
                pluginID: "codex",
                providerID: "legacy-no-rev",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                revision: nil,
                accessPolicy: .touchID
            ))
            try await keychain.store(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "legacy-no-rev",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-legacy-1",
                    accessPolicy: .touchID
                ),
                "seed-legacy"
            )
            // First switch with `.legacyWithoutRevision` succeeds and mints a non-nil revision.
            let minted = try await store.updatePolicyAtomically(
                pluginID: "codex",
                providerID: "legacy-no-rev",
                newPolicy: .unattended,
                reason: "legacy-switch",
                keychain: keychain,
                revisionExpectation: .legacyWithoutRevision
            )
            #expect(minted.revision != nil)
            // Stale caller still asserting `.legacyWithoutRevision` is rejected on BOTH policy switch AND key rotation!
            do {
                _ = try await store.updatePolicyAtomically(
                    pluginID: "codex",
                    providerID: "legacy-no-rev",
                    newPolicy: .touchID,
                    reason: "stale-legacy-switch",
                    keychain: keychain,
                    revisionExpectation: .legacyWithoutRevision
                )
                Issue.record("Expected revisionMismatch for stale legacy policy switch")
            } catch let error as VaultError {
                guard case .revisionMismatch = error else {
                    Issue.record("Expected revisionMismatch, got \(error)")
                    return
                }
            }
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "legacy-no-rev",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-stale-legacy-rot",
                        accessPolicy: .touchID
                    ),
                    reason: "stale-legacy-rot",
                    keychain: keychain,
                    expectedRevision: .legacyWithoutRevision
                )
                Issue.record("Expected revisionMismatch for stale legacy key rotation")
            } catch let error as VaultError {
                guard case .revisionMismatch = error else {
                    Issue.record("Expected revisionMismatch, got \(error)")
                    return
                }
            }
            #expect(try keychain.storedPolicyThrowing("codex", "legacy-no-rev") == .unattended)

            // Verify CLI argument builders emit `--if-legacy-no-revision` and `--if-revision`.
            let legacySetArgs = VaultHelperClient.buildSetArguments(
                pluginID: "codex",
                providerID: "p1",
                normalizedURL: "https://example.com/v1",
                authHeader: .authorizationBearer,
                ifAbsent: false,
                policy: .touchID,
                expectedRevision: .legacyWithoutRevision
            )
            #expect(legacySetArgs.contains("--if-legacy-no-revision"))
            let exactSetArgs = VaultHelperClient.buildSetArguments(
                pluginID: "codex",
                providerID: "p1",
                normalizedURL: "https://example.com/v1",
                authHeader: .authorizationBearer,
                ifAbsent: false,
                policy: .unattended,
                expectedRevision: .exact("rev-42")
            )
            #expect(exactSetArgs.contains("--if-revision"))
            #expect(exactSetArgs.contains("rev-42"))

            // 3. R04: Cross-process helper returning `[vault_partial_commit] ... (OSStatus -25308)`
            //    MUST parse as `.partialCommit` (NEVER `.touchIDRequired`), while bare `-25308` still maps to `.touchIDRequired`!
            let mockHelper = dir.appendingPathComponent("mock-vault-r04.sh")
            try """
            #!/bin/sh
            if [ "$1" = "set-policy" ]; then
              echo "[vault_partial_commit] Destination slot updated, but removing old slot failed (OSStatus -25308)." >&2
              exit 1
            fi
            if [ "$1" = "preflight" ]; then
              echo "Keychain access denied (OSStatus -25308)." >&2
              exit 1
            fi
            exit 1
            """.write(to: mockHelper, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockHelper.path)
            let liveClient = VaultHelperClient.makeLive(binaryURL: { mockHelper }, metadataStore: { store })
            do {
                _ = try await liveClient.setPolicyChecked("codex", "or-cas", .unattended, .exact("rev-1"), nil, .any, nil, nil)
                Issue.record("Expected VaultError.partialCommit from cross-process helper")
            } catch let error as VaultError {
                guard case .partialCommit = error else {
                    Issue.record("Expected .partialCommit, got \(error)")
                    return
                }
            }
            do {
                try await liveClient.preflight("codex", "or-cas", "https://openrouter.ai/api/v1")
                Issue.record("Expected VaultError.touchIDRequired for bare -25308")
            } catch let error as VaultError {
                guard case .touchIDRequired = error else {
                    Issue.record("Expected .touchIDRequired, got \(error)")
                    return
                }
            }

            // 4. R05: Unilateral missing cases (missing in index while Keychain has Remote; missing in Keychain while index has entry).
            try await keychain.store(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "missing-in-index",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-remote-no-index",
                    accessPolicy: .unattended
                ),
                "seed-no-index"
            )
            try store.upsert(.init(
                pluginID: "codex",
                providerID: "missing-in-keychain",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                revision: "rev-ghost",
                accessPolicy: .touchID
            ))
            let unilateralInspected = try store.inspectPolicies(
                keychain: keychain,
                pluginID: "codex",
                additionalProviders: [("codex", "missing-in-index")]
            )
            let noIndexEntry = try #require(unilateralInspected.first(where: { $0.providerID == "missing-in-index" }))
            #expect(noIndexEntry.indexPolicy == nil)
            #expect(noIndexEntry.keychainPolicy == .unattended)
            #expect(noIndexEntry.isOutOfSync == true)
            let noKeychainEntry = try #require(unilateralInspected.first(where: { $0.providerID == "missing-in-keychain" }))
            #expect(noKeychainEntry.indexPolicy == .touchID)
            #expect(noKeychainEntry.keychainPolicy == nil)
            #expect(noKeychainEntry.isOutOfSync == true)

            let unilateralSync = try store.syncPoliciesFromKeychain(
                keychain: keychain,
                pluginID: "codex",
                additionalProviders: [("codex", "missing-in-index")]
            )
            #expect(unilateralSync.allResolved == false)
            let unresolvedMissingIndex = try #require(unilateralSync.unresolved.first(where: { $0.providerID == "missing-in-index" }))
            #expect(unresolvedMissingIndex.keychainPolicy == .unattended)
            #expect(unresolvedMissingIndex.indexPolicy == nil)
            let unresolvedMissingKeychain = try #require(unilateralSync.unresolved.first(where: { $0.providerID == "missing-in-keychain" }))
            #expect(unresolvedMissingKeychain.keychainPolicy == nil)
            #expect(unresolvedMissingKeychain.indexPolicy == .touchID)
            let syncedContainsMissingKeychain = unilateralSync.synced.contains(where: { $0.providerID == "missing-in-keychain" })
            #expect(!syncedContainsMissingKeychain)

            // 5. R11: Duplicate `(pluginID, providerID)` records in `providers.json` MUST fail with diagnostic error (never crash).
            let dupStore = VaultMetadataStore(ctrlxRootDirectory: dir.appendingPathComponent("dup-root", isDirectory: true))
            try FileManager.default.createDirectory(at: dupStore.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let dupDoc = VaultMetadataStore.StoreDocument(providers: [
                VaultProviderMetadata(
                    pluginID: "codex",
                    providerID: "dup-id",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    accessPolicy: .touchID
                ),
                VaultProviderMetadata(
                    pluginID: "codex",
                    providerID: "dup-id",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    accessPolicy: .unattended
                ),
            ])
            let dupEncoder = JSONEncoder()
            dupEncoder.dateEncodingStrategy = .iso8601
            try dupEncoder.encode(dupDoc).write(to: dupStore.fileURL)
            do {
                _ = try dupStore.list()
                Issue.record("Expected VaultMetadataStore.list() to reject duplicate (plugin_id, provider_id)")
            } catch let error as VaultError {
                #expect(error.localizedDescription.lowercased().contains("duplicate"))
            }
            do {
                _ = try dupStore.inspectPolicies(keychain: keychain)
                Issue.record("Expected inspectPolicies to reject duplicate index entries")
            } catch let error as VaultError {
                #expect(error.localizedDescription.lowercased().contains("duplicate"))
            }
        }

        @Test("R02, R05 & R06 (Round 3): Lock-held expectedCurrentPolicy blocks downgrade across missing-index recovery & partialCommit, and targeted sync probes orphaned Keychain items")
        func r02R05R06Round3CoreCASAndOrphanSyncRegressions() async throws {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-r3-core-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let store = VaultMetadataStore(ctrlxRootDirectory: dir)
            let keychain = VaultKeychainClient.inMemory()

            // 1. R02 / R06 Path 1 (preserved recovery): Missing index + unchanged Keychain `.unattended`
            //    succeeds when paired with `expectedRevision: .absent` + `expectedCurrentPolicy: .exact(.unattended)`.
            try await keychain.store(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "missing-ok",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-old",
                    accessPolicy: .unattended
                ),
                "seed-missing-ok"
            )
            let recovered = try await store.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "missing-ok",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-recovered",
                    accessPolicy: .unattended
                ),
                reason: "recover",
                keychain: keychain,
                expectedRevision: .absent,
                expectedCurrentPolicy: .exact(.unattended)
            )
            #expect(recovered.effectiveAccessPolicy == .unattended)
            #expect(store.metadata(pluginID: "codex", providerID: "missing-ok") != nil)

            // 2. R02 / R06 Path 1 (concurrent CLI upgrade + index restore): Missing index while Keychain holds `.unattended`,
            //    CLI upgrades to `.touchID` and restores index -> stale GUI re-entering key with `(.absent, .exact(.unattended))`
            //    MUST be rejected without downgrading!
            try await keychain.store(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "missing-race",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-race-init",
                    accessPolicy: .unattended
                ),
                "seed-missing-race"
            )
            _ = try await store.updatePolicyAtomically(
                pluginID: "codex",
                providerID: "missing-race",
                newPolicy: .touchID,
                reason: "cli-upgrade-restore",
                keychain: keychain
            )
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "missing-race",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-stale-downgrade",
                        accessPolicy: .unattended
                    ),
                    reason: "stale-gui-missing-idx",
                    keychain: keychain,
                    expectedRevision: .absent,
                    expectedCurrentPolicy: .exact(.unattended)
                )
                Issue.record("Expected revisionMismatch when CLI restored index and upgraded to Touch ID")
            } catch let error as VaultError {
                guard case .revisionMismatch = error else {
                    Issue.record("Expected revisionMismatch, got \(error)")
                    return
                }
            }
            #expect(try keychain.storedPolicyThrowing("codex", "missing-race") == .touchID)
            #expect(try await keychain.load("codex", "missing-race", "verify").secret == "sk-race-init")

            // 3. R02 / R06 Path 2 (concurrent CLI upgrade hit index `partialCommit` — revision UNCHANGED!):
            //    Normal Remote entry (`rev1`) -> CLI switches to `.touchID` but `beforeCommit` fails (`partialCommit`).
            //    Keychain is now `.touchID` while index STILL has `rev1` & `.unattended`.
            //    Stale GUI rotating key OR switching policy with `expectedRevision: .exact(rev1)` +
            //    `expectedCurrentPolicy: .exact(.unattended)` MUST fail with `.revisionMismatch`!
            let partialSeed = try await store.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "partial-race",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-partial-init",
                    accessPolicy: .unattended
                ),
                reason: "seed-partial",
                keychain: keychain
            )
            let rev1 = try #require(partialSeed.revision)
            do {
                _ = try await store.updatePolicyAtomically(
                    pluginID: "codex",
                    providerID: "partial-race",
                    newPolicy: .touchID,
                    reason: "cli-upgrade-partial",
                    keychain: keychain,
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
                Issue.record("Expected partialCommit from injected rename failure")
            } catch VaultError.partialCommit {
                // Expected: Keychain upgraded to `.touchID`, index still has `rev1`.
            }
            #expect(store.metadata(pluginID: "codex", providerID: "partial-race")?.revision == rev1)
            #expect(try keychain.storedPolicyThrowing("codex", "partial-race") == .touchID)

            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "partial-race",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-stale-downgrade",
                        accessPolicy: .unattended
                    ),
                    reason: "stale-rotate-after-partial",
                    keychain: keychain,
                    expectedRevision: .exact(rev1),
                    expectedCurrentPolicy: .exact(.unattended)
                )
                Issue.record("Expected revisionMismatch even though index revision stayed rev1")
            } catch let error as VaultError {
                guard case .revisionMismatch = error else {
                    Issue.record("Expected revisionMismatch, got \(error)")
                    return
                }
            }
            do {
                _ = try await store.updatePolicyAtomically(
                    pluginID: "codex",
                    providerID: "partial-race",
                    newPolicy: .unattended,
                    reason: "stale-switch-after-partial",
                    keychain: keychain,
                    revisionExpectation: .exact(rev1),
                    expectedCurrentPolicy: .exact(.unattended)
                )
                Issue.record("Expected revisionMismatch on updatePolicyAtomically after partialCommit")
            } catch let error as VaultError {
                guard case .revisionMismatch = error else {
                    Issue.record("Expected revisionMismatch, got \(error)")
                    return
                }
            }
            #expect(try keychain.storedPolicyThrowing("codex", "partial-race") == .touchID)
            #expect(try await keychain.load("codex", "partial-race", "verify").secret == "sk-partial-init")

            // Verify CLI flag builder + parser support `--expect-current-policy`.
            let setArgs = VaultHelperClient.buildSetArguments(
                pluginID: "codex",
                providerID: "p1",
                normalizedURL: "https://example.com/v1",
                authHeader: .authorizationBearer,
                ifAbsent: true,
                policy: .unattended,
                expectedRevision: .absent,
                expectedCurrentPolicy: .exact(.unattended)
            )
            #expect(setArgs.contains("--expect-current-policy"))
            #expect(setArgs.contains("unattended"))
            let policyArgs = VaultHelperClient.buildSetPolicyArguments(
                pluginID: "codex",
                providerID: "p1",
                policy: .touchID,
                expectedRevision: .exact("rev-1"),
                expectedCurrentPolicy: .absent
            )
            #expect(policyArgs.contains("--expect-current-policy"))
            #expect(policyArgs.contains("none"))
            #expect(VaultCurrentPolicyExpectation.fromCLIFlag("none") == .absent)
            #expect(VaultCurrentPolicyExpectation.fromCLIFlag("touch-id") == .exact(.touchID))
            #expect(VaultCurrentPolicyExpectation.fromCLIFlag("unattended") == .exact(.unattended))

            // 4. R05 (Item 3): Targeted `syncPoliciesFromKeychain` probes orphaned Keychain credentials
            //    even when absent from BOTH `providers.json` and `additionalProviders`!
            try await keychain.store(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "orphan-p1",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-orphan",
                    accessPolicy: .unattended
                ),
                "seed-orphan"
            )
            let targetedWithPlugin = try store.syncPoliciesFromKeychain(
                keychain: keychain,
                pluginID: "codex",
                providerID: "orphan-p1"
            )
            #expect(targetedWithPlugin.allResolved == false)
            #expect(targetedWithPlugin.synced.isEmpty)
            let orphanEntry = try #require(targetedWithPlugin.unresolved.first(where: { $0.providerID == "orphan-p1" }))
            #expect(orphanEntry.indexPolicy == nil)
            #expect(orphanEntry.keychainPolicy == .unattended)

            // Sibling: targeted sync WITHOUT `--plugin` still finds the orphan under Codex!
            let targetedNoPlugin = try store.syncPoliciesFromKeychain(
                keychain: keychain,
                pluginID: nil,
                providerID: "orphan-p1"
            )
            #expect(targetedNoPlugin.allResolved == false)
            let orphanNoPlugin = try #require(targetedNoPlugin.unresolved.first(where: { $0.providerID == "orphan-p1" }))
            #expect(orphanNoPlugin.pluginID == "codex")
            #expect(orphanNoPlugin.keychainPolicy == .unattended)

            // Absent target with plugin reports unresolved (never `synced: true`); without plugin throws `.notFound`.
            let missingWithPlugin = try store.syncPoliciesFromKeychain(
                keychain: keychain,
                pluginID: "codex",
                providerID: "totally-missing"
            )
            #expect(missingWithPlugin.allResolved == false)
            #expect(missingWithPlugin.unresolved.count == 1)
            do {
                _ = try store.syncPoliciesFromKeychain(
                    keychain: keychain,
                    pluginID: nil,
                    providerID: "totally-missing"
                )
                Issue.record("Expected VaultError.notFound when providerID absent across all plugins")
            } catch VaultError.notFound {
                // Expected
            }

            // Preserved path: existing indexed provider reconciles cleanly to `allResolved == true`.
            let healthySync = try store.syncPoliciesFromKeychain(
                keychain: keychain,
                pluginID: "codex",
                providerID: "missing-ok"
            )
            #expect(healthySync.allResolved == true)
            #expect(healthySync.synced.count == 1)
            #expect(healthySync.unresolved.isEmpty)
        }

        @Test("R02, R05 & R06 (Round 4): Keychain-backed revision blocks same-policy partialCommit downgrade/overwrite/delete, kSecAttrComment persists revision, and cross-plugin --provider sync reports missing configured entries")
        func r02R05R06Round4KeychainRevisionAndCrossPluginSyncRegressions() async throws {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-r4-core-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let store = VaultMetadataStore(ctrlxRootDirectory: dir)
            let keychain = VaultKeychainClient.inMemory()

            // 1. R02 / R06: Strict credential A (`revA`, `.touchID`) -> CLI swaps to credential B (`revB`, same URL,
            //    same auth header, same `.touchID` policy) with `beforeCommit` failure (`partialCommit` -> index still `revA`).
            let seedA = try await store.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "same-policy-race",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-cred-A",
                    accessPolicy: .touchID
                ),
                reason: "seed-A",
                keychain: keychain,
                revision: "rev-A"
            )
            #expect(seedA.revision == "rev-A")
            #expect(try keychain.storedRevisionThrowing("codex", "same-policy-race") == "rev-A")

            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "same-policy-race",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-cred-B",
                        accessPolicy: .touchID
                    ),
                    reason: "cli-swap-B",
                    keychain: keychain,
                    revision: "rev-B",
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
                Issue.record("Expected partialCommit from injected rename failure")
            } catch VaultError.partialCommit {
                // Expected: Keychain holds B (`rev-B`), while providers.json still holds `rev-A`.
            }
            #expect(store.metadata(pluginID: "codex", providerID: "same-policy-race")?.revision == "rev-A")
            #expect(try keychain.storedRevisionThrowing("codex", "same-policy-race") == "rev-B")

            // (a) Stale GUI switching policy (`touchID -> unattended`) with `rev-A` MUST fail with `.revisionMismatch`!
            do {
                _ = try await store.updatePolicyAtomically(
                    pluginID: "codex",
                    providerID: "same-policy-race",
                    newPolicy: .unattended,
                    reason: "stale-switch-to-remote",
                    keychain: keychain,
                    revisionExpectation: .exact("rev-A"),
                    expectedCurrentPolicy: .exact(.touchID),
                    expectedBaseURL: "https://openrouter.ai/api/v1",
                    expectedAuthHeader: .authorizationBearer
                )
                Issue.record("Expected revisionMismatch on stale GUI policy switch after same-policy swap partialCommit")
            } catch VaultError.revisionMismatch {
                // Expected
            }

            // (b) Stale GUI rotating key with `rev-A` MUST ALSO fail with `.revisionMismatch`!
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "same-policy-race",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-stale-overwrite",
                        accessPolicy: .unattended
                    ),
                    reason: "stale-rotate",
                    keychain: keychain,
                    expectedRevision: .exact("rev-A"),
                    expectedCurrentPolicy: .exact(.touchID)
                )
                Issue.record("Expected revisionMismatch on stale GUI key rotation after same-policy swap partialCommit")
            } catch VaultError.revisionMismatch {
                // Expected
            }

            // (c) Stale conditional delete `removeSecretAtomically(expectedRevision: "rev-A")` MUST fail and preserve B!
            do {
                try await store.removeSecretAtomically(
                    pluginID: "codex",
                    providerID: "same-policy-race",
                    reason: "stale-rollback-delete",
                    keychain: keychain,
                    expectedRevision: "rev-A"
                )
                Issue.record("Expected revisionMismatch on conditional delete after same-policy swap partialCommit")
            } catch VaultError.revisionMismatch {
                // Expected
            }
            #expect(try keychain.storedPolicyThrowing("codex", "same-policy-race") == .touchID)
            #expect(try await keychain.load("codex", "same-policy-race", "verify").secret == "sk-cred-B")

            // (d) `syncPoliciesFromKeychain` reconciles index revision to Keychain's `rev-B` without prompting,
            //     allowing a freshly reloaded form (`rev-B`) to switch policy cleanly!
            let healed = try store.syncPoliciesFromKeychain(keychain: keychain, pluginID: "codex", providerID: "same-policy-race")
            #expect(healed.allResolved == true)
            #expect(store.metadata(pluginID: "codex", providerID: "same-policy-race")?.revision == "rev-B")
            let switchedFresh = try await store.updatePolicyAtomically(
                pluginID: "codex",
                providerID: "same-policy-race",
                newPolicy: .unattended,
                reason: "fresh-switch",
                keychain: keychain,
                revisionExpectation: .exact("rev-B"),
                expectedCurrentPolicy: .exact(.touchID),
                revision: "rev-C"
            )
            #expect(switchedFresh.revision == "rev-C")
            #expect(try keychain.storedRevisionThrowing("codex", "same-policy-race") == "rev-C")

            // 2. R02 / R06 (`LiveVaultKeychain` `kSecAttrComment` + encrypted `existing.revision` + legacy backward-compat):
            let slotData = LockedBox<[String: Data]>([:])
            let metaData = LockedBox<[String: Data]>([:])
            let slotComment = LockedBox<[String: String]>([:])
            let ops = LiveVaultKeychain.KeychainOperations(
                copyMatching: { query, outResult in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        guard let data = metaData.value[account] else { return errSecItemNotFound }
                        outResult?.pointee = data as CFData
                        return errSecSuccess
                    }
                    guard let data = slotData.value[account] else { return errSecItemNotFound }
                    if let wantData = q[kSecReturnData as String] as? Bool, wantData {
                        outResult?.pointee = data as CFData
                        return errSecSuccess
                    }
                    var dict: [String: Any] = [kSecAttrAccount as String: account]
                    if let comment = slotComment.value[account] {
                        dict[kSecAttrComment as String] = comment
                    }
                    outResult?.pointee = dict as CFDictionary
                    return errSecSuccess
                },
                update: { query, attrs in
                    let q = query as NSDictionary
                    let a = attrs as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaData.withValue { map in
                            guard map[account] != nil, let data = a[kSecValueData as String] as? Data else { return errSecItemNotFound }
                            map[account] = data
                            return errSecSuccess
                        }
                    }
                    let existed = slotData.withValue { map -> Bool in
                        guard map[account] != nil, let data = a[kSecValueData as String] as? Data else { return false }
                        map[account] = data
                        return true
                    }
                    guard existed else { return errSecItemNotFound }
                    if let comment = a[kSecAttrComment as String] as? String {
                        slotComment.withValue { $0[account] = comment }
                    }
                    return errSecSuccess
                },
                add: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String,
                          let data = q[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        metaData.withValue { $0[account] = data }
                        return errSecSuccess
                    }
                    slotData.withValue { $0[account] = data }
                    if let comment = q[kSecAttrComment as String] as? String {
                        slotComment.withValue { $0[account] = comment }
                    }
                    return errSecSuccess
                },
                delete: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        metaData.withValue { $0.removeValue(forKey: account) }
                        return errSecSuccess
                    }
                    slotData.withValue { $0.removeValue(forKey: account) }
                    slotComment.withValue { $0.removeValue(forKey: account) }
                    return errSecSuccess
                }
            )
            let context = LAContext()
            let accessGroup = "TEAM.com.gravtice.ctrlx.vault"
            try LiveVaultKeychain.storeAuthenticated(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "live-rev",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-live-1",
                    accessPolicy: .touchID,
                    revision: "kc-rev-1"
                ),
                accessGroup: accessGroup,
                context: context,
                operations: ops
            )
            #expect(try LiveVaultKeychain.storedRevision(pluginID: "codex", providerID: "live-rev", accessGroup: accessGroup, operations: ops) == "kc-rev-1")
            try LiveVaultKeychain.storeAuthenticated(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "live-rev",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-live-2",
                    accessPolicy: .touchID,
                    revision: "kc-rev-2"
                ),
                accessGroup: accessGroup,
                context: context,
                operations: ops
            )
            #expect(try LiveVaultKeychain.storedRevision(pluginID: "codex", providerID: "live-rev", accessGroup: accessGroup, operations: ops) == "kc-rev-2")
            // Stale `expectedRevision: .exact("kc-rev-1")` is rejected inside `updatePolicyAuthenticated`!
            do {
                _ = try LiveVaultKeychain.updatePolicyAuthenticated(
                    pluginID: "codex",
                    providerID: "live-rev",
                    newPolicy: .unattended,
                    expectedRevision: .exact("kc-rev-1"),
                    newRevision: "kc-rev-3",
                    accessGroup: accessGroup,
                    context: context,
                    operations: ops
                )
                Issue.record("Expected revisionMismatch inside updatePolicyAuthenticated")
            } catch VaultError.revisionMismatch {
                // Expected
            }
            #expect(try LiveVaultKeychain.storedPolicy(pluginID: "codex", providerID: "live-rev", accessGroup: accessGroup, operations: ops) == .touchID)
            // Preserved path: legacy item without revision (`revision: nil`) still switches and stamps new revision!
            try LiveVaultKeychain.storeAuthenticated(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "legacy-live",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-legacy-live",
                    accessPolicy: .touchID,
                    revision: nil
                ),
                accessGroup: accessGroup,
                context: context,
                operations: ops
            )
            #expect(try LiveVaultKeychain.storedRevision(pluginID: "codex", providerID: "legacy-live", accessGroup: accessGroup, operations: ops) == nil)
            _ = try LiveVaultKeychain.updatePolicyAuthenticated(
                pluginID: "codex",
                providerID: "legacy-live",
                newPolicy: .unattended,
                expectedRevision: .exact("pre-upgrade-index-rev"),
                newRevision: "kc-rev-4",
                accessGroup: accessGroup,
                context: context,
                operations: ops
            )
            #expect(try LiveVaultKeychain.storedRevision(pluginID: "codex", providerID: "legacy-live", accessGroup: accessGroup, operations: ops) == "kc-rev-4")

            // 3. R05 (Item 2): Cross-plugin `--provider openrouter` (without `--plugin`) where Codex is healthy,
            //    Claude Code is configured in settings but deleted from BOTH index & Keychain, AND Antigravity
            //    holds an unconfigured orphan in Keychain!
            let crossStore = VaultMetadataStore(ctrlxRootDirectory: dir.appendingPathComponent("cross", isDirectory: true))
            let crossKeychain = VaultKeychainClient.inMemory()
            _ = try await crossStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "openrouter",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-codex-or",
                    accessPolicy: .unattended
                ),
                reason: "seed-codex-or",
                keychain: crossKeychain
            )
            // Antigravity unconfigured orphan in Keychain ONLY (preserved orphan detection).
            try await crossKeychain.store(
                VaultProviderSecretRecord(
                    pluginID: "antigravity",
                    providerID: "openrouter",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .xGoogAPIKey,
                    secret: "sk-agy-orphan",
                    accessPolicy: .unattended
                ),
                "seed-agy-orphan"
            )
            let crossSync = try crossStore.syncPoliciesFromKeychain(
                keychain: crossKeychain,
                pluginID: nil,
                providerID: "openrouter",
                additionalProviders: [
                    (pluginID: "codex", providerID: "openrouter"),
                    (pluginID: "claude-code", providerID: "openrouter"),
                ]
            )
            #expect(crossSync.allResolved == false)
            #expect(crossSync.synced.count == 1)
            #expect(crossSync.synced.first?.pluginID == "codex")
            let claudeMissing = try #require(crossSync.unresolved.first(where: { $0.pluginID == "claude-code" && $0.providerID == "openrouter" }))
            #expect(claudeMissing.indexPolicy == nil)
            #expect(claudeMissing.keychainPolicy == nil)
            let agyOrphan = try #require(crossSync.unresolved.first(where: { $0.pluginID == "antigravity" && $0.providerID == "openrouter" }))
            #expect(agyOrphan.indexPolicy == nil)
            #expect(agyOrphan.keychainPolicy == .unattended)
        }

        @Test("R02, R03, R05 & R06 (Round 5): VaultExistsEvaluator checks Keychain revision, missing-index enforces expectedKeychainRevision, errSecInteractionNotAllowed fails closed, and inspectPolicies detects same-policy revision drift")
        func r02R03R05R06Round5ExistsUnreadableMissingIndexAndRevisionDesyncRegressions() async throws {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-r5-core-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let store = VaultMetadataStore(ctrlxRootDirectory: dir)
            let keychain = VaultKeychainClient.inMemory()

            // 1. R03 / R06 + R05: Seed A (`rev-A`, `.unattended`), then CLI swaps to B (`rev-B`, `.unattended`) with `partialCommit`!
            _ = try await store.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "exists-race",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-A",
                    accessPolicy: .unattended
                ),
                reason: "seed-A",
                keychain: keychain,
                revision: "rev-A"
            )
            let beforeSwap = try VaultExistsEvaluator.evaluate(
                pluginID: "codex",
                providerID: "exists-race",
                expectedURL: "https://openrouter.ai/api/v1",
                expectedAuth: .authorizationBearer,
                expectedRevision: "rev-A",
                expectedPolicy: .unattended,
                keychain: keychain,
                metadataStore: store
            )
            #expect(beforeSwap.exists == true)
            #expect(beforeSwap.metadataMatches == true)

            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "exists-race",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-B",
                        accessPolicy: .unattended
                    ),
                    reason: "swap-B",
                    keychain: keychain,
                    revision: "rev-B",
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
            } catch VaultError.partialCommit {
                // Expected
            }
            // `VaultExistsEvaluator` MUST reject stale `rev-A` even though index still has `rev-A` and policy is still `.unattended`!
            let afterSwap = try VaultExistsEvaluator.evaluate(
                pluginID: "codex",
                providerID: "exists-race",
                expectedURL: "https://openrouter.ai/api/v1",
                expectedAuth: .authorizationBearer,
                expectedRevision: "rev-A",
                expectedPolicy: .unattended,
                keychain: keychain,
                metadataStore: store
            )
            #expect(afterSwap.exists == true)
            #expect(afterSwap.metadataMatches == false)

            // R05: `inspectPolicies` detects same-policy revision drift (`rev-A` vs `rev-B`) BEFORE sync!
            let desyncedInspect = try store.inspectPolicies(keychain: keychain, pluginID: "codex")
            let driftEntry = try #require(desyncedInspect.first(where: { $0.providerID == "exists-race" }))
            #expect(driftEntry.indexPolicy == .unattended)
            #expect(driftEntry.keychainPolicy == .unattended)
            #expect(driftEntry.indexRevision == "rev-A")
            #expect(driftEntry.keychainRevision == "rev-B")
            #expect(driftEntry.isRevisionOutOfSync == true)
            #expect(driftEntry.isOutOfSync == true)

            // After `syncPoliciesFromKeychain`, revision aligns to `rev-B` and `isOutOfSync` clears!
            let syncHealed = try store.syncPoliciesFromKeychain(keychain: keychain, pluginID: "codex", providerID: "exists-race")
            #expect(syncHealed.allResolved == true)
            let postSyncInspect = try store.inspectPolicies(keychain: keychain, pluginID: "codex")
            let healedEntry = try #require(postSyncInspect.first(where: { $0.providerID == "exists-race" }))
            #expect(healedEntry.indexRevision == "rev-B")
            #expect(healedEntry.keychainRevision == "rev-B")
            #expect(healedEntry.isOutOfSync == false)

            // 2. R02 / R06: Missing-index recovery captures Keychain revision (`rev-M1`).
            //    If CLI swaps A -> B (`rev-M2`, same `.touchID` policy) with `partialCommit` (index STILL missing!),
            //    stale GUI passing `(.absent, expectedKeychainRevision: .exact("rev-M1"), .exact(.touchID))`
            //    MUST be rejected on BOTH key rotation AND policy switch to `.unattended`!
            try await keychain.store(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "missing-rev-race",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-M1",
                    accessPolicy: .touchID,
                    revision: "rev-M1"
                ),
                "seed-M1"
            )
            // Verify `inspectPolicies` surfaces `keychainRevision == "rev-M1"` for missing-index entry.
            let missingInspect = try store.inspectPolicies(
                keychain: keychain,
                pluginID: "codex",
                additionalProviders: [("codex", "missing-rev-race")]
            )
            let missingMatch = try #require(missingInspect.first(where: { $0.providerID == "missing-rev-race" }))
            #expect(missingMatch.indexPolicy == nil)
            #expect(missingMatch.keychainPolicy == .touchID)
            #expect(missingMatch.keychainRevision == "rev-M1")

            // CLI replaces M1 -> M2 (same `.touchID`) with `partialCommit` (index stays missing).
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "missing-rev-race",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-M2",
                        accessPolicy: .touchID
                    ),
                    reason: "cli-M2",
                    keychain: keychain,
                    revision: "rev-M2",
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
            } catch VaultError.partialCommit {
                // Expected
            }
            #expect(store.metadata(pluginID: "codex", providerID: "missing-rev-race") == nil)

            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "missing-rev-race",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-stale-rot",
                        accessPolicy: .unattended
                    ),
                    reason: "stale-missing-rotate",
                    keychain: keychain,
                    expectedRevision: .absent,
                    expectedKeychainRevision: .exact("rev-M1"),
                    expectedCurrentPolicy: .exact(.touchID)
                )
                Issue.record("Expected revisionMismatch on missing-index key rotation after same-policy swap")
            } catch VaultError.revisionMismatch {
                // Expected
            }
            do {
                _ = try await store.updatePolicyAtomically(
                    pluginID: "codex",
                    providerID: "missing-rev-race",
                    newPolicy: .unattended,
                    reason: "stale-missing-switch",
                    keychain: keychain,
                    revisionExpectation: .absent,
                    expectedKeychainRevision: .exact("rev-M1"),
                    expectedCurrentPolicy: .exact(.touchID)
                )
                Issue.record("Expected revisionMismatch on missing-index policy switch after same-policy swap")
            } catch VaultError.revisionMismatch {
                // Expected
            }
            #expect(try keychain.storedPolicyThrowing("codex", "missing-rev-race") == .touchID)
            #expect(try await keychain.load("codex", "missing-rev-race", "verify").secret == "sk-M2")

            // Preserved path: freshly reopened form carrying `rev-M2` succeeds on policy switch and restores index!
            let recoveredM2 = try await store.updatePolicyAtomically(
                pluginID: "codex",
                providerID: "missing-rev-race",
                newPolicy: .unattended,
                reason: "fresh-missing-switch",
                keychain: keychain,
                revisionExpectation: .absent,
                expectedKeychainRevision: .exact("rev-M2"),
                expectedCurrentPolicy: .exact(.touchID),
                revision: "rev-M3"
            )
            #expect(recoveredM2.revision == "rev-M3")
            #expect(store.metadata(pluginID: "codex", providerID: "missing-rev-race")?.revision == "rev-M3")

            // Verify CLI flag round-trip for `--expect-keychain-revision`.
            let kcSetArgs = VaultHelperClient.buildSetArguments(
                pluginID: "codex",
                providerID: "p1",
                normalizedURL: "https://example.com/v1",
                authHeader: .authorizationBearer,
                ifAbsent: true,
                policy: .touchID,
                expectedRevision: .absent,
                expectedKeychainRevision: .exact("rev-M1"),
                expectedCurrentPolicy: .exact(.touchID)
            )
            #expect(kcSetArgs.contains("--expect-keychain-revision"))
            #expect(kcSetArgs.contains("rev:rev-M1"))
            #expect(VaultRevisionExpectation.fromKeychainCLIFlag("none") == .absent)
            #expect(VaultRevisionExpectation.fromKeychainCLIFlag("legacy") == .legacyWithoutRevision)
            #expect(VaultRevisionExpectation.fromKeychainCLIFlag("rev:legacy") == .exact("legacy"))

            // 3. R02 / R06 (Finding 3): Non-interactive attribute query returning `errSecInteractionNotAllowed`
            //    MUST produce `.unreadable` (NOT `.legacyNoRevision`), blocking stale `exists`, `store`,
            //    `updatePolicy`, and `removeSecretAtomically` even when authenticated Keychain access succeeds!
            let slotData = LockedBox<[String: Data]>([:])
            let metaData = LockedBox<[String: Data]>([:])
            let slotComment = LockedBox<[String: String]>([:])
            let slotLabel = LockedBox<[String: String]>([:])
            let forceAttrUnreadable = LockedBox(false)
            let ops = LiveVaultKeychain.KeychainOperations(
                copyMatching: { query, outResult in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        guard let data = metaData.value[account] else { return errSecItemNotFound }
                        if forceAttrUnreadable.value {
                            return errSecInteractionNotAllowed
                        }
                        outResult?.pointee = data as CFData
                        return errSecSuccess
                    }
                    guard let data = slotData.value[account] else { return errSecItemNotFound }
                    if let wantData = q[kSecReturnData as String] as? Bool, wantData {
                        outResult?.pointee = data as CFData
                        return errSecSuccess
                    }
                    if forceAttrUnreadable.value {
                        return errSecInteractionNotAllowed
                    }
                    var dict: [String: Any] = [kSecAttrAccount as String: account]
                    if let comment = slotComment.value[account] {
                        dict[kSecAttrComment as String] = comment
                    }
                    if let label = slotLabel.value[account] {
                        dict[kSecAttrLabel as String] = label
                    }
                    outResult?.pointee = dict as CFDictionary
                    return errSecSuccess
                },
                update: { query, attrs in
                    let q = query as NSDictionary
                    let a = attrs as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaData.withValue { map in
                            guard map[account] != nil, let data = a[kSecValueData as String] as? Data else { return errSecItemNotFound }
                            map[account] = data
                            return errSecSuccess
                        }
                    }
                    let existed = slotData.withValue { map -> Bool in
                        guard map[account] != nil, let data = a[kSecValueData as String] as? Data else { return false }
                        map[account] = data
                        return true
                    }
                    guard existed else { return errSecItemNotFound }
                    if let comment = a[kSecAttrComment as String] as? String {
                        slotComment.withValue { $0[account] = comment }
                    }
                    if let label = a[kSecAttrLabel as String] as? String {
                        slotLabel.withValue { $0[account] = label }
                    }
                    return errSecSuccess
                },
                add: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String,
                          let data = q[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        metaData.withValue { $0[account] = data }
                        return errSecSuccess
                    }
                    slotData.withValue { $0[account] = data }
                    if let comment = q[kSecAttrComment as String] as? String {
                        slotComment.withValue { $0[account] = comment }
                    }
                    if let label = q[kSecAttrLabel as String] as? String {
                        slotLabel.withValue { $0[account] = label }
                    }
                    return errSecSuccess
                },
                delete: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        metaData.withValue { $0.removeValue(forKey: account) }
                        return errSecSuccess
                    }
                    slotData.withValue { $0.removeValue(forKey: account) }
                    slotComment.withValue { $0.removeValue(forKey: account) }
                    slotLabel.withValue { $0.removeValue(forKey: account) }
                    return errSecSuccess
                }
            )
            let context = LAContext()
            let accessGroup = "TEAM.com.gravtice.ctrlx.vault"
            let opsClient = VaultKeychainClient(
                capabilityStatus: { .available(accessGroup: accessGroup, teamID: "TEAM") },
                store: { record, _ in
                    try LiveVaultKeychain.storeAuthenticated(record, expectedRevision: .any, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                storeChecked: { record, expectedRev, _ in
                    try LiveVaultKeychain.storeAuthenticated(record, expectedRevision: expectedRev, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                load: { pluginID, providerID, _ in
                    let acct = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID, policy: .touchID)
                    var ref: CFTypeRef?
                    _ = ops.copyMatching([kSecAttrAccount as String: acct, kSecReturnData as String: true] as CFDictionary, &ref)
                    return try JSONDecoder().decode(VaultProviderSecretRecord.self, from: #require(ref as? Data))
                },
                delete: { pluginID, providerID, _ in
                    try LiveVaultKeychain.deleteAuthenticated(pluginID: pluginID, providerID: providerID, expectedRevision: .any, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                deleteChecked: { pluginID, providerID, expectedRev, _ in
                    try LiveVaultKeychain.deleteAuthenticated(pluginID: pluginID, providerID: providerID, expectedRevision: expectedRev, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                exists: { pluginID, providerID in
                    (try? LiveVaultKeychain.storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)) != nil
                },
                existsThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops) != nil
                },
                storedPolicyThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)
                },
                storedRevisionStateThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedRevisionState(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)
                },
                storedBindingStateThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedBindingState(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)
                },
                updatePolicy: { pluginID, providerID, newPolicy, _ in
                    try LiveVaultKeychain.updatePolicyAuthenticated(pluginID: pluginID, providerID: providerID, newPolicy: newPolicy, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                updatePolicyChecked: { pluginID, providerID, newPolicy, expectedURL, expectedAuth, expectedRev, newRev, _ in
                    try LiveVaultKeychain.updatePolicyAuthenticated(
                        pluginID: pluginID,
                        providerID: providerID,
                        newPolicy: newPolicy,
                        expectedBaseURL: expectedURL,
                        expectedAuthHeader: expectedAuth,
                        expectedRevision: expectedRev,
                        newRevision: newRev,
                        accessGroup: accessGroup,
                        context: LAContext(),
                        operations: ops
                    )
                },
                preflightUnattendedBinding: { _, _ in throw VaultError.touchIDRequired("strict") }
            )
            let unreadableStore = VaultMetadataStore(ctrlxRootDirectory: dir.appendingPathComponent("unreadable", isDirectory: true))
            // Seed index with `rev-A`, Keychain with `rev-B` (simulating `partialCommit`), then make attributes unreadable!
            try unreadableStore.upsert(.init(
                pluginID: "codex",
                providerID: "unreadable-item",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                revision: "rev-A",
                accessPolicy: .touchID
            ))
            try LiveVaultKeychain.storeAuthenticated(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "unreadable-item",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-B-protected",
                    accessPolicy: .touchID,
                    revision: "rev-B"
                ),
                accessGroup: accessGroup,
                context: context,
                operations: ops
            )
            forceAttrUnreadable.withValue { $0 = true }
            #expect(try LiveVaultKeychain.storedRevisionState(pluginID: "codex", providerID: "unreadable-item", accessGroup: accessGroup, operations: ops) == .unreadable)

            // (a) `VaultExistsEvaluator` fails closed on `.unreadable`!
            let unreadableExists = try VaultExistsEvaluator.evaluate(
                pluginID: "codex",
                providerID: "unreadable-item",
                expectedURL: "https://openrouter.ai/api/v1",
                expectedAuth: .authorizationBearer,
                expectedRevision: "rev-A",
                expectedPolicy: .touchID,
                keychain: opsClient,
                metadataStore: unreadableStore
            )
            #expect(unreadableExists.metadataMatches == false)
            #expect(unreadableExists.revisionUnreadable == true)

            // (b) `inspectPolicies` flags `keychainRevisionUnreadable == true` & `isOutOfSync == true`; `syncPoliciesFromKeychain` marks unresolved!
            let unreadableInspect = try unreadableStore.inspectPolicies(keychain: opsClient, pluginID: "codex")
            #expect(unreadableInspect.first?.keychainRevisionUnreadable == true)
            #expect(unreadableInspect.first?.isOutOfSync == true)
            let unreadableSync = try unreadableStore.syncPoliciesFromKeychain(keychain: opsClient, pluginID: "codex")
            #expect(unreadableSync.allResolved == false)

            // (c) Stale `storeSecretAtomically`, `updatePolicyAtomically`, and `removeSecretAtomically` with `rev-A` ALL fail closed!
            do {
                _ = try await unreadableStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "unreadable-item",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-stale-overwrite",
                        accessPolicy: .unattended
                    ),
                    reason: "stale-store",
                    keychain: opsClient,
                    expectedRevision: .exact("rev-A")
                )
                Issue.record("Expected revisionMismatch when attributes unreadable and encrypted payload holds rev-B")
            } catch VaultError.revisionMismatch {
                // Expected
            }
            do {
                _ = try await unreadableStore.updatePolicyAtomically(
                    pluginID: "codex",
                    providerID: "unreadable-item",
                    newPolicy: .unattended,
                    reason: "stale-switch",
                    keychain: opsClient,
                    revisionExpectation: .exact("rev-A")
                )
                Issue.record("Expected revisionMismatch on updatePolicyAtomically when payload holds rev-B")
            } catch VaultError.revisionMismatch {
                // Expected
            }
            do {
                try await unreadableStore.removeSecretAtomically(
                    pluginID: "codex",
                    providerID: "unreadable-item",
                    reason: "stale-delete",
                    keychain: opsClient,
                    expectedRevision: "rev-A"
                )
                Issue.record("Expected revisionMismatch on removeSecretAtomically when payload holds rev-B")
            } catch VaultError.revisionMismatch {
                // Expected
            }
            #expect(try await opsClient.load("codex", "unreadable-item", "verify").secret == "sk-B-protected")

            // (d) Preserved path: confirmed `.legacyNoRevision` (`errSecSuccess` + dict without `kSecAttrComment`)
            //     still works seamlessly for pre-upgrade Keychain items!
            forceAttrUnreadable.withValue { $0 = false }
            try LiveVaultKeychain.storeAuthenticated(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "true-legacy",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-true-legacy",
                    accessPolicy: .touchID,
                    revision: nil
                ),
                accessGroup: accessGroup,
                context: context,
                operations: ops
            )
            #expect(try LiveVaultKeychain.storedRevisionState(pluginID: "codex", providerID: "true-legacy", accessGroup: accessGroup, operations: ops) == .legacyNoRevision)
            try unreadableStore.upsert(.init(
                pluginID: "codex",
                providerID: "true-legacy",
                allowedBaseUrl: "https://openrouter.ai/api/v1",
                authHeader: .authorizationBearer,
                revision: "pre-rev-1",
                accessPolicy: .touchID
            ))
            let legacyExists = try VaultExistsEvaluator.evaluate(
                pluginID: "codex",
                providerID: "true-legacy",
                expectedURL: "https://openrouter.ai/api/v1",
                expectedAuth: .authorizationBearer,
                expectedRevision: "pre-rev-1",
                expectedPolicy: .touchID,
                keychain: opsClient,
                metadataStore: unreadableStore
            )
            #expect(legacyExists.metadataMatches == true)
            #expect(legacyExists.revisionUnreadable == false)
        }

        @Test("R03, R04, R05 & R06 (Round 6): Exists unreadable flag, dual-slot authoritative CAS rotation & delete, and URL/auth-header re-bind partialCommit sync guard")
        func r03R04R05R06Round6ExistsUnreadableDualSlotCASAndBindingMismatchSyncRegressions() async throws {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-r6-core-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            // 1. R04 / R06: Real `LiveVaultKeychain` dual-slot residue (`strict: rev-A`, `remote: rev-B`)
            //    MUST allow authoritative-revision GUI key rotation and conditional delete to heal both slots!
            //    Also simulates real macOS Data Protection Keychain where `.touchID` (`!hasPrefix("agent-provider-remote.")`)
            //    returns `errSecInteractionNotAllowed` for `kSecReturnAttributes` on the secret service while
            //    companion `com.gravtice.ctrlx.vault.meta` remains non-interactively readable!
            let slotData = LockedBox<[String: Data]>([:])
            let metaData = LockedBox<[String: Data]>([:])
            let slotComment = LockedBox<[String: String]>([:])
            let slotLabel = LockedBox<[String: String]>([:])
            let failDelete = LockedBox<[String: OSStatus]>([:])
            let strictSecretReturnsInteractionNotAllowed = LockedBox(false)
            let ops = LiveVaultKeychain.KeychainOperations(
                copyMatching: { query, outResult in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        guard let data = metaData.value[account] else { return errSecItemNotFound }
                        outResult?.pointee = data as CFData
                        return errSecSuccess
                    }
                    guard let data = slotData.value[account] else { return errSecItemNotFound }
                    if (q[kSecReturnData as String] as? Bool) == true {
                        outResult?.pointee = data as CFData
                        return errSecSuccess
                    }
                    if strictSecretReturnsInteractionNotAllowed.value && !account.hasPrefix("agent-provider-remote.") {
                        return errSecInteractionNotAllowed
                    }
                    var dict: [String: Any] = [kSecAttrAccount as String: account]
                    if let comment = slotComment.value[account] {
                        dict[kSecAttrComment as String] = comment
                    }
                    if let label = slotLabel.value[account] {
                        dict[kSecAttrLabel as String] = label
                    }
                    outResult?.pointee = dict as CFDictionary
                    return errSecSuccess
                },
                update: { query, attrs in
                    let q = query as NSDictionary
                    let a = attrs as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String,
                          let data = a[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaData.withValue { map in
                            guard map[account] != nil else { return errSecItemNotFound }
                            map[account] = data
                            return errSecSuccess
                        }
                    }
                    let existed = slotData.withValue { map -> Bool in
                        guard map[account] != nil else { return false }
                        map[account] = data
                        return true
                    }
                    guard existed else { return errSecItemNotFound }
                    if let comment = a[kSecAttrComment as String] as? String {
                        slotComment.withValue { $0[account] = comment }
                    }
                    if let label = a[kSecAttrLabel as String] as? String {
                        slotLabel.withValue { $0[account] = label }
                    }
                    return errSecSuccess
                },
                add: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String,
                          let data = q[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaData.withValue { map in
                            guard map[account] == nil else { return errSecDuplicateItem }
                            map[account] = data
                            return errSecSuccess
                        }
                    }
                    let inserted = slotData.withValue { map -> Bool in
                        guard map[account] == nil else { return false }
                        map[account] = data
                        return true
                    }
                    guard inserted else { return errSecDuplicateItem }
                    if let comment = q[kSecAttrComment as String] as? String {
                        slotComment.withValue { $0[account] = comment }
                    }
                    if let label = q[kSecAttrLabel as String] as? String {
                        slotLabel.withValue { $0[account] = label }
                    }
                    return errSecSuccess
                },
                delete: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        let existed = metaData.withValue { $0.removeValue(forKey: account) != nil }
                        return existed ? errSecSuccess : errSecItemNotFound
                    }
                    if let forced = failDelete.withValue({ $0.removeValue(forKey: account) }) {
                        return forced
                    }
                    let existed = slotData.withValue { $0.removeValue(forKey: account) != nil }
                    slotComment.withValue { $0.removeValue(forKey: account) }
                    slotLabel.withValue { $0.removeValue(forKey: account) }
                    return existed ? errSecSuccess : errSecItemNotFound
                }
            )
            let accessGroup = "TEAM.com.gravtice.ctrlx.vault"
            let strictSlot = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "dual-cas", policy: .touchID)
            let remoteSlot = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "dual-cas", policy: .unattended)
            let context = LAContext()

            let opsClient = VaultKeychainClient(
                capabilityStatus: { .available(accessGroup: accessGroup, teamID: "TEAM") },
                store: { record, _ in
                    try LiveVaultKeychain.storeAuthenticated(record, expectedRevision: .any, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                storeChecked: { record, expectedRev, _ in
                    try LiveVaultKeychain.storeAuthenticated(record, expectedRevision: expectedRev, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                load: { pluginID, providerID, _ in
                    let sAcct = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID, policy: .touchID)
                    let rAcct = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID, policy: .unattended)
                    var ref: CFTypeRef?
                    if ops.copyMatching([kSecAttrAccount as String: sAcct, kSecReturnData as String: true] as CFDictionary, &ref) == errSecSuccess,
                       let data = ref as? Data {
                        return try JSONDecoder().decode(VaultProviderSecretRecord.self, from: data)
                    }
                    ref = nil
                    if ops.copyMatching([kSecAttrAccount as String: rAcct, kSecReturnData as String: true] as CFDictionary, &ref) == errSecSuccess,
                       let data = ref as? Data {
                        return try JSONDecoder().decode(VaultProviderSecretRecord.self, from: data)
                    }
                    throw VaultError.notFound("missing")
                },
                delete: { pluginID, providerID, _ in
                    try LiveVaultKeychain.deleteAuthenticated(pluginID: pluginID, providerID: providerID, expectedRevision: .any, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                deleteChecked: { pluginID, providerID, expectedRev, _ in
                    try LiveVaultKeychain.deleteAuthenticated(pluginID: pluginID, providerID: providerID, expectedRevision: expectedRev, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                exists: { pluginID, providerID in
                    (try? LiveVaultKeychain.storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)) != nil
                },
                existsThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops) != nil
                },
                storedPolicyThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)
                },
                storedRevisionStateThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedRevisionState(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)
                },
                storedBindingStateThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedBindingState(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)
                },
                updatePolicy: { pluginID, providerID, newPolicy, _ in
                    try LiveVaultKeychain.updatePolicyAuthenticated(pluginID: pluginID, providerID: providerID, newPolicy: newPolicy, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                updatePolicyChecked: { pluginID, providerID, newPolicy, expectedURL, expectedAuth, expectedRev, newRev, _ in
                    try LiveVaultKeychain.updatePolicyAuthenticated(
                        pluginID: pluginID,
                        providerID: providerID,
                        newPolicy: newPolicy,
                        expectedBaseURL: expectedURL,
                        expectedAuthHeader: expectedAuth,
                        expectedRevision: expectedRev,
                        newRevision: newRev,
                        accessGroup: accessGroup,
                        context: LAContext(),
                        operations: ops
                    )
                },
                preflightUnattendedBinding: { pluginID, providerID in
                    try LiveVaultKeychain.preflightUnattendedBindingWithOperations(
                        pluginID: pluginID,
                        providerID: providerID,
                        accessGroup: accessGroup,
                        operations: ops
                    )
                }
            )

            let dualStore = VaultMetadataStore(ctrlxRootDirectory: dir.appendingPathComponent("dual", isDirectory: true))
            _ = try await dualStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "dual-cas",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-strict-A",
                    accessPolicy: .touchID
                ),
                reason: "seed-strict",
                keychain: opsClient,
                revision: "rev-A"
            )
            // Trigger touchID -> unattended switch with BOTH old-slot delete & rollback delete failing -> dual-slot (`rev-A` strict + `rev-B` remote)!
            failDelete.withValue { $0 = [strictSlot: errSecIO, remoteSlot: errSecIO] }
            do {
                _ = try LiveVaultKeychain.updatePolicyAuthenticated(
                    pluginID: "codex",
                    providerID: "dual-cas",
                    newPolicy: .unattended,
                    expectedRevision: .exact("rev-A"),
                    newRevision: "rev-B",
                    accessGroup: accessGroup,
                    context: context,
                    operations: ops
                )
                Issue.record("Expected partialCommit leaving dual slots")
            } catch VaultError.partialCommit {
                // Expected
            }
            #expect(slotData.value[strictSlot] != nil)
            #expect(slotData.value[remoteSlot] != nil)
            #expect(slotComment.value[strictSlot] == "rev-A")
            #expect(slotComment.value[remoteSlot] == "rev-B")
            #expect(try LiveVaultKeychain.storedPolicy(pluginID: "codex", providerID: "dual-cas", accessGroup: accessGroup, operations: ops) == .touchID)
            #expect(try LiveVaultKeychain.storedRevisionState(pluginID: "codex", providerID: "dual-cas", accessGroup: accessGroup, operations: ops) == .revision("rev-A"))

            // Preserved CAS guard: wrong expected revision (`rev-B` / `rev-stale`) MUST still reject against authoritative strict slot `rev-A`!
            #expect(throws: VaultError.self) {
                try LiveVaultKeychain.storeAuthenticated(
                    VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "dual-cas",
                        allowedBaseUrl: "https://openrouter.ai/api/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-wrong-rev",
                        accessPolicy: .touchID,
                        revision: "rev-wrong"
                    ),
                    expectedRevision: .exact("rev-B"),
                    accessGroup: accessGroup,
                    context: context,
                    operations: ops
                )
            }

            // GUI rotation passing authoritative `rev-A` SUCCEEDS, writes `sk-healed-C`, and cleans stale remote slot!
            let healedMeta = try await dualStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "dual-cas",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-healed-C",
                    accessPolicy: .touchID
                ),
                reason: "gui-rotate-heal",
                keychain: opsClient,
                revision: "rev-C",
                expectedRevision: .exact("rev-A"),
                expectedKeychainRevision: .exact("rev-A"),
                expectedCurrentPolicy: .exact(.touchID)
            )
            #expect(healedMeta.revision == "rev-C")
            #expect(slotData.value[strictSlot] != nil)
            #expect(slotData.value[remoteSlot] == nil)
            #expect(try await opsClient.load("codex", "dual-cas", "verify").secret == "sk-healed-C")

            // Sibling path: dual-slot residue (`strict: rev-C`, `remote: rev-D`) with conditional `deleteAuthenticated`!
            failDelete.withValue { $0 = [strictSlot: errSecIO, remoteSlot: errSecIO] }
            do {
                _ = try LiveVaultKeychain.updatePolicyAuthenticated(
                    pluginID: "codex",
                    providerID: "dual-cas",
                    newPolicy: .unattended,
                    expectedRevision: .exact("rev-C"),
                    newRevision: "rev-D",
                    accessGroup: accessGroup,
                    context: context,
                    operations: ops
                )
            } catch VaultError.partialCommit {
                // Expected
            }
            #expect(slotData.value[strictSlot] != nil && slotData.value[remoteSlot] != nil)
            try await dualStore.removeSecretAtomically(
                pluginID: "codex",
                providerID: "dual-cas",
                reason: "conditional-delete-dual",
                keychain: opsClient,
                expectedRevision: "rev-C"
            )
            #expect(slotData.value[strictSlot] == nil && slotData.value[remoteSlot] == nil)

            // 2. R05: URL A -> URL B and Claude auth-header re-bind `partialCommit` MUST NOT be falsely synced!
            let syncStore = VaultMetadataStore(ctrlxRootDirectory: dir.appendingPathComponent("rebind", isDirectory: true))
            let memKeychain = VaultKeychainClient.inMemory()

            // (a) Codex Remote URL A -> URL B `partialCommit`
            let codexA = try await syncStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "url-rebind",
                    allowedBaseUrl: "https://url-a.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-url-a",
                    accessPolicy: .unattended
                ),
                reason: "seed-url-a",
                keychain: memKeychain,
                revision: "rev-url-A"
            )
            do {
                _ = try await syncStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "url-rebind",
                        allowedBaseUrl: "https://url-b.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-url-b",
                        accessPolicy: .unattended
                    ),
                    reason: "rebind-url-b-partial",
                    keychain: memKeychain,
                    revision: "rev-url-B",
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
                Issue.record("Expected partialCommit on URL re-bind")
            } catch VaultError.partialCommit {
                // Expected
            }
            let urlInspected = try syncStore.inspectPolicies(keychain: memKeychain, pluginID: "codex")
            let urlInspectEntry = try #require(urlInspected.first(where: { $0.providerID == "url-rebind" }))
            #expect(urlInspectEntry.bindingMismatch == true)
            #expect(urlInspectEntry.isOutOfSync == true)

            let urlSync = try syncStore.syncPoliciesFromKeychain(keychain: memKeychain, pluginID: "codex", providerID: "url-rebind")
            #expect(urlSync.allResolved == false)
            #expect(urlSync.synced.isEmpty)
            #expect(urlSync.unresolved.count == 1)
            #expect(urlSync.unresolved.first?.bindingMismatch == true)
            // Index MUST keep original `rev-url-A` & `url-a` (never adopt `rev-url-B` onto stale `url-a`!).
            #expect(syncStore.metadata(pluginID: "codex", providerID: "url-rebind")?.revision == codexA.revision)
            #expect(syncStore.metadata(pluginID: "codex", providerID: "url-rebind")?.allowedBaseUrl == "https://url-a.example/v1")

            let existsAfterURLRebind = try VaultExistsEvaluator.evaluate(
                pluginID: "codex",
                providerID: "url-rebind",
                expectedURL: "https://url-a.example/v1",
                expectedAuth: .authorizationBearer,
                expectedRevision: nil,
                expectedPolicy: .unattended,
                keychain: memKeychain,
                metadataStore: syncStore
            )
            #expect(existsAfterURLRebind.metadataMatches == false)
            #expect(existsAfterURLRebind.revisionUnreadable == false)

            // (b) Claude Code `x_api_key` -> `anthropic_auth_token` (same URL!) `partialCommit`
            _ = try await syncStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "claude-code",
                    providerID: "auth-rebind",
                    allowedBaseUrl: "https://claude-gw.example/v1",
                    authHeader: .xAPIKey,
                    secret: "sk-claude-1",
                    accessPolicy: .touchID
                ),
                reason: "seed-claude",
                keychain: memKeychain,
                revision: "rev-cl-A"
            )
            do {
                _ = try await syncStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "claude-code",
                        providerID: "auth-rebind",
                        allowedBaseUrl: "https://claude-gw.example/v1",
                        authHeader: .anthropicAuthToken,
                        secret: "sk-claude-2",
                        accessPolicy: .touchID
                    ),
                    reason: "rebind-claude-auth-partial",
                    keychain: memKeychain,
                    revision: "rev-cl-B",
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
                Issue.record("Expected partialCommit on Claude auth header re-bind")
            } catch VaultError.partialCommit {
                // Expected
            }
            let claudeSync = try syncStore.syncPoliciesFromKeychain(keychain: memKeychain, pluginID: "claude-code", providerID: "auth-rebind")
            #expect(claudeSync.allResolved == false)
            #expect(claudeSync.unresolved.first?.bindingMismatch == true)
            #expect(syncStore.metadata(pluginID: "claude-code", providerID: "auth-rebind")?.revision == "rev-cl-A")
            #expect(syncStore.metadata(pluginID: "claude-code", providerID: "auth-rebind")?.authHeader == .xAPIKey)

            // (c) Pre-upgrade `.unattended` item without `kSecAttrLabel` falls back to `preflightUnattendedBinding`
            //     and STILL detects URL mismatch without prompting Touch ID!
            let preUpgradeStore = VaultMetadataStore(ctrlxRootDirectory: dir.appendingPathComponent("preupgrade", isDirectory: true))
            _ = try await preUpgradeStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "pre-remote",
                    allowedBaseUrl: "https://url-a.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-pre-a",
                    accessPolicy: .unattended
                ),
                reason: "seed-pre-remote",
                keychain: opsClient,
                revision: "rev-pre-A"
            )
            do {
                _ = try await preUpgradeStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "pre-remote",
                        allowedBaseUrl: "https://url-b.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-pre-b",
                        accessPolicy: .unattended
                    ),
                    reason: "rebind-pre-remote",
                    keychain: opsClient,
                    revision: "rev-pre-B",
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
            } catch VaultError.partialCommit {
                // Expected
            }
            // Strip companion metadata AND `kSecAttrLabel` to simulate a pre-upgrade `.unattended` Keychain entry.
            let preRemoteAcct = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "pre-remote", policy: .unattended)
            metaData.withValue { $0.removeValue(forKey: preRemoteAcct) }
            slotLabel.withValue { $0.removeValue(forKey: preRemoteAcct) }
            let preRemoteSync = try preUpgradeStore.syncPoliciesFromKeychain(keychain: opsClient, pluginID: "codex", providerID: "pre-remote")
            #expect(preRemoteSync.allResolved == false)
            #expect(preRemoteSync.unresolved.first?.bindingMismatch == true)

            // (d) Pre-upgrade `.touchID` item without companion metadata / `kSecAttrLabel` (even when real macOS
            //     Data Protection Keychain returns `errSecInteractionNotAllowed` for `kSecReturnAttributes` on the
            //     `.userPresence` secret slot!): healthy unchanged stays synced (`isOutOfSync == false`), while
            //     drifted revision without binding label fails closed (`bindingUnverifiable == true`), AND newly
            //     saved `.touchID` items with companion metadata detect URL re-bind `partialCommit` non-interactively!
            _ = try await preUpgradeStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "pre-touch",
                    allowedBaseUrl: "https://url-a.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-pre-touch",
                    accessPolicy: .touchID
                ),
                reason: "seed-pre-touch",
                keychain: opsClient,
                revision: "rev-pt-1"
            )
            let preTouchAcct = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "pre-touch", policy: .touchID)
            metaData.withValue { $0.removeValue(forKey: preTouchAcct) }
            slotLabel.withValue { $0.removeValue(forKey: preTouchAcct) }
            // Simulate real macOS `.userPresence` behavior: `kSecReturnAttributes` returns `-25308` on strict slot!
            strictSecretReturnsInteractionNotAllowed.withValue { $0 = true }
            let realMacOSLegacyInspect = try preUpgradeStore.inspectPolicies(keychain: opsClient, pluginID: "codex")
            let realMacOSLegacyEntry = try #require(realMacOSLegacyInspect.first(where: { $0.providerID == "pre-touch" }))
            #expect(realMacOSLegacyEntry.keychainPolicy == .touchID)
            #expect(realMacOSLegacyEntry.keychainRevisionUnreadable == false)
            #expect(realMacOSLegacyEntry.isOutOfSync == false)
            let realMacOSLegacySync = try preUpgradeStore.syncPoliciesFromKeychain(keychain: opsClient, pluginID: "codex", providerID: "pre-touch")
            #expect(realMacOSLegacySync.allResolved == true)

            // Now save a current `.touchID` item (writes companion metadata!) and trigger URL A -> URL B `partialCommit`
            // while `.userPresence` secret slot STILL returns `-25308` for `kSecReturnAttributes`!
            _ = try await preUpgradeStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "real-macos-touch",
                    allowedBaseUrl: "https://url-a.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-rm-a",
                    accessPolicy: .touchID
                ),
                reason: "seed-rm-a",
                keychain: opsClient,
                revision: "rev-rm-A"
            )
            do {
                _ = try await preUpgradeStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "real-macos-touch",
                        allowedBaseUrl: "https://url-b.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-rm-b",
                        accessPolicy: .touchID
                    ),
                    reason: "rebind-rm-b",
                    keychain: opsClient,
                    revision: "rev-rm-B",
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
            } catch VaultError.partialCommit {
                // Expected
            }
            let realMacOSTouchSync = try preUpgradeStore.syncPoliciesFromKeychain(keychain: opsClient, pluginID: "codex", providerID: "real-macos-touch")
            #expect(realMacOSTouchSync.allResolved == false)
            #expect(realMacOSTouchSync.unresolved.first?.bindingMismatch == true)
            #expect(preUpgradeStore.metadata(pluginID: "codex", providerID: "real-macos-touch")?.revision == "rev-rm-A")

            // Simulate revision drift on pre-upgrade `.touchID` entry with readable revision but no binding label: MUST NOT falsely sync!
            strictSecretReturnsInteractionNotAllowed.withValue { $0 = false }
            slotComment.withValue { $0[preTouchAcct] = "rev-pt-2" }
            let driftedLegacySync = try preUpgradeStore.syncPoliciesFromKeychain(keychain: opsClient, pluginID: "codex", providerID: "pre-touch")
            #expect(driftedLegacySync.allResolved == false)
            #expect(driftedLegacySync.unresolved.first?.bindingUnverifiable == true)
            #expect(preUpgradeStore.metadata(pluginID: "codex", providerID: "pre-touch")?.revision == "rev-pt-1")

            // (e) Preserved normal path: same-URL + same-authHeader key rotation `partialCommit` STILL heals cleanly!
            _ = try await syncStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "same-url-heal",
                    allowedBaseUrl: "https://same-url.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-same-1",
                    accessPolicy: .unattended
                ),
                reason: "seed-same",
                keychain: memKeychain,
                revision: "rev-same-1"
            )
            do {
                _ = try await syncStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "same-url-heal",
                        allowedBaseUrl: "https://same-url.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-same-2",
                        accessPolicy: .unattended
                    ),
                    reason: "rotate-same-partial",
                    keychain: memKeychain,
                    revision: "rev-same-2",
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
            } catch VaultError.partialCommit {
                // Expected
            }
            let sameHealed = try syncStore.syncPoliciesFromKeychain(keychain: memKeychain, pluginID: "codex", providerID: "same-url-heal")
            #expect(sameHealed.allResolved == true)
            #expect(sameHealed.unresolved.isEmpty)
            #expect(syncStore.metadata(pluginID: "codex", providerID: "same-url-heal")?.revision == "rev-same-2")
        }

        @Test("R03, R04 & R06 (Round 7): Companion metadata write-ahead pending marker fails closed on finalize errSecIO, and metadata delete failures surface explicitly with idempotent retry")
        func r03R04R06Round7CompanionMetaWriteAheadAndDeleteCleanupRegressions() async throws {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-r7-meta-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let slotData = LockedBox<[String: Data]>([:])
            let metaData = LockedBox<[String: Data]>([:])
            // Fault injectors keyed by `(service, account)` or sequenced call counters.
            let failMetaUpdateRemaining = LockedBox<[OSStatus?]>([])
            let failSecretUpdate = LockedBox<OSStatus?>(nil)
            let failSecretDelete = LockedBox<[String: OSStatus]>([:])
            let failMetaDelete = LockedBox<[String: OSStatus]>([:])
            let deleteOrder = LockedBox<[String]>([])

            let ops = LiveVaultKeychain.KeychainOperations(
                copyMatching: { query, outResult in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        guard let data = metaData.value[account] else { return errSecItemNotFound }
                        outResult?.pointee = data as CFData
                        return errSecSuccess
                    }
                    guard let data = slotData.value[account] else { return errSecItemNotFound }
                    if (q[kSecReturnData as String] as? Bool) == true {
                        outResult?.pointee = data as CFData
                        return errSecSuccess
                    }
                    // Simulate real macOS `.userPresence` attribute behavior on strict slots.
                    if !account.hasPrefix("agent-provider-remote.") {
                        return errSecInteractionNotAllowed
                    }
                    outResult?.pointee = [kSecAttrAccount as String: account] as CFDictionary
                    return errSecSuccess
                },
                update: { query, attrs in
                    let q = query as NSDictionary
                    let a = attrs as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String,
                          let data = a[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        let injected = failMetaUpdateRemaining.withValue { queue -> OSStatus? in
                            guard !queue.isEmpty else { return nil }
                            return queue.removeFirst()
                        }
                        if let injected {
                            return injected
                        }
                        return metaData.withValue { map in
                            guard map[account] != nil else { return errSecItemNotFound }
                            map[account] = data
                            return errSecSuccess
                        }
                    }
                    if let forced = failSecretUpdate.withValue({ let v = $0; $0 = nil; return v }) {
                        return forced
                    }
                    return slotData.withValue { map in
                        guard map[account] != nil else { return errSecItemNotFound }
                        map[account] = data
                        return errSecSuccess
                    }
                },
                add: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String,
                          let data = q[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaData.withValue { map in
                            guard map[account] == nil else { return errSecDuplicateItem }
                            map[account] = data
                            return errSecSuccess
                        }
                    }
                    return slotData.withValue { map in
                        guard map[account] == nil else { return errSecDuplicateItem }
                        map[account] = data
                        return errSecSuccess
                    }
                },
                delete: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        if let forced = failMetaDelete.withValue({ $0.removeValue(forKey: account) }) {
                            deleteOrder.withValue { $0.append("meta-fail:\(account)") }
                            return forced
                        }
                        let existed = metaData.withValue { $0.removeValue(forKey: account) != nil }
                        deleteOrder.withValue { $0.append("meta:\(account)") }
                        return existed ? errSecSuccess : errSecItemNotFound
                    }
                    if let forced = failSecretDelete.withValue({ $0.removeValue(forKey: account) }) {
                        deleteOrder.withValue { $0.append("secret-fail:\(account)") }
                        return forced
                    }
                    let existed = slotData.withValue { $0.removeValue(forKey: account) != nil }
                    deleteOrder.withValue { $0.append("secret:\(account)") }
                    return existed ? errSecSuccess : errSecItemNotFound
                }
            )

            let accessGroup = "TEAM.com.gravtice.ctrlx.vault"
            let opsClient = VaultKeychainClient(
                capabilityStatus: { .available(accessGroup: accessGroup, teamID: "TEAM") },
                store: { record, _ in
                    try LiveVaultKeychain.storeAuthenticated(record, expectedRevision: .any, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                storeChecked: { record, expectedRev, _ in
                    try LiveVaultKeychain.storeAuthenticated(record, expectedRevision: expectedRev, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                load: { pluginID, providerID, _ in
                    for policy in [VaultAccessPolicy.touchID, .unattended] {
                        let acct = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID, policy: policy)
                        var ref: CFTypeRef?
                        if ops.copyMatching([kSecAttrService as String: VaultLaunchSpec.keychainService, kSecAttrAccount as String: acct, kSecReturnData as String: true] as CFDictionary, &ref) == errSecSuccess,
                           let data = ref as? Data {
                            return try JSONDecoder().decode(VaultProviderSecretRecord.self, from: data)
                        }
                    }
                    throw VaultError.notFound("missing")
                },
                delete: { pluginID, providerID, _ in
                    try LiveVaultKeychain.deleteAuthenticated(pluginID: pluginID, providerID: providerID, expectedRevision: .any, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                deleteChecked: { pluginID, providerID, expectedRev, _ in
                    try LiveVaultKeychain.deleteAuthenticated(pluginID: pluginID, providerID: providerID, expectedRevision: expectedRev, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                exists: { pluginID, providerID in
                    (try? LiveVaultKeychain.storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)) != nil
                },
                existsThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops) != nil
                },
                storedPolicyThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)
                },
                storedRevisionStateThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedRevisionState(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)
                },
                storedBindingStateThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedBindingState(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)
                },
                updatePolicy: { pluginID, providerID, newPolicy, _ in
                    try LiveVaultKeychain.updatePolicyAuthenticated(pluginID: pluginID, providerID: providerID, newPolicy: newPolicy, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                updatePolicyChecked: { pluginID, providerID, newPolicy, expectedURL, expectedAuth, expectedRev, newRev, _ in
                    try LiveVaultKeychain.updatePolicyAuthenticated(
                        pluginID: pluginID,
                        providerID: providerID,
                        newPolicy: newPolicy,
                        expectedBaseURL: expectedURL,
                        expectedAuthHeader: expectedAuth,
                        expectedRevision: expectedRev,
                        newRevision: newRev,
                        accessGroup: accessGroup,
                        context: LAContext(),
                        operations: ops
                    )
                },
                preflightUnattendedBinding: { pluginID, providerID in
                    try LiveVaultKeychain.preflightUnattendedBindingWithOperations(
                        pluginID: pluginID,
                        providerID: providerID,
                        accessGroup: accessGroup,
                        operations: ops
                    )
                }
            )

            let store = VaultMetadataStore(ctrlxRootDirectory: dir)
            let strictAcct = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "meta-p1", policy: .touchID)
            let remoteAcct = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "meta-p1", policy: .unattended)

            // Seed committed `(sk-A, rev-A, .touchID)`.
            _ = try await store.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "meta-p1",
                    allowedBaseUrl: "https://url-a.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-A",
                    accessPolicy: .touchID
                ),
                reason: "seed-A",
                keychain: opsClient,
                revision: "rev-A"
            )

            // 1a. Phase 1 write-ahead `keychainMetaService` update fails with `errSecIO` BEFORE secret mutation:
            //     secret stays `sk-A`, index stays `rev-A`, throws `keychainFailure(errSecIO)` (no silent drift).
            failMetaUpdateRemaining.withValue { $0 = [errSecIO] }
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "meta-p1",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-never-written",
                        accessPolicy: .touchID
                    ),
                    reason: "phase1-fail",
                    keychain: opsClient,
                    revision: "rev-fail1"
                )
                Issue.record("Expected keychainFailure on phase-1 meta write-ahead error")
            } catch VaultError.keychainFailure(errSecIO) {
                // Expected
            }
            #expect(try await opsClient.load("codex", "meta-p1", "verify").secret == "sk-A")
            #expect(try opsClient.storedRevisionStateThrowing("codex", "meta-p1") == .revision("rev-A"))

            // 1b. Phase 2 secret write fails after Phase 1 marked `pending: true` -> prior meta `rev-A` cleanly restored!
            failSecretUpdate.withValue { $0 = errSecUserCanceled }
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "meta-p1",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-cancelled",
                        accessPolicy: .touchID
                    ),
                    reason: "phase2-cancel",
                    keychain: opsClient,
                    revision: "rev-cancel"
                )
                Issue.record("Expected userCancelled")
            } catch VaultError.userCancelled {
                // Expected
            }
            #expect(try await opsClient.load("codex", "meta-p1", "verify").secret == "sk-A")
            #expect(try opsClient.storedRevisionStateThrowing("codex", "meta-p1") == .revision("rev-A"))
            #expect(try store.inspectPolicies(keychain: opsClient, pluginID: "codex").allSatisfy { !$0.isOutOfSync })

            // 1c. R03 / R06 P1 exact trigger: Phase 1 succeeds (`nil`), Phase 2 secret updates in-place to `sk-B`/`rev-B`,
            //     then Phase 3 finalize `keychainMetaService` update returns `errSecIO`!
            //     `exists` MUST NOT confirm stale `rev-A`, migration MUST keep checkpoint/Legacy Key, and `sync` MUST reject!
            failMetaUpdateRemaining.withValue { $0 = [nil, errSecIO] }
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "meta-p1",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-B",
                        accessPolicy: .touchID
                    ),
                    reason: "phase3-finalize-fail",
                    keychain: opsClient,
                    revision: "rev-B"
                )
                Issue.record("Expected partialCommit when finalize meta update fails after in-place secret update")
            } catch VaultError.partialCommit {
                // Expected
            }
            // Secret is now `sk-B`, index still `rev-A`, companion metadata stays `pending: true` -> `.pending(target: rev-B, prior: rev-A)`!
            #expect(try await opsClient.load("codex", "meta-p1", "verify").secret == "sk-B")
            #expect(store.metadata(pluginID: "codex", providerID: "meta-p1")?.revision == "rev-A")
            #expect(try opsClient.storedRevisionStateThrowing("codex", "meta-p1") == .pending(targetRevision: "rev-B", priorRevision: "rev-A"))
            #expect(try opsClient.storedBindingStateThrowing("codex", "meta-p1") == .unreadable)

            let existsAfterMetaFail = try VaultExistsEvaluator.evaluate(
                pluginID: "codex",
                providerID: "meta-p1",
                expectedURL: "https://url-a.example/v1",
                expectedAuth: .authorizationBearer,
                expectedRevision: "rev-A",
                expectedPolicy: .touchID,
                keychain: opsClient,
                metadataStore: store
            )
            #expect(existsAfterMetaFail.exists == true)
            #expect(existsAfterMetaFail.metadataMatches == false)
            #expect(existsAfterMetaFail.revisionUnreadable == true)
            #expect(throws: VaultError.self) {
                _ = try existsAfterMetaFail.requireVerifiedMatch(pluginID: "codex", providerID: "meta-p1")
            }

            let inspectAfterMetaFail = try store.inspectPolicies(keychain: opsClient, pluginID: "codex")
            let desyncEntry = try #require(inspectAfterMetaFail.first(where: { $0.providerID == "meta-p1" }))
            #expect(desyncEntry.isOutOfSync == true)
            #expect(desyncEntry.keychainRevisionUnreadable == true)
            #expect(desyncEntry.keychainPendingRevision == "rev-B")
            #expect(desyncEntry.bindingUnverifiable == true)

            let syncAfterMetaFail = try store.syncPoliciesFromKeychain(keychain: opsClient, pluginID: "codex", providerID: "meta-p1")
            #expect(syncAfterMetaFail.allResolved == false)
            #expect(syncAfterMetaFail.synced.isEmpty)

            // R05 / R06: Re-saving using the REAL GUI Edit expectation derived from `inspectPolicies`
            // cleanly commits `rev-C` (`pending: false`) and heals both Keychain metadata and index!
            let guiKeychainExp = desyncEntry.editorKeychainRevisionExpectation(
                indexMetadata: store.metadata(pluginID: "codex", providerID: "meta-p1")
            )
            #expect(guiKeychainExp == .exact("rev-B"))
            let healedC = try await store.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "meta-p1",
                    allowedBaseUrl: "https://url-a.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-C",
                    accessPolicy: .touchID
                ),
                reason: "heal-C",
                keychain: opsClient,
                revision: "rev-C",
                expectedRevision: .exact("rev-A"),
                expectedKeychainRevision: guiKeychainExp,
                expectedCurrentPolicy: .exact(.touchID)
            )
            #expect(healedC.revision == "rev-C")
            #expect(try opsClient.storedRevisionStateThrowing("codex", "meta-p1") == .revision("rev-C"))
            #expect(try store.inspectPolicies(keychain: opsClient, pluginID: "codex").allSatisfy { !$0.isOutOfSync })

            // 1d. Sibling path: cross-slot `updatePolicyAuthenticated` finalize failure rolls back new secret & pending meta!
            //     (`metaData[remoteAcct]` does not exist yet: Phase 1 calls `update` -> `errSecItemNotFound` then `add` succeeds;
            //     Phase 3 calls `update` -> inject `errSecIO` on that update!)
            failMetaUpdateRemaining.withValue { $0 = [nil, errSecIO] }
            do {
                _ = try await store.updatePolicyAtomically(
                    pluginID: "codex",
                    providerID: "meta-p1",
                    newPolicy: .unattended,
                    reason: "switch-finalize-fail",
                    keychain: opsClient,
                    expectedRevision: "rev-C"
                )
                Issue.record("Expected error when destination meta finalize fails on cross-slot switch")
            } catch VaultError.keychainFailure(errSecIO) {
                // Expected cleanly rolled back!
            }
            #expect(slotData.value[remoteAcct] == nil)
            #expect(metaData.value[remoteAcct] == nil)
            #expect(slotData.value[strictAcct] != nil)
            #expect(try opsClient.storedPolicyThrowing("codex", "meta-p1") == .touchID)
            #expect(try opsClient.storedRevisionStateThrowing("codex", "meta-p1") == .revision("rev-C"))

            // 2a. R04 P3: Cross-slot `updatePolicyAuthenticated` where previous secret delete succeeds
            //     but previous companion metadata delete returns `errSecIO` -> MUST throw `partialCommit`!
            failMetaDelete.withValue { $0 = [strictAcct: errSecIO] }
            do {
                _ = try LiveVaultKeychain.updatePolicyAuthenticated(
                    pluginID: "codex",
                    providerID: "meta-p1",
                    newPolicy: .unattended,
                    expectedRevision: .exact("rev-C"),
                    newRevision: "rev-D",
                    accessGroup: accessGroup,
                    context: LAContext(),
                    operations: ops
                )
                Issue.record("Expected partialCommit when previous companion metadata delete fails")
            } catch VaultError.partialCommit {
                // Expected
            }
            #expect(slotData.value[strictAcct] == nil)
            #expect(metaData.value[strictAcct] != nil)
            #expect(slotData.value[remoteAcct] != nil)
            // R04 P3: Retrying the SAME target policy (`.unattended`) MUST self-heal orphaned `metaData[strictAcct]`!
            _ = try LiveVaultKeychain.updatePolicyAuthenticated(
                pluginID: "codex",
                providerID: "meta-p1",
                newPolicy: .unattended,
                expectedRevision: .exact("rev-D"),
                newRevision: "rev-D",
                accessGroup: accessGroup,
                context: LAContext(),
                operations: ops
            )
            #expect(metaData.value[strictAcct] == nil)
            #expect(slotData.value[remoteAcct] != nil)

            // 2b. R04 P3: Cross-slot `storeAuthenticated` rollback where previous secret delete fails ->
            //     new destination secret rolled back, but destination metadata delete returns `errSecIO` -> MUST throw `partialCommit`!
            failSecretDelete.withValue { $0 = [remoteAcct: errSecIO] }
            failMetaDelete.withValue { $0 = [strictAcct: errSecIO] }
            do {
                try LiveVaultKeychain.storeAuthenticated(
                    VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "meta-p1",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-E",
                        accessPolicy: .touchID,
                        revision: "rev-E"
                    ),
                    expectedRevision: .exact("rev-D"),
                    accessGroup: accessGroup,
                    context: LAContext(),
                    operations: ops
                )
                Issue.record("Expected partialCommit when rollback metadata cleanup fails")
            } catch VaultError.partialCommit {
                // Expected
            }
            #expect(slotData.value[strictAcct] == nil)
            #expect(slotData.value[remoteAcct] != nil)
            #expect(metaData.value[strictAcct] != nil)
            // R04 P3: Retrying `storeAuthenticated` with the SAME target policy (`.unattended`) self-heals orphaned `metaData[strictAcct]`!
            try LiveVaultKeychain.storeAuthenticated(
                VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "meta-p1",
                    allowedBaseUrl: "https://url-a.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-D2",
                    accessPolicy: .unattended,
                    revision: "rev-D"
                ),
                expectedRevision: .exact("rev-D"),
                accessGroup: accessGroup,
                context: LAContext(),
                operations: ops
            )
            #expect(metaData.value[strictAcct] == nil)

            // 2c. R04 P3 + R01: `removeSecretAtomically` / `deleteAuthenticated` where companion metadata delete returns `errSecIO`:
            //     preserves Remote-first order, explicitly throws `partialCommit`, and idempotent retry clears residual metadata & index!
            try store.upsert(.init(
                pluginID: "codex",
                providerID: "meta-p1",
                allowedBaseUrl: "https://url-a.example/v1",
                authHeader: .authorizationBearer,
                revision: "rev-D",
                accessPolicy: .unattended
            ))
            deleteOrder.withValue { $0.removeAll() }
            failMetaDelete.withValue { $0 = [remoteAcct: errSecIO] }
            do {
                try await store.removeSecretAtomically(
                    pluginID: "codex",
                    providerID: "meta-p1",
                    reason: "delete-meta-fail",
                    keychain: opsClient,
                    expectedRevision: "rev-D"
                )
                Issue.record("Expected partialCommit when companion metadata delete fails")
            } catch VaultError.partialCommit {
                // Expected
            }
            // Secret removed, Remote-first delete order preserved, metadata still present, index preserved for idempotent retry!
            #expect(slotData.value[remoteAcct] == nil)
            #expect(metaData.value[remoteAcct] != nil)
            #expect(deleteOrder.value.prefix(2) == ["secret:\(remoteAcct)", "meta-fail:\(remoteAcct)"])
            #expect(store.metadata(pluginID: "codex", providerID: "meta-p1")?.revision == "rev-D")

            // Idempotent retry completes cleanly and removes both orphaned metadata and index entry!
            try await store.removeSecretAtomically(
                pluginID: "codex",
                providerID: "meta-p1",
                reason: "delete-meta-retry",
                keychain: opsClient,
                expectedRevision: "rev-D"
            )
            #expect(slotData.value.isEmpty)
            #expect(metaData.value.isEmpty)
            #expect(store.metadata(pluginID: "codex", providerID: "meta-p1") == nil)
        }

        @Test("R03, R05 & R06 (Round 8): Exists serializes on providers.lock and catches mid-read swaps; pending GUI recovery enforces CAS across Phase 2/3 failures and concurrent CLI writes")
        func r03R05R06Round8ExistsLockSerializationAndPendingRecoveryCASRegressions() async throws {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-r8-core-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            // 1a. R03 / R06 P1 (real `providers.lock` serialization):
            //     `storeSecretAtomically` swaps A -> B (same policy/URL/auth) with `beforeCommit` failure
            //     while holding `providers.lock`. A concurrent `VaultExistsEvaluator.evaluate` waits on
            //     `providers.lock` and observes `rev-B`, rejecting stale `rev-A`!
            let lockStore = VaultMetadataStore(ctrlxRootDirectory: dir.appendingPathComponent("lock-race", isDirectory: true))
            let memKeychain = VaultKeychainClient.inMemory()
            _ = try await lockStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "race-lock",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-A",
                    accessPolicy: .unattended
                ),
                reason: "seed-A",
                keychain: memKeychain,
                revision: "rev-A"
            )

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
            let enteredKeychainWrite = AsyncGate()
            let releaseKeychainWrite = AsyncGate()
            var gatedKeychain = memKeychain
            gatedKeychain.store = { record, reason in
                await enteredKeychainWrite.signal()
                try await releaseKeychainWrite.wait()
                try await memKeychain.store(record, reason)
            }
            let gatedSnapshot = gatedKeychain

            let writerTask = Task.detached {
                defer { Task { await enteredKeychainWrite.signal() } }
                do {
                    _ = try await lockStore.storeSecretAtomically(
                        record: VaultProviderSecretRecord(
                            pluginID: "codex",
                            providerID: "race-lock",
                            allowedBaseUrl: "https://openrouter.ai/api/v1",
                            authHeader: .authorizationBearer,
                            secret: "sk-B",
                            accessPolicy: .unattended
                        ),
                        reason: "concurrent-swap-B",
                        keychain: gatedSnapshot,
                        revision: "rev-B",
                        beforeCommit: { throw VaultError.processFailure("rename failed") }
                    )
                } catch VaultError.partialCommit {
                    // Expected
                }
            }
            defer { Task { await releaseKeychainWrite.signal() } }

            // Wait until writer holds `providers.lock` inside `storeSecretAtomically`.
            try await enteredKeychainWrite.wait()

            let evalFinishedEarly = LockedBox(false)
            let evalTask = Task.detached { () throws -> VaultExistsEvaluation in
                let result = try VaultExistsEvaluator.evaluate(
                    pluginID: "codex",
                    providerID: "race-lock",
                    expectedURL: "https://openrouter.ai/api/v1",
                    expectedAuth: .authorizationBearer,
                    expectedRevision: "rev-A",
                    expectedPolicy: .unattended,
                    keychain: memKeychain,
                    metadataStore: lockStore
                )
                evalFinishedEarly.withValue { $0 = true }
                return result
            }

            // While writer holds `providers.lock`, `evaluate` MUST stay blocked!
            try await Task.sleep(for: .milliseconds(50))
            #expect(evalFinishedEarly.value == false)

            // Release writer -> writes B, fails `beforeCommit` (index stays `rev-A`), releases `providers.lock`.
            await releaseKeychainWrite.signal()
            try await writerTask.value
            let evalResult = try await evalTask.value
            #expect(evalResult.exists == true)
            #expect(evalResult.metadataMatches == false)
            #expect(evalResult.revisionUnreadable == false)

            // 1b. R03 / R06 P1 (lock-bypassing mid-read swap reproducer):
            //     First `storedRevisionStateThrowing` call returns `rev-A`, then immediately swaps Keychain
            //     to `rev-B` before `metadataThrowing` / final verification completes -> MUST reject `rev-A`!
            let tornStore = VaultMetadataStore(ctrlxRootDirectory: dir.appendingPathComponent("torn-read", isDirectory: true))
            let tornKeychainBase = VaultKeychainClient.inMemory()
            _ = try await tornStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "torn-item",
                    allowedBaseUrl: "https://openrouter.ai/api/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-A",
                    accessPolicy: .unattended
                ),
                reason: "seed-torn",
                keychain: tornKeychainBase,
                revision: "rev-A"
            )
            let revReadCount = LockedBox(0)
            var tornKeychain = tornKeychainBase
            tornKeychain.storedRevisionStateThrowing = { pluginID, providerID in
                let callNum = revReadCount.withValue { n -> Int in
                    n += 1
                    return n
                }
                if callNum == 1 {
                    return .revision("rev-A")
                }
                // Simulate concurrent B committed into Keychain before evaluation completed.
                return .revision("rev-B")
            }
            let tornEval = try VaultExistsEvaluator.evaluate(
                pluginID: "codex",
                providerID: "torn-item",
                expectedURL: "https://openrouter.ai/api/v1",
                expectedAuth: .authorizationBearer,
                expectedRevision: "rev-A",
                expectedPolicy: .unattended,
                keychain: tornKeychain,
                metadataStore: tornStore
            )
            #expect(tornEval.metadataMatches == false)
            #expect(tornEval.revisionUnreadable == false)

            // 2. R05 / R06 P2: Phase 2 + meta-restore failure recovery (`secret == rev-A`, `meta == pending(rev-B, prior: rev-A)`),
            //    concurrent CLI replacement (`rev-CLI`) blocking stale GUI recovery, and locked-Keychain preservation!
            let slotData = LockedBox<[String: Data]>([:])
            let metaData = LockedBox<[String: Data]>([:])
            let failMetaUpdateQueue = LockedBox<[OSStatus?]>([])
            let failSecretUpdate = LockedBox<OSStatus?>(nil)
            let forceLocked = LockedBox(false)

            let ops = LiveVaultKeychain.KeychainOperations(
                copyMatching: { query, outResult in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        guard let data = metaData.value[account] else { return errSecItemNotFound }
                        if forceLocked.value { return errSecInteractionNotAllowed }
                        outResult?.pointee = data as CFData
                        return errSecSuccess
                    }
                    guard let data = slotData.value[account] else { return errSecItemNotFound }
                    if (q[kSecReturnData as String] as? Bool) == true {
                        outResult?.pointee = data as CFData
                        return errSecSuccess
                    }
                    return errSecInteractionNotAllowed
                },
                update: { query, attrs in
                    let q = query as NSDictionary
                    let a = attrs as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String,
                          let data = a[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        let injected = failMetaUpdateQueue.withValue { queue -> OSStatus? in
                            guard !queue.isEmpty else { return nil }
                            return queue.removeFirst()
                        }
                        if let injected { return injected }
                        return metaData.withValue { map in
                            guard map[account] != nil else { return errSecItemNotFound }
                            map[account] = data
                            return errSecSuccess
                        }
                    }
                    if let forced = failSecretUpdate.withValue({ let v = $0; $0 = nil; return v }) {
                        return forced
                    }
                    return slotData.withValue { map in
                        guard map[account] != nil else { return errSecItemNotFound }
                        map[account] = data
                        return errSecSuccess
                    }
                },
                add: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String,
                          let data = q[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaData.withValue { map in
                            guard map[account] == nil else { return errSecDuplicateItem }
                            map[account] = data
                            return errSecSuccess
                        }
                    }
                    return slotData.withValue { map in
                        guard map[account] == nil else { return errSecDuplicateItem }
                        map[account] = data
                        return errSecSuccess
                    }
                },
                delete: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaData.withValue { $0.removeValue(forKey: account) != nil ? errSecSuccess : errSecItemNotFound }
                    }
                    return slotData.withValue { $0.removeValue(forKey: account) != nil ? errSecSuccess : errSecItemNotFound }
                }
            )
            let accessGroup = "TEAM.com.gravtice.ctrlx.vault"
            let opsClient = VaultKeychainClient(
                capabilityStatus: { .available(accessGroup: accessGroup, teamID: "TEAM") },
                store: { record, _ in
                    try LiveVaultKeychain.storeAuthenticated(record, expectedRevision: .any, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                storeChecked: { record, expectedRev, _ in
                    try LiveVaultKeychain.storeAuthenticated(record, expectedRevision: expectedRev, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                load: { pluginID, providerID, _ in
                    let acct = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID, policy: .touchID)
                    var ref: CFTypeRef?
                    guard ops.copyMatching([kSecAttrService as String: VaultLaunchSpec.keychainService, kSecAttrAccount as String: acct, kSecReturnData as String: true] as CFDictionary, &ref) == errSecSuccess,
                          let data = ref as? Data else { throw VaultError.notFound("missing") }
                    return try JSONDecoder().decode(VaultProviderSecretRecord.self, from: data)
                },
                delete: { pluginID, providerID, _ in
                    try LiveVaultKeychain.deleteAuthenticated(pluginID: pluginID, providerID: providerID, expectedRevision: .any, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                deleteChecked: { pluginID, providerID, expectedRev, _ in
                    try LiveVaultKeychain.deleteAuthenticated(pluginID: pluginID, providerID: providerID, expectedRevision: expectedRev, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                exists: { pluginID, providerID in
                    (try? LiveVaultKeychain.storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)) != nil
                },
                existsThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops) != nil
                },
                storedPolicyThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)
                },
                storedRevisionStateThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedRevisionState(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)
                },
                storedBindingStateThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedBindingState(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)
                },
                updatePolicy: { pluginID, providerID, newPolicy, _ in
                    try LiveVaultKeychain.updatePolicyAuthenticated(pluginID: pluginID, providerID: providerID, newPolicy: newPolicy, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                updatePolicyChecked: { pluginID, providerID, newPolicy, expectedURL, expectedAuth, expectedRev, newRev, _ in
                    try LiveVaultKeychain.updatePolicyAuthenticated(
                        pluginID: pluginID,
                        providerID: providerID,
                        newPolicy: newPolicy,
                        expectedBaseURL: expectedURL,
                        expectedAuthHeader: expectedAuth,
                        expectedRevision: expectedRev,
                        newRevision: newRev,
                        accessGroup: accessGroup,
                        context: LAContext(),
                        operations: ops
                    )
                },
                preflightUnattendedBinding: { _, _ in throw VaultError.touchIDRequired("strict") }
            )

            let recStore = VaultMetadataStore(ctrlxRootDirectory: dir.appendingPathComponent("pending-rec", isDirectory: true))
            _ = try await recStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "phase2-rec",
                    allowedBaseUrl: "https://url-a.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-A",
                    accessPolicy: .touchID
                ),
                reason: "seed",
                keychain: opsClient,
                revision: "rev-A"
            )
            // Phase 1 succeeds, Phase 2 secret write fails (`errSecIO`), AND restoring prior meta ALSO fails (`errSecIO`):
            // secret is STILL `rev-A` while companion meta is `pending(target: rev-B, prior: rev-A)`!
            failMetaUpdateQueue.withValue { $0 = [nil, errSecIO] }
            failSecretUpdate.withValue { $0 = errSecIO }
            do {
                _ = try await recStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "phase2-rec",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-B",
                        accessPolicy: .touchID
                    ),
                    reason: "phase2-fail-meta-restore-fail",
                    keychain: opsClient,
                    revision: "rev-B"
                )
                Issue.record("Expected partialCommit")
            } catch VaultError.partialCommit {
                // Expected
            }
            let inspectedP2 = try #require(try recStore.inspectPolicies(keychain: opsClient, pluginID: "codex").first)
            #expect(inspectedP2.keychainPendingRevision == "rev-B")
            let p2GuiExp = inspectedP2.editorKeychainRevisionExpectation(indexMetadata: recStore.metadata(pluginID: "codex", providerID: "phase2-rec"))
            #expect(p2GuiExp == .exact("rev-B"))

            // GUI Edit recovery using `p2GuiExp` succeeds cleanly even though secret still held `rev-A`!
            let recoveredP2 = try await recStore.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "phase2-rec",
                    allowedBaseUrl: "https://url-a.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-recovered",
                    accessPolicy: .touchID
                ),
                reason: "gui-recover-p2",
                keychain: opsClient,
                revision: "rev-C",
                expectedRevision: .exact("rev-A"),
                expectedKeychainRevision: p2GuiExp,
                expectedCurrentPolicy: .exact(.touchID)
            )
            #expect(recoveredP2.revision == "rev-C")
            #expect(try await opsClient.load("codex", "phase2-rec", "verify").secret == "sk-recovered")

            // Now introduce Phase 3 pending (`rev-D`), open Edit (`guiExp == .exact("rev-D")`), then CLI overwrites to `rev-CLI`:
            // stale Edit submission MUST be rejected with `revisionMismatch`!
            failMetaUpdateQueue.withValue { $0 = [nil, errSecIO] }
            do {
                _ = try await recStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "phase2-rec",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-D",
                        accessPolicy: .touchID
                    ),
                    reason: "phase3-pending-D",
                    keychain: opsClient,
                    revision: "rev-D"
                )
            } catch VaultError.partialCommit {
                // Expected
            }
            let stalePendingEntry = try #require(try recStore.inspectPolicies(keychain: opsClient, pluginID: "codex").first)
            let staleGuiExp = stalePendingEntry.editorKeychainRevisionExpectation(indexMetadata: recStore.metadata(pluginID: "codex", providerID: "phase2-rec"))
            #expect(staleGuiExp == .exact("rev-D"))

            // Concurrent CLI unconditionally overwrites to `rev-CLI` (with `beforeCommit` failing so index STILL has `rev-C`!).
            do {
                _ = try await recStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "phase2-rec",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-CLI-new",
                        accessPolicy: .touchID
                    ),
                    reason: "cli-overwrite",
                    keychain: opsClient,
                    revision: "rev-CLI",
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
            } catch VaultError.partialCommit {
                // Expected
            }
            do {
                _ = try await recStore.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "phase2-rec",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-stale-gui",
                        accessPolicy: .touchID
                    ),
                    reason: "stale-gui-blocked",
                    keychain: opsClient,
                    revision: "rev-stale",
                    expectedRevision: .exact("rev-C"),
                    expectedKeychainRevision: staleGuiExp,
                    expectedCurrentPolicy: .exact(.touchID)
                )
                Issue.record("Expected stale GUI pending recovery to fail with revisionMismatch after concurrent CLI write")
            } catch VaultError.revisionMismatch {
                // Expected
            }
            #expect(try await opsClient.load("codex", "phase2-rec", "verify").secret == "sk-CLI-new")

            // Preserved path: when Keychain is genuinely locked (`errSecInteractionNotAllowed`), `keychainPendingRevision` is `nil`
            // and `editorKeychainRevisionExpectation` stays `.exact(indexRevision)`!
            forceLocked.withValue { $0 = true }
            let lockedEntry = try #require(try recStore.inspectPolicies(keychain: opsClient, pluginID: "codex").first)
            #expect(lockedEntry.keychainRevisionUnreadable == true)
            #expect(lockedEntry.keychainPendingRevision == nil)
            #expect(lockedEntry.editorKeychainRevisionExpectation(indexMetadata: recStore.metadata(pluginID: "codex", providerID: "phase2-rec")) == .exact("rev-C"))
        }

        @Test("R04, R05, R06 & R08 (Round 9): Consecutive pending write failures stay GUI-recoverable, alternate meta probe errSecIO fails before commit, and parseHelperError normalizes [vault_partial_commit] prefix")
        func r04R05R06R08Round9ConsecutivePendingRecoveryPreCommitProbeAndHelperErrorPrefixRegressions() async throws {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-r9-core-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let slotData = LockedBox<[String: Data]>([:])
            let metaData = LockedBox<[String: Data]>([:])
            let failMetaUpdateQueue = LockedBox<[OSStatus?]>([])
            let failSecretUpdate = LockedBox<OSStatus?>(nil)
            let failMetaReadAccount = LockedBox<[String: OSStatus]>([:])

            let ops = LiveVaultKeychain.KeychainOperations(
                copyMatching: { query, outResult in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        if let forced = failMetaReadAccount.withValue({ $0.removeValue(forKey: account) }) {
                            return forced
                        }
                        guard let data = metaData.value[account] else { return errSecItemNotFound }
                        outResult?.pointee = data as CFData
                        return errSecSuccess
                    }
                    guard let data = slotData.value[account] else { return errSecItemNotFound }
                    if (q[kSecReturnData as String] as? Bool) == true {
                        outResult?.pointee = data as CFData
                        return errSecSuccess
                    }
                    return errSecInteractionNotAllowed
                },
                update: { query, attrs in
                    let q = query as NSDictionary
                    let a = attrs as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String,
                          let data = a[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        let injected = failMetaUpdateQueue.withValue { queue -> OSStatus? in
                            guard !queue.isEmpty else { return nil }
                            return queue.removeFirst()
                        }
                        if let injected { return injected }
                        return metaData.withValue { map in
                            guard map[account] != nil else { return errSecItemNotFound }
                            map[account] = data
                            return errSecSuccess
                        }
                    }
                    if let forced = failSecretUpdate.withValue({ let v = $0; $0 = nil; return v }) {
                        return forced
                    }
                    return slotData.withValue { map in
                        guard map[account] != nil else { return errSecItemNotFound }
                        map[account] = data
                        return errSecSuccess
                    }
                },
                add: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String,
                          let data = q[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaData.withValue { map in
                            guard map[account] == nil else { return errSecDuplicateItem }
                            map[account] = data
                            return errSecSuccess
                        }
                    }
                    return slotData.withValue { map in
                        guard map[account] == nil else { return errSecDuplicateItem }
                        map[account] = data
                        return errSecSuccess
                    }
                },
                delete: { query in
                    let q = query as NSDictionary
                    let service = q[kSecAttrService as String] as? String
                    guard let account = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    if service == VaultLaunchSpec.keychainMetaService {
                        return metaData.withValue { $0.removeValue(forKey: account) != nil ? errSecSuccess : errSecItemNotFound }
                    }
                    return slotData.withValue { $0.removeValue(forKey: account) != nil ? errSecSuccess : errSecItemNotFound }
                }
            )
            let accessGroup = "TEAM.com.gravtice.ctrlx.vault"
            let opsClient = VaultKeychainClient(
                capabilityStatus: { .available(accessGroup: accessGroup, teamID: "TEAM") },
                store: { record, _ in
                    try LiveVaultKeychain.storeAuthenticated(record, expectedRevision: .any, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                storeChecked: { record, expectedRev, _ in
                    try LiveVaultKeychain.storeAuthenticated(record, expectedRevision: expectedRev, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                load: { pluginID, providerID, _ in
                    for policy in [VaultAccessPolicy.touchID, .unattended] {
                        let acct = VaultLaunchSpec.keychainAccount(pluginID: pluginID, providerID: providerID, policy: policy)
                        var ref: CFTypeRef?
                        if ops.copyMatching([kSecAttrService as String: VaultLaunchSpec.keychainService, kSecAttrAccount as String: acct, kSecReturnData as String: true] as CFDictionary, &ref) == errSecSuccess,
                           let data = ref as? Data {
                            return try JSONDecoder().decode(VaultProviderSecretRecord.self, from: data)
                        }
                    }
                    throw VaultError.notFound("missing")
                },
                delete: { pluginID, providerID, _ in
                    try LiveVaultKeychain.deleteAuthenticated(pluginID: pluginID, providerID: providerID, expectedRevision: .any, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                deleteChecked: { pluginID, providerID, expectedRev, _ in
                    try LiveVaultKeychain.deleteAuthenticated(pluginID: pluginID, providerID: providerID, expectedRevision: expectedRev, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                exists: { pluginID, providerID in
                    (try? LiveVaultKeychain.storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)) != nil
                },
                existsThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops) != nil
                },
                storedPolicyThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedPolicy(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)
                },
                storedRevisionStateThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedRevisionState(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)
                },
                storedBindingStateThrowing: { pluginID, providerID in
                    try LiveVaultKeychain.storedBindingState(pluginID: pluginID, providerID: providerID, accessGroup: accessGroup, operations: ops)
                },
                updatePolicy: { pluginID, providerID, newPolicy, _ in
                    try LiveVaultKeychain.updatePolicyAuthenticated(pluginID: pluginID, providerID: providerID, newPolicy: newPolicy, accessGroup: accessGroup, context: LAContext(), operations: ops)
                },
                updatePolicyChecked: { pluginID, providerID, newPolicy, expectedURL, expectedAuth, expectedRev, newRev, _ in
                    try LiveVaultKeychain.updatePolicyAuthenticated(
                        pluginID: pluginID,
                        providerID: providerID,
                        newPolicy: newPolicy,
                        expectedBaseURL: expectedURL,
                        expectedAuthHeader: expectedAuth,
                        expectedRevision: expectedRev,
                        newRevision: newRev,
                        accessGroup: accessGroup,
                        context: LAContext(),
                        operations: ops
                    )
                },
                preflightUnattendedBinding: { pluginID, providerID in
                    try LiveVaultKeychain.preflightUnattendedBindingWithOperations(
                        pluginID: pluginID,
                        providerID: providerID,
                        accessGroup: accessGroup,
                        operations: ops
                    )
                }
            )

            let store = VaultMetadataStore(ctrlxRootDirectory: dir)

            // 1. R05 / R06 P2: Consecutive write failures (A->B Phase 3 fail -> secret=B, meta=pending(B,A);
            //    then GUI retry B->C Phase 2 fail -> secret=B, meta=pending(C,B); then GUI retry -> D succeeds!).
            _ = try await store.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "consec-rec",
                    allowedBaseUrl: "https://url-a.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-A",
                    accessPolicy: .touchID
                ),
                reason: "seed-A",
                keychain: opsClient,
                revision: "rev-A"
            )
            // Failure 1: A -> B Phase 3 finalize fails.
            failMetaUpdateQueue.withValue { $0 = [nil, errSecIO] }
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "consec-rec",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-B",
                        accessPolicy: .touchID
                    ),
                    reason: "fail1-phase3",
                    keychain: opsClient,
                    revision: "rev-B"
                )
            } catch VaultError.partialCommit {
                // Expected
            }
            let entry1 = try #require(try store.inspectPolicies(keychain: opsClient, pluginID: "codex").first(where: { $0.providerID == "consec-rec" }))
            let guiExp1 = entry1.editorKeychainRevisionExpectation(indexMetadata: store.metadata(pluginID: "codex", providerID: "consec-rec"))
            #expect(guiExp1 == .exact("rev-B"))

            // Failure 2: Reopen Edit -> try writing C, Phase 2 secret write fails (`errSecIO`)!
            failSecretUpdate.withValue { $0 = errSecIO }
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "consec-rec",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-C-failed",
                        accessPolicy: .touchID
                    ),
                    reason: "fail2-phase2",
                    keychain: opsClient,
                    revision: "rev-C",
                    expectedRevision: .exact("rev-A"),
                    expectedKeychainRevision: guiExp1,
                    expectedCurrentPolicy: .exact(.touchID)
                )
                Issue.record("Expected keychainFailure on Phase 2 secret write error")
            } catch VaultError.keychainFailure(errSecIO) {
                // Expected
            }
            // Secret is STILL `sk-B` (`rev-B`), and companion metadata MUST now record `pending(rev-C, prior: rev-B)`!
            #expect(try await opsClient.load("codex", "consec-rec", "verify").secret == "sk-B")
            #expect(try opsClient.storedRevisionStateThrowing("codex", "consec-rec") == .pending(targetRevision: "rev-C", priorRevision: "rev-B"))

            // Reopen Edit again (`guiExp2 == .exact("rev-C")`) and verify recovery to D succeeds cleanly!
            let entry2 = try #require(try store.inspectPolicies(keychain: opsClient, pluginID: "codex").first(where: { $0.providerID == "consec-rec" }))
            let guiExp2 = entry2.editorKeychainRevisionExpectation(indexMetadata: store.metadata(pluginID: "codex", providerID: "consec-rec"))
            #expect(guiExp2 == .exact("rev-C"))
            let recoveredD = try await store.storeSecretAtomically(
                record: VaultProviderSecretRecord(
                    pluginID: "codex",
                    providerID: "consec-rec",
                    allowedBaseUrl: "https://url-a.example/v1",
                    authHeader: .authorizationBearer,
                    secret: "sk-D-healed",
                    accessPolicy: .touchID
                ),
                reason: "recover-D",
                keychain: opsClient,
                revision: "rev-D",
                expectedRevision: .exact("rev-A"),
                expectedKeychainRevision: guiExp2,
                expectedCurrentPolicy: .exact(.touchID)
            )
            #expect(recoveredD.revision == "rev-D")
            #expect(try await opsClient.load("codex", "consec-rec", "verify").secret == "sk-D-healed")
            #expect(try store.inspectPolicies(keychain: opsClient, pluginID: "codex").allSatisfy { !$0.isOutOfSync })

            // Concurrent replacement checks after consecutive failures:
            // 1) A(rev-D) -> E Phase 3 fail (secret=sk-E-p3, pending(rev-E, rev-D)): stale form from rev-D MUST be rejected!
            failMetaUpdateQueue.withValue { $0 = [nil, errSecIO] }
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "consec-rec",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-E-p3",
                        accessPolicy: .touchID
                    ),
                    reason: "consec2-p3",
                    keychain: opsClient,
                    revision: "rev-E"
                )
            } catch VaultError.partialCommit { }
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "consec-rec",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-stale-from-D",
                        accessPolicy: .touchID
                    ),
                    reason: "stale-d-rejected",
                    keychain: opsClient,
                    revision: "rev-stale-D",
                    expectedRevision: .exact("rev-D"),
                    expectedKeychainRevision: .exact("rev-D"),
                    expectedCurrentPolicy: .exact(.touchID)
                )
                Issue.record("Expected stale rev-D form to be rejected after secret changed to rev-E")
            } catch VaultError.revisionMismatch {
                // Expected: secret actually changed to rev-E!
            }
            // 2) E -> F Phase 2 fail (secret=sk-E-p3, pending(rev-F, rev-E)), then concurrent CLI writes `sk-CLI-wins`
            //    with `beforeCommit` fail (index still rev-D) -> stale GUI holding `rev-F` MUST be rejected!
            failSecretUpdate.withValue { $0 = errSecIO }
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "consec-rec",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-F-p2",
                        accessPolicy: .touchID
                    ),
                    reason: "consec2-p2",
                    keychain: opsClient,
                    revision: "rev-F",
                    expectedRevision: .exact("rev-D"),
                    expectedKeychainRevision: .exact("rev-E"),
                    expectedCurrentPolicy: .exact(.touchID)
                )
            } catch VaultError.keychainFailure(errSecIO) { }
            // Concurrent CLI replaces secret with `sk-CLI` (`rev-CLI`) while index commit fails (still `rev-D`).
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "consec-rec",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-CLI-wins",
                        accessPolicy: .touchID
                    ),
                    reason: "cli-replace",
                    keychain: opsClient,
                    revision: "rev-CLI",
                    beforeCommit: { throw VaultError.processFailure("rename failed") }
                )
            } catch VaultError.partialCommit { }
            // Stale GUI holding `rev-F` MUST be rejected and `sk-CLI-wins` preserved!
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "consec-rec",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-gui-must-fail",
                        accessPolicy: .touchID
                    ),
                    reason: "stale-gui-after-cli",
                    keychain: opsClient,
                    revision: "rev-G",
                    expectedRevision: .exact("rev-D"),
                    expectedKeychainRevision: .exact("rev-F"),
                    expectedCurrentPolicy: .exact(.touchID)
                )
                Issue.record("Expected concurrent CLI replacement to reject stale GUI recovery")
            } catch VaultError.revisionMismatch {
                // Expected
            }
            #expect(try await opsClient.load("codex", "consec-rec", "verify").secret == "sk-CLI-wins")
            // Cleanly sync/commit `rev-CLI` so downstream assertions start from committed `rev-CLI`.
            let syncedCLI = try store.syncPoliciesFromKeychain(keychain: opsClient, pluginID: "codex", providerID: "consec-rec")
            #expect(syncedCLI.allResolved == true)
            #expect(store.metadata(pluginID: "codex", providerID: "consec-rec")?.revision == "rev-CLI")

            // 2. R04 P2: Alternate companion metadata probe returning `errSecIO` MUST fail BEFORE writing the target slot
            //    (so neither a new Remote credential, an in-place Touch ID rotation, nor a policy update leaves an unindexed live secret!).
            let newRemoteStrictAcct = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "new-remote", policy: .touchID)
            let newRemoteAcct = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "new-remote", policy: .unattended)
            failMetaReadAccount.withValue { $0 = [newRemoteStrictAcct: errSecIO] }
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "new-remote",
                        allowedBaseUrl: "https://remote.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-new-remote",
                        accessPolicy: .unattended
                    ),
                    reason: "create-probe-fail",
                    keychain: opsClient,
                    revision: "rev-nr-1"
                )
                Issue.record("Expected keychainFailure when alternate meta probe returns errSecIO")
            } catch VaultError.keychainFailure(errSecIO) {
                // Expected: failed BEFORE mutating target slot!
            }
            #expect(slotData.value[newRemoteAcct] == nil)
            #expect(metaData.value[newRemoteAcct] == nil)
            #expect(store.metadata(pluginID: "codex", providerID: "new-remote") == nil)

            // Same-slot rotation on existing `consec-rec`: alternate (remote) meta probe fails -> strict slot stays `sk-CLI-wins`!
            let consecRemoteAcct = VaultLaunchSpec.keychainAccount(pluginID: "codex", providerID: "consec-rec", policy: .unattended)
            failMetaReadAccount.withValue { $0 = [consecRemoteAcct: errSecIO] }
            do {
                _ = try await store.storeSecretAtomically(
                    record: VaultProviderSecretRecord(
                        pluginID: "codex",
                        providerID: "consec-rec",
                        allowedBaseUrl: "https://url-a.example/v1",
                        authHeader: .authorizationBearer,
                        secret: "sk-E-should-not-write",
                        accessPolicy: .touchID
                    ),
                    reason: "rotate-probe-fail",
                    keychain: opsClient,
                    revision: "rev-E2"
                )
                Issue.record("Expected keychainFailure when alternate meta probe fails on rotation")
            } catch VaultError.keychainFailure(errSecIO) {
                // Expected
            }
            #expect(try await opsClient.load("codex", "consec-rec", "verify").secret == "sk-CLI-wins")
            #expect(store.metadata(pluginID: "codex", providerID: "consec-rec")?.revision == "rev-CLI")

            // Sibling `updatePolicyAtomically` (same-policy re-commit): alternate meta probe fails BEFORE writing target slot!
            failMetaReadAccount.withValue { $0 = [consecRemoteAcct: errSecIO] }
            do {
                _ = try await store.updatePolicyAtomically(
                    pluginID: "codex",
                    providerID: "consec-rec",
                    newPolicy: .touchID,
                    reason: "policy-probe-fail",
                    keychain: opsClient,
                    revision: "rev-P2"
                )
                Issue.record("Expected keychainFailure when alternate meta probe fails in updatePolicyAtomically")
            } catch VaultError.keychainFailure(errSecIO) {
                // Expected
            }
            #expect(try await opsClient.load("codex", "consec-rec", "verify").secret == "sk-CLI-wins")
            #expect(store.metadata(pluginID: "codex", providerID: "consec-rec")?.revision == "rev-CLI")

            // 3. R04 / R08 P3: Real cross-process `CtrlXVault` error prefix & JSON envelope normalize cleanly in `parseHelperError`!
            let stderrCompanion = Data(
                "[vault_partial_commit] Deleted Keychain secret for codex/or, but cleaning up its companion metadata failed (OSStatus -36). Retry delete to complete cleanup.\n".utf8
            )
            let parsedStderr = VaultHelperClient.parseHelperError(stderr: stderrCompanion, stdout: Data(), exitCode: 1)
            #expect(parsedStderr.errorCode == "vault_partial_commit")
            #expect(parsedStderr.isCompanionMetadataCleanupPartialCommit == true)

            let jsonCompanion = Data(
                #"{"id":"1","ok":false,"error":{"code":"vault_partial_commit","message":"Deleted Keychain secret for codex/or, but cleaning up its companion metadata failed (OSStatus -36). Retry delete to complete cleanup."}}"#.utf8
            )
            let parsedJSON = VaultHelperClient.parseHelperError(stderr: Data(), stdout: jsonCompanion, exitCode: 1)
            #expect(parsedJSON.errorCode == "vault_partial_commit")
            #expect(parsedJSON.isCompanionMetadataCleanupPartialCommit == true)

            // Contrast: `providers.json` commit failure with `[vault_partial_commit]` prefix is NOT misclassified as companion metadata cleanup!
            let stderrIndex = Data(
                "[vault_partial_commit] Keychain was already modified to remove codex/or, but committing providers.json failed: EIO.\n".utf8
            )
            let parsedIndex = VaultHelperClient.parseHelperError(stderr: stderrIndex, stdout: Data(), exitCode: 1)
            #expect(parsedIndex.errorCode == "vault_partial_commit")
            #expect(parsedIndex.isCompanionMetadataCleanupPartialCommit == false)

            // Preserved path: `[vault_partial_commit]` containing `(OSStatus -25308)` still parses as `.partialCommit`, NOT `.touchIDRequired`!
            let stderrWith25308 = Data(
                "[vault_partial_commit] Destination slot updated, but removing old slot failed (OSStatus -25308).\n".utf8
            )
            let parsed25308 = VaultHelperClient.parseHelperError(stderr: stderrWith25308, stdout: Data(), exitCode: 1)
            #expect(parsed25308.errorCode == "vault_partial_commit")
            #expect(parsed25308.isCompanionMetadataCleanupPartialCommit == false)
        }
    }

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: T
        init(_ initial: T) { self.storage = initial }
        var value: T { lock.withLock { storage } }
        @discardableResult
        func withValue<R>(_ body: (inout T) -> R) -> R {
            lock.withLock { body(&storage) }
        }
    }

    private final class TestOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        func tryFire() -> Bool {
            lock.withLock {
                if fired { return false }
                fired = true
                return true
            }
        }
    }

    private actor MockHTTPUpstream {
        private var listener: NWListener?
        private let queue = DispatchQueue(label: "test-mock-upstream")
        private(set) var receivedRequests: [String] = []

        func start() async throws -> UInt16 {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            let nw = try NWListener(using: params)
            self.listener = nw
            return try await withCheckedThrowingContinuation { cont in
                let once = TestOnce()
                nw.stateUpdateHandler = { state in
                    if case .ready = state, let port = nw.port?.rawValue, once.tryFire() {
                        cont.resume(returning: port)
                    } else if case let .failed(err) = state, once.tryFire() {
                        cont.resume(throwing: err)
                    }
                }
                nw.newConnectionHandler = { [weak self] conn in
                    guard let self else { conn.cancel(); return }
                    conn.start(queue: self.queue)
                    Task { await self.serve(conn) }
                }
                nw.start(queue: queue)
            }
        }

        func stop() {
            listener?.cancel()
            listener = nil
        }

        private func serve(_ conn: NWConnection) async {
            defer { conn.cancel() }
            var raw = Data()
            var expectedTotalBytes: Int?
            while true {
                let (chunk, isComplete): (Data?, Bool) = await withCheckedContinuation { cont in
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, _ in
                        cont.resume(returning: (data, complete))
                    }
                }
                if let chunk { raw.append(chunk) }
                if expectedTotalBytes == nil, let range = raw.range(of: Data("\r\n\r\n".utf8)) {
                    // swiftlint:disable:next optional_data_string_conversion - Preserve partial or malformed wire text in the fixture.
                    let head = String(decoding: raw[..<range.lowerBound], as: UTF8.self)
                    var contentLength = 0
                    var isChunked = false
                    for line in head.components(separatedBy: "\r\n") {
                        if line.lowercased().hasPrefix("content-length:") {
                            contentLength = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                        }
                        if line.lowercased().hasPrefix("transfer-encoding:"), line.lowercased().contains("chunked") {
                            isChunked = true
                        }
                    }
                    if isChunked {
                        if raw[range.upperBound...].range(of: Data("0\r\n\r\n".utf8)) != nil {
                            break
                        }
                    } else {
                        expectedTotalBytes = range.upperBound + contentLength
                    }
                }
                if let expectedTotalBytes, raw.count >= expectedTotalBytes { break }
                // swiftlint:disable:next optional_data_string_conversion - Preserve partial or malformed wire text in the fixture.
                if raw.range(of: Data("0\r\n\r\n".utf8)) != nil, String(decoding: raw, as: UTF8.self).lowercased().contains("transfer-encoding: chunked") {
                    break
                }
                if isComplete || (chunk?.isEmpty ?? true) { break }
            }
            // swiftlint:disable:next optional_data_string_conversion - Preserve partial or malformed wire text in the fixture.
            let text = String(decoding: raw, as: UTF8.self)
            receivedRequests.append(text)

            let reply: String
            if text.contains("GET /api/v1/ws") {
                reply = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in cont.resume() })
                }
                // Wait briefly for client close without sending anything else.
                _ = await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 64) { _, _, _, _ in cont.resume() }
                }
                return
            } else if text.contains("GET /api/v1/evil-redirect") {
                reply = "HTTP/1.1 302 Found\r\nLocation: https://evil.example/steal\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            } else if text.contains("GET /api/v1/same-redirect") {
                reply = "HTTP/1.1 302 Found\r\nLocation: /api/v1/next\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            } else {
                let body = "data: chunk-1\n\ndata: chunk-2\n\n"
                reply = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in cont.resume() })
            }
        }
    }
#endif
