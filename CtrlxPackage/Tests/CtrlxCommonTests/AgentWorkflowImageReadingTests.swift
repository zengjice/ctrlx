import CryptoKit
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

@MainActor
struct AgentWorkflowImageReadingTests {
    @Test("Workflow images are assembled from bounded, identity-checked chunks", arguments: ["valid", "id", "offset", "empty", "oversize", "checksum", "old-host", "metadata"])
    func readImage(mode: String) async throws {
        let hostID = UUID()
        let bytes = Data(repeating: 42, count: AgentWorkflowWire.attachmentChunkBytes * 9 + 17)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let image = AgentWorkflowAttachment(name: "task.png", mediaType: "image/png", byteCount: Int64(bytes.count), sha256: mode == "checksum" ? "wrong" : hash)
        var offsets: [Int] = []
        let endpoint = AgentWorkflowEndpoint(id: "private", name: "Host", connected: { true }, supported: { true }) { request in
            #expect(request.expectedHostID == hostID)
            if case .attachments = request.operation {
                var response = AgentWorkflowResponse(hostID: hostID)
                response.supportsAttachmentReading = mode == "old-host" ? nil : true
                response.attachments = mode == "metadata" ? [] : [image]
                return response
            }
            guard case let .attachmentChunk(id, offset) = request.operation else { throw AgentWorkflowError("Unexpected operation") }
            offsets.append(offset)
            var response = AgentWorkflowResponse(hostID: hostID)
            let data = mode == "empty" ? Data() : mode == "oversize" ? bytes : bytes.subdata(in: offset..<min(bytes.count, offset + AgentWorkflowWire.attachmentChunkBytes))
            response.attachmentChunk = .init(id: mode == "id" ? UUID() : id, offset: mode == "offset" ? offset + 1 : offset, data: data)
            return response
        }
        if mode == "valid" {
            #expect(try await endpoint.imageData(image, hostID: hostID) == bytes)
            #expect(offsets == Array(stride(from: 0, to: bytes.count, by: AgentWorkflowWire.attachmentChunkBytes)))
        } else {
            await #expect(throws: AgentWorkflowError.self) { try await endpoint.imageData(image, hostID: hostID) }
            if mode == "old-host" || mode == "metadata" {
                #expect(offsets.isEmpty)
            }
        }
    }
}
