import CtrlxNetworking
import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
struct AgentChatAttachmentStore: Sendable {
    var stage: @Sendable ([DroppedFile]) async throws -> [String]
}

extension AgentChatAttachmentStore: DependencyKey {
    static let liveValue = Self(stage: { files in
        try await Task.detached(priority: .userInitiated) {
            guard !files.isEmpty, files.count <= 16 else { throw AgentWorkflowError("Choose between 1 and 16 attachments.") }
            var total = 0
            let decoded = try files.map { file -> (String, Data) in
                guard let data = file.data, data.count <= SendDroppedFiles.maxRawBytes - total else {
                    throw AgentWorkflowError("Attachments exceed the 512 KB transfer limit.")
                }
                total += data.count
                let name = (file.name as NSString).lastPathComponent
                guard !name.isEmpty, name.utf8.count <= 240, name != ".", name != "..", !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                    throw AgentWorkflowError("An attachment has an invalid name.")
                }
                return (name, data)
            }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-drop-chat-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            do {
                return try decoded.enumerated().map { index, file in
                    try Task.checkCancellation()
                    let path = directory.appendingPathComponent("\(index + 1)-\(file.0)")
                    try file.1.write(to: path, options: [.atomic])
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
                    return path.path
                }
            } catch {
                do { try FileManager.default.removeItem(at: directory) }
                catch { print("Could not remove unfinished chat attachments: \(error)") }
                throw error
            }
        }.value
    })
}
