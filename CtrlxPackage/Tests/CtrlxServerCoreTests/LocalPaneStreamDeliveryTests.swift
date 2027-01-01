import Dependencies
import Foundation
import Testing
@testable import CtrlxCore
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

    @Test("R11: Overflow recovery failure before activation delivers one explicit error on activation and cleans up on unsubscribe", arguments: [false, true])
    func preActivationOverflowFailureDeliversOnActivateAndCleansUpOnUnsubscribe(unsubscribeBeforeActivation: Bool) async throws {
        let tmuxPath = try #require(TmuxBinaryLocator.liveValue.find())
        let directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("cx-r11-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }

        let socketPath = directory.appendingPathComponent("tmux.sock").path
        let fifoDirectory = directory.appendingPathComponent("fifos", isDirectory: true)
        try FileManager.default.createDirectory(at: fifoDirectory, withIntermediateDirectories: false)
        let runner = ProcessRunner.liveValue
        func runTmux(_ args: [String]) async throws -> ProcessResult {
            try await runner.runOrThrow(
                executable: tmuxPath,
                arguments: ["-S", socketPath, "-f", "/dev/null"] + args
            )
        }

        try await withDependencies {
            $0[ProcessRunner.self] = .liveValue
        } operation: {
            _ = try await runTmux(["new-session", "-d", "-s", "fixture", "-x", "80", "-y", "24", "/bin/cat"])
            let targetPane = try await runTmux([
                "split-window", "-t", "fixture", "-P", "-F", "#{pane_id}", "/bin/cat",
            ]).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)

            let tmux = TmuxService(tmuxPath: tmuxPath, socketPath: socketPath)
            let clients = TmuxControlClientManager(tmuxPath: tmuxPath, socketPath: socketPath)
            let streams = PaneStreamManager(tmuxService: tmux, controlClientManager: clients, fifoDirectory: fifoDirectory)

            do {
                var failureMessages: [String] = []
                let subscription = try await streams.subscribeLocal(
                    paneId: targetPane,
                    target: targetPane,
                    expectedWorkspacePane: nil,
                    onData: { _ in true },
                    onDimensionChange: { _, _ in },
                    onResync: { result in
                        if case let .failure(error) = result {
                            failureMessages.append(error.localizedDescription)
                        }
                    }
                )

                // Kill only the target pane so the session/control client stays alive
                // while recoverLocal's snapshot capture fails before activation.
                _ = try await runTmux(["kill-pane", "-t", targetPane])

                let weakDelivery = try await TerminalIOActor.run {
                    let delivery = try #require(streams.localDeliveries[subscription.subscriptionId])
                    let ref = WeakDelivery(delivery)
                    for _ in 0..<129 {
                        delivery.data(Data(repeating: 0x41, count: 4_096))
                    }
                    return ref
                }

                // Wait until recoverLocal has detached localDeliveries and parked the unactivated failure.
                let parkDeadline = ContinuousClock.now + .seconds(5)
                while ContinuousClock.now < parkDeadline {
                    let parked = await TerminalIOActor.run {
                        streams.localDeliveries[subscription.subscriptionId] == nil
                            && streams.pendingFailedLocalDeliveries[subscription.subscriptionId] != nil
                    }
                    if parked {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(await TerminalIOActor.run { streams.localDeliveries[subscription.subscriptionId] == nil })
                #expect(await TerminalIOActor.run { streams.pendingFailedLocalDeliveries[subscription.subscriptionId] != nil })
                // Failure must not fire before activation (would race ahead of bootstrap .connected state).
                #expect(failureMessages.isEmpty)

                if unsubscribeBeforeActivation {
                    await streams.unsubscribe(subscription.subscriptionId)
                    try await Task.sleep(for: .milliseconds(50))
                    #expect(failureMessages.isEmpty)
                } else {
                    await streams.activateLocalSubscription(subscription.subscriptionId)
                    try await wait { failureMessages.count == 1 }
                    #expect(failureMessages.count == 1)
                }

                #expect(await TerminalIOActor.run { streams.pendingFailedLocalDeliveries[subscription.subscriptionId] == nil })
                let releaseDeadline = ContinuousClock.now + .seconds(2)
                while await TerminalIOActor.run({ weakDelivery.value != nil }), ContinuousClock.now < releaseDeadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                #expect(await TerminalIOActor.run { weakDelivery.value == nil })
            } catch {
                await streams.disconnectAll()
                await clients.disconnectAll()
                _ = try? await runTmux(["kill-server"])
                throw error
            }

            await streams.disconnectAll()
            await clients.disconnectAll()
            _ = try? await runTmux(["kill-server"])
        }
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
