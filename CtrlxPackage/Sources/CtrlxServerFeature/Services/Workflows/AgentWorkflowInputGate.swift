import CtrlxNetworking
import Foundation
import os.lock

/// Serializes terminal mutations from local keys, Viewer input and workflow
/// submissions. Human input remains available while workflows run.
final class AgentWorkflowInputGate: Sendable {
    struct Claim: Sendable {
        let paneID: String
        let generation: UInt64
    }

    private struct Tail {
        let id: UUID
        let task: Task<Void, Never>
    }

    private struct State {
        var generations: [String: UInt64] = [:]
        var tails: [String: Tail] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func claim(paneID: String) -> Claim {
        state.withLock { .init(paneID: paneID, generation: $0.generations[paneID, default: 0]) }
    }

    func human<Value: Sendable>(
        paneID: String,
        editsInput: Bool = true,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        return try await enqueue(paneID: paneID, invalidatesGeneration: editsInput, operation: operation)
    }

    func workflow<Value: Sendable>(
        _ claim: Claim,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await enqueue(paneID: claim.paneID) {
            try self.validate(claim)
            return try await operation()
        }
    }

    func validate(_ claim: Claim) throws {
        guard state.withLock({ $0.generations[claim.paneID, default: 0] == claim.generation }) else {
            throw AgentWorkflowError("Terminal input changed before submission. Nothing was submitted by the workflow.")
        }
    }

    func perform(_ claim: Claim, write: () throws -> Void) throws {
        // This nonescaping callback runs on its caller's executor while the
        // lock keeps the generation check and actual write indivisible.
        try state.withLockUnchecked { state in
            guard state.generations[claim.paneID, default: 0] == claim.generation else {
                throw AgentWorkflowError("Terminal input changed before submission. Nothing was submitted by the workflow.")
            }
            try write()
        }
    }

    private func enqueue<Value: Sendable>(
        paneID: String,
        invalidatesGeneration: Bool = false,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let id = UUID()
        let work = state.withLock { state in
            if invalidatesGeneration {
                state.generations[paneID, default: 0] &+= 1
            }
            let previous = state.tails[paneID]?.task
            let work = Task {
                await previous?.value
                try Task.checkCancellation()
                return try await operation()
            }
            state.tails[paneID] = Tail(id: id, task: Task { _ = await work.result })
            return work
        }
        defer {
            state.withLock { state in
                if state.tails[paneID]?.id == id {
                    state.tails.removeValue(forKey: paneID)
                }
            }
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    /// Viewing events do not invalidate a prepared automatic submission.
    static func editsInput(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8), text.hasPrefix("\u{1b}[") else { return true }
        return text.components(separatedBy: "\u{1b}[").dropFirst().contains { report in
            if report == "I" || report == "O" {
                return false
            }
            guard report.first == "<", report.last == "M" || report.last == "m" else { return true }
            let fields = report.dropFirst().dropLast().split(separator: ";", omittingEmptySubsequences: false)
            guard fields.count == 3, let button = UInt(fields[0]), UInt(fields[1]) != nil, UInt(fields[2]) != nil else { return true }
            return button & 64 == 0 && button & 32 == 0
        }
    }
}
