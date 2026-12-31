import CtrlxNetworking
import Foundation

/// A settings-page snapshot. Credentials stay scoped to each pairing even when
/// several successful queries describe the same account's allowance.
package struct ViewerRelayAccessSnapshot: Sendable {
    package struct Response: Sendable {
        package let status: RelayAccessStatus?
        package let error: String?

        package init(status: RelayAccessStatus?, error: String?) {
            self.status = status
            self.error = error
        }

        package var quota: RelayQuotaStatus? {
            status?.quota ?? status?.failure?.quota
        }

        package func canReconnect(restriction: RelayAccessFailure?) -> Bool {
            guard let status, error == nil, status.failure == nil else { return false }
            if let restriction {
                return RelayAccessRecovery.canResume(restriction, status: status)
            }
            return !status.metered || (status.quota?.enabled == true && (status.quota?.remainingBytes ?? 0) > 0)
        }
    }

    package struct Account: Identifiable {
        package struct ID: Hashable {
            package let server: String
            package let accountID: String

            package init(server: String, accountID: String) {
                self.server = server
                self.accountID = accountID
            }
        }

        package let id: ID
        package var quota: RelayQuotaStatus
        package var hosts: [PairedHost]
    }

    package let server: String
    package let hosts: [PairedHost]
    package let responses: [String: Response]
    package var primaryQuota: RelayQuotaStatus? = nil

    package init(server: String, hosts: [PairedHost], responses: [String: Response], primaryQuota: RelayQuotaStatus? = nil) {
        self.server = server
        self.hosts = hosts
        self.responses = responses
        self.primaryQuota = primaryQuota
    }

    package var accounts: [Account] {
        var result = primaryQuota.map { [Account(id: .init(server: server, accountID: $0.accountID), quota: $0, hosts: [])] } ?? []
        for host in hosts {
            guard let quota = responses[host.id]?.quota else { continue }
            let id = Account.ID(server: server, accountID: quota.accountID)
            if let index = result.firstIndex(where: { $0.id == id }) {
                result[index].hosts.append(host)
                let previous = result[index].quota
                if quota.period > previous.period || (quota.period == previous.period && quota.revision > previous.revision) {
                    result[index].quota = quota
                }
            } else {
                result.append(Account(id: id, quota: quota, hosts: [host]))
            }
        }
        return result
    }

    package var unresolvedHosts: [PairedHost] {
        hosts.filter { responses[$0.id]?.status?.metered != false && responses[$0.id]?.quota == nil }
    }

    package func reconnectableHostIDs(in account: Account.ID?, candidates: [PairedHost], restriction: (String) -> RelayAccessFailure?) -> [String] {
        candidates.compactMap { host in
            guard let response = responses[host.id], response.canReconnect(restriction: restriction(host.id)) else { return nil }
            if let account {
                guard server == account.server, response.quota?.accountID == account.accountID else { return nil }
            }
            return host.id
        }
    }

    package static func fetch(server: String, hosts: [PairedHost], client: RelayAccessClient) async -> [String: Response] {
        await withTaskGroup(of: (String, Response).self) { group in
            for host in hosts {
                group.addTask {
                    do {
                        let status = try await client.status(server, host.id, "viewer")
                        return (host.id, Response(status: status, error: nil))
                    } catch {
                        return (host.id, Response(status: nil, error: error.localizedDescription))
                    }
                }
            }
            var responses: [String: Response] = [:]
            for await (id, response) in group {
                responses[id] = response
            }
            return responses
        }
    }
}
