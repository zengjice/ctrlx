import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
#if os(macOS)
    import CtrlxVaultCore
    import CtrlxVaultProtocol
#endif

extension AntigravityPluginCore: AgentAccountReporting {
    public func dashboardAccounts() async -> [DashboardAccount] {
        @Dependency(ProcessRunner.self) var process
        @Dependency(AgentResumeExecutableClient.self) var executables
        @Dependency(LoginShellPath.self) var loginShellPath
        @Dependency(\.date.now) var now
        let home = defaultConfigRootPath()
        #if os(macOS)
            let aliases = accountRegistry.aliasByPath(Self.pluginID)
            let managedRoots = Set(managedConfigRootPaths())
        #else
            let aliases: [String: String] = [:]
            let managedRoots: Set<String> = []
        #endif
        let resolvedExecutable = (try? await executables.resolve(nil, command)) ?? command
        var accounts: [DashboardAccount] = []
        for root in allConfigRoots() {
            let isDefault = root == home
            let isManaged = managedRoots.contains(root)
            let alias = isDefault ? "Default" : (aliases[root] ?? URL(fileURLWithPath: root).lastPathComponent)

            #if os(macOS)
                var exactEnv = ProcessInfo.processInfo.environment
                exactEnv["PATH"] = ProcessRunner.effectivePath(
                    resolved: loginShellPath.resolve(),
                    inherited: exactEnv["PATH"]
                )
                ManagedAccountPlugin.antigravity.applySubscriptionEnvironment(
                    to: &exactEnv,
                    configDirectoryPath: root,
                    usesDefaultDirectory: isDefault
                )
                exactEnv["TMUX_PANE"] = ""
                let usageArgs = isDefault
                    ? ["usage", "--json"]
                    : ManagedAccountPlugin.antigravity.managedDirectoryPrefixArguments(configDirectoryPath: root) + ["usage", "--json"]

                if !isDefault {
                    do {
                        try accountProbe.verifyManagedIsolation(resolvedExecutable, exactEnv)
                    } catch {
                        accounts.append(.init(
                            id: root,
                            pluginID: Self.pluginID,
                            providerName: "Antigravity",
                            label: alias,
                            configurationLabel: alias,
                            availability: isManaged ? .failed : .unsupported,
                            detail: isManaged
                                ? "Managed Antigravity isolation could not be verified on this CLI binary."
                                : "The native usage command could not verify isolated directory selection."
                        ))
                        continue
                    }
                }

                // D08: Verify login identity before and after `usage --json` so
                // an account switch mid-probe never mixes quotas across accounts.
                let beforeIdentity = accountProbe.probeLoginStatus(resolvedExecutable, root, isDefault, exactEnv)
                if let beforeIdentity, !beforeIdentity.loggedIn {
                    accounts.append(.init(
                        id: root,
                        pluginID: Self.pluginID,
                        providerName: "Antigravity",
                        label: alias,
                        configurationLabel: alias,
                        authentication: .signedOut,
                        availability: .unsupported,
                        detail: "Sign in to Antigravity in this account to view quotas."
                    ))
                    continue
                }

                do {
                    let reply = try await process.runWithExactEnvironment(
                        resolvedExecutable,
                        usageArgs,
                        exactEnv,
                        15,
                        2 * 1_024 * 1_024,
                        nil
                    )
                    guard reply.isSuccess, !reply.outputTruncated else { throw AgentModelError("Antigravity quota lookup failed.") }
                    let afterIdentity = accountProbe.probeLoginStatus(resolvedExecutable, root, isDefault, exactEnv)
                    if let beforeIdentity, let afterIdentity {
                        guard AntigravityAccountProbe.identitiesConsistent(before: beforeIdentity, after: afterIdentity) else {
                            accounts.append(.init(
                                id: root,
                                pluginID: Self.pluginID,
                                providerName: "Antigravity",
                                label: alias,
                                configurationLabel: alias,
                                availability: .failed,
                                detail: "Antigravity sign-in changed while refreshing quotas. Refresh again."
                            ))
                            continue
                        }
                    } else if afterIdentity?.loggedIn == false {
                        accounts.append(.init(
                            id: root,
                            pluginID: Self.pluginID,
                            providerName: "Antigravity",
                            label: alias,
                            configurationLabel: alias,
                            authentication: .signedOut,
                            availability: .failed,
                            detail: "Antigravity sign-in changed while refreshing quotas."
                        ))
                        continue
                    }
                    let verifiedEmail = afterIdentity?.email ?? beforeIdentity?.email
                    try accounts.append(AntigravityQuotaParser.account(
                        reply.stdout,
                        root: root,
                        label: verifiedEmail ?? alias,
                        configurationLabel: alias,
                        email: verifiedEmail,
                        now: now
                    ))
                } catch {
                    accounts.append(.init(
                        id: root,
                        pluginID: Self.pluginID,
                        providerName: "Antigravity",
                        label: alias,
                        configurationLabel: alias,
                        availability: .failed,
                        detail: "Could not refresh Antigravity quotas. Check CLI sign-in and version."
                    ))
                }
            #else
                guard isDefault else {
                    accounts.append(.init(id: root, pluginID: Self.pluginID, providerName: "Antigravity", label: alias, configurationLabel: alias, availability: .unsupported, detail: "The native usage command does not select an alternate Gemini directory."))
                    continue
                }
                do {
                    let reply = try await process.run(resolvedExecutable, ["usage", "--json"], ["ANTIGRAVITY_GEMINI_DIR": root, "TMUX_PANE": ""], 15)
                    guard reply.isSuccess, !reply.outputTruncated else { throw AgentModelError("Antigravity quota lookup failed.") }
                    try accounts.append(AntigravityQuotaParser.account(reply.stdout, root: root, label: alias, now: now))
                } catch {
                    accounts.append(.init(id: root, pluginID: Self.pluginID, providerName: "Antigravity", label: alias, configurationLabel: alias, availability: .failed, detail: "Could not refresh Antigravity quotas. Check CLI sign-in and version."))
                }
            #endif
        }
        return accounts
    }
}

enum AntigravityQuotaParser {
    private struct Reply: Decodable {
        let command: Command
        struct Command: Decodable { let name: String
            let data: Usage
        }

        struct Usage: Decodable { let groups: [Group]? }
        struct Group: Decodable { let name: String
            let buckets: [Bucket]
        }

        struct Bucket: Decodable {
            let id: String
            let name: String
            let window: String
            let remaining_fraction: Double
            let reset_time: String?
        }
    }

    static func account(
        _ data: Data,
        root: String,
        label: String,
        configurationLabel: String? = nil,
        email: String? = nil,
        now: Date
    ) throws -> DashboardAccount {
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard ["usage", "/usage"].contains(reply.command.name) else { throw AgentModelError("Unexpected Antigravity quota response.") }
        var windows: [DashboardQuotaWindow] = []
        var ids = Set<String>()
        for group in reply.command.data.groups ?? [] {
            for bucket in group.buckets {
                guard bucket.remaining_fraction.isFinite, (0...1).contains(bucket.remaining_fraction), !bucket.id.isEmpty else {
                    throw AgentModelError("Invalid Antigravity quota window.")
                }
                let id = group.name + ":" + bucket.id + ":" + bucket.window
                guard ids.insert(id).inserted else { throw AgentModelError("Ambiguous Antigravity quota window.") }
                let resetsAt = bucket.reset_time.flatMap { text in
                    let formatter = ISO8601DateFormatter()
                    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                    return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
                }
                let title = [group.name, bucket.name, bucket.window].filter { !$0.isEmpty }.joined(separator: " · ")
                windows.append(.init(id: id, title: String(title.prefix(160)), usedPercent: (1 - bucket.remaining_fraction) * 100, resetsAt: resetsAt))
            }
        }
        let normalizedEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let identity: DashboardAccountIdentity? = if let normalizedEmail, !normalizedEmail.isEmpty, !windows.isEmpty {
            DashboardAccountIdentity(
                providerID: "google",
                accountID: normalizedEmail,
                workspaceID: "",
                poolID: AntigravityPluginCore.pluginID
            )
        } else {
            nil
        }
        return .init(
            id: root,
            pluginID: AntigravityPluginCore.pluginID,
            providerName: "Antigravity",
            label: label,
            configurationLabel: configurationLabel ?? label,
            identity: identity,
            authentication: windows.isEmpty ? .unknown : .signedIn,
            availability: windows.isEmpty ? .unsupported : .available,
            detail: windows.isEmpty ? "This authentication method did not report subscription quotas." : nil,
            quotaObservedAt: windows.isEmpty ? nil : now,
            windows: windows
        )
    }
}
