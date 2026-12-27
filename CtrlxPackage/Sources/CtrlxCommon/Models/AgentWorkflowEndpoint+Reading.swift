import CryptoKit
import CtrlxNetworking
import Foundation

public struct AgentWorkflowOverview: Equatable, Sendable {
    public let hostID: UUID
    public let definitions: [AgentWorkflowDefinitionSummary]
    public let runs: [AgentWorkflowRunSummary]
}

public extension AgentWorkflowEndpoint {
    func overview(hostID: UUID? = nil) async throws -> AgentWorkflowOverview {
        if let hostID {
            async let definitionsTask = configurations(hostID: hostID)
            async let runsTask = runs(hostID: hostID)
            let (definitions, runs) = try await (definitionsTask, runsTask)
            return .init(hostID: definitions.hostID, definitions: definitions.items, runs: runs)
        }
        let configurations = try await configurations(hostID: nil)
        return try await .init(hostID: configurations.hostID, definitions: configurations.items, runs: runs(hostID: configurations.hostID))
    }

    internal func configurations(hostID: UUID?) async throws -> (hostID: UUID, items: [AgentWorkflowDefinitionSummary]) {
        try await pages(hostID: hostID, operation: { .definitions(offset: $0) }, content: \.definitions)
    }

    internal func runs(hostID: UUID) async throws -> [AgentWorkflowRunSummary] {
        try await pages(hostID: hostID, operation: { .runs(offset: $0) }, content: \.runs).items
    }

    func instances(hostID: UUID) async throws -> [AgentWorkflowInstance] {
        try await pages(hostID: hostID, operation: { .catalog(offset: $0) }, content: \.instances).items
    }

    func currentInstance(_ bound: AgentWorkflowInstance) async throws -> AgentWorkflowInstance {
        guard
            let current = try await instances(hostID: bound.hostID).first(where: { bound.target == $0.target }),
            current.readiness != .unavailable else {
            throw AgentWorkflowError("This Agent tab is unavailable. Restore its window and pane, or choose another tab.")
        }
        return current
    }

    func invocations(runID: UUID, hostID: UUID) async throws -> [AgentWorkflowInvocationSummary] {
        try await pages(hostID: hostID, operation: { .invocations(runID: runID, offset: $0) }, content: \.invocations).items
    }

    /// Input and accepted results are immutable for an invocation, so a byte
    /// cursor can span several requests without mixing different revisions.
    func text(runID: UUID, invocationID: UUID, part: ManageAgentWorkflows.TextPart, hostID: UUID) async throws -> String {
        var output = ""
        var offset = 0
        var expectedBytes: Int?
        while true {
            try Task.checkCancellation()
            let response = try await request(.text(runID: runID, invocationID: invocationID, part: part, offset: offset), hostID: hostID)
            guard
                let page = response.text,
                page.totalBytes >= offset,
                expectedBytes == nil || expectedBytes == page.totalBytes,
                page.text.utf8.count <= page.totalBytes - offset else {
                throw AgentWorkflowError("The Host returned inconsistent workflow text. Reload it.")
            }
            expectedBytes = page.totalBytes
            output += page.text
            let next = offset + page.text.utf8.count
            guard let nextOffset = page.nextOffset else {
                guard next == page.totalBytes else { throw AgentWorkflowError("The workflow text is incomplete. Reload it.") }
                return output
            }
            guard nextOffset == next, nextOffset > offset, nextOffset < page.totalBytes else {
                throw AgentWorkflowError("The workflow text cursor is invalid. Reload it.")
            }
            offset = nextOffset
        }
    }

    func backgroundResult(runID: UUID, invocationID: UUID, hostID: UUID) async throws -> (descriptor: AgentWorkflowBackgroundResult, text: String) {
        var output = ""
        var offset = 0
        var descriptor: AgentWorkflowBackgroundResult?
        var total: Int?
        while true {
            try Task.checkCancellation()
            let response = try await request(.backgroundResult(runID: runID, invocationID: invocationID, offset: offset), hostID: hostID)
            guard
                let current = response.backgroundResult, current.invocationID == invocationID,
                descriptor == nil || descriptor == current,
                let page = response.text, (offset...AgentWorkflowWire.maximumContentBytes).contains(page.totalBytes),
                total == nil || total == page.totalBytes,
                page.text.utf8.count <= page.totalBytes - offset else {
                throw AgentWorkflowError("The saved reply changed or could not be loaded completely. Review it again.")
            }
            descriptor = current
            total = page.totalBytes
            output += page.text
            let next = offset + page.text.utf8.count
            guard let cursor = page.nextOffset else {
                let digest = SHA256.hash(data: Data(output.utf8)).map { String(format: "%02x", $0) }.joined()
                guard next == page.totalBytes, current.sha256 == digest else {
                    throw AgentWorkflowError("The saved reply is incomplete or changed. Review it again.")
                }
                return (current, output)
            }
            guard cursor == next, cursor > offset, cursor < page.totalBytes else {
                throw AgentWorkflowError("The saved reply cursor is invalid. Review it again.")
            }
            offset = cursor
        }
    }

    func latestReply(runID: UUID, invocationID: UUID, hostID: UUID) async throws -> (descriptor: AgentWorkflowLatestReply, text: String) {
        var output = ""
        var offset = 0
        var descriptor: AgentWorkflowLatestReply?
        var total: Int?
        while true {
            try Task.checkCancellation()
            let response = try await request(.latestReply(runID: runID, invocationID: invocationID, offset: offset), hostID: hostID)
            guard
                let current = response.latestReply, current.invocationID == invocationID,
                descriptor == nil || descriptor == current,
                let page = response.text, (offset...AgentWorkflowWire.maximumContentBytes).contains(page.totalBytes),
                total == nil || total == page.totalBytes,
                page.text.utf8.count <= page.totalBytes - offset else {
                throw AgentWorkflowError("The latest reply changed or could not be loaded completely. Review it again.")
            }
            descriptor = current
            total = page.totalBytes
            output += page.text
            let next = offset + page.text.utf8.count
            guard let cursor = page.nextOffset else {
                let digest = SHA256.hash(data: Data(output.utf8)).map { String(format: "%02x", $0) }.joined()
                guard next == page.totalBytes, current.sha256 == digest else {
                    throw AgentWorkflowError("The latest reply is incomplete or changed. Review it again.")
                }
                return (current, output)
            }
            guard cursor == next, cursor > offset, cursor < page.totalBytes else {
                throw AgentWorkflowError("The latest reply cursor is invalid. Review it again.")
            }
            offset = cursor
        }
    }

    private func pages<Item>(
        hostID: UUID?, operation: (Int) -> ManageAgentWorkflows.Operation,
        content: KeyPath<AgentWorkflowResponse, AgentWorkflowPage<Item>?>
    ) async throws -> (hostID: UUID, items: [Item]) {
        var expectedHostID = hostID
        var items: [Item] = []
        var offset = 0
        while true {
            try Task.checkCancellation()
            let response = try await request(operation(offset), hostID: expectedHostID)
            expectedHostID = response.hostID
            guard let page = response[keyPath: content] else { throw AgentWorkflowError("The Host did not return the requested workflow list.") }
            items += page.items
            guard let next = page.nextOffset else { return (response.hostID, items) }
            guard !page.items.isEmpty, next == offset + page.items.count else {
                throw AgentWorkflowError("The workflow list changed. Reload it.")
            }
            offset = next
        }
    }
}
