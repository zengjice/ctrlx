import CtrlxPluginProtocol
import Foundation
import Testing

struct AgentHandoffBuilderTests {
    private func passesTerminalInputValidation(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t"
        }
    }

    @Test("Short conversation transfers intact in chronological order with terminal-safe text")
    func shortConversationIntact() throws {
        let items = [
            AgentHandoffItem(id: "u1", sequence: 1, kind: .userMessage, role: .user, text: "Implement cross-agent handoff", nativeTurnID: "t1", sourcePluginID: "codex"),
            AgentHandoffItem(id: "f1", sequence: 2, kind: .fileChange, role: .assistant, text: AgentHandoffItem.fileChangeText(paths: ["Sources/Handoff.swift"]), nativeTurnID: "t1", sourcePluginID: "codex", filePaths: ["Sources/Handoff.swift"]),
            AgentHandoffItem(id: "a1", sequence: 3, kind: .assistantMessage, role: .assistant, text: "Added protocol and unit tests.", nativeTurnID: "t1", sourcePluginID: "codex"),
        ]
        let result = try AgentHandoffBuilder.build(.init(
            sourcePluginID: "codex",
            targetPluginID: "claude-code",
            sourceWorkingDirectory: "/repo/ctrlx",
            targetWorkingDirectory: "/repo/ctrlx",
            items: items,
            continuationPrompt: "Review the diff and finish Stage 2."
        ))

        #expect(result.selectedItems.map(\.id) == ["u1", "f1", "a1"])
        #expect(result.omittedItemIDs.isEmpty)
        #expect(result.omittedCount == 0)
        #expect(result.renderedByteCount <= result.effectiveByteBudget)
        #expect(passesTerminalInputValidation(result.renderedPrompt))
        #expect(result.renderedPrompt.contains("Context handoff (codex -> claude-code)."))
        #expect(result.renderedPrompt.hasSuffix("User message:\nReview the diff and finish Stage 2."))
    }

    @Test("Long conversation enforces byte cap, prioritizes anchor turns, and preserves continuation prompt")
    func budgetPrioritizationAndOmission() throws {
        let filler = String(repeating: "x", count: 900)
        var items: [AgentHandoffItem] = [
            AgentHandoffItem(id: "first-user", sequence: 1, kind: .userMessage, role: .user, text: "Original goal: preserve auth boundary"),
        ]
        for index in 2...16 {
            items.append(AgentHandoffItem(
                id: "mid-user-\(index)",
                sequence: items.count + 1,
                kind: .userMessage,
                role: .user,
                text: "Middle turn \(index) \(filler)"
            ))
            items.append(AgentHandoffItem(
                id: "mid-cmd-\(index)",
                sequence: items.count + 1,
                kind: .commandExecution,
                role: .assistant,
                text: "Command: swift test\nExit code: 0\n\(filler)"
            ))
        }
        items.append(AgentHandoffItem(id: "latest-cmd", sequence: items.count + 1, kind: .commandExecution, role: .assistant, text: "Command: swift test\nExit code: 1\nLatest test failure verdict"))
        items.append(AgentHandoffItem(id: "latest-user", sequence: items.count + 1, kind: .userMessage, role: .user, text: "Fix the failing test"))
        items.append(AgentHandoffItem(id: "latest-assistant", sequence: items.count + 1, kind: .assistantMessage, role: .assistant, text: "Located the root cause in parser."))

        let continuation = "Apply the fix and re-run unit tests — do not skip edge cases."
        let handoffID = UUID()
        let result = try AgentHandoffBuilder.build(.init(
            handoffID: handoffID,
            sourcePluginID: "codex",
            targetPluginID: "antigravity",
            sourceWorkingDirectory: "/repo/ctrlx",
            targetWorkingDirectory: "/repo/ctrlx",
            items: items,
            continuationPrompt: continuation,
            byteBudget: 5_000,
            reservedReceiptBytes: 80
        ))

        let selectedIDs = result.selectedItems.map(\.id)
        #expect(selectedIDs.first == "first-user")
        #expect(selectedIDs.contains("latest-user"))
        #expect(selectedIDs.contains("latest-assistant"))
        #expect(selectedIDs.contains("latest-cmd"))
        #expect(result.omittedCount == result.omittedItemIDs.count)
        #expect(result.omittedCount > 0)
        #expect(result.renderedByteCount <= result.effectiveByteBudget)
        #expect(result.renderedByteCount <= 5_000 - 80)
        #expect(result.renderedPrompt.contains("ctrlx context read --handoff \(handoffID.uuidString.lowercased())"))
        #expect(result.renderedPrompt.hasSuffix("User message:\n\(continuation)"))
        #expect(passesTerminalInputValidation(result.renderedPrompt))
    }

    @Test("Continuation prompt and pinned items exceeding budget fail closed instead of truncating")
    func fixedContentOverBudgetThrows() {
        let pinned = AgentHandoffItem(id: "pin-1", sequence: 1, kind: .userMessage, role: .user, text: String(repeating: "中文内容", count: 800))
        #expect(throws: AgentHandoffBudgetError.self) {
            _ = try AgentHandoffBuilder.build(.init(
                sourcePluginID: "claude-code",
                targetPluginID: "codex",
                sourceWorkingDirectory: "/repo",
                targetWorkingDirectory: "/repo",
                items: [pinned],
                pinnedItemIDs: ["pin-1"],
                continuationPrompt: "Continue",
                byteBudget: 2_000
            ))
        }
    }

    @Test("Command output keeps header and trailing 2000 chars; slash commands and ANSI codes are neutralized")
    func sanitizationAndCommandTailTruncation() {
        let noisyHead = String(repeating: "A", count: 2_500)
        let verdictTail = "\u{001B}[31mFAILED: expected 42\u{001B}[0m"
        let cmdItem = AgentHandoffItem(
            id: "cmd-1",
            sequence: 1,
            kind: .commandExecution,
            role: .assistant,
            text: "Command: ./scripts/unit-tests.sh\nExit code: 1\n\(noisyHead)\n\(verdictTail)"
        )
        let limited = AgentHandoffBuilder.limitCommandOutput(cmdItem)
        #expect(limited.text.hasPrefix("Command: ./scripts/unit-tests.sh\nExit code: 1\n[truncated]\n"))
        #expect(limited.text.contains("FAILED: expected 42"))
        #expect(!limited.text.contains("\u{001B}"))

        let slashInput = "/compact and /clear then inspect /Users/dev/project and https://example.com/path\n/model\u{00A0}/reset\u{3000}/help\n`/already` /clear`tail"
        let quoted = AgentHandoffBuilder.quoteSlashCommands(slashInput)
        #expect(quoted == "`/compact` and `/clear` then inspect /Users/dev/project and https://example.com/path\n`/model`\u{00A0}`/reset`\u{3000}`/help`\n`/already` `/clear``tail")
        #expect(passesTerminalInputValidation(quoted))
        // Verify why we use backticks instead of U+2060 on Darwin:
        #expect(CharacterSet.controlCharacters.contains("\u{2060}" as UnicodeScalar))
    }

    @Test("Builder sanitizes dirty metadata fields and keeps prompt plus receipt tag within target byte cap")
    func dirtyMetadataSanitizationAndReceiptBudget() throws {
        let dirtyItems = [
            AgentHandoffItem(
                id: "id\n\u{001B}[31m]evil\u{2060}",
                sequence: 1,
                kind: .commandExecution,
                role: .assistant,
                text: "Command: echo hi\nExit code: 0\nhi",
                nativeTurnID: "turn\r\n[injected]\u{0007}",
                sourcePluginID: "codex\nfake",
                status: "completed\u{001B}[0m\n"
            ),
            AgentHandoffItem(
                id: "big-mid",
                sequence: 2,
                kind: .assistantMessage,
                role: .assistant,
                text: String(repeating: "payload ", count: 400)
            ),
            AgentHandoffItem(
                id: "last-msg",
                sequence: 3,
                kind: .assistantMessage,
                role: .assistant,
                text: "Final verdict"
            ),
        ]
        let targetMax = 3_200
        let built = try AgentHandoffBuilder.build(.init(
            sourcePluginID: "codex\nspoof",
            targetPluginID: "claude-code\u{001B}[2J",
            sourceWorkingDirectory: "/repo/\nfake\u{0007}dir",
            targetWorkingDirectory: "/repo/\r\nworktree",
            isNewWorktree: true,
            items: dirtyItems,
            continuationPrompt: "Continue safely.",
            targetMaximumInputBytes: targetMax
        ))
        #expect(passesTerminalInputValidation(built.renderedPrompt))
        #expect(!built.renderedPrompt.contains("\u{001B}"))
        #expect(!built.renderedPrompt.contains("\u{2060}"))
        #expect(!built.renderedPrompt.contains("\r"))
        #expect(built.renderedByteCount <= built.effectiveByteBudget)
        let withReceipt = built.renderedPrompt + "\n\n[CtrlX message: \(UUID().uuidString.lowercased())]"
        #expect(withReceipt.utf8.count <= targetMax)
    }

    @Test("Multi-hop chain merge disambiguates colliding item IDs across hops")
    func multiHopDuplicateIDDisambiguation() throws {
        let parentItems = [
            AgentHandoffItem(id: "step-0", sequence: 1, kind: .userMessage, role: .user, text: "First prompt", sourcePluginID: "antigravity", sourceConversationID: "aaaaaaaa-1111-4111-8111-111111111111"),
            AgentHandoffItem(id: "step-1", sequence: 2, kind: .assistantMessage, role: .assistant, text: "First reply", sourcePluginID: "antigravity", sourceConversationID: "aaaaaaaa-1111-4111-8111-111111111111"),
        ]
        let hop1 = try AgentHandoffBuilder.build(.init(
            sourcePluginID: "antigravity",
            targetPluginID: "antigravity",
            sourceWorkingDirectory: "/repo",
            targetWorkingDirectory: "/repo",
            items: parentItems,
            continuationPrompt: "Second prompt"
        ))
        let childItems = [
            AgentHandoffItem(id: "step-0", sequence: 1, kind: .userMessage, role: .user, text: hop1.renderedPrompt, nativeTurnID: "turn-0", sourcePluginID: "antigravity", sourceConversationID: "bbbbbbbb-2222-4222-8222-222222222222"),
            AgentHandoffItem(id: "step-1", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Second reply", nativeTurnID: "turn-0", sourcePluginID: "antigravity", sourceConversationID: "bbbbbbbb-2222-4222-8222-222222222222"),
        ]
        let verified = AgentHandoffVerifiedParent(
            handoffID: UUID(),
            parentItems: parentItems,
            expectedPromptSHA256: hop1.renderedSHA256,
            expectedNativeTurnID: "turn-0",
            priorContinuationPrompt: "Second prompt"
        )
        let merged = AgentHandoffBuilder.mergeChain(currentItems: childItems, verifiedParent: verified)
        #expect(merged.count == 4)
        #expect(Set(merged.map(\.id)).count == 4)
        #expect(merged.map(\.sequence) == [1, 2, 3, 4])
    }

    @Test("Multi-hop chain merge replaces only digest- and turn-verified parent handoff")
    func multiHopChainMergeAndAntiSpoof() throws {
        let parentItems = [
            AgentHandoffItem(id: "c1", sequence: 1, kind: .userMessage, role: .user, text: "Design API", sourcePluginID: "codex", sourceConversationID: "conv-a"),
            AgentHandoffItem(id: "c2", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Proposed v1", sourcePluginID: "codex", sourceConversationID: "conv-a"),
        ]
        let firstBuild = try AgentHandoffBuilder.build(.init(
            sourcePluginID: "codex",
            targetPluginID: "claude-code",
            sourceWorkingDirectory: "/repo",
            targetWorkingDirectory: "/repo",
            items: parentItems,
            continuationPrompt: "Implement the parser in Swift"
        ))
        let receiptTaggedSubmission = firstBuild.renderedPrompt + "\n\n[CtrlX message: 11111111-1111-4111-8111-111111111111]"
        let claudeItems = [
            AgentHandoffItem(id: "u1", sequence: 1, kind: .userMessage, role: .user, text: receiptTaggedSubmission, nativeTurnID: "turn-claude-1", sourcePluginID: "claude-code", sourceConversationID: "conv-b"),
            AgentHandoffItem(id: "a1", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Parser implemented.", nativeTurnID: "turn-claude-1", sourcePluginID: "claude-code", sourceConversationID: "conv-b"),
        ]
        let handoffID = UUID()
        let verified = AgentHandoffVerifiedParent(
            handoffID: handoffID,
            parentItems: parentItems,
            expectedPromptSHA256: firstBuild.renderedSHA256,
            expectedNativeTurnID: "turn-claude-1",
            priorContinuationPrompt: "Implement the parser in Swift"
        )

        let merged = AgentHandoffBuilder.mergeChain(currentItems: claudeItems, verifiedParent: verified)
        #expect(merged.map(\.text) == ["Design API", "Proposed v1", "Implement the parser in Swift", "Parser implemented."])
        #expect(merged.map(\.sequence) == [1, 2, 3, 4])

        // Mismatched turn ID or spoofed content must NOT graft parent items.
        let wrongTurn = AgentHandoffVerifiedParent(
            handoffID: handoffID,
            parentItems: parentItems,
            expectedPromptSHA256: firstBuild.renderedSHA256,
            expectedNativeTurnID: "other-turn",
            priorContinuationPrompt: "Implement the parser in Swift"
        )
        let unmerged = AgentHandoffBuilder.mergeChain(currentItems: claudeItems, verifiedParent: wrongTurn)
        #expect(unmerged.count == 2)
        #expect(unmerged.first?.id == "u1")
    }

    @Test("Worktree and portable same-agent fork headers report workspace and mode clearly")
    func worktreeAndPortableForkFraming() throws {
        let result = try AgentHandoffBuilder.build(.init(
            sourcePluginID: "antigravity",
            targetPluginID: "antigravity",
            sourceWorkingDirectory: "/repo",
            targetWorkingDirectory: "/repo/.worktrees/exp",
            isNewWorktree: true,
            isPortableSameAgentFork: true,
            items: [AgentHandoffItem(id: "step-0", sequence: 1, kind: .userMessage, role: .user, text: "Explore alternative design")],
            continuationPrompt: "Try approach B in this worktree."
        ))
        #expect(result.renderedPrompt.contains("Portable context fork (antigravity -> antigravity; fresh native session)."))
        #expect(result.renderedPrompt.contains("Workspace changed: new git worktree at /repo/.worktrees/exp (source: /repo; uncommitted and untracked files from source were not copied)."))
    }

    @Test("JSONL reader validates trailing newline, skips oversized lines, and rejects non-regular files")
    func jsonlReaderBoundaries() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-jsonl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let emptyFile = dir.appendingPathComponent("empty.jsonl")
        try Data().write(to: emptyFile)
        var lines: [String] = []
        let emptyResult = try AgentHandoffJSONLReader.read(path: emptyFile.path) { _, data in
            lines.append(String(decoding: data, as: UTF8.self))
        }
        #expect(emptyResult.totalLines == 0)
        #expect(lines.isEmpty)

        let partialFile = dir.appendingPathComponent("partial.jsonl")
        try Data("{\"ok\":1}\n{\"incomplete\":".utf8).write(to: partialFile)
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AgentHandoffJSONLReader.read(path: partialFile.path) { _, _ in }
        }

        let oversizedFile = dir.appendingPathComponent("oversized.jsonl")
        let hugeLine = "{\"blob\":\"" + String(repeating: "z", count: 512) + "\"}"
        try Data("{\"a\":1}\n\(hugeLine)\n{\"b\":2}\n".utf8).write(to: oversizedFile)
        var kept: [String] = []
        let oversizedResult = try AgentHandoffJSONLReader.read(path: oversizedFile.path, maxLineBytes: 128) { _, data in
            kept.append(String(decoding: data, as: UTF8.self))
        }
        #expect(oversizedResult.totalLines == 3)
        #expect(oversizedResult.omittedOversizedLines == 1)
        #expect(kept == ["{\"a\":1}", "{\"b\":2}"])

        #expect(throws: AgentHandoffExportError.self) {
            _ = try AgentHandoffJSONLReader.read(path: dir.path) { _, _ in }
        }

        // Symlink must be rejected via O_NOFOLLOW (ELOOP).
        let symlinkFile = dir.appendingPathComponent("link.jsonl")
        try FileManager.default.createSymbolicLink(atPath: symlinkFile.path, withDestinationPath: oversizedFile.path)
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AgentHandoffJSONLReader.read(path: symlinkFile.path) { _, _ in }
        }

        // FIFO must fail immediately via O_NONBLOCK instead of blocking.
        let fifoPath = dir.appendingPathComponent("pipe.jsonl").path
        #expect(mkfifo(fifoPath, 0o600) == 0)
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AgentHandoffJSONLReader.read(path: fifoPath) { _, _ in }
        }

        // File exceeding maxFileBytes must be rejected.
        #expect(throws: AgentHandoffExportError.self) {
            _ = try AgentHandoffJSONLReader.read(path: oversizedFile.path, maxFileBytes: 32) { _, _ in }
        }
    }

    @Test("Missing pinned item IDs fail closed instead of silently succeeding")
    func missingPinnedItemIDsFailClosed() {
        let items = [
            AgentHandoffItem(id: "u1", sequence: 1, kind: .userMessage, role: .user, text: "Keep going"),
        ]
        #expect(throws: AgentHandoffBudgetError.missingPinnedItems(["gone-1", "gone-2"])) {
            _ = try AgentHandoffBuilder.build(.init(
                sourcePluginID: "codex",
                targetPluginID: "claude-code",
                sourceWorkingDirectory: "/repo",
                targetWorkingDirectory: "/repo",
                items: items,
                pinnedItemIDs: ["u1", "gone-2", "gone-1"],
                continuationPrompt: "Continue"
            ))
        }
    }

    @Test("Pre-compaction user digests rebuild parent chain after native compaction and reject mismatched digests")
    func preCompactionDigestChainReconstruction() throws {
        let parentItems = [
            AgentHandoffItem(id: "a1", sequence: 1, kind: .userMessage, role: .user, text: "Original A task", sourcePluginID: "codex", sourceConversationID: "conv-a"),
            AgentHandoffItem(id: "a2", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Original A reply", sourcePluginID: "codex", sourceConversationID: "conv-a"),
        ]
        let firstBuild = try AgentHandoffBuilder.build(.init(
            sourcePluginID: "codex",
            targetPluginID: "claude-code",
            sourceWorkingDirectory: "/repo",
            targetWorkingDirectory: "/repo",
            items: parentItems,
            continuationPrompt: "Continue in B"
        ))
        let postCompactBItems = [
            AgentHandoffItem(id: "sum-1", sequence: 1, kind: .summary, role: .assistant, text: "Compacted B summary", sourcePluginID: "claude-code", sourceConversationID: "conv-b"),
            AgentHandoffItem(id: "b2", sequence: 2, kind: .userMessage, role: .user, text: "Post-compact step", sourcePluginID: "claude-code", sourceConversationID: "conv-b"),
        ]
        let verifiedParent = AgentHandoffVerifiedParent(
            handoffID: UUID(),
            parentItems: parentItems,
            expectedPromptSHA256: firstBuild.renderedSHA256,
            expectedNativeTurnID: nil,
            priorContinuationPrompt: "Continue in B"
        )
        let matchingDigest = AgentHandoffUserDigest(
            promptSHA256: firstBuild.renderedSHA256,
            nativeTurnID: "turn-b-1",
            sourcePluginID: "claude-code",
            sourceConversationID: "conv-b"
        )
        let merged = AgentHandoffBuilder.mergeChainResult(
            currentItems: postCompactBItems,
            preCompactionUserDigests: [matchingDigest],
            verifiedParent: verifiedParent
        )
        #expect(merged.didMergeParent == true)
        #expect(merged.items.map(\.text) == [
            "Original A task",
            "Original A reply",
            "Continue in B",
            "Compacted B summary",
            "Post-compact step",
        ])

        // Wrong digest must NOT graft parent items.
        let unverified = AgentHandoffBuilder.mergeChainResult(
            currentItems: postCompactBItems,
            preCompactionUserDigests: [AgentHandoffUserDigest(promptSHA256: "deadbeef")],
            verifiedParent: verifiedParent
        )
        #expect(unverified.didMergeParent == false)
        #expect(unverified.items.map(\.text) == ["Compacted B summary", "Post-compact step"])

        // Defense in depth: if currentItems retains the raw injected prompt under
        // a rewritten turn ID while preCompactionUserDigests verifies the original
        // turn ID, replace the raw prompt in place instead of duplicating both.
        let turnVerifiedParent = AgentHandoffVerifiedParent(
            handoffID: UUID(),
            parentItems: parentItems,
            expectedPromptSHA256: firstBuild.renderedSHA256,
            expectedNativeTurnID: "turn-b-1",
            priorContinuationPrompt: "Continue in B"
        )
        let retainedUnderDifferentTurn = [
            AgentHandoffItem(
                id: "compacted-10-0",
                sequence: 1,
                kind: .userMessage,
                role: .user,
                text: firstBuild.renderedPrompt,
                nativeTurnID: "turn-b-2",
                sourcePluginID: "codex",
                sourceConversationID: "conv-b"
            ),
            AgentHandoffItem(id: "sum-1", sequence: 2, kind: .summary, role: .assistant, text: "Compacted B summary", sourcePluginID: "codex", sourceConversationID: "conv-b"),
        ]
        let deduplicated = AgentHandoffBuilder.mergeChainResult(
            currentItems: retainedUnderDifferentTurn,
            preCompactionUserDigests: [matchingDigest],
            verifiedParent: turnVerifiedParent
        )
        #expect(deduplicated.didMergeParent == true)
        #expect(deduplicated.items.map(\.text) == [
            "Original A task",
            "Original A reply",
            "Continue in B",
            "Compacted B summary",
        ])
        #expect(!deduplicated.items.contains { $0.text.contains("Context handoff (codex -> claude-code).") })

        // Preserved itemID on pre-compaction digest replaces a truncated surviving user message in place.
        let truncatedDigest = AgentHandoffUserDigest(
            promptSHA256: firstBuild.renderedSHA256,
            nativeTurnID: "turn-b-1",
            sourcePluginID: "codex",
            sourceConversationID: "conv-b",
            itemID: "msg_handoff_1"
        )
        let truncatedSurviving = [
            AgentHandoffItem(
                id: "msg_handoff_1",
                sequence: 1,
                kind: .userMessage,
                role: .user,
                text: "Context handoff (codex -> claude-code).\n...truncated...",
                nativeTurnID: "turn-b-1",
                sourcePluginID: "codex",
                sourceConversationID: "conv-b"
            ),
            AgentHandoffItem(id: "sum-1", sequence: 2, kind: .summary, role: .assistant, text: "Compacted B summary", sourcePluginID: "codex", sourceConversationID: "conv-b"),
        ]
        let replacedTruncated = AgentHandoffBuilder.mergeChainResult(
            currentItems: truncatedSurviving,
            preCompactionUserDigests: [truncatedDigest],
            verifiedParent: turnVerifiedParent
        )
        #expect(replacedTruncated.didMergeParent == true)
        #expect(replacedTruncated.items.map(\.text) == [
            "Original A task",
            "Original A reply",
            "Continue in B",
            "Compacted B summary",
        ])
        #expect(!replacedTruncated.items.contains { $0.text.contains("...truncated...") })
    }
}
