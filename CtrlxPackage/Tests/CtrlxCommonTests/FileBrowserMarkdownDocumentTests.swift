import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

@MainActor
struct FileBrowserMarkdownDocumentTests {
    @Test("Files loads document-relative images using only Host requests", arguments: [false, true])
    func hostImages(local: Bool) async throws {
        let data = Data("<svg/>".utf8)
        var reads = 0
        var requested: [String] = []
        let image = FileBrowserEntry(path: "/host/project/picture.svg", name: "picture.svg", kind: .text, size: data.count, revision: "1", canonicalPath: "/host/project/picture.svg")
        let localRead: @MainActor @Sendable (FileBrowserEntry) async throws -> Data = { _ in reads += 1
            return data
        }
        let source = FileBrowserSource(id: "host", paneID: nil, localPreview: local ? localRead : nil) { operation in
            switch operation {
            case let .info(path):
                requested.append(path)
                return .info(image)
            case let .read(path, offset, revision):
                reads += 1
                #expect(path == image.path)
                return .chunk(.init(path: path, revision: revision, offset: offset, data: data))
            default: throw FileBrowserError.message("Unexpected request")
            }
        }
        let document = FileBrowserMarkdownDocument(info: documentInfo(), source: source)
        #expect(try await document.image("../picture.svg") == data)
        #expect(reads == 1)
        #expect(requested.allSatisfy { $0 == image.path })
    }

    @Test("Untrusted image paths never initiate Host reads", arguments: ["../../outside.png", "/host/outside.png", "https://example.com/x.png", "file:///host/p.png", "data:image/png;base64,AA=="])
    func rejectsPaths(reference: String) async {
        let source = FileBrowserSource(id: "host", paneID: nil) { _ in
            Issue.record("Untrusted image must not cause a request")
            throw CancellationError()
        }
        await #expect(throws: (any Error).self) {
            try await FileBrowserMarkdownDocument(info: documentInfo(), source: source).image(reference)
        }
    }

    @Test("Old Hosts still render text but cannot silently grant embedded file reads")
    func legacyHost() async {
        let source = FileBrowserSource(id: "host", paneID: nil) { _ in
            Issue.record("No canonical root proof")
            throw CancellationError()
        }
        let info = FileBrowserEntry(path: "/host/readme.md", name: "readme.md", kind: .markdown, size: 0, revision: "1")
        await #expect(throws: FileBrowserError.self) { try await FileBrowserMarkdownDocument(info: info, source: source).image("picture.png") }
    }

    @Test("An image symlink outside the Host workspace is rejected before reading bytes")
    func escapedSymlink() async {
        let source = FileBrowserSource(id: "host", paneID: nil) { operation in
            guard case let .info(path) = operation else {
                Issue.record("Outside image bytes must not be read")
                throw CancellationError()
            }
            return .info(.init(path: path, name: "picture.svg", kind: .text, size: 1, revision: "1", canonicalPath: "/private/picture.svg"))
        }
        await #expect(throws: FileBrowserError.self) { try await FileBrowserMarkdownDocument(info: documentInfo(), source: source).image("../picture.svg") }
    }

    @Test("Changed canonical paths or revisions during a read do not reach the renderer", arguments: [false, true])
    func changedImage(pathChanged: Bool) async {
        var infos = 0
        let source = FileBrowserSource(id: "host", paneID: nil) { operation in
            switch operation {
            case let .info(path):
                infos += 1
                return .info(.init(
                    path: path,
                    name: "picture.svg",
                    kind: .text,
                    size: 1,
                    revision: !pathChanged && infos >= 3 ? "2" : "1",
                    canonicalPath: pathChanged && infos >= 3 ? "/private/picture.svg" : path
                ))
            case let .read(path, offset, revision):
                return .chunk(.init(path: path, revision: revision, offset: offset, data: Data([65])))
            default: throw CancellationError()
            }
        }
        await #expect(throws: FileBrowserError.self) { try await FileBrowserMarkdownDocument(info: documentInfo(), source: source).image("../picture.svg") }
    }

    @Test("HTML links preserve Host-relative paths and percent encoding")
    func links() throws {
        let link = try FileBrowserMarkdownDocument.link("../说明%20文档.md#标题", documentPath: "/host/project/docs/readme.md")
        #expect(link.isFileURL)
        #expect(link.path == "/host/project/说明 文档.md")
        #expect(try FileBrowserMarkdownDocument.link("https://example.com/docs", documentPath: "/host/readme.md").scheme == "https")
    }

    private func documentInfo() -> FileBrowserEntry {
        .init(path: "/host/project/docs/readme.md", name: "readme.md", kind: .markdown, size: 0, revision: "1", canonicalPath: "/host/project/docs/readme.md", markdownImageRoot: "/host/project")
    }
}
