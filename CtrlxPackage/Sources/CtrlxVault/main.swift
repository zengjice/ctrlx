import ApplicationServices
import CtrlxVaultCore
import CtrlxVaultProtocol
import Darwin
import Dispatch
import Foundation
import LocalAuthentication

/// Minimal standalone security helper bundled at
/// `CtrlX.app/Contents/Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault`.
///
/// Security invariants:
/// - Never accepts API keys on argv (stdin or non-echoing TTY only).
/// - Never implements `get`, `export`, or plaintext printing.
/// - Requires macOS Data Protection Keychain + `.userPresence` (Touch ID /
///   password) for every store, policy switch, overwrite, delete, and strict
///   (`.touchID`) proxy launch. Providers explicitly configured with `.unattended`
///   (`AfterFirstUnlockThisDeviceOnly`) allow unattended launches after first
///   unlock while still requiring local owner authentication for all mutations.
@main
enum CtrlxVaultMain {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcommand = args.first else {
            writeError(code: "usage", message: usageText)
            Darwin.exit(64)
        }
        let rest = Array(args.dropFirst())
        let errorFormat = extractPreDelimiterFlag("--error-format", from: rest)
        let statusFilePath = extractPreDelimiterFlag("--status-file", from: rest)
        let launchState = AtomicLaunchFlag()

        do {
            switch subcommand {
            case "status":
                try runStatus(rest)
            case "preflight":
                try runPreflight(rest)
            case "exists":
                try runExists(rest)
            case "set":
                try await runSet(rest)
            case "set-policy":
                try await runSetPolicy(rest)
            case "inspect-policies":
                try runInspectPolicies(rest)
            case "sync-index":
                try runSyncIndex(rest)
            case "rm":
                try await runRemove(rest)
            case "serve-session":
                try await runServeSession(rest)
            case "exec-session":
                let code = try await runExecSession(rest)
                Darwin.exit(code)
            case "proxy":
                let code = try await runProxy(rest, statusFilePath: statusFilePath) {
                    launchState.markLaunched()
                }
                Darwin.exit(code)
            case "-h",
                 "--help",
                 "help":
                print(usageText)
            default:
                writeError(code: "usage", message: "Unknown subcommand '\(subcommand)'.\n\(usageText)", format: errorFormat)
                Darwin.exit(64)
            }
        } catch let error as VaultError {
            let launchedChild = launchState.hasLaunched
            if !launchedChild, let statusFilePath {
                writeLaunchStatus(
                    VaultLaunchStatusEvent(state: "error", code: error.errorCode, message: error.localizedDescription),
                    to: statusFilePath
                )
            }
            writeError(code: error.errorCode, message: error.localizedDescription, format: launchedChild ? nil : errorFormat)
            Darwin.exit(error == .userCancelled ? 130 : 1)
        } catch {
            let launchedChild = launchState.hasLaunched
            if !launchedChild, let statusFilePath {
                writeLaunchStatus(
                    VaultLaunchStatusEvent(state: "error", code: "vault_error", message: error.localizedDescription),
                    to: statusFilePath
                )
            }
            writeError(code: "vault_error", message: error.localizedDescription, format: launchedChild ? nil : errorFormat)
            Darwin.exit(1)
        }
    }

    private static let usageText = """
    CtrlXVault — Isolated credential vault and ephemeral proxy for CtrlX
    Usage:
      CtrlXVault status [--json]
      CtrlXVault preflight --plugin <codex|claude-code|antigravity> --provider <id> --expect-url <https://...>
      CtrlXVault exists --plugin <codex|claude-code|antigravity> --provider <id> --url <https://...> --auth <bearer|api-key|auth-token|x-goog-api-key> [--expect-revision <rev>] [--expect-policy <touch-id|unattended>]
      CtrlXVault set --plugin <codex|claude-code|antigravity> --provider <id> --url <https://...> --auth <bearer|api-key|auth-token|x-goog-api-key> [--policy <touch-id|unattended>] [--secret-stdin] [--if-absent | --if-legacy-no-revision | --if-revision <rev>] [--expect-keychain-revision <none|legacy|rev:...>] [--expect-current-policy <none|touch-id|unattended>] [--json]
      CtrlXVault set-policy --plugin <codex|claude-code|antigravity> --provider <id> --policy <touch-id|unattended> [--if-absent | --if-legacy-no-revision | --if-revision <rev>] [--expect-keychain-revision <none|legacy|rev:...>] [--expect-current-policy <none|touch-id|unattended>] [--expect-url <https://...>] [--expect-auth <bearer|api-key|auth-token|x-goog-api-key>] [--json]
      CtrlXVault inspect-policies [--plugin <codex|claude-code|antigravity>] [--probe <plugin:provider,...>] [--json]
      CtrlXVault sync-index [--plugin <codex|claude-code|antigravity>] [--provider <id>] [--probe <plugin:provider,...>] [--json]
      CtrlXVault rm --plugin <codex|claude-code|antigravity> --provider <id> [--if-revision <rev>]
      CtrlXVault serve-session --plugin <codex|claude-code|antigravity> --provider <id> --expect-url <https://...>
      CtrlXVault exec-session --socket <path> -- <cmd> [args...]
      CtrlXVault proxy --plugin <codex|claude-code|antigravity> --provider <id> --expect-url <https://...> --env-key <KEY> [--base-url-env <KEY>] [--unset <K1,K2>] [--status-file <path>] [--error-format <text|json>] -- <cmd> [args...]
    """

    /// Non-prompting existence + binding consistency check used by `vault migrate`
    /// resume paths so stale or conflicting metadata is never mistaken for a
    /// completed migration.
    private static func runExists(_ args: [String]) throws {
        let parsed = try parseFlagsStrict(
            args,
            allowedValueFlags: ["--plugin", "--provider", "--url", "--auth", "--expect-revision", "--expect-policy"]
        )
        guard
            let pluginID = parsed.values["--plugin"], ManagedAccountPlugin(rawValue: pluginID) != nil,
            let providerID = parsed.values["--provider"], !providerID.isEmpty,
            let rawURL = parsed.values["--url"],
            let rawAuth = parsed.values["--auth"],
            let expectedAuth = VaultAuthHeader.fromCLIFlag(rawAuth) else {
            throw VaultError.processFailure("Missing or invalid arguments for `exists`. Expected --plugin, --provider, --url, --auth.")
        }
        let expectedRevision = parsed.values["--expect-revision"]
        let expectedPolicy: VaultAccessPolicy?
        if let rawExpectedPolicy = parsed.values["--expect-policy"] {
            guard let parsedPolicy = VaultAccessPolicy.fromCLIFlag(rawExpectedPolicy) else {
                throw VaultError.processFailure("Invalid --expect-policy '\(rawExpectedPolicy)'. Use touch-id or unattended.")
            }
            expectedPolicy = parsedPolicy
        } else {
            expectedPolicy = nil
        }
        let evaluation = try VaultExistsEvaluator.evaluate(
            pluginID: pluginID,
            providerID: providerID,
            expectedURL: rawURL,
            expectedAuth: expectedAuth,
            expectedRevision: expectedRevision,
            expectedPolicy: expectedPolicy,
            keychain: .liveValue,
            metadataStore: VaultMetadataStore()
        )
        struct Reply: Encodable {
            let access_policy: String?
            let exists: Bool
            let metadata_matches: Bool
            let revision_unreadable: Bool
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Reply(
            access_policy: evaluation.accessPolicy?.rawValue,
            exists: evaluation.exists,
            metadata_matches: evaluation.metadataMatches,
            revision_unreadable: evaluation.revisionUnreadable
        ))
        // swiftlint:disable:next optional_data_string_conversion - JSONEncoder always emits UTF-8.
        print(String(decoding: data, as: UTF8.self))
    }

    /// Authorizes a single Vault proxy session (one Touch ID prompt) before the
    /// Host terminates an existing Agent on restart, prints ONLY loopback URL +
    /// placeholder token + one-shot lifecycle socket path, and keeps the proxy
    /// alive strictly until `exec-session` (the restarted Agent wrapper) exits.
    private static func runServeSession(_ args: [String]) async throws {
        let parsed = try parseFlagsStrict(
            args,
            allowedValueFlags: ["--plugin", "--provider", "--expect-url", "--error-format"]
        )
        guard
            let pluginID = parsed.values["--plugin"], ManagedAccountPlugin(rawValue: pluginID) != nil,
            let providerID = parsed.values["--provider"], !providerID.isEmpty,
            let expectURL = parsed.values["--expect-url"], !expectURL.isEmpty else {
            throw VaultError.processFailure("Missing required serve-session options (--plugin, --provider, --expect-url).")
        }
        let promptReason = "Unlock \(pluginID) API key '\(providerID)' for \(expectURL)"
        let record = try await VaultKeychainClient.liveValue.load(pluginID, providerID, promptReason)
        try VaultProcessSupervisor.verifyOriginBinding(expectURL: expectURL, record: record)

        let lifecycle = try VaultSessionLifecycleServer()
        let proxy = try EphemeralSecretProxy(
            configuration: .init(
                allowedBaseURL: record.allowedBaseUrl,
                authHeader: record.authHeader
            ),
            secret: record.secret
        )
        do {
            _ = try await proxy.start()
        } catch {
            lifecycle.cleanup()
            throw error
        }
        let localURL = await proxy.localBaseURL

        struct ReadyPayload: Encodable {
            let local_base_url: String
            let placeholder_token: String
            let session_socket: String
            let state: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let readyData = try encoder.encode(ReadyPayload(
            local_base_url: localURL,
            placeholder_token: proxy.placeholderToken,
            session_socket: lifecycle.socketPath,
            state: "ready"
        ))
        FileHandle.standardOutput.write(readyData)
        FileHandle.standardOutput.write(Data("\n".utf8))

        await lifecycle.waitForLifecycleEnd(
            stdinFD: STDIN_FILENO,
            watchSignals: true,
            attachTimeout: .seconds(15),
            onAttached: { spawned in
                let reply = spawned ? "{\"state\":\"attached\"}\n" : "{\"state\":\"spawn_failed\"}\n"
                FileHandle.standardOutput.write(Data(reply.utf8))
            }
        )
        await proxy.stop()
    }

    /// Lightweight, non-prompting foreground wrapper used by `agent restart` to
    /// tie `serve-session` strictly to the restarted Agent process rather than
    /// the persistent tmux pane shell.
    private static func runExecSession(_ args: [String]) async throws -> Int32 {
        guard let delimiter = args.firstIndex(of: "--"), delimiter + 1 < args.count else {
            throw VaultError.processFailure("Expected `-- <command> [args...]` after exec-session options.")
        }
        let optionArgs = Array(args[..<delimiter])
        let targetCommand = args[delimiter + 1]
        let targetArgs = Array(args[(delimiter + 2)...])
        let parsed = try parseFlagsStrict(optionArgs, allowedValueFlags: ["--socket", "--error-format"])
        guard let socketPath = parsed.values["--socket"], !socketPath.isEmpty else {
            throw VaultError.processFailure("Missing required --socket option for exec-session.")
        }
        return try await VaultSessionLifecycleClient.runAndWait(
            socketPath: socketPath,
            command: targetCommand,
            arguments: targetArgs,
            environment: ProcessInfo.processInfo.environment
        )
    }

    /// Non-interactive preflight check run before destructive operations (such
    /// as `agent restart`) so locked-screen / missing-profile / URL-mismatch
    /// errors fail immediately without killing the running agent or triggering
    /// a duplicate Touch ID prompt.
    private static func runPreflight(_ args: [String]) throws {
        let parsed = try parseFlagsStrict(
            args,
            allowedValueFlags: ["--plugin", "--provider", "--expect-url", "--error-format"]
        )
        guard
            let pluginID = parsed.values["--plugin"], ManagedAccountPlugin(rawValue: pluginID) != nil,
            let providerID = parsed.values["--provider"], !providerID.isEmpty,
            let expectURL = parsed.values["--expect-url"], !expectURL.isEmpty else {
            throw VaultError.processFailure("Missing required preflight options (--plugin, --provider, --expect-url).")
        }
        try VaultPreflightEvaluator.evaluate(
            pluginID: pluginID,
            providerID: providerID,
            expectURL: expectURL,
            keychain: .liveValue,
            metadataStore: VaultMetadataStore(),
            isScreenLockedOrHeadless: { isScreenLockedOrHeadless() },
            canEvaluateOwnerAuthentication: {
                let context = LAContext()
                var authError: NSError?
                let ok = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError)
                return (ok, authError?.localizedDescription)
            }
        )
        print("ready")
    }

    private static func isScreenLockedOrHeadless() -> Bool {
        guard let sessionInfo = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return true
        }
        if let locked = sessionInfo["CGSSessionScreenIsLocked"] as? Bool, locked {
            return true
        }
        if let lockedNum = sessionInfo["CGSSessionScreenIsLocked"] as? NSNumber, lockedNum.boolValue {
            return true
        }
        if let onConsole = sessionInfo["kCGSSessionOnConsoleKey"] as? Bool, !onConsole {
            return true
        }
        if let onConsoleNum = sessionInfo["kCGSSessionOnConsoleKey"] as? NSNumber, !onConsoleNum.boolValue {
            return true
        }
        return false
    }

    private static func runStatus(_ args: [String]) throws {
        let parsed = try parseFlagsStrict(args, allowedValueFlags: [], allowedBooleanFlags: ["--json"])
        let wantsJSON = parsed.flags.contains("--json")
        let status = VaultKeychainClient.liveValue.capabilityStatus()
        if wantsJSON {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(status)
            // swiftlint:disable:next optional_data_string_conversion - JSONEncoder always emits UTF-8.
            print(String(decoding: data, as: UTF8.self))
        } else {
            switch status {
            case let .available(accessGroup, teamID):
                print("CtrlXVault available (team: \(teamID), access group: \(accessGroup))")
            case let .unavailable(reason):
                print("CtrlXVault unavailable: \(reason.message)")
            }
        }
    }

    private static func parseRevisionExpectation(
        values: [String: String],
        flags: Set<String>
    ) throws -> VaultRevisionExpectation {
        let hasAbsent = flags.contains("--if-absent")
        let hasLegacy = flags.contains("--if-legacy-no-revision")
        let exactRev = values["--if-revision"]
        let count = (hasAbsent ? 1 : 0) + (hasLegacy ? 1 : 0) + (exactRev != nil ? 1 : 0)
        guard count <= 1 else {
            throw VaultError.processFailure("Specify at most one of --if-absent, --if-legacy-no-revision, or --if-revision.")
        }
        if hasAbsent { return .absent }
        if hasLegacy { return .legacyWithoutRevision }
        if let exactRev {
            guard !exactRev.isEmpty else {
                throw VaultError.processFailure("--if-revision cannot be empty.")
            }
            return .exact(exactRev)
        }
        return .any
    }

    private static func parseCurrentPolicyExpectation(
        values: [String: String]
    ) throws -> VaultCurrentPolicyExpectation {
        guard let raw = values["--expect-current-policy"] else {
            return .any
        }
        guard let parsed = VaultCurrentPolicyExpectation.fromCLIFlag(raw) else {
            throw VaultError.processFailure("Invalid --expect-current-policy '\(raw)'. Use none, touch-id, or unattended.")
        }
        return parsed
    }

    private static func parseKeychainRevisionExpectation(
        values: [String: String]
    ) throws -> VaultRevisionExpectation? {
        guard let raw = values["--expect-keychain-revision"] else {
            return nil
        }
        guard let parsed = VaultRevisionExpectation.fromKeychainCLIFlag(raw) else {
            throw VaultError.processFailure("Invalid --expect-keychain-revision '\(raw)'. Use none, legacy, or rev:<revision>.")
        }
        return parsed
    }

    private static func runSet(_ args: [String]) async throws {
        let parsed = try parseFlagsStrict(
            args,
            allowedValueFlags: ["--plugin", "--provider", "--url", "--auth", "--policy", "--if-revision", "--expect-keychain-revision", "--expect-current-policy", "--error-format"],
            allowedBooleanFlags: ["--secret-stdin", "--if-absent", "--if-legacy-no-revision", "--json"]
        )
        let revisionExpectation = try parseRevisionExpectation(values: parsed.values, flags: parsed.flags)
        let keychainRevisionExpectation = try parseKeychainRevisionExpectation(values: parsed.values)
        let currentPolicyExpectation = try parseCurrentPolicyExpectation(values: parsed.values)
        guard
            let pluginID = parsed.values["--plugin"], ManagedAccountPlugin(rawValue: pluginID) != nil,
            let providerID = parsed.values["--provider"], !providerID.isEmpty,
            !ManagedSubscriptionProviderID.isReservedCustomProviderID(providerID, pluginID: pluginID),
            let rawURL = parsed.values["--url"],
            let rawAuth = parsed.values["--auth"],
            let authHeader = VaultAuthHeader.fromCLIFlag(rawAuth) else {
            throw VaultError.processFailure("Missing or invalid arguments for `set`. Expected --plugin, --provider, --url (https://...), --auth.")
        }
        let normalizedURL = try VaultLaunchSpec.normalizedBaseURLString(rawURL)

        let requestedPolicy: VaultAccessPolicy?
        if let rawPolicy = parsed.values["--policy"] {
            guard let parsedPolicy = VaultAccessPolicy.fromCLIFlag(rawPolicy) else {
                throw VaultError.processFailure("Invalid --policy '\(rawPolicy)'. Use touch-id or unattended.")
            }
            requestedPolicy = parsedPolicy
        } else {
            requestedPolicy = nil
        }

        let secret: String
        if parsed.flags.contains("--secret-stdin") || isatty(STDIN_FILENO) == 0 {
            var data = FileHandle.standardInput.readDataToEndOfFile()
            defer {
                if !data.isEmpty {
                    let count = data.count
                    data.withUnsafeMutableBytes { rawBuffer in
                        if let base = rawBuffer.baseAddress {
                            _ = memset_s(base, count, 0, count)
                        }
                    }
                }
            }
            // swiftlint:disable:next optional_data_string_conversion - Preserve replacement decoding for arbitrary stdin bytes.
            secret = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            secret = try readSecretFromTTY(prompt: "API key for \(pluginID)/\(providerID) (\(normalizedURL)): ")
        }
        guard !secret.isEmpty, secret.utf8.count <= 8_192, !secret.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw VaultError.processFailure("API key must be non-empty, <= 8192 bytes, and contain no control characters.")
        }

        let record = VaultProviderSecretRecord(
            pluginID: pluginID,
            providerID: providerID,
            allowedBaseUrl: normalizedURL,
            authHeader: authHeader,
            secret: secret,
            accessPolicy: requestedPolicy
        )
        let reason = "Save API key for \(pluginID) provider '\(providerID)' bound to \(normalizedURL)"
        let metadata = try await VaultMetadataStore().storeSecretAtomically(
            record: record,
            reason: reason,
            keychain: .liveValue,
            ifAbsent: revisionExpectation == .absent,
            expectedRevision: revisionExpectation,
            expectedKeychainRevision: keychainRevisionExpectation,
            expectedCurrentPolicy: currentPolicyExpectation,
            defaultNewPolicyWhenUnset: requestedPolicy == nil ? VaultAccessPolicy.defaultForNewProvider : nil
        )
        if parsed.flags.contains("--json") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(metadata)
            // swiftlint:disable:next optional_data_string_conversion - JSONEncoder always emits UTF-8.
            print(String(decoding: data, as: UTF8.self))
        } else {
            print("Stored \(pluginID)/\(providerID) bound to \(normalizedURL) in CtrlXVault (\(metadata.effectiveAccessPolicy.badgeTitle)).")
        }
    }

    private static func runSetPolicy(_ args: [String]) async throws {
        let parsed = try parseFlagsStrict(
            args,
            allowedValueFlags: ["--plugin", "--provider", "--policy", "--if-revision", "--expect-keychain-revision", "--expect-current-policy", "--expect-url", "--expect-auth", "--error-format"],
            allowedBooleanFlags: ["--if-absent", "--if-legacy-no-revision", "--json"]
        )
        let revisionExpectation = try parseRevisionExpectation(values: parsed.values, flags: parsed.flags)
        let keychainRevisionExpectation = try parseKeychainRevisionExpectation(values: parsed.values)
        let currentPolicyExpectation = try parseCurrentPolicyExpectation(values: parsed.values)
        guard
            let pluginID = parsed.values["--plugin"], ManagedAccountPlugin(rawValue: pluginID) != nil,
            let providerID = parsed.values["--provider"], !providerID.isEmpty,
            let rawPolicy = parsed.values["--policy"],
            let newPolicy = VaultAccessPolicy.fromCLIFlag(rawPolicy) else {
            throw VaultError.processFailure("Missing or invalid arguments for `set-policy`. Expected --plugin, --provider, --policy <touch-id|unattended>.")
        }
        let expectedBaseURL: String?
        if let rawExpectedURL = parsed.values["--expect-url"] {
            expectedBaseURL = try VaultLaunchSpec.normalizedBaseURLString(rawExpectedURL)
        } else {
            expectedBaseURL = nil
        }
        let expectedAuthHeader: VaultAuthHeader?
        if let rawExpectedAuth = parsed.values["--expect-auth"] {
            guard let parsedAuth = VaultAuthHeader.fromCLIFlag(rawExpectedAuth) else {
                throw VaultError.processFailure("Invalid --expect-auth '\(rawExpectedAuth)'.")
            }
            expectedAuthHeader = parsedAuth
        } else {
            expectedAuthHeader = nil
        }

        let reason = "Switch CtrlXVault access policy for \(pluginID) provider '\(providerID)' to \(newPolicy.badgeTitle)"
        let metadata = try await VaultMetadataStore().updatePolicyAtomically(
            pluginID: pluginID,
            providerID: providerID,
            newPolicy: newPolicy,
            reason: reason,
            keychain: .liveValue,
            revisionExpectation: revisionExpectation,
            expectedKeychainRevision: keychainRevisionExpectation,
            expectedCurrentPolicy: currentPolicyExpectation,
            expectedBaseURL: expectedBaseURL,
            expectedAuthHeader: expectedAuthHeader
        )
        if parsed.flags.contains("--json") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(metadata)
            // swiftlint:disable:next optional_data_string_conversion - JSONEncoder always emits UTF-8.
            print(String(decoding: data, as: UTF8.self))
        } else {
            print("Updated \(pluginID)/\(providerID) access policy to \(metadata.effectiveAccessPolicy.badgeTitle).")
        }
    }

    /// Non-prompting policy inspection comparing `providers.json` against
    /// Keychain slots (`R05`). Never reads secret plaintext.
    private static func runInspectPolicies(_ args: [String]) throws {
        let parsed = try parseFlagsStrict(
            args,
            allowedValueFlags: ["--plugin", "--probe", "--error-format"],
            allowedBooleanFlags: ["--json"]
        )
        let pluginID = parsed.values["--plugin"]
        if let pluginID, ManagedAccountPlugin(rawValue: pluginID) == nil {
            throw VaultError.unsupportedPlugin(pluginID)
        }
        let additional = VaultHelperClient.decodeProbeList(parsed.values["--probe"])
        let capability = VaultKeychainClient.liveValue.capabilityStatus()
        if case let .unavailable(reason) = capability {
            throw VaultError.unavailable(reason)
        }
        let entries = try VaultMetadataStore().inspectPolicies(
            keychain: .liveValue,
            pluginID: pluginID,
            additionalProviders: additional
        )
        if parsed.flags.contains("--json") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(entries)
            // swiftlint:disable:next optional_data_string_conversion - JSONEncoder always emits UTF-8.
            print(String(decoding: data, as: UTF8.self))
        } else {
            for entry in entries {
                let idxLabel = entry.indexPolicy?.rawValue ?? "missing"
                let live = entry.keychainPolicy?.rawValue ?? "missing"
                let status = entry.isOutOfSync ? "out_of_sync" : "ok"
                print("\(entry.pluginID)\t\(entry.providerID)\tindex=\(idxLabel)\tkeychain=\(live)\t\(status)")
            }
        }
    }

    /// Non-prompting index recovery reconciling `providers.json` access
    /// policies from Keychain's authoritative slots (`R05`).
    private static func runSyncIndex(_ args: [String]) throws {
        let parsed = try parseFlagsStrict(
            args,
            allowedValueFlags: ["--plugin", "--provider", "--probe", "--error-format"],
            allowedBooleanFlags: ["--json"]
        )
        let pluginID = parsed.values["--plugin"]
        if let pluginID, ManagedAccountPlugin(rawValue: pluginID) == nil {
            throw VaultError.unsupportedPlugin(pluginID)
        }
        let providerID = parsed.values["--provider"]
        let additional = VaultHelperClient.decodeProbeList(parsed.values["--probe"])
        let capability = VaultKeychainClient.liveValue.capabilityStatus()
        if case let .unavailable(reason) = capability {
            throw VaultError.unavailable(reason)
        }
        let result = try VaultMetadataStore().syncPoliciesFromKeychain(
            keychain: .liveValue,
            pluginID: pluginID,
            providerID: providerID,
            additionalProviders: additional
        )
        if parsed.flags.contains("--json") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(result)
            // swiftlint:disable:next optional_data_string_conversion - JSONEncoder always emits UTF-8.
            print(String(decoding: data, as: UTF8.self))
        } else if result.allResolved {
            print("Synchronized \(result.synced.count) Vault metadata entr\(result.synced.count == 1 ? "y" : "ies") with Keychain.")
        } else {
            print("Synchronized \(result.synced.count) Vault metadata entr\(result.synced.count == 1 ? "y" : "ies"); \(result.unresolved.count) unresolved (missing in Keychain or index).")
        }
    }

    private static func runRemove(_ args: [String]) async throws {
        let parsed = try parseFlagsStrict(
            args,
            allowedValueFlags: ["--plugin", "--provider", "--if-revision", "--error-format"]
        )
        guard
            let pluginID = parsed.values["--plugin"], ManagedAccountPlugin(rawValue: pluginID) != nil,
            let providerID = parsed.values["--provider"], !providerID.isEmpty else {
            throw VaultError.processFailure("Missing --plugin or --provider for `rm`.")
        }
        let expectedRevision = parsed.values["--if-revision"]
        let reason = "Delete API key for \(pluginID) provider '\(providerID)' from CtrlXVault"
        try await VaultMetadataStore().removeSecretAtomically(
            pluginID: pluginID,
            providerID: providerID,
            reason: reason,
            keychain: .liveValue,
            expectedRevision: expectedRevision
        )
        print("Removed \(pluginID)/\(providerID) from CtrlXVault.")
    }

    private static func runProxy(
        _ args: [String],
        statusFilePath: String?,
        onChildReady: @escaping @Sendable () -> Void
    ) async throws -> Int32 {
        guard let delimiter = args.firstIndex(of: "--"), delimiter + 1 < args.count else {
            throw VaultError.processFailure("Expected `-- <command> [args...]` after proxy options.")
        }
        let optionArgs = Array(args[..<delimiter])
        let targetCommand = args[delimiter + 1]
        let targetArgs = Array(args[(delimiter + 2)...])

        let parsed = try parseFlagsStrict(
            optionArgs,
            allowedValueFlags: ["--plugin", "--provider", "--expect-url", "--env-key", "--base-url-env", "--unset", "--status-file", "--error-format"]
        )
        guard
            let pluginID = parsed.values["--plugin"], ManagedAccountPlugin(rawValue: pluginID) != nil,
            let providerID = parsed.values["--provider"], !providerID.isEmpty,
            let expectURL = parsed.values["--expect-url"], !expectURL.isEmpty,
            let envKey = parsed.values["--env-key"], !envKey.isEmpty else {
            throw VaultError.processFailure("Missing required proxy options (--plugin, --provider, --expect-url, --env-key).")
        }
        let unsetKeys = (parsed.values["--unset"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        let request = VaultProcessSupervisor.ProxyLaunchRequest(
            pluginID: pluginID,
            providerID: providerID,
            expectURL: expectURL,
            envKey: envKey,
            baseURLEnvKey: parsed.values["--base-url-env"],
            unsetKeys: unsetKeys,
            targetCommand: targetCommand,
            targetArguments: targetArgs
        )
        return try await VaultProcessSupervisor().run(
            request,
            keychain: .liveValue,
            beforeSpawn: {
                if let statusFilePath {
                    try VaultLaunchHandshake.verifyActive(statusFilePath: statusFilePath)
                }
            },
            onReady: { childPID in
                if let statusFilePath {
                    try VaultLaunchHandshake.writeStatusStrict(
                        VaultLaunchStatusEvent(state: "ready", childPID: childPID),
                        to: statusFilePath
                    )
                }
                onChildReady()
            }
        )
    }

    private static func extractPreDelimiterFlag(_ name: String, from args: [String]) -> String? {
        let prefix = args.firstIndex(of: "--").map { Array(args[..<$0]) } ?? args
        guard let idx = prefix.firstIndex(of: name), idx + 1 < prefix.count else {
            return nil
        }
        return prefix[idx + 1]
    }

    private static func writeLaunchStatus(_ event: VaultLaunchStatusEvent, to path: String) {
        try? VaultLaunchHandshake.writeStatusStrict(event, to: path)
    }

    private static func parseFlagsStrict(
        _ args: [String],
        allowedValueFlags: Set<String>,
        allowedBooleanFlags: Set<String> = []
    ) throws -> (values: [String: String], flags: Set<String>) {
        try VaultHelperClient.parseHelperFlagsStrict(
            args,
            allowedValueFlags: allowedValueFlags,
            allowedBooleanFlags: allowedBooleanFlags
        )
    }

    private static func readSecretFromTTY(prompt: String) throws -> String {
        guard let cString = getpass(prompt) else {
            throw VaultError.processFailure("Failed to read secret from TTY.")
        }
        defer {
            let length = strlen(cString)
            if length > 0 {
                _ = memset_s(cString, length, 0, length)
            }
        }
        return String(cString: cString).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct JSONErrorEnvelope: Encodable {
        struct Detail: Encodable {
            let code: String
            let message: String
        }

        let id: String
        let ok: Bool
        let error: Detail
    }

    private static func writeError(code: String, message: String, format: String? = nil) {
        if format?.lowercased() == "json" {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(JSONErrorEnvelope(id: UUID().uuidString, ok: false, error: .init(code: code, message: message))) {
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data("\n".utf8))
                return
            }
        }
        let line = "[\(code)] \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
}

private final class AtomicLaunchFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var launched = false

    func markLaunched() {
        lock.withLock { launched = true }
    }

    var hasLaunched: Bool {
        lock.withLock { launched }
    }
}
