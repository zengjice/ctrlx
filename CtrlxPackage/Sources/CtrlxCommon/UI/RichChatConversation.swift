#if os(macOS) || os(iOS)
    #if os(macOS)
        import AppKit
    #else
        import UIKit
    #endif
    import CtrlxNetworking
    import Dependencies
    import SwiftUI
    import WebKit

    public struct ChatResourcePresentationKey: PreferenceKey {
        public static let defaultValue = false

        public static func reduce(value: inout Bool, nextValue: () -> Bool) {
            value = value || nextValue()
        }
    }

    @MainActor
    public struct RichChatConversation: View {
        let messages: [RichChatMessage]
        let title: String
        let originalRequestID: UUID?
        let latestRequestID: UUID?
        let scrollKey: String?
        let initialScrollPosition: ChatScrollPosition?
        let defaultFollow: Bool
        let plainReplies: Bool
        let inputPreviewIDs: Set<UUID>
        let pendingStatus: RichChatPendingStatus
        let onAction: (UUID, String) -> Void
        let onReference: (UUID, String) -> Void
        let imageLoader: (UUID, String) async throws -> Data
        let userAttachmentImageLoader: ((UUID, String) async throws -> Data?)?
        let htmlLoader: (UUID, String) async throws -> Data
        let markdownLoader: ((UUID, String) async throws -> Data)?
        let mermaidLoader: ((UUID, String) async throws -> Data)?
        let attachmentPreviewToken: String
        let onHeight: (CGFloat) -> Void
        let onRendered: (() -> Void)?
        let onLoadEarlier: (@MainActor () async -> Void)?
        let onScrollPositionChanged: ((ChatScrollPosition) -> Void)?
        @Environment(\.colorScheme) private var colorScheme
        @State private var renderer = RichChatRenderer()
        #if os(macOS)
            private var agentMenu: (@MainActor () -> [ContextMenuItem])?

            func agentContextMenu(_ items: @escaping @MainActor () -> [ContextMenuItem]) -> Self {
                var view = self
                view.agentMenu = items
                return view
            }
        #endif

        public init(
            messages: [RichChatMessage], title: String,
            onAction: @escaping (UUID, String) -> Void,
            onReference: @escaping (UUID, String) -> Void,
            imageLoader: @escaping (UUID, String) async throws -> Data,
            userAttachmentImageLoader: ((UUID, String) async throws -> Data?)? = nil,
            htmlLoader: @escaping (UUID, String) async throws -> Data,
            markdownLoader: ((UUID, String) async throws -> Data)? = nil,
            mermaidLoader: ((UUID, String) async throws -> Data)? = nil,
            onHeight: @escaping (CGFloat) -> Void = { _ in },
            onRendered: (() -> Void)? = nil,
            onLoadEarlier: (@MainActor () async -> Void)? = nil,
            onScrollPositionChanged: ((ChatScrollPosition) -> Void)? = nil,
            originalRequestID: UUID? = nil,
            latestRequestID: UUID? = nil,
            scrollKey: String? = nil,
            initialScrollPosition: ChatScrollPosition? = nil,
            defaultFollow: Bool = true,
            pendingStatus: RichChatPendingStatus = .working,
            plainReplies: Bool = true,
            inputPreviewIDs: Set<UUID> = [],
            attachmentPreviewToken: String = ""
        ) {
            self.messages = messages
            self.title = title
            self.originalRequestID = originalRequestID
            self.latestRequestID = latestRequestID
            self.scrollKey = scrollKey
            self.initialScrollPosition = initialScrollPosition
            self.defaultFollow = defaultFollow
            self.plainReplies = plainReplies
            self.inputPreviewIDs = inputPreviewIDs
            self.attachmentPreviewToken = attachmentPreviewToken
            self.pendingStatus = pendingStatus
            self.onAction = onAction
            self.onReference = onReference
            self.imageLoader = imageLoader
            self.userAttachmentImageLoader = userAttachmentImageLoader
            self.htmlLoader = htmlLoader
            self.markdownLoader = markdownLoader
            self.mermaidLoader = mermaidLoader
            self.onHeight = onHeight
            self.onRendered = onRendered
            self.onLoadEarlier = onLoadEarlier
            self.onScrollPositionChanged = onScrollPositionChanged
        }

        /// Sending changes the rows and scroll request together. Publish a single
        /// WebKit update instead of cancelling and re-encoding the same history.
        private struct RenderInput: Equatable {
            let messages: [RichChatMessage]
            let title: String
            let dark: Bool
            let pendingStatus: RichChatPendingStatus
            let inputPreviewIDs: Set<UUID>
            let attachmentPreviewToken: String
            let latestRequestID: UUID?
            let scrollKey: String?
            let defaultFollow: Bool
        }

        public var body: some View {
            let input = RenderInput(
                messages: messages, title: title, dark: colorScheme == .dark, pendingStatus: pendingStatus,
                inputPreviewIDs: inputPreviewIDs, attachmentPreviewToken: attachmentPreviewToken,
                latestRequestID: latestRequestID,
                scrollKey: scrollKey, defaultFollow: defaultFollow
            )
            VStack(spacing: 0) {
                if let error = renderer.error {
                    VStack(alignment: .leading) {
                        HStack {
                            Text(error).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Reload Preview") { renderer.start() }
                        }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 16) {
                                ForEach(messages) { message in
                                    Text(ChatStagedAttachmentParser.displayText(for: message.text, isTruncatedPreview: inputPreviewIDs.contains(message.id))).font(.headline)
                                    Text(message.answer ?? message.issue ?? pendingStatus.notice(for: message) ?? "Waiting for a verified reply…")
                                        .textSelection(.enabled)
                                    ForEach(message.actions, id: \.id) { action in
                                        Button(action.title) { onAction(message.id, action.id) }
                                    }
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        #if os(iOS)
                        .refreshable { await onLoadEarlier?() }
                        #endif
                    }.padding()
                } else if let webView = renderer.webView {
                    conversationWebView(webView)
                        .overlay {
                            if !renderer.ready {
                                ProgressView("Preparing replies…").controlSize(.small)
                            }
                        }
                }
            }
            .preference(key: ChatResourcePresentationKey.self, value: renderer.isResourceExpanded)
            .task {
                renderer.plainReplies = plainReplies
                renderer.onAction = onAction
                renderer.onReference = onReference
                renderer.imageLoader = imageLoader
                renderer.userAttachmentImageLoader = userAttachmentImageLoader
                renderer.htmlLoader = htmlLoader
                renderer.markdownLoader = markdownLoader
                renderer.mermaidLoader = mermaidLoader
                renderer.onHeight = onHeight
                renderer.onRendered = onRendered
                renderer.onScrollPositionChanged = onScrollPositionChanged
                renderer.start()
            }
            .onChange(of: input, initial: true) { previous, current in
                renderer.onAction = onAction
                renderer.onReference = onReference
                renderer.imageLoader = imageLoader
                renderer.userAttachmentImageLoader = userAttachmentImageLoader
                renderer.htmlLoader = htmlLoader
                renderer.markdownLoader = markdownLoader
                renderer.mermaidLoader = mermaidLoader
                renderer.onHeight = onHeight
                renderer.onRendered = onRendered
                renderer.onScrollPositionChanged = onScrollPositionChanged
                let showLatest = current.latestRequestID != nil && previous.latestRequestID != current.latestRequestID
                renderer.update(
                    messages: current.messages,
                    title: current.title,
                    dark: current.dark,
                    pendingStatus: current.pendingStatus,
                    inputPreviewIDs: current.inputPreviewIDs,
                    attachmentPreviewToken: current.attachmentPreviewToken,
                    showLatest: showLatest,
                    scrollKey: current.scrollKey,
                    initialScrollPosition: initialScrollPosition,
                    defaultFollow: current.defaultFollow
                )
            }
            .onChange(of: originalRequestID) { _, request in
                if request != nil {
                    renderer.showOriginal()
                }
            }
            .onDisappear { renderer.stop() }
        }

        @ViewBuilder
        private func conversationWebView(_ webView: WKWebView) -> some View {
            let content = RichChatWebView(webView: webView, onLoadEarlier: onLoadEarlier)
            #if os(macOS)
                if let agentMenu {
                    content.stableContextMenu {
                        [.button(title: "Copy", symbol: .docOnClipboard, action: renderer.copySelection), .divider] + agentMenu()
                    }
                } else {
                    content
                }
            #else
                content
            #endif
        }
    }

    @MainActor @Observable
    final class RichChatRenderer: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private(set) var webView: WKWebView?
        private(set) var error: String?
        private(set) var ready = false
        private(set) var isResourceExpanded = false
        static let eagerLayoutLimit = 24
        var plainReplies = true
        #if os(iOS)
            var mobileResources = true
        #else
            var mobileResources = false
        #endif
        @ObservationIgnored @Dependency(ClipboardClient.self) private var clipboard
        @ObservationIgnored var onAction: (UUID, String) -> Void = { _, _ in }
        @ObservationIgnored var onReference: (UUID, String) -> Void = { _, _ in }
        @ObservationIgnored var imageLoader: ((UUID, String) async throws -> Data)?
        @ObservationIgnored var userAttachmentImageLoader: ((UUID, String) async throws -> Data?)?
        @ObservationIgnored var htmlLoader: ((UUID, String) async throws -> Data)?
        @ObservationIgnored var markdownLoader: ((UUID, String) async throws -> Data)?
        @ObservationIgnored var mermaidLoader: ((UUID, String) async throws -> Data)?
        @ObservationIgnored var onRendered: (() -> Void)?
        @ObservationIgnored var onHeight: (CGFloat) -> Void = { _ in }
        @ObservationIgnored var onScrollPositionChanged: ((ChatScrollPosition) -> Void)?
        @ObservationIgnored private var messages: [RichChatMessage] = []
        @ObservationIgnored private var title = "Orbie"
        @ObservationIgnored private var dark = false
        @ObservationIgnored private var pendingStatus = RichChatPendingStatus.working
        @ObservationIgnored private var inputPreviewIDs: Set<UUID> = []
        @ObservationIgnored private var attachmentPreviewToken = ""
        @ObservationIgnored private var generation = UUID()
        @ObservationIgnored private var latestRequest: UUID?
        @ObservationIgnored private var currentScrollKey: String?
        @ObservationIgnored private var pendingScrollDirective: ScrollDirective?
        @ObservationIgnored private var lastKnownScroll: ChatScrollPosition?
        @ObservationIgnored private var updateTask: Task<Void, Never>?
        @ObservationIgnored private var loadingTask: Task<Void, Never>?
        @ObservationIgnored private var mermaidTask: Task<Void, Never>?
        @ObservationIgnored private var timeoutTask: Task<Void, Never>?
        @ObservationIgnored private var resourceTasks: [String: Task<Void, Never>] = [:]
        @ObservationIgnored private var userAttachmentTasks: [String: Task<Void, Never>] = [:]
        private static let world = WKContentWorld.world(name: "OrbieNative")
        static let origin = URL(string: "https://orbie.ctrlx.invalid/")

        private enum ScrollDirective: Equatable {
            case restore(ChatScrollPosition)
            case reset(follow: Bool)
        }

        func start() {
            let preservedScroll = lastKnownScroll
            let preservedKey = currentScrollKey
            stop()
            currentScrollKey = preservedKey
            lastKnownScroll = preservedScroll
            if latestRequest == nil, let preservedScroll {
                pendingScrollDirective = .restore(preservedScroll)
            }
            error = nil
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
            let controller = configuration.userContentController
            controller.add(self, contentWorld: Self.world, name: "orbie")
            controller.addUserScript(WKUserScript(source: """
            document.addEventListener('orbie-native', event => {
                if (typeof event.detail === 'string') window.webkit.messageHandlers.orbie.postMessage(event.detail);
            });
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.world))
            let view = WKWebView(frame: .zero, configuration: configuration)
            #if os(macOS)
                view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            #endif
            view.navigationDelegate = self
            #if os(macOS)
                view.allowsMagnification = true
            #endif
            webView = view
            let token = generation
            loadingTask = Task { [weak self] in
                do {
                    let bootstrap = try await RichChatResources.shared.bootstrap()
                    guard let self, generation == token, !Task.isCancelled else { return }
                    for source in bootstrap.scripts {
                        controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
                    }
                    // A real document origin is needed for the frame handshake. This loads bytes, never the URL.
                    view.loadHTMLString(bootstrap.html, baseURL: Self.origin)
                } catch {
                    guard let self, generation == token, !Task.isCancelled else { return }
                    fail(error.localizedDescription)
                }
            }
            timeoutTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard let self, generation == token, !ready else { return }
                fail("The conversation preview did not respond. Your original reply is available below.")
            }
        }

        func update(
            messages: [RichChatMessage],
            title: String,
            dark: Bool,
            pendingStatus: RichChatPendingStatus = .working,
            inputPreviewIDs: Set<UUID> = [],
            attachmentPreviewToken: String = "",
            showLatest: Bool = false,
            scrollKey: String? = nil,
            initialScrollPosition: ChatScrollPosition? = nil,
            defaultFollow: Bool = true
        ) {
            if self.attachmentPreviewToken != attachmentPreviewToken {
                for task in userAttachmentTasks.values {
                    task.cancel()
                }
                userAttachmentTasks.removeAll()
            }
            if showLatest {
                currentScrollKey = scrollKey
                latestRequest = UUID()
                pendingScrollDirective = nil
                lastKnownScroll = .following()
            } else if scrollKey != currentScrollKey {
                currentScrollKey = scrollKey
                latestRequest = nil
                lastKnownScroll = initialScrollPosition
                if let initialScrollPosition {
                    pendingScrollDirective = .restore(initialScrollPosition)
                } else if scrollKey != nil {
                    pendingScrollDirective = .reset(follow: defaultFollow)
                } else {
                    pendingScrollDirective = nil
                }
            }
            self.messages = messages
            self.title = title
            self.dark = dark
            self.pendingStatus = pendingStatus
            self.inputPreviewIDs = inputPreviewIDs
            self.attachmentPreviewToken = attachmentPreviewToken
            publish()
        }

        private func scrollOptionsPayload(directive: ScrollDirective?, scrollKey: String?, showLatest: Bool) -> [String: Any]? {
            guard !showLatest else {
                guard let scrollKey else { return nil }
                return ["mode": "reset", "follow": true, "key": scrollKey]
            }
            if let directive {
                switch directive {
                case let .restore(position):
                    var dict: [String: Any] = [
                        "mode": "restore",
                        "follow": position.follow,
                        "anchorOffsetTop": position.anchorOffsetTop,
                        "scrollY": position.scrollY,
                    ]
                    if let anchor = position.anchorMessageID {
                        dict["anchorMessageID"] = anchor.uuidString
                    }
                    if let scrollKey {
                        dict["key"] = scrollKey
                    }
                    return dict
                case let .reset(follow):
                    var dict: [String: Any] = ["mode": "reset", "follow": follow]
                    if let scrollKey {
                        dict["key"] = scrollKey
                    }
                    return dict
                }
            }
            guard let scrollKey else { return nil }
            return ["mode": "preserve", "key": scrollKey]
        }

        private func publish() {
            guard ready, let webView else { return }
            #if os(macOS)
                webView.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            #endif
            updateTask?.cancel()
            let token = generation
            let messages = messages
            let title = title
            let dark = dark
            let latestRequest = latestRequest
            let directive = pendingScrollDirective
            let scrollKey = currentScrollKey
            let scrollOptions = scrollOptionsPayload(directive: directive, scrollKey: scrollKey, showLatest: latestRequest != nil)
            let inputPreviewIDs = inputPreviewIDs.map(\.uuidString)
            let attachmentPreviewToken = attachmentPreviewToken
            let pendingNotices = Dictionary(uniqueKeysWithValues: messages.compactMap { message -> (String, String)? in
                guard let notice = pendingStatus.notice(for: message) else { return nil }
                return (message.id.uuidString, notice)
            })
            updateTask = Task { [weak self] in
                do {
                    let encoding = Task.detached(priority: .userInitiated) {
                        try Task.checkCancellation()
                        let encoded = try JSONEncoder().encode(messages)
                        let json = String(decoding: encoded, as: UTF8.self)
                        try Task.checkCancellation()
                        return json
                    }
                    let encoded = try await withTaskCancellationHandler {
                        try await encoding.value
                    } onCancel: { encoding.cancel() }
                    guard !Task.isCancelled, let self, generation == token else { return }
                    let eagerLayout = messages.count <= Self.eagerLayoutLimit
                    var arguments: [String: Any] = [
                        "plainReplies": self.plainReplies,
                        "mobileResources": self.mobileResources,
                        "eagerLayout": eagerLayout,
                        "messages": encoded,
                        "title": title,
                        "dark": dark,
                        "pendingNotices": pendingNotices,
                        "inputPreviewIDs": inputPreviewIDs,
                        "attachmentPreviewToken": attachmentPreviewToken,
                        "showLatest": latestRequest != nil,
                    ]
                    if let scrollOptions {
                        arguments["scrollOptions"] = scrollOptions
                    } else {
                        arguments["scrollOptions"] = NSNull()
                    }
                    _ = try await webView.callAsyncJavaScript(
                        "document.documentElement.classList.toggle('agent-chat', plainReplies); document.documentElement.classList.toggle('mobile-chat', mobileResources); document.documentElement.classList.toggle('eager-layout', eagerLayout); window.orbieChat.update(JSON.parse(messages), title, dark, pendingNotices, inputPreviewIDs, scrollOptions, attachmentPreviewToken); if (showLatest) document.getElementById('latest')?.click();",
                        arguments: arguments,
                        in: nil, contentWorld: .page
                    )
                    guard !Task.isCancelled, generation == token else { return }
                    if !messages.isEmpty {
                        self.onRendered?()
                    }
                    if self.latestRequest == latestRequest {
                        self.latestRequest = nil
                    }
                    if self.pendingScrollDirective == directive {
                        self.pendingScrollDirective = nil
                    }
                } catch {
                    guard let self, generation == token, !Task.isCancelled else { return }
                    fail("The conversation preview stopped. Your original reply is available below.")
                }
            }
        }

        func stop() {
            generation = UUID()
            ready = false
            isResourceExpanded = false
            latestRequest = nil
            updateTask?.cancel()
            loadingTask?.cancel()
            loadingTask = nil
            mermaidTask?.cancel()
            mermaidTask = nil
            timeoutTask?.cancel()
            for task in resourceTasks.values {
                task.cancel()
            }
            resourceTasks.removeAll()
            for task in userAttachmentTasks.values {
                task.cancel()
            }
            userAttachmentTasks.removeAll()
            webView?.configuration.userContentController.removeScriptMessageHandler(forName: "orbie", contentWorld: Self.world)
            webView?.configuration.userContentController.removeAllUserScripts()
            webView?.stopLoading()
            webView?.navigationDelegate = nil
            webView?.loadHTMLString("", baseURL: nil)
            webView = nil
        }

        private func fail(_ reason: String) {
            stop()
            error = reason
        }

        func showOriginal() {
            fail("Original replies")
        }

        func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
            guard
                let webView, message.frameInfo.isMainFrame, message.webView === webView,
                let body = message.body as? String, body.utf8.count <= 16_384,
                let data = body.data(using: .utf8),
                let payload = try? JSONDecoder().decode(Event.self, from: data) else { return }
            if payload.kind == "ready" {
                ready = true
                timeoutTask?.cancel()
                publish()
                return
            }
            if payload.kind == "mermaid" {
                loadMermaid()
                return
            }
            if payload.kind == "resource", let expanded = payload.expanded {
                isResourceExpanded = expanded
                return
            }
            if payload.kind == "height", let height = payload.height, height.isFinite {
                onHeight(min(100_000, max(0, height)))
                return
            }
            if payload.kind == "scroll", let follow = payload.follow {
                if let currentScrollKey, payload.scrollKey != currentScrollKey {
                    return
                }
                let position = ChatScrollPosition(
                    follow: follow,
                    anchorMessageID: payload.anchorMessageID,
                    anchorOffsetTop: payload.anchorOffsetTop ?? 0,
                    scrollY: payload.scrollY ?? 0
                )
                lastKnownScroll = position
                onScrollPositionChanged?(position)
                return
            }
            guard let id = payload.messageID, let model = messages.first(where: { $0.id == id }) else { return }
            if payload.kind == "original" {
                showOriginal()
            } else if payload.kind == "action", let action = payload.target, model.actions.contains(where: { $0.id == action }) {
                onAction(id, action)
            } else if payload.kind == "reference", let index = payload.reference, model.references.indices.contains(index) {
                onReference(id, model.references[index].path)
            } else if
                payload.kind == "userAttachmentImage", let target = payload.target, let key = payload.key,
                target.utf8.count <= 4_096, key.utf8.count <= 100 {
                guard ChatStagedAttachmentParser.extractAttachments(from: model.text, isTruncatedPreview: inputPreviewIDs.contains(id)).contains(where: { $0.rawPath == target && $0.isImage }) else { return }
                loadUserAttachmentImage(id: id, path: target, key: key)
            } else if
                payload.kind == "imagePath", let target = payload.target, let key = payload.key,
                target.utf8.count <= 4_096, key.utf8.count <= 100, model.answer != nil {
                resolveImagePath(target: target, key: key)
            } else if
                payload.kind == "markdownImagePath", let index = payload.reference, model.references.indices.contains(index),
                Self.isMarkdownReference(model.references[index]),
                let target = payload.target, let key = payload.key,
                target.utf8.count <= 4_096, key.utf8.count <= 100, model.answer != nil {
                resolveImagePath(target: target, documentPath: model.references[index].path, key: key)
            } else if payload.kind == "image", let key = payload.key, key.utf8.count <= 100, model.answer != nil {
                if let index = payload.reference {
                    guard model.references.indices.contains(index), model.references[index].previewKind == .image else { return }
                    loadImage(id: id, path: model.references[index].path, key: key)
                } else if let target = payload.target, target.utf8.count <= 4_096 {
                    do { try loadImage(id: id, path: TerminalArtifactPreview.workspacePath(for: target), key: key) }
                    catch { return }
                }
            } else if
                payload.kind == "markdownImage", let index = payload.reference, model.references.indices.contains(index),
                Self.isMarkdownReference(model.references[index]),
                let target = payload.target, target.utf8.count <= 4_096,
                let key = payload.key, key.utf8.count <= 100, model.answer != nil {
                do {
                    let resolved = try TerminalArtifactPreview.workspacePath(for: target, documentPath: model.references[index].path)
                    guard AgentChatArtifactReader.isSupported(path: resolved, kind: .image) else { return }
                    loadImage(id: id, path: resolved, key: key)
                } catch { return }
            } else if
                payload.kind == "markdownLink", let index = payload.reference, model.references.indices.contains(index),
                Self.isMarkdownReference(model.references[index]),
                let target = payload.target, target.utf8.count <= 4_096, model.answer != nil {
                do {
                    let resolved = try TerminalArtifactPreview.workspacePath(for: target, documentPath: model.references[index].path)
                    onReference(id, resolved)
                } catch { return }
            } else if
                payload.kind == "html", let index = payload.reference, model.references.indices.contains(index),
                let key = payload.key, key.utf8.count <= 100, model.answer != nil,
                model.references[index].previewKind == .html {
                loadHTML(id: id, path: model.references[index].path, key: key)
            } else if
                payload.kind == "markdown", let index = payload.reference, model.references.indices.contains(index),
                let key = payload.key, key.utf8.count <= 100, model.answer != nil,
                Self.isMarkdownReference(model.references[index]) {
                loadMarkdown(id: id, path: model.references[index].path, key: key)
            } else if
                payload.kind == "mermaidFile", let index = payload.reference, model.references.indices.contains(index),
                let key = payload.key, key.utf8.count <= 100, model.answer != nil,
                Self.isMermaidReference(model.references[index]) {
                loadMermaidFile(id: id, path: model.references[index].path, key: key)
            } else if
                payload.kind == "htmlResource", let index = payload.reference, model.references.indices.contains(index),
                model.references[index].previewKind == .html, model.answer != nil,
                let key = payload.key, key.utf8.count <= 100,
                let target = payload.target, target.utf8.count <= 4_096,
                let kind = payload.resourceType, let base = payload.base, base.utf8.count <= 4_096 {
                let document = model.references[index].path
                guard base == document || ((base as NSString).pathExtension.lowercased() == "css" && RepositoryFileLink.isValid(path: base)) else { return }
                loadHTMLResource(id: id, reference: target, base: base, kind: kind, key: key)
            } else if payload.kind == "code", let index = payload.reference, index > 0, index <= 10_000 {
                copyCode(id: id, index: index)
            } else if
                payload.kind == "url", let target = payload.target,
                model.answer != nil, let url = URL(string: target),
                ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                #if os(macOS)
                    NSWorkspace.shared.open(url)
                #else
                    UIApplication.shared.open(url)
                #endif
            }
        }

        func copySelection() {
            guard let webView else { return }
            let token = generation
            Task { [weak self] in
                do {
                    let result = try await webView.evaluateJavaScript("window.getSelection().toString()")
                    guard let self, generation == token, let text = result as? String, !text.isEmpty else { return }
                    clipboard.setString(text)
                } catch {
                    guard let self, generation == token else { return }
                    fail("The selection could not be copied. Select the text again.")
                }
            }
        }

        private func copyCode(id: UUID, index: Int) {
            guard let webView else { return }
            let token = generation
            Task { [weak self] in
                do {
                    let result = try await webView.callAsyncJavaScript("return window.orbieChat.code(id, index);", arguments: ["id": id.uuidString, "index": index], in: nil, contentWorld: .page)
                    guard
                        let self, generation == token, let text = result as? String,
                        text.utf8.count <= 512 * 1_024,
                        messages.contains(where: { $0.id == id && $0.answer != nil }) else { return }
                    clipboard.setString(text)
                } catch {
                    guard let self, generation == token else { return }
                    fail("The code could not be copied. Copy the original reply below.")
                }
            }
        }

        private func loadMermaid() {
            guard mermaidTask == nil else { return }
            let token = generation
            mermaidTask = Task { [weak self] in
                var failure = ""
                do {
                    let source = try await RichChatResources.shared.mermaid()
                    guard let self, generation == token, !Task.isCancelled, let webView else { return }
                    _ = try await webView.evaluateJavaScript(source + "\n;void 0;")
                } catch is CancellationError { return }
                catch { failure = error.localizedDescription }
                guard let self, generation == token, !Task.isCancelled, let webView else { return }
                mermaidTask = nil
                do {
                    _ = try await webView.callAsyncJavaScript("window.orbieChat.mermaidReady(error);", arguments: ["error": failure], in: nil, contentWorld: .page)
                } catch {
                    guard generation == token else { return }
                    fail("The diagram preview could not be loaded. Your original reply is available below.")
                }
            }
        }

        private func resolveImagePath(target: String, documentPath: String = "", key: String) {
            let token = generation
            var path = "", failure = ""
            do {
                let resolved = try TerminalArtifactPreview.workspacePath(for: target, documentPath: documentPath)
                if !documentPath.isEmpty {
                    guard AgentChatArtifactReader.isSupported(path: resolved, kind: .image) else {
                        throw FileBrowserError.message("This image format is not supported.")
                    }
                }
                path = resolved
            } catch { failure = error.localizedDescription }
            Task { [weak self] in
                guard let self, generation == token, let webView else { return }
                do {
                    _ = try await webView.callAsyncJavaScript("window.orbieChat.imagePath(key, path, error);", arguments: ["key": key, "path": path, "error": failure], in: nil, contentWorld: .page)
                } catch {
                    guard generation == token else { return }
                    fail("The image path could not be resolved. Your original reply is available below.")
                }
            }
        }

        private func loadImage(id: UUID, path: String, key: String) {
            guard resourceTasks[key] == nil else { return }
            let token = generation
            resourceTasks[key] = Task { [weak self] in
                guard let self else { return }
                var base64 = "", mime = "", failure = "", svg = ""
                do {
                    guard let imageLoader else { throw CocoaError(.featureUnsupported) }
                    let bytes = try await imageLoader(id, path)
                    (base64, mime, svg) = try await ArtifactPreviewImage.chatImage(from: bytes, path: path)
                } catch is CancellationError { return }
                catch { failure = error.localizedDescription }
                guard generation == token, !Task.isCancelled, let webView else { return }
                resourceTasks[key] = nil
                do {
                    _ = try await webView.callAsyncJavaScript(
                        "window.orbieChat.image(key, base64, error, svg, mime);",
                        arguments: ["key": key, "base64": base64, "error": failure, "svg": svg, "mime": mime],
                        in: nil, contentWorld: .page
                    )
                } catch {
                    guard generation == token else { return }
                    fail("The preview could not load its image. Your original reply is available below.")
                }
            }
        }

        private func loadUserAttachmentImage(id: UUID, path: String, key: String) {
            guard userAttachmentTasks[key] == nil else { return }
            let token = generation
            let expectedPreviewToken = attachmentPreviewToken
            userAttachmentTasks[key] = Task { [weak self] in
                guard let self else { return }
                var base64 = "", mime = "", svg = ""
                var unavailable = true
                do {
                    if let userAttachmentImageLoader, let bytes = try await userAttachmentImageLoader(id, path), !bytes.isEmpty {
                        (base64, mime, svg) = try await ArtifactPreviewImage.chatImage(from: bytes, path: path)
                        unavailable = false
                    }
                } catch is CancellationError {
                    return
                } catch {
                    unavailable = true
                }
                guard
                    generation == token,
                    attachmentPreviewToken == expectedPreviewToken,
                    !Task.isCancelled,
                    let webView else { return }
                userAttachmentTasks[key] = nil
                do {
                    _ = try await webView.callAsyncJavaScript(
                        "window.orbieChat.userImage(key, base64, mime, svg, unavailable);",
                        arguments: ["key": key, "base64": base64, "mime": mime, "svg": svg, "unavailable": unavailable],
                        in: nil, contentWorld: .page
                    )
                } catch {
                    guard generation == token else { return }
                    fail("The preview could not load its image. Your original reply is available below.")
                }
            }
        }

        nonisolated static func htmlSource(_ data: Data) throws -> String {
            guard
                !data.isEmpty, data.count <= 512 * 1_024,
                let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            return text
        }

        private func loadHTMLResource(id: UUID, reference: String, base: String, kind: String, key: String) {
            guard resourceTasks[key] == nil else { return }
            let token = generation
            resourceTasks[key] = Task { [weak self] in
                guard let self else { return }
                var path = "", mime = "", base64 = "", failure = ""
                do {
                    path = try RichChatHTMLResource.path(for: reference, relativeTo: base, kind: kind)
                    guard let htmlLoader else { throw CocoaError(.featureUnsupported) }
                    let bytes = try await htmlLoader(id, path)
                    (mime, base64) = try await RichChatHTMLResource.prepare(bytes, path: path)
                } catch is CancellationError { return }
                catch { failure = error.localizedDescription }
                guard generation == token, !Task.isCancelled, let webView else { return }
                resourceTasks[key] = nil
                do {
                    _ = try await webView.callAsyncJavaScript(
                        "window.orbieChat.htmlResource(key, base64, mime, path, error);",
                        arguments: ["key": key, "base64": base64, "mime": mime, "path": path, "error": failure],
                        in: nil, contentWorld: .page
                    )
                } catch {
                    guard generation == token else { return }
                    fail("The HTML preview could not load its resources. Your original reply is available below.")
                }
            }
        }

        private func loadHTML(id: UUID, path: String, key: String) {
            guard resourceTasks[key] == nil else { return }
            let token = generation
            resourceTasks[key] = Task { [weak self] in
                guard let self else { return }
                var source = "", failure = ""
                do {
                    guard let htmlLoader else { throw CocoaError(.featureUnsupported) }
                    let bytes = try await htmlLoader(id, path)
                    do { source = try Self.htmlSource(bytes) }
                    catch { failure = "HTML previews require a non-empty UTF-8 file no larger than 512 KiB." }
                } catch is CancellationError { return }
                catch { failure = error.localizedDescription }
                guard generation == token, !Task.isCancelled, let webView else { return }
                resourceTasks[key] = nil
                do {
                    _ = try await webView.callAsyncJavaScript("window.orbieChat.html(key, source, error);", arguments: ["key": key, "source": source, "error": failure], in: nil, contentWorld: .page)
                } catch {
                    guard generation == token else { return }
                    fail("The HTML preview could not be loaded. Your original reply is available below.")
                }
            }
        }

        static func isMarkdownReference(_ reference: RichChatMessage.Reference) -> Bool {
            guard !reference.target.hasSuffix("/"), reference.target.removingPercentEncoding?.hasSuffix("/") != true else { return false }
            return TerminalArtifactPreview.isMarkdown(path: reference.path)
        }

        static func isMermaidReference(_ reference: RichChatMessage.Reference) -> Bool {
            guard !reference.target.hasSuffix("/"), reference.target.removingPercentEncoding?.hasSuffix("/") != true else { return false }
            return TerminalArtifactPreview.isMermaid(path: reference.path)
        }

        nonisolated static func markdownSource(_ data: Data) throws -> String {
            guard
                !data.isEmpty, data.count <= 512 * 1_024,
                let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            return text
        }

        nonisolated static func mermaidSource(_ data: Data) throws -> String {
            guard
                !data.isEmpty, data.count <= 64 * 1_024,
                let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            return text
        }

        private func loadMarkdown(id: UUID, path: String, key: String) {
            guard resourceTasks[key] == nil else { return }
            let token = generation
            guard let markdownLoader else {
                Task { [weak self] in
                    guard let self, generation == token, let webView else { return }
                    _ = try? await webView.callAsyncJavaScript("window.orbieChat.markdown(key, '', '');", arguments: ["key": key], in: nil, contentWorld: .page)
                }
                return
            }
            resourceTasks[key] = Task { [weak self] in
                guard let self else { return }
                var source = "", failure = ""
                do {
                    let bytes = try await markdownLoader(id, path)
                    do { source = try Self.markdownSource(bytes) }
                    catch { failure = "Markdown previews require a non-empty UTF-8 file no larger than 512 KiB." }
                } catch is CancellationError { return }
                catch { failure = error.localizedDescription }
                guard generation == token, !Task.isCancelled, let webView else { return }
                resourceTasks[key] = nil
                do {
                    _ = try await webView.callAsyncJavaScript("window.orbieChat.markdown(key, source, error);", arguments: ["key": key, "source": source, "error": failure], in: nil, contentWorld: .page)
                } catch {
                    guard generation == token else { return }
                    fail("The Markdown preview could not be loaded. Your original reply is available below.")
                }
            }
        }

        private func loadMermaidFile(id: UUID, path: String, key: String) {
            guard resourceTasks[key] == nil else { return }
            let token = generation
            guard let mermaidLoader else {
                Task { [weak self] in
                    guard let self, generation == token, let webView else { return }
                    _ = try? await webView.callAsyncJavaScript("window.orbieChat.mermaidFile(key, '', '');", arguments: ["key": key], in: nil, contentWorld: .page)
                }
                return
            }
            resourceTasks[key] = Task { [weak self] in
                guard let self else { return }
                var source = "", failure = ""
                do {
                    let bytes = try await mermaidLoader(id, path)
                    do { source = try Self.mermaidSource(bytes) }
                    catch { failure = "Mermaid previews require a non-empty UTF-8 file no larger than 64 KiB." }
                } catch is CancellationError { return }
                catch { failure = error.localizedDescription }
                guard generation == token, !Task.isCancelled, let webView else { return }
                resourceTasks[key] = nil
                do {
                    _ = try await webView.callAsyncJavaScript("window.orbieChat.mermaidFile(key, source, error);", arguments: ["key": key, "source": source, "error": failure], in: nil, contentWorld: .page)
                } catch {
                    guard generation == token else { return }
                    fail("The diagram preview could not be loaded. Your original reply is available below.")
                }
            }
        }

        private struct Event: Decodable {
            let kind: String
            var messageID: UUID?
            var target: String?
            var reference: Int?
            var key: String?
            var height: Double?
            var base: String?
            var resourceType: String?
            var expanded: Bool?
            var follow: Bool?
            var scrollKey: String?
            var anchorMessageID: UUID?
            var anchorOffsetTop: Double?
            var scrollY: Double?
        }

        func webView(_: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            let url = action.request.url
            if action.targetFrame?.isMainFrame == true {
                return action.navigationType == .other && (url == Self.origin || url?.absoluteString == "about:blank") ? .allow : .cancel
            }
            return action.navigationType == .other && ["about:srcdoc", "about:blank"].contains(url?.absoluteString ?? "") ? .allow : .cancel
        }

        func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
            guard view === webView else { return }
            fail("The conversation preview stopped. Reload it to try again.")
        }
    }

    #if os(macOS)
        private struct RichChatWebView: NSViewRepresentable {
            let webView: WKWebView
            let onLoadEarlier: (@MainActor () async -> Void)?
            func makeNSView(context: Context) -> WKWebView {
                webView
            }

            func updateNSView(_: WKWebView, context: Context) { }
        }
    #else
        private struct RichChatWebView: UIViewRepresentable {
            let webView: WKWebView
            let onLoadEarlier: (@MainActor () async -> Void)?

            func makeCoordinator() -> Coordinator {
                Coordinator()
            }

            func makeUIView(context: Context) -> WKWebView {
                context.coordinator.configure(webView, onLoadEarlier: onLoadEarlier)
                return webView
            }

            func updateUIView(_ view: WKWebView, context: Context) {
                context.coordinator.configure(view, onLoadEarlier: onLoadEarlier)
            }

            static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
                coordinator.task?.cancel()
                view.scrollView.refreshControl = nil
            }

            @MainActor
            final class Coordinator: NSObject {
                private var onLoadEarlier: (@MainActor () async -> Void)?
                private let refreshControl = UIRefreshControl()
                var task: Task<Void, Never>?

                override init() {
                    super.init()
                    refreshControl.accessibilityLabel = "Load earlier messages"
                    refreshControl.addTarget(self, action: #selector(loadEarlier), for: .valueChanged)
                }

                func configure(_ view: WKWebView, onLoadEarlier: (@MainActor () async -> Void)?) {
                    self.onLoadEarlier = onLoadEarlier
                    // A refresh control lets the content scroll view own pulls at its top edge.
                    // The sheet's navigation bar keeps its existing dismissal gesture.
                    view.scrollView.refreshControl = onLoadEarlier == nil ? nil : refreshControl
                    view.scrollView.alwaysBounceVertical = onLoadEarlier != nil
                }

                @objc
                private func loadEarlier() {
                    guard task == nil else { return }
                    task = Task { [weak self] in
                        guard let self else { return }
                        await onLoadEarlier?()
                        refreshControl.endRefreshing()
                        task = nil
                    }
                }
            }
        }
    #endif
#endif
