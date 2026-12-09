#if os(macOS) || os(iOS)
    import CtrlxNetworking
    import SwiftUI
    import WebKit

    /// Shared by Files on Host, Viewer and iOS; the HTML renderer never reads file URLs.
    @MainActor
    public struct FileBrowserMarkdownPreview: View {
        private let data: Data
        private let info: FileBrowserEntry
        private let source: FileBrowserSource
        private let onOpenFileLink: ((URL) -> Void)?
        private let savedScrollY: Binding<CGFloat>?
        private let ownsPosition: Bool
        @State private var position: FileBrowserPreviewPosition
        @State private var capture: FilePreviewCapture
        @State private var renderer = ArtifactWebRenderer()
        @State private var rendered: RenderKey?
        @State private var captureOwner = UUID()
        @State private var linkError: String?
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.openURL) private var openURL
        @Environment(\.fileBrowserPreviewIsActive) private var isActive

        public init(text: String, info: FileBrowserEntry, source: FileBrowserSource, savedScrollY: Binding<CGFloat>? = nil) {
            self.data = Data(text.utf8)
            self.info = info
            self.source = source
            self.savedScrollY = savedScrollY
            self.onOpenFileLink = nil
            self.ownsPosition = true
            let position = FileBrowserPreviewPosition()
            position.scroll.y = savedScrollY?.wrappedValue ?? 0
            _position = State(initialValue: position)
            _capture = State(initialValue: FilePreviewCapture())
        }

        init(data: Data, info: FileBrowserEntry, source: FileBrowserSource, capture: FilePreviewCapture, position: FileBrowserPreviewPosition, onOpenFileLink: @escaping (URL) -> Void) {
            self.data = data
            self.info = info
            self.source = source
            self.savedScrollY = nil
            self.onOpenFileLink = onOpenFileLink
            self.ownsPosition = false
            _position = State(initialValue: position)
            _capture = State(initialValue: capture)
        }

        private struct RenderKey: Equatable {
            let data: Data
            let dark: Bool
        }

        private var key: RenderKey {
            .init(data: data, dark: colorScheme == .dark)
        }

        public var body: some View {
            ZStack {
                ArtifactWebPreview(renderer: renderer).opacity(renderer.isReady ? 1 : 0)
                if let error = renderer.error {
                    Text(error).textSelection(.enabled).padding()
                } else if !renderer.isReady {
                    ProgressView("Rendering preview…")
                }
            }
            .task(id: key) { renderIfNeeded() }
            .task(id: isActive) {
                if ownsPosition {
                    position.acceptsUpdates = isActive
                }
                if isActive {
                    renderIfNeeded()
                } else {
                    pause()
                    capture.unbind(owner: captureOwner)
                }
            }
            .task(id: renderer.isReady && isActive) {
                guard renderer.isReady, isActive else { return }
                let savedScrollY = savedScrollY
                do {
                    try await renderer.restoreScroll(position.scroll) { [weak position = position] point in
                        guard let position, position.acceptsUpdates else { return }
                        position.scroll = point
                        savedScrollY?.wrappedValue = point.y
                    }
                    bindCapture()
                } catch is CancellationError { }
                catch { linkError = error.localizedDescription }
            }
            .onDisappear {
                if ownsPosition {
                    position.acceptsUpdates = false
                }
                pause()
                capture.unbind(owner: captureOwner)
            }
            .alert("Cannot Open Link", isPresented: Binding(get: { linkError != nil }, set: {
                if !$0 {
                    linkError = nil
                }
            })) {
                Button("OK") { linkError = nil }
            } message: { Text(linkError ?? "") }
        }

        private func renderIfNeeded() {
            guard isActive else { return }
            if rendered == key {
                if renderer.isReady {
                    renderer.resumeMarkdownImages()
                    bindCapture()
                }
                return
            }
            let document = FileBrowserMarkdownDocument(info: info, source: source)
            let documentPath = info.path
            let onOpenFileLink = onOpenFileLink
            let openURL = openURL
            let linkError = $linkError
            renderer.load(
                content: String(decoding: data, as: UTF8.self),
                kind: .markdown,
                dark: key.dark,
                imageLoader: document.image,
                imageConnectionID: { [connectionID = source.connectionID] in connectionID },
                openLink: { reference in
                    do {
                        let url = try FileBrowserMarkdownDocument.link(reference, documentPath: documentPath)
                        if let onOpenFileLink {
                            onOpenFileLink(url)
                        } else {
                            openURL(url)
                        }
                    } catch { linkError.wrappedValue = error.localizedDescription }
                }
            )
            rendered = key
        }

        private func pause() {
            if !renderer.isReady {
                rendered = nil
            }
            renderer.pauseMarkdownImages()
        }

        private func bindCapture() {
            capture.bind(owner: captureOwner) { [weak renderer, weak position] in
                guard let renderer, renderer.isReady, position?.acceptsUpdates == true else {
                    throw FileBrowserError.message("Wait for the visible Markdown preview to load.")
                }
                let snapshot = try await renderer.webView.takeSnapshot(configuration: nil)
                #if os(macOS)
                    guard let image = snapshot.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw FileBrowserError.message("Could not capture the Markdown preview.") }
                #else
                    guard let image = snapshot.cgImage else { throw FileBrowserError.message("Could not capture the Markdown preview.") }
                #endif
                return .init(image: image)
            }
        }
    }
#endif
