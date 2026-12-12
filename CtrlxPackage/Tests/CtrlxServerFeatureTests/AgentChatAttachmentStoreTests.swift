import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerFeature

struct AgentChatAttachmentStoreTests {
    @Test
    func attachmentsArePrivateDistinctFilesWithoutTerminalInput() async throws {
        let files = [DroppedFile(name: "same.txt", data: Data("one".utf8)), DroppedFile(name: "same.txt", data: Data("two".utf8)), DroppedFile(name: "empty.txt", data: Data())]
        let paths = try await AgentChatAttachmentStore.liveValue.stage(files)
        let directory = try URL(fileURLWithPath: #require(paths.first)).deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(Set(paths).count == files.count)
        #expect(directory.lastPathComponent.hasPrefix("ctrlx-drop-chat-"))
        #expect(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o700)
        for (path, file) in zip(paths, files) {
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == file.data)
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)
        }
    }

    @Test(arguments: ["..", ".", "bad\nname", String(repeating: "a", count: 241)])
    func invalidAttachmentNamesAreRejectedBeforeWriting(name: String) async {
        await #expect(throws: AgentWorkflowError.self) {
            try await AgentChatAttachmentStore.liveValue.stage([.init(name: name, data: Data([1]))])
        }
    }

    @Test
    func theWholeBatchSharesTheTransferBudget() async {
        let data = Data(repeating: 1, count: SendDroppedFiles.maxRawBytes / 2 + 1)
        await #expect(throws: AgentWorkflowError.self) {
            try await AgentChatAttachmentStore.liveValue.stage([.init(name: "a.txt", data: data), .init(name: "b.txt", data: data)])
        }
    }
}
