import CtrlxCommon
import CtrlxNetworking
import Dependencies
import Foundation

actor CodexAccountReporter {
    private struct CacheKey: Equatable {
        let auth: CodexAccountParser.AuthIdentity?
        let live: CodexAccountParser.LiveIdentity?
    }

    @Dependency(CodexAccountClient.self) private var client
    @Dependency(AccountConfigurationClient.self) private var files
    @Dependency(\.date.now) private var now
    private var cached: [String: (identity: CacheKey, accounts: [DashboardAccount])] = [:]

    func accounts(
        command: String,
        roots: [URL],
        aliasesByPath: [String: String] = [:]
    ) async -> [DashboardAccount] {
        var result: [DashboardAccount] = []
        var seen: Set<String> = []
        let defaultPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
        for root in roots.map(\.standardizedFileURL) where seen.insert(root.path).inserted {
            let label = aliasesByPath[root.path] ?? (root.path == defaultPath ? "Default" : root.lastPathComponent)
            let authURL = root.appendingPathComponent("auth.json")
            var observedIdentity: CodexAccountParser.AuthIdentity?
            var observedLive: CodexAccountParser.LiveIdentity?
            do {
                observedIdentity = try CodexAccountParser.identity(auth: await files.read(authURL))
                let resolved = try await readVerifiedSnapshot(
                    command: command,
                    root: root,
                    authURL: authURL,
                    initialFileIdentity: observedIdentity
                )
                observedIdentity = resolved.fileIdentity
                observedLive = resolved.liveIdentity
                let accounts = try CodexAccountParser.accounts(
                    reply: resolved.reply,
                    identity: resolved.fileIdentity,
                    sourceID: root.path,
                    label: label,
                    date: now
                )
                cached[root.path] = (CacheKey(auth: resolved.fileIdentity, live: resolved.liveIdentity), accounts)
                result += accounts
            } catch {
                let failure: String
                if case CodexAccountError.timeout = error {
                    failure = "Codex quota refresh timed out."
                } else if case CodexAccountError.identityChanged = error {
                    cached[root.path] = nil
                    failure = "Codex account changed while refreshing quotas."
                } else {
                    failure = "Could not refresh Codex quotas."
                }
                let canReuseCached: Bool = if case CodexAccountError.identityChanged = error {
                    false
                } else if let previous = cached[root.path] {
                    if let observedIdentity {
                        previous.identity.auth == observedIdentity
                    } else if let observedLive {
                        previous.identity.auth == nil && previous.identity.live == observedLive
                    } else {
                        // Without auth.json or a fresh live identity, we cannot prove
                        // keyring mode still belongs to the previously cached account
                        // unless auth.json remained absent and no switch was observed.
                        previous.identity.auth == nil && previous.identity.live != nil
                    }
                } else {
                    false
                }
                if canReuseCached, let previous = cached[root.path] {
                    result += previous.accounts.map { account in
                        var account = account
                        account.configurationLabel = label
                        account.availability = .failed
                        account.authentication = .unknown
                        account.detail = failure + " Showing the last observation."
                        return account
                    }
                } else {
                    result.append(.init(
                        id: root.path,
                        pluginID: "codex",
                        providerName: "Codex",
                        label: label,
                        configurationLabel: label,
                        availability: .failed,
                        detail: failure + " Check CLI sign-in and version."
                    ))
                }
            }
        }
        cached = cached.filter { seen.contains($0.key) }
        return result
    }

    private struct VerifiedSnapshot {
        let reply: CodexAccountReply
        let fileIdentity: CodexAccountParser.AuthIdentity?
        let liveIdentity: CodexAccountParser.LiveIdentity?
    }

    /// Reads an account + quota snapshot and verifies that neither `auth.json`
    /// nor keyring-backed `account/read` identity changed mid-request. Retries
    /// at most once on an observed mid-request switch before failing cleanly.
    private func readVerifiedSnapshot(
        command: String,
        root: URL,
        authURL: URL,
        initialFileIdentity: CodexAccountParser.AuthIdentity?
    ) async throws -> VerifiedSnapshot {
        for attempt in 0..<2 {
            let beforeFile: CodexAccountParser.AuthIdentity? = if attempt == 0 {
                initialFileIdentity
            } else {
                try CodexAccountParser.identity(auth: await files.read(authURL))
            }
            let reply = try await client.read(command, root.path)
            let afterFile = try CodexAccountParser.identity(auth: await files.read(authURL))
            let fileConsistent = beforeFile == afterFile
            let liveConsistent = CodexAccountParser.isReplyIdentityConsistent(
                reply: reply,
                fileIdentity: afterFile
            )
            if fileConsistent && liveConsistent {
                return VerifiedSnapshot(
                    reply: reply,
                    fileIdentity: afterFile,
                    liveIdentity: CodexAccountParser.liveIdentity(reply: reply)
                )
            }
            cached[root.path] = nil
            if attempt == 1 {
                throw CodexAccountError.identityChanged
            }
        }
        throw CodexAccountError.identityChanged
    }
}
