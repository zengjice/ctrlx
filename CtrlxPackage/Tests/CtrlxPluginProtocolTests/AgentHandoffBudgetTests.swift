import Foundation
import Testing
@testable import CtrlxPluginProtocol

struct AgentHandoffBudgetTests {
    @Test(arguments: [(16_000, 0, 8_000), (128_000, 90_000, 6_000), (128_000, 128_000, 0), (1_000_000, 0, 64_000)])
    func nativeWindow(window: Int, used: Int, expected: Int) {
        let budget = AgentHandoffBudget(usage: .init(windowTokens: window, usedTokens: used), maximumInputBytes: 256_000)
        #expect(budget.byteLimit == expected)
        #expect(!budget.estimated)
    }

    @Test
    func estimatesAndInputCapsAreExplicitAndBounded() {
        let unknown = AgentHandoffBudget(usage: nil, maximumInputBytes: 256_000)
        #expect(unknown.estimated)
        #expect(unknown.windowTokens == 128_000)
        #expect(unknown.byteLimit == 64_000)
        let occupied = AgentHandoffBudget(usage: .init(windowTokens: 32_000), estimatedUsedBytes: 20_000, maximumInputBytes: 256_000)
        #expect(occupied.byteLimit == 0)
        #expect(occupied.estimated)
        #expect(AgentHandoffBudget(usage: nil, maximumInputBytes: 1_024).byteLimit == 1_024)
        #expect(AgentHandoffBudget(usage: .init(windowTokens: Int.max, usedTokens: Int.max), maximumInputBytes: Int.max).byteLimit == 0)
        #expect(AgentHandoffBudget(usage: .init(windowTokens: 32_000, usedTokens: 100, usedTokensEstimated: true), maximumInputBytes: 64_000).estimated)
    }

    @Test
    func dynamicBudgetKeepsInstructionAndRejectsOversizedPins() throws {
        let budget = AgentHandoffBudget(usage: .init(windowTokens: 16_000, usedTokens: 0), maximumInputBytes: 256_000)
        let item = AgentHandoffItem(id: "large", sequence: 1, kind: .userMessage, role: .user, text: String(repeating: "中文", count: 2_000))
        let built = try AgentHandoffBuilder.build(.init(sourcePluginID: "codex", targetPluginID: "antigravity", sourceWorkingDirectory: "/repo", targetWorkingDirectory: "/repo", items: [item], continuationPrompt: "Continue", byteBudget: budget.byteLimit))
        #expect(built.renderedByteCount <= budget.byteLimit)
        #expect(built.omittedCount == 1)
        #expect(built.renderedPrompt.hasSuffix("User message:\nContinue"))
        #expect(throws: AgentHandoffBudgetError.self) {
            try AgentHandoffBuilder.build(.init(sourcePluginID: "codex", targetPluginID: "antigravity", sourceWorkingDirectory: "/repo", targetWorkingDirectory: "/repo", items: [item], pinnedItemIDs: ["large"], continuationPrompt: "Continue", byteBudget: budget.byteLimit))
        }
    }
}

struct AgentHandoffDeltaTests {
    private func item(_ id: String, sequence: Int, conversation: String = "A", text: String? = nil) -> AgentHandoffItem {
        .init(id: id, sequence: sequence, kind: .assistantMessage, role: .assistant, text: text ?? id, sourcePluginID: "codex", sourceConversationID: conversation)
    }

    @Test
    func onlyUnseenItemsAreSentInOriginalOrder() throws {
        let a = item("a", sequence: 1), b = item("b", sequence: 2, conversation: "B"), c = item("c", sequence: 3, conversation: "B")
        let selected = try AgentHandoffDelta.select(items: [a, b, c], baseline: [a], targetItems: [a], targetPluginID: "codex", targetConversationID: "A", previouslyKnownKeys: [b.deduplicationKey])
        #expect(selected.items == [c])
        let pinned = try AgentHandoffDelta.select(items: [a, b], baseline: [a], targetItems: [a], targetPluginID: "codex", targetConversationID: "A", pinnedItemIDs: ["a"])
        #expect(pinned.items == [a, b])
        let frontier = item("frontier", sequence: 2)
        let compacted = try AgentHandoffDelta.select(items: [a, frontier, b], baseline: [a, frontier], targetItems: [frontier], targetPluginID: "codex", targetConversationID: "A")
        #expect(compacted.items == [b])
    }

    @Test
    func rewritesAndMissingFrontiersFailClosed() {
        let original = item("a", sequence: 1)
        #expect(throws: AgentHandoffExportError.self) {
            try AgentHandoffDelta.select(items: [original], baseline: [original], targetItems: [], targetPluginID: "codex", targetConversationID: "A")
        }
        #expect(throws: AgentHandoffExportError.self) {
            try AgentHandoffDelta.select(items: [original], baseline: [original], targetItems: [item("a", sequence: 1, text: "rewritten")], targetPluginID: "codex", targetConversationID: "A")
        }
    }
}
