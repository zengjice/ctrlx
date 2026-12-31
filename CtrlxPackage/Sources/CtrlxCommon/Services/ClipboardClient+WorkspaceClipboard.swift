import CtrlxNetworking
import Foundation
import ImageIO

public extension ClipboardClient {
    func workspaceContent() throws -> WorkspaceClipboardContent {
        if let image = getImage() {
            return try WorkspaceClipboard.image(image.data)
        }
        guard let text = getString(), !text.isEmpty else {
            throw WorkspaceClipboardError.message("Copy text or an image first.")
        }
        return try WorkspaceClipboard.prepare(.init(text: text))
    }

    func setWorkspaceContent(_ content: WorkspaceClipboardContent) throws {
        guard content.isValid else { throw WorkspaceClipboardError.message("Invalid clipboard content.") }
        switch content.kind {
        case .text:
            guard let text = String(bytes: content.data, encoding: .utf8) else {
                throw WorkspaceClipboardError.message("Invalid clipboard content.")
            }
            setString(text)
        case .png,
             .jpeg:
            guard
                let source = CGImageSourceCreateWithData(content.data as CFData, nil),
                CGImageSourceGetCount(source) > 0 else {
                throw WorkspaceClipboardError.message("Cannot decode the copied image.")
            }
            setImage(ClipboardImage(data: content.data, format: content.kind == .png ? .png : .jpeg))
        }
    }
}
