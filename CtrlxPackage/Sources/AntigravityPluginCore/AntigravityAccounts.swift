import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AntigravityPluginCore: AgentAccountReporting {
    public func dashboardAccounts() async -> [DashboardAccount] {
        @Dependency(ProcessRunner.self) var process
        @Dependency(\.date.now) var now
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
        var seen = Set<String>()
        var accounts: [DashboardAccount] = []
        for root in [home] + additionalConfigFolders where seen.insert(root).inserted {
            let label = root == home ? "Default" : URL(fileURLWithPath: root).lastPathComponent
            guard root == home else {
                accounts.append(.init(id: root, pluginID: Self.pluginID, providerName: "Antigravity", label: label, configurationLabel: label, availability: .unsupported, detail: "The native usage command does not select an alternate Gemini directory."))
                continue
            }
            do {
                let reply = try await process.run(command, ["usage", "--json"], ["ANTIGRAVITY_GEMINI_DIR": root, "TMUX_PANE": ""], 15)
                guard reply.isSuccess, !reply.outputTruncated else { throw AgentModelError("Antigravity quota lookup failed.") }
                try accounts.append(AntigravityQuotaParser.account(reply.stdout, root: root, label: label, now: now))
            } catch {
                accounts.append(.init(id: root, pluginID: Self.pluginID, providerName: "Antigravity", label: label, configurationLabel: label, availability: .failed, detail: "Could not refresh Antigravity quotas. Check CLI sign-in and version."))
            }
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

    static func account(_ data: Data, root: String, label: String, now: Date) throws -> DashboardAccount {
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
        // The CLI provides quota pools, not a provider-issued account identity.
        // Keep configurations separate across Hosts and never cache another login's values.
        return .init(id: root, pluginID: AntigravityPluginCore.pluginID, providerName: "Antigravity", label: label, configurationLabel: label, authentication: windows.isEmpty ? .unknown : .signedIn, availability: windows.isEmpty ? .unsupported : .available, detail: windows.isEmpty ? "This authentication method did not report subscription quotas." : nil, quotaObservedAt: windows.isEmpty ? nil : now, windows: windows)
    }
}
