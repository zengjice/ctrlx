import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

@MainActor
struct ViewerFileRequestQueueTests {
    private func textCommand() -> CommandType {
        let target = AgentChatTarget(workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()), pluginID: "codex", conversationID: "thread")
        let reference = AgentChatTextReference(messageID: UUID(), part: .answer, byteCount: 8_192, sha256: String(repeating: "a", count: 64))
        return ManageAgentChat(.text(reference, offset: 0), target: target).commandType
    }

    @Test
    func textAcrossPanesLeavesAnInteractiveSlotUntilAResponseArrives() async throws {
        let queue = ViewerFileRequestQueue(), text = textCommand()
        defer { queue.reset() }
        let bodies = (0..<3).map { _ in UUID() }, nextID = UUID(), answerID = UUID()
        for id in bodies {
            try await queue.acquire(id, command: text)
        }
        let next = Task { try await queue.acquire(nextID, command: text) }
        try await waitForWaiter(queue)
        try await queue.acquire(answerID, command: .readDashboard(ReadDashboard()))
        #expect(queue.hasSlot(answerID) && !queue.hasSlot(nextID))
        queue.release(answerID)
        #expect(!queue.hasSlot(nextID) && bodies.allSatisfy { queue.hasSlot($0) })
        queue.release(bodies[0])
        try await next.value
        #expect(queue.hasSlot(nextID))
    }

    @Test
    func waitingBodyDoesNotBlockEligibleInteractiveRequests() async throws {
        let queue = ViewerFileRequestQueue(), normal = CommandType.readDashboard(ReadDashboard())
        defer { queue.reset() }
        let ids = (0..<4).map { _ in UUID() }
        for id in ids {
            try await queue.acquire(id, command: normal)
        }
        let bodyID = UUID(), answerID = UUID()
        let body = Task { try await queue.acquire(bodyID, command: textCommand()) }
        try await waitForWaiter(queue)
        let answer = Task { try await queue.acquire(answerID, command: normal) }
        for _ in 0..<100 where queue.waitingCount != 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(queue.waitingCount == 2)
        queue.release(ids[0])
        try await answer.value
        #expect(queue.hasSlot(answerID) && !queue.hasSlot(bodyID))
        queue.release(answerID)
        #expect(!queue.hasSlot(bodyID))
        queue.release(ids[1])
        try await body.value
        #expect(queue.hasSlot(bodyID))
    }

    @Test
    func cancellingAndResettingQueuedBodiesKeepsOtherConnectionsIndependent() async throws {
        let queue = ViewerFileRequestQueue(), other = ViewerFileRequestQueue(), command = textCommand()
        defer { queue.reset()
            other.reset()
        }
        for _ in 0..<3 {
            try await queue.acquire(UUID(), command: command)
        }
        let id = UUID()
        let cancelled = Task { try await queue.acquire(id, command: command) }
        try await waitForWaiter(queue)
        let otherID = UUID()
        try await other.acquire(otherID, command: command)
        #expect(other.hasSlot(otherID))
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(!queue.hasSlot(id))
        let old = Task { try await queue.acquire(UUID(), command: command) }
        try await waitForWaiter(queue)
        queue.reset()
        await #expect(throws: ViewerRelayClientError.self) { try await old.value }
        let freshID = UUID()
        try await queue.acquire(freshID, command: command)
        #expect(queue.hasSlot(freshID) && other.hasSlot(otherID))
    }

    @Test
    func cancelledWaiterDoesNotUseASlotAndResetRejectsOldWaiters() async throws {
        let queue = ViewerFileRequestQueue()
        let active = (0..<FileBrowserLimits.maximumConcurrentRequests).map { _ in UUID() }
        for id in active {
            try await queue.acquire(id, command: .readDashboard(ReadDashboard()))
        }
        let cancelledID = UUID()
        let cancelled = Task { try await queue.acquire(cancelledID, command: .readDashboard(ReadDashboard())) }
        try await waitForWaiter(queue)
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(!queue.hasSlot(cancelledID))

        let nextID = UUID()
        let next = Task { try await queue.acquire(nextID, command: .readDashboard(ReadDashboard())) }
        queue.release(active[0])
        try await next.value
        #expect(queue.hasSlot(nextID))
        let oldID = UUID()
        let waiting = Task { try await queue.acquire(oldID, command: .readDashboard(ReadDashboard())) }
        try await waitForWaiter(queue)
        queue.reset()
        await #expect(throws: ViewerRelayClientError.self) { try await waiting.value }
        for id in active {
            queue.release(id)
        }
        let freshID = UUID()
        try await queue.acquire(freshID, command: .readDashboard(ReadDashboard()))
        #expect(queue.hasSlot(freshID))
        #expect(!queue.hasSlot(oldID))
        queue.release(freshID)
    }

    private func waitForWaiter(_ queue: ViewerFileRequestQueue) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while queue.waitingCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(queue.waitingCount == 1)
    }

    @Test
    func mixedAgentChatAndOrbieTextShareBackgroundCap() async throws {
        let queue = ViewerFileRequestQueue()
        defer { queue.reset() }
        let reference = AgentChatTextReference(messageID: UUID(), part: .answer, byteCount: 8_192, sha256: String(repeating: "b", count: 64))
        let orbieText = ManageOrbieChat(.chat(conversationID: "orbie", .text(reference, offset: 0)), chatProtocol: AgentChatWire.version).commandType
        let agentText = textCommand()
        let active = [UUID(), UUID(), UUID()]
        try await queue.acquire(active[0], command: agentText)
        try await queue.acquire(active[1], command: orbieText)
        try await queue.acquire(active[2], command: orbieText)
        let fourthID = UUID(), interactiveID = UUID()
        let fourth = Task { try await queue.acquire(fourthID, command: orbieText) }
        try await waitForWaiter(queue)
        let respond = ManageOrbieChat(.chat(conversationID: "orbie", .interrupt), chatProtocol: AgentChatWire.version).commandType
        try await queue.acquire(interactiveID, command: respond)
        #expect(queue.hasSlot(interactiveID) && !queue.hasSlot(fourthID))
        queue.release(interactiveID)
        queue.release(active[0])
        try await fourth.value
        #expect(queue.hasSlot(fourthID))
    }

    @Test
    func unrelatedCommandsDoNotCompeteWithFileRequests() {
        #expect(BrowseFiles(.info(path: "/image.png")).commandType.usesFileRequestQueue)
        #expect(CommandType.readDashboard(ReadDashboard()).usesFileRequestQueue)
        #expect(!SendKeystroke([.text("typing")]).commandType.usesFileRequestQueue)
    }

    @Test
    func roomNoteThumbnailsYieldToInteractiveNoteRequests() async throws {
        let queue = ViewerFileRequestQueue()
        defer { queue.reset() }
        let roomID = UUID()
        let thumb = ManageRoomNotes(roomID: roomID, operation: .thumbnail(id: UUID(), imageID: "img")).commandType
        let openNote = ManageRoomNotes(roomID: roomID, operation: .content(id: UUID(), contentID: "body", offset: 0)).commandType
        let statusToggle = ManageRoomNotes(roomID: roomID, operation: .setStatus(id: UUID(), status: .done)).commandType

        let activeThumbs = (0..<3).map { _ in UUID() }
        for id in activeThumbs {
            try await queue.acquire(id, command: thumb)
        }
        // Fourth thumbnail must queue so an interactive click still gets the 4th slot immediately.
        let queuedThumbID = UUID()
        let queuedThumb = Task { try await queue.acquire(queuedThumbID, command: thumb) }
        try await waitForWaiter(queue)

        let openID = UUID()
        try await queue.acquire(openID, command: openNote)
        #expect(queue.hasSlot(openID) && !queue.hasSlot(queuedThumbID))

        // Another interactive mutation queued behind the waiting thumbnail must overtake it on release.
        let statusID = UUID()
        let statusTask = Task { try await queue.acquire(statusID, command: statusToggle) }
        for _ in 0..<100 where queue.waitingCount != 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(queue.waitingCount == 2)

        queue.release(activeThumbs[0])
        try await statusTask.value
        #expect(queue.hasSlot(statusID) && !queue.hasSlot(queuedThumbID))

        queue.release(statusID)
        queue.release(openID)
        try await queuedThumb.value
        #expect(queue.hasSlot(queuedThumbID))
    }

    @Test
    func downloadsUseBackgroundSlotsAndExpandedConcurrencyPreservesInteractiveSlots() async throws {
        let queue = ViewerFileRequestQueue()
        defer { queue.reset() }
        let download = BrowseFiles(.download(path: "/Host/large.dmg", offset: 0, revision: "1")).commandType
        let browse = BrowseFiles(.list(path: "/Host", offset: 0, includeHidden: false)).commandType

        // Default queue (4 slots, 1 reserved): 3 downloads run, 4th queues, interactive takes slot 4.
        let legacyDownloads = (0..<3).map { _ in UUID() }
        for id in legacyDownloads {
            try await queue.acquire(id, command: download)
        }
        let queuedLegacyID = UUID()
        let queuedLegacy = Task { try await queue.acquire(queuedLegacyID, command: download) }
        try await waitForWaiter(queue)
        let interactiveID = UUID()
        try await queue.acquire(interactiveID, command: browse)
        #expect(queue.hasSlot(interactiveID) && !queue.hasSlot(queuedLegacyID))

        // Expanding to 6 slots / 2 reserved admits 4 concurrent downloads once interactive finishes,
        // while keeping 2 dedicated slots available for interactive requests.
        queue.configure(limit: FileBrowserLimits.expandedConcurrentRequests, reservedInteractiveSlots: 2)
        #expect(!queue.hasSlot(queuedLegacyID))
        queue.release(interactiveID)
        try await queuedLegacy.value
        #expect(queue.hasSlot(queuedLegacyID))

        // 5th download queues while 2 interactive requests still acquire immediately (slots 5 and 6).
        let fifthDownloadID = UUID()
        let fifthDownload = Task { try await queue.acquire(fifthDownloadID, command: download) }
        try await waitForWaiter(queue)
        let firstInteractiveID = UUID()
        let secondInteractiveID = UUID()
        try await queue.acquire(firstInteractiveID, command: browse)
        try await queue.acquire(secondInteractiveID, command: browse)
        #expect(queue.hasSlot(firstInteractiveID) && queue.hasSlot(secondInteractiveID) && !queue.hasSlot(fifthDownloadID))

        queue.release(firstInteractiveID)
        queue.release(secondInteractiveID)
        queue.release(legacyDownloads[0])
        try await fifthDownload.value
        #expect(queue.hasSlot(fifthDownloadID))
    }

    @Test("Staged attachment image previews use background throttling across AgentChat and OrbieChat without starving sends")
    func stagedAttachmentReadsUseBackgroundSlotsAndHandleCancellationAndReset() async throws {
        let queue = ViewerFileRequestQueue()
        defer { queue.reset() }
        let target = AgentChatTarget(workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()), pluginID: "codex", conversationID: "thread")
        let agentPreview = ManageAgentChat(.stagedAttachment(messageID: UUID(), path: "/tmp/ctrlx-drop-chat-0167015B-595B-4A88-9DE6-7AEC9C41A5D0/1-a.png"), target: target).commandType
        let orbiePreview = ManageOrbieChat(.chat(conversationID: "orbie", .stagedAttachment(messageID: UUID(), path: "/tmp/ctrlx-drop-chat-0167015B-595B-4A88-9DE6-7AEC9C41A5D0/2-b.png")), chatProtocol: AgentChatWire.version).commandType
        let interactiveSend = ManageAgentChat(.send(id: UUID(), text: "Hello"), target: target).commandType

        // Default limit = 4, reservedInteractiveSlots = 1 -> max 3 concurrent background staged attachment reads.
        let activeIDs = [UUID(), UUID(), UUID()]
        try await queue.acquire(activeIDs[0], command: agentPreview)
        try await queue.acquire(activeIDs[1], command: orbiePreview)
        try await queue.acquire(activeIDs[2], command: agentPreview)

        // 4th staged preview queues, while interactive send immediately takes the reserved slot.
        let queuedPreviewID = UUID()
        let queuedPreview = Task { try await queue.acquire(queuedPreviewID, command: orbiePreview) }
        try await waitForWaiter(queue)

        let sendID = UUID()
        try await queue.acquire(sendID, command: interactiveSend)
        #expect(queue.hasSlot(sendID) && !queue.hasSlot(queuedPreviewID))
        queue.release(sendID)

        // Cancelling a queued preview releases its waiter without consuming a slot.
        queuedPreview.cancel()
        await #expect(throws: CancellationError.self) { try await queuedPreview.value }
        #expect(!queue.hasSlot(queuedPreviewID))

        // Queued preview during disconnect reset fails cleanly and allows subsequent requests.
        let resetWaiterID = UUID()
        let resetWaiter = Task { try await queue.acquire(resetWaiterID, command: agentPreview) }
        try await waitForWaiter(queue)
        queue.reset()
        await #expect(throws: ViewerRelayClientError.self) { try await resetWaiter.value }

        let freshID = UUID()
        try await queue.acquire(freshID, command: agentPreview)
        #expect(queue.hasSlot(freshID))
        queue.release(freshID)
    }

    @Test("Interactive file listings take reserved slots ahead of queued background file downloads")
    func interactiveFileListingUsesReservedSlotPriority() async throws {
        let queue = ViewerFileRequestQueue()
        defer { queue.reset() }
        let download = BrowseFiles(.download(path: "/Host/large.dmg", offset: 0, revision: "1")).commandType
        let fileList = BrowseFiles(.list(path: "/Host/Projects", offset: 0, includeHidden: false)).commandType
        #expect(fileList.usesFileRequestQueue)

        let activeDownloads = [UUID(), UUID(), UUID()]
        for id in activeDownloads {
            try await queue.acquire(id, command: download)
        }
        let queuedDownloadID = UUID()
        let queuedDownload = Task { try await queue.acquire(queuedDownloadID, command: download) }
        try await waitForWaiter(queue)

        let listID = UUID()
        try await queue.acquire(listID, command: fileList)
        #expect(queue.hasSlot(listID) && !queue.hasSlot(queuedDownloadID))

        queue.release(listID)
        queue.release(activeDownloads[0])
        try await queuedDownload.value
        #expect(queue.hasSlot(queuedDownloadID))
    }

    @Test("Viewer directory queue shares one slot per path, isolates distinct limits, and handles cancellation/reset")
    func viewerDirectoryRequestQueueCoalescesAndIsolates() async throws {
        let queue = ViewerDirectoryRequestQueue(limit: 2)
        defer { queue.reset() }
        let hung = ListRoomDirectories(path: "/mnt/hung")
        let healthy = ListRoomDirectories(path: "/Host/healthy")
        let third = ListRoomDirectories(path: "/Host/third")
        #expect(!hung.commandType.usesFileRequestQueue)
        #expect(hung.commandType.usesDirectoryRequestQueue)

        // Repeated refreshes of the same hung path share 1 directory slot even while unreleased.
        let hungIDs = (0..<6).map { _ in UUID() }
        for id in hungIDs {
            try await queue.acquire(id, spec: hung)
            #expect(queue.hasSlot(id))
        }
        #expect(queue.activeSlotCount == 1)

        // Switching to a healthy path immediately acquires the second slot.
        let healthyID = UUID()
        try await queue.acquire(healthyID, spec: healthy)
        #expect(queue.activeSlotCount == 2)

        // A third distinct path waits until an entire key releases, and respects cancellation.
        let cancelledID = UUID()
        let cancelledTask = Task { try await queue.acquire(cancelledID, spec: third) }
        while queue.waitingCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        cancelledTask.cancel()
        await #expect(throws: CancellationError.self) { try await cancelledTask.value }
        #expect(!queue.hasSlot(cancelledID))

        let waitingID = UUID()
        let waitingTask = Task { try await queue.acquire(waitingID, spec: third) }
        while queue.waitingCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Releasing only some hung IDs keeps the hung key active; releasing healthy frees slot 2.
        queue.release(hungIDs[0])
        #expect(queue.activeSlotCount == 2)
        queue.release(healthyID)
        try await waitingTask.value
        #expect(queue.hasSlot(waitingID))

        // Reset fails queued waiters cleanly and frees all slots.
        let resetWaiterID = UUID()
        let resetWaiter = Task { try await queue.acquire(resetWaiterID, spec: healthy) }
        while queue.waitingCount < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        queue.reset()
        await #expect(throws: ViewerRelayClientError.self) { try await resetWaiter.value }
        #expect(queue.activeSlotCount == 0)
    }
}
