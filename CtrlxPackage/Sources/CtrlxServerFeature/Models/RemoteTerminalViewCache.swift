import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import SwiftUI

struct RemoteTerminalLeaseScope: Hashable {
    let connection: ObjectIdentifier
    let paneID: String
}

/// A pane may move between workbenches, whose view caches are independent.
@MainActor
enum RemoteTerminalStreamLeases {
    private static var owners: [RemoteTerminalLeaseScope: UUID] = [:]

    static func claim(_ lease: UUID, for scope: RemoteTerminalLeaseScope) {
        owners[scope] = lease
    }

    static func contains(_ lease: UUID, for scope: RemoteTerminalLeaseScope) -> Bool {
        owners[scope] == lease
    }

    static func release(_ lease: UUID, for scope: RemoteTerminalLeaseScope) {
        if owners[scope] == lease {
            owners.removeValue(forKey: scope)
        }
    }
}

struct RemoteTerminalRetentionKey: Hashable {
    let connection: ObjectIdentifier
    let pairID: String
    let epoch: UUID
    let hostID: UUID
    let paneID: String
    let workspace: WorkspacePaneIdentity

    @MainActor
    static func current(connection: ViewerConnection, paneID: String) -> Self? {
        guard
            connection.isHostConnected,
            connection.relayClient.workspaceInputState.supportsStreamIdentity,
            case let .pane(pair, host, identity) = connection.relayClient.workspaceInputState.binding(paneID: paneID)
        else { return nil }
        return .init(connection: ObjectIdentifier(connection), pairID: pair, epoch: connection.relayClient.hostConnectionEpoch, hostID: host, paneID: paneID, workspace: identity)
    }
}

/// Owns only detached terminals. Mounted views remain owned by SwiftUI.
@MainActor
final class RemoteTerminalViewCache {
    private struct Entry {
        let key: RemoteTerminalRetentionKey
        let value: RemoteTerminalNSView.Coordinator
    }

    @Dependency(\.continuousClock) private var clock
    private let capacity: Int
    private let lifetime: Duration
    private var entries: [Entry] = []
    private var owners: [RemoteTerminalRetentionKey: ObjectIdentifier] = [:]
    private var expiration: Task<Void, Never>?

    init(capacity: Int = 8, lifetime: Duration = .seconds(60)) {
        self.capacity = max(0, capacity)
        self.lifetime = lifetime
    }

    isolated deinit {
        expiration?.cancel()
        for entry in entries {
            entry.value.stop()
        }
    }

    var count: Int {
        entries.count
    }

    var isEmpty: Bool {
        entries.isEmpty
    }

    func take(_ key: RemoteTerminalRetentionKey) -> RemoteTerminalNSView.Coordinator? {
        // A numeric pane ID can be reused after reconnect or workspace recovery.
        for entry in entries where entry.key.pairID == key.pairID && entry.key.paneID == key.paneID && entry.key != key {
            entry.value.stop()
        }
        entries.removeAll { $0.key.pairID == key.pairID && $0.key.paneID == key.paneID && $0.key != key }
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
        let value = entries.remove(at: index).value
        scheduleExpiration()
        return value
    }

    func claim(_ value: RemoteTerminalNSView.Coordinator, for key: RemoteTerminalRetentionKey) {
        owners[key] = ObjectIdentifier(value)
    }

    func release(_ value: RemoteTerminalNSView.Coordinator, for key: RemoteTerminalRetentionKey, reusable: Bool) {
        // A new presentation can mount before its predecessor is dismantled.
        guard owners[key] == ObjectIdentifier(value) else {
            value.stop()
            return
        }
        owners.removeValue(forKey: key)
        guard reusable, capacity > 0 else {
            value.stop()
            return
        }
        entries.append(.init(key: key, value: value))
        while entries.count > capacity {
            entries.removeFirst().value.stop()
        }
        scheduleExpiration()
    }

    func removeAll() {
        expiration?.cancel()
        expiration = nil
        for entry in entries {
            entry.value.stop()
        }
        entries.removeAll()
        owners.removeAll()
    }

    private func scheduleExpiration() {
        expiration?.cancel()
        guard !entries.isEmpty else {
            expiration = nil
            return
        }
        let clock = clock, lifetime = lifetime
        expiration = Task { [weak self] in
            do { try await clock.sleep(for: lifetime) }
            catch { return }
            guard !Task.isCancelled, let self else { return }
            for entry in entries {
                entry.value.stop()
            }
            entries.removeAll()
            expiration = nil
        }
    }
}

extension EnvironmentValues {
    @Entry var remoteTerminalViewCache: RemoteTerminalViewCache? = nil
}
