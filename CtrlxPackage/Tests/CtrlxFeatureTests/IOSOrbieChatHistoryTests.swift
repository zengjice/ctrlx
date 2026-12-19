import CtrlxCommon
import CtrlxNetworking
import Foundation
import Testing

@Suite("Shared Orbie chat pagination")
struct IOSOrbieChatHistoryTests {
    @MainActor
    @Test(arguments: [true, false])
    func sendingKeepsTheLatestPageRegardlessOfReplyOrder(earlierReplyFirst: Bool) async throws {
        enum Reply { case earlier, send }
        let host = UUID(), olderID = UUID(), newID = UUID()
        var snapshot = OrbieChatSnapshot(hostID: host)
        snapshot.messages = [.init(id: UUID(), text: "Current", answer: "Current reply")]
        snapshot.olderPageEndID = olderID
        var older = snapshot
        older.messages = [.init(id: olderID, text: "Earlier", answer: "Earlier reply")]
        older.olderPageEndID = nil
        var sent = snapshot
        sent.messages.append(.init(id: newID, text: "New message", answer: nil, pending: true))

        var pagination = ChatPaginationState()
        var request = pagination
        request.loadEarlier(cursor: olderID)
        pagination = request

        let arrivals = AsyncStream<Reply>.makeStream()
        var pending: [Reply: CheckedContinuation<OrbieChatResponse, Never>] = [:]
        let endpoint = OrbieChatEndpoint(id: "test", name: "Host", connected: { true }, supported: { true }) { command in
            let reply: Reply
            switch command.operation {
            case .snapshot: reply = .earlier
            case .send: reply = .send
            default: throw AgentWorkflowError("Unexpected test request.")
            }
            return await withCheckedContinuation { continuation in
                pending[reply] = continuation
                arrivals.continuation.yield(reply)
            }
        }
        var iterator = arrivals.stream.makeAsyncIterator()
        let earlierTask = Task { try await endpoint.request(.snapshot(conversationID: "orbie", endingAt: request.cursor), hostID: host) }
        defer {
            earlierTask.cancel()
            for continuation in pending.values {
                continuation.resume(returning: .init(hostID: host))
            }
            arrivals.continuation.finish()
        }
        let first = await iterator.next()
        #expect(first == .earlier)
        pagination.returnToLatest()
        let sendTask = Task { try await endpoint.request(.send(conversationID: "orbie", id: newID, text: "New message"), hostID: host) }
        defer { sendTask.cancel() }
        let second = await iterator.next()
        #expect(second == .send)

        for reply in earlierReplyFirst ? [Reply.earlier, .send] : [.send, .earlier] {
            var response = OrbieChatResponse(hostID: host)
            response.snapshot = reply == .earlier ? older : sent
            let pendingReply = pending.removeValue(forKey: reply)
            let continuation = try #require(pendingReply)
            continuation.resume(returning: response)
            switch reply {
            case .earlier:
                let page = try #require(try await earlierTask.value.snapshot)
                #expect(!pagination.isCurrent(request))
                if pagination.isCurrent(request) {
                    snapshot = page
                }
            case .send:
                snapshot = try #require(try await sendTask.value.snapshot)
                pagination.returnToLatest()
            }
        }
        #expect(snapshot.messages.last?.id == newID)
        #expect(pagination.cursor == nil && !pagination.isViewingEarlier)
    }

    @Test
    func replacingEmptyHistoryInvalidatesAnEarlierRequest() {
        var pagination = ChatPaginationState()
        pagination.loadEarlier(cursor: UUID())
        let request = pagination
        pagination = .init()
        #expect(!pagination.isCurrent(request))
        #expect(pagination.cursor == nil)
    }

    @Test
    func failedMutationKeepsThePageButRejectsItsOldReadsAndErrors() {
        let olderID = UUID()
        var pagination = ChatPaginationState()
        pagination.loadEarlier(cursor: olderID)
        let request = pagination
        pagination.invalidateRequests()
        #expect(!pagination.isCurrent(request))
        #expect(pagination.cursor == olderID)
        #expect(pagination.isCurrent(pagination))
    }

    @Test
    func returnToLatestClearsCursorAndNewerStack() {
        var pagination = ChatPaginationState()
        pagination.loadEarlier(cursor: UUID())
        pagination.loadEarlier(cursor: UUID())
        #expect(pagination.newerStack.count == 2)
        pagination.returnToLatest()
        #expect(pagination.cursor == nil && pagination.newerStack.isEmpty && !pagination.isViewingEarlier)
    }

    @Test
    func successivePagesPushAndPopNewerStackInOrder() {
        let page2 = UUID(), page3 = UUID()
        var pagination = ChatPaginationState()
        pagination.loadEarlier(cursor: page2)
        #expect(pagination.cursor == page2)
        pagination.loadEarlier(cursor: page3)
        #expect(pagination.cursor == page3)

        let first = pagination.loadNewer(savedNewerCursor: nil, isLegacyV1: false)
        #expect(first)
        #expect(pagination.cursor == page2)
        let second = pagination.loadNewer(savedNewerCursor: nil, isLegacyV1: false)
        #expect(second)
        #expect(pagination.cursor == nil && !pagination.canGoNewer)
        let third = pagination.loadNewer(savedNewerCursor: nil, isLegacyV1: false)
        #expect(!third)
    }

    @Test
    func switchingSourceResetsCursorAndInvalidatesPendingRequests() {
        var pagination = ChatPaginationState()
        pagination.loadEarlier(cursor: UUID())
        let before = pagination
        pagination.switchSource(.saved)
        #expect(!pagination.isCurrent(before))
        #expect(pagination.source == .saved && pagination.cursor == nil && !pagination.canGoNewer)
    }

    @Test
    func legacyV1LoadNewerUsesSnapshotForwardWithoutSkippingNewMessages() {
        let message6 = UUID(), message7 = UUID(), message10 = UUID()
        var pagination = ChatPaginationState()
        // Viewing latest [7, 8, 9], then paging earlier to [4, 5, 6] pushes nil onto newerStack.
        pagination.loadEarlier(cursor: message6)
        #expect(pagination.cursor == message6 && pagination.newerStack == [nil])

        // After message 10 arrives, legacy v1 must step forward from message 7 via snapshotForward
        // instead of popping nil (which would fetch [8, 9, 10] and skip 7).
        let movedFirst = pagination.loadNewer(savedNewerCursor: message7, isLegacyV1: true)
        #expect(movedFirst)
        #expect(pagination.cursor == message7 && pagination.savedForward && pagination.newerStack.isEmpty)

        let movedSecond = pagination.loadNewer(savedNewerCursor: message10, isLegacyV1: true)
        #expect(movedSecond)
        #expect(pagination.cursor == message10 && pagination.savedForward)

        let movedLatest = pagination.loadNewer(savedNewerCursor: nil, isLegacyV1: true)
        #expect(movedLatest)
        #expect(pagination.cursor == nil && !pagination.savedForward && !pagination.isViewingEarlier)
    }
}
