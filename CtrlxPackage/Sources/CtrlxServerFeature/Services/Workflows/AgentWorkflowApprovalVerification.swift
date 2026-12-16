import CryptoKit
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import Foundation

extension AgentWorkflowRun {
    func checkApprovalBeforeResume() throws {
        guard pendingApproval == nil else {
            throw AgentWorkflowError("Review the pending action. Continue cannot grant approval.")
        }
        guard !hasBlockedApprovedAction else {
            throw AgentWorkflowError("Check the approved action's outcome directly. It cannot be retried in this run.")
        }
    }

    func validateApprovedAction(_ call: AgentWorkflowInvocation, instance: AgentWorkflowInstance, now: Date) throws {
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

    func verifyCandidate(for request: AgentWorkflowInvocation) async throws {
        guard definition.nodes.first(where: { $0.id == request.nodeID })?.requiresArtifacts == true else { return }
        guard
            let approval = request.approval, let source = request.delivery.sources.first,
            let evidence = invocations.first(where: { $0.status == .succeeded && $0.nodeID == source.nodeID && $0.result?.id == source.resultID })?.result,
            request.delivery.input.text.contains(evidence.text),
            let candidate = try? JSONDecoder().decode(AgentWorkflowCandidate.self, from: Data(evidence.text.utf8)) else {
            throw AgentWorkflowError("A verified JSON release manifest is required. Reject this proposal and prepare a new candidate.")
        }
        try await candidate.verify(in: approval.target.workingDirectory)
    }
}

struct AgentWorkflowCandidate: Decodable, Sendable {
    struct Artifact: Decodable, Sendable {
        let path, sha256: String
    }

    let target, commit, evidence, risk, rollback: String
    let artifacts: [Artifact]

    func verify(in directory: String) async throws {
        guard
            directory.hasPrefix("/"),
            [target, evidence, risk, rollback].allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
            [40, 64].contains(commit.utf8.count), commit.allSatisfy(\.isHexDigit),
            (1...32).contains(artifacts.count), Set(artifacts.map(\.path)).count == artifacts.count else {
            throw AgentWorkflowError("Incomplete release manifest. Check the target, commit, artifacts, evidence, risk and rollback.")
        }
        let root = URL(fileURLWithPath: directory, isDirectory: true).resolvingSymlinksInPath()
        for artifact in artifacts {
            let file = root.appendingPathComponent(artifact.path).standardizedFileURL.resolvingSymlinksInPath()
            guard
                !artifact.path.hasPrefix("/"), !artifact.path.split(separator: "/").contains(".."),
                artifact.path.rangeOfCharacter(from: .controlCharacters) == nil,
                file.path.hasPrefix(root.path + "/"), artifact.sha256.utf8.count == 64,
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
    }
}
