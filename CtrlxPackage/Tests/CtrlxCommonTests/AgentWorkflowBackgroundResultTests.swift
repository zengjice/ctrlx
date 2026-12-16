import CryptoKit
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

@MainActor
struct AgentWorkflowBackgroundResultTests {
    @Test(arguments: ["complete", "revision", "digest", "wrong-call", "partial", "cursor", "oversized"])
    func reviewLoadsOneCompleteReplyWithStableIdentity(scenario: String) async throws {
        let hostID = UUID(), runID = UUID(), callID = UUID()
        let text = "原任务的回复", bytes = Array("原任务的回复".utf8)
        let digest = SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
        var offsets: [Int] = []
        let endpoint = AgentWorkflowEndpoint(id: "host", name: "Host", connected: { true }, supported: { true }) { request in
            guard case let .backgroundResult(run, invocation, offset) = request.operation else {
                throw AgentWorkflowError("Unexpected mutation while reviewing")
            }
            #expect(run == runID && invocation == callID && request.expectedHostID == hostID)
            offsets.append(offset)
            var response = AgentWorkflowResponse(hostID: hostID)
            let end = offset == 0 ? 6 : bytes.count
            response.backgroundResult = .init(
                invocationID: scenario == "wrong-call" ? UUID() : callID,
                revision: scenario == "revision" && offset > 0 ? 2 : 1,
                sha256: scenario == "digest" ? "other" : digest
            )
            response.text = .init(
                text: String(decoding: bytes[offset..<end], as: UTF8.self),
                nextOffset: scenario == "partial" ? nil : offset == 0 ? (scenario == "cursor" ? 0 : end) : nil,
                totalBytes: scenario == "oversized" ? AgentWorkflowWire.maximumContentBytes + 1 : bytes.count
            )
            return response
        }
        if scenario == "complete" {
            let reviewed = try await endpoint.backgroundResult(runID: runID, invocationID: callID, hostID: hostID)
            #expect(reviewed.text == text && reviewed.descriptor.sha256 == digest)
            #expect(offsets == [0, 6])
        } else {
            await #expect(throws: AgentWorkflowError.self) {
                try await endpoint.backgroundResult(runID: runID, invocationID: callID, hostID: hostID)
            }
        }
    }
}
