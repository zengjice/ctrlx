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

    @Test("A status-only change invalidates both saved and legacy frontiers", arguments: [false, true])
    func executionStatusRollback(savedFrontier: Bool) {
        let completed = AgentHandoffItem(
            id: "edit",
            sequence: 1,
            kind: .fileChange,
            role: .assistant,
            text: "File change: file.swift",
            sourcePluginID: "codex",
            sourceConversationID: "A",
            status: "completed"
        )
        let incomplete = AgentHandoffItem(
            id: completed.id,
            sequence: 1,
            kind: .fileChange,
            role: .assistant,
            text: completed.text,
            sourcePluginID: "codex",
            sourceConversationID: "A",
            status: "incomplete"
        )
        let update = item("update", sequence: 2, conversation: "B")
        #expect(throws: AgentHandoffExportError.self) {
            try AgentHandoffDelta.select(
                items: [completed, update], baseline: [completed], targetItems: [incomplete],
                targetPluginID: "codex", targetConversationID: "A", baselineFrontier: savedFrontier ? completed : nil
            )
        }
        let frontier = item("frontier", sequence: 2)
        #expect(throws: AgentHandoffExportError.self) {
            try AgentHandoffDelta.select(
                items: [completed, frontier, update], baseline: [completed, frontier], targetItems: [incomplete, frontier],
                targetPluginID: "codex", targetConversationID: "A", baselineFrontier: savedFrontier ? frontier : nil
            )
        }
    }

    @Test("Unchanged execution states allow display IDs and sequence numbers to change", arguments: ["completed", "incomplete"])
    func unchangedExecutionStatus(status: String) throws {
        let original = AgentHandoffItem(
            id: "edit",
            sequence: 1,
            kind: .fileChange,
            role: .assistant,
            text: "File change: file.swift",
            sourcePluginID: "codex",
            sourceConversationID: "A",
            status: status
        )
        let update = item("update", sequence: 2, conversation: "B")
        let delta = try AgentHandoffDelta.select(
            items: [original, update], baseline: [original], targetItems: [original.withID("edit@A").withSequence(99)],
            targetPluginID: "codex", targetConversationID: "A", baselineFrontier: original
        )
        #expect(delta.items == [update])
    }

    @Test
    func inheritedFrontierRequiresVerifiedAncestry() throws {
        let parent = item("parent", sequence: 1, conversation: "P")
        let update = item("update", sequence: 2, conversation: "B")
        #expect(throws: AgentHandoffExportError.self) {
            try AgentHandoffDelta.select(items: [parent, update], baseline: [parent], targetItems: [parent], targetPluginID: "codex", targetConversationID: "A")
        }
        #expect(throws: AgentHandoffExportError.self) {
            try AgentHandoffDelta.select(
                items: [parent, update], baseline: [parent], targetItems: [parent],
                targetPluginID: "codex", targetConversationID: "A", inheritedConversationIDs: ["P"]
            )
        }
        let selected = try AgentHandoffDelta.select(
            items: [parent, update], baseline: [parent], targetItems: [parent],
            targetPluginID: "codex", targetConversationID: "A", inheritedConversationIDs: ["P"],
            baselineFrontier: parent
        )
        #expect(selected.items == [update])
        #expect(selected.knownKeys.contains(parent.deduplicationKey))
        let own = item("own", sequence: 2)
        for target in [[], [parent], [parent.withText("rewritten")]] {
            #expect(throws: AgentHandoffExportError.self) {
                try AgentHandoffDelta.select(
                    items: [parent, own, update], baseline: [parent, own], targetItems: target,
                    targetPluginID: "codex", targetConversationID: "A", inheritedConversationIDs: ["P"],
                    baselineFrontier: own
                )
            }
        }
        #expect(throws: AgentHandoffExportError.self) {
            try AgentHandoffDelta.select(
                items: [parent, update], baseline: [parent.withID("handoff:parent")], targetItems: [parent],
                targetPluginID: "codex", targetConversationID: "A", inheritedConversationIDs: ["P"],
                baselineFrontier: parent.withID("handoff:parent")
            )
        }
    }

    @Test("Losing a native ancestor must not move the baseline frontier backwards")
    func shrinkingAncestry() throws {
        let a = item("a", sequence: 1, conversation: "A")
        let b = item("b", sequence: 2, conversation: "B")
        let update = item("update", sequence: 3, conversation: "D")
        let unchanged = try AgentHandoffDelta.select(
            items: [a, b, update], baseline: [a, b], targetItems: [a, b],
            targetPluginID: "codex", targetConversationID: "C", inheritedConversationIDs: ["A", "B"],
            baselineFrontier: b
        )
        #expect(unchanged.items == [update])
        #expect(throws: AgentHandoffExportError.self) {
            try AgentHandoffDelta.select(
                items: [a, b, update], baseline: [a, b], targetItems: [a],
                targetPluginID: "codex", targetConversationID: "C", inheritedConversationIDs: ["A"],
                baselineFrontier: b
            )
        }
    }

    @Test("Portable same-plugin history cannot replace the captured native frontier")
    func nativeFrontierPrecedesImportedHistory() throws {
        let own = item("own", sequence: 1)
        let imported = item("imported", sequence: 2, conversation: "P")
        let update = item("update", sequence: 3, conversation: "B")
        let selected = try AgentHandoffDelta.select(
            items: [own, imported, update], baseline: [own, imported], targetItems: [own],
            targetPluginID: "codex", targetConversationID: "A", baselineFrontier: own,
            previouslyKnownKeys: [imported.deduplicationKey]
        )
        #expect(selected.items == [update])
    }

    @Test("A verified handoff input remains the frontier after chain merging replaces it")
    func replacedNativeFrontier() throws {
        let native = item("input", sequence: 1, text: "Full handoff prompt")
        let input = AgentHandoffItem(
            id: native.id,
            sequence: 1,
            kind: .userMessage,
            role: .user,
            text: native.text,
            sourcePluginID: "codex",
            sourceConversationID: "A"
        )
        let parent = item("parent", sequence: 1, conversation: "P")
        let merged = AgentHandoffBuilder.mergeChainResult(currentItems: [input], verifiedParent: .init(
            handoffID: UUID(), parentItems: [parent],
            expectedPromptSHA256: AgentHandoffBuilder.sha256Hex(AgentHandoffBuilder.normalizedPromptForDigest(input.text)),
            priorContinuationPrompt: "Continue"
        ))
        #expect(merged.didMergeParent)
        #expect(!merged.items.contains { $0.deduplicationKey == input.deduplicationKey })
        let exported = AgentHandoffExport(
            pluginID: "codex",
            conversationID: "A",
            items: [input],
            evidence: .init(path: "/fixture", byteCount: 0, modifiedAt: nil, contentSHA256: "fixture")
        )
        #expect(exported.nativeFrontier == input)
        let update = item("update", sequence: 3, conversation: "B")
        let selected = try AgentHandoffDelta.select(
            items: merged.items + [update], baseline: merged.items, targetItems: [input],
            targetPluginID: "codex", targetConversationID: "A", baselineFrontier: exported.nativeFrontier,
            previouslyKnownKeys: Set(merged.items.map(\.deduplicationKey))
        )
        #expect(selected.items == [update])
    }
}
