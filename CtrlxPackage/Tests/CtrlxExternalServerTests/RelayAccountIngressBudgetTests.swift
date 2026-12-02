import Foundation
import Testing
@testable import CtrlxExternalServerLib

struct RelayAccountIngressBudgetTests {
    @Test
    func sharedAccountBoundsQueuedAndActiveMessagesAndReleasesOnClose() async {
        let budget = RelayAccountIngressBudget(maximumBytes: 100, maximumFrames: 5)
        let first = RelayInboundQueue(), second = RelayInboundQueue(), other = RelayInboundQueue()
        #expect(first.configureAccountBudget(budget, account: "a"))
        #expect(second.configureAccountBudget(budget, account: "a"))
        #expect(other.configureAccountBudget(budget, account: "b"))
        #expect(first.enqueue(.init(data: Data(count: 60), kind: .binary)) == .accepted)
        #expect(second.enqueue(.init(data: Data(count: 40), kind: .binary)) == .accepted)
        let (started, notify) = AsyncStream<Void>.makeStream()
        let (hold, release) = AsyncStream<Void>.makeStream()
        first.activate()
        let consumer = Task {
            await first.consume { event in
                if case .frame = event {
                    notify.yield()
                    notify.finish()
                    for await _ in hold {
                        break
                    }
                }
            }
        }
        for await _ in started {
            break
        }
        #expect(budget.usage(account: "a").bytes == 100)
        #expect(second.enqueue(.init(data: Data(count: 1), kind: .binary)) == .overflow)
        #expect(budget.usage(account: "a").bytes == 60)
        #expect(other.enqueue(.init(data: Data(count: 100), kind: .binary)) == .accepted)
        first.finish()
        #expect(budget.usage(account: "a").bytes == 60)
        release.yield()
        release.finish()
        await consumer.value
        #expect(budget.usage(account: "a") == .init())
        other.finish()
        #expect(budget.usage(account: "b") == .init())
    }
}
