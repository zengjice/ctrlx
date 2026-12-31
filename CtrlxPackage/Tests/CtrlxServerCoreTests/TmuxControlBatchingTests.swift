#if os(macOS)
    @testable import CtrlxCore
    import ConcurrencyExtras
    import Foundation
    import Testing
    @testable import CtrlxServerCore

    @Suite("Ordered tmux output batches", .timeLimit(.minutes(1)))
    @TerminalIOActor
    struct TmuxControlBatchingTests {
        @Test("Bursts retain cross-pane order with one actor hop per bounded batch")
        func burst() async {
            let metrics = HostPerformanceMetrics()
            metrics.setEnabled(true)
            let client = TmuxControlClient(performanceMetrics: metrics)
            let received = LockIsolated<[String]>([])
            await client.setOnOutput { pane, data, _ in
                received.withValue { $0.append("\(pane):\(String(decoding: data, as: UTF8.self))") }
            }
            await client.testSetPaneOutputEnabled("%7", enabled: true)
            await client.testSetPaneOutputEnabled("%8", enabled: true)
            let expected = (0..<200).map { "%\(7 + $0 % 2):\($0)" }
            let input = (0..<200).map { "%output %\(7 + $0 % 2) \($0)\n" }.joined()
            await client.testProcessIncomingData(Data(input.utf8))
            #expect(received.value == expected)
            #expect(metrics.snapshot().timings[.outputRuntimeWait]?.count == 4)
            #expect(metrics.snapshot().timings[.outputCallback]?.count == 4)
        }

        @Test("Byte budget bounds large batches without changing bytes")
        func byteBudget() async {
            let metrics = HostPerformanceMetrics()
            metrics.setEnabled(true)
            let client = TmuxControlClient(performanceMetrics: metrics)
            let received = LockIsolated<Data>(Data())
            await client.setOnOutput { _, data, _ in received.withValue { $0.append(data) } }
            await client.testSetPaneOutputEnabled("%7", enabled: true)
            let body = String(repeating: "x", count: 30_000)
            await client.testProcessIncomingData(Data(String(repeating: "%output %7 \(body)\n", count: 3).utf8))
            #expect(received.value == Data(String(repeating: body, count: 3).utf8))
            #expect(metrics.snapshot().timings[.outputRuntimeWait]?.count == 2)
        }

        @Test("Snapshots, screen exits, layout and session changes remain ordered barriers")
        func barriers() async throws {
            let client = TmuxControlClient()
            let events = LockIsolated<[String]>([])
            await client.testMarkInitialAttachHandled()
            await client.testSetPaneOutputEnabled("%7", enabled: true)
            await client.setOnOutput { _, data, screenExit in
                events.withValue { $0.append(screenExit ? "screenExit" : String(decoding: data, as: UTF8.self)) }
            }
            await client.setOnLayoutChange { events.withValue { $0.append("layout") } }
            await client.setOnSessionChanged { _, _ in events.withValue { $0.append("session") } }
            await client.setOnExit { _ in events.withValue { $0.append("exit") } }
            let command = Task {
                try await client.testEnqueueCommand(id: 1) { _ in events.withValue { $0.append("snapshot") } }
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while await client.testPendingCommandCount != 1, ContinuousClock.now < deadline {
                await Task.yield()
            }
            #expect(await client.testPendingCommandCount == 1)
            await client.testProcessIncomingData(Data("""
            %output %7 before1
            %output %7 before2
            %begin 1000 100 1
            %output is capture text
            %end 1000 100 1
            %output %7 after1
            %output %7 after2
            %output %7 \\033[?1049l
            %output %7 normal
            %layout-change @0 abcd,80x24,0,0,7
            %output %7 resized
            %session-changed $1 next
            %output %7 last
            %exit done

            """.utf8))
            #expect(try await command.value.output == "%output is capture text")
            #expect(events.value == ["before1", "before2", "snapshot", "after1", "after2", "screenExit", "normal", "layout", "resized", "session", "last", "exit"])
        }

        @Test("Sparse output flushes immediately even with an incomplete next record")
        func sparseOutput() async {
            let client = TmuxControlClient()
            let received = LockIsolated<[Data]>([])
            await client.testSetPaneOutputEnabled("%7", enabled: true)
            await client.setOnOutput { _, data, _ in received.withValue { $0.append(data) } }
            await client.testProcessIncomingData(Data("%output %7 first\n%output %7 sec".utf8))
            #expect(received.value == [Data("first".utf8)])
            await client.testProcessIncomingData(Data("ond\n".utf8))
            #expect(received.value == [Data("first".utf8), Data("second".utf8)])
        }

        @Test("Cancellation retires pending batches")
        func cancellation() async {
            let metrics = HostPerformanceMetrics()
            metrics.setEnabled(true)
            let client = TmuxControlClient(performanceMetrics: metrics)
            await client.testSetPaneOutputEnabled("%7", enabled: true)
            var producer: Task<Void, Never>?
            var count = 0
            await client.setOnOutput { _, _, _ in
                count += 1
                producer?.cancel()
            }
            producer = Task { await client.testProcessIncomingData(Data(String(repeating: "%output %7 x\n", count: 200).utf8)) }
            await producer?.value
            #expect(count == 64)
            #expect(metrics.snapshot().timings[.outputRuntimeWait]?.count == 1)
        }
    }

    struct TmuxControlInputBufferTests {
        @Test("Queued reads combine under both budgets without dropping any bytes")
        func batching() {
            let metrics = HostPerformanceMetrics()
            metrics.setEnabled(true)
            let stream = UUID()
            metrics.openStream(stream)
            let buffer = TmuxControlInputBuffer(streamID: stream, metrics: metrics, maximumBytes: 5, maximumChunks: 2)
            for text in ["a", "b", "cde", "fgh", "123456", "i"] {
                buffer.append(Data(text.utf8))
            }
            #expect(metrics.snapshot().queuedChunks == 6)
            #expect(buffer.takeBatch() == Data("ab".utf8))
            #expect(buffer.takeBatch() == Data("cde".utf8))
            #expect(buffer.takeBatch() == Data("fgh".utf8))
            #expect(buffer.takeBatch() == Data("123456".utf8))
            #expect(buffer.takeBatch() == Data("i".utf8))
            #expect(buffer.takeBatch() == nil)
            #expect(metrics.snapshot().queuedChunks == 0)
            #expect(metrics.snapshot().queuedBytes == 0)
            #expect(metrics.snapshot().timings[.controlIngressWait]?.count == 6)
        }
    }
#endif
