#if os(macOS)
    import AppKit
    import AVKit
    import CtrlxNetworking
    import PDFKit
    import SwiftUI
    import Testing
    import Vision
    import WebKit
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor
    @Suite(.serialized)
    struct FileBrowserPreviewRetentionTests {
        @Test("Selecting three Markdown files replaces the visible preview each time", arguments: [false, true])
        func switchingMarkdownFiles(remote: Bool) async throws {
            let documents = [("second.md", "Orchid"), ("third.md", "Copper")].map { name, title in
                (path: "/fixture/\(name)", title: title, data: Data(("# \(title)\n\n" + String(repeating: "Preview paragraph.\n\n", count: 150)).utf8))
            }
            let fixture = Fixture(remote: remote, additionalFiles: Dictionary(uniqueKeysWithValues: documents.map { ($0.path, $0.data) }))
            defer { fixture.close() }
            // Captures composite the preview over a dark background.
            fixture.window.appearance = NSAppearance(named: .darkAqua)
            let capture = fixture.tab.previewSession.capture
            try await wait { await fixture.isRendered() && fixture.tab.previewData == fixture.data }
            try await expectHeading("Document", in: capture)

            for document in documents {
                let previous = try #require(retainedContainer(in: fixture.host))
                fixture.tab.selectedFile = document.path
                try await wait {
                    guard let current = retainedContainer(in: fixture.host) else { return false }
                    return await fixture.isRendered() && fixture.tab.previewData == document.data && current !== previous
                }
                try await expectHeading(document.title, in: capture)
                #expect(fixture.tab.previewError == nil)
            }
        }

        @Test("Repeated tab switches retain the preview container and reading position without rereading contents", arguments: [false, true])
        func warmSwitchAndEviction(remote: Bool) async throws {
            let fixture = Fixture(remote: remote)
            defer { fixture.close() }
            try await wait { fixture.tab.previewData == fixture.data && fixture.tab.previewSession.owner != nil }
            try await wait { await fixture.isRendered() }
            _ = try await snapshot(fixture.tab.previewSession.capture)
            _ = try await fixture.web?.evaluateJavaScript("window.scrollTo(0, 350); true")
            try await wait { fixture.tab.previewSession.position.scroll.y >= 349 }
            let reads = fixture.reads.value
            let container = try #require(retainedContainer(in: fixture.host))

            for _ in 0..<8 {
                fixture.state.visible = false
                try await wait { fixture.tab.previewSession.owner == nil }
                #expect(fixture.tab.previewSession.hasContent)
                fixture.state.visible = true
                try await wait { await fixture.isRendered() && fixture.tab.previewSession.owner != nil }
                #expect(retainedContainer(in: fixture.host) === container)
                try await wait { try await fixture.web?.evaluateJavaScript("Math.abs(window.scrollY - 350) < 2") as? Bool == true }
                #expect(fixture.reads.value == reads)
            }

            fixture.state.visible = false
            try await wait { fixture.tab.previewSession.owner == nil }
            fixture.tab.previewSession.evict()
            #expect(fixture.tab.previewData == nil)
            #expect(!fixture.tab.previewSession.hasContent)
            fixture.state.visible = true
            try await wait { await fixture.isRendered() && fixture.tab.previewData == fixture.data }
            try await wait { try await fixture.web?.evaluateJavaScript("Math.abs(window.scrollY - 350) < 2") as? Bool == true }
            #expect(fixture.reads.value == reads + 1)
        }

        @Test("Evicting a hidden Markdown document releases its WebKit view")
        func evictedMarkdownIsReleased() async throws {
            let fixture = Fixture(remote: true)
            defer { fixture.close() }
            try await wait { await fixture.isRendered() }
            weak var web = fixture.web
            #expect(web != nil)
            fixture.state.visible = false
            try await wait { fixture.tab.previewSession.owner == nil }
            fixture.tab.previewSession.evict()
            try await wait { web == nil }
        }

        @Test("Local media waits for its URL and keeps the same paused player across tab switches")
        func localMedia() async throws {
            _ = NSApplication.shared
            let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let url = package.appendingPathComponent("Sources/CtrlxE2ELib/Scenarios/SampleFiles/test_video.mp4")
            let tab = FileBrowserTab(path: "/fixture")
            let state = State()
            let info = FileBrowserEntry(path: "/fixture/movie.mp4", name: "movie.mp4", kind: .unsupported, size: 1, revision: "1")
            let source = FileBrowserSource(id: "local", paneID: nil, localFileURL: { _ in
                try await Task.sleep(for: .milliseconds(100))
                return url
            }) { operation in
                switch operation {
                case .list: .listing(.init(directory: "/fixture", homeDirectory: "/fixture", entries: [info], nextOffset: nil, revision: "1"))
                case .info: .info(info)
                default: throw FileBrowserError.message("Local media must not read file chunks")
                }
            }
            tab.selectedFile = info.path
            let host = NSHostingView(rootView: Surface(tab: tab, source: source, state: state))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 1_000, height: 650), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close()
                tab.releasePreview()
            }
            func video(in view: NSView) -> AVPlayerView? {
                if let player = view as? AVPlayerView {
                    return player
                }
                return view.subviews.lazy.compactMap { video(in: $0) }.first
            }
            try await wait { video(in: host)?.player?.currentItem?.status == .readyToPlay }
            let original = try #require(video(in: host))
            let container = try #require(retainedContainer(in: host))
            let player = try #require(original.player)
            await player.seek(to: CMTime(seconds: 1, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            state.visible = false
            try await wait { tab.previewSession.owner == nil }
            #expect(player.rate == 0)
            state.visible = true
            try await wait { tab.previewSession.owner != nil && video(in: host) != nil }
            #expect(retainedContainer(in: host) === container)
            #expect(video(in: host)?.player === player)
            #expect(abs(player.currentTime().seconds - 1) < 0.1)
        }

        @Test("PDF page and point survive warm switches and hidden-preview eviction")
        func pdfReadingPosition() async throws {
            let bytes = try #require(CFDataCreateMutable(nil, 0))
            let consumer = try #require(CGDataConsumer(data: bytes))
            var box = CGRect(x: 0, y: 0, width: 300, height: 500)
            let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
            for shade in [0.8, 0.9, 1.0] {
                context.beginPDFPage(nil)
                context.setFillColor(CGColor(gray: shade, alpha: 1))
                context.fill(box)
                context.endPDFPage()
            }
            context.closePDF()
            let fixture = Fixture(remote: true, pdfData: bytes as Data)
            defer { fixture.close() }
            func pdf(in view: NSView) -> PDFView? {
                if let pdf = view as? PDFView {
                    return pdf
                }
                return view.subviews.lazy.compactMap { pdf(in: $0) }.first
            }
            try await wait { pdf(in: fixture.host)?.document != nil }
            let original = try #require(pdf(in: fixture.host))
            try original.go(to: #require(original.document?.page(at: 2)))
            try await wait { original.currentPage.map { original.document?.index(for: $0) == 2 } == true }
            fixture.state.visible = false
            try await wait { fixture.tab.previewSession.owner == nil }
            #expect(fixture.tab.previewSession.position.pdfPage == 2)
            fixture.state.visible = true
            try await wait { pdf(in: fixture.host) != nil }
            try await wait {
                guard let pdf = pdf(in: fixture.host), let page = pdf.currentPage else { return false }
                return pdf.document?.index(for: page) == 2
            }
            fixture.state.visible = false
            try await wait { fixture.tab.previewSession.owner == nil }
            fixture.tab.previewSession.evict()
            fixture.state.visible = true
            try await wait {
                guard let pdf = pdf(in: fixture.host), let page = pdf.currentPage else { return false }
                return pdf.document?.index(for: page) == 2
            }
        }

        @Test("Retained link callbacks reach the newly mounted Files header", arguments: [false, true])
        func linkAfterSwitch(remote: Bool) async throws {
            let fixture = Fixture(remote: remote)
            defer { fixture.close() }
            try await wait { fixture.tab.previewSession.owner != nil }
            let actions = fixture.tab.previewSession.actions
            fixture.state.visible = false
            try await wait { fixture.tab.previewSession.owner == nil }
            fixture.state.visible = true
            try await wait { fixture.tab.previewSession.owner != nil }
            actions.link = .init(url: URL(fileURLWithPath: "/fixture/target.md"), documentPath: "/fixture/readme.md")
            try await wait { fixture.tab.selectedFile == "/fixture/target.md" && fixture.tab.previewData == Data("# Target".utf8) }
        }

        @Observable @MainActor
        final class State { var visible = true }
        @MainActor
        final private class Reads { var value = 0 }

        private struct Surface: View {
            let tab: FileBrowserTab
            let source: FileBrowserSource
            @Bindable var state: State
            var body: some View {
                if state.visible {
                    WorkspaceFileBrowserView(tab: tab, source: source)
                } else {
                    Text("Other tab")
                }
            }
        }

        @MainActor
        final private class Fixture {
            let tab = FileBrowserTab(path: "/fixture")
            let state = State()
            let reads = Reads()
            let data: Data
            let window: NSWindow
            let host: NSHostingView<Surface>

            init(remote: Bool, pdfData: Data? = nil, additionalFiles: [String: Data] = [:]) {
                _ = NSApplication.shared
                self.data = pdfData ?? Data(("# Document\n\n" + (0..<250).map { "Paragraph \($0): keep this reading position.\n\n" }.joined()).utf8)
                let data = data
                let reads = reads
                let info = FileBrowserEntry(path: pdfData == nil ? "/fixture/readme.md" : "/fixture/document.pdf", name: "document", kind: pdfData == nil ? .markdown : .pdf, size: data.count, revision: "v1")
                let files = additionalFiles.merging([info.path: data, "/fixture/target.md": Data("# Target".utf8)]) { _, existing in existing }
                let local: @MainActor @Sendable (FileBrowserEntry) async throws -> Data = { info in reads.value += 1
                    return try #require(files[info.path])
                }
                let source = FileBrowserSource(id: remote ? "remote" : "local", paneID: nil, localPreview: remote ? nil : local) { operation in
                    switch operation {
                    case .list: return .listing(.init(directory: "/fixture", homeDirectory: "/fixture", entries: [info], nextOffset: nil, revision: "1"))
                    case let .info(path):
                        let content = try #require(files[path])
                        return .info(.init(path: path, name: "document", kind: info.kind, size: content.count, revision: info.revision))
                    case let .read(path, offset, _):
                        reads.value += 1
                        let content = try #require(files[path])
                        return .chunk(.init(path: path, revision: info.revision, offset: offset, data: Data(content.dropFirst(offset))))
                    default: throw FileBrowserError.message("Unexpected operation")
                    }
                }
                tab.selectedFile = info.path
                self.host = NSHostingView(rootView: Surface(tab: tab, source: source, state: state))
                host.sizingOptions = []
                self.window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 1_000, height: 650), styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
            }

            var web: WKWebView? {
                web(in: host)
            }

            private func web(in view: NSView) -> WKWebView? {
                if let web = view as? WKWebView {
                    return web
                }
                return view.subviews.lazy.compactMap { self.web(in: $0) }.first
            }

            func isRendered() async -> Bool {
                guard let web else { return false }
                return (try? await web.evaluateJavaScript("document.body.classList.contains('markdown') && document.documentElement.scrollHeight > 1000")) as? Bool == true
            }

            func close() {
                window.close()
                tab.releasePreview()
            }
        }

        private func wait(_ condition: () async throws -> Bool) async throws {
            for _ in 0..<300 {
                if try await condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(try await condition(), "Preview did not reach the expected lifecycle state")
        }

        private func retainedContainer(in view: NSView) -> NSView? {
            if String(describing: type(of: view)) == "NSHostingView<FileBrowserRetainedContent>" {
                return view
            }
            return view.subviews.lazy.compactMap { retainedContainer(in: $0) }.first
        }

        private func snapshot(_ capture: FilePreviewCapture) async throws -> Data {
            var data: Data?
            try await wait {
                data = try? await capture.capture(filename: "preview.md")
                return data != nil
            }
            return try #require(data)
        }

        private func expectHeading(_ heading: String, in capture: FilePreviewCapture) async throws {
            let image = try await BrowserAnnotationRenderer.decode(snapshot(capture))
            var request = RecognizeTextRequest()
            request.recognitionLevel = .fast
            let observations = try await request.perform(on: image)
            let text = observations.compactMap { $0.topCandidates(1).first?.string }
            #expect(text.contains(heading))
        }
    }
#endif
