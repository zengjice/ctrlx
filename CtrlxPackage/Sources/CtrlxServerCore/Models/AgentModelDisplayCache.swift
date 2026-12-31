import CtrlxNetworking
import Foundation

/// Last confirmed data can be displayed immediately, but must be rechecked before switching.
@MainActor
final package class AgentModelDisplayCache {
    package struct Key: Hashable {
        package let hostID: String
        package let pane: WorkspacePaneIdentity
        package let pluginID: String
        package var runtimeID: String? = nil
        package var conversationID: String? = nil

        package init(
            hostID: String,
            pane: WorkspacePaneIdentity,
            pluginID: String,
            runtimeID: String? = nil,
            conversationID: String? = nil
        ) {
            self.hostID = hostID
            self.pane = pane
            self.pluginID = pluginID
            self.runtimeID = runtimeID
            self.conversationID = conversationID
        }

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.hostID == rhs.hostID
                && lhs.pane.serverID == rhs.pane.serverID
                && lhs.pane.paneID == rhs.pane.paneID
                && lhs.pluginID == rhs.pluginID
                && lhs.runtimeID == rhs.runtimeID
                && lhs.conversationID == rhs.conversationID
        }

        package func hash(into hasher: inout Hasher) {
            hasher.combine(hostID)
            hasher.combine(pane.serverID)
            hasher.combine(pane.paneID)
            hasher.combine(pluginID)
            hasher.combine(runtimeID)
            hasher.combine(conversationID)
        }
    }

    private struct LivePaneKey: Hashable {
        package let serverID: String
        package let paneID: UUID
    }

    package struct Entry {
        package let snapshot: AgentModelSnapshot
        package let updatedAt: ContinuousClock.Instant
    }

    private var entries: [Key: Entry] = [:]

    package init() { }

    package func entry(for key: Key) -> Entry? {
        entries[key]
    }

    /// Returns the same-process unbound (`conversationID == nil`) entry for the
    /// exact same pane when a newly started Agent acquires its first verified
    /// conversation ID. Lets the status bar keep displaying model buttons without
    /// flashing "Reading models…" or sleeping another 300ms while re-confirming.
    package func startupTransitionEntry(for key: Key) -> Entry? {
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

    package func store(_ snapshot: AgentModelSnapshot, for key: Key, now: ContinuousClock.Instant = .now) {
        entries = entries.filter { $0.key.hostID != key.hostID || $0.key.pane.paneID != key.pane.paneID }
        entries[key] = Entry(snapshot: snapshot, updatedAt: now)
    }

    /// Briefly visited tabs do no work; recently read tabs keep the normal polling deadline.
    package func refreshDelay(for key: Key, now: ContinuousClock.Instant = .now) -> Duration {
        guard let entry = entries[key] else { return .milliseconds(300) }
        return max(.milliseconds(300), .seconds(3) - (now - entry.updatedAt))
    }

    package func prune(hostID: String, identities: [WorkspacePaneIdentity]) {
        let live = Set(identities.map { LivePaneKey(serverID: $0.serverID, paneID: $0.paneID) })
        entries = entries.filter {
            $0.key.hostID != hostID || live.contains(LivePaneKey(serverID: $0.key.pane.serverID, paneID: $0.key.pane.paneID))
        }
    }
}
