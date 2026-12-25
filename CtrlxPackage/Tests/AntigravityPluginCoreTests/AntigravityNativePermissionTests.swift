import CSQLite
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityNativePermissionTests {
    @Test(arguments: [
        "full", "padded", "wordWrapped", "softWrapped", "spaceWrapped",
        "threeSpace", "threeSpaceWordWrapped", "threeSpaceSoftWrapped",
        "wrappedReason", "wrappedReasonPadded", "wordWrappedReason", "eightSpaceWrappedReason",
        "fullCommandSection", "fullCommandSectionWrapped",
        "oneSpace", "fourSpace", "fullCommandMissingPreview", "fullCommandMismatch", "fullCommandTruncated",
        "truncatedReason", "emptyReason", "otherCommand", "otherReason", "truncated", "quotedSpace", "multiline",
    ], [false, true])
    func nativeEvidenceMustMatchTheVisibleCommand(scenario: String, reviewed: Bool) {
        let command = "printf '%s' 'alpha  beta'; touch fixture.txt"
        let reason = scenario == "emptyReason" ? "" : reviewed ? AntigravityNativePermissionFixtures.reviewedReason : AntigravityNativePermissionFixtures.inconclusiveReason
        let body: [String] = switch scenario {
        case "wordWrapped": ["  printf '%s' 'alpha  beta';", "  touch fixture.txt"]
        case "softWrapped": ["  printf '%s' 'alpha  beta'; touch fix", "ture.txt"]
        case "spaceWrapped": ["  printf '%s' 'alpha  beta';", " touch fixture.txt"]
        case "threeSpace": ["   " + command]
        case "threeSpaceWordWrapped": ["   printf '%s' 'alpha  beta';", "   touch fixture.txt"]
        case "threeSpaceSoftWrapped": ["   printf '%s' 'alpha  beta'; touch fix", "ture.txt"]
        case "fullCommandSection": ["   touch fixture.txt", "", "Full command:", "   " + command]
        case "fullCommandSectionWrapped": ["   touch fixture.txt", "", "Full command:", "   printf '%s' 'alpha  beta'; touch fix", "ture.txt"]
        case "oneSpace": [" " + command]
        case "fourSpace": ["    " + command]
        case "fullCommandMissingPreview": ["Full command:", "   " + command]
        case "fullCommandMismatch": ["   touch fixture.txt", "", "Full command:", "   printf another-command"]
        case "fullCommandTruncated": ["   touch fixture.txt", "", "Full command:", "   printf '%s' 'alpha…"]
        case "otherCommand": ["  printf another-command"]
        case "truncated": ["  printf '%s' 'alpha…"]
        case "quotedSpace": ["  printf '%s' 'alpha beta'; touch fixture.txt"]
        default: ["  " + command]
        }
        let reasonLines: [String]
        switch scenario {
        case "wrappedReason",
             "wrappedReasonPadded":
            let middle = reason.index(reason.startIndex, offsetBy: reason.count / 2)
            reasonLines = ["Reason: " + reason[..<middle], String(reason[middle...])]
        case "wordWrappedReason":
            let parts = reason.split(separator: " ", maxSplits: 1).map(String.init)
            reasonLines = ["Reason: " + parts[0], parts[1]]
        case "eightSpaceWrappedReason":
            let parts = reason.split(separator: " ", maxSplits: 1).map(String.init)
            reasonLines = ["Reason: " + parts[0], "        " + parts[1]]
        case "truncatedReason": reasonLines = ["Reason: " + reason.prefix(12) + "…"]
        case "otherReason": reasonLines = ["Reason: explicit Ask rule"]
        default: reasonLines = ["Reason: " + reason]
        }
        let lines = (reasonLines + ["Requesting permission for:"] + body + ["", "Run this command?"]).map {
            ["padded", "wrappedReasonPadded"].contains(scenario) ? $0.padding(toLength: 120, withPad: " ", startingAt: 0) : $0
        }
        let expectedMatch = [
            "full", "padded", "wordWrapped", "softWrapped", "spaceWrapped",
            "threeSpace", "threeSpaceWordWrapped", "threeSpaceSoftWrapped",
            "wrappedReason", "wrappedReasonPadded", "wordWrappedReason", "eightSpaceWrappedReason",
            "fullCommandSection", "fullCommandSectionWrapped",
        ].contains(scenario)
        #expect(AntigravityNativePermission.matchesCommand(scenario == "multiline" ? command + "\nprintf second" : command, reason: reason, lines: lines) == expectedMatch)
    }

    private func context(root: URL = URL(fileURLWithPath: "/private/fixture"), callID: String = AntigravityNativePermissionFixtures.callID, step: Int = 2, tool: String = "run_command") throws -> AntigravityNativePermissionContext {
        try #require(AntigravityNativePermissionContext(payload: [
            "conversationId": AntigravityNativePermissionFixtures.conversationID,
            "artifactDirectoryPath": root.appendingPathComponent("brain/\(AntigravityNativePermissionFixtures.conversationID)").path,
            "stepIdx": step,
        ], callID: callID, tool: tool))
    }

    @Test(arguments: ["inconclusive", "reviewed", "wrappedReview", "explicitAsk", "forceAsk", "hookAsk"], [false, true])
    func nativeCauseDistinguishesDefaultReviewFromPolicy(scenario: String, liveField56: Bool) throws {
        let encoded: String = switch scenario {
        case "inconclusive": AntigravityNativePermissionFixtures.inconclusive
        case "explicitAsk": AntigravityNativePermissionFixtures.explicitAsk
        case "forceAsk": AntigravityNativePermissionFixtures.forceAsk
        case "reviewed",
             "wrappedReview": AntigravityNativePermissionFixtures.reviewed
        default: AntigravityNativePermissionFixtures.hookAsk
        }
        let data = try #require(
            liveField56
                ? AntigravityNativePermissionFixtures.liveRequestedInteraction(from: encoded)
                : Data(base64Encoded: encoded)
        )
        let lines = scenario == "wrappedReview" ? AntigravityNativePermissionFixtures.wrappedReviewedLines : scenario == "reviewed" ? AntigravityNativePermissionFixtures.reviewedLines : AntigravityNativePermissionFixtures.lines
        #expect(try AntigravityNativePermission.isAutoReview(data, context: context(), lines: lines) == ["inconclusive", "reviewed", "wrappedReview"].contains(scenario))
    }

    @Test("Live agy 1.6.4 requested_interaction (field 56) supports auto-review, stays fail-closed on ambiguous/multi-interaction records, and settles accurately")
    func liveRequestedInteractionField56AndSettledTransitions() throws {
        let ctx = try context()
        let livePending = try #require(AntigravityNativePermissionFixtures.liveRequestedInteraction(from: AntigravityNativePermissionFixtures.reviewed))
        let legacyAnswered = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.answered))
        let answeredEntry = try #require(AntigravityNativeFields(legacyAnswered)?.single(147))
        let completedField147 = AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 147, payload: answeredEntry)
        let pendingField56Payload = try #require(AntigravityNativeFields(livePending)?.single(56))
        let pendingField56 = AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 56, payload: pendingField56Payload)

        // Live agy 1.6.4 pending step: field 56 present, field 147 absent, agy 1.6 3-space/8-space wrapped formatting.
        #expect(AntigravityNativePermission.isAutoReview(livePending, context: ctx, lines: AntigravityNativePermissionFixtures.agy16WrappedReviewedLines))
        #expect(AntigravityNativePermission.isAutoReview(livePending, context: ctx, lines: AntigravityNativePermissionFixtures.agy16FullCommandLines))
        #expect(!AntigravityNativePermission.isSettled(livePending, context: ctx))
        #expect(AntigravityNativePermission.stepState(livePending, context: ctx, lines: AntigravityNativePermissionFixtures.agy16WrappedReviewedLines) == .pending(generation: 0, visiblePrompt: .matched))
        #expect(AntigravityNativePermission.stepState(livePending, context: ctx, lines: AntigravityNativePermissionFixtures.lines) == .pending(generation: 0, visiblePrompt: .mismatched))

        // Interrupted while pending (status = 6 with field 56 still present) must be settled and never auto-approved.
        var cancelledWithField56 = livePending
        let statusRange = try #require(cancelledWithField56.range(of: Data([32, 9])))
        cancelledWithField56.replaceSubrange(statusRange, with: [32, 6])
        #expect(!AntigravityNativePermission.isAutoReview(cancelledWithField56, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines))
        #expect(AntigravityNativePermission.isSettled(cancelledWithField56, context: ctx))
        #expect(AntigravityNativePermission.stepState(cancelledWithField56, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines) == .settled)

        // Follow-up interaction while status = 9: prior answered field 147 + active field 56 must stay NOT settled, fail-closed manual, and advance generation.
        let followUpPending = livePending + completedField147
        #expect(!AntigravityNativePermission.isSettled(followUpPending, context: ctx))
        #expect(!AntigravityNativePermission.isAutoReview(followUpPending, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines))
        #expect(AntigravityNativePermission.stepState(followUpPending, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines) == .pending(generation: 1, visiblePrompt: .matched))

        // Follow-up interaction carrying a different command or reason must report .mismatched against Prompt #1's text (including rewrapped Prompt #1).
        let distinctFollowUp = try #require(AntigravityNativePermissionFixtures.liveRequestedCommandInteraction(
            from: AntigravityNativePermissionFixtures.reviewed,
            command: "git -C /private/fixture/SwiftTerm push fork main --delete-branch",
            reason: "Late-rendered second confirmation"
        )) + completedField147
        #expect(AntigravityNativePermission.stepState(distinctFollowUp, context: ctx, lines: AntigravityNativePermissionFixtures.agy16WrappedReviewedLines) == .pending(generation: 1, visiblePrompt: .mismatched))
        let rewrappedOldLines = [
            "Reason: Pushing to the `main` branch on remote `fork` updates the remote default branch and publishes GitHub Pages.",
            "Requesting permission for:",
            "   git -C /private/fixture/",
            "   SwiftTerm push fork main",
            "Run this command?",
            "> 1. Yes, run command",
            "4. No, cancel",
        ]
        #expect(AntigravityNativePermission.stepState(distinctFollowUp, context: ctx, lines: rewrappedOldLines) == .pending(generation: 1, visiblePrompt: .mismatched))

        // Truncated terminal preview and multiline commands report .unverifiable when the other field matches,
        // while any verifiable field conflict (truncated reason + wrong full command, or truncated/multiline command + wrong full reason) still returns .mismatched.
        let truncatedCommandLines = [
            "Reason: " + AntigravityNativePermissionFixtures.reviewedReason,
            "Requesting permission for:",
            "   git -C /private/fixture/Swift…",
            "Run this command?",
            "> 1. Yes, run command",
            "4. No, cancel",
        ]
        #expect(AntigravityNativePermission.stepState(livePending, context: ctx, lines: truncatedCommandLines) == .pending(generation: 0, visiblePrompt: .unverifiable))
        #expect(AntigravityNativePermission.stepState(distinctFollowUp, context: ctx, lines: truncatedCommandLines) == .pending(generation: 1, visiblePrompt: .mismatched))

        let truncatedReasonWrongCommandLines = [
            "Reason: Late-rendered second…",
            "Requesting permission for:",
            "   " + AntigravityNativePermissionFixtures.reviewedCommand,
            "Run this command?",
            "> 1. Yes, run command",
            "4. No, cancel",
        ]
        #expect(AntigravityNativePermission.stepState(distinctFollowUp, context: ctx, lines: truncatedReasonWrongCommandLines) == .pending(generation: 1, visiblePrompt: .mismatched))

        let truncatedReasonMatchingCommandLines = [
            "Reason: Pushing to the `main`…",
            "Requesting permission for:",
            "   " + AntigravityNativePermissionFixtures.reviewedCommand,
            "Run this command?",
            "> 1. Yes, run command",
            "4. No, cancel",
        ]
        #expect(AntigravityNativePermission.stepState(livePending, context: ctx, lines: truncatedReasonMatchingCommandLines) == .pending(generation: 0, visiblePrompt: .unverifiable))

        let multilineMatchingReason = try #require(AntigravityNativePermissionFixtures.liveRequestedCommandInteraction(
            from: AntigravityNativePermissionFixtures.reviewed,
            command: "printf first\nprintf second",
            reason: AntigravityNativePermissionFixtures.reviewedReason
        ))
        #expect(AntigravityNativePermission.stepState(multilineMatchingReason, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines) == .pending(generation: 0, visiblePrompt: .unverifiable))

        let multilineConflictingReason = try #require(AntigravityNativePermissionFixtures.liveRequestedCommandInteraction(
            from: AntigravityNativePermissionFixtures.reviewed,
            command: "printf first\nprintf second",
            reason: "Different multiline reason"
        ))
        #expect(AntigravityNativePermission.stepState(multilineConflictingReason, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines) == .pending(generation: 0, visiblePrompt: .mismatched))

        // Reasonless native prompt (explicitAsk has no field 4) must report .mismatched against a stale Reason frame
        // and .matched against a reasonless frame for the same command.
        let reasonlessPending = try #require(AntigravityNativePermissionFixtures.liveRequestedInteraction(from: AntigravityNativePermissionFixtures.explicitAsk))
        #expect(AntigravityNativePermission.stepState(reasonlessPending, context: ctx, lines: AntigravityNativePermissionFixtures.lines) == .pending(generation: 0, visiblePrompt: .mismatched))
        let reasonlessLines = Array(AntigravityNativePermissionFixtures.lines.dropFirst())
        #expect(AntigravityNativePermission.stepState(reasonlessPending, context: ctx, lines: reasonlessLines) == .pending(generation: 0, visiblePrompt: .matched))

        // Third interaction (two answered 147 entries + active field 56) advances generation again.
        let thirdPending = followUpPending + completedField147
        #expect(!AntigravityNativePermission.isSettled(thirdPending, context: ctx))
        #expect(AntigravityNativePermission.stepState(thirdPending, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines) == .pending(generation: 2, visiblePrompt: .matched))

        // Ambiguous record with both field 56 and unanswered field 147 must stay manual, NOT settled, and report .unverifiable.
        let legacyPending = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.reviewed))
        let unansweredEntry = try #require(AntigravityNativeFields(legacyPending)?.single(147))
        let ambiguousBoth = livePending + AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 147, payload: unansweredEntry)
        #expect(!AntigravityNativePermission.isSettled(ambiguousBoth, context: ctx))
        #expect(!AntigravityNativePermission.isAutoReview(ambiguousBoth, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines))
        #expect(AntigravityNativePermission.stepState(legacyPending, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines) == .pending(generation: 0, visiblePrompt: .matched))
        #expect(AntigravityNativePermission.stepState(ambiguousBoth, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines) == .pending(generation: 0, visiblePrompt: .unverifiable))

        // Repeated field 56 must stay manual and NOT settled.
        let repeatedField56 = livePending + pendingField56
        #expect(!AntigravityNativePermission.isSettled(repeatedField56, context: ctx))
        #expect(!AntigravityNativePermission.isAutoReview(repeatedField56, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines))
        #expect(AntigravityNativePermission.stepState(repeatedField56, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines) == .pending(generation: 0, visiblePrompt: .unverifiable))

        // Non-permission interaction (ask_question = field 22) inside field 56 must never pass isAutoReview.
        let askQuestionPayload = AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 22, payload: Data([10, 1, 63]))
        let askQuestionField56 = AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 56, payload: askQuestionPayload)
        var askStep = livePending
        let field56Range = try #require(askStep.range(of: pendingField56))
        askStep.replaceSubrange(field56Range, with: askQuestionField56)
        #expect(!AntigravityNativePermission.isAutoReview(askStep, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines))
        #expect(!AntigravityNativePermission.isSettled(askStep, context: ctx))
        #expect(AntigravityNativePermission.stepState(askStep, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines) == .pending(generation: 0, visiblePrompt: .unverifiable))

        // Repeated completed_interactions (two answered field 147 entries, no field 56) is settled and not auto-approvable.
        let repeatedAnswered = legacyAnswered + completedField147
        #expect(AntigravityNativePermission.isSettled(repeatedAnswered, context: ctx))
        #expect(!AntigravityNativePermission.isAutoReview(repeatedAnswered, context: ctx, lines: AntigravityNativePermissionFixtures.lines))
        #expect(AntigravityNativePermission.stepState(legacyAnswered, context: ctx, lines: AntigravityNativePermissionFixtures.lines) == .settled)
        #expect(AntigravityNativePermission.stepState(repeatedAnswered, context: ctx, lines: AntigravityNativePermissionFixtures.lines) == .settled)

        // Mixed field 147 (one answered + one unanswered, no field 56) stays NOT settled, fail-closed manual, and reports generation 1.
        let mixed147 = legacyAnswered + AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 147, payload: unansweredEntry)
        #expect(!AntigravityNativePermission.isSettled(mixed147, context: ctx))
        #expect(!AntigravityNativePermission.isAutoReview(mixed147, context: ctx, lines: AntigravityNativePermissionFixtures.lines))
        #expect(AntigravityNativePermission.stepState(mixed147, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines) == .pending(generation: 1, visiblePrompt: .matched))
    }

    @Test("Conflicting oneof or unexpected extra fields inside RequestedInteraction stay manual on both field 56 and legacy field 147", arguments: ["elicitation20", "askQuestion22", "duplicate21", "extraVarint", "extraFixed32", "extraFixed64"], [false, true])
    func conflictingRequestedInteractionFieldsStayManual(conflict: String, liveField56: Bool) throws {
        let ctx = try context()
        let legacyPending = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.reviewed))
        let legacyEntry = try #require(AntigravityNativeFields(legacyPending)?.single(147))
        let requestPayload = try #require(AntigravityNativeFields(legacyEntry)?.single(1))
        let permission21 = try #require(AntigravityNativeFields(requestPayload)?.single(21))

        let extra: Data = switch conflict {
        case "elicitation20":
            AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 20, payload: Data([10, 1, 65]))
        case "askQuestion22":
            AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 22, payload: Data([10, 1, 63]))
        case "duplicate21":
            AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 21, payload: permission21)
        case "extraVarint":
            Data([0x08, 0x01]) // field 1, wire type 0 (varint)
        case "extraFixed32":
            Data([0x0D, 0x01, 0x00, 0x00, 0x00]) // field 1, wire type 5 (fixed32)
        default:
            Data([0x09, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]) // field 1, wire type 1 (fixed64)
        }
        let conflictingInteraction = requestPayload + extra

        let stepData: Data
        if liveField56 {
            let livePending = try #require(AntigravityNativePermissionFixtures.liveRequestedInteraction(from: AntigravityNativePermissionFixtures.reviewed))
            let originalField56 = AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 56, payload: requestPayload)
            let range = try #require(livePending.range(of: originalField56))
            var mutated = livePending
            mutated.replaceSubrange(range, with: AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 56, payload: conflictingInteraction))
            stepData = mutated
        } else {
            let originalField147 = AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 147, payload: legacyEntry)
            let range = try #require(legacyPending.range(of: originalField147))
            let mutatedCompleted = AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 1, payload: conflictingInteraction)
            var mutated = legacyPending
            mutated.replaceSubrange(range, with: AntigravityNativePermissionFixtures.encodeLengthDelimited(field: 147, payload: mutatedCompleted))
            stepData = mutated
        }

        #expect(!AntigravityNativePermission.isAutoReview(stepData, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines))
        #expect(!AntigravityNativePermission.isSettled(stepData, context: ctx))
        #expect(AntigravityNativePermission.stepState(stepData, context: ctx, lines: AntigravityNativePermissionFixtures.reviewedLines) == .pending(generation: 0, visiblePrompt: .unverifiable))
    }

    @Test(arguments: [UInt8(6), 9], [false, true])
    func nativeRecordMustBelongToTheExactToolAndConversation(status: UInt8, reviewed: Bool) throws {
        var data = try #require(Data(base64Encoded: reviewed ? AntigravityNativePermissionFixtures.reviewed : AntigravityNativePermissionFixtures.inconclusive))
        let lines = reviewed ? AntigravityNativePermissionFixtures.reviewedLines : AntigravityNativePermissionFixtures.lines
        let range = try #require(data.range(of: Data([32, 9])))
        data.replaceSubrange(range, with: [32, status])
        #expect(try !AntigravityNativePermission.isAutoReview(data, context: context(callID: "replacement"), lines: lines))
        #expect(try !AntigravityNativePermission.isAutoReview(data, context: context(step: 3), lines: lines))
        #expect(try !AntigravityNativePermission.isAutoReview(data, context: context(tool: "write_file"), lines: lines))
        #expect(try !AntigravityNativePermission.isSettled(data, context: context(callID: "replacement")))
        #expect(try !AntigravityNativePermission.isSettled(data, context: context(step: 3)))
        #expect(try !AntigravityNativePermission.isSettled(data, context: context(tool: "write_file")))
        let other = try #require(AntigravityNativePermissionContext(payload: [
            "conversationId": "00000000-0000-0000-0000-000000000002",
            "artifactDirectoryPath": "/private/fixture/brain/00000000-0000-0000-0000-000000000002", "stepIdx": 2,
        ], callID: AntigravityNativePermissionFixtures.callID))
        #expect(!AntigravityNativePermission.isAutoReview(data, context: other, lines: lines))
        #expect(!AntigravityNativePermission.isSettled(data, context: other))
    }

    @Test(arguments: [false, true])
    func malformedAndIncompleteNativeEvidenceStaysManual(reviewed: Bool) throws {
        let data = try #require(Data(base64Encoded: reviewed ? AntigravityNativePermissionFixtures.reviewed : AntigravityNativePermissionFixtures.inconclusive))
        let lines = reviewed ? AntigravityNativePermissionFixtures.reviewedLines : AntigravityNativePermissionFixtures.lines
        for count in [0, 1, 10, data.count - 1] {
            #expect(try !AntigravityNativePermission.isAutoReview(data.prefix(count), context: context(), lines: lines))
        }
        for malformed in [Data([0]), Data(repeating: 255, count: 20), data + Data([0xFF]), data + Data([8, 132, 1])] {
            #expect(try !AntigravityNativePermission.isAutoReview(malformed, context: context(), lines: lines))
        }
        // Even the same reason text cannot turn a native Ask/force-ask cause into YOLO.
        for cause in [UInt8(1), 2, 6, 99] {
            let needle = Data([50, 2, 8, 5])
            let range = try #require(data.range(of: needle))
            var changed = data
            changed.replaceSubrange(range, with: [50, 2, 8, cause])
            #expect(try !AntigravityNativePermission.isAutoReview(changed, context: context(), lines: lines))
        }
    }

    @Test(arguments: [false, true])
    func nativeReviewReasonMustAgreeWithItsDecisionHistory(changePrompt: Bool) throws {
        var data = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.reviewed))
        let reason = Data(AntigravityNativePermissionFixtures.reviewedReason.utf8)
        let range = try #require(data.range(of: reason, options: changePrompt ? .backwards : []))
        data.replaceSubrange(range, with: Data(repeating: 63, count: reason.count))
        #expect(try !AntigravityNativePermission.isAutoReview(data, context: context(), lines: AntigravityNativePermissionFixtures.reviewedLines))
    }

    @Test(arguments: ["pending", "wal", "pendingField56", "walField56", "running", "completed", "cancelled", "terminalSeven", "answered", "otherStep", "otherTool", "unknownFormat", "otherPending", "mismatchedStatus", "missing"], [false, true])
    func readOnlyNativeLookupRequiresThePendingStep(scenario: String, reviewed: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-permission-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try context(root: root)
        if scenario != "missing" {
            try FileManager.default.createDirectory(at: context.database.deletingLastPathComponent(), withIntermediateDirectories: true)
            var connection: OpaquePointer?
            #expect(sqlite3_open(context.database.path, &connection) == SQLITE_OK)
            let database = try #require(connection)
            defer { sqlite3_close(database) }
            #expect(sqlite3_exec(database, "CREATE TABLE steps(idx INTEGER,step_type INTEGER,status INTEGER,step_format INTEGER,step_payload BLOB)", nil, nil, nil) == SQLITE_OK)
            if scenario == "wal" || scenario == "walField56" {
                #expect(sqlite3_exec(database, "PRAGMA journal_mode=WAL", nil, nil, nil) == SQLITE_OK)
            }
            var statement: OpaquePointer?
            #expect(sqlite3_prepare_v2(database, "INSERT INTO steps VALUES(?,?,?,?,?)", -1, &statement, nil) == SQLITE_OK)
            let insert = try #require(statement)
            defer { sqlite3_finalize(insert) }
            #expect(sqlite3_bind_int64(insert, 1, scenario == "otherStep" ? 3 : 2) == SQLITE_OK)
            #expect(sqlite3_bind_int(insert, 2, scenario == "otherTool" ? 17 : 132) == SQLITE_OK)
            let status: Int32 = switch scenario {
            case "completed",
                 "mismatchedStatus": 3
            case "cancelled": 6
            case "terminalSeven": 7
            case "running": 2
            default: 9
            }
            #expect(sqlite3_bind_int(insert, 3, status) == SQLITE_OK)
            #expect(sqlite3_bind_int(insert, 4, scenario == "unknownFormat" ? 1 : 0) == SQLITE_OK)
            let encoded = scenario == "answered" ? AntigravityNativePermissionFixtures.answered : reviewed ? AntigravityNativePermissionFixtures.reviewed : AntigravityNativePermissionFixtures.inconclusive
            var data = try #require(
                ["pendingField56", "walField56"].contains(scenario)
                    ? AntigravityNativePermissionFixtures.liveRequestedInteraction(from: encoded)
                    : Data(base64Encoded: encoded)
            )
            let range = try #require(data.range(of: Data([32, 9])))
            data.replaceSubrange(range, with: [32, scenario == "mismatchedStatus" ? 9 : UInt8(status)])
            data.withUnsafeBytes { bytes in
                #expect(sqlite3_bind_blob(insert, 5, bytes.baseAddress, Int32(bytes.count), nil) == SQLITE_OK)
                #expect(sqlite3_step(insert) == SQLITE_DONE)
            }
            if scenario == "otherPending" {
                #expect(sqlite3_exec(database, "INSERT INTO steps SELECT 3,step_type,status,step_format,step_payload FROM steps", nil, nil, nil) == SQLITE_OK)
            }
            let visibleLines = reviewed ? AntigravityNativePermissionFixtures.reviewedLines : AntigravityNativePermissionFixtures.lines
            #expect(await AntigravityNativePermissionClient.liveValue.isAutoReview(context, visibleLines) == ["pending", "wal", "pendingField56", "walField56"].contains(scenario))
            #expect(await AntigravityNativePermissionClient.liveValue.isSettled(context) == ["completed", "cancelled", "terminalSeven", "answered"].contains(scenario))
            let expectedState: AntigravityNativeStepState? = if ["completed", "cancelled", "terminalSeven", "answered"].contains(scenario) {
                .settled
            } else if ["pending", "wal", "pendingField56", "walField56", "otherPending"].contains(scenario) {
                .pending(generation: 0, visiblePrompt: .matched)
            } else {
                nil
            }
            #expect(await AntigravityNativePermissionClient.liveValue.stepState(context, visibleLines) == expectedState)
        } else {
            #expect(await AntigravityNativePermissionClient.liveValue.isAutoReview(context, AntigravityNativePermissionFixtures.lines) == false)
            #expect(await AntigravityNativePermissionClient.liveValue.stepState(context, AntigravityNativePermissionFixtures.lines) == nil)
            #expect(!FileManager.default.fileExists(atPath: context.database.path))
        }
    }

    @Test("Native permission lookup waits through short exclusive locks and falls back on long locks", arguments: ["DELETE", "WAL"])
    func readOnlyNativeLookupHandlesExclusiveLockContention(journalMode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-permission-lock-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try context(root: root)
        try FileManager.default.createDirectory(at: context.database.deletingLastPathComponent(), withIntermediateDirectories: true)

        do {
            var setupConnection: OpaquePointer?
            #expect(sqlite3_open(context.database.path, &setupConnection) == SQLITE_OK)
            let setup = try #require(setupConnection)
            defer { sqlite3_close(setup) }
            #expect(sqlite3_exec(setup, "PRAGMA journal_mode=\(journalMode)", nil, nil, nil) == SQLITE_OK)
            #expect(sqlite3_exec(setup, "CREATE TABLE steps(idx INTEGER,step_type INTEGER,status INTEGER,step_format INTEGER,step_payload BLOB)", nil, nil, nil) == SQLITE_OK)

            var insertStatement: OpaquePointer?
            #expect(sqlite3_prepare_v2(setup, "INSERT INTO steps VALUES(2,132,9,0,?)", -1, &insertStatement, nil) == SQLITE_OK)
            let insert = try #require(insertStatement)
            defer { sqlite3_finalize(insert) }
            let payload = try #require(Data(base64Encoded: AntigravityNativePermissionFixtures.reviewed))
            payload.withUnsafeBytes { bytes in
                #expect(sqlite3_bind_blob(insert, 1, bytes.baseAddress, Int32(bytes.count), nil) == SQLITE_OK)
                #expect(sqlite3_step(insert) == SQLITE_DONE)
            }
        }

        func acquireExclusiveLock() throws -> OpaquePointer {
            var connection: OpaquePointer?
            #expect(sqlite3_open(context.database.path, &connection) == SQLITE_OK)
            let database = try #require(connection)
            #expect(sqlite3_exec(database, "PRAGMA locking_mode=EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
            #expect(sqlite3_exec(database, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
            #expect(sqlite3_exec(database, "UPDATE steps SET status=status WHERE idx=2", nil, nil, nil) == SQLITE_OK)
            return database
        }

        func releaseExclusiveLock(_ database: OpaquePointer) {
            #expect(sqlite3_exec(database, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
            #expect(sqlite3_close(database) == SQLITE_OK)
        }

        // Verify a zero-timeout read-only probe actually hits SQLITE_BUSY under an exclusive lock.
        let probeLocker = try acquireExclusiveLock()
        let unwaitedStatus: Int32 = {
            var probeConnection: OpaquePointer?
            guard sqlite3_open_v2(context.database.path, &probeConnection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let probe = probeConnection else {
                if let probeConnection {
                    sqlite3_close(probeConnection)
                }
                return SQLITE_ERROR
            }
            defer { sqlite3_close(probe) }
            guard sqlite3_exec(probe, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else { return SQLITE_ERROR }
            var statement: OpaquePointer?
            let prepareResult = sqlite3_prepare_v2(probe, "SELECT count(*) FROM steps", -1, &statement, nil)
            if let statement {
                defer { sqlite3_finalize(statement) }
                if prepareResult == SQLITE_OK {
                    return sqlite3_step(statement)
                }
            }
            return prepareResult
        }()
        #expect(unwaitedStatus == SQLITE_BUSY)

        // Short lock: synchronize reader launch, hold briefly while reader waits in busy_timeout, then release.
        let started = AsyncStream<Void>.makeStream()
        let shortLockReader = Task.detached {
            started.continuation.yield()
            started.continuation.finish()
            return await AntigravityNativePermissionClient.liveValue.isAutoReview(context, AntigravityNativePermissionFixtures.reviewedLines)
        }
        var startedIterator = started.stream.makeAsyncIterator()
        _ = await startedIterator.next()
        try await Task.sleep(for: .milliseconds(35))
        releaseExclusiveLock(probeLocker)
        #expect(await shortLockReader.value == true)

        // Short lock with mismatched command lines must still stay manual.
        let mismatchLocker = try acquireExclusiveLock()
        let mismatchStarted = AsyncStream<Void>.makeStream()
        let mismatchReader = Task.detached {
            mismatchStarted.continuation.yield()
            mismatchStarted.continuation.finish()
            return await AntigravityNativePermissionClient.liveValue.isAutoReview(context, ["  Run command", "  rm -rf /tmp/unrelated"])
        }
        var mismatchIterator = mismatchStarted.stream.makeAsyncIterator()
        _ = await mismatchIterator.next()
        try await Task.sleep(for: .milliseconds(35))
        releaseExclusiveLock(mismatchLocker)
        #expect(await mismatchReader.value == false)

        // Long lock held until lookup finishes must time out and fall back to manual approval.
        let timeoutLocker = try acquireExclusiveLock()
        let timedOutResult = await AntigravityNativePermissionClient.liveValue.isAutoReview(context, AntigravityNativePermissionFixtures.reviewedLines)
        releaseExclusiveLock(timeoutLocker)
        #expect(timedOutResult == false)
    }
}
