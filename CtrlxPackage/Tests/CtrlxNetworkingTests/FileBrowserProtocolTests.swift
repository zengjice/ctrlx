import Foundation
import Testing
@testable import CtrlxNetworking

struct FileBrowserProtocolTests {
    @Test
    func optionalMarkdownPathsAreCompatibleWithOlderHosts() throws {
        let legacy = Data(#"{"path":"/host/readme.md","name":"readme.md","kind":"markdown","size":4,"revision":"1","isSymbolicLink":false}"#.utf8)
        let decoded = try JSONDecoder().decode(FileBrowserEntry.self, from: legacy)
        #expect(decoded.canonicalPath == nil && decoded.markdownImageRoot == nil)
        let current = FileBrowserEntry(path: decoded.path, name: decoded.name, kind: decoded.kind, size: 4, revision: "1", canonicalPath: "/host/readme.md", markdownImageRoot: "/host")
        #expect(try JSONDecoder().decode(FileBrowserEntry.self, from: JSONEncoder().encode(current)) == current)
    }

    @Test
    func requestsRoundTripWithoutNewRelayMessageTypes() throws {
        let operations: [FileBrowserOperation] = [
            .list(path: nil, offset: 0, includeHidden: false),
            .info(path: "/Host"),
            .repositoryInfo(path: "output/file.pdf", context: .init(pluginID: "codex", sessionID: "session", projectDirectory: "/Host/project")),
            .read(path: "/Host/file", offset: 128, revision: "revision"),
            .download(path: "/Host/movie.mp4", offset: 128, revision: "revision"),
            .saveMarkdown(path: "/Host/notes.md", revision: "revision", data: Data("# Notes".utf8)),
            .search(path: "/Host", query: "abc", mode: .content, includeHidden: true),
            .upload(.begin(id: UUID(), directory: "/Host", name: "中文.bin", size: 3)),
            .upload(.append(id: UUID(), offset: 0, data: Data([1, 2, 3]))),
            .upload(.finish(id: UUID(), sha256: "digest")),
            .upload(.cancel(id: UUID())),
            .tabs(.open(sessionName: "work", new: false)),
            .tabs(.open(sessionName: "work", new: true)),
            .tabs(.close(id: UUID())),
        ]
        for operation in operations {
            let message = CommandMessage(paneId: "%42", command: BrowseFiles(operation).commandType)
            let decoded = try JSONDecoder().decode(CommandMessage.self, from: JSONEncoder().encode(message))
            #expect(decoded.command == message.command)
            #expect(decoded.paneId == "%42")
            #expect(decoded.command.requiresResponse)
        }
    }

    @Test
    func legacyHostsDoNotAdvertiseFileAccess() throws {
        let old = SessionStateMessage(pairId: "pair", paneStates: [:])
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(old)).supportsFileBrowsing == nil)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(old)).supportsPaneFiles == nil)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(old)).fileTabs == nil)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(old)).supportsFileDownloads == nil)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(old)).supportsFileUploads == nil)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(old)).supportsRepositoryFileLinks == nil)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(old)).supportsMarkdownEditing == nil)
        let modern = SessionStateMessage(pairId: "pair", paneStates: [:], supportsFileBrowsing: true, supportsFileDownloads: true, supportsFileUploads: true, supportsMarkdownEditing: true, supportsRepositoryFileLinks: true)
        #expect(modern.withPairId("other").supportsFileBrowsing == true)
        #expect(modern.withPairId("other").supportsFileDownloads == true)
        #expect(modern.withPairId("other").supportsFileUploads == true)
        #expect(modern.withPairId("other").supportsRepositoryFileLinks == true)
        #expect(try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(modern.withPairId("other"))).supportsMarkdownEditing == true)
        let response = CommandResponseMessage(commandId: UUID(), success: true, fileBrowser: .chunk(.init(path: "/host", revision: "1", offset: 0, data: Data([0, 1, 2]))))
        #expect(try JSONDecoder().decode(CommandResponseMessage.self, from: JSONEncoder().encode(response)).fileBrowser == response.fileBrowser)
        for payload in [FileBrowserResponse.uploaded(offset: 128, path: nil), .uploaded(offset: 128, path: "/Host/file")] {
            let reply = CommandResponseMessage(commandId: UUID(), success: true, fileBrowser: payload)
            #expect(try JSONDecoder().decode(CommandResponseMessage.self, from: JSONEncoder().encode(reply)).fileBrowser == payload)
        }
    }

    @Test
    func fileCatalogAndResponsesRoundTrip() throws {
        let tab = HostFileTab(sessionName: "work", windowID: "@1", sourcePaneID: "%1", initialDirectory: "/host/project")
        let message = SessionStateMessage(pairId: "host", paneStates: [:], supportsPaneFiles: true, fileTabs: [tab])
        let decoded = try JSONDecoder().decode(SessionStateMessage.self, from: JSONEncoder().encode(message.withPairId("viewer")))
        #expect(decoded.supportsPaneFiles == true && decoded.fileTabs == [tab] && decoded.pairId == "viewer")
        for value in [FileBrowserResponse.tab(tab), .tabClosed] {
            #expect(try JSONDecoder().decode(FileBrowserResponse.self, from: JSONEncoder().encode(value)) == value)
        }
    }
}
