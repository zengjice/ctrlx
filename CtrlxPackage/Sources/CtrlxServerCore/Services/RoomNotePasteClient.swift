import CtrlxCore
import CtrlxNetworking
import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
package struct RoomNotePasteClient: Sendable {
    package var localPastes: @Sendable (RoomNoteContent) async throws -> [String]
}

extension RoomNotePasteClient: DependencyKey {
    package static let testValue = Self()
    package static let liveValue = Self(localPastes: { content in
        try await Task.detached {
            try RoomNoteTerminalPaste.validate(content)
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-drop-\(UUID())", isDirectory: true)
            var created = false
            do {
                var result: [String] = []
                for (index, block) in content.blocks.enumerated() {
                    try Task.checkCancellation()
                    switch block {
                    case let .text(text):
                        if !text.isEmpty {
                            result.append(text)
                        }
                    case let .image(image):
                        if !created {
                            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                            created = true
                        }
                        let url = directory.appendingPathComponent("note-image-\(index).\(image.format == .png ? "png" : "jpg")")
                        try image.data.write(to: url, options: .atomic)
                        guard let path = DroppedPathFormatter.format(urls: [url]) else { throw RoomNotesWire.Failure("The note image path could not be pasted.") }
                        result += [" ", path, " "]
                    }
                }
                return result
            } catch {
                if created {
                    try? FileManager.default.removeItem(at: directory)
                }
                throw error
            }
        }.value
    })
}
