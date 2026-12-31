@testable import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore

@MainActor
struct AgentWorkflowInputGateTests {
    @MainActor
    final private class Barrier {
        var entered = false
        var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            entered = true
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }

        func waitUntilEntered() async {
            while !entered {
                await Task.yield()
            }
        }
    }

    @Test
    func humanInputInvalidatesPreparationBeforeWriting() async throws {
        var events: [String] = []
        let gate = AgentWorkflowInputGate()
        let prepared = gate.claim(paneID: "%1")
        try await gate.human(paneID: "%1") { @MainActor in events.append("human") }
        await #expect(throws: (any Error).self) {
            try await gate.workflow(prepared) { @MainActor in events.append("unexpected workflow") }
        }
        #expect(events == ["human"])
    }

    @Test
    func humanInputDuringFinalInspectionPreventsAutomaticWrite() async throws {
        var events: [String] = []
        let barrier = Barrier()
        let gate = AgentWorkflowInputGate()
        let claim = gate.claim(paneID: "%1")
        let automatic = Task {
            try await gate.workflow(claim) { @MainActor in
                await barrier.wait()
                try gate.validate(claim)
                events.append("unexpected workflow")
            }
        }
        await barrier.waitUntilEntered()
        let human = Task { try await gate.human(paneID: "%1") { @MainActor in events.append("human") } }
        while (try? gate.validate(claim)) != nil {
            await Task.yield()
        }
        barrier.release()
        await #expect(throws: (any Error).self) { try await automatic.value }
        try await human.value
        #expect(events == ["human"])
    }

    @Test
    func committedPasteAndEnterCannotInterleaveWithHumanKeys() async throws {
        var events: [String] = []
        let barrier = Barrier()
        let gate = AgentWorkflowInputGate()
        let claim = gate.claim(paneID: "%1")
        let automatic = Task {
            try await gate.workflow(claim) { @MainActor in
                events.append("paste")
                await barrier.wait()
                events.append("submit")
            }
        }
        await barrier.waitUntilEntered()
        let human = Task { try await gate.human(paneID: "%1") { @MainActor in events.append("human") } }
        await Task.yield()
        #expect(events == ["paste"])
        barrier.release()
        try await automatic.value
        try await human.value
        #expect(events == ["paste", "submit", "human"])
    }

    @Test
    func independentPanesDoNotBlockEachOtherAndScrollDoesNotInvalidate() async throws {
        let gate = AgentWorkflowInputGate()
        let barrier = Barrier()
        let claim = gate.claim(paneID: "%1")
        let first = Task { try await gate.workflow(claim) { @MainActor in await barrier.wait() } }
        await barrier.waitUntilEntered()
        try await gate.human(paneID: "%2", editsInput: false) { @MainActor in }
        barrier.release()
        try await first.value
        try await gate.human(paneID: "%1", editsInput: false) { @MainActor in }
        try gate.validate(claim)
    }

    @Test
    func manualRestartCannotAdoptInputQueuedBehindIt() async throws {
        let gate = AgentWorkflowInputGate()
        let barrier = Barrier()
        let first = Task { try await gate.human(paneID: "%1") { @MainActor in await barrier.wait() } }
        await barrier.waitUntilEntered()
        let before = gate.claim(paneID: "%1")
        let restart = Task {
            try await gate.restart(paneID: "%1", inputClaim: nil) { _ in
                Issue.record("An edit arrived before the restart could begin")
            }
        }
        while (try? gate.validate(before)) != nil {
            await Task.yield()
        }
        let queued = gate.claim(paneID: "%1")
        let edit = Task { try await gate.human(paneID: "%1") { "original" } }
        while (try? gate.validate(queued)) != nil {
            await Task.yield()
        }
        barrier.release()
        try await first.value
        await #expect(throws: AgentWorkflowError.self) { try await restart.value }
        #expect(try await edit.value == "original")
    }

    @Test
    func onlyEditsToTheExitingPaneAreRejected() async throws {
        let gate = AgentWorkflowInputGate()
        let barrier = Barrier()
        let claim = gate.claim(paneID: "%1")
        let restart = Task {
            try await gate.restart(paneID: "%1", inputClaim: claim) { @MainActor owner in
                try gate.perform(owner, beginsAgentExit: true) { }
                await barrier.wait()
            }
        }
        await barrier.waitUntilEntered()
        let view = Task { try await gate.human(paneID: "%1", editsInput: false) { "scroll" } }
        #expect(try await gate.human(paneID: "%2") { "other" } == "other")
        try gate.validate(claim)
        let edit = Task { try await gate.human(paneID: "%1") { Issue.record("Stale input was replayed") } }
        while (try? gate.validate(claim)) != nil {
            await Task.yield()
        }
        barrier.release()
        try await restart.value
        #expect(try await view.value == "scroll")
        await #expect(throws: AgentRestartError.self) { try await edit.value }
        #expect(try await gate.human(paneID: "%1") { "fresh" } == "fresh")
    }

    @Test
    func delayedBatchCannotWriteToAnotherReaderOrRevokeAFreshClaim() async throws {
        let gate = AgentWorkflowInputGate()
        let received = ContinuousClock.now
        try await gate.restart(paneID: "%1", inputClaim: nil) { claim in
            try gate.perform(claim, beginsAgentExit: true) { }
        }
        let fresh = gate.claim(paneID: "%1")
        #expect(!gate.admitEdit(paneID: "%1", receivedAt: received))
        try await AgentWorkflowInputGate.$receivedAt.withValue(received) {
            await #expect(throws: AgentRestartError.self) {
                try await gate.human(paneID: "%1") { Issue.record("A delayed Return reached the new reader") }
            }
            let other = try await gate.human(paneID: "%2") { "other" }
            #expect(other == "other")
        }
        try gate.validate(fresh)
        #expect(try await gate.human(paneID: "%1") { "fresh" } == "fresh")
    }

    @Test
    func cancelledQueuedWriteNeverExecutesOrBlocksLaterInput() async throws {
        let gate = AgentWorkflowInputGate()
        let barrier = Barrier()
        let first = Task { try await gate.human(paneID: "%1") { @MainActor in await barrier.wait() } }
        await barrier.waitUntilEntered()
        let claim = gate.claim(paneID: "%1")
        let cancelled = Task { try await gate.workflow(claim) { @MainActor in Issue.record("Cancelled write executed") } }
        await Task.yield()
        cancelled.cancel()
        barrier.release()
        try await first.value
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        try await gate.human(paneID: "%1") { @MainActor in }
    }

    @Test(arguments: [
        "\u{1b}[I", "\u{1b}[O", "\u{1b}[<64;10;20M", "\u{1b}[<65;10;20M", "\u{1b}[<35;10;20M",
        "\u{1b}[<64;10;20M\u{1b}[<65;10;20M", "\u{1b}[I\u{1b}[<35;10;20M\u{1b}[O",
        String(repeating: "\u{1b}[<64;10;20M", count: 12),
    ])
    func passiveReportsAreNotEdits(_ input: String) {
        #expect(!AgentWorkflowInputGate.editsInput(Data(input.utf8)))
    }

    @Test(arguments: [
        "text", "\u{3}", "\u{1b}[<0;10;20M", "\u{1b}[<64;10;20Mextra", "\u{1b}[<64;10;20M\u{1b}[<0;10;20M",
        "\u{1b}[Itext", "text\u{1b}[I", "\u{1b}[<64;10;20M\u{1b}[", "\u{1b}[<-1;10;20M",
    ])
    func clicksAndUnknownReportsAreEdits(_ input: String) {
        #expect(AgentWorkflowInputGate.editsInput(Data(input.utf8)))
    }

    @Test
    func modelSwitchChecksRestartWithoutBlockingWorkflowReservation() async throws {
        let gate = AgentWorkflowInputGate()
        let reserved = AgentID(hostID: UUID(), paneID: UUID())
        gate.reserveWorkflowAgents([reserved])

        // Model switches pass agentID: nil / checkingRestart: true -> allowed while Workflow-reserved.
        var writes = 0
        try gate.performNativeControl(agentID: nil, paneID: "%1") { writes += 1 }
        try gate.perform(gate.claim(paneID: "%1"), checkingRestart: true) { writes += 1 }
        #expect(writes == 2)

        // Callers that still enforce Workflow reservation (e.g. tab rename) remain blocked.
        #expect(throws: AgentWorkflowError.self) {
            try gate.performNativeControl(agentID: reserved, paneID: "%1") { writes += 1 }
        }
        #expect(throws: AgentWorkflowError.self) {
            try gate.perform(gate.claim(paneID: "%1"), checkingWorkflowAgent: reserved) { writes += 1 }
        }
        #expect(writes == 2)

        // Active restart still rejects both native and TUI model switches.
        let barrier = Barrier()
        let restart = Task {
            try await gate.restart(paneID: "%1", inputClaim: nil) { _ in
                await barrier.wait()
            }
        }
        await barrier.waitUntilEntered()
        #expect(throws: AgentRestartError.self) {
            try gate.performNativeControl(agentID: nil, paneID: "%1") { writes += 1 }
        }
        #expect(throws: AgentRestartError.self) {
            try gate.perform(gate.claim(paneID: "%1"), checkingRestart: true) { writes += 1 }
        }
        #expect(writes == 2)
        barrier.release()
        try await restart.value

        // Explicit step-model delivery blocks external native model switches until ended.
        let token = gate.beginStepModelDelivery(paneID: "%1")
        #expect(gate.isStepModelDeliveryActive(paneID: "%1"))
        #expect(throws: AgentWorkflowError.self) {
            try gate.performNativeControl(agentID: nil, paneID: "%1", rejectDuringStepModelDelivery: true) { writes += 1 }
        }
        #expect(writes == 2)
        gate.endStepModelDelivery(paneID: "%1", token: token)
        #expect(!gate.isStepModelDeliveryActive(paneID: "%1"))
        try gate.performNativeControl(agentID: nil, paneID: "%1", rejectDuringStepModelDelivery: true) { writes += 1 }
        #expect(writes == 3)
    }
}
