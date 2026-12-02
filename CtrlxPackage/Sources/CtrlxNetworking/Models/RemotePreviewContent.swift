import Crypto
import Foundation

private enum RemotePreviewContent {
    static func digest(_ jpeg: Data, metadata: [String]) -> String {
        var hash = SHA256()
        for field in metadata {
            hash.update(data: Data(field.utf8))
            hash.update(data: Data([0]))
        }
        hash.update(data: jpeg)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public enum RemotePreviewContentError: Error { case missingBase }

public extension RemoteBrowserFrame {
    var contentID: String {
        RemotePreviewContent.digest(jpeg, metadata: [String(width), String(height), String(generation)])
    }
}

public extension RemoteBrowserResponse {
    func omittingUnchangedFrame(knownID: String?) -> Self {
        guard let knownID, let frame, frame.isValid, frame.contentID == knownID else { return self }
        return .init(
            tab: tab,
            controlID: controlID,
            extensions: extensions,
            clipboard: clipboard,
            bookmarks: bookmarks,
            selectMenu: selectMenu,
            unchangedFrameID: knownID
        )
    }

    func restoringFrame(from cached: RemoteBrowserFrame?, requestedID: String?) throws -> Self {
        guard let unchangedFrameID else { return self }
        guard
            frame == nil, let cached, cached.isValid,
            unchangedFrameID == requestedID, cached.contentID == unchangedFrameID else {
            throw RemotePreviewContentError.missingBase
        }
        return .init(
            tab: tab,
            frame: cached,
            controlID: controlID,
            extensions: extensions,
            clipboard: clipboard,
            bookmarks: bookmarks,
            selectMenu: selectMenu
        )
    }
}

public extension RemoteSimulatorResponse {
    var contentID: String {
        RemotePreviewContent.digest(frame.jpeg, metadata: [
            tab.id.uuidString, String(frame.width), String(frame.height),
            frame.inputGeometry?.epoch ?? "", frame.inputGeometry.map { String($0.geometryVersion) } ?? "",
            generation.map(String.init) ?? "",
        ])
    }

    func omittingUnchangedFrame(knownID: String?) -> Self {
        guard let knownID, frame.isValid, contentID == knownID else { return self }
        let metadata = RemoteSimulatorFrame(jpeg: Data(), width: frame.width, height: frame.height, inputGeometry: frame.inputGeometry)
        return .init(tab: tab, frame: metadata, controlID: controlID, generation: generation, unchangedFrameID: knownID)
    }

    func restoringFrame(from cached: Self?, requestedID: String?) throws -> Self {
        guard let unchangedFrameID else { return self }
        guard
            frame.jpeg.isEmpty, let cached, cached.frame.isValid,
            unchangedFrameID == requestedID, cached.contentID == unchangedFrameID else {
            throw RemotePreviewContentError.missingBase
        }
        let restored = Self(
            tab: tab,
            frame: .init(
                jpeg: cached.frame.jpeg,
                width: frame.width,
                height: frame.height,
                inputGeometry: frame.inputGeometry
            ),
            controlID: controlID,
            generation: generation
        )
        guard restored.contentID == unchangedFrameID else { throw RemotePreviewContentError.missingBase }
        return restored
    }
}
