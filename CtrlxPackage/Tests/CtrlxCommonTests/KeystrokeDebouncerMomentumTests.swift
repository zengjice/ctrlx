import Clocks
import ConcurrencyExtras
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon

@Suite("KeystrokeDebouncer inertial scroll control", .serialized)
@MainActor
struct KeystrokeDebouncerMomentumTests {
    @Test("Queued momentum scroll packets obey maxQueued backlog cap by dropping oldest stale ticks")
    func momentumBacklogCap() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let sent = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = clock
            } operation: {
                let queue = KeystrokeDebouncer(paneId: "%7") { op in
                    sent.withValue { $0.append(op) }
                    try? await clock.sleep(for: .milliseconds(50))
                    return true
                }
                defer { queue.cancelAll() }

                // First packet starts draining immediately; next 5 queue up while in flight.
                queue.enqueueMomentumScrollInput(Data("tick-0".utf8), maxQueued: 2)
                await Task.megaYield()
                #expect(sent.value == [.rawInput(Data("tick-0".utf8))])

                for index in 1..<6 {
                    queue.enqueueMomentumScrollInput(Data("tick-\(index)".utf8), maxQueued: 2)
                }

                // Only the latest 2 queued ticks (tick-4 and tick-5) survive the cap.
                await clock.advance(by: .milliseconds(250))
                await Task.megaYield()
                #expect(sent.value == [
                    .rawInput(Data("tick-0".utf8)),
                    .rawInput(Data("tick-4".utf8)),
                    .rawInput(Data("tick-5".utf8)),
                ])
            }
        }
    }

    @Test("Cancelling momentum scroll drops queued coast ticks without reordering keys or pastes")
    func cancelMomentumPreservesKeysAndPasteFIFO() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let sent = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = clock
            } operation: {
                let queue = KeystrokeDebouncer(paneId: "%7") { op in
                    sent.withValue { $0.append(op) }
                    try? await clock.sleep(for: .milliseconds(50))
                    return true
                }
                defer { queue.cancelAll() }

                queue.enqueueMomentumScrollInput(Data("in-flight".utf8), maxQueued: 3)
                await Task.megaYield()
                queue.enqueueMomentumScrollInput(Data("stale-1".utf8), maxQueued: 3)
                queue.enqueueMomentumScrollInput(Data("stale-2".utf8), maxQueued: 3)
                queue.cancelPendingMomentumScroll()
                queue.enqueueImmediately([.text("abc")])
                queue.enqueuePasteText("line1\nline2")
                queue.enqueueImmediately([.enter])

                await clock.advance(by: .milliseconds(300))
                await Task.megaYield()
                #expect(sent.value == [
                    .rawInput(Data("in-flight".utf8)),
                    .keys([.text("abc")]),
                    .pasteText("line1\nline2"),
                    .keys([.enter]),
                ])
            }
        }
    }

    @Test("Typing or pasting automatically cancels any unsent momentum scroll backlog")
    func userInputAutoCancelsMomentumBacklog() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let sent = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = clock
            } operation: {
                let queue = KeystrokeDebouncer(paneId: "%7", debounceInterval: .milliseconds(10)) { op in
                    sent.withValue { $0.append(op) }
                    try? await clock.sleep(for: .milliseconds(50))
                    return true
                }
                defer { queue.cancelAll() }

                queue.enqueueMomentumScrollInput(Data("s0".utf8), maxQueued: 3)
                await Task.megaYield()
                queue.enqueueMomentumScrollInput(Data("s1".utf8), maxQueued: 3)
                queue.enqueueMomentumScrollInput(Data("s2".utf8), maxQueued: 3)
                // Enqueueing a keystroke must immediately prune queued momentum packets.
                queue.enqueue([.text("x")])

                await clock.advance(by: .milliseconds(200))
                await Task.megaYield()
                #expect(sent.value == [
                    .rawInput(Data("s0".utf8)),
                    .keys([.text("x")]),
                ])
            }
        }
    }

    @Test("Dequeue-time gate drops queued momentum packets after backgrounding while preserving key and paste FIFO")
    func dequeueGateDropsStaleMomentumWithoutAffectingKeysOrPaste() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let sent = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = clock
            } operation: {
                let allowMomentum = LockIsolated(true)
                let queue = KeystrokeDebouncer(paneId: "%7") { op in
                    sent.withValue { $0.append(op) }
                    try? await clock.sleep(for: .milliseconds(50))
                    return true
                }
                queue.shouldSendMomentumScroll = { allowMomentum.value }
                defer { queue.cancelAll() }

                queue.enqueueMomentumScrollInput(Data("m0".utf8), maxQueued: 3)
                await Task.megaYield()
                queue.enqueueMomentumScrollInput(Data("m1".utf8), maxQueued: 3)
                queue.enqueueMomentumScrollInput(Data("m2".utf8), maxQueued: 3)

                // App goes inactive / target becomes ineligible before m1/m2 dequeue.
                allowMomentum.setValue(false)
                queue.enqueueImmediately([.text("hi")])
                queue.enqueuePasteText("pasted")
                // Even if another frame arrives after a cancel while scene remains inactive, dequeue gate drops it.
                queue.cancelPendingMomentumScroll()
                queue.enqueueMomentumScrollInput(Data("post-inactive-frame".utf8), maxQueued: 3)

                await clock.advance(by: .milliseconds(250))
                await Task.megaYield()
                #expect(sent.value == [
                    .rawInput(Data("m0".utf8)),
                    .keys([.text("hi")]),
                    .pasteText("pasted"),
                ])
            }
        }
    }

    @Test("Dequeue-time gate drops queued momentum packets solely on eligibility change without keys, paste, or explicit cancel")
    func dequeueGateAloneDropsQueuedMomentum() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let sent = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = clock
            } operation: {
                let allowMomentum = LockIsolated(true)
                let queue = KeystrokeDebouncer(paneId: "%7") { op in
                    sent.withValue { $0.append(op) }
                    try? await clock.sleep(for: .milliseconds(50))
                    return true
                }
                queue.shouldSendMomentumScroll = { allowMomentum.value }
                defer { queue.cancelAll() }

                queue.enqueueMomentumScrollInput(Data("m0".utf8), maxQueued: 3)
                await Task.megaYield()
                queue.enqueueMomentumScrollInput(Data("m1".utf8), maxQueued: 3)
                queue.enqueueMomentumScrollInput(Data("m2".utf8), maxQueued: 3)

                // Flip ONLY the dequeue eligibility gate — no keystrokes, no paste, no explicit cancel.
                allowMomentum.setValue(false)

                await clock.advance(by: .milliseconds(250))
                await Task.megaYield()
                #expect(sent.value == [.rawInput(Data("m0".utf8))])
            }
        }
    }
}
