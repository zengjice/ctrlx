import Clocks
import ConcurrencyExtras
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon

@Suite("KeystrokeDebouncer")
@MainActor
struct KeystrokeDebouncerTests {
    @Test("A rich note paste stays between surrounding typing, including while its images upload")
    func notePasteFIFO() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let content = RoomNoteContent(blocks: [.text("note"), .image(.init(data: Data([1]), format: .png))])
            let sent = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies { $0.continuousClock = clock } operation: {
                let queue = KeystrokeDebouncer(paneId: "%7") { operation in
                    sent.withValue { $0.append(operation) }
                    if case .pasteNote = operation {
                        try? await clock.sleep(for: .seconds(1))
                    }
                    return true
                }
                defer { queue.cancelAll() }
                queue.enqueue([.text("before")])
                queue.enqueueRoomNote(content)
                queue.enqueueImmediately([.enter])
                await Task.megaYield()
                #expect(sent.value == [.keys([.text("before")]), .pasteNote(content)])
                await clock.advance(by: .seconds(1))
                await Task.megaYield()
                #expect(sent.value == [.keys([.text("before")]), .pasteNote(content), .keys([.enter])])
            }
        }
    }

    @Test("Multiline paste follows typing and precedes navigation and Send")
    func pasteFIFO() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let sent = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = clock
            } operation: {
                let queue = KeystrokeDebouncer(paneId: "%7") { op in
                    sent.withValue { $0.append(op) }
                    return true
                }
                defer { queue.cancelAll() }
                queue.enqueue([.text("before")])
                queue.enqueuePasteText("中🙂\r\nsecond\n")
                queue.enqueueRawInput(Data("\u{1b}[C".utf8))
                queue.enqueue([.text("after")])
                queue.enqueueImmediately([.enter])
                await Task.megaYield()
                #expect(sent.value == [
                    .keys([.text("before")]), .pasteText("中🙂\r\nsecond\n"),
                    .rawInput(Data("\u{1b}[C".utf8)), .keys([.text("after")]), .keys([.enter]),
                ])
                await clock.advance(by: .seconds(1))
                await Task.megaYield()
                #expect(sent.value.count == 5)
            }
        }
    }

    @Test("Typing and consecutive pastes wait for the current paste to finish")
    func pasteDoesNotInterleave() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let sent = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = clock
            } operation: {
                let queue = KeystrokeDebouncer(paneId: "%7") { op in
                    sent.withValue { $0.append(op) }
                    if case .pasteText("first\n") = op {
                        try? await clock.sleep(for: .seconds(1))
                    }
                    return true
                }
                defer { queue.cancelAll() }
                queue.enqueuePasteText("")
                queue.enqueuePasteText("first\n")
                queue.enqueuePasteText("second\n")
                queue.enqueueImmediately([.enter])
                await Task.megaYield()
                #expect(sent.value == [.pasteText("first\n")])
                await clock.advance(by: .seconds(1))
                await Task.megaYield()
                #expect(sent.value == [.pasteText("first\n"), .pasteText("second\n"), .keys([.enter])])
            }
        }
    }

    @Test("Question expansion follows buffered typing in the same send queue")
    func questionExpansionFIFO() async {
        await withMainSerialExecutor {
            let sent = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = TestClock()
            } operation: {
                let debouncer = KeystrokeDebouncer(paneId: "%7") { op in
                    sent.withValue { $0.append(op) }
                    return true
                }
                defer { debouncer.cancelAll() }
                debouncer.enqueue([.text("draft")])
                debouncer.enqueueCodexQuestionExpansion(expectedCount: 4, expectedQuestionID: "session:call")
                debouncer.enqueueImmediately([.backspace])
                await Task.megaYield()
                #expect(sent.value == [.keys([.text("draft")]), .expandCodexQuestions(4, questionID: "session:call"), .keys([.backspace])])
            }
        }
    }

    @Test("Question results follow the Host acknowledgement before later keys drain")
    func questionResultFIFO() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            await withDependencies { $0.continuousClock = clock } operation: {
                var events: [String] = []
                let queue = KeystrokeDebouncer(paneId: "%7") { op in
                    if case .expandCodexQuestions = op {
                        try? await clock.sleep(for: .seconds(1))
                        return false
                    }
                    events.append("keys")
                    return true
                }
                defer { queue.cancelAll() }
                queue.enqueueCodexQuestionExpansion(expectedCount: 1) { events.append("result:\($0)") }
                queue.enqueueImmediately([.text("after")])
                await Task.megaYield()
                #expect(events.isEmpty)
                await clock.advance(by: .seconds(1))
                await Task.megaYield()
                #expect(events == ["result:false", "keys"])
            }
        }
    }

    @Test("Cancelling resolves both active and queued question results exactly once")
    func questionResultCancellation() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            await withDependencies { $0.continuousClock = clock } operation: {
                var results: [String] = []
                let queue = KeystrokeDebouncer(paneId: "%7") { _ in
                    try? await clock.sleep(for: .seconds(1))
                    return true
                }
                queue.enqueueCodexQuestionExpansion(expectedCount: 1) { results.append("first:\($0)") }
                queue.enqueueCodexQuestionExpansion(expectedCount: 2) { results.append("second:\($0)") }
                await Task.megaYield()
                queue.cancelAll()
                #expect(results == ["first:false", "second:false"])
                await clock.advance(by: .seconds(2))
                await Task.megaYield()
                #expect(results == ["first:false", "second:false"])
            }
        }
    }

    @Test("Native quote edits, toolbar navigation and subsequent typing share FIFO order")
    func quoteCaretThenToolbar() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let sentOps = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = clock
            } operation: { @MainActor in
                let debouncer = KeystrokeDebouncer(paneId: "%0") { op in
                    sentOps.withValue { $0.append(op) }
                    return true
                }
                defer { debouncer.cancelAll() }
                debouncer.enqueue([.text("“”"), .left, .text("你好")])
                debouncer.enqueue([.right])
                debouncer.enqueue([.text("之后")])
                debouncer.enqueueImmediately([.enter])
                await Task.megaYield()
                #expect(sentOps.value == [
                    .keys([.text("“”"), .left, .text("你好"), .right, .text("之后")]),
                    .keys([.enter]),
                ])
            }
        }
    }

    @Test("The batch deadline does not slide when more keys arrive")
    func boundedBatchWindow() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let sentOps = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = clock
            } operation: { @MainActor in
                let debouncer = KeystrokeDebouncer(
                    paneId: "%0",
                    debounceInterval: .milliseconds(30)
                ) { op in
                    sentOps.withValue { $0.append(op) }
                    return true
                }
                debouncer.enqueue([.text("a")])
                // A second key joins the existing batch without moving the
                // first key's deadline.
                await clock.advance(by: .milliseconds(20))
                debouncer.enqueue([.text("b")])
                #expect(sentOps.value.isEmpty)

                await clock.advance(by: .milliseconds(9))
                await Task.megaYield()
                #expect(sentOps.value.isEmpty)

                // The original 30 ms deadline flushes both keys. A sliding
                // debounce would still be waiting for the second key's deadline.
                await clock.advance(by: .milliseconds(1))
                await Task.megaYield()
                #expect(sentOps.value == [.keys([.text("a"), .text("b")])])
            }
        }
    }

    @Test("Continuous typing flushes while input is still arriving")
    func continuousTypingStillFlushes() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let sentOps = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = clock
            } operation: { @MainActor in
                let debouncer = KeystrokeDebouncer(
                    paneId: "%0",
                    debounceInterval: .milliseconds(30)
                ) { op in
                    sentOps.withValue { $0.append(op) }
                    return true
                }

                debouncer.enqueue([.text("a")])
                await clock.advance(by: .milliseconds(10))
                debouncer.enqueue([.text("b")])
                await clock.advance(by: .milliseconds(10))
                debouncer.enqueue([.text("c")])
                await clock.advance(by: .milliseconds(10))
                await Task.megaYield()

                #expect(sentOps.value == [.keys([.text("a"), .text("b"), .text("c")])])

                debouncer.enqueue([.text("d")])
                await clock.advance(by: .milliseconds(30))
                await Task.megaYield()
                #expect(sentOps.value == [
                    .keys([.text("a"), .text("b"), .text("c")]),
                    .keys([.text("d")]),
                ])
            }
        }
    }

    @Test("Keys spaced beyond the debounce window flush as separate sends")
    func separateSendsAcrossWindow() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let sentOps = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = clock
            } operation: { @MainActor in
                let debouncer = KeystrokeDebouncer(
                    paneId: "%0",
                    debounceInterval: .milliseconds(30)
                ) { op in
                    sentOps.withValue { $0.append(op) }
                    return true
                }
                debouncer.enqueue([.text("a")])
                // First batch flushes after the window.
                await clock.advance(by: .milliseconds(40))
                await Task.megaYield()
                #expect(sentOps.value == [.keys([.text("a")])])

                // Second enqueue starts a fresh batch; it must not be merged
                // with the first.
                debouncer.enqueue([.text("b")])
                await clock.advance(by: .milliseconds(40))
                await Task.megaYield()
                #expect(sentOps.value == [
                    .keys([.text("a")]),
                    .keys([.text("b")]),
                ])
            }
        }
    }

    @Test("Raw input flushes any buffered keys before sending the raw bytes")
    func rawInputFlushesPendingKeys() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let sentOps = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = clock
            } operation: { @MainActor in
                let debouncer = KeystrokeDebouncer(
                    paneId: "%0",
                    debounceInterval: .milliseconds(30)
                ) { op in
                    sentOps.withValue { $0.append(op) }
                    return true
                }
                debouncer.enqueue([.text("x")])
                // Raw input arrives before the debounce window expires —
                // pending keys must be flushed immediately, raw bytes follow.
                debouncer.enqueueRawInput(Data([0x1B, 0x5B, 0x41]))
                await Task.megaYield()
                #expect(sentOps.value == [
                    .keys([.text("x")]),
                    .rawInput(Data([0x1B, 0x5B, 0x41])),
                ])

                // The cancelled flush timer must not fire after the window.
                await clock.advance(by: .seconds(1))
                await Task.megaYield()
                #expect(sentOps.value.count == 2)
            }
        }
    }

    @Test("Immediate batches bypass the timer and preserve pending-key order")
    func immediateBatchBypassesTimer() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let sentOps = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = clock
            } operation: { @MainActor in
                let debouncer = KeystrokeDebouncer(
                    paneId: "%0",
                    debounceInterval: .seconds(1)
                ) { op in
                    sentOps.withValue { $0.append(op) }
                    return true
                }

                debouncer.enqueue([.text("pending")])
                debouncer.enqueueImmediately([.text("now")])
                await Task.megaYield()

                #expect(sentOps.value == [
                    .keys([.text("pending")]),
                    .keys([.text("now")]),
                ])

                // The cancelled timer must not emit a duplicate batch later.
                await clock.advance(by: .seconds(2))
                await Task.megaYield()
                #expect(sentOps.value.count == 2)
            }
        }
    }

    @Test("Immediate command preserves its host-side pause and Return without another send")
    func immediateCommandPreservesSubmission() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let sentOps = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = clock
            } operation: { @MainActor in
                let debouncer = KeystrokeDebouncer(
                    paneId: "%0",
                    debounceInterval: .seconds(1)
                ) { op in
                    sentOps.withValue { $0.append(op) }
                    return true
                }
                let command: [TmuxKey] = [.text("/model"), .delay(200), .enter]
                debouncer.enqueue([.left])
                debouncer.enqueueImmediately(command)
                debouncer.enqueue([.down])
                await Task.megaYield()

                // No local clock advance or second Send tap is needed. The host
                // receives the whole submission, including its timing boundary.
                #expect(sentOps.value == [.keys([.left]), .keys(command)])

                await clock.advance(by: .seconds(2))
                await Task.megaYield()
                #expect(sentOps.value == [.keys([.left]), .keys(command), .keys([.down])])
                debouncer.cancelAll()
            }
        }
    }

    @Test("A cancelled sender restarts for the next immediate batch")
    func restartsAfterCancellation() async {
        await withMainSerialExecutor {
            let sentOps = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            let debouncer = KeystrokeDebouncer(paneId: "%0") { op in
                sentOps.withValue { $0.append(op) }
                return true
            }

            debouncer.cancelAll()
            debouncer.enqueueImmediately([.text("current")])
            await Task.megaYield()

            #expect(sentOps.value == [.keys([.text("current")])])
        }
    }

    @Test("cancelAll drops pending keys without sending")
    func cancelAllDropsPending() async {
        await withMainSerialExecutor {
            let clock = TestClock()
            let sentOps = LockIsolated<[KeystrokeDebouncer.SendOp]>([])
            await withDependencies {
                $0.continuousClock = clock
            } operation: { @MainActor in
                let debouncer = KeystrokeDebouncer(
                    paneId: "%0",
                    debounceInterval: .milliseconds(30)
                ) { op in
                    sentOps.withValue { $0.append(op) }
                    return true
                }
                debouncer.enqueue([.text("a")])
                debouncer.cancelAll()
                // Crossing the deadline after cancelAll must not emit anything.
                await clock.advance(by: .seconds(1))
                await Task.megaYield()
                #expect(sentOps.value.isEmpty)
            }
        }
    }
}
