@testable import CtrlxCore
import Foundation
import Testing
@testable import CtrlxServerCore

@Suite("Bounded local terminal UI delivery")
@MainActor
struct LocalPaneStreamDeliveryTests {
    @Test("Recovery errors survive removal of owners and release after delivery or stop", arguments: [false, true])
    func failureAfterOwnersAreRemoved(stopBeforeDelivery: Bool) async throws {
        var failures = 0
        let onReset: @MainActor @Sendable (Result<PaneStreamManager.SubscriptionResult, Error>) -> Void = {
            if case .failure = $0 {
                failures += 1
            }
        }
        let references = await TerminalIOActor.run {
            (0..<10).map { _ in
                let delivery = LocalPaneStreamDelivery(onData: { _ in true }, onDimensions: { _, _ in }, onReset: onReset)
                let reference = WeakDelivery(delivery)
                delivery.activate()
                // Return from the runtime actor with no subscription, callback
                // variable or test owner keeping the delivery alive.
                delivery.reset(.failure(CocoaError(.fileReadUnknown)))
                if stopBeforeDelivery {
                    delivery.stop()
                }
                return reference
            }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while await TerminalIOActor.run({ references.contains { $0.value != nil } }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await TerminalIOActor.run { references.allSatisfy { $0.value == nil } })
        #expect(failures == (stopBeforeDelivery ? 0 : 10))
    }

    @Test("An inactive UI waits for its bootstrap; only its overflow is rebuilt")
    func bootstrapAndOverflow() async throws {
        var events: [String] = []
        let delivery = LocalPaneStreamDelivery(onData: { events.append(String(decoding: $0, as: UTF8.self))
            return true
        }, onDimensions: { _, _ in }, onReset: {
            if case let .success(snapshot) = $0 {
                events.append(String(decoding: snapshot.initialContent, as: UTF8.self))
            }
        })
        let recoveries = await TerminalIOActor.run {
            let counter = RecoveryCounter()
            delivery.requestResync = { counter.requests += 1 }
            delivery.data(Data("BEFORE_ACTIVATION".utf8))
            return counter
        }
        await Task.yield()
        #expect(events.isEmpty)
        await delivery.activate()
        try await wait { events == ["BEFORE_ACTIVATION"] }
        await delivery.stop()

        let stalled = LocalPaneStreamDelivery(onData: { events.append(String(decoding: $0, as: UTF8.self))
            return true
        }, onDimensions: { _, _ in }, onReset: {
            if case let .success(snapshot) = $0 {
                events.append(String(decoding: snapshot.initialContent, as: UTF8.self))
            }
        })
        await TerminalIOActor.run {
            stalled.requestResync = { recoveries.requests += 1 }
            for _ in 0..<129 {
                stalled.data(Data(repeating: 65, count: 4_096))
            }
            stalled.data(Data("DROPPED_DURING_RECOVERY".utf8))
        }
        #expect(await recoveries.requests == 1)
        await stalled.reset(.success(.init(subscriptionId: UUID(), initialContent: Data("AUTHORITATIVE_SNAPSHOT".utf8), width: 80, height: 24)))
        await stalled.data(Data("AFTER_SNAPSHOT".utf8))
        await stalled.activate()
        try await wait { events.count == 3 }
        #expect(events == ["BEFORE_ACTIVATION", "AUTHORITATIVE_SNAPSHOT", "AFTER_SNAPSHOT"])
        await stalled.stop()
        await stalled.data(Data("AFTER_STOP".utf8))
        await stalled.reset(.success(.init(subscriptionId: UUID(), initialContent: Data(), width: 80, height: 24)))
        #expect(events.count == 3)
    }

    @Test("Renderer backpressure requests one snapshot; recovery errors remain visible")
    func rendererBackpressureAndFailure() async throws {
        var attempts = 0
        var failures = 0
        let delivery = LocalPaneStreamDelivery(onData: { _ in attempts += 1
            return false
        }, onDimensions: { _, _ in }, onReset: {
            if case .failure = $0 {
                failures += 1
            }
        })
        let counter = await TerminalIOActor.run {
            let count = RecoveryCounter()
            delivery.requestResync = { count.requests += 1 }
            delivery.data(Data("UNACCEPTED".utf8))
            return count
        }
        await delivery.activate()
        try await wait { attempts == 1 }
        while await counter.requests == 0 {
            await Task.yield()
        }
        await delivery.data(Data("WHILE_RECOVERING".utf8))
        #expect(attempts == 1)
        #expect(await counter.requests == 1)
        await delivery.reset(.failure(CocoaError(.fileReadUnknown)))
        try await wait { failures == 1 }
        await delivery.data(Data("AFTER_FAILURE".utf8))
        #expect(attempts == 1)
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }
}

@TerminalIOActor
final private class RecoveryCounter { var requests = 0 }

@TerminalIOActor
final private class WeakDelivery {
    weak var value: LocalPaneStreamDelivery?
    init(_ value: LocalPaneStreamDelivery) {
        self.value = value
    }
}
