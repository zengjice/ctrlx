import Foundation

public enum AgentHandoffDelta {
    /// The old native branch must still contain its exported frontier. A rewind
    /// or unprovable compaction requires a fresh handoff instead of guessing.
    public static func select(
        items: [AgentHandoffItem], baseline: [AgentHandoffItem],
        targetItems: [AgentHandoffItem], targetPluginID: String, targetConversationID: String,
        inheritedConversationIDs: Set<String> = [],
        baselineFrontier: AgentHandoffItem? = nil,
        previouslyKnownKeys: Set<String> = [], pinnedItemIDs: Set<String> = []
    ) throws -> (items: [AgentHandoffItem], knownKeys: Set<String>) {
        let nativeBaseline = baseline.filter {
            $0.sourcePluginID == targetPluginID && !$0.id.hasPrefix("handoff:") &&
                ($0.sourceConversationID == targetConversationID ||
                    (baselineFrontier != nil && $0.sourceConversationID.map(inheritedConversationIDs.contains) == true))
        }
        // An ancestor disappearing cannot move the original boundary backwards.
        // Legacy snapshots can prove only a frontier owned by the target itself.
        let frontier = baselineFrontier ?? nativeBaseline.last
        guard
            let frontier,
            frontier.sourcePluginID == targetPluginID, !frontier.id.hasPrefix("handoff:"),
            let owner = frontier.sourceConversationID, owner == targetConversationID || inheritedConversationIDs.contains(owner),
            targetItems.contains(where: { $0.deduplicationKey == frontier.deduplicationKey && $0.text == frontier.text && $0.status == frontier.status }) else {
            throw AgentHandoffExportError("The previous Agent's history was rewound or compacted beyond its verified handoff point. Create a new conversation handoff instead.")
        }
        let targetByKey = Dictionary(targetItems.map { ($0.deduplicationKey, $0) }, uniquingKeysWith: { _, latest in latest })
        for item in items {
            if let existing = targetByKey[item.deduplicationKey], existing.text != item.text || existing.status != item.status {
                throw AgentHandoffExportError("A historical item changed in the previous Agent. Refresh and use a new conversation handoff.")
            }
        }
        let known = previouslyKnownKeys.union(targetByKey.keys).union(nativeBaseline.map(\.deduplicationKey))
        return (items.filter { !known.contains($0.deduplicationKey) || pinnedItemIDs.contains($0.id) }, known)
    }
}
