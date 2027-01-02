import CtrlxCore
import Foundation
import Testing

@Suite("Terminal feed coalescer")
@MainActor
struct TerminalFeedCoalescerTests {
    @Test("Adjacent chunks are combined before feed")
    func combinesAdjacentChunks() {
        var deliveries: [Data] = []
        let coalescer = TerminalFeedCoalescer(id: "test") { deliveries.append($0) }

        coalescer.enqueue(Data("abc".utf8))
        coalescer.enqueue(Data("def".utf8))
        coalescer.flushPendingNow()

        #expect(deliveries == [Data("abcdef".utf8)])
        #expect(coalescer.queuedBytes == 0)
    }

    @Test("Large pending output yields bounded feed calls")
    func boundedFeedCalls() {
        var deliveries: [Data] = []
        let coalescer = TerminalFeedCoalescer(
            id: "test",
            maximumFeedBytes: 4
        ) { deliveries.append($0) }

        coalescer.enqueue(Data("abcdefghij".utf8))
        coalescer.flushPendingNow()

        #expect(deliveries.map(\.count) == [4, 4, 2])
        let combined = deliveries.reduce(into: Data()) { $0.append($1) }
        #expect(combined == Data("abcdefghij".utf8))
    }

    @Test("Pending input switches terminal feed to smaller batches")
    func prioritizesInputWithSmallerBatches() {
        var deliveries: [Data] = []
        let inputIsPending = true
        let coalescer = TerminalFeedCoalescer(
            id: "test",
            maximumFeedBytes: 8,
            prioritizedFeedBytes: 3,
            shouldPrioritizeInput: { inputIsPending }
        ) { deliveries.append($0) }

        coalescer.enqueue(Data("abcdefgh".utf8))
        coalescer.flushPendingNow()

        #expect(deliveries.map(\.count) == [3, 3, 2])
        let combined = deliveries.reduce(into: Data()) { $0.append($1) }
        #expect(combined == Data("abcdefgh".utf8))
    }

    @Test("Feed batch size reacts between deliveries")
    func dynamicallyPrioritizesInput() {
        var deliveries: [Data] = []
        var inputIsPending = false
        let coalescer = TerminalFeedCoalescer(
            id: "test",
            maximumFeedBytes: 8,
            prioritizedFeedBytes: 3,
            shouldPrioritizeInput: { inputIsPending }
        ) { data in
            deliveries.append(data)
            inputIsPending = true
        }

        coalescer.enqueue(Data("abcdefghijkl".utf8))
        coalescer.flushPendingNow()

        #expect(deliveries.map(\.count) == [8, 3, 1])
        let combined = deliveries.reduce(into: Data()) { $0.append($1) }
        #expect(combined == Data("abcdefghijkl".utf8))
    }

    @Test("Snapshot replacement discards obsolete increments")
    func snapshotReplacement() {
        var events: [String] = []
        let coalescer = TerminalFeedCoalescer(id: "test") { data in
            events.append(String(decoding: data, as: UTF8.self))
        }

        coalescer.enqueue(Data("stale".utf8))
        coalescer.replace(with: Data("snapshot".utf8)) {
            events.append("reset")
        }

        #expect(events == ["reset", "snapshot"])
        #expect(coalescer.queuedBytes == 0)
    }

    @MainActor
    final private class SleepProbe {
        var now = ContinuousClock.now
        var inputPending = false
        var enteredSleep = false
        var sleepCancelled = false
        var sleepRequests: [Duration] = []
        var deliveries: [Data] = []
    }

    @Test("Initial and small idle bursts deliver immediately without frame waits")
    func initialAndSmallBurstsSkipFrameWait() async {
        let probe = SleepProbe()
        let coalescer = TerminalFeedCoalescer(
            id: "test-small",
            maximumFeedBytes: 8_192,
            prioritizedFeedBytes: 4_096,
            maximumTurnDuration: .milliseconds(2),
            minimumFlushInterval: .milliseconds(16),
            earlyDrainByteThreshold: 256 * 1_024,
            now: { probe.now },
            sleep: { duration in
                probe.sleepRequests.append(duration)
                probe.now = probe.now.advanced(by: duration)
            }
        ) { data in
            probe.deliveries.append(data)
        }

        coalescer.enqueue(Data("a".utf8))
        for _ in 0..<20 where coalescer.queuedBytes > 0 {
            await Task.yield()
        }
        probe.now = probe.now.advanced(by: .milliseconds(3))
        coalescer.enqueue(Data("bc".utf8))
        for _ in 0..<20 where coalescer.queuedBytes > 0 {
            await Task.yield()
        }

        #expect(probe.sleepRequests.isEmpty)
        #expect(probe.deliveries == [Data("a".utf8), Data("bc".utf8)])
        #expect(coalescer.queuedBytes == 0)
    }

    @Test("Bulk streaming paces at 16ms intervals after time slice expires and preserves FIFO order")
    func bulkStreamingPacesAtFrameInterval() async {
        let probe = SleepProbe()
        let coalescer = TerminalFeedCoalescer(
            id: "test-bulk",
            maximumFeedBytes: 4_096,
            prioritizedFeedBytes: 1_024,
            maximumTurnDuration: .milliseconds(2),
            minimumFlushInterval: .milliseconds(16),
            earlyDrainByteThreshold: 256 * 1_024,
            now: { probe.now },
            sleep: { duration in
                probe.sleepRequests.append(duration)
                probe.now = probe.now.advanced(by: duration)
            }
        ) { data in
            probe.deliveries.append(data)
            // Simulate a 2 ms SwiftTerm feed turn.
            probe.now = probe.now.advanced(by: .milliseconds(2))
        }

        let payload = Data((0..<10_000).map { UInt8($0 & 0xFF) })
        coalescer.enqueue(payload)

        for _ in 0..<20 where coalescer.queuedBytes > 0 {
            await Task.yield()
        }

        #expect(coalescer.queuedBytes == 0)
        #expect(probe.deliveries.map(\.count) == [4_096, 4_096, 1_808])
        let combined = probe.deliveries.reduce(into: Data()) { $0.append($1) }
        #expect(combined == payload)
        #expect(probe.sleepRequests == [.milliseconds(14), .milliseconds(14)])
    }

    @Test("Pending input wakes a sleeping frame wait immediately and switches to prioritized batch size")
    func inputWakesSleepingFrameWait() async {
        let probe = SleepProbe()
        let coalescer = TerminalFeedCoalescer(
            id: "test-input-wake",
            maximumFeedBytes: 4_096,
            prioritizedFeedBytes: 1_024,
            maximumTurnDuration: .milliseconds(2),
            minimumFlushInterval: .milliseconds(16),
            earlyDrainByteThreshold: 256 * 1_024,
            shouldPrioritizeInput: { probe.inputPending },
            now: { probe.now },
            sleep: { _ in
                probe.enteredSleep = true
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch is CancellationError {
                    probe.sleepCancelled = true
                    throw CancellationError()
                }
            }
        ) { data in
            probe.deliveries.append(data)
            probe.now = probe.now.advanced(by: .milliseconds(2))
        }

        let payload = Data((0..<6_144).map { UInt8($0 & 0xFF) })
        coalescer.enqueue(payload)

        for _ in 0..<40 where !probe.enteredSleep {
            await Task.yield()
        }
        #expect(probe.enteredSleep)
        #expect(probe.deliveries.map(\.count) == [4_096])

        // User presses a key while coalescer is sleeping in the 14 ms frame wait.
        probe.inputPending = true
        coalescer.wakeForPendingInput()

        for _ in 0..<40 where coalescer.queuedBytes > 0 {
            await Task.yield()
        }

        #expect(probe.sleepCancelled)
        #expect(coalescer.queuedBytes == 0)
        #expect(probe.deliveries.map(\.count) == [4_096, 1_024, 1_024])
        let combined = probe.deliveries.reduce(into: Data()) { $0.append($1) }
        #expect(combined == payload)
    }

    @Test("Backlog approaching threshold wakes a sleeping frame wait and drains early in bounded batches")
    func backlogWakesSleepingFrameWait() async {
        let probe = SleepProbe()
        let coalescer = TerminalFeedCoalescer(
            id: "test-backlog-wake",
            maximumFeedBytes: 4_096,
            prioritizedFeedBytes: 1_024,
            maximumTurnDuration: .milliseconds(2),
            minimumFlushInterval: .milliseconds(16),
            earlyDrainByteThreshold: 8_192,
            now: { probe.now },
            sleep: { _ in
                probe.enteredSleep = true
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch is CancellationError {
                    probe.sleepCancelled = true
                    throw CancellationError()
                }
            }
        ) { data in
            probe.deliveries.append(data)
            probe.now = probe.now.advanced(by: .milliseconds(2))
        }

        let first = Data(repeating: 0x41, count: 6_000)
        // After batch 1 (4_096), 1_904 bytes remain; adding 12_000 pushes backlog to 13_904 (>= 8_192)
        // so two consecutive 4 KiB early-drain batches run before backlog drops below 8 KiB.
        let surge = Data(repeating: 0x42, count: 12_000)
        coalescer.enqueue(first)

        for _ in 0..<40 where !probe.enteredSleep {
            await Task.yield()
        }
        #expect(probe.enteredSleep)
        #expect(probe.deliveries.map(\.count) == [4_096])

        // Surge pushes queued bytes over the 8 KiB early-drain threshold.
        coalescer.enqueue(surge)

        for _ in 0..<40 where probe.deliveries.count < 3 {
            await Task.yield()
        }
        #expect(probe.sleepCancelled)
        // Early drain continues in bounded 4 KiB batches until below threshold.
        #expect(probe.deliveries.prefix(3).map(\.count) == [4_096, 4_096, 4_096])

        // Finish remaining bytes cleanly via flushPendingNow to verify exact FIFO order.
        coalescer.flushPendingNow()
        #expect(coalescer.queuedBytes == 0)
        let combined = probe.deliveries.reduce(into: Data()) { $0.append($1) }
        #expect(combined == first + surge)
    }

    @Test("R03: Post-acknowledgment echo skips frame wait after recent bulk output or in-flight bulk output")
    func postAckEchoSkipsFrameWait() async {
        let probe = SleepProbe()
        let coalescer = TerminalFeedCoalescer(
            id: "test-r03-echo",
            maximumFeedBytes: 4_096,
            prioritizedFeedBytes: 1_024,
            maximumTurnDuration: .milliseconds(2),
            minimumFlushInterval: .milliseconds(16),
            earlyDrainByteThreshold: 256 * 1_024,
            shouldPrioritizeInput: { probe.inputPending },
            now: { probe.now },
            sleep: { duration in
                probe.sleepRequests.append(duration)
                probe.now = probe.now.advanced(by: duration)
            }
        ) { data in
            probe.deliveries.append(data)
        }

        // 0 ms: 4 KiB bulk arrives and drains, setting the 16 ms frame deadline.
        let bulk = Data(repeating: 0x41, count: 4_096)
        coalescer.enqueue(bulk)
        for _ in 0..<20 where coalescer.queuedBytes > 0 {
            await Task.yield()
        }
        #expect(coalescer.queuedBytes == 0)
        #expect(probe.sleepRequests.isEmpty)

        // 2 ms: User presses a key and wakes the coalescer.
        probe.now = probe.now.advanced(by: .milliseconds(2))
        probe.inputPending = true
        coalescer.wakeForPendingInput()

        // 3 ms: tmux acknowledges send-keys and clears pending input flag.
        probe.now = probe.now.advanced(by: .milliseconds(1))
        probe.inputPending = false

        // 4 ms: Single-byte echo arrives -> must deliver immediately with zero frame sleep.
        probe.now = probe.now.advanced(by: .milliseconds(1))
        let echo1 = Data("x".utf8)
        coalescer.enqueue(echo1)
        for _ in 0..<20 where coalescer.queuedBytes > 0 {
            await Task.yield()
        }
        #expect(probe.sleepRequests.isEmpty)
        #expect(probe.deliveries == [bulk, echo1])

        // Also cover bulk output arriving *during* in-flight input before ack, followed by echo.
        probe.now = probe.now.advanced(by: .milliseconds(1))
        probe.inputPending = true
        coalescer.wakeForPendingInput()
        let midBulk = Data(repeating: 0x42, count: 2_048)
        coalescer.enqueue(midBulk)
        for _ in 0..<20 where coalescer.queuedBytes > 0 {
            await Task.yield()
        }
        probe.now = probe.now.advanced(by: .milliseconds(1))
        probe.inputPending = false
        probe.now = probe.now.advanced(by: .milliseconds(1))
        let echo2 = Data("y".utf8)
        coalescer.enqueue(echo2)
        for _ in 0..<20 where coalescer.queuedBytes > 0 {
            await Task.yield()
        }
        #expect(probe.sleepRequests.isEmpty)
        let combined = probe.deliveries.reduce(into: Data()) { $0.append($1) }
        #expect(combined == bulk + echo1 + midBulk + echo2)
    }

    @Test("R04: Large initial snapshot drains in MainActor slices without frame sleeps, respects cancellation, and preserves FIFO with live increments")
    func slicedInitialSnapshotDrainCancellationAndFIFO() async {
        let probe = SleepProbe()
        var interleavedMainActorTicks = 0
        let coalescer = TerminalFeedCoalescer(
            id: "test-r04-slices",
            maximumFeedBytes: 8_192,
            prioritizedFeedBytes: 4_096,
            maximumTurnDuration: .milliseconds(2),
            minimumFlushInterval: .milliseconds(16),
            earlyDrainByteThreshold: 256 * 1_024,
            now: { probe.now },
            sleep: { duration in
                probe.sleepRequests.append(duration)
                probe.now = probe.now.advanced(by: duration)
            }
        ) { data in
            probe.deliveries.append(data)
            // Each 8 KiB slice consumes the full 2 ms MainActor turn budget.
            probe.now = probe.now.advanced(by: .milliseconds(2))
        }

        // 1. 24 KiB initial snapshot drains in 3 bounded slices while yielding to MainActor between slices.
        let snapshot = Data((0..<24_576).map { UInt8($0 & 0xFF) })
        coalescer.enqueue(snapshot)
        let interleavedTask = Task { @MainActor in
            while coalescer.queuedBytes > 0 {
                interleavedMainActorTicks += 1
                await Task.yield()
            }
        }
        await coalescer.drainPendingInSlices()
        await interleavedTask.value

        #expect(coalescer.queuedBytes == 0)
        #expect(probe.sleepRequests.isEmpty)
        #expect(probe.deliveries.map(\.count) == [8_192, 8_192, 8_192])
        #expect(interleavedMainActorTicks >= 2)

        // Subsequent live increment arrives right after snapshot in strict FIFO order without frame wait.
        let liveTail = Data("live-after-snapshot".utf8)
        coalescer.enqueue(liveTail)
        for _ in 0..<20 where coalescer.queuedBytes > 0 {
            await Task.yield()
        }
        #expect(probe.sleepRequests.isEmpty)
        let combined = probe.deliveries.reduce(into: Data()) { $0.append($1) }
        #expect(combined == snapshot + liveTail)

        // 2. Watermark drain stops at pre-boundary bytes while concurrent live bytes drain afterward in FIFO order.
        probe.deliveries.removeAll()
        let beforeBoundary = Data(repeating: 0x41, count: 16_384)
        let afterBoundary = Data("after-mouse-mode".utf8)
        var events: [String] = []
        let boundaryCoalescer = TerminalFeedCoalescer(
            id: "test-r04-boundary",
            maximumFeedBytes: 8_192,
            prioritizedFeedBytes: 4_096,
            maximumTurnDuration: .milliseconds(2),
            minimumFlushInterval: .milliseconds(16),
            earlyDrainByteThreshold: 256 * 1_024,
            now: { probe.now },
            sleep: { duration in
                probe.sleepRequests.append(duration)
                probe.now = probe.now.advanced(by: duration)
            }
        ) { data in
            events.append("feed:\(data.count)")
            probe.now = probe.now.advanced(by: .milliseconds(2))
        }
        boundaryCoalescer.enqueue(beforeBoundary)
        let watermark = boundaryCoalescer.queuedBytes
        let concurrentEnqueue = Task { @MainActor in
            boundaryCoalescer.enqueue(afterBoundary)
        }
        await boundaryCoalescer.drainPendingInSlices(maxBytes: watermark)
        await concurrentEnqueue.value
        events.append("mouse-mode")
        for _ in 0..<20 where boundaryCoalescer.queuedBytes > 0 {
            await Task.yield()
        }
        #expect(events == ["feed:8192", "feed:8192", "mouse-mode", "feed:\(afterBoundary.count)"])

        // 3. Cancellation mid-drain halts further slices cleanly.
        var cancelledDeliveries = 0
        var cancelTarget: Task<Bool, Never>?
        let cancelCoalescer = TerminalFeedCoalescer(
            id: "test-r04-cancel",
            maximumFeedBytes: 8_192,
            prioritizedFeedBytes: 4_096,
            maximumTurnDuration: .milliseconds(2),
            minimumFlushInterval: .milliseconds(16),
            earlyDrainByteThreshold: 256 * 1_024,
            now: { probe.now }
        ) { _ in
            cancelledDeliveries += 1
            probe.now = probe.now.advanced(by: .milliseconds(2))
            if cancelledDeliveries == 1 {
                cancelTarget?.cancel()
            }
        }
        cancelCoalescer.enqueue(Data(repeating: 0x43, count: 24_576))
        let task = Task { @MainActor in
            await cancelCoalescer.drainPendingInSlices()
        }
        cancelTarget = task
        let drainedToCompletion = await task.value
        #expect(!drainedToCompletion)
        #expect(cancelledDeliveries == 1)
        cancelCoalescer.discardPending()
        #expect(cancelCoalescer.queuedBytes == 0)
    }

    @Test("R06: Slow single feed exceeding 16ms frame interval yields without requesting an extra full-frame sleep")
    func slowFeedExceedingFrameIntervalSkipsExtraSleep() async {
        let probe = SleepProbe()
        let coalescer = TerminalFeedCoalescer(
            id: "test-r06-slow",
            maximumFeedBytes: 4_096,
            prioritizedFeedBytes: 1_024,
            maximumTurnDuration: .milliseconds(2),
            minimumFlushInterval: .milliseconds(16),
            earlyDrainByteThreshold: 256 * 1_024,
            now: { probe.now },
            sleep: { duration in
                probe.sleepRequests.append(duration)
                probe.now = probe.now.advanced(by: duration)
            }
        ) { data in
            probe.deliveries.append(data)
            // First batch takes 20 ms (> 16 ms frame interval); remaining batch takes 2 ms.
            let elapsed: Duration = probe.deliveries.count == 1 ? .milliseconds(20) : .milliseconds(2)
            probe.now = probe.now.advanced(by: elapsed)
        }

        let payload = Data((0..<7_000).map { UInt8($0 & 0xFF) })
        coalescer.enqueue(payload)

        for _ in 0..<20 where coalescer.queuedBytes > 0 {
            await Task.yield()
        }

        #expect(coalescer.queuedBytes == 0)
        #expect(probe.sleepRequests.isEmpty)
        #expect(probe.deliveries.map(\.count) == [4_096, 2_904])
        let combined = probe.deliveries.reduce(into: Data()) { $0.append($1) }
        #expect(combined == payload)
    }

    @Test("R04 (Round 2): Resync interrupting sliced drain mid-yield releases ownership so post-resync increments never strand")
    func resyncDuringSlicedDrainDoesNotStrandPostResyncIncrements() async {
        let probe = SleepProbe()
        var events: [String] = []
        var coalescerRef: TerminalFeedCoalescer?
        var didInterrupt = false
        let postResync = Data("post-resync-delta".utf8)
        let snapshot = Data("fresh-snapshot".utf8)

        let coalescer = TerminalFeedCoalescer(
            id: "test-r04-resync-interrupt",
            maximumFeedBytes: 8_192,
            prioritizedFeedBytes: 4_096,
            maximumTurnDuration: .milliseconds(2),
            minimumFlushInterval: .milliseconds(16),
            earlyDrainByteThreshold: 256 * 1_024,
            now: { probe.now },
            sleep: { duration in
                probe.sleepRequests.append(duration)
                probe.now = probe.now.advanced(by: duration)
            }
        ) { data in
            events.append("feed:\(data.count):\(String(bytes: data.prefix(17), encoding: .utf8) ?? "")")
            probe.now = probe.now.advanced(by: .milliseconds(2))
        }
        coalescerRef = coalescer

        // 1. Enqueue 24 KiB so sliced drain runs batch 1 (8 KiB) and suspends at Task.yield().
        coalescer.enqueue(Data(repeating: 0x41, count: 24_576))
        let oldDrainTask = Task { @MainActor in
            await coalescer.drainPendingInSlices()
        }

        // 2. As soon as batch 1 completes and yields, simulate PaneStreamManager resync:
        //    replace() with snapshot, then immediately enqueue the last post-resync delta.
        let interruptTask = Task { @MainActor in
            while events.isEmpty {
                await Task.yield()
            }
            didInterrupt = true
            coalescerRef?.replace(with: snapshot) {
                events.append("reset")
            }
            coalescerRef?.enqueue(postResync)
        }

        let oldDrained = await oldDrainTask.value
        await interruptTask.value

        #expect(didInterrupt)
        #expect(!oldDrained)

        // 3. Without any subsequent output arriving, postResync MUST drain cleanly on its own.
        for _ in 0..<40 where coalescer.queuedBytes > 0 {
            await Task.yield()
        }

        #expect(coalescer.queuedBytes == 0)
        #expect(events == [
            "feed:8192:\(String(repeating: "A", count: 17))",
            "reset",
            "feed:\(snapshot.count):fresh-snapshot",
            "feed:\(postResync.count):post-resync-delta",
        ])
    }

    @Test("R04 (Round 3): Synchronous flushPendingNow during sliced drain returns true under same state while later replace still returns false")
    func flushPendingNowDuringSlicedDrainPreservesCompletionSemantics() async {
        let probe = SleepProbe()
        var coalescerRef: TerminalFeedCoalescer?
        var flushed = false
        let initial = Data(repeating: 0x42, count: 24_576)
        let trailing = Data("live-after-resize".utf8)

        let coalescer = TerminalFeedCoalescer(
            id: "test-r04-resize-flush",
            maximumFeedBytes: 8_192,
            prioritizedFeedBytes: 4_096,
            maximumTurnDuration: .milliseconds(2),
            minimumFlushInterval: .milliseconds(16),
            earlyDrainByteThreshold: 256 * 1_024,
            now: { probe.now },
            sleep: { duration in
                probe.sleepRequests.append(duration)
                probe.now = probe.now.advanced(by: duration)
            }
        ) { data in
            probe.deliveries.append(data)
            probe.now = probe.now.advanced(by: .milliseconds(2))
        }
        coalescerRef = coalescer

        coalescer.enqueue(initial)
        let drainTask = Task { @MainActor in
            await coalescer.drainPendingInSlices()
        }
        let resizeTask = Task { @MainActor in
            while probe.deliveries.isEmpty {
                await Task.yield()
            }
            flushed = true
            coalescerRef?.flushPendingNow()
        }

        let drained = await drainTask.value
        await resizeTask.value

        #expect(flushed)
        #expect(drained)
        #expect(coalescer.queuedBytes == 0)

        coalescer.enqueue(trailing)
        for _ in 0..<20 where coalescer.queuedBytes > 0 {
            await Task.yield()
        }
        let combined = probe.deliveries.reduce(into: Data()) { $0.append($1) }
        #expect(combined == initial + trailing)

        // Preserved path: flush followed by replace() before yield resumes still invalidates drain.
        probe.deliveries.removeAll()
        coalescer.enqueue(initial)
        let invalidatedDrain = Task { @MainActor in
            await coalescer.drainPendingInSlices()
        }
        let replaceAfterFlush = Task { @MainActor in
            while probe.deliveries.isEmpty {
                await Task.yield()
            }
            coalescerRef?.flushPendingNow()
            coalescerRef?.replace(with: Data("new-epoch".utf8)) { }
        }
        let invalidatedResult = await invalidatedDrain.value
        await replaceAfterFlush.value
        #expect(!invalidatedResult)
    }
}
