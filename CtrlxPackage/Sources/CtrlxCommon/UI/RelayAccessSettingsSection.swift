import CtrlxNetworking
import Dependencies
import SwiftUI

@MainActor
public struct RelayAccessSettingsSection: View {
    let server: String
    let pairID: String?
    let role: String?
    let title: String
    let restriction: RelayAccessFailure?
    let hosts: [PairedHost]
    let hostRestriction: (String) -> RelayAccessFailure?
    let reconnectHost: @MainActor (String) async -> Void
    let onMeteredChange: (Bool) -> Void
    let onWillChangeAccountCredential: @MainActor () -> Void
    let onDidChangeAccountCredential: @MainActor (_ validatedAccountID: String?, _ server: String) async -> Void
    let reconnect: @MainActor () async -> Void

    @Dependency(RelayCredentials.self) private var credentials
    @Dependency(RelayAccessClient.self) private var client
    @State private var access: RelayAccessStatus?
    @State private var keyDraft = ""
    @State private var keyServer: String?
    @State private var error: String?
    @State private var working = false
    @State private var requestID = UUID()
    @State private var responses: [String: ViewerRelayAccessSnapshot.Response] = [:]

    public init(
        server: String,
        pairID: String? = nil,
        role: String? = nil,
        title: String = "Relay Traffic",
        restriction: RelayAccessFailure? = nil,
        hosts: [PairedHost] = [],
        hostRestriction: @escaping (String) -> RelayAccessFailure? = { _ in nil },
        reconnectHost: @escaping @MainActor (String) async -> Void = { _ in },
        onMeteredChange: @escaping (Bool) -> Void = { _ in },
        onWillChangeAccountCredential: @escaping @MainActor () -> Void = { },
        onDidChangeAccountCredential: @escaping @MainActor (_ validatedAccountID: String?, _ server: String) async -> Void = { _, _ in },
        reconnect: @escaping @MainActor () async -> Void
    ) {
        self.server = server
        self.pairID = pairID
        self.role = role
        self.title = title
        self.restriction = restriction
        self.hosts = hosts
        self.hostRestriction = hostRestriction
        self.reconnectHost = reconnectHost
        self.onMeteredChange = onMeteredChange
        self.onWillChangeAccountCredential = onWillChangeAccountCredential
        self.onDidChangeAccountCredential = onDidChangeAccountCredential
        self.reconnect = reconnect
    }

    public var body: some View {
        Group {
            if access?.metered != false || !snapshot.accounts.isEmpty || !snapshot.unresolvedHosts.isEmpty {
                Section {
                    if pairID == nil {
                        SecureField("Access Key", text: $keyDraft)
                            .autocorrectionDisabled()
                            .disabled(keyServer != server)
                            .accessibilityIdentifier("relay-access-key")
                        Button("Save Access Key") {
                            Task { await saveKey() }
                        }
                        .disabled(working || keyServer != server || keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("relay-access-save")
                    }
                    ForEach(snapshot.accounts) { account in
                        RelayQuotaRows(quota: account.quota)
                        if !account.hosts.isEmpty {
                            LabeledContent("Hosts", value: account.hosts.map(\.displayName).joined(separator: ", "))
                        }
                    }
                    ForEach(hosts) { host in
                        if let message = responses[host.id]?.error ?? responses[host.id]?.status?.failure?.message ?? hostRestriction(host.id)?.message {
                            LabeledContent(host.displayName) {
                                Text(message).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                            }
                        }
                    }
                    if let message = error ?? access?.failure?.message ?? restriction?.message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                    Button("Check and Reconnect") {
                        Task { await refresh(retry: true) }
                    }
                    .disabled(working)
                    .accessibilityIdentifier("relay-quota-retry")
                    if working {
                        ProgressView().controlSize(.small)
                    }
                } header: {
                    Text(title)
                } footer: {
                    Text("Hosts in the same Relay account share this allowance. Extra quota applies only to its month. Agent model quotas are separate.")
                }
            }
        }
        .task(id: [server, pairID ?? "", role ?? ""] + hosts.map(\.id)) {
            let id = UUID()
            requestID = id
            working = false
            access = nil
            responses = [:]
            error = nil
            onMeteredChange(false)
            if pairID == nil {
                keyServer = nil
                keyDraft = ""
                do {
                    let key = try await credentials.load(server, nil, nil) ?? ""
                    guard !Task.isCancelled, requestID == id else { return }
                    keyDraft = key
                    keyServer = server
                } catch {
                    guard !Task.isCancelled, requestID == id else { return }
                    self.error = error.localizedDescription
                    keyServer = server
                }
            }
            while !Task.isCancelled {
                if !working {
                    await refresh(retry: false)
                }
                do { try await Task.sleep(for: .seconds(30)) }
                catch { return }
            }
        }
        .onDisappear { requestID = UUID() }
    }

    private var snapshot: ViewerRelayAccessSnapshot {
        .init(server: server, hosts: hosts, responses: responses, primaryQuota: access?.quota ?? access?.failure?.quota)
    }

    @MainActor
    static func persistValidatedAccountKey(
        _ key: String,
        server: String,
        client: RelayAccessClient,
        credentials: RelayCredentials,
        shouldCommit: @MainActor () -> Bool = { true },
        onWillChange: @MainActor () -> Void,
        onDidChange: @MainActor (_ validatedAccountID: String?, _ server: String) async -> Void
    ) async throws -> RelayAccessStatus? {
        let result = try await client.validateKey(server, key)
        guard shouldCommit() else { return nil }
        onWillChange()
        do {
            try await credentials.save(key, server, nil, nil)
        } catch {
            await onDidChange(nil, server)
            throw error
        }
        let validatedAccountID = result.metered ? (result.quota?.accountID ?? result.failure?.quota?.accountID) : nil
        await onDidChange(validatedAccountID, server)
        return result
    }

    private func saveKey() async {
        guard keyServer == server else { return }
        let id = UUID()
        requestID = id
        working = true
        defer {
            if requestID == id {
                working = false
            }
        }
        do {
            let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let result = try await Self.persistValidatedAccountKey(
                key,
                server: server,
                client: client,
                credentials: credentials,
                shouldCommit: { !Task.isCancelled && requestID == id },
                onWillChange: onWillChangeAccountCredential,
                onDidChange: onDidChangeAccountCredential
            ) else {
                return
            }
            guard !Task.isCancelled, requestID == id else { return }
            access = result
            error = nil
            onMeteredChange(result.metered)
        } catch {
            guard !Task.isCancelled, requestID == id else { return }
            self.error = error.localizedDescription
        }
    }

    private func refresh(retry: Bool) async {
        let id = UUID()
        requestID = id
        working = true
        defer {
            if requestID == id {
                working = false
            }
        }
        do {
            let result = try await client.status(server, pairID, role)
            guard !Task.isCancelled, requestID == id else { return }
            access = result
            error = nil
            onMeteredChange(result.metered)
        } catch {
            guard !Task.isCancelled, requestID == id else { return }
            self.error = error.localizedDescription
        }
        let updated = await ViewerRelayAccessSnapshot.fetch(server: server, hosts: hosts, client: client)
        guard !Task.isCancelled, requestID == id else { return }
        responses = updated
        onMeteredChange(access?.metered == true || responses.values.contains { $0.status?.metered == true })
        if retry {
            if
                let result = access, error == nil, result.failure == nil,
                restriction.map({ RelayAccessRecovery.canResume($0, status: result) }) ?? true,
                !result.metered || (result.quota?.enabled == true && (result.quota?.remainingBytes ?? 0) > 0) {
                await reconnect()
            }
            for hostID in snapshot.reconnectableHostIDs(in: nil, candidates: hosts, restriction: hostRestriction) {
                guard !Task.isCancelled, requestID == id else { return }
                await reconnectHost(hostID)
            }
        }
    }
}

@MainActor
struct RelayQuotaRows: View {
    let quota: RelayQuotaStatus

    var body: some View {
        LabeledContent("Shared account", value: quota.accountName)
        LabeledContent("Used this month", value: "\(bytes(quota.usedBytes)) / \(bytes(quota.totalBytes))")
        LabeledContent("Monthly allowance", value: bytes(quota.baseBytes))
        LabeledContent("Extra this month", value: bytes(quota.extraBytes))
        LabeledContent("Resets") {
            Text(quota.resetsAt, format: .dateTime.year().month().day().hour().minute())
        }
        if !quota.enabled {
            Text("This Relay account is disabled. Contact the administrator.")
                .foregroundStyle(.red)
        } else if quota.remainingBytes == 0 {
            Text("Relay traffic quota is exhausted. Add quota or wait for the monthly reset.")
                .foregroundStyle(.orange)
        }
    }

    private func bytes(_ value: Int64) -> String {
        String(format: "%.3f GiB", Double(value) / Double(1 << 30))
    }
}
