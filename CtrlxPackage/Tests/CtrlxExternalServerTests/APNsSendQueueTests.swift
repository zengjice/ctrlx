import CtrlxNetworking
import Foundation
import Synchronization
import Testing
@testable import CtrlxExternalServerLib

@Suite("APNs ordered send queue", .timeLimit(.minutes(1)))
struct APNsSendQueueTests {
    @Test("A timed-out push is cancelled before the next push is sent, without retry")
    func timeoutContinuesQueue() async {
        let entered = AsyncStream<Void>.makeStream()
        let blocked = AsyncStream<Void>.makeStream()
        let finished = AsyncStream<Void>.makeStream()
        let events = Mutex<[String]>([])
        let queue = APNsSendQueue { payload, pairId, _ in
            try? await APNsService.sendWithTimeout(timeout: .milliseconds(100)) {
                let text = String(decoding: payload.encryptedContent.ciphertext, as: UTF8.self)
                events.withLock { $0.append("start:\(pairId):\(text)") }
                if text == "stuck" {
                    entered.continuation.yield()
                    for await _ in blocked.stream {
                        break
                    }
                    #expect(Task.isCancelled)
                    events.withLock { $0.append("cancelled:\(pairId)") }
                } else {
                    events.withLock { $0.append("finished:\(pairId)") }
                    finished.continuation.yield()
                }
            }
        }
        #expect(await queue.enqueue(payload: push("stuck"), pairId: "first-device"))
        for await _ in entered.stream {
            break
        }
        #expect(await queue.enqueue(payload: push("next"), pairId: "second-device"))
        for await _ in finished.stream {
            break
        }
        await queue.shutdown()
        #expect(events.withLock { $0 } == [
            "start:first-device:stuck", "cancelled:first-device",
            "start:second-device:next", "finished:second-device",
        ])
    }

    @Test("Completed sends cancel their timers and immediately release the queue")
    func completionCancelsTimeout() async {
        let sent = Mutex<[String]>([])
        let queue = APNsSendQueue { payload, _, _ in
            try? await APNsService.sendWithTimeout(timeout: .seconds(30)) {
                sent.withLock { $0.append(String(decoding: payload.encryptedContent.ciphertext, as: UTF8.self)) }
            }
        }
        #expect(await queue.enqueue(payload: push("first"), pairId: ""))
        #expect(await queue.enqueue(payload: push("second"), pairId: ""))
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while sent.withLock({ $0.count }) < 2, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(sent.withLock { $0 } == ["first", "second"])
        await queue.shutdown()
    }

    @Test("Queue bounds reject new pushes without dropping or reordering admitted pushes", arguments: [false, true])
    func boundedQueue(byteLimit: Bool) async {
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let finished = AsyncStream<Void>.makeStream()
        let sent = Mutex<[String]>([])
        let queue = APNsSendQueue(
            maximumPendingCount: byteLimit ? 256 : 2,
            maximumPendingBytes: byteLimit ? 2 : 1_048_576
        ) { payload, _, _ in
            let text = String(decoding: payload.encryptedContent.ciphertext, as: UTF8.self)
            sent.withLock { $0.append(text) }
            if text == "a" {
                entered.continuation.yield()
                for await _ in release.stream {
                    break
                }
            }
            if text == "b" {
                finished.continuation.yield()
            }
        }
        #expect(await queue.enqueue(payload: push("a"), pairId: ""))
        for await _ in entered.stream {
            break
        }
        #expect(await queue.enqueue(payload: push("b"), pairId: ""))
        #expect(await !queue.enqueue(payload: push("c"), pairId: ""))
        #expect(sent.withLock { $0 } == ["a"])
        release.continuation.finish()
        for await _ in finished.stream {
            break
        }
        await queue.shutdown()
        #expect(sent.withLock { $0 } == ["a", "b"])
    }

    @Test("Shutdown cancels the active send, discards pending pushes and refuses new work")
    func shutdown() async {
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let sent = Mutex<[String]>([])
        let cancelled = Mutex(false)
        let queue = APNsSendQueue { payload, _, _ in
            sent.withLock { $0.append(String(decoding: payload.encryptedContent.ciphertext, as: UTF8.self)) }
            entered.continuation.yield()
            for await _ in release.stream {
                break
            }
            cancelled.withLock { $0 = Task.isCancelled }
        }
        #expect(await queue.enqueue(payload: push("active"), pairId: ""))
        for await _ in entered.stream {
            break
        }
        #expect(await queue.enqueue(payload: push("pending"), pairId: ""))
        await queue.shutdown()
        #expect(cancelled.withLock { $0 })
        #expect(await !queue.enqueue(payload: push("late"), pairId: ""))
        #expect(sent.withLock { $0 } == ["active"])
        await queue.shutdown()
    }

    @Test("One waiting device does not block another, while different pairs for the same device keep their order")
    func destinationIsolation() async {
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let otherSent = AsyncStream<Void>.makeStream()
        let finished = AsyncStream<Void>.makeStream()
        let sent = Mutex<[String]>([])
        let queue = APNsSendQueue { payload, pairID, _ in
            let text = String(decoding: payload.encryptedContent.ciphertext, as: UTF8.self)
            if text == "waiting" {
                entered.continuation.yield()
                for await _ in release.stream {
                    break
                }
            }
            sent.withLock { $0.append(pairID) }
            if text == "other" {
                otherSent.continuation.yield()
            }
            if text == "next" {
                finished.continuation.yield()
            }
        }
        #expect(await queue.enqueue(payload: push("waiting"), pairId: "first-pair", destination: "device-a"))
        for await _ in entered.stream {
            break
        }
        #expect(await queue.enqueue(payload: push("next"), pairId: "sibling-pair", destination: "device-a"))
        #expect(await queue.enqueue(payload: push("other"), pairId: "other-pair", destination: "device-b"))
        for await _ in otherSent.stream {
            break
        }
        #expect(sent.withLock { $0 } == ["other-pair"])
        release.continuation.finish()
        for await _ in finished.stream {
            break
        }
        await queue.shutdown()
        #expect(sent.withLock { $0 } == ["other-pair", "first-pair", "sibling-pair"])
    }

    @Test("Active destination workers count against global bounds and shutdown joins all of them")
    func activeWorkersAreBounded() async {
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let canceled = Mutex(0)
        let queue = APNsSendQueue(maximumPendingCount: 2) { _, _, _ in
            entered.continuation.yield()
            for await _ in release.stream {
                break
            }
            if Task.isCancelled {
                canceled.withLock { $0 += 1 }
            }
        }
        #expect(await queue.enqueue(payload: push("a"), pairId: "", destination: "device-a"))
        #expect(await queue.enqueue(payload: push("b"), pairId: "", destination: "device-b"))
        var iterator = entered.stream.makeAsyncIterator()
        _ = await iterator.next()
        _ = await iterator.next()
        #expect(await !queue.enqueue(payload: push("c"), pairId: "", destination: "device-c"))
        await queue.shutdown()
        #expect(canceled.withLock { $0 } == 2)
    }

    @Test("Shutdown cancels both active and queued account bandwidth admissions without sending")
    func shutdownBandwidthWaiters() async {
        let limiter = RelayAccountRateLimiter()
        let entered = AsyncStream<Void>.makeStream()
        let preparing = AsyncStream<Void>.makeStream()
        let canceled = Mutex(0)
        let sent = Mutex(0)
        let queue = APNsSendQueue { _, _, _ in
            preparing.continuation.yield()
            do {
                try await limiter.wait(account: "alice", bytes: 1 << 20) {
                    entered.continuation.yield()
                    return 1
                }
                sent.withLock { $0 += 1 }
            } catch is CancellationError {
                canceled.withLock { $0 += 1 }
            } catch {
                Issue.record("Unexpected bandwidth error: \(error)")
            }
        }
        #expect(await queue.enqueue(payload: push("a"), pairId: "", destination: "device-a"))
        for await _ in entered.stream {
            break
        }
        #expect(await queue.enqueue(payload: push("b"), pairId: "", destination: "device-b"))
        var iterator = preparing.stream.makeAsyncIterator()
        _ = await iterator.next()
        _ = await iterator.next()
        await queue.shutdown()
        #expect(canceled.withLock { $0 } == 2)
        #expect(sent.withLock { $0 } == 0)
    }

    private func push(_ text: String) -> EncryptedPushPayload {
        .init(encryptedContent: .init(ciphertext: Data(text.utf8), senderKeyId: ""), pairId: "")
    }
}
