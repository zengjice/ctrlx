import CtrlxServerCore
import CryptoKit
import CtrlxCore
import CtrlxNetworking
import Dependencies
import Foundation

extension AgentWorkflowRun {
    package func checkApprovalBeforeResume() throws {
        guard pendingApproval == nil else {
            throw AgentWorkflowError("Review the pending action. Continue cannot grant approval.")
        }
        guard !hasBlockedApprovedAction else {
            throw AgentWorkflowError("Check the approved action's outcome directly. It cannot be retried in this run.")
        }
    }

    package func validateApprovedAction(_ call: AgentWorkflowInvocation, instance: AgentWorkflowInstance, now: Date) throws {
        guard
            let request = approvalRequest(for: call.nodeID), request.status == .succeeded,
            let approval = request.approval, approval.approved == true, now < approval.expiresAt,
            approval.matches(instance), let result = request.result,
            let action = definition.nodes.first(where: { $0.id == call.nodeID }), action.approvalID == request.nodeID,
            call.delivery.sources.count == 1, call.delivery.sources.first?.resultID == result.id,
            call.delivery.input == AgentWorkflowPrompt.compose(
                definition: definition, node: action,
                answers: [.init(role: "", round: call.round, text: result.text, kind: .approval)],
                invocationReference: call.id.uuidString
            ) else {
            throw AgentWorkflowError("Approval expired or the action target changed. Start a new run for a fresh review.")
        }
    }

    package func hasRemoteCandidatePublisher(fedBy nodeID: UUID) -> Bool {
        guard
            let gate = definition.approvalRequiringArtifacts(fedBy: nodeID),
            let action = definition.approvalAction(for: gate.id),
            let publisher = definition.instance(for: action.agentInstanceID, in: instances) else {
            return false
        }
        return publisher.hostID != definition.hostID
    }

    /// Validates an upstream Agent reply before committing success when it feeds
    /// an artifact-verified approval gate, so malformed manifests remain retryable.
    /// Returns true only when local or delegated remote artifact verification actually ran and passed.
    @discardableResult
    package func verifyCandidateResult(
        _ text: String,
        fromNode nodeID: UUID,
        invocationID: UUID,
        verifyRemote: (@Sendable (_ hostID: UUID, _ roomID: UUID, _ directory: String, _ manifestText: String) async throws -> Void)? = nil
    ) async throws -> Bool {
        guard let gate = definition.approvalRequiringArtifacts(fedBy: nodeID) else { return false }
        if definition.loopExit?.target == gate.id {
            guard loopExitRequest?.invocationID == invocationID else { return false }
        }
        if
            let node = definition.nodes.first(where: { $0.id == nodeID }), node.completion == .explicit,
            invocations.first(where: { $0.id == invocationID })?.stepTurn?.completionRequested != true {
            return false
        }
        guard
            let action = definition.approvalAction(for: gate.id),
            let publisher = definition.instance(for: action.agentInstanceID, in: instances) else {
            throw AgentWorkflowError("The approved publisher Agent is unavailable.")
        }
        let candidate = try AgentWorkflowCandidate.parse(from: text)
        if publisher.hostID != definition.hostID {
            guard let roomID = definition.roomID, let verifyRemote else {
                throw AgentWorkflowError("Remote candidate verification is unavailable for this publisher Host.")
            }
            try await verifyRemote(publisher.hostID, roomID, publisher.workingDirectory, text)
            return true
        }
        try await candidate.verify(in: publisher.workingDirectory)
        return true
    }

    package func verifyCandidate(
        for request: AgentWorkflowInvocation,
        verifyRemote: (@Sendable (_ hostID: UUID, _ roomID: UUID, _ directory: String, _ manifestText: String) async throws -> Void)? = nil
    ) async throws {
        guard definition.nodes.first(where: { $0.id == request.nodeID })?.requiresArtifacts == true else { return }
        guard
            let approval = request.approval, let source = request.delivery.sources.first,
            let evidence = invocations.first(where: { $0.status == .succeeded && $0.nodeID == source.nodeID && $0.result?.id == source.resultID })?.result,
            request.delivery.input.text.contains(evidence.text) else {
            throw AgentWorkflowError("A verified JSON release manifest is required. Reject this proposal and prepare a new candidate.")
        }
        let candidate = try AgentWorkflowCandidate.parse(from: evidence.text)
        if approval.target.hostID != definition.hostID {
            guard let roomID = definition.roomID, let verifyRemote else {
                throw AgentWorkflowError("Remote candidate verification is unavailable for this publisher Host.")
            }
            try await verifyRemote(approval.target.hostID, roomID, approval.target.workingDirectory, evidence.text)
            return
        }
        try await candidate.verify(in: approval.target.workingDirectory)
    }
}

extension AgentWorkflowCandidate {
    package func verify(in directory: String) async throws {
        guard directory.hasPrefix("/") else {
            throw AgentWorkflowError("Incomplete release manifest. Check the publisher's working directory.")
        }
        try validateStructure()
        let root = URL(fileURLWithPath: directory, isDirectory: true).resolvingSymlinksInPath()
        for artifact in artifacts {
            let file = root.appendingPathComponent(artifact.path).standardizedFileURL.resolvingSymlinksInPath()
            guard
                file.path.hasPrefix(root.path + "/"),
                try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw AgentWorkflowError("Expected a regular release artifact inside the publisher's working directory.")
            }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hash = SHA256()
            while let bytes = try handle.read(upToCount: 1_024 * 1_024), !bytes.isEmpty {
                try Task.checkCancellation()
                hash.update(data: bytes)
            }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == artifact.sha256.lowercased() else {
                throw AgentWorkflowError("A release artifact changed. Prepare a fresh proposal.")
            }
        }
        @Dependency(ProcessRunner.self) var processes
        let head = try await processes.runOrThrow(executable: "/usr/bin/git", arguments: ["-C", root.path, "rev-parse", "--verify", "HEAD"], timeout: 15)
        guard head.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) == commit.lowercased() else {
            throw AgentWorkflowError("The candidate commit changed. Prepare a fresh proposal.")
        }
        let status = try await processes.runOrThrow(executable: "/usr/bin/git", arguments: ["-C", root.path, "status", "--porcelain", "--untracked-files=no"], timeout: 15)
        guard status.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentWorkflowError("The publisher's working tree has uncommitted tracked changes. Commit or clean them before preparing a release candidate.")
        }
    }
}
