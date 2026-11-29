import CtrlxCommon
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxFeature

@Suite("iOS Orbie pull-to-load history")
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
        var history = IOSOrbieChatHistory()
        var request = history
        let loadsEarlier = request.loadEarlier(than: snapshot)
        #expect(loadsEarlier)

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
        let earlierTask = Task { try await endpoint.request(.snapshot(conversationID: "orbie", endingAt: request.endingAt), hostID: host) }
        defer {
            earlierTask.cancel()
            for continuation in pending.values {
                continuation.resume(returning: .init(hostID: host))
            }
            arrivals.continuation.finish()
        }
        let first = await iterator.next()
        #expect(first == .earlier)
        history.invalidateRequests()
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
                let merged = history.merging(page, for: request)
                #expect(merged == nil)
                if let merged {
                    snapshot = merged
                    history = request
                }
            case .send:
                snapshot = try #require(try await sendTask.value.snapshot)
                history = .init()
            }
        }
        #expect(snapshot.messages.last?.id == newID)
        #expect(history.endingAt == nil)
        #expect(history.merging(sent, for: history) == sent)
    }

    @Test
    func replacingEmptyHistoryInvalidatesAnEarlierRequest() {
        var page = OrbieChatSnapshot(hostID: UUID())
        page.olderPageEndID = UUID()
        var history = IOSOrbieChatHistory()
        var request = history
        let loaded = request.loadEarlier(than: page)
        #expect(loaded)
        history = .init()
        #expect(history.merging(page, for: request) == nil)
        #expect(!history.isCurrent(request))
    }

    @Test
    func failedMutationKeepsThePageButRejectsItsOldReadsAndErrors() {
        var page = OrbieChatSnapshot(hostID: UUID())
        page.messages = [.init(id: UUID(), text: "Current", answer: "Reply")]
        page.olderPageEndID = UUID()
        var history = IOSOrbieChatHistory()
        let loaded = history.loadEarlier(than: page)
        #expect(loaded)
        let request = history
        history.invalidateRequests()
        #expect(!history.isCurrent(request))
        #expect(history.merging(page, for: request) == nil)
        #expect(history.endingAt == request.endingAt)
        #expect(history.merging(page, for: history)?.messages == page.messages)
    }

    @Test
    func latestReadCanClearAccumulatedHistoryAndApplyItsOwnReply() {
        var page = OrbieChatSnapshot(hostID: UUID())
        page.messages = [.init(id: UUID(), text: "Current", answer: "Reply")]
        page.olderPageEndID = UUID()
        var history = IOSOrbieChatHistory()
        let loaded = history.loadEarlier(than: page)
        #expect(loaded)
        var request = history
        request.returnToLatest()
        page.messages = [.init(id: UUID(), text: "Latest", answer: "Latest reply")]
        #expect(history.merging(page, for: request) == page)
        #expect(request.endingAt == nil)
    }

    @Test
    func successivePagesKeepVisibleMessagesAndUseTheOldestCursor() {
        let host = UUID()
        let messages = (0..<8).map { RichChatMessage(id: UUID(), text: "Message \($0)", answer: "Reply \($0)") }
        var page = OrbieChatSnapshot(hostID: host)
        page.messages = Array(messages[5...])
        page.olderPageEndID = messages[4].id
        var history = IOSOrbieChatHistory()
        let loadedFirst = history.loadEarlier(than: page)
        #expect(loadedFirst)
        #expect(history.endingAt == messages[4].id)

        page.messages = Array(messages[2...4])
        page.olderPageEndID = messages[1].id
        page.newerPageStartID = messages[5].id
        let combined = history.merging(page)
        #expect(combined.messages == Array(messages[2...]))
        #expect(combined.newerPageStartID == nil)
        let loadedSecond = history.loadEarlier(than: combined)
        #expect(loadedSecond)

        page.messages = Array(messages[...1])
        page.olderPageEndID = nil
        let oldest = history.merging(page)
        #expect(oldest.messages == messages)
        let loadedOldest = history.loadEarlier(than: oldest)
        #expect(!loadedOldest)
        #expect(history.endingAt == messages[1].id)
    }

    @Test
    func pollingTheSelectedPageUpdatesRepliesWithoutDuplicatingRetainedMessages() {
        let id = UUID()
        var page = OrbieChatSnapshot(hostID: UUID())
        page.messages = [.init(id: id, text: "Current", answer: "Old reply")]
        page.olderPageEndID = UUID()
        var history = IOSOrbieChatHistory()
        let loaded = history.loadEarlier(than: page)
        #expect(loaded)
        page.messages = [.init(id: UUID(), text: "Earlier", answer: nil), .init(id: id, text: "Current", answer: "Updated reply")]
        #expect(history.merging(page).messages == page.messages)
        #expect(history.merging(page).messages.last?.answer == "Updated reply")
    }

    @Test
    func latestOrAnotherConversationStartsWithOnlyItsOwnPage() {
        var page = OrbieChatSnapshot(hostID: UUID())
        page.messages = [.init(id: UUID(), text: "Latest", answer: nil)]
        page.olderPageEndID = UUID()
        var history = IOSOrbieChatHistory()
        let loaded = history.loadEarlier(than: page)
        #expect(loaded)
        history = .init()
        #expect(history.endingAt == nil)
        #expect(history.merging(page) == page)
        page.conversationID = "orbiter:new"
        page.messages = [.init(id: UUID(), text: "Another conversation", answer: nil)]
        #expect(history.merging(page) == page)
    }
}
