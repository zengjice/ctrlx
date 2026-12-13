#if os(macOS) || os(iOS)
    import Foundation
    import ImageIO
    import Observation
    import SwiftUI
    import UniformTypeIdentifiers
    import WebKit

    @MainActor @Observable
    final class ArtifactWebRenderer: NSObject, WKNavigationDelegate {
        enum ContentKind: String { case image, svg, mermaid, markdown }
        private(set) var isReady = false
        private(set) var error: String?
        private(set) var png: Data?
        @ObservationIgnored let webView: WKWebView
        @ObservationIgnored private var navigation: WKNavigation?
        @ObservationIgnored private var renderTask: Task<Void, Never>?
        @ObservationIgnored private var imageRetryTask: Task<Void, Never>?
        @ObservationIgnored private var timeoutTask: Task<Void, Never>?
        @ObservationIgnored private var generation = UUID()
        @ObservationIgnored private var payload: (content: String, kind: ContentKind, dark: Bool)?
        @ObservationIgnored private var imageLoader: (@MainActor (String) async throws -> Data)?
        @ObservationIgnored private var imageConnectionID: @MainActor () -> UUID? = { nil }
        @ObservationIgnored private var imageReferences: [String] = []
        @ObservationIgnored private var completedImages: Set<String> = []
        @ObservationIgnored var onScroll: (@MainActor (CGPoint) -> Void)?
        private struct FailedImage {
            let connectionID: UUID?
        }

        @ObservationIgnored private var failedImages: [String: FailedImage] = [:]
        @ObservationIgnored private var loadingImages = false
        @ObservationIgnored private var openLink: (@MainActor (String) -> Void)?

        override init() {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
            self.webView = WKWebView(frame: .zero, configuration: configuration)
            super.init()
            let scroll = ArtifactScrollHandler()
            scroll.renderer = self
            configuration.userContentController.add(scroll, name: "artifactScroll")
            #if os(macOS)
                webView.allowsMagnification = true
            #else
                webView.isOpaque = false
                webView.backgroundColor = .clear
                let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
                doubleTap.numberOfTapsRequired = 2
                doubleTap.delegate = self
                webView.addGestureRecognizer(doubleTap)
            #endif
        }

        func load(
            content: String,
            kind: ContentKind,
            dark: Bool,
            imageLoader: (@MainActor (String) async throws -> Data)? = nil,
            imageConnectionID: @escaping @MainActor () -> UUID? = { nil },
            openLink: (@MainActor (String) -> Void)? = nil
        ) {
            reset()
            payload = (content, kind, dark)
            self.imageLoader = imageLoader
            self.imageConnectionID = imageConnectionID
            self.openLink = openLink
            #if os(macOS)
                webView.underPageBackgroundColor = dark ? NSColor(white: 0.118, alpha: 1) : .white
            #else
                webView.underPageBackgroundColor = dark ? UIColor(white: 0.118, alpha: 1) : .white
            #endif
            guard let url = Bundle.module.url(forResource: "index", withExtension: "html", subdirectory: "ArtifactPreview") else {
                error = "The preview renderer is missing. Reinstall CtrlX."
                return
            }
            webView.navigationDelegate = self
            navigation = webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
            let token = generation
            timeoutTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard let self, self.generation == token, !self.isReady else { return }
                self.stop()
                self.error = "The preview took too long to render. Try a smaller file."
            }
        }

        func reset() {
            stop()
            isReady = false
            error = nil
            png = nil
        }

        func stop() {
            generation = UUID()
            renderTask?.cancel()
            renderTask = nil
            imageRetryTask?.cancel()
            imageRetryTask = nil
            imageReferences = []
            completedImages = []
            onScroll = nil
            failedImages = [:]
            loadingImages = false
            timeoutTask?.cancel()
            timeoutTask = nil
            webView.stopLoading()
            webView.navigationDelegate = nil
        }

        func fit() {
            #if os(macOS)
                webView.setMagnification(1, centeredAt: .zero)
            #else
                webView.scrollView.setZoomScale(webView.scrollView.minimumZoomScale, animated: true)
                webView.scrollView.setContentOffset(.zero, animated: true)
            #endif
        }

        #if os(iOS)
            @objc
            private func doubleTap(_ recognizer: UITapGestureRecognizer) {
                let scroll = webView.scrollView
                guard scroll.zoomScale <= scroll.minimumZoomScale + 0.01 else {
                    fit()
                    return
                }
                let scale = min(3, scroll.maximumZoomScale)
                let point = recognizer.location(in: scroll)
                let anchor = CGPoint(x: point.x / scroll.zoomScale, y: point.y / scroll.zoomScale)
                scroll.setZoomScale(scale, animated: false)
                scroll.setContentOffset(CGPoint(
                    x: max(0, min(anchor.x * scale - scroll.bounds.width / 2, scroll.contentSize.width - scroll.bounds.width)),
                    y: max(0, min(anchor.y * scale - scroll.bounds.height / 2, scroll.contentSize.height - scroll.bounds.height))
                ), animated: false)
            }
        #endif

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation === self.navigation, let payload else { return }
            let token = generation
            renderTask = Task { [weak self] in
                do {
                    let result = try await webView.callAsyncJavaScript(
                        "return await window.renderPreview(content, kind, dark);",
                        arguments: ["content": payload.content, "kind": payload.kind.rawValue, "dark": payload.dark],
                        in: nil, contentWorld: .page
                    )
                    try Task.checkCancellation()
                    guard let self, self.generation == token else { return }
                    if payload.kind == .markdown {
                        guard let references = result as? [String], references.count <= 24 else {
                            throw FileBrowserError.message("The renderer returned invalid image references.")
                        }
                        self.isReady = true
                        self.timeoutTask?.cancel()
                        self.imageReferences = references
                        self.loadingImages = true
                        try await self.loadMarkdownImages(references, generation: token)
                    } else {
                        guard let base64 = result as? String, let png = Data(base64Encoded: base64) else {
                            throw FileBrowserError.message("The renderer returned no image.")
                        }
                        self.png = png
                        self.isReady = true
                        self.timeoutTask?.cancel()
                    }
                } catch {
                    guard let self, self.generation == token, !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                    self.timeoutTask?.cancel()
                }
            }
        }

        func retryImagesAfterReconnect() {
            guard payload?.kind == .markdown, isReady, !loadingImages, let connection = imageConnectionID() else { return }
            let references = imageReferences.filter {
                if let failure = failedImages[$0] {
                    return failure.connectionID != connection
                }
                return false
            }
            guard !references.isEmpty else { return }
            loadingImages = true
            let token = generation
            imageRetryTask = Task { [weak self] in
                guard let self else { return }
                do { try await self.loadMarkdownImages(references, generation: token) }
                catch {
                    guard self.generation == token, !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                }
            }
        }

        func pauseMarkdownImages() {
            guard isReady else { stop()
                return
            }
            generation = UUID()
            renderTask?.cancel()
            imageRetryTask?.cancel()
            onScroll = nil
            loadingImages = false
        }

        func resumeMarkdownImages() {
            guard isReady, !loadingImages else { return }
            let pending = imageReferences.filter { !completedImages.contains($0) }
            guard !pending.isEmpty else { retryImagesAfterReconnect()
                return
            }
            loadingImages = true
            let token = generation
            imageRetryTask = Task { [weak self] in
                guard let self else { return }
                do { try await self.loadMarkdownImages(pending, generation: token) }
                catch {
                    guard self.generation == token, !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                }
            }
        }

        func restoreScroll(_ point: CGPoint, onScroll: @escaping @MainActor (CGPoint) -> Void) async throws {
            self.onScroll = onScroll
            _ = try await webView.callAsyncJavaScript("window.restorePreviewScroll(x, y); return true;", arguments: ["x": point.x, "y": point.y], in: nil, contentWorld: .page)
            try Task.checkCancellation()
        }

        private func loadMarkdownImages(_ references: [String], generation token: UUID) async throws {
            defer {
                if generation == token {
                    loadingImages = false
                    // A reconnect can finish before an in-flight read reports its failure.
                    retryImagesAfterReconnect()
                }
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                var remaining = references.makeIterator()
                // Initial reads and reconnect retries share the same four image slots.
                for _ in 0..<min(4, references.count) {
                    if let reference = remaining.next() {
                        group.addTask { [self] in try await self.loadMarkdownImage(reference, generation: token) }
                    }
                }
                while try await group.next() != nil {
                    try Task.checkCancellation()
                    guard generation == token else {
                        group.cancelAll()
                        return
                    }
                    if let reference = remaining.next() {
                        group.addTask { [self] in try await self.loadMarkdownImage(reference, generation: token) }
                    }
                }
            }
        }

        private func loadMarkdownImage(_ reference: String, generation token: UUID) async throws {
            try Task.checkCancellation()
            guard generation == token else { return }
            var image: Data?
            var svg = ""
            var failure: String?
            let connection = imageConnectionID()
            var disconnected = false
            do {
                guard let loader = imageLoader else { throw FileBrowserError.message("Image loading is unavailable.") }
                let bytes = try await loader(reference)
                try Task.checkCancellation()
                guard generation == token else { return }
                if TerminalArtifactPreview.isSVG(path: URLComponents(string: reference)?.path ?? "") {
                    svg = try TerminalArtifactPreview.svgSource(bytes)
                } else {
                    image = try await Task.detached(priority: .userInitiated) {
                        try ArtifactPreviewImage.png(from: bytes, maximumPixelSize: 1_600)
                    }.value
                }
            } catch is CancellationError { return }
            catch {
                failure = error.localizedDescription
                disconnected = error is TerminalArtifactPreview.ConnectionUnavailable
            }
            try Task.checkCancellation()
            guard generation == token else { return }
            failedImages[reference] = disconnected ? FailedImage(connectionID: connection) : nil
            _ = try await webView.callAsyncJavaScript(
                "await window.setMarkdownImage(reference, base64, svg, error);",
                arguments: ["reference": reference, "base64": image?.base64EncodedString() ?? "", "svg": svg, "error": failure ?? ""],
                in: nil, contentWorld: .page
            )
            guard generation == token else { return }
            completedImages.insert(reference)
        }

        func webView(_: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if
                action.navigationType == .linkActivated, payload?.kind == .markdown,
                let url = action.request.url, url.scheme == "ctrlx-preview", url.host == "link",
                let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "target" })?.value {
                openLink?(target)
                return .cancel
            }
            let index = Bundle.module.url(forResource: "index", withExtension: "html", subdirectory: "ArtifactPreview")
            return action.request.url == index && action.navigationType == .other ? .allow : .cancel
        }

        func webView(_: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            guard navigation === self.navigation else { return }
            self.error = error.localizedDescription
            timeoutTask?.cancel()
        }

        func webViewWebContentProcessDidTerminate(_: WKWebView) {
            stop()
            error = "The preview renderer stopped. Refresh to try again."
        }
    }

    @MainActor
    final private class ArtifactScrollHandler: NSObject, WKScriptMessageHandler {
        weak var renderer: ArtifactWebRenderer?
        func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
            guard
                message.frameInfo.isMainFrame, let body = message.body as? [String: Double],
                let x = body["x"], let y = body["y"], x.isFinite, y.isFinite else { return }
            renderer?.onScroll?(CGPoint(x: max(0, x), y: max(0, y)))
        }
    }

    enum ArtifactPreviewImage {
        @concurrent
        static func chatImage(from data: Data, path: String) async throws -> (base64: String, mime: String, svg: String) {
            try Task.checkCancellation()
            if (path as NSString).pathExtension.lowercased() == "svg" {
                return try ("", "", TerminalArtifactPreview.svgSource(data))
            }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                throw FileBrowserError.message("This image cannot be decoded.")
            }
            let limit = 1_600
            let type = CGImageSourceGetType(source) as String?
            let jpeg = type == UTType.jpeg.identifier
            let mime = jpeg ? "image/jpeg" : "image/png"
            // WebKit can decode bounded, single-frame JPEG and PNG directly.
            // Inspect the actual bytes, not the extension supplied by the reply.
            if
                jpeg || type == UTType.png.identifier,
                CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
                let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
                let width = properties[kCGImagePropertyPixelWidth as String] as? Int, (1...limit).contains(width),
                let height = properties[kCGImagePropertyPixelHeight as String] as? Int, (1...limit).contains(height) {
                return (data.base64EncodedString(), mime, "")
            }
            let thumbnail = try thumbnail(from: source, maximumPixelSize: limit, type: jpeg ? .jpeg : .png)
            try Task.checkCancellation()
            return (thumbnail.base64EncodedString(), mime, "")
        }

        nonisolated static func png(from data: Data, maximumPixelSize: Int = 4_096) throws -> Data {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                throw FileBrowserError.message("This image cannot be decoded.")
            }
            return try thumbnail(from: source, maximumPixelSize: maximumPixelSize, type: .png)
        }

        private nonisolated static func thumbnail(from source: CGImageSource, maximumPixelSize: Int, type: UTType) throws -> Data {
            guard
                let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
                ] as CFDictionary) else { throw FileBrowserError.message("This image cannot be decoded.") }
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else {
                throw FileBrowserError.message("This image cannot be prepared for preview.")
            }
            let options = type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary : nil
            CGImageDestinationAddImage(destination, image, options)
            guard CGImageDestinationFinalize(destination) else { throw FileBrowserError.message("This image cannot be prepared for preview.") }
            return output as Data
        }
    }

    #if os(macOS)
        struct ArtifactWebPreview: NSViewRepresentable {
            let renderer: ArtifactWebRenderer
            func makeNSView(context: Context) -> WKWebView {
                renderer.webView
            }

            func updateNSView(_ view: WKWebView, context: Context) { }
        }
    #else
        extension ArtifactWebRenderer: UIGestureRecognizerDelegate {
            func gestureRecognizerShouldBegin(_: UIGestureRecognizer) -> Bool {
                payload?.kind != .markdown
            }

            func gestureRecognizer(_: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
                // WebKit's child tap recognizers must not consume the preview's double tap.
                other is UITapGestureRecognizer
            }
        }

        struct ArtifactWebPreview: UIViewRepresentable {
            let renderer: ArtifactWebRenderer
            func makeUIView(context: Context) -> WKWebView {
                renderer.webView
            }

            func updateUIView(_ view: WKWebView, context: Context) { }
        }
    #endif
#endif
