#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import SwiftUI
    import Testing
    import WebKit
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor @Suite(.serialized)
    struct FileBrowserMarkdownPreviewTests {
        @Test("Files renders sanitized HTML, Host images, diagrams and clickable document links", arguments: [false, true])
        func filesHTML(remote: Bool) async throws {
            _ = NSApplication.shared
            let markdown = """
            # Files HTML
            <table><tr><td align="center"><strong>Styled cell</strong><br><img src="pictures/icon.svg" width="72"></td></tr></table>
            <details><summary>Details</summary>Expanded text</details>
            <script>window.injected = true;</script>
            <iframe src="https://example.com"></iframe>

            [Next file](docs/next.md)

            ```mermaid
            graph LR
                A --> B
            ```
            """
            let files = ["/host/readme.md": Data(markdown.utf8), "/host/pictures/icon.svg": Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><rect width="20" height="20" fill="red"/></svg>"#.utf8), "/host/docs/next.md": Data("# Next file".utf8)]
            var imageReads = 0
            func info(_ path: String) throws -> FileBrowserEntry {
                let data = try #require(files[path])
                return .init(path: path, name: (path as NSString).lastPathComponent, kind: path.hasSuffix(".md") ? .markdown : .text, size: data.count, revision: "1", canonicalPath: path, markdownImageRoot: path.hasSuffix(".md") ? "/host" : nil)
            }
            let localRead: @MainActor @Sendable (FileBrowserEntry) async throws -> Data = { entry in
                if entry.path.hasSuffix(".svg") {
                    imageReads += 1
                }
                return try #require(files[entry.path])
            }
            let source = FileBrowserSource(id: remote ? "remote" : "local", paneID: nil, localPreview: remote ? nil : localRead) { operation in
                switch operation {
                case .list: return .listing(.init(directory: "/host", homeDirectory: "/host", entries: [], nextOffset: nil, revision: "1"))
                case let .info(path): return try .info(info(path))
                case let .read(path, offset, revision):
                    if path.hasSuffix(".svg") {
                        imageReads += 1
                    }
                    return try .chunk(.init(path: path, revision: revision, offset: offset, data: #require(files[path])))
                default: throw FileBrowserError.message("Unexpected request")
                }
            }
            let tab = FileBrowserTab(path: "/host")
            tab.selectedFile = "/host/readme.md"
            let host = NSHostingView(rootView: WorkspaceFileBrowserView(tab: tab, source: source))
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 1_000, height: 800), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close()
                tab.releasePreview()
            }
            try await wait {
                guard let web = web(in: host) else { return false }
                return try await web.evaluateJavaScript("document.querySelector('td strong')?.textContent === 'Styled cell' && document.querySelector('td img')?.naturalWidth > 0 && document.querySelector('.markdown-diagram svg') !== null") as? Bool == true
            }
            let web = try #require(web(in: host))
            #expect(imageReads == 1)
            #expect(try await web.evaluateJavaScript("window.injected !== true && !document.querySelector('iframe') && !document.querySelector('#content script')") as? Bool == true)
            _ = try await web.evaluateJavaScript("document.querySelector('summary').click(); true")
            #expect(try await web.evaluateJavaScript("document.querySelector('details').open") as? Bool == true)
            _ = try await web.evaluateJavaScript("const r = document.createRange(); r.selectNodeContents(document.querySelector('strong')); getSelection().removeAllRanges(); getSelection().addRange(r); true")
            #expect(try await web.evaluateJavaScript("getSelection().toString()") as? String == "Styled cell")
            let snapshot = try await tab.previewSession.capture.capture(filename: "readme.md")
            #expect(NSImage(data: snapshot) != nil)
            _ = try await web.evaluateJavaScript("document.querySelector('a').click()")
            try await wait { tab.selectedFile == "/host/docs/next.md" && tab.previewData == files["/host/docs/next.md"] }
            try await wait {
                guard let next = self.web(in: host) else { return false }
                return try await next.evaluateJavaScript("document.querySelector('h1')?.textContent === 'Next file'") as? Bool == true
            }
        }

        @Test("The local file-tab entry restores and records its reading position")
        func localFileTabPosition() async throws {
            _ = NSApplication.shared
            let text = "# Local file\n\n" + String(repeating: "Paragraph for scrolling.\n\n", count: 150)
            let info = FileBrowserEntry(path: "/host/readme.md", name: "readme.md", kind: .markdown, size: text.utf8.count, revision: "1")
            let source = FileBrowserSource(id: "local", paneID: nil) { _ in throw FileBrowserError.message("No images in this document") }
            var offset: CGFloat = 300
            let binding = Binding<CGFloat>(get: { offset }, set: { offset = $0 })
            let host = NSHostingView(rootView: FileBrowserMarkdownPreview(text: text, info: info, source: source, savedScrollY: binding))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            try await wait {
                guard let web = web(in: host) else { return false }
                return try await web.evaluateJavaScript("Math.abs(window.scrollY - 300) < 2") as? Bool == true
            }
            let web = try #require(web(in: host))
            _ = try await web.evaluateJavaScript("window.scrollTo(0, 450); true")
            try await wait { abs(offset - 450) < 2 }
        }

        @Test("Pausing an image read preserves the document and resumes unfinished images")
        func pausedImagesResume() async throws {
            let renderer = ArtifactWebRenderer()
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = renderer.webView
            window.orderBack(nil)
            defer { renderer.stop()
                window.close()
            }
            var calls = 0
            renderer.load(content: "# Document\n\n![Image](image.svg)", kind: .markdown, dark: false, imageLoader: { _ in
                calls += 1
                if calls == 1 {
                    try await Task.sleep(for: .seconds(30))
                }
                return Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><rect width="20" height="20"/></svg>"#.utf8)
            })
            try await wait { renderer.isReady && calls == 1 }
            _ = try await renderer.webView.evaluateJavaScript("window.originalHeading = document.querySelector('h1'); true")
            renderer.pauseMarkdownImages()
            renderer.resumeMarkdownImages()
            try await wait { try await renderer.webView.evaluateJavaScript("document.querySelector('img')?.naturalWidth === 20") as? Bool == true }
            #expect(calls == 2)
            #expect(try await renderer.webView.evaluateJavaScript("window.originalHeading === document.querySelector('h1')") as? Bool == true)
        }

        private func web(in view: NSView) -> WKWebView? {
            if let web = view as? WKWebView {
                return web
            }
            return view.subviews.lazy.compactMap { web(in: $0) }.first
        }

        private func wait(_ condition: () async throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(12)
            while try !(await condition()), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(try await condition(), "Files did not reach the expected rendered state")
        }
    }
#endif
