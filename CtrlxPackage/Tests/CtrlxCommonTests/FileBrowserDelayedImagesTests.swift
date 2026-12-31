#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import Observation
    import SwiftUI
    import Testing
    import WebKit
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor @Suite(.serialized)
    struct FileBrowserDelayedImagesTests {
        @Test("Eviction and reconnect restore a checkpoint after delayed images create scrollable content", arguments: [false, true])
        func restoresAfterRebuild(reconnect: Bool) async throws {
            try await rebuild(reconnect: reconnect, input: nil)
        }

        @Test("User input cancels a pending image-dependent restore", arguments: ["wheel", "touchstart", "pointerdown", "keydown"])
        func userInputTakesPriority(input: String) async throws {
            try await rebuild(reconnect: false, input: input)
        }

        private func rebuild(reconnect: Bool, input: String?) async throws {
            _ = NSApplication.shared
            let fixture = Fixture()
            let host = NSHostingView(rootView: Surface(fixture: fixture))
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 1_000, height: 650), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer {
                fixture.releaseImages()
                fixture.tab.releasePreview()
                window.contentView = nil
                window.close()
            }
            try await wait { try await imageIsReady(in: host) }
            try await captureIsReady(fixture.tab.previewSession.capture)
            let original = try #require(web(in: host))
            _ = try await original.evaluateJavaScript("window.scrollTo(0, 900); true")
            try await wait { abs(fixture.tab.previewSession.position.scroll.y - 900) < 2 }

            fixture.holdImages = true
            if reconnect {
                fixture.connectionID = UUID()
            } else {
                fixture.visible = false
                try await wait { fixture.tab.previewSession.owner == nil }
                fixture.tab.previewSession.evict()
                fixture.visible = true
            }
            try await wait { web(in: host) !== original && !fixture.waiting.isEmpty }
            try await captureIsReady(fixture.tab.previewSession.capture)
            let rebuilt = try #require(web(in: host))
            #expect(try await rebuilt.evaluateJavaScript("window.scrollY") as? Double == 0)
            #expect(fixture.tab.previewSession.position.scroll.y == 900)
            if let input {
                _ = try await rebuilt.callAsyncJavaScript("""
                const event = type === 'keydown'
                  ? new KeyboardEvent(type, { key: 'ArrowDown', bubbles: true })
                  : new Event(type, { bubbles: true });
                document.dispatchEvent(event);
                return true;
                """, arguments: ["type": input], in: nil, contentWorld: .page)
            }
            fixture.releaseImages()
            try await wait { try await imageIsReady(in: host) }
            let expected = input == nil ? 900.0 : 0.0
            try await wait {
                let y = try await rebuilt.evaluateJavaScript("window.scrollY") as? Double ?? -1
                return abs(y - expected) < 2 && abs(fixture.tab.previewSession.position.scroll.y - expected) < 2
            }
        }

        @Observable @MainActor
        final fileprivate class Fixture {
            let tab = FileBrowserTab(path: "/fixture")
            var visible = true
            var connectionID = UUID()
            @ObservationIgnored var holdImages = false
            @ObservationIgnored var waiting: [CheckedContinuation<Void, Never>] = []
            let markdown = Data("# Delayed image\n\n![Tall image](tall.svg)\n\nEnd.".utf8)
            let image = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="400" height="2200"><rect width="400" height="2200" fill="red"/></svg>"#.utf8)

            init() {
                tab.selectedFile = "/fixture/readme.md"
            }

            var source: FileBrowserSource {
                .init(id: "Host", paneID: nil, connectionID: connectionID) { try await self.request($0) }
            }

            func releaseImages() {
                holdImages = false
                let pending = waiting
                waiting = []
                for continuation in pending {
                    continuation.resume()
                }
            }

            private func request(_ operation: FileBrowserOperation) async throws -> FileBrowserResponse {
                switch operation {
                case .list:
                    return .listing(.init(directory: "/fixture", homeDirectory: "/fixture", entries: [], nextOffset: nil, revision: "1"))
                case let .info(path):
                    let isMarkdown = path.hasSuffix(".md")
                    return .info(.init(path: path, name: (path as NSString).lastPathComponent, kind: isMarkdown ? .markdown : .text, size: isMarkdown ? markdown.count : image.count, revision: "1", canonicalPath: path, markdownImageRoot: isMarkdown ? "/fixture" : nil))
                case let .read(path, offset, revision):
                    let isMarkdown = path.hasSuffix(".md")
                    if !isMarkdown, holdImages {
                        await withCheckedContinuation { waiting.append($0) }
                    }
                    try Task.checkCancellation()
                    return .chunk(.init(path: path, revision: revision, offset: offset, data: Data((isMarkdown ? markdown : image).dropFirst(offset))))
                default: throw FileBrowserError.message("Unexpected operation")
                }
            }
        }

        private struct Surface: View {
            let fixture: Fixture
            var body: some View {
                if fixture.visible {
                    WorkspaceFileBrowserView(tab: fixture.tab, source: fixture.source)
                } else {
                    Text("Other tab")
                }
            }
        }

        private func web(in view: NSView) -> WKWebView? {
            if let web = view as? WKWebView {
                return web
            }
            return view.subviews.lazy.compactMap { web(in: $0) }.first
        }

        private func imageIsReady(in view: NSView) async throws -> Bool {
            guard let web = web(in: view) else { return false }
            return try await web.evaluateJavaScript("document.querySelector('img')?.naturalHeight === 2200") as? Bool == true
        }

        private func captureIsReady(_ capture: FilePreviewCapture) async throws {
            try await wait { (try? await capture.capture(filename: "readme.md")) != nil }
        }

        private func wait(_ condition: () async throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while try !(await condition()), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(try await condition(), "Delayed image preview did not reach the expected state")
        }
    }
#endif
