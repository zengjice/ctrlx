import CtrlxNetworking
import Foundation

struct IOSOrbieChatHistory {
    private var requestVersion = UUID()
    private(set) var endingAt: UUID?
    private var newerMessages: [RichChatMessage] = []

    mutating func invalidateRequests() {
        requestVersion = UUID()
    }

    mutating func returnToLatest() {
        endingAt = nil
        newerMessages = []
    }

    func isCurrent(_ request: Self) -> Bool {
        requestVersion == request.requestVersion
    }

    mutating func loadEarlier(than snapshot: OrbieChatSnapshot) -> Bool {
        guard let cursor = snapshot.olderPageEndID else { return false }
        endingAt = cursor
        newerMessages = snapshot.messages
        return true
    }

    func merging(_ page: OrbieChatSnapshot) -> OrbieChatSnapshot {
        guard endingAt != nil else { return page }
        var result = page
        let ids = Set(page.messages.map(\.id))
        result.messages += newerMessages.filter { !ids.contains($0.id) }
        result.newerPageStartID = nil
        return result
    }

    func merging(_ page: OrbieChatSnapshot, for request: Self) -> OrbieChatSnapshot? {
        guard isCurrent(request) else { return nil }
        return request.merging(page)
    }
}
