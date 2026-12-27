import CtrlxNetworking
import Foundation

/// Last confirmed data can be displayed immediately, but must be rechecked before switching.
@MainActor
final class AgentModelDisplayCache {
    struct Key: Hashable {
        let hostID: String
        let pane: WorkspacePaneIdentity
        let pluginID: String
        var runtimeID: String? = nil
        var conversationID: String? = nil

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.hostID == rhs.hostID
                && lhs.pane.serverID == rhs.pane.serverID
                && lhs.pane.paneID == rhs.pane.paneID
                && lhs.pluginID == rhs.pluginID
                && lhs.runtimeID == rhs.runtimeID
                && lhs.conversationID == rhs.conversationID
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(hostID)
            hasher.combine(pane.serverID)
            hasher.combine(pane.paneID)
            hasher.combine(pluginID)
            hasher.combine(runtimeID)
            hasher.combine(conversationID)
        }
    }

    private struct LivePaneKey: Hashable {
        let serverID: String
        let paneID: UUID
    }

    struct Entry {
        let snapshot: AgentModelSnapshot
        let updatedAt: ContinuousClock.Instant
    }

    private var entries: [Key: Entry] = [:]

    func entry(for key: Key) -> Entry? {
        entries[key]
    }

    /// Returns the same-process unbound (`conversationID == nil`) entry for the
    /// exact same pane when a newly started Agent acquires its first verified
    /// conversation ID. Lets the status bar keep displaying model buttons without
    /// flashing "Reading models…" or sleeping another 300ms while re-confirming.
    func startupTransitionEntry(for key: Key) -> Entry? {
        guard let conversationID = key.conversationID, !conversationID.isEmpty,
              let runtimeID = key.runtimeID else {
            return nil
        }
        let unboundKey = Key(
            hostID: key.hostID,
            pane: key.pane,
            pluginID: key.pluginID,
            runtimeID: runtimeID,
            conversationID: nil
        )
        return entries[unboundKey]
    }

    func store(_ snapshot: AgentModelSnapshot, for key: Key, now: ContinuousClock.Instant = .now) {
        entries = entries.filter { $0.key.hostID != key.hostID || $0.key.pane.paneID != key.pane.paneID }
        entries[key] = Entry(snapshot: snapshot, updatedAt: now)
    }

    /// Briefly visited tabs do no work; recently read tabs keep the normal polling deadline.
    func refreshDelay(for key: Key, now: ContinuousClock.Instant = .now) -> Duration {
        guard let entry = entries[key] else { return .milliseconds(300) }
        return max(.milliseconds(300), .seconds(3) - (now - entry.updatedAt))
    }

    func prune(hostID: String, identities: [WorkspacePaneIdentity]) {
        let live = Set(identities.map { LivePaneKey(serverID: $0.serverID, paneID: $0.paneID) })
        entries = entries.filter {
            $0.key.hostID != hostID || live.contains(LivePaneKey(serverID: $0.key.pane.serverID, paneID: $0.key.pane.paneID))
        }
    }
}
