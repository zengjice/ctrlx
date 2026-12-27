import CtrlxVaultProtocol
import Darwin
import Dependencies
import DependenciesMacros
import Foundation

/// Handle to a pre-authorized `CtrlXVault serve-session` proxy running inside
/// `CtrlXVault.app`. Carries ONLY the loopback URL and ephemeral placeholder
/// token — real API keys never leave `CtrlXVault`.
public struct VaultAuthorizedSession: Sendable {
    public let localBaseURL: String
    public let placeholderToken: String
    /// One-shot Unix socket path used by `CtrlXVault exec-session` to bind the
    /// proxy lifetime strictly to the restarted Agent process.
    public let sessionSocketPath: String?
    /// Signals `serve-session` to expect attachment and waits until
    /// `exec-session` has connected to `sessionSocketPath`. Throws if binding
    /// fails so the Host cancels the proxy and surfaces an error.
    public let awaitAttach: @Sendable () async throws -> Void
    /// Cancels and tears down the authorized proxy if the subsequent launch
    /// fails before attachment completes.
    public let cancel: @Sendable () async -> Void

    public init(
        localBaseURL: String,
        placeholderToken: String,
        sessionSocketPath: String? = nil,
        awaitAttach: @escaping @Sendable () async throws -> Void = {},
        cancel: @escaping @Sendable () async -> Void
    ) {
        self.localBaseURL = localBaseURL
        self.placeholderToken = placeholderToken
        self.sessionSocketPath = sessionSocketPath
        self.awaitAttach = awaitAttach
        self.cancel = cancel
    }
}

/// Client used by `CtrlX` GUI and `CtrlxCLI` to invoke the separately signed
/// `CtrlXVault.app/Contents/MacOS/CtrlXVault` helper without touching Data
/// Protection Keychain directly and without ever passing secrets via argv.
@DependencyClient
public struct VaultHelperClient: Sendable {
    public var resolveBinaryURL: @Sendable () -> URL? = { nil }
    public var status: @Sendable () async -> VaultCapabilityStatus = { .unavailable(reason: .helperNotFound) }
    public var setSecret: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ allowedBaseURL: String,
        _ authHeader: VaultAuthHeader,
        _ secret: String
    ) async throws -> VaultProviderMetadata
    /// Conditionally creates a new Vault entry ONLY when no entry exists yet
    /// under `providers.lock` (`--if-absent`, `R36`); throws
    /// `VaultError.entryAlreadyExists` without touching Keychain if another
    /// writer committed first.
    public var setSecretIfAbsent: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ allowedBaseURL: String,
        _ authHeader: VaultAuthHeader,
        _ secret: String
    ) async throws -> VaultProviderMetadata = { _, _, _, _, _ in throw VaultError.unavailable(.helperNotFound) }
    /// Stores or rotates a Vault credential with an optional explicit access
    /// policy (`nil` preserves existing Keychain policy or defaults new items
    /// to `.unattended`).
    public var setSecretWithPolicy: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ allowedBaseURL: String,
        _ authHeader: VaultAuthHeader,
        _ secret: String,
        _ policy: VaultAccessPolicy?,
        _ ifAbsent: Bool
    ) async throws -> VaultProviderMetadata = { _, _, _, _, _, _, _ in
        throw VaultError.unavailable(.helperNotFound)
    }
    /// CAS-protected variant of `setSecretWithPolicy` (`R02` / `R06`) used by
    /// GUI rotation and re-entry flows so stale forms never overwrite newer
    /// policies or credentials (including across index `partialCommit` or
    /// missing-index recovery).
    public var setSecretWithPolicyChecked: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ allowedBaseURL: String,
        _ authHeader: VaultAuthHeader,
        _ secret: String,
        _ policy: VaultAccessPolicy?,
        _ expectedRevision: VaultRevisionExpectation,
        _ expectedKeychainRevision: VaultRevisionExpectation?,
        _ expectedCurrentPolicy: VaultCurrentPolicyExpectation
    ) async throws -> VaultProviderMetadata = { _, _, _, _, _, _, _, _, _ in
        throw VaultError.unavailable(.helperNotFound)
    }
    /// Switches the access policy of an existing Vault credential without
    /// re-entering or exporting the API key. Always requires local Touch ID /
    /// macOS password confirmation.
    public var setPolicy: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ policy: VaultAccessPolicy
    ) async throws -> VaultProviderMetadata = { _, _, _ in
        throw VaultError.unavailable(.helperNotFound)
    }
    /// CAS-protected policy switch (`R06`) used by GUI edit flows to reject
    /// stale forms if the credential was concurrently replaced or re-bound.
    public var setPolicyChecked: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ policy: VaultAccessPolicy,
        _ expectedRevision: VaultRevisionExpectation,
        _ expectedKeychainRevision: VaultRevisionExpectation?,
        _ expectedCurrentPolicy: VaultCurrentPolicyExpectation,
        _ expectedBaseURL: String?,
        _ expectedAuthHeader: VaultAuthHeader?
    ) async throws -> VaultProviderMetadata = { _, _, _, _, _, _, _, _ in
        throw VaultError.unavailable(.helperNotFound)
    }
    /// Non-prompting policy consistency check comparing `providers.json` (plus
    /// optional configured `vault_data_protection` providers) against Keychain
    /// slots (`R05`).
    public var inspectPolicies: @Sendable (
        _ pluginID: String?,
        _ additionalProviders: [(pluginID: String, providerID: String)]
    ) async throws -> [VaultPolicySyncEntry] = { _, _ in [] }
    /// Non-prompting recovery that reconciles `providers.json` access policies
    /// from Keychain's authoritative slots (`R05`) and reports any unresolved
    /// unilateral-missing entries.
    public var syncPolicies: @Sendable (
        _ pluginID: String?,
        _ providerID: String?,
        _ additionalProviders: [(pluginID: String, providerID: String)]
    ) async throws -> VaultPolicySyncResult = { _, _, _ in
        throw VaultError.unavailable(.helperNotFound)
    }
    public var removeSecret: @Sendable (_ pluginID: String, _ providerID: String) async throws -> Void
    /// Conditionally deletes a Vault entry ONLY when its committed metadata
    /// `revision` still matches `expectedRevision` under `providers.lock`.
    /// Returns `true` if deleted, `false` if a newer write superseded it.
    public var removeSecretIfRevision: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ expectedRevision: String
    ) async throws -> Bool = { _, _, _ in false }
    public var preflight: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ expectURL: String
    ) async throws -> Void = { _, _, _ in }
    /// Non-prompting check confirming BOTH a real Keychain item exists AND
    /// metadata matches `(expectedBaseURL, expectedAuthHeader)`.
    public var exists: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ expectedBaseURL: String,
        _ expectedAuthHeader: VaultAuthHeader
    ) async throws -> Bool = { _, _, _, _ in false }
    /// Same as `exists`, additionally requiring `metadata.revision == expectedRevision`
    /// when `expectedRevision != nil`.
    public var existsWithRevision: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ expectedBaseURL: String,
        _ expectedAuthHeader: VaultAuthHeader,
        _ expectedRevision: String?
    ) async throws -> Bool = { _, _, _, _, _ in false }
    /// Same as `existsWithRevision`, additionally verifying Keychain's
    /// authoritative access policy when `expectedPolicy != nil` (`R03`).
    public var existsWithRevisionAndPolicy: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ expectedBaseURL: String,
        _ expectedAuthHeader: VaultAuthHeader,
        _ expectedRevision: String?,
        _ expectedPolicy: VaultAccessPolicy?
    ) async throws -> Bool = { _, _, _, _, _, _ in false }
    /// Pre-authorizes a single Vault proxy session (one Touch ID prompt) BEFORE
    /// terminating an existing Agent during restart.
    public var authorizeSession: @Sendable (
        _ pluginID: String,
        _ providerID: String,
        _ expectURL: String,
        _ timeout: Duration
    ) async throws -> VaultAuthorizedSession
}

public extension VaultHelperClient {
    init(
        resolveBinaryURL: @escaping @Sendable () -> URL?,
        status: @escaping @Sendable () async -> VaultCapabilityStatus,
        setSecret: @escaping @Sendable (
            _ pluginID: String,
            _ providerID: String,
            _ allowedBaseURL: String,
            _ authHeader: VaultAuthHeader,
            _ secret: String
        ) async throws -> VaultProviderMetadata,
        setSecretIfAbsent: @escaping @Sendable (
            _ pluginID: String,
            _ providerID: String,
            _ allowedBaseURL: String,
            _ authHeader: VaultAuthHeader,
            _ secret: String
        ) async throws -> VaultProviderMetadata,
        removeSecret: @escaping @Sendable (_ pluginID: String, _ providerID: String) async throws -> Void,
        removeSecretIfRevision: @escaping @Sendable (
            _ pluginID: String,
            _ providerID: String,
            _ expectedRevision: String
        ) async throws -> Bool,
        preflight: @escaping @Sendable (_ pluginID: String, _ providerID: String, _ expectURL: String) async throws -> Void,
        exists: @escaping @Sendable (
            _ pluginID: String,
            _ providerID: String,
            _ expectedBaseURL: String,
            _ expectedAuthHeader: VaultAuthHeader
        ) async throws -> Bool,
        existsWithRevision: @escaping @Sendable (
            _ pluginID: String,
            _ providerID: String,
            _ expectedBaseURL: String,
            _ expectedAuthHeader: VaultAuthHeader,
            _ expectedRevision: String?
        ) async throws -> Bool,
        authorizeSession: @escaping @Sendable (
            _ pluginID: String,
            _ providerID: String,
            _ expectURL: String,
            _ timeout: Duration
        ) async throws -> VaultAuthorizedSession
    ) {
        self.init(
            resolveBinaryURL: resolveBinaryURL,
            status: status,
            setSecret: setSecret,
            setSecretIfAbsent: setSecretIfAbsent,
            setSecretWithPolicy: { pluginID, providerID, url, auth, secret, _, ifAbsent in
                if ifAbsent {
                    return try await setSecretIfAbsent(pluginID, providerID, url, auth, secret)
                }
                return try await setSecret(pluginID, providerID, url, auth, secret)
            },
            setSecretWithPolicyChecked: { pluginID, providerID, url, auth, secret, _, expectedRevision, _, expectedCurrentPolicy in
                if case .absent = expectedRevision, expectedCurrentPolicy != .exact(.touchID), expectedCurrentPolicy != .exact(.unattended) {
                    return try await setSecretIfAbsent(pluginID, providerID, url, auth, secret)
                }
                return try await setSecret(pluginID, providerID, url, auth, secret)
            },
            setPolicy: { _, _, _ in
                throw VaultError.unavailable(.helperNotFound)
            },
            setPolicyChecked: { _, _, _, _, _, _, _, _ in
                throw VaultError.unavailable(.helperNotFound)
            },
            inspectPolicies: { _, _ in [] },
            syncPolicies: { _, _, _ in
                throw VaultError.unavailable(.helperNotFound)
            },
            removeSecret: removeSecret,
            removeSecretIfRevision: removeSecretIfRevision,
            preflight: preflight,
            exists: exists,
            existsWithRevision: existsWithRevision,
            existsWithRevisionAndPolicy: { pluginID, providerID, url, auth, rev, _ in
                try await existsWithRevision(pluginID, providerID, url, auth, rev)
            },
            authorizeSession: authorizeSession
        )
    }

    static func defaultHelperURL() -> URL? {
        // 1. When running inside CtrlX.app (Host GUI)
        let bundleCandidate = VaultLaunchSpec.vaultBinaryURL(relativeToAppBundle: Bundle.main.bundleURL)
        if FileManager.default.isExecutableFile(atPath: bundleCandidate.path) {
            return bundleCandidate.resolvingSymlinksInPath()
        }
        // 2. When running as CtrlXCLI inside CtrlX.app/Contents/MacOS/CtrlXCLI
        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            let cliURL = URL(fileURLWithPath: arg0).resolvingSymlinksInPath()
            let cliCandidate = VaultLaunchSpec.vaultBinaryURL(relativeToCLIBinary: cliURL)
            if FileManager.default.isExecutableFile(atPath: cliCandidate.path) {
                return cliCandidate.resolvingSymlinksInPath()
            }
        }
        // 3. Explicit override for local development or isolated E2E verification
        if
            let override = ProcessInfo.processInfo.environment["CTRLX_VAULT_BIN"],
            !override.isEmpty,
            FileManager.default.isExecutableFile(atPath: override) {
            return URL(fileURLWithPath: override).resolvingSymlinksInPath()
        }
        return nil
    }
}

extension VaultHelperClient: DependencyKey {
    public static let testValue = VaultHelperClient(
        resolveBinaryURL: { nil },
        status: { .unavailable(reason: .helperNotFound) },
        setSecret: { _, _, _, _, _ in throw VaultError.unavailable(.helperNotFound) },
        setSecretIfAbsent: { _, _, _, _, _ in throw VaultError.unavailable(.helperNotFound) },
        setSecretWithPolicy: { _, _, _, _, _, _, _ in throw VaultError.unavailable(.helperNotFound) },
        setSecretWithPolicyChecked: { _, _, _, _, _, _, _, _, _ in throw VaultError.unavailable(.helperNotFound) },
        setPolicy: { _, _, _ in throw VaultError.unavailable(.helperNotFound) },
        setPolicyChecked: { _, _, _, _, _, _, _, _ in throw VaultError.unavailable(.helperNotFound) },
        inspectPolicies: { _, _ in [] },
        syncPolicies: { _, _, _ in throw VaultError.unavailable(.helperNotFound) },
        removeSecret: { _, _ in throw VaultError.unavailable(.helperNotFound) },
        removeSecretIfRevision: { _, _, _ in throw VaultError.unavailable(.helperNotFound) },
        preflight: { _, _, _ in },
        exists: { _, _, _, _ in false },
        existsWithRevision: { _, _, _, _, _ in false },
        existsWithRevisionAndPolicy: { _, _, _, _, _, _ in false },
        authorizeSession: { _, _, _, _ in throw VaultError.unavailable(.helperNotFound) }
    )

    public static let previewValue = VaultHelperClient(
        resolveBinaryURL: { URL(fileURLWithPath: "/Applications/CtrlX.app/Contents/Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault") },
        status: { .available(accessGroup: "PREVIEW.com.gravtice.ctrlx.vault", teamID: "PREVIEW") },
        setSecret: { pluginID, providerID, url, auth, _ in
            VaultProviderMetadata(pluginID: pluginID, providerID: providerID, allowedBaseUrl: url, authHeader: auth, accessPolicy: .defaultForNewProvider)
        },
        setSecretIfAbsent: { pluginID, providerID, url, auth, _ in
            VaultProviderMetadata(pluginID: pluginID, providerID: providerID, allowedBaseUrl: url, authHeader: auth, accessPolicy: .defaultForNewProvider)
        },
        setSecretWithPolicy: { pluginID, providerID, url, auth, _, policy, _ in
            VaultProviderMetadata(
                pluginID: pluginID,
                providerID: providerID,
                allowedBaseUrl: url,
                authHeader: auth,
                accessPolicy: policy ?? .defaultForNewProvider
            )
        },
        setSecretWithPolicyChecked: { pluginID, providerID, url, auth, _, policy, _, _, _ in
            VaultProviderMetadata(
                pluginID: pluginID,
                providerID: providerID,
                allowedBaseUrl: url,
                authHeader: auth,
                accessPolicy: policy ?? .defaultForNewProvider
            )
        },
        setPolicy: { pluginID, providerID, policy in
            VaultProviderMetadata(
                pluginID: pluginID,
                providerID: providerID,
                allowedBaseUrl: "https://api.example.com",
                authHeader: .authorizationBearer,
                accessPolicy: policy
            )
        },
        setPolicyChecked: { pluginID, providerID, policy, _, _, _, url, auth in
            VaultProviderMetadata(
                pluginID: pluginID,
                providerID: providerID,
                allowedBaseUrl: url ?? "https://api.example.com",
                authHeader: auth ?? .authorizationBearer,
                accessPolicy: policy
            )
        },
        inspectPolicies: { _, _ in [] },
        syncPolicies: { _, _, _ in VaultPolicySyncResult(synced: [], unresolved: []) },
        removeSecret: { _, _ in },
        removeSecretIfRevision: { _, _, _ in true },
        preflight: { _, _, _ in },
        exists: { _, _, _, _ in true },
        existsWithRevision: { _, _, _, _, _ in true },
        existsWithRevisionAndPolicy: { _, _, _, _, _, _ in true },
        authorizeSession: { _, _, _, _ in
            VaultAuthorizedSession(
                localBaseURL: "http://127.0.0.1:49152",
                placeholderToken: "ctrlx-tok-preview",
                sessionSocketPath: "/tmp/ctrlx-preview.sock",
                awaitAttach: {},
                cancel: {}
            )
        }
    )

    public static let liveValue = makeLive(
        binaryURL: { defaultHelperURL() },
        metadataStore: { VaultMetadataStore() }
    )

    static func makeLive(
        binaryURL: @escaping @Sendable () -> URL?,
        metadataStore: @escaping @Sendable () -> VaultMetadataStore
    ) -> VaultHelperClient {
        VaultHelperClient(
            resolveBinaryURL: binaryURL,
            status: {
                guard let binary = binaryURL() else {
                    return .unavailable(reason: .helperNotFound)
                }
                do {
                    let output = try await runHelper(binary: binary, arguments: ["status", "--json"], stdinData: nil)
                    return try JSONDecoder().decode(VaultCapabilityStatus.self, from: output.stdout)
                } catch {
                    return .unavailable(reason: .missingProvisioningProfile)
                }
            },
            setSecret: { pluginID, providerID, allowedBaseURL, authHeader, secret in
                try await Self.runSetHelper(
                    binaryURL: binaryURL,
                    metadataStore: metadataStore,
                    pluginID: pluginID,
                    providerID: providerID,
                    allowedBaseURL: allowedBaseURL,
                    authHeader: authHeader,
                    secret: secret,
                    policy: nil,
                    expectedRevision: .any,
                    expectedKeychainRevision: nil,
                    expectedCurrentPolicy: .any
                )
            },
            setSecretIfAbsent: { pluginID, providerID, allowedBaseURL, authHeader, secret in
                try await Self.runSetHelper(
                    binaryURL: binaryURL,
                    metadataStore: metadataStore,
                    pluginID: pluginID,
                    providerID: providerID,
                    allowedBaseURL: allowedBaseURL,
                    authHeader: authHeader,
                    secret: secret,
                    policy: nil,
                    expectedRevision: .absent,
                    expectedKeychainRevision: nil,
                    expectedCurrentPolicy: .any
                )
            },
            setSecretWithPolicy: { pluginID, providerID, allowedBaseURL, authHeader, secret, policy, ifAbsent in
                try await Self.runSetHelper(
                    binaryURL: binaryURL,
                    metadataStore: metadataStore,
                    pluginID: pluginID,
                    providerID: providerID,
                    allowedBaseURL: allowedBaseURL,
                    authHeader: authHeader,
                    secret: secret,
                    policy: policy,
                    expectedRevision: ifAbsent ? .absent : .any,
                    expectedKeychainRevision: nil,
                    expectedCurrentPolicy: .any
                )
            },
            setSecretWithPolicyChecked: { pluginID, providerID, allowedBaseURL, authHeader, secret, policy, expectedRevision, expectedKeychainRevision, expectedCurrentPolicy in
                try await Self.runSetHelper(
                    binaryURL: binaryURL,
                    metadataStore: metadataStore,
                    pluginID: pluginID,
                    providerID: providerID,
                    allowedBaseURL: allowedBaseURL,
                    authHeader: authHeader,
                    secret: secret,
                    policy: policy,
                    expectedRevision: expectedRevision,
                    expectedKeychainRevision: expectedKeychainRevision,
                    expectedCurrentPolicy: expectedCurrentPolicy
                )
            },
            setPolicy: { pluginID, providerID, policy in
                try await Self.runSetPolicyHelper(
                    binaryURL: binaryURL,
                    metadataStore: metadataStore,
                    pluginID: pluginID,
                    providerID: providerID,
                    policy: policy,
                    expectedRevision: .any,
                    expectedKeychainRevision: nil,
                    expectedCurrentPolicy: .any,
                    expectedBaseURL: nil,
                    expectedAuthHeader: nil
                )
            },
            setPolicyChecked: { pluginID, providerID, policy, expectedRevision, expectedKeychainRevision, expectedCurrentPolicy, expectedBaseURL, expectedAuthHeader in
                try await Self.runSetPolicyHelper(
                    binaryURL: binaryURL,
                    metadataStore: metadataStore,
                    pluginID: pluginID,
                    providerID: providerID,
                    policy: policy,
                    expectedRevision: expectedRevision,
                    expectedKeychainRevision: expectedKeychainRevision,
                    expectedCurrentPolicy: expectedCurrentPolicy,
                    expectedBaseURL: expectedBaseURL,
                    expectedAuthHeader: expectedAuthHeader
                )
            },
            inspectPolicies: { pluginID, additionalProviders in
                try await Self.runInspectPoliciesHelper(
                    binaryURL: binaryURL,
                    pluginID: pluginID,
                    additionalProviders: additionalProviders
                )
            },
            syncPolicies: { pluginID, providerID, additionalProviders in
                try await Self.runSyncPoliciesHelper(
                    binaryURL: binaryURL,
                    pluginID: pluginID,
                    providerID: providerID,
                    additionalProviders: additionalProviders
                )
            },
            removeSecret: { pluginID, providerID in
                guard let binary = binaryURL() else {
                    throw VaultError.unavailable(.helperNotFound)
                }
                let output = try await runHelper(
                    binary: binary,
                    arguments: ["rm", "--plugin", pluginID, "--provider", providerID],
                    stdinData: nil
                )
                guard output.exitCode == 0 else {
                    throw parseHelperError(stderr: output.stderr, stdout: output.stdout, exitCode: output.exitCode)
                }
                // Helper is the sole writer of `providers.json`.
            },
            removeSecretIfRevision: { pluginID, providerID, expectedRevision in
                guard let binary = binaryURL() else {
                    throw VaultError.unavailable(.helperNotFound)
                }
                let output = try await runHelper(
                    binary: binary,
                    arguments: ["rm", "--plugin", pluginID, "--provider", providerID, "--if-revision", expectedRevision],
                    stdinData: nil
                )
                if output.exitCode == 0 {
                    return true
                }
                let parsed = parseHelperError(stderr: output.stderr, stdout: output.stdout, exitCode: output.exitCode)
                if case .revisionMismatch = parsed {
                    return false
                }
                throw parsed
            },
            preflight: { pluginID, providerID, expectURL in
                guard let binary = binaryURL() else {
                    throw VaultError.unavailable(.helperNotFound)
                }
                let normalized = try VaultLaunchSpec.normalizedBaseURLString(expectURL)
                let output = try await runHelper(
                    binary: binary,
                    arguments: [
                        "preflight",
                        "--plugin", pluginID,
                        "--provider", providerID,
                        "--expect-url", normalized,
                    ],
                    stdinData: nil
                )
                guard output.exitCode == 0 else {
                    throw parseHelperError(stderr: output.stderr, stdout: output.stdout, exitCode: output.exitCode)
                }
            },
            exists: { pluginID, providerID, expectedBaseURL, expectedAuthHeader in
                try await Self.runExistsCheck(
                    binaryURL: binaryURL,
                    pluginID: pluginID,
                    providerID: providerID,
                    expectedBaseURL: expectedBaseURL,
                    expectedAuthHeader: expectedAuthHeader,
                    expectedRevision: nil,
                    expectedPolicy: nil
                )
            },
            existsWithRevision: { pluginID, providerID, expectedBaseURL, expectedAuthHeader, expectedRevision in
                try await Self.runExistsCheck(
                    binaryURL: binaryURL,
                    pluginID: pluginID,
                    providerID: providerID,
                    expectedBaseURL: expectedBaseURL,
                    expectedAuthHeader: expectedAuthHeader,
                    expectedRevision: expectedRevision,
                    expectedPolicy: nil
                )
            },
            existsWithRevisionAndPolicy: { pluginID, providerID, expectedBaseURL, expectedAuthHeader, expectedRevision, expectedPolicy in
                try await Self.runExistsCheck(
                    binaryURL: binaryURL,
                    pluginID: pluginID,
                    providerID: providerID,
                    expectedBaseURL: expectedBaseURL,
                    expectedAuthHeader: expectedAuthHeader,
                    expectedRevision: expectedRevision,
                    expectedPolicy: expectedPolicy
                )
            },
            authorizeSession: { pluginID, providerID, expectURL, timeout in
                guard let binary = binaryURL() else {
                    throw VaultError.unavailable(.helperNotFound)
                }
                let normalized = try VaultLaunchSpec.normalizedBaseURLString(expectURL)
                return try await startAuthorizedSession(
                    binary: binary,
                    pluginID: pluginID,
                    providerID: providerID,
                    expectURL: normalized,
                    timeout: timeout
                )
            }
        )
    }

    private struct HelperOutput: Sendable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
    }

    /// Canonical `CtrlXVault set` argument builder shared with tests (`R36`, `R02` / `R06`).
    public static func buildSetArguments(
        pluginID: String,
        providerID: String,
        normalizedURL: String,
        authHeader: VaultAuthHeader,
        ifAbsent: Bool,
        policy: VaultAccessPolicy? = nil,
        expectedRevision: VaultRevisionExpectation? = nil,
        expectedKeychainRevision: VaultRevisionExpectation? = nil,
        expectedCurrentPolicy: VaultCurrentPolicyExpectation = .any
    ) -> [String] {
        var arguments = [
            "set",
            "--plugin", pluginID,
            "--provider", providerID,
            "--url", normalizedURL,
            "--auth", authHeader.rawValue,
            "--secret-stdin",
            "--json",
        ]
        if let policy {
            arguments += ["--policy", policy.cliFlagValue]
        }
        let expectation = expectedRevision ?? (ifAbsent ? .absent : .any)
        switch expectation {
        case .any:
            break
        case .absent:
            arguments.append("--if-absent")
        case .legacyWithoutRevision:
            arguments.append("--if-legacy-no-revision")
        case let .exact(rev):
            arguments += ["--if-revision", rev]
        }
        if let kcRevFlag = expectedKeychainRevision?.keychainCLIFlagValue {
            arguments += ["--expect-keychain-revision", kcRevFlag]
        }
        if let currentFlag = expectedCurrentPolicy.cliFlagValue {
            arguments += ["--expect-current-policy", currentFlag]
        }
        return arguments
    }

    /// Canonical `CtrlXVault set-policy` argument builder shared with tests.
    public static func buildSetPolicyArguments(
        pluginID: String,
        providerID: String,
        policy: VaultAccessPolicy,
        expectedRevision: VaultRevisionExpectation = .any,
        expectedKeychainRevision: VaultRevisionExpectation? = nil,
        expectedCurrentPolicy: VaultCurrentPolicyExpectation = .any,
        expectedBaseURL: String? = nil,
        expectedAuthHeader: VaultAuthHeader? = nil
    ) -> [String] {
        var arguments = [
            "set-policy",
            "--plugin", pluginID,
            "--provider", providerID,
            "--policy", policy.cliFlagValue,
            "--json",
        ]
        switch expectedRevision {
        case .any:
            break
        case .absent:
            arguments.append("--if-absent")
        case .legacyWithoutRevision:
            arguments.append("--if-legacy-no-revision")
        case let .exact(rev):
            arguments += ["--if-revision", rev]
        }
        if let kcRevFlag = expectedKeychainRevision?.keychainCLIFlagValue {
            arguments += ["--expect-keychain-revision", kcRevFlag]
        }
        if let currentFlag = expectedCurrentPolicy.cliFlagValue {
            arguments += ["--expect-current-policy", currentFlag]
        }
        if let expectedBaseURL, !expectedBaseURL.isEmpty {
            arguments += ["--expect-url", expectedBaseURL]
        }
        if let expectedAuthHeader {
            arguments += ["--expect-auth", expectedAuthHeader.rawValue]
        }
        return arguments
    }

    /// Canonical `CtrlXVault exists` argument builder shared with tests (`R03`).
    public static func buildExistsArguments(
        pluginID: String,
        providerID: String,
        normalizedURL: String,
        authHeader: VaultAuthHeader,
        expectedRevision: String? = nil,
        expectedPolicy: VaultAccessPolicy? = nil
    ) -> [String] {
        var arguments = [
            "exists",
            "--plugin", pluginID,
            "--provider", providerID,
            "--url", normalizedURL,
            "--auth", authHeader.rawValue,
        ]
        if let expectedRevision, !expectedRevision.isEmpty {
            arguments += ["--expect-revision", expectedRevision]
        }
        if let expectedPolicy {
            arguments += ["--expect-policy", expectedPolicy.cliFlagValue]
        }
        return arguments
    }

    /// Canonical `CtrlXVault` CLI flag parser shared by `CtrlxVault/main.swift`
    /// and tests so boolean flags (`--secret-stdin`, `--json`, `--if-absent`)
    /// are never silently dropped at any position (`R36`).
    public static func parseHelperFlags(_ args: [String]) -> (values: [String: String], flags: Set<String>) {
        var values: [String: String] = [:]
        var flags: Set<String> = []
        let booleanFlags: Set<String> = ["--secret-stdin", "--json", "--if-absent"]
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if booleanFlags.contains(arg) {
                flags.insert(arg)
                idx += 1
            } else if arg.hasPrefix("--"), idx + 1 < args.count {
                values[arg] = args[idx + 1]
                idx += 2
            } else {
                idx += 1
            }
        }
        return (values, flags)
    }

    /// Strict `CtrlXVault` flag parser (`R10`): rejects missing option values
    /// (including trailing `--policy` or `--policy --json`), duplicate options,
    /// unknown options, and stray positional tokens BEFORE reading secrets or
    /// prompting Touch ID.
    public static func parseHelperFlagsStrict(
        _ args: [String],
        allowedValueFlags: Set<String>,
        allowedBooleanFlags: Set<String> = []
    ) throws -> (values: [String: String], flags: Set<String>) {
        var values: [String: String] = [:]
        var flags: Set<String> = []
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if allowedBooleanFlags.contains(arg) {
                guard !flags.contains(arg) else {
                    throw VaultError.processFailure("Duplicate flag '\(arg)'.")
                }
                flags.insert(arg)
                idx += 1
            } else if allowedValueFlags.contains(arg) {
                guard idx + 1 < args.count else {
                    throw VaultError.processFailure("Missing value for option '\(arg)'.")
                }
                let value = args[idx + 1]
                guard !value.hasPrefix("--") else {
                    throw VaultError.processFailure("Missing value for option '\(arg)' before '\(value)'.")
                }
                guard values[arg] == nil else {
                    throw VaultError.processFailure("Duplicate option '\(arg)'.")
                }
                values[arg] = value
                idx += 2
            } else if arg.hasPrefix("--") {
                throw VaultError.processFailure("Unknown option '\(arg)'.")
            } else {
                throw VaultError.processFailure("Unexpected argument '\(arg)'.")
            }
        }
        return (values, flags)
    }

    private static func runSetHelper(
        binaryURL: @Sendable () -> URL?,
        metadataStore: @Sendable () -> VaultMetadataStore,
        pluginID: String,
        providerID: String,
        allowedBaseURL: String,
        authHeader: VaultAuthHeader,
        secret: String,
        policy: VaultAccessPolicy?,
        expectedRevision: VaultRevisionExpectation,
        expectedKeychainRevision: VaultRevisionExpectation?,
        expectedCurrentPolicy: VaultCurrentPolicyExpectation
    ) async throws -> VaultProviderMetadata {
        guard let binary = binaryURL() else {
            throw VaultError.unavailable(.helperNotFound)
        }
        let normalized = try VaultLaunchSpec.normalizedBaseURLString(allowedBaseURL)
        let arguments = buildSetArguments(
            pluginID: pluginID,
            providerID: providerID,
            normalizedURL: normalized,
            authHeader: authHeader,
            ifAbsent: expectedRevision == .absent,
            policy: policy,
            expectedRevision: expectedRevision,
            expectedKeychainRevision: expectedKeychainRevision,
            expectedCurrentPolicy: expectedCurrentPolicy
        )
        let output = try await runHelper(
            binary: binary,
            arguments: arguments,
            stdinData: Data(secret.utf8)
        )
        guard output.exitCode == 0 else {
            throw parseHelperError(stderr: output.stderr, stdout: output.stdout, exitCode: output.exitCode)
        }
        // Helper is the sole writer of `providers.json` and emits the exact
        // committed metadata (including its unique `revision`) on stdout so
        // concurrent writes never cross-read another revision.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let committed = try? decoder.decode(VaultProviderMetadata.self, from: output.stdout) {
            return committed
        }
        return metadataStore().metadata(pluginID: pluginID, providerID: providerID) ?? VaultProviderMetadata(
            pluginID: pluginID,
            providerID: providerID,
            allowedBaseUrl: normalized,
            authHeader: authHeader,
            updatedAt: Date(),
            accessPolicy: policy
        )
    }

    private static func runSetPolicyHelper(
        binaryURL: @Sendable () -> URL?,
        metadataStore: @Sendable () -> VaultMetadataStore,
        pluginID: String,
        providerID: String,
        policy: VaultAccessPolicy,
        expectedRevision: VaultRevisionExpectation,
        expectedKeychainRevision: VaultRevisionExpectation?,
        expectedCurrentPolicy: VaultCurrentPolicyExpectation,
        expectedBaseURL: String?,
        expectedAuthHeader: VaultAuthHeader?
    ) async throws -> VaultProviderMetadata {
        guard let binary = binaryURL() else {
            throw VaultError.unavailable(.helperNotFound)
        }
        let normalizedExpectedURL: String? = if let expectedBaseURL, !expectedBaseURL.isEmpty {
            try VaultLaunchSpec.normalizedBaseURLString(expectedBaseURL)
        } else {
            nil
        }
        let arguments = buildSetPolicyArguments(
            pluginID: pluginID,
            providerID: providerID,
            policy: policy,
            expectedRevision: expectedRevision,
            expectedKeychainRevision: expectedKeychainRevision,
            expectedCurrentPolicy: expectedCurrentPolicy,
            expectedBaseURL: normalizedExpectedURL,
            expectedAuthHeader: expectedAuthHeader
        )
        let output = try await runHelper(
            binary: binary,
            arguments: arguments,
            stdinData: nil
        )
        guard output.exitCode == 0 else {
            throw parseHelperError(stderr: output.stderr, stdout: output.stdout, exitCode: output.exitCode)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let committed = try? decoder.decode(VaultProviderMetadata.self, from: output.stdout) {
            return committed
        }
        if let stored = metadataStore().metadata(pluginID: pluginID, providerID: providerID) {
            return stored
        }
        throw VaultError.processFailure("CtrlXVault set-policy returned an invalid reply payload.")
    }

    private static func encodeProbeList(_ providers: [(pluginID: String, providerID: String)]) -> String? {
        let encoded = providers
            .filter { !$0.pluginID.isEmpty && !$0.providerID.isEmpty }
            .map { "\($0.pluginID):\($0.providerID)" }
        return encoded.isEmpty ? nil : encoded.joined(separator: ",")
    }

    public static func decodeProbeList(_ raw: String?) -> [(pluginID: String, providerID: String)] {
        guard let raw, !raw.isEmpty else { return [] }
        return raw.split(separator: ",").compactMap { pair in
            let parts = pair.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let pluginID = String(parts[0]).trimmingCharacters(in: .whitespaces)
            let providerID = String(parts[1]).trimmingCharacters(in: .whitespaces)
            guard ManagedAccountPlugin(rawValue: pluginID) != nil, !providerID.isEmpty else { return nil }
            return (pluginID: pluginID, providerID: providerID)
        }
    }

    private static func runInspectPoliciesHelper(
        binaryURL: @Sendable () -> URL?,
        pluginID: String?,
        additionalProviders: [(pluginID: String, providerID: String)]
    ) async throws -> [VaultPolicySyncEntry] {
        guard let binary = binaryURL() else {
            throw VaultError.unavailable(.helperNotFound)
        }
        var arguments = ["inspect-policies", "--json"]
        if let pluginID, !pluginID.isEmpty {
            arguments += ["--plugin", pluginID]
        }
        if let probe = encodeProbeList(additionalProviders) {
            arguments += ["--probe", probe]
        }
        let output = try await runHelper(binary: binary, arguments: arguments, stdinData: nil)
        guard output.exitCode == 0 else {
            throw parseHelperError(stderr: output.stderr, stdout: output.stdout, exitCode: output.exitCode)
        }
        guard let entries = try? JSONDecoder().decode([VaultPolicySyncEntry].self, from: output.stdout) else {
            throw VaultError.processFailure("CtrlXVault inspect-policies returned an invalid reply payload.")
        }
        return entries
    }

    private static func runSyncPoliciesHelper(
        binaryURL: @Sendable () -> URL?,
        pluginID: String?,
        providerID: String?,
        additionalProviders: [(pluginID: String, providerID: String)]
    ) async throws -> VaultPolicySyncResult {
        guard let binary = binaryURL() else {
            throw VaultError.unavailable(.helperNotFound)
        }
        var arguments = ["sync-index", "--json"]
        if let pluginID, !pluginID.isEmpty {
            arguments += ["--plugin", pluginID]
        }
        if let providerID, !providerID.isEmpty {
            arguments += ["--provider", providerID]
        }
        if let probe = encodeProbeList(additionalProviders) {
            arguments += ["--probe", probe]
        }
        let output = try await runHelper(binary: binary, arguments: arguments, stdinData: nil)
        guard output.exitCode == 0 else {
            throw parseHelperError(stderr: output.stderr, stdout: output.stdout, exitCode: output.exitCode)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let result = try? decoder.decode(VaultPolicySyncResult.self, from: output.stdout) else {
            throw VaultError.processFailure("CtrlXVault sync-index returned an invalid reply payload.")
        }
        return result
    }

    private static func runExistsCheck(
        binaryURL: @Sendable () -> URL?,
        pluginID: String,
        providerID: String,
        expectedBaseURL: String,
        expectedAuthHeader: VaultAuthHeader,
        expectedRevision: String?,
        expectedPolicy: VaultAccessPolicy?
    ) async throws -> Bool {
        guard let binary = binaryURL() else {
            throw VaultError.unavailable(.helperNotFound)
        }
        let normalized = try VaultLaunchSpec.normalizedBaseURLString(expectedBaseURL)
        let arguments = buildExistsArguments(
            pluginID: pluginID,
            providerID: providerID,
            normalizedURL: normalized,
            authHeader: expectedAuthHeader,
            expectedRevision: expectedRevision,
            expectedPolicy: expectedPolicy
        )
        let output = try await runHelper(
            binary: binary,
            arguments: arguments,
            stdinData: nil
        )
        guard output.exitCode == 0 else {
            throw parseHelperError(stderr: output.stderr, stdout: output.stdout, exitCode: output.exitCode)
        }
        struct ExistsReply: Decodable {
            let exists: Bool
            let metadata_matches: Bool
            let revision_unreadable: Bool?
        }
        guard let reply = try? JSONDecoder().decode(ExistsReply.self, from: output.stdout) else {
            throw VaultError.processFailure("CtrlXVault exists returned an invalid reply payload.")
        }
        if reply.revision_unreadable == true {
            throw VaultError.processFailure(
                "CtrlXVault could not read Keychain revision non-interactively for \(pluginID)/\(providerID); unlock Mac and retry."
            )
        }
        return reply.exists && reply.metadata_matches
    }

    private struct SessionReadyReply: Decodable {
        let state: String
        let local_base_url: String
        let placeholder_token: String
        let session_socket: String?
    }

    private struct SessionAttachedReply: Decodable {
        let state: String
    }

    private static func startAuthorizedSession(
        binary: URL,
        pluginID: String,
        providerID: String,
        expectURL: String,
        timeout: Duration
    ) async throws -> VaultAuthorizedSession {
        let process = Process()
        process.executableURL = binary.resolvingSymlinksInPath()
        process.arguments = [
            "serve-session",
            "--plugin", pluginID,
            "--provider", providerID,
            "--expect-url", expectURL,
        ]
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()

        let stopHelper: @Sendable () -> Void = {
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            if process.isRunning {
                kill(process.processIdentifier, SIGTERM)
            }
        }

        let (replyData, residualData): (Data, Data)
        do {
            (replyData, residualData) = try await withTaskCancellationHandler {
                try await Task.detached {
                    let deadline = ContinuousClock.now.advanced(by: timeout)
                    let readFD = outPipe.fileHandleForReading.fileDescriptor
                    var buffer = Data()
                    while ContinuousClock.now < deadline {
                        if Task.isCancelled {
                            stopHelper()
                            throw CancellationError()
                        }
                        var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                        let ready = poll(&pfd, 1, 50)
                        if ready > 0 {
                            var chunk = [UInt8](repeating: 0, count: 4096)
                            let count = Darwin.read(readFD, &chunk, chunk.count)
                            if count <= 0 { break }
                            buffer.append(contentsOf: chunk[0..<count])
                            if let newline = buffer.firstIndex(of: 10) {
                                let line = Data(buffer[..<newline])
                                let rest = Data(buffer[buffer.index(after: newline)...])
                                return (line, rest)
                            }
                        } else if !process.isRunning {
                            break
                        }
                    }
                    if process.isRunning {
                        stopHelper()
                        throw VaultError.touchIDRequired(
                            "Timed out waiting for CtrlXVault Touch ID approval on the Mac Host."
                        )
                    }
                    process.waitUntilExit()
                    let stderrData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    throw parseHelperError(stderr: stderrData, stdout: buffer, exitCode: process.terminationStatus)
                }.value
            } onCancel: {
                stopHelper()
            }
        } catch {
            stopHelper()
            try? errPipe.fileHandleForReading.close()
            throw error
        }

        try? errPipe.fileHandleForReading.close()

        guard
            let ready = try? JSONDecoder().decode(SessionReadyReply.self, from: replyData),
            ready.state == "ready",
            !ready.local_base_url.isEmpty,
            !ready.placeholder_token.isEmpty,
            let sessionSocket = ready.session_socket,
            !sessionSocket.isEmpty else {
            stopHelper()
            throw VaultError.processFailure("CtrlXVault serve-session returned an invalid readiness payload.")
        }

        let controlLock = NSLock()
        let controlClosed = LockedFlag()

        let cancelSession: @Sendable () -> Void = {
            controlLock.withLock {
                guard !controlClosed.value else { return }
                controlClosed.value = true
                try? inPipe.fileHandleForWriting.write(contentsOf: Data("cancel\n".utf8))
                try? inPipe.fileHandleForWriting.close()
                try? outPipe.fileHandleForReading.close()
                if process.isRunning {
                    kill(process.processIdentifier, SIGTERM)
                }
            }
        }

        return VaultAuthorizedSession(
            localBaseURL: ready.local_base_url,
            placeholderToken: ready.placeholder_token,
            sessionSocketPath: sessionSocket,
            awaitAttach: {
                let alreadyClosed = controlLock.withLock { () -> Bool in
                    if controlClosed.value { return true }
                    try? inPipe.fileHandleForWriting.write(contentsOf: Data("attach\n".utf8))
                    try? inPipe.fileHandleForWriting.close()
                    return false
                }
                guard !alreadyClosed else {
                    throw VaultError.processFailure("CtrlXVault proxy session was already closed before attach.")
                }

                do {
                    try await Task.detached {
                        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
                        let readFD = outPipe.fileHandleForReading.fileDescriptor
                        var buffer = residualData
                        while true {
                            if let newline = buffer.firstIndex(of: 10) {
                                let line = Data(buffer[..<newline])
                                if let reply = try? JSONDecoder().decode(SessionAttachedReply.self, from: line) {
                                    if reply.state == "attached" {
                                        return
                                    }
                                    if reply.state == "spawn_failed" {
                                        throw VaultError.processFailure("Restarted Agent executable failed to launch.")
                                    }
                                }
                                throw VaultError.processFailure("CtrlXVault serve-session returned an unexpected attach response.")
                            }
                            guard ContinuousClock.now < deadline else {
                                throw VaultError.processFailure("Timed out waiting for restarted Agent to attach to CtrlXVault proxy.")
                            }
                            if Task.isCancelled {
                                throw CancellationError()
                            }
                            var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                            let ready = poll(&pfd, 1, 50)
                            if ready > 0 {
                                var chunk = [UInt8](repeating: 0, count: 1024)
                                let count = Darwin.read(readFD, &chunk, chunk.count)
                                if count <= 0 {
                                    throw VaultError.processFailure("CtrlXVault proxy exited before the restarted Agent attached.")
                                }
                                buffer.append(contentsOf: chunk[0..<count])
                            } else if !process.isRunning {
                                throw VaultError.processFailure("CtrlXVault proxy exited before the restarted Agent attached.")
                            }
                        }
                    }.value
                    controlLock.withLock {
                        controlClosed.value = true
                        try? outPipe.fileHandleForReading.close()
                    }
                } catch {
                    cancelSession()
                    throw error
                }
            },
            cancel: {
                cancelSession()
            }
        )
    }

    private final class LockedFlag: @unchecked Sendable {
        var value = false
    }

    private static func runHelper(binary: URL, arguments: [String], stdinData: Data?) async throws -> HelperOutput {
        try await Task.detached {
            let process = Process()
            // Always invoke the resolved real bundle executable, never a symlink.
            process.executableURL = binary.resolvingSymlinksInPath()
            process.arguments = arguments

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let inPipe = Pipe()
            if stdinData != nil {
                process.standardInput = inPipe
            }

            try process.run()
            if let stdinData {
                try inPipe.fileHandleForWriting.write(contentsOf: stdinData)
                try inPipe.fileHandleForWriting.close()
            }
            let stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
            let stderr = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return HelperOutput(exitCode: process.terminationStatus, stdout: stdout, stderr: stderr)
        }.value
    }

    /// Strips structured `[code] ` stderr prefix or unwraps a JSON error
    /// envelope so downstream classifiers (such as
    /// `VaultError.isCompanionMetadataCleanupPartialCommit`) see the exact
    /// canonical message produced in-process (`R04` / `R08`).
    private static func normalizeHelperErrorMessage(_ text: String, code: String) -> String {
        struct JSONErrorBody: Decodable {
            struct Detail: Decodable {
                let code: String
                let message: String
            }
            let error: Detail
        }
        if let data = text.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(JSONErrorBody.self, from: data),
           decoded.error.code == code {
            return decoded.error.message
        }
        let bracketPrefix = "[\(code)] "
        if text.hasPrefix(bracketPrefix) {
            return String(text.dropFirst(bracketPrefix.count))
        }
        return text
    }

    /// Parses `CtrlXVault` stderr/stdout into a structured `VaultError`.
    /// Explicit helper error codes (`vault_partial_commit`, etc.) always take
    /// precedence over raw OSStatus substrings such as `-25308` (`R04`).
    public static func parseHelperError(stderr: Data, stdout: Data, exitCode: Int32) -> VaultError {
        // swiftlint:disable:next optional_data_string_conversion - Preserve readable process output when some bytes are invalid UTF-8.
        let message = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // swiftlint:disable:next optional_data_string_conversion - Preserve readable process output when some bytes are invalid UTF-8.
        let fallback = String(decoding: stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let text = message.isEmpty ? fallback : message

        // 1. Check explicit structured `[code]` / `vault_*` tokens first so a
        //    `vault_partial_commit` containing `(OSStatus -25308)` is never
        //    misclassified as `touchIDRequired`.
        if text.contains("vault_partial_commit") {
            return .partialCommit(normalizeHelperErrorMessage(text, code: "vault_partial_commit"))
        }
        if text.contains("vault_revision_mismatch") {
            return .revisionMismatch(normalizeHelperErrorMessage(text, code: "vault_revision_mismatch"))
        }
        if text.contains("vault_entry_exists") {
            return .entryAlreadyExists(normalizeHelperErrorMessage(text, code: "vault_entry_exists"))
        }
        if text.contains("vault_touch_id_required") {
            return .touchIDRequired(normalizeHelperErrorMessage(text, code: "vault_touch_id_required"))
        }
        if text.contains("vault_cancelled") {
            return .userCancelled
        }
        if text.contains("vault_url_mismatch") {
            return .urlMismatch(expected: normalizeHelperErrorMessage(text, code: "vault_url_mismatch"), bound: "")
        }
        if text.contains("vault_not_found") {
            return .notFound(normalizeHelperErrorMessage(text, code: "vault_not_found"))
        }
        if text.contains("vault_unavailable") {
            return .unavailable(.missingProvisioningProfile)
        }

        // 2. Fallback substring matching for unstructured diagnostics.
        if text.contains("-25308") {
            return .touchIDRequired(text)
        }
        if text.contains("provisioning profile") {
            return .unavailable(.missingProvisioningProfile)
        }
        return .processFailure(text.isEmpty ? "CtrlXVault exited with status \(exitCode)." : text)
    }

    /// Maps a `VaultLaunchStatusEvent` written by `CtrlXVault proxy --status-file`
    /// into a structured `VaultError` (or `nil` when `state == "ready"`).
    public static func error(from event: VaultLaunchStatusEvent) -> VaultError? {
        guard !event.isReady else { return nil }
        let msg = event.message ?? "CtrlXVault launch failed."
        switch event.code {
        case "vault_touch_id_required":
            return .touchIDRequired(msg)
        case "vault_cancelled":
            return .userCancelled
        case "vault_url_mismatch":
            return .urlMismatch(expected: msg, bound: "")
        case "vault_not_found":
            return .notFound(msg)
        case "vault_unavailable":
            return .unavailable(.missingProvisioningProfile)
        case "vault_partial_commit":
            return .partialCommit(msg)
        case "vault_revision_mismatch":
            return .revisionMismatch(msg)
        case "vault_entry_exists":
            return .entryAlreadyExists(msg)
        default:
            return .processFailure(msg)
        }
    }
}

/// Coordinates a per-launch non-secret status handshake file (`ready` vs error)
/// between the Host (tmux launcher / restart service) and the out-of-process
/// `CtrlXVault proxy` helper so Touch ID failures propagate cleanly back to
/// Viewers, remote CLI (`--host`), and Workflows. Never carries secrets.
public enum VaultLaunchHandshake {
    public struct Handle: Sendable {
        public let directoryURL: URL
        public let statusFileURL: URL

        public func cleanup() {
            try? FileManager.default.removeItem(at: directoryURL)
        }
    }

    public static func prepare() throws -> Handle {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-vault-status-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return Handle(
            directoryURL: dir,
            statusFileURL: dir.appendingPathComponent("status.json")
        )
    }

    /// Confirms that the Host's status handshake directory is still present
    /// (i.e. the Host has not timed out or cancelled this launch).
    public static func verifyActive(statusFilePath: String) throws {
        let parentDir = URL(fileURLWithPath: statusFilePath).deletingLastPathComponent().path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parentDir, isDirectory: &isDir), isDir.boolValue else {
            throw VaultError.userCancelled
        }
    }

    /// Writes `event` atomically into an existing handshake directory without
    /// recreating a removed parent directory. Throws if the Host already
    /// cleaned up after timeout/cancellation.
    public static func writeStatusStrict(_ event: VaultLaunchStatusEvent, to statusFilePath: String) throws {
        try verifyActive(statusFilePath: statusFilePath)
        let targetURL = URL(fileURLWithPath: statusFilePath)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(event)
        try data.write(to: targetURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
    }

    public static func waitForResult(
        _ handle: Handle,
        timeout: Duration = .seconds(45),
        pollInterval: Duration = .milliseconds(25),
        terminateChild: @escaping @Sendable (pid_t) -> Void = defaultTerminateChild
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let decoder = JSONDecoder()
        do {
            while true {
                try Task.checkCancellation()
                if let data = try? Data(contentsOf: handle.statusFileURL), !data.isEmpty,
                   let event = try? decoder.decode(VaultLaunchStatusEvent.self, from: data) {
                    handle.cleanup()
                    if let error = VaultHelperClient.error(from: event) {
                        throw error
                    }
                    return
                }
                guard ContinuousClock.now < deadline else { break }
                try await Task.sleep(for: pollInterval)
            }
        } catch is CancellationError {
            abortAndReapIfReady(handle, terminateChild: terminateChild)
            throw CancellationError()
        }
        abortAndReapIfReady(handle, terminateChild: terminateChild)
        throw VaultError.touchIDRequired(
            "Timed out waiting for CtrlXVault Touch ID approval on the Mac Host."
        )
    }

    /// Atomically moves the handshake directory aside before inspecting any
    /// final `status.json`. Either the helper's `writeStatusStrict` runs after
    /// the rename (failing `verifyActive` and reaping its child itself), or it
    /// completed before the rename and we inspect `child_pid` inside the moved
    /// directory and terminate it directly — guaranteeing a single terminal
    /// state ("started" vs "cancelled").
    private static func abortAndReapIfReady(
        _ handle: Handle,
        terminateChild: @Sendable (pid_t) -> Void
    ) {
        let abortDir = handle.directoryURL
            .deletingLastPathComponent()
            .appendingPathComponent(handle.directoryURL.lastPathComponent + ".aborting", isDirectory: true)
        if Darwin.rename(handle.directoryURL.path, abortDir.path) == 0 {
            let statusURL = abortDir.appendingPathComponent(handle.statusFileURL.lastPathComponent)
            if
                let data = try? Data(contentsOf: statusURL),
                !data.isEmpty,
                let event = try? JSONDecoder().decode(VaultLaunchStatusEvent.self, from: data),
                event.isReady,
                let pid = event.childPID,
                pid > 0,
                pid != getpid() {
                terminateChild(pid)
            }
            try? FileManager.default.removeItem(at: abortDir)
        } else {
            handle.cleanup()
        }
    }

    public static func defaultTerminateChild(_ pid: pid_t) {
        guard pid > 0, pid != getpid() else { return }
        _ = kill(pid, SIGTERM)
        for _ in 0..<20 {
            if kill(pid, 0) != 0 && errno == ESRCH {
                return
            }
            usleep(10_000)
        }
        _ = kill(pid, SIGKILL)
    }
}
