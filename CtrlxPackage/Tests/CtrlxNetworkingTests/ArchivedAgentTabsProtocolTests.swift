import Foundation
import Testing
@testable import CtrlxNetworking

struct ArchivedAgentTabsProtocolTests {
    @Test("All archived agent commands and replies round-trip cleanly over the wire")
    func commandAndReplyRoundTrip() throws {
        let roomID = UUID()
        let entryID = UUID()
        let requestID = UUID()
        let revision = UUID()
        let now = Date(timeIntervalSince1970: 1_766_000_000)

        let operations: [ManageArchivedAgents.Operation] = [
            .list(roomID: roomID, offset: 0, limit: 40),
            .search(query: "fix login", limit: 25),
            .setPinned(roomID: roomID, id: entryID, pinned: true),
            .setNote(roomID: roomID, id: entryID, note: "Root cause in auth middleware"),
            .setNote(roomID: roomID, id: entryID, note: nil),
            .delete(roomID: roomID, id: entryID),
            .resume(roomID: roomID, id: entryID, requestID: requestID),
            .fork(roomID: roomID, id: entryID, requestID: requestID),
        ]

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        for op in operations {
            let spec = ManageArchivedAgents(operation: op)
            try ArchivedAgentsWire.validate(spec)
            let command = spec.commandType
            #expect(command.usesFileRequestQueue)
            let decoded = try decoder.decode(CommandType.self, from: encoder.encode(command))
            #expect(decoded == command)
        }

        let summary = ArchivedAgentTabSummary(
            id: entryID,
            roomID: roomID,
            roomName: "ctrlx",
            pluginID: "claude-code",
            providerID: "anthropic",
            sessionID: UUID().uuidString,
            title: "Fix race condition",
            projectPath: "/Users/dev/ctrlx",
            gitBranch: "fix/race",
            firstPromptPreview: "Investigate timeout in relay",
            lastReplyPreview: "Added lock around reconnect",
            note: "Shipped in 3.1.52",
            forkedFromTitle: "Main debug",
            forkedFromSessionID: UUID().uuidString,
            isPinned: true,
            archivedAt: now,
            lastActiveAt: now,
            canResume: true,
            canFork: true
        )

        let replies: [ArchivedAgentsReply] = [
            .page(ArchivedAgentsPage(revision: revision, entries: [summary], offset: 0, totalCount: 1, hasMore: false)),
            .searchResults(revision: revision, entries: [summary]),
            .updated(revision: revision, entry: summary),
            .updated(revision: revision, entry: nil),
            .launched(ArchivedAgentLaunchResult(
                roomID: roomID,
                roomName: "ctrlx",
                windowID: "@5",
                paneID: "%12",
                alreadyRunning: false,
                restoredHiddenRoom: true
            )),
        ]

        for reply in replies {
            let response = CommandResponseMessage(commandId: UUID(), success: true, archivedAgents: reply)
            let decoded = try decoder.decode(CommandResponseMessage.self, from: encoder.encode(response))
            #expect(decoded.archivedAgents == reply)
        }
    }

    @Test("Legacy JSON payloads without archive fields decode cleanly with nil defaults")
    func legacyWireDecodeCompatibility() throws {
        let legacyKillWindow = Data(#"{"windowId":"@3"}"#.utf8)
        let decodedWindow = try JSONDecoder().decode(KillTmuxWindow.self, from: legacyKillWindow)
        #expect(decodedWindow.windowId == "@3")
        #expect(decodedWindow.skipArchive == nil)
        #expect(decodedWindow.archiveNote == nil)

        let legacyKillSession = Data(#"{"sessionName":"work"}"#.utf8)
        let decodedSession = try JSONDecoder().decode(KillTmuxSession.self, from: legacyKillSession)
        #expect(decodedSession.sessionName == "work")
        #expect(decodedSession.skipArchive == nil)
        #expect(decodedSession.archiveNote == nil)

        let legacyCloseTab = Data(#"{"sessionName":"work","windowID":"@3","scope":"window"}"#.utf8)
        let decodedClose = try JSONDecoder().decode(CloseTerminalTab.self, from: legacyCloseTab)
        #expect(decodedClose.skipArchive == nil)
        #expect(decodedClose.archiveNote == nil)

        // ResourceTabRequest: legacy payload omits skipArchive -> decodes nil; modern payload round-trips skipArchive: true.
        let roomID = UUID()
        let legacyResourceClose = Data(#"{"sessionID":"\#(roomID.uuidString)","operation":{"closeSession":{}}}"#.utf8)
        let decodedLegacyResource = try JSONDecoder().decode(ResourceTabRequest.self, from: legacyResourceClose)
        #expect(decodedLegacyResource.sessionID == roomID)
        #expect(decodedLegacyResource.operation == .closeSession)
        #expect(decodedLegacyResource.skipArchive == nil)

        let modernResourceClose = ResourceTabRequest(sessionID: roomID, operation: .closeSession, skipArchive: true)
        let decodedModernResource = try JSONDecoder().decode(ResourceTabRequest.self, from: JSONEncoder().encode(modernResourceClose))
        #expect(decodedModernResource == modernResourceClose)
        #expect(decodedModernResource.skipArchive == true)

        let legacyResponse = CommandResponseMessage.success(for: UUID())
        let decodedResponse = try JSONDecoder().decode(CommandResponseMessage.self, from: JSONEncoder().encode(legacyResponse))
        #expect(decodedResponse.archivedAgents == nil)

        let legacySessionState = SessionStateMessage(pairId: "pair-0", paneStates: [:])
        let decodedState = try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(legacySessionState))
        #expect(decodedState.supportsArchivedAgents == nil)
        #expect(decodedState.archivedAgentsRevision == nil)

        let rev = UUID()
        let modernSessionState = SessionStateMessage(pairId: "pair-0", paneStates: [:], supportsArchivedAgents: true, archivedAgentsRevision: rev)
        let retagged = modernSessionState.withPairId("pair-1")
        #expect(retagged.supportsArchivedAgents == true)
        #expect(retagged.archivedAgentsRevision == rev)
    }

    @Test("Diagnostic descriptions redact archive notes and search queries")
    func redactedDiagnosticDescriptions() {
        let secretNote = "TOP_SECRET_CUSTOMER_TOKEN_99123"
        let secretQuery = "SECRET_SEARCH_NEEDLE_88412"
        let roomID = UUID()
        let entryID = UUID()

        let commands: [CommandType] = [
            ManageArchivedAgents(operation: .setNote(roomID: roomID, id: entryID, note: secretNote)).commandType,
            ManageArchivedAgents(operation: .search(query: secretQuery, limit: 10)).commandType,
            ManageArchivedAgents(operation: .list(roomID: roomID, offset: 0, limit: 20)).commandType,
            ManageArchivedAgents(operation: .setPinned(roomID: roomID, id: entryID, pinned: true)).commandType,
            ManageArchivedAgents(operation: .delete(roomID: roomID, id: entryID)).commandType,
            ManageArchivedAgents(operation: .resume(roomID: roomID, id: entryID, requestID: UUID())).commandType,
            ManageArchivedAgents(operation: .fork(roomID: roomID, id: entryID, requestID: UUID())).commandType,
            KillTmuxWindow(windowId: "@1", skipArchive: false, archiveNote: secretNote).commandType,
            KillTmuxSession(sessionName: "work", skipArchive: false, archiveNote: secretNote).commandType,
            CloseTerminalTab(sessionName: "work", windowID: "@1", scope: .window, skipArchive: false, archiveNote: secretNote).commandType,
        ]

        for command in commands {
            let description = command.diagnosticDescription
            #expect(!description.contains(secretNote))
            #expect(!description.contains(secretQuery))
        }
    }

    @Test("Field truncation, multi-word matching, validation bounds, and traffic class isolation")
    func boundsMatchingAndTrafficIsolation() {
        let longTitle = String(repeating: "a", count: 300)
        let longPrompt = String(repeating: "p", count: 500)
        let longReply = String(repeating: "r", count: 900)
        let longNote = String(repeating: "n", count: 700)
        let now = Date()

        let summary = ArchivedAgentTabSummary(
            id: UUID(),
            roomID: UUID(),
            roomName: "api-server",
            pluginID: "codex",
            providerID: "openai",
            sessionID: "sess-1",
            title: longTitle,
            projectPath: "/Users/dev/repos/payments",
            gitBranch: "fix/webhook-retry",
            firstPromptPreview: longPrompt,
            lastReplyPreview: longReply,
            note: longNote,
            forkedFromTitle: "initial-investigation",
            isPinned: false,
            archivedAt: now,
            lastActiveAt: now
        )

        #expect(summary.title.count == ArchivedAgentsWire.maxTitleChars)
        #expect(summary.firstPromptPreview?.count == ArchivedAgentsWire.maxFirstPromptChars)
        #expect(summary.lastReplyPreview?.count == ArchivedAgentsWire.maxLastReplyChars)
        #expect(summary.note?.count == ArchivedAgentsWire.maxNoteChars)
        #expect(summary.projectFolderName == "payments")

        #expect(summary.matches(query: "payments webhook"))
        #expect(summary.matches(query: "CODEX initial-investigation"))
        #expect(!summary.matches(query: "payments nonexistent-token"))

        #expect(throws: ArchivedAgentsWire.Failure.self) {
            try ArchivedAgentsWire.validate(.init(operation: .list(roomID: UUID(), offset: -1, limit: 10)))
        }
        #expect(throws: ArchivedAgentsWire.Failure.self) {
            try ArchivedAgentsWire.validate(.init(operation: .list(roomID: UUID(), offset: 0, limit: 0)))
        }
        #expect(throws: ArchivedAgentsWire.Failure.self) {
            try ArchivedAgentsWire.validate(.init(operation: .list(roomID: UUID(), offset: 0, limit: ArchivedAgentsWire.maxPageLimit + 1)))
        }
        #expect(throws: ArchivedAgentsWire.Failure.self) {
            try ArchivedAgentsWire.validate(.init(operation: .search(query: String(repeating: "q", count: 201), limit: 10)))
        }
        #expect(throws: ArchivedAgentsWire.Failure.self) {
            try ArchivedAgentsWire.validate(.init(operation: .setNote(roomID: UUID(), id: UUID(), note: longNote)))
        }

        // Verify background traffic class & non-blocking ordering keys for archive reads & closes.
        let listMsg = WebSocketMessage.command(.init(paneId: "", command: ManageArchivedAgents(operation: .list(roomID: UUID(), offset: 0, limit: 20)).commandType))
        let searchMsg = WebSocketMessage.command(.init(paneId: "", command: ManageArchivedAgents(operation: .search(query: "bug", limit: 20)).commandType))
        let mutateRoom = UUID()
        let pinMsg = WebSocketMessage.command(.init(paneId: "", command: ManageArchivedAgents(operation: .setPinned(roomID: mutateRoom, id: UUID(), pinned: true)).commandType))

        #expect(listMsg.trafficClass == .background)
        #expect(searchMsg.trafficClass == .background)
        #expect(pinMsg.trafficClass == .interactive)
        #expect(listMsg.transportOrderingKey.hasPrefix("read:"))
        #expect(searchMsg.transportOrderingKey.hasPrefix("read:"))
        #expect(pinMsg.transportOrderingKey == "archived-agents:\(mutateRoom.uuidString)")
        #expect(KillTmuxWindow(windowId: "@1").commandType.usesFileRequestQueue)
        #expect(KillTmuxSession(sessionName: "work").commandType.usesFileRequestQueue)
        #expect(CloseTerminalTab(sessionName: "work", windowID: "@1", scope: .window).commandType.usesFileRequestQueue)
    }

    @Test("Skippable archive close error detection covers storage, history verification, and timeout errors without matching unrelated failures")
    func skippableArchiveCloseErrorClassification() {
        #expect(ArchivedAgentsWire.isSkippableArchiveCloseError(message: "Could not save archived Agent tab: disk full"))
        #expect(ArchivedAgentsWire.isSkippableArchiveCloseError(message: "Saved archived Agent tabs could not be read."))
        #expect(ArchivedAgentsWire.isSkippableArchiveCloseError(
            message: "Could not verify conversation history before closing: opencode export timed out. Try closing again or choose Close without Archiving."
        ))
        #expect(ArchivedAgentsWire.isSkippableArchiveCloseError(message: "Archiving timed out before closing. Try closing again."))

        // Preserved path: unrelated failures must NOT offer "Close without Archiving".
        #expect(!ArchivedAgentsWire.isSkippableArchiveCloseError(message: "The Host disconnected."))
        #expect(!ArchivedAgentsWire.isSkippableArchiveCloseError(message: "can't find session: work"))
        #expect(!ArchivedAgentsWire.isSkippableArchiveCloseError(message: "The closing tab changed while archiving. Try closing again."))
    }
}
