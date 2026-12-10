import Foundation

public enum AgentHandoffDelta {
    /// The old native branch must still contain its exported frontier. A rewind
    /// or unprovable compaction requires a fresh handoff instead of guessing.
    public static func select(
        items: [AgentHandoffItem], baseline: [AgentHandoffItem],
        targetItems: [AgentHandoffItem], targetPluginID: String, targetConversationID: String,
        previouslyKnownKeys: Set<String> = [], pinnedItemIDs: Set<String> = []
    ) throws -> (items: [AgentHandoffItem], knownKeys: Set<String>) {
        let nativeBaseline = baseline.filter {
            $0.sourcePluginID == targetPluginID && $0.sourceConversationID == targetConversationID && !$0.id.hasPrefix("handoff:")
        }
        guard
            let frontier = nativeBaseline.last,
            targetItems.contains(where: { $0.deduplicationKey == frontier.deduplicationKey && $0.text == frontier.text }) else {
            throw AgentHandoffExportError("The previous Agent's history was rewound or compacted beyond its verified handoff point. Create a new conversation handoff instead.")
        }
        let targetByKey = Dictionary(targetItems.map { ($0.deduplicationKey, $0.text) }, uniquingKeysWith: { _, latest in latest })
        for item in items {
            if let existing = targetByKey[item.deduplicationKey], existing != item.text {
                throw AgentHandoffExportError("A historical item changed in the previous Agent. Refresh and use a new conversation handoff.")
            }
        }
        let known = previouslyKnownKeys.union(targetByKey.keys).union(nativeBaseline.map(\.deduplicationKey))
        return (items.filter { !known.contains($0.deduplicationKey) || pinnedItemIDs.contains($0.id) }, known)
    }
}
