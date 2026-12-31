#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import ImageIO
    import Observation
    import SwiftUI
    import Testing
    import WebKit
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @Suite(.serialized)
    @MainActor
    struct ArtifactWebPreviewTests {
        @Test
        func previewWindowUsesLargerResizableContent() {
            _ = NSApplication.shared
            let window = NSWindow(
                contentRect: CGRect(x: -10_000, y: -10_000, width: 480, height: 600),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.orderBack(nil)
            defer { window.close() }

            ArtifactPreviewWindowSizing.configure(window, availableSize: NSSize(width: 1_200, height: 900))

            #expect(window.styleMask.contains(.resizable))
            #expect(window.contentMinSize == ArtifactPreviewWindowSizing.minimumContentSize)
            #expect(window.contentLayoutRect.size == ArtifactPreviewWindowSizing.initialContentSize(
                availableSize: NSSize(width: 1_200, height: 900)
            ))
            #expect(window.contentLayoutRect.size == NSSize(width: 960, height: 720))
            #expect(ArtifactPreviewWindowSizing.initialContentSize(
                availableSize: NSSize(width: 1_400, height: 1_100)
            ) == ArtifactPreviewWindowSizing.preferredContentSize)
            #expect(
                ArtifactPreviewWindowSizing.initialContentSize(availableSize: NSSize(width: 640, height: 480))
                    == ArtifactPreviewWindowSizing.minimumContentSize
            )
        }

        @Test
        func standalonePreviewWindowIsIndependentAndManagedByTheDesktop() throws {
            _ = NSApplication.shared
            let context = RepositoryFileContext(pluginID: "codex", sessionID: "preview", projectDirectory: "/tmp")
            let preview = TerminalArtifactPreview(
                link: .init(path: "preview.png", paneID: "%1", hostID: nil),
                context: context,
                source: .init(id: "local", paneID: "%1") { _ in
                    throw FileBrowserError.message("Preview loading is not expected in this test")
                },
                path: "/tmp/preview.png"
            )
            let controller = TerminalArtifactPreviewWindowController(
                preview: preview,
                colorScheme: .light,
                onOpenFiles: { _ in Issue.record("Unexpected Open in Files") }
            )
            let window = try #require(controller.window)
            defer { controller.close() }

            #expect(!window.isSheet)
            #expect(window.isMovable)
            #expect(window.styleMask.contains(.resizable))
            #expect(window.collectionBehavior.contains(.managed))
        }

        @Test
        func previewWindowConfigurationWaitsUntilSheetAttachment() async throws {
            _ = NSApplication.shared
            let parent = NSWindow(
                contentRect: CGRect(x: -10_000, y: -10_000, width: 1_200, height: 900),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            parent.isReleasedWhenClosed = false
            parent.orderBack(nil)

            let sheet = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 480, height: 360),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            sheet.isReleasedWhenClosed = false
            sheet.contentView = ArtifactPreviewSheetWindowConfigurator.SheetWindowView()
            defer {
                if parent.attachedSheet === sheet {
                    parent.endSheet(sheet)
                }
                sheet.close()
                parent.close()
            }

            #expect(!sheet.styleMask.contains(.resizable))
            parent.beginSheet(sheet, completionHandler: nil)

            let deadline = ContinuousClock.now + .seconds(2)
            while !sheet.styleMask.contains(.resizable), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }

            #expect(sheet.styleMask.contains(.resizable))
            #expect(sheet.contentMinSize == ArtifactPreviewWindowSizing.minimumContentSize)
            #expect(sheet.contentLayoutRect.size == ArtifactPreviewWindowSizing.initialContentSize(
                availableSize: parent.contentLayoutRect.size
            ))
        }

        @Test
        func rendersBundledDiagramsAndExportsPNGInBothThemes() async throws {
            let renderer = ArtifactWebRenderer()
            let window = mount(renderer)
            defer { renderer.stop()
                window.close()
            }
            for source in [
                "flowchart LR\n A[终端] --> B[预览]\n B --> C[返回]",
                "sequenceDiagram\n participant A as Viewer\n participant B as Host\n A->>B: Read file\n B-->>A: Encrypted bytes",
                "classDiagram\n Animal <|-- Duck\n Animal: +String name",
                "stateDiagram-v2\n [*] --> Loading\n Loading --> Ready",
            ] {
                for dark in [false, true] {
                    renderer.load(content: source, kind: .mermaid, dark: dark)
                    try await wait(renderer)
                    #expect(renderer.error == nil, "\(source): \(renderer.error ?? "")")
                    let png = try #require(renderer.png)
                    try saveEvidence(png, name: "\(source.components(separatedBy: .newlines)[0].replacingOccurrences(of: " ", with: "-"))-\(dark ? "dark" : "light").png")
                    let image = try #require(NSBitmapImageRep(data: png))
                    #expect(image.pixelsWide > 50 && image.pixelsHigh > 50)
                    #expect(image.pixelsWide <= 4_096 && image.pixelsHigh <= 4_096)
                    let pixel = try #require(image.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB))
                    #expect(dark ? pixel.redComponent < 0.3 : pixel.redComponent > 0.8)
                }
            }
        }

        @Test
        func mountedPreviewReloadsHostBytesWhenRefreshIsPressed() async throws {
            NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let path = "/Host/worktree/diagram.mmd"
            var data = Data("flowchart LR\n A[Original] --> B[Open]".utf8)
            var revision = "1"
            var deleted = false
            let context = RepositoryFileContext(pluginID: "codex", sessionID: "preview-test", projectDirectory: "/Host/worktree")
            let source = FileBrowserSource(id: "isolated-host", paneID: "%1") { operation in
                switch operation {
                case .repositoryInfo,
                     .info:
                    if deleted {
                        throw FileBrowserError.message("The file has been deleted.")
                    }
                    return .info(.init(path: path, name: "diagram.mmd", kind: .text, size: data.count, revision: revision))
                case let .read(path, offset, requestedRevision):
                    #expect(requestedRevision == revision)
                    return .chunk(.init(path: path, revision: revision, offset: offset, data: data))
                default:
                    throw FileBrowserError.message("Preview must not open a Files tab")
                }
            }
            let preview = TerminalArtifactPreview(link: .init(path: "diagram.mmd", paneID: "%1", hostID: "isolated-host"), context: context, source: source, path: path)
            let controller = TerminalArtifactPreviewWindowController(preview: preview, colorScheme: .light) { _ in
                Issue.record("Unexpected Open in Files")
            }
            let window = try #require(controller.window)
            window.setFrameOrigin(.init(x: -10_000, y: -10_000))
            window.orderBack(nil)
            defer { window.close() }
            let hosting = try #require(window.contentView)
            let view = try await waitForRenderedLabel("Original", in: hosting)
            #expect(view.bounds.width > 400 && view.bounds.height > 200)

            data = Data("flowchart LR\n A[Refreshed] --> B[Open]".utf8)
            revision = "2"
            try pressRefresh(in: window)

            let refreshed = try await waitForRenderedLabel("Refreshed", in: hosting)
            #expect(refreshed === view)
            let image = try await refreshed.takeSnapshot(configuration: nil)
            let tiff = try #require(image.tiffRepresentation)
            let png = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
            try saveEvidence(png, name: "mounted-sheet-content.png")

            deleted = true
            try pressRefresh(in: window)
            for _ in 0..<100 {
                if accessibilityElement("artifact-preview-error", in: window) != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(accessibilityElement("artifact-preview-error", in: window) != nil)
        }

        private func pressRefresh(in window: NSWindow) throws {
            let button = try #require(accessibilityElement("artifact-preview-refresh", in: window))
            let press = NSSelectorFromString("accessibilityPerformPress")
            let method = try #require(button.method(for: press))
            _ = unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(button, press)
        }

        private func waitForRenderedLabel(_ label: String, in hosting: NSView) async throws -> WKWebView {
            let deadline = ContinuousClock.now + .seconds(25)
            while ContinuousClock.now < deadline {
                if let view = webView(in: hosting), (try? await view.evaluateJavaScript("document.querySelector('#content > svg')?.textContent.includes('\(label)')")) as? Bool == true {
                    return view
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw FileBrowserError.message("The preview did not render \(label).")
        }

        private func accessibilityElement(_ id: String, in node: NSObject) -> NSObject? {
            let identifier = NSSelectorFromString("accessibilityIdentifier")
            if node.responds(to: identifier), node.perform(identifier)?.takeUnretainedValue() as? String == id {
                return node
            }
            let children = NSSelectorFromString("accessibilityChildren")
            let elements = node.responds(to: children) ? node.perform(children)?.takeUnretainedValue() as? [NSObject] ?? [] : []
            return (elements + ((node as? NSView)?.subviews ?? [])).lazy.compactMap { accessibilityElement(id, in: $0) }.first
        }

        private func webView(in view: NSView) -> WKWebView? {
            if let web = view as? WKWebView {
                return web
            }
            return view.subviews.lazy.compactMap { webView(in: $0) }.first
        }

        private func saveEvidence(_ data: Data, name: String) throws {
            guard let directory = ProcessInfo.processInfo.environment["CTRLX_PREVIEW_EVIDENCE"] else { return }
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
        }

        @Test(arguments: [false, true])
        func svgExportsLocalReferencesAtViewBoxResolutionWithTransparency(dark: Bool) async throws {
            let renderer = ArtifactWebRenderer()
            let window = mount(renderer)
            defer {
                renderer.stop()
                window.close()
            }
            let source = """
            <svg xmlns="http://www.w3.org/2000/svg" width="100%" viewBox="0 0 2400 600" onload="window.injected = true">
              <script>window.injected = true</script>
              <foreignObject><div>Unsafe</div></foreignObject>
              <use href="https://example.com/foreign.svg#item"/>
              <defs><rect id="mark" width="1200" height="600" fill="red"/></defs>
              <use href="#mark"/>
            </svg>
            """
            renderer.load(content: source, kind: .svg, dark: dark)
            try await wait(renderer)

            #expect(renderer.error == nil)
            let png = try #require(renderer.png)
            let image = try #require(NSBitmapImageRep(data: png))
            #expect(image.pixelsWide == 4_096 && image.pixelsHigh == 1_024)
            let red = try #require(image.colorAt(x: 100, y: 100))
            #expect(red.redComponent > 0.9 && red.greenComponent < 0.1 && red.blueComponent < 0.1 && red.alphaComponent == 1)
            let transparent = try #require(image.colorAt(x: 3_600, y: 100))
            #expect(transparent.alphaComponent == 0)
            let sanitized = try await renderer.webView.callAsyncJavaScript(
                "return new XMLSerializer().serializeToString(sanitizeSVG(content));",
                arguments: ["content": source], in: nil, contentWorld: .page
            ) as? String
            let document = try #require(sanitized)
            for fragment in ["<script", "onload=", "<foreignObject", "example.com"] {
                #expect(!document.contains(fragment), "\(document)")
            }
            let executed = try await renderer.webView.evaluateJavaScript("window.injected === true || document.querySelector('#content svg') !== null") as? Bool
            #expect(executed == false)

            renderer.load(content: "Not an SVG", kind: .svg, dark: dark)
            try await wait(renderer)
            #expect(renderer.error != nil && renderer.png == nil)
        }

        @Test
        func tinyAnimatedSVGShowsTheSamePNGItExports() async throws {
            let renderer = ArtifactWebRenderer()
            let window = mount(renderer)
            defer {
                renderer.stop()
                window.close()
            }
            let source = """
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1 1">
              <style>
                @keyframes swap { from { fill: red; } to { fill: blue; } }
                rect { animation: swap 1s infinite; }
              </style>
              <rect width="1" height="1" fill="red"/>
            </svg>
            """
            renderer.load(content: source, kind: .svg, dark: false)
            try await wait(renderer)

            let png = try #require(renderer.png)
            let image = try #require(NSBitmapImageRep(data: png))
            #expect(image.pixelsWide == 4_096 && image.pixelsHigh == 4_096)
            let preview = try await renderer.webView.evaluateJavaScript("document.querySelector('#content > img')?.src ?? ''") as? String
            #expect(preview == "data:image/png;base64," + png.base64EncodedString())
        }

        @Test
        func rejectsInvalidMermaidAndCanRenderAgain() async throws {
            let renderer = ArtifactWebRenderer()
            let window = mount(renderer)
            defer { renderer.stop()
                window.close()
            }
            renderer.load(content: "This is not Mermaid", kind: .mermaid, dark: false)
            try await wait(renderer)
            #expect(renderer.error != nil && renderer.png == nil)
            renderer.load(content: "graph TD; A-->B", kind: .mermaid, dark: false)
            try await wait(renderer)
            #expect(renderer.isReady && renderer.error == nil)
        }

        @Test
        func sourceCannotExecuteScriptsAndImagesUseTheSameViewer() async throws {
            let renderer = ArtifactWebRenderer()
            let window = mount(renderer)
            defer { renderer.stop()
                window.close()
            }
            renderer.load(content: "graph TD\n A[\"</script><script>window.injected=true</script>\"] --> B[Safe]", kind: .mermaid, dark: false)
            try await wait(renderer)
            #expect(renderer.isReady, "\(renderer.error ?? "")")
            let injected = try await renderer.webView.evaluateJavaScript("window.injected === true") as? Bool
            #expect(injected == false)
            let png = try #require(renderer.png)
            try renderer.load(content: ArtifactPreviewImage.png(from: png).base64EncodedString(), kind: .image, dark: true)
            try await wait(renderer)
            #expect(renderer.isReady && renderer.png != nil)
            renderer.webView.setMagnification(2, centeredAt: .zero)
            renderer.fit()
            #expect(renderer.webView.magnification == 1)
        }

        private func wait(_ renderer: ArtifactWebRenderer) async throws {
            let deadline = ContinuousClock.now + .seconds(25)
            while !renderer.isReady && renderer.error == nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(renderer.isReady || renderer.error != nil, "Renderer did not complete")
        }

        @Test
        func markdownRendersTextDiagramsImagesAndKeepsFailedDiagramSource() async throws {
            let renderer = ArtifactWebRenderer()
            let window = mount(renderer)
            defer { renderer.stop()
                window.close()
            }
            renderer.load(content: "graph LR; A-->B", kind: .mermaid, dark: false)
            try await wait(renderer)
            let image = try #require(renderer.png)
            let source = """
            # 完整阅读
            **Bold** and [section](#完整阅读).

            | 项目 | 状态 |
            | --- | --- |
            | Markdown | Ready |

            - [x] Task

            ![本地图](images/test.png)
            ![矢量图](images/test.svg)
            ![缺失图](missing.png)

            ```mermaid
            flowchart LR
              A[正文] --> B[图表]
            ```

            ```mermaid
            not a diagram
            ```

            ```swift
            print("hello")
            ```
            """
            for dark in [false, true] {
                renderer.load(content: source, kind: .markdown, dark: dark, imageLoader: { reference in
                    if reference == "images/test.svg" {
                        return Data("""
                        <svg xmlns="http://www.w3.org/2000/svg" width="200" height="50">
                          <script>window.injected=true</script>
                          <foreignObject><div>Unsafe</div></foreignObject>
                          <use href="https://example.com/external.svg#icon"/>
                          <rect width="200" height="50" fill="teal"/>
                          <text x="10" y="30" fill="white">SVG 图片</text>
                        </svg>
                        """.utf8)
                    }
                    guard reference == "images/test.png" else { throw FileBrowserError.message("Image missing") }
                    return image
                })
                try await wait(renderer)
                let deadline = ContinuousClock.now + .seconds(10)
                while ContinuousClock.now < deadline {
                    if try (await renderer.webView.evaluateJavaScript("document.querySelector('img[src^=\"data:image/png\"]') !== null && document.querySelector('img[src^=\"data:image/svg+xml\"]') !== null && document.body.textContent.includes('Image missing')")) as? Bool == true {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(25))
                }
                let state = try await renderer.webView.evaluateJavaScript("""
                ({ heading: document.querySelector('h1').textContent,
                   table: !!document.querySelector('table'),
                   diagram: !!document.querySelector('.markdown-diagram svg'),
                   source: document.body.textContent.includes('not a diagram'),
                   code: !!document.querySelector('code.language-swift'),
                   image: !!document.querySelector('img[src^="data:image/png"]'),
                   svg: !!document.querySelector('img[src^="data:image/svg+xml"]'),
                   safeSVG: !/script|foreignObject|https:/.test(atob(document.querySelector('img[src^="data:image/svg+xml"]').src.split(',')[1])),
                   failure: document.body.textContent.includes('Image missing'),
                   task: document.querySelector('input[type="checkbox"]').disabled,
                   dark: document.body.classList.contains('dark') })
                """) as? [String: Any]
                #expect(state?["heading"] as? String == "完整阅读")
                for key in ["table", "diagram", "source", "code", "image", "svg", "safeSVG", "failure", "task"] {
                    #expect(state?[key] as? Bool == true, "\(key)")
                }
                #expect(state?["dark"] as? Bool == dark)
                #expect(renderer.png == nil)
                let snapshot = try await renderer.webView.takeSnapshot(configuration: nil)
                let tiff = try #require(snapshot.tiffRepresentation)
                try saveEvidence(#require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])), name: dark ? "markdown-dark.png" : "markdown-light.png")
            }
        }

        @Test
        func markdownHeadingLinksUseTheRenderedHeadingID() async throws {
            let renderer = ArtifactWebRenderer()
            let window = mount(renderer)
            defer { renderer.stop()
                window.close()
            }
            renderer.load(content: """
            ## Overview

            [Jump](#Overview)
            """, kind: .markdown, dark: false)
            try await wait(renderer)
            let state = try await renderer.webView.evaluateJavaScript("""
            (() => {
                const heading = document.querySelector('h2');
                let scrolled = null;
                heading.scrollIntoView = () => { scrolled = heading.id; };
                document.querySelector('a[href="#Overview"]').click();
                return { heading: heading.id, scrolled };
            })()
            """) as? [String: Any]
            #expect(state?["heading"] as? String == "md-overview")
            #expect(state?["scrolled"] as? String == "md-overview")
        }

        @Test
        func markdownRendersReadmeHTMLWithHostImagesAndIndependentLinks() async throws {
            let renderer = ArtifactWebRenderer()
            let window = mount(renderer)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            defer {
                renderer.stop()
                window.close()
            }
            let source = """
            <div align="center">
            <img src="images/logo.png" alt="CtrlX" width="88" />

            # CtrlX

            <sub>**工作台** · Mac 与 iPhone</sub>

            </div>

            <table><tr>
            <td width="50%"><strong>Agent + Browser</strong><br />
            <a href="docs/demo.mp4"><img src="images/screen%20one.png?x=1&amp;y=2" alt="Browser" width="100%" /></a></td>
            <td width="50%"><strong>Agent + Simulator</strong><br />
            <img src="images/simulator.png" alt="Simulator" width="100%" /></td>
            </tr></table>

            <details><summary>查看说明</summary>

            - **原生**工具
            - [说明](docs/guide.md)

            </details>

            ![Repeated](images/logo.png)

            ```html
            <table><tr><td>Example</td></tr></table>
            ```
            """
            for dark in [false, true] {
                for width in [800, 390] {
                    window.setContentSize(NSSize(width: width, height: 1_000))
                    var requested: [String] = []
                    var opened: [String] = []
                    renderer.load(content: source, kind: .markdown, dark: dark, imageLoader: { reference in
                        requested.append(reference)
                        return png
                    }, openLink: { opened.append($0) })
                    try await wait(renderer)
                    try await waitUntil {
                        try await renderer.webView.evaluateJavaScript("document.querySelectorAll('img[src]').length === 4 && !document.querySelector('.markdown-error')") as? Bool == true
                    }
                    #expect(Set(requested) == ["images/logo.png", "images/screen%20one.png?x=1&y=2", "images/simulator.png"])
                    #expect(requested.count == 3)
                    let state = try await renderer.webView.evaluateJavaScript("""
                    (() => {
                        const details = document.querySelector('details');
                        const initiallyClosed = !details.open;
                        details.querySelector('summary').click();
                        const cells = [...document.querySelectorAll('td')];
                        const centered = document.querySelector('div[align="center"]').getBoundingClientRect();
                        const logo = document.querySelector('img[alt="CtrlX"]').getBoundingClientRect();
                        return {
                            heading: document.querySelector('div[align="center"] h1')?.textContent === 'CtrlX',
                            aligned: Math.abs((logo.left + logo.right) - (centered.left + centered.right)) < 1,
                            formatted: document.querySelector('sub strong')?.textContent === '工作台',
                            table: cells.length === 2 && cells.every(cell => cell.getAttribute('width') === '50%'),
                            logo: document.querySelector('img[alt="CtrlX"]').getBoundingClientRect().width === 88,
                            boundedImages: cells.every(cell => cell.querySelector('img').getBoundingClientRect().width <= cell.clientWidth),
                            fits: document.documentElement.scrollWidth <= window.innerWidth,
                            expands: initiallyClosed && details.open && details.querySelectorAll('li').length === 2,
                            literalCode: document.querySelector('pre code.language-html')?.textContent.includes('<table>'),
                            noRawTags: !document.querySelector('#content').innerText.split('<table>')[0].includes('<td')
                        };
                    })()
                    """) as? [String: Bool]
                    for key in ["heading", "aligned", "formatted", "table", "logo", "boundedImages", "fits", "expands", "literalCode", "noRawTags"] {
                        #expect(state?[key] == true, "\(key), dark=\(dark), width=\(width)")
                    }
                    _ = try await renderer.webView.evaluateJavaScript("document.querySelector('td a').click()")
                    try await waitUntil { opened == ["docs/demo.mp4"] }
                    let snapshot = try await renderer.webView.takeSnapshot(configuration: nil)
                    let tiff = try #require(snapshot.tiffRepresentation)
                    try saveEvidence(#require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])), name: "markdown-html-\(dark ? "dark" : "light")-\(width).png")
                }
            }
        }

        @Test
        func markdownSanitizesHTMLAndNeverFetchesImagesFromWebKit() async throws {
            let renderer = ArtifactWebRenderer()
            let window = mount(renderer)
            defer { renderer.stop()
                window.close()
            }
            renderer.load(content: """
            # Safe
            <script>window.injected=true</script>
            <iframe src="https://example.com"></iframe>
            <img src="https://example.com/image.png" onerror="window.injected=true" srcset="https://example.com/other.png 2x">
            ![Remote](https://example.com/remote.png)
            [Danger](javascript:alert(1))
            [File](../README.md)
            [Web](https://example.com)
            <style>body { display:none }</style>
            <link rel="stylesheet" href="https://example.com/style.css">
            <meta http-equiv="refresh" content="0;url=https://example.com">
            <base href="https://example.com/">
            <object data="https://example.com/file"></object>
            <video poster="https://example.com/poster.png"><source src="https://example.com/video.mp4"></video>
            <form action="https://example.com"><input autofocus value="Secret"><button>Submit</button></form>
            <div id="content" class="markdown-error" style="display:none" onclick="window.injected=true">Visible</div>
            <details open ontoggle="window.injected=true"><summary>Safe disclosure</summary>Content</details>
            <svg><a href="javascript:alert(1)">SVG</a></svg>
            """, kind: .markdown, dark: false)
            try await wait(renderer)
            let state = try await renderer.webView.evaluateJavaScript("""
            ({ script: window.injected === true,
               unsafe: !!document.querySelector('#content script, #content iframe, #content style, #content link, #content meta, #content base, #content object, #content video, #content source, #content form, #content button, #content input, #content svg, #content [style], #content [onclick], [ontoggle], img[onerror], img[srcset]'),
               remote: !!document.querySelector('img[src^="https:"], a[href^="javascript:"]'),
               clobbered: document.querySelectorAll('#content').length !== 1 || !!document.querySelector('div.markdown-error'),
               network: performance.getEntriesByType('resource').some(entry => /^https?:/.test(entry.name)),
               links: Array.from(document.querySelectorAll('a[href]')).every(a => a.getAttribute('href').startsWith('ctrlx-preview://link?')) })
            """) as? [String: Bool]
            #expect(state?["script"] == false && state?["unsafe"] == false && state?["remote"] == false)
            #expect(state?["clobbered"] == false && state?["network"] == false)
            #expect(state?["links"] == true)
        }

        @Test
        func markdownImagesLoadConcurrentlyWithoutWaitingForTheFirstImage() async throws {
            let renderer = ArtifactWebRenderer()
            let window = mount(renderer)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            var pending: [String: CheckedContinuation<Data, any Error>] = [:]
            var requested: [String] = []
            var holdsImages = true
            var active = 0
            var maximumActive = 0
            defer {
                renderer.stop()
                for continuation in pending.values {
                    continuation.resume(throwing: CancellationError())
                }
                window.close()
            }
            let source = "# Gallery\n" + (0..<8).map {
                $0.isMultiple(of: 2) ? "<img src=\"\($0).png\" alt=\"Image \($0)\">" : "![Image \($0)](\($0).png)"
            }.joined(separator: "\n\n") + "\n\n<img src=\"1.png\" alt=\"Repeated\">"
            renderer.load(content: source, kind: .markdown, dark: false, imageLoader: { reference in
                requested.append(reference)
                active += 1
                maximumActive = max(maximumActive, active)
                defer { active -= 1 }
                if reference == "5.png" {
                    throw FileBrowserError.message("Image missing")
                }
                if holdsImages {
                    return try await withCheckedThrowingContinuation { pending[reference] = $0 }
                }
                return png
            })
            try await wait(renderer)
            try await waitUntil { pending.count == 4 }
            #expect(Set(requested) == Set((0..<4).map { "\($0).png" }))
            #expect(renderer.isReady)

            // Keep image 0 suspended: image 1 must display and free a slot for image 4.
            let secondImage = pending.removeValue(forKey: "1.png")
            try #require(secondImage).resume(returning: png)
            try await waitUntil {
                guard pending["4.png"] != nil else { return false }
                return try await renderer.webView.evaluateJavaScript(
                    "document.querySelector('img[alt=\"Image 1\"]').complete && document.querySelector('img[alt=\"Image 1\"]').naturalWidth > 0"
                ) as? Bool == true
            }
            #expect(pending["0.png"] != nil)
            holdsImages = false
            let waiting = pending
            pending.removeAll()
            for continuation in waiting.values {
                continuation.resume(returning: png)
            }
            try await waitUntil {
                try await renderer.webView.evaluateJavaScript(
                    "document.querySelectorAll('img[src]').length === 8 && document.querySelectorAll('.markdown-error').length === 1 && document.querySelector('.markdown-error').textContent.includes('Image missing')"
                ) as? Bool == true
            }
            #expect(requested.count == 8)
            #expect(maximumActive == 4)
            #expect(renderer.error == nil)
        }

        @Test
        func markdownIsReadableDuringImageLoadingAndRejectsLateResults() async throws {
            let renderer = ArtifactWebRenderer()
            let window = mount(renderer)
            var pending: [CheckedContinuation<Data, Never>] = []
            var requested = 0
            defer { renderer.stop()
                for continuation in pending {
                    continuation.resume(returning: Data())
                }
                window.close()
            }
            let source = "# Old document\n" + (0..<30).map {
                $0.isMultiple(of: 2) ? "<img src=\"\($0).png\" alt=\"Image\">" : "![Image](\($0).png)"
            }.joined(separator: "\n\n")
            renderer.load(content: source, kind: .markdown, dark: false, imageLoader: { _ in
                requested += 1
                return await withCheckedContinuation { pending.append($0) }
            })
            try await wait(renderer)
            try await waitUntil { pending.count == 4 }
            #expect(try await renderer.webView.evaluateJavaScript("document.querySelector('h1').textContent") as? String == "Old document")
            #expect(try await renderer.webView.evaluateJavaScript("Array.from(document.querySelectorAll('.markdown-error')).filter(e => e.textContent.includes('at most 24')).length") as? Int == 6)
            renderer.load(content: "# New document", kind: .markdown, dark: true)
            for continuation in pending {
                continuation.resume(returning: Data())
            }
            pending.removeAll()
            try await wait(renderer)
            #expect(requested == 4)
            #expect(renderer.error == nil)
            #expect(try await renderer.webView.evaluateJavaScript("document.querySelector('h1').textContent") as? String == "New document")
            #expect(try await renderer.webView.evaluateJavaScript("document.querySelector('img') === null") as? Bool == true)
        }

        @Test
        func reconnectRetriesOnlyDisconnectedImagesAndKeepsTheDocument() async throws {
            let renderer = ArtifactWebRenderer()
            let window = mount(renderer)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            let svg = Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"20\" height=\"10\"><rect width=\"20\" height=\"10\" fill=\"red\"/></svg>".utf8)
            var connection: UUID? = UUID()
            var attempts: [String: Int] = [:]
            defer { renderer.stop()
                window.close()
            }
            renderer.load(content: """
            # Document
            <details><summary>Details</summary>Kept open</details>

            ![Good](good.png)

            ![Disconnected](retry.svg)

            ![Duplicate](retry.svg)

            ![Missing](missing.png)

            ![Invalid](invalid.png)
            """, kind: .markdown, dark: false, imageLoader: { reference in
                attempts[reference, default: 0] += 1
                switch reference {
                case "retry.svg":
                    if attempts[reference] == 1 {
                        throw TerminalArtifactPreview.ConnectionUnavailable(message: "Host is offline")
                    }
                    return svg
                case "missing.png": throw FileBrowserError.message("File missing")
                case "invalid.png": return Data([0])
                default: return png
                }
            }, imageConnectionID: { connection })
            try await wait(renderer)
            try await waitUntil {
                try await renderer.webView.evaluateJavaScript("document.querySelector('img[alt=Good]').naturalWidth > 0 && document.body.textContent.includes('Host is offline') && document.body.textContent.includes('cannot be decoded')") as? Bool == true
            }
            _ = try await renderer.webView.evaluateJavaScript("window.originalHeading = document.querySelector('h1'); document.querySelector('summary').click(); true")
            renderer.retryImagesAfterReconnect()
            #expect(attempts["retry.svg"] == 1)
            connection = nil
            renderer.retryImagesAfterReconnect()
            #expect(attempts["retry.svg"] == 1)
            connection = UUID()
            renderer.retryImagesAfterReconnect()
            renderer.retryImagesAfterReconnect()
            try await waitUntil {
                try await renderer.webView.evaluateJavaScript("document.querySelectorAll('img[src]').length === 3 && !document.body.textContent.includes('Host is offline')") as? Bool == true
            }
            #expect(attempts == ["good.png": 1, "retry.svg": 2, "missing.png": 1, "invalid.png": 1])
            #expect(try await renderer.webView.evaluateJavaScript("document.querySelector('h1') === window.originalHeading && document.querySelector('details').open") as? Bool == true)
            #expect(renderer.error == nil)
        }

        @Test
        func reconnectDuringTheInitialBatchUsesTheSameFourImageSlots() async throws {
            let renderer = ArtifactWebRenderer()
            let window = mount(renderer)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            var connection: UUID? = UUID()
            var attempts: [String: Int] = [:]
            var pending: [CheckedContinuation<Data, any Error>] = []
            var holdsImages = true
            var active = 0
            var maximumActive = 0
            defer {
                renderer.stop()
                pending.forEach { $0.resume(throwing: CancellationError()) }
                window.close()
            }
            renderer.load(content: (0..<8).map { "![Image](\($0).png)" }.joined(separator: "\n\n"), kind: .markdown, dark: false, imageLoader: { reference in
                attempts[reference, default: 0] += 1
                active += 1
                maximumActive = max(active, maximumActive)
                defer { active -= 1 }
                if reference == "0.png", attempts[reference] == 1 {
                    throw TerminalArtifactPreview.ConnectionUnavailable(message: "Disconnected")
                }
                if holdsImages {
                    return try await withCheckedThrowingContinuation { pending.append($0) }
                }
                return png
            }, imageConnectionID: { connection })
            try await wait(renderer)
            try await waitUntil { pending.count == 4 }
            connection = UUID()
            renderer.retryImagesAfterReconnect()
            #expect(attempts["0.png"] == 1)
            holdsImages = false
            let waiting = pending
            pending.removeAll()
            waiting.forEach { $0.resume(returning: png) }
            try await waitUntil {
                try await renderer.webView.evaluateJavaScript("document.querySelectorAll('img[src]').length === 8 && !document.querySelector('.markdown-error')") as? Bool == true
            }
            #expect(maximumActive == 4)
            #expect(attempts["0.png"] == 2 && attempts.values.reduce(0, +) == 9)
        }

        @Test
        func changingTheDocumentDiscardsAnInFlightReconnectRetry() async throws {
            let renderer = ArtifactWebRenderer()
            let window = mount(renderer)
            var connection: UUID? = UUID()
            var pending: CheckedContinuation<Data, Never>?
            var attempts = 0
            defer { renderer.stop()
                pending?.resume(returning: Data())
                window.close()
            }
            renderer.load(content: "# Old\n![Image](retry.svg)", kind: .markdown, dark: false, imageLoader: { _ in
                attempts += 1
                if attempts == 1 {
                    throw TerminalArtifactPreview.ConnectionUnavailable(message: "Disconnected")
                }
                return await withCheckedContinuation { pending = $0 }
            }, imageConnectionID: { connection })
            try await wait(renderer)
            try await waitUntil {
                try await renderer.webView.evaluateJavaScript("document.body.textContent.includes('Disconnected')") as? Bool == true
            }
            connection = UUID()
            renderer.retryImagesAfterReconnect()
            try await waitUntil { pending != nil }
            renderer.load(content: "# New", kind: .markdown, dark: true)
            pending?.resume(returning: Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"20\" height=\"10\"/>".utf8))
            pending = nil
            try await wait(renderer)
            renderer.retryImagesAfterReconnect()
            #expect(attempts == 2)
            #expect(try await renderer.webView.evaluateJavaScript("document.querySelector('h1').textContent === 'New' && !document.querySelector('img')") as? Bool == true)
            #expect(renderer.error == nil)
        }

        @Test(arguments: [false, true])
        func mountedMarkdownAutomaticallyRetriesAfterTheHostReconnects(followingLink: Bool) async throws {
            let fixture = ReconnectingPreviewFixture()
            let original = fixture.preview
            let preview = try followingLink
                ? original.replacingFile(with: .init(path: "next.md", paneID: "%1", hostID: "Host A"), resolvedPath: "/Host/repo/next.md")
                : original
            let controller = TerminalArtifactPreviewWindowController(preview: preview, colorScheme: .light) { _ in Issue.record("Unexpected navigation") }
            let window = try #require(controller.window)
            window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
            window.orderBack(nil)
            defer { controller.close() }
            let hosting = try #require(window.contentView)
            try await waitUntil {
                guard let web = webView(in: hosting) else { return false }
                return try await web.evaluateJavaScript("document.querySelector('h1')?.textContent === 'Document' && document.body.textContent.includes('Not connected')") as? Bool == true
            }
            let web = try #require(webView(in: hosting))
            _ = try await web.evaluateJavaScript("window.originalHeading = document.querySelector('h1'); true")
            fixture.workspaceReady = false
            fixture.connectionID = UUID()
            _ = try await web.evaluateJavaScript("document.querySelector('h1')?.textContent ?? ''")
            #expect(fixture.imageReads == 1)
            fixture.workspaceReady = true
            try await waitUntil {
                try await web.evaluateJavaScript("document.querySelector('img')?.naturalWidth === 20 && !document.querySelector('.markdown-error')") as? Bool == true
            }
            #expect(fixture.imageReads == 2)
            #expect(fixture.documentReads == 1)
            #expect(try await web.evaluateJavaScript("document.querySelector('h1') === window.originalHeading") as? Bool == true)
        }

        @MainActor @Observable
        final fileprivate class ReconnectingPreviewFixture {
            var connectionID: UUID? = UUID()
            var workspaceReady = true
            var imageReads = 0
            var documentReads = 0
            private let context = RepositoryFileContext(pluginID: "codex", sessionID: "preview", projectDirectory: "/Host/repo")
            private let markdown = Data("# Document\n\n![Architecture](retry.svg)".utf8)
            private let svg = Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"20\" height=\"10\"><rect width=\"20\" height=\"10\" fill=\"red\"/></svg>".utf8)

            var preview: TerminalArtifactPreview {
                .init(link: .init(path: "README.md", paneID: "%1", hostID: "Host A"), context: context, path: "/Host/repo/README.md", connectionGeneration: { self.workspaceReady ? self.connectionID : nil }) {
                    guard self.connectionID != nil else { throw TerminalArtifactPreview.ConnectionUnavailable(message: "Host is offline") }
                    return .init(id: "Host A", paneID: "%1") { try self.request($0) }
                }
            }

            private func request(_ operation: FileBrowserOperation) throws -> FileBrowserResponse {
                switch operation {
                case let .repositoryInfo(path, _): return .info(info("/Host/repo/" + path))
                case let .info(path): return .info(info(path))
                case let .read(path, offset, revision):
                    if path.hasSuffix(".svg") {
                        imageReads += 1
                        if imageReads == 1 {
                            connectionID = nil
                            throw ViewerRelayClientError.notConnected
                        }
                    } else {
                        documentReads += 1
                    }
                    let data = path.hasSuffix(".svg") ? svg : markdown
                    return .chunk(.init(path: path, revision: revision, offset: offset, data: data))
                default: throw FileBrowserError.message("Unexpected file request")
                }
            }

            private func info(_ path: String) -> FileBrowserEntry {
                .init(path: path, name: (path as NSString).lastPathComponent, kind: .text, size: path.hasSuffix(".svg") ? svg.count : markdown.count, revision: "1")
            }
        }

        private func waitUntil(_ condition: @MainActor () async throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while try !(await condition()), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(try await condition(), "Image loading did not reach the expected state")
        }

        private func mount(_ renderer: ArtifactWebRenderer) -> NSWindow {
            _ = NSApplication.shared
            let window = NSWindow(
                contentRect: CGRect(x: -10_000, y: -10_000, width: 800, height: 600),
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = renderer.webView
            window.orderBack(nil)
            return window
        }
    }
#endif
