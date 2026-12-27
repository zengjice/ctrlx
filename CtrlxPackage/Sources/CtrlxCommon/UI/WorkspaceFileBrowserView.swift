#if os(macOS) || os(iOS)
    import CtrlxNetworking
    import Dependencies
    import ImageIO
    import PDFKit
    import SwiftUI
    import UniformTypeIdentifiers

    /// Host files on all three surfaces. Only a local source can supply a native URL.
    @MainActor
    public struct WorkspaceFileBrowserView: View {
        @Environment(\.resourceTabActions) private var resourceActions
        @Bindable private var tab: FileBrowserTab
        private let source: FileBrowserSource
        private let currentMarkdownSource: () -> FileBrowserSource
        @FocusState private var searchFocused: Bool
        @Dependency(ClipboardClient.self) private var clipboard
        @Environment(\.scenePhase) private var scenePhase
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var destination: Destination?
        @State private var showsImporter = false
        @State private var showsFolderPrompt = false
        @State private var folderName = ""
        @State private var folderRequest: FolderRequest?
        @State private var actionMessage: String?
        @State private var isAnnotating = false
        #if os(macOS)
            @Environment(\.colorScheme) private var colorScheme
        #else
            @Environment(\.horizontalSizeClass) private var horizontalSizeClass
            @State private var markdownEdit: MarkdownEdit?
            @State private var showsSearchBar = false
            @State private var previewSwipeBackOffset: CGFloat = 0
            @State private var previewSwipeBackTracker = FileBrowserPreviewSwipeTracker()
            @GestureState private var isPreviewSwipeGestureLive = false

            private struct MarkdownEdit: Identifiable {
                let id = UUID()
                let file: FileBrowserEntry
                let draft: FileBrowserMarkdownDraft
                let sourceID: String
            }
        #endif

        private struct Destination {
            let path: String
            let source: FileBrowserSource
        }

        private struct FolderRequest: Identifiable {
            let id = UUID()
            let destination: Destination
            let name: String
        }

        public init(
            tab: FileBrowserTab,
            source: FileBrowserSource,
            currentMarkdownSource: (() -> FileBrowserSource)? = nil
        ) {
            self.tab = tab
            self.source = source
            self.currentMarkdownSource = currentMarkdownSource ?? { source }
        }

        public var body: some View {
            let upload = tab.uploadSession.upload
            VStack(spacing: 0) {
                navigation.disabled(isAnnotating)
                if tab.uploadSession.isRunning {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(upload.filename).lineLimit(1)
                            if let path = tab.uploadSession.directory {
                                Text("To: \(path)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            ProgressView(value: Double(upload.sentBytes), total: Double(max(1, upload.totalBytes)))
                            Text("\(upload.sentBytes.formatted(.byteCount(style: .file))) / \(upload.totalBytes.formatted(.byteCount(style: .file)))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Button("Cancel") { tab.cancelUploads() }
                            .accessibilityIdentifier("file-upload-cancel")
                    }.padding(10)
                } else if let summary = upload.summary {
                    ScrollView {
                        Text(summary).font(.caption).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                            .accessibilityIdentifier("file-upload-summary")
                    }.frame(maxHeight: 90)
                }
                if folderRequest != nil {
                    ProgressView("Creating folder…").padding(10)
                }
                if let actionMessage {
                    Text(actionMessage).font(.caption).textSelection(.enabled).padding(10)
                }
                Divider()
                #if os(macOS)
                    FileBrowserSplitView {
                        directory.disabled(isAnnotating)
                    } preview: {
                        preview
                    }
                #else
                    iosContentPane
                #endif
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #if os(iOS)
                // Refreshes replace the preview child while the editor keeps its draft.
                .sheet(item: $markdownEdit) { edit in
                    FileBrowserMarkdownEditor(file: edit.file, draft: edit.draft, sourceID: edit.sourceID, source: currentMarkdownSource, onSaved: {
                        markdownEdit = nil
                        if tab.selectedFile == edit.file.path {
                            tab.refresh += 1
                        }
                    })
                }
            #endif
                .task(id: tab.loadKey(source: source)) { await tab.load(source: source) }
                .task(id: previewKey) {
                    await tab.loadPreview(source: source)
                }
                .task(id: folderRequest?.id) { await createFolder() }
            #if os(macOS)
                .onPasteCommand(of: [.png, .jpeg, .tiff]) { _ in pasteImage() }
            #endif
                .onDisappear {
                    tab.suspendPreview()
                    // The iOS document picker can cover this view without closing its tab.
                    if !showsImporter {
                        cancelPendingActions()
                    }
                }
                .onChange(of: source.unavailableReason) { _, _ in sourceChanged() }
                .onChange(of: source.uploadUnavailableReason) { _, _ in sourceChanged() }
                .onChange(of: source.id) { _, _ in sourceChanged() }
                .onChange(of: source.connectionID) { _, _ in sourceChanged() }
                .onChange(of: scenePhase) { _, phase in
                    #if os(iOS)
                        if phase != .active {
                            resetPreviewSwipeBack(animated: false)
                        }
                        if phase == .background {
                            tab.cancelUploads()
                            cancelPendingActions()
                        }
                    #endif
                }
            #if os(iOS)
                .onChange(of: tab.selectedFile) { _, _ in
                    resetPreviewSwipeBack(animated: false)
                }
                .onChange(of: isAnnotating) { _, annotating in
                    if annotating {
                        if isPreviewSwipeGestureLive {
                            previewSwipeBackTracker.reject()
                            previewSwipeBackOffset = 0
                        } else {
                            resetPreviewSwipeBack(animated: false)
                        }
                    }
                }
                .onChange(of: isPreviewSwipeGestureLive) { _, live in
                    if !live, previewSwipeBackTracker.phase != .undecided {
                        resetPreviewSwipeBack(animated: previewSwipeBackOffset != 0)
                    }
                }
            #endif
                .alert("New Folder", isPresented: $showsFolderPrompt) {
                    TextField("Folder name", text: $folderName)
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    #endif
                    Button("Cancel", role: .cancel) { destination = nil }
                    Button("Create") {
                        if let destination {
                            folderRequest = .init(destination: destination, name: folderName)
                        }
                    }.disabled(!RoomDirectoryName.isValid(folderName))
                } message: {
                    Text("Create in \(destination?.path ?? ""). Enter one folder name, without /.")
                }
                .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
                    guard let target = destination, target.source.id == source.id, source.unavailableReason == nil else { return }
                    destination = nil
                    switch result {
                    case let .success(urls):
                        if !urls.isEmpty {
                            startUpload(.files(urls), destination: target)
                        }
                    case let .failure(error): actionMessage = error.localizedDescription
                    }
                }
                .onChange(of: tab.searchFocusRequest, initial: true) { _, value in
                    if value > 0 {
                        #if os(iOS)
                            showsSearchBar = true
                        #endif
                        searchFocused = true
                    }
                }
        }

        private struct PreviewKey: Equatable {
            let file: FileBrowserPreviewSession.Key
            let unavailable: String?
            let downloadUnavailable: String?
        }

        private var previewKey: PreviewKey {
            .init(
                file: tab.previewKey(for: source),
                unavailable: source.unavailableReason,
                downloadUnavailable: source.downloadUnavailableReason
            )
        }

        private func updateSearch(query: String, mode: FileBrowserSearchMode) {
            #if os(iOS)
                tab.updateSearch(query: query, mode: mode, dismissPreview: true)
            #else
                tab.updateSearch(query: query, mode: mode, dismissPreview: false)
            #endif
        }

        #if os(iOS)
            private func resetPreviewSwipeBack(animated: Bool) {
                previewSwipeBackTracker.reset()
                guard previewSwipeBackOffset != 0 else { return }
                if animated {
                    CtrlxMotion.withAnimation(.momentum, reduceMotion: reduceMotion) {
                        previewSwipeBackOffset = 0
                    }
                } else {
                    previewSwipeBackOffset = 0
                }
            }

            private var iosContentPane: some View {
                let directoryTransition: AnyTransition = reduceMotion ? .opacity : .move(edge: .leading).combined(with: .opacity)
                let previewTransition: AnyTransition = reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity)
                return ZStack {
                    if tab.selectedFile == nil {
                        directory
                            .transition(directoryTransition)
                    } else {
                        preview
                            .offset(x: reduceMotion ? 0 : previewSwipeBackOffset)
                            .simultaneousGesture(previewSwipeBackGesture)
                            .transition(previewTransition)
                    }
                }
                .animation(CtrlxMotion.animation(.snappy, reduceMotion: reduceMotion), value: tab.selectedFile)
            }

            private var previewSwipeBackGesture: some Gesture {
                DragGesture(minimumDistance: 14, coordinateSpace: .local)
                    .updating($isPreviewSwipeGestureLive) { _, state, _ in
                        state = true
                    }
                    .onChanged { value in
                        let position = tab.previewSession.position
                        let previousPhase = previewSwipeBackTracker.phase
                        let nextOffset = previewSwipeBackTracker.update(
                            startX: value.startLocation.x,
                            translation: value.translation,
                            isAnnotating: isAnnotating,
                            allowsLeadingEdgeSwipeBack: position.allowsLeadingEdgeSwipeBack
                        )
                        if previousPhase == .active, previewSwipeBackTracker.phase == .rejected {
                            CtrlxMotion.withAnimation(.momentum, reduceMotion: reduceMotion) {
                                previewSwipeBackOffset = 0
                            }
                        } else {
                            previewSwipeBackOffset = nextOffset
                        }
                    }
                    .onEnded { value in
                        let position = tab.previewSession.position
                        guard
                            let settlement = previewSwipeBackTracker.end(
                                translationX: value.translation.width,
                                velocityX: value.velocity.width,
                                isAnnotating: isAnnotating,
                                allowsLeadingEdgeSwipeBack: position.allowsLeadingEdgeSwipeBack
                            ) else {
                            previewSwipeBackOffset = 0
                            return
                        }
                        CtrlxMotion.withMomentumAnimation(
                            gestureVelocity: settlement.shouldDismiss ? value.velocity.width : -value.velocity.width,
                            remainingDistance: settlement.remainingOffset,
                            reduceMotion: reduceMotion
                        ) {
                            previewSwipeBackOffset = 0
                            if settlement.shouldDismiss {
                                tab.selectedFile = nil
                            }
                        }
                    }
            }
        #endif

        private var navigation: some View {
            #if os(iOS)
                let isCompactWidth = horizontalSizeClass == .compact
            #else
                let isCompactWidth = false
            #endif
            return VStack(spacing: 8) {
                HStack(spacing: 4) {
                    Button { tab.navigate(tab.path.map { ($0 as NSString).deletingLastPathComponent }) } label: {
                        Label("Parent Directory", symbol: .arrowTurnLeftUp).labelStyle(.iconOnly)
                    }
                    .buttonStyle(.ctrlxToolbarIcon)
                    .disabled(tab.path == nil || tab.path == "/")
                    .help("Go to Parent Directory")
                    if !isCompactWidth {
                        Button { tab.navigate(tab.homeDirectory) } label: { Label("Home", symbol: .house).labelStyle(.iconOnly) }
                            .buttonStyle(.ctrlxToolbarIcon)
                    }
                    TextField("Host directory", text: $tab.pathInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { tab.navigate(tab.pathInput) }
                    #if os(iOS)
                        .frame(minWidth: 90)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    #endif
                    #if os(iOS)
                        Button {
                            CtrlxMotion.withAnimation(.snappy, reduceMotion: reduceMotion) {
                                if showsSearchBar || !tab.query.isEmpty {
                                    updateSearch(query: "", mode: tab.searchMode)
                                    showsSearchBar = false
                                    searchFocused = false
                                } else {
                                    showsSearchBar = true
                                    searchFocused = true
                                }
                            }
                        } label: {
                            Label(
                                showsSearchBar || !tab.query.isEmpty ? "Close Search" : "Search Files",
                                symbol: showsSearchBar || !tab.query.isEmpty ? .xmarkCircleFill : .magnifyingglass
                            )
                            .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.ctrlxToolbarIcon)
                        .accessibilityIdentifier("file-search-toggle")
                    #endif
                    if
                        let descriptor = tab.hostTab, let sessionID = descriptor.resourceSessionID,
                        let path = tab.selectedFile ?? tab.path, let actions = resourceActions {
                        ResourceAgentMenu(kind: .files, tabID: descriptor.id, sessionID: sessionID, grant: nil, path: path, request: actions.request)
                    }
                    if !isCompactWidth {
                        Button { tab.refresh += 1 } label: { Label("Refresh", symbol: .arrowClockwise).labelStyle(.iconOnly) }
                            .buttonStyle(.ctrlxToolbarIcon)
                    }
                    #if os(macOS)
                        fileWriteActions.labelStyle(.iconOnly)
                    #endif
                    Menu {
                        #if os(iOS)
                            if isCompactWidth {
                                Button { tab.navigate(tab.homeDirectory) } label: {
                                    Label("Home Directory", symbol: .house)
                                }
                                Button { tab.refresh += 1 } label: {
                                    Label("Refresh", symbol: .arrowClockwise)
                                }
                                Divider()
                            }
                            fileWriteActions
                        #endif
                        if let reason = source.creationUnavailableReason ?? source.uploadUnavailableReason {
                            Text(reason)
                        }
                        #if os(iOS)
                            Divider()
                        #endif
                        if tab.sourcePaneID != nil {
                            Button { tab.navigate(nil) } label: { Label("Source Pane Directory", symbol: .terminal) }
                        }
                        Toggle("Show Hidden Files", isOn: $tab.includeHidden)
                        #if os(iOS)
                            Button("Copy Directory Path") {
                                if let path = tab.path {
                                    clipboard.setString(path)
                                }
                            }
                        #endif
                    } label: {
                        Label("File Browser Options", symbol: .ellipsisCircle)
                            .labelStyle(.iconOnly)
                        #if os(iOS)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(.rect)
                        #endif
                    }
                }
                #if os(macOS)
                    searchBarRow
                #else
                    if showsSearchBar || !tab.query.isEmpty {
                        searchBarRow
                            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    }
                #endif
            }
            .padding(10)
            .ctrlxSurface(.chromeBar, cornerRadius: 0)
            .disabled(source.unavailableReason != nil)
        }

        private var searchBarRow: some View {
            HStack {
                TextField("Search files", text: Binding(
                    get: { tab.query },
                    set: { updateSearch(query: $0, mode: tab.searchMode) }
                )).textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                #endif
                Picker("Search", selection: Binding(
                    get: { tab.searchMode },
                    set: { updateSearch(query: tab.query, mode: $0) }
                )) {
                    Text("Name").tag(FileBrowserSearchMode.name)
                    Text("Text").tag(FileBrowserSearchMode.content)
                }
                .labelsHidden()
                .fixedSize()
            }
        }

        @ViewBuilder
        private var fileWriteActions: some View {
            Button {
                guard captureDestination() else { return }
                folderName = ""
                showsFolderPrompt = true
            } label: { Label("New Folder…", symbol: .folderBadgePlus) }
                .help(source.creationUnavailableReason ?? "New Folder…")
                .accessibilityIdentifier("file-browser-new-folder")
                .disabled(writesBusy || tab.path == nil || tab.isLoading || source.creationUnavailableReason != nil)
            Button {
                guard captureDestination() else { return }
                showsImporter = true
            } label: {
                Label(source.localFileURL == nil ? "Upload Files…" : "Import Files…", symbol: .squareAndArrowUp)
            }
            .help(source.uploadUnavailableReason ?? (source.localFileURL == nil ? "Upload Files…" : "Import Files…"))
            .accessibilityIdentifier("file-browser-upload")
            .disabled(writesBusy || tab.path == nil || tab.isLoading || source.uploadUnavailableReason != nil)
            Button(action: pasteImage) {
                Label("Paste Image", symbol: .photoBadgePlus)
            }
            .help(source.uploadUnavailableReason ?? "Paste Image")
            .disabled(writesBusy || tab.path == nil || source.uploadUnavailableReason != nil)
            .accessibilityIdentifier("file-browser-paste-image")
        }

        private var writesBusy: Bool {
            tab.uploadSession.isRunning || folderRequest != nil
        }

        private func pasteImage() {
            guard captureDestination(), let destination else { return }
            do {
                let content = try clipboard.workspaceContent()
                guard content.kind != .text else { throw FileBrowserError.message("Copy an image to save it in this directory.") }
                startUpload(.image(content), destination: destination)
            } catch { actionMessage = error.localizedDescription }
            self.destination = nil
        }

        private func captureDestination() -> Bool {
            guard let path = tab.path, !writesBusy, source.unavailableReason == nil else { return false }
            destination = Destination(path: path, source: source)
            actionMessage = nil
            return true
        }

        private func startUpload(_ input: FileBrowserUploadSession.Input, destination: Destination) {
            tab.uploadSession.start(input, directory: destination.path, source: destination.source) { [weak tab] in
                tab?.refresh += 1
            }
        }

        private func sourceChanged() {
            tab.uploadSession.configure(source: source)
            cancelPendingActions()
        }

        private func cancelPendingActions() {
            folderRequest = nil
            destination = nil
            showsImporter = false
            showsFolderPrompt = false
        }

        private func createFolder() async {
            guard let request = folderRequest else { return }
            defer {
                if folderRequest?.id == request.id {
                    folderRequest = nil
                    destination = nil
                }
            }
            do {
                guard let create = request.destination.source.createDirectory else {
                    throw FileBrowserError.message("Update the Host Mac to create folders.")
                }
                try Task.checkCancellation()
                _ = try await create(.init(parentDirectory: request.destination.path, name: request.name))
                try Task.checkCancellation()
                guard folderRequest?.id == request.id else { return }
                actionMessage = "Created \(request.name) in \(request.destination.path)."
                if tab.path == request.destination.path {
                    tab.query = ""
                    tab.selectedFile = nil
                }
                tab.refresh += 1
            } catch {
                if !Task.isCancelled, folderRequest?.id == request.id {
                    actionMessage = error.localizedDescription
                }
            }
        }

        private var directory: some View {
            VStack(spacing: 0) {
                if let error = tab.error {
                    Text(error).foregroundStyle(.secondary).padding().textSelection(.enabled)
                }
                if tab.isLoading {
                    ProgressView().padding()
                }
                List {
                    if let result = tab.searchResults {
                        ForEach(result.matches) { match in
                            VStack(alignment: .leading) {
                                row(match.entry)
                                Text(match.entry.path).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                if let line = match.lineText {
                                    Text("\(match.lineNumber ?? 0): \(line)").font(.caption.monospaced()).lineLimit(2)
                                }
                            }
                        }
                        if result.isTruncated {
                            Text("Search limit reached. Narrow the directory or query.").font(.caption).foregroundStyle(.secondary)
                        }
                        if result.matches.isEmpty {
                            Text("No matches")
                        }
                    } else if let listing = tab.listing {
                        ForEach(listing.entries) { item in
                            FileBrowserTreeRow(item: item, tab: tab, source: source, depth: 0)
                        }
                        if listing.entries.isEmpty {
                            Text("Empty folder").foregroundStyle(.secondary)
                        }
                        if listing.nextOffset != nil {
                            Button("Load More") { Task { await tab.loadDirectory(listing.directory, more: true, source: source) } }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }

        private func row(_ item: FileBrowserEntry) -> some View {
            Button {
                if item.kind == .directory {
                    tab.navigate(item.path)
                } else {
                    tab.selectedFile = item.path
                }
            } label: {
                Label(item.name, symbol: item.kind == .directory ? .folder : .docPlaintextFill)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu { Button("Copy Path") { clipboard.setString(item.path) } }
        }

        private var preview: some View {
            FileBrowserFilePreview(tab: tab, source: source, onEditingChanged: { isAnnotating = $0 }, onEditMarkdown: openMarkdownEditor)
                .id(FilePreviewIdentity(path: tab.selectedFile, refresh: tab.refresh, sourceID: source.id))
        }

        private func openMarkdownEditor(_ file: FileBrowserEntry, data: Data) {
            #if os(macOS)
                FileBrowserMarkdownEditorWindow.present(
                    file: file, data: data, tab: tab, sourceID: source.id, colorScheme: colorScheme, source: currentMarkdownSource
                )
            #else
                markdownEdit = .init(file: file, draft: FileBrowserMarkdownDraft(data: data), sourceID: source.id)
            #endif
        }

        private struct FilePreviewIdentity: Hashable {
            let path: String?
            let refresh: Int
            let sourceID: String
        }
    }

    @MainActor
    private struct FileBrowserFilePreview: View {
        let tab: FileBrowserTab
        let source: FileBrowserSource
        let onEditingChanged: (Bool) -> Void
        let onEditMarkdown: (FileBrowserEntry, Data) -> Void
        @Environment(\.browserAnnotationContext) private var annotationContext
        @Environment(\.openURL) private var openURL
        @Dependency(ClipboardClient.self) private var clipboard
        private var capture: FilePreviewCapture {
            tab.previewSession.capture
        }

        @State private var captureRequest: UUID?
        @State private var isAnnotating = false
        @State private var clipboardMessage: String?
        @State private var documentLinkError: String?

        private var documentLink: FileBrowserPreviewActions.Link? {
            tab.previewSession.actions.link
        }

        private var documentKey: OpenKey {
            .init(path: tab.selectedFile ?? "", sourceID: source.id, connectionID: source.connectionID, unavailable: source.unavailableReason, downloadUnavailable: source.downloadUnavailableReason)
        }

        private var preferredTarget: AgentImageTarget? {
            annotationContext?.targets.first { $0.paneID == tab.sourcePaneID }
        }

        var body: some View {
            VStack(spacing: 0) {
                if let path = tab.selectedFile {
                    let key = OpenKey(
                        path: path,
                        sourceID: source.id,
                        connectionID: source.connectionID,
                        unavailable: source.unavailableReason,
                        downloadUnavailable: source.downloadUnavailableReason
                    )
                    header(path)
                        .disabled(isAnnotating)
                        .padding(10)
                    if let clipboardMessage {
                        Text(clipboardMessage).font(.caption).padding(.horizontal, 10)
                    }
                    if let documentLinkError {
                        Text(documentLinkError).font(.caption).textSelection(.enabled).padding(10)
                    }
                    if documentLink != nil {
                        ProgressView("Opening link…").controlSize(.small).padding(10)
                    }
                    Divider()
                    FileBrowserOpenActions(path: path, source: source, session: tab.openSession)
                        .id(key)
                        .disabled(isAnnotating)
                    BrowserAnnotationSurface(
                        preferredTarget: preferredTarget,
                        requiresRecipientSelection: preferredTarget == nil,
                        capture: { try await capture.capture(filename: path) },
                        onEditingChanged: { editing in
                            isAnnotating = editing
                            onEditingChanged(editing)
                        },
                        captureRequest: captureRequest,
                        identifierPrefix: "file"
                    ) {
                        VStack(spacing: 0) { fileContent(path) }
                            // Reconnection resets downloads/players, not the frozen annotation.
                            .id(key)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    ContentUnavailableView("Select a File", symbol: .docPlaintextFill, description: "Preview files from the Host without downloading a folder.")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: documentKey) {
                tab.previewSession.actions.link = nil
                documentLinkError = nil
            }
            .task(id: documentLink?.id) {
                guard let request = documentLink else { return }
                defer {
                    if documentLink?.id == request.id {
                        tab.previewSession.actions.link = nil
                    }
                }
                do {
                    if request.url.isFileURL {
                        try await tab.openMarkdownLink(request.url, from: request.documentPath, source: source)
                    } else {
                        openURL(request.url)
                    }
                } catch {
                    if !(error is CancellationError), !Task.isCancelled {
                        documentLinkError = error.localizedDescription
                    }
                }
            }
        }

        private func header(_ path: String) -> some View {
            ViewThatFits(in: .horizontal) {
                HStack {
                    heading(path)
                    Spacer()
                    editActions(path)
                    fileMenu(path)
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        heading(path)
                        Spacer()
                        fileMenu(path)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack { editActions(path) }
                        VStack(alignment: .leading) { editActions(path) }
                    }
                }
            }
        }

        @ViewBuilder
        private func heading(_ path: String) -> some View {
            #if os(iOS)
                Button {
                    tab.selectedFile = nil
                } label: {
                    Label("Files", symbol: .chevronLeft)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
            #endif
            Text((path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
        }

        @ViewBuilder
        private func editActions(_ path: String) -> some View {
            if let info = tab.preview, info.path == path, info.kind == .markdown, !info.isSymbolicLink {
                Button {
                    guard let data = tab.previewData else { return }
                    onEditMarkdown(info, data)
                } label: {
                    Label("Edit Markdown", symbol: .pencil).labelStyle(.titleAndIcon)
                }
                .buttonStyle(.bordered)
                .disabled(tab.previewData == nil || source.markdownEditingUnavailableReason != nil)
                .help(source.markdownEditingUnavailableReason ?? "Edit Markdown")
                .accessibilityIdentifier("file-edit-markdown")
            }
            if annotationContext != nil {
                ScreenshotAnnotationButton { captureRequest = UUID() }
                    .disabled(annotationContext?.isAvailable != true || tab.isPreviewLoading || !supportsAnnotation(path))
                    .help("Mark the visible file preview and add it to an Agent input")
                    .accessibilityIdentifier("file-annotate")
            }
        }

        private func fileMenu(_ path: String) -> some View {
            Menu {
                Button("Copy Path") { clipboard.setString(path) }
                if
                    let data = tab.previewData, tab.preview?.kind == .text || tab.preview?.kind == .markdown,
                    let text = String(data: data, encoding: .utf8) {
                    Button("Copy Text") { clipboard.setString(text) }
                }
                if let data = tab.previewData, tab.preview?.kind == .image {
                    Button("Copy Image") {
                        do {
                            try clipboard.setWorkspaceContent(WorkspaceClipboard.image(data))
                            clipboardMessage = "Image copied."
                        } catch { clipboardMessage = error.localizedDescription }
                    }
                }
                if tab.preview?.kind == .markdown, let reason = source.markdownEditingUnavailableReason {
                    Text(reason)
                }
                Button("Refresh Preview") { tab.refresh += 1 }
            } label: {
                Label("File Actions", symbol: .ellipsisCircle)
                    .labelStyle(.iconOnly)
                #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                #endif
            }
        }

        private func supportsAnnotation(_ path: String) -> Bool {
            if FileBrowserOfficeDocument.supports(path: path) || FileBrowserVideo.supports(path: path) {
                return true
            }
            if let type = UTType(filenameExtension: (path as NSString).pathExtension), type.conforms(to: .movie) {
                return true
            }
            guard tab.previewData != nil, let kind = tab.preview?.kind else { return false }
            return [.text, .markdown, .image, .pdf].contains(kind)
        }

        @ViewBuilder
        private func fileContent(_ path: String) -> some View {
            let session = tab.previewSession
            let isCurrent = session.key == tab.previewKey(for: source)
            if !isCurrent || tab.isPreviewLoading {
                ProgressView().padding()
            }
            if isCurrent, let error = tab.previewError {
                Text(error).padding().textSelection(.enabled)
            }
            if
                isCurrent, session.isReady, session.hasContent || tab.previewData != nil || tab.previewURL != nil
                || FileBrowserOfficeDocument.supports(path: path) || (source.localFileURL == nil && FileBrowserVideo.supports(path: path)) {
                let generation = session.generation
                RetainedFileBrowserPreview(session: session, generation: generation) {
                    if FileBrowserOfficeDocument.supports(path: path) {
                        FileBrowserOfficePreview(path: path, source: source, capture: capture)
                    } else if source.localFileURL == nil, FileBrowserVideo.supports(path: path) {
                        FileBrowserVideoPreview(path: path, source: source, capture: capture, playback: session.playback, position: session.position)
                    } else if let data = tab.previewData, let info = tab.preview {
                        FileBrowserPreview(data: data, kind: info.kind, path: info.path, capture: capture, position: session.position, onOpenFileLink: { [actions = session.actions] url in
                            actions.link = .init(url: url, documentPath: path)
                        }, markdownDocument: .init(info: info, source: source)).id(info.path)
                    } else {
                        #if os(macOS)
                            if let url = tab.previewURL {
                                FileBrowserMediaPreview(player: session.player(url: url), capture: capture)
                            }
                        #endif
                    }
                }
                .id(generation)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }

        private struct OpenKey: Hashable {
            let path: String
            let sourceID: String
            let connectionID: UUID?
            let unavailable: String?
            let downloadUnavailable: String?
        }
    }

    @MainActor
    private struct FileBrowserTreeRow: View {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.colorSchemeContrast) private var contrast
        let item: FileBrowserEntry
        @Bindable var tab: FileBrowserTab
        let source: FileBrowserSource
        let depth: Int
        @Dependency(ClipboardClient.self) private var clipboard

        private var isSelectedFile: Bool {
            item.kind != .directory && tab.selectedFile == item.path
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    #if os(macOS)
                        if item.kind == .directory, depth < 20 {
                            Button {
                                CtrlxMotion.withAnimation(.snappy, reduceMotion: reduceMotion) {
                                    if tab.expanded.contains(item.path) {
                                        tab.expanded.remove(item.path)
                                    } else {
                                        tab.expanded.insert(item.path)
                                    }
                                }
                            } label: {
                                (tab.expanded.contains(item.path) ? Symbols.chevronDown : Symbols.chevronRight).image
                                    .frame(width: 18, height: 18)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.ctrlxPressable(pressedScale: 0.9, showsHoverHighlight: true, cornerRadius: 4))
                            .accessibilityLabel("Expand \(item.name)")
                        }
                    #endif
                    Button {
                        if item.kind == .directory {
                            tab.navigate(item.path)
                        } else {
                            tab.selectedFile = item.path
                        }
                    } label: {
                        Label(item.name, symbol: item.kind == .directory ? .folder : .docPlaintextFill)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                        #if os(iOS)
                            .frame(minHeight: 44)
                        #endif
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                isSelectedFile
                                    ? Color.accentColor.opacity(contrast == .increased ? 0.24 : 0.14)
                                    : .clear,
                                in: RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
                            )
                            .overlay {
                                if isSelectedFile, contrast == .increased {
                                    RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
                                        .strokeBorder(Color.accentColor, lineWidth: 1.25)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.ctrlxPressable(pressedScale: 0.99, showsHoverHighlight: true, cornerRadius: CtrlxCornerRadius.xs))
                    .accessibilityAddTraits(isSelectedFile ? .isSelected : [])
                }
                .contextMenu { Button("Copy Path") { clipboard.setString(item.path) } }
                #if os(macOS)
                    if tab.expanded.contains(item.path), depth < 20 {
                        Group {
                            if let listing = tab.listings[item.path] {
                                ForEach(listing.entries) { child in
                                    FileBrowserTreeRow(item: child, tab: tab, source: source, depth: depth + 1)
                                }
                                if listing.nextOffset != nil {
                                    Button("Load More") { Task { await tab.loadDirectory(item.path, more: true, source: source) } }
                                }
                            } else {
                                Button("Load Folder") { Task { await tab.loadDirectory(item.path, more: false, source: source) } }
                            }
                        }
                        .padding(.leading, 16)
                        .task(id: tab.listing?.revision) {
                            if tab.listings[item.path] == nil {
                                await tab.loadDirectory(item.path, more: false, source: source)
                            }
                        }
                    }
                #endif
            }
        }
    }

    struct FileBrowserPreview: View {
        let data: Data
        let kind: FileBrowserKind
        let path: String
        let capture: FilePreviewCapture
        let position: FileBrowserPreviewPosition
        let onOpenFileLink: (URL) -> Void
        let markdownDocument: FileBrowserMarkdownDocument
        @State private var image: CGImage?
        @State private var imageFailed = false
        @FocusState private var imageFocused: Bool
        @State private var scrollPosition = ScrollPosition(edge: .top)
        @State private var recordsScroll = false
        @State private var restoredScroll = false
        #if os(iOS)
            @State private var readingScale: CGFloat = 1
            @GestureState private var magnification: CGFloat = 1
            @ScaledMetric(relativeTo: .body) private var bodySize = 17.0
            private var displayedReadingScale: CGFloat {
                min(3, max(1, readingScale * magnification))
            }
        #endif
        var body: some View {
            Group {
                switch kind {
                case .markdown:
                    FileBrowserMarkdownPreview(data: data, info: markdownDocument.info, source: markdownDocument.source, capture: capture, position: position, onOpenFileLink: onOpenFileLink)
                case .text:
                    FilePreviewSnapshotView(capture: capture) {
                        ScrollView([.vertical, .horizontal]) {
                            Text(String(decoding: data, as: UTF8.self))
                            #if os(iOS)
                                .font(.system(size: bodySize * displayedReadingScale, design: .monospaced))
                            #else
                                .font(.system(.body, design: .monospaced))
                            #endif
                                .textSelection(.enabled).padding().frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                        .scrollPosition($scrollPosition)
                        .onScrollGeometryChange(for: CGPoint.self) { geometry in
                            CGPoint(x: geometry.contentOffset.x + geometry.contentInsets.leading, y: geometry.contentOffset.y + geometry.contentInsets.top)
                        } action: { _, offset in
                            if recordsScroll, position.acceptsUpdates {
                                position.scroll = offset
                            }
                        }
                        .onScrollPhaseChange { _, phase in
                            if phase == .interacting {
                                restoredScroll = true
                                recordsScroll = true
                            }
                        }
                        .onScrollGeometryChange(for: CGFloat.self) { geometry in
                            geometry.contentSize.height
                        } action: { _, contentHeight in
                            guard !restoredScroll, contentHeight > 0 else { return }
                            let saved = position.scroll
                            if saved != .zero {
                                scrollPosition.scrollTo(point: saved)
                            }
                            restoredScroll = true
                            recordsScroll = true
                        }
                        #if os(iOS)
                        .simultaneousGesture(MagnifyGesture()
                            .updating($magnification) { value, scale, _ in scale = value.magnification }
                            .onEnded { value in
                                readingScale = min(3, max(1, readingScale * value.magnification))
                                position.isZoomed = readingScale > 1.01
                            })
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in
                            readingScale = 1
                            position.isZoomed = false
                        }
                        #endif
                    }
                case .image:
                    if let image {
                        FilePreviewSnapshotView(capture: capture) {
                            #if os(iOS)
                                LocalImagePreview(image: image, onZoomChange: { position.isZoomed = $0 }).padding()
                            #else
                                Image(decorative: image, scale: 1).resizable().scaledToFit().padding()
                                    .focusable()
                                    .focused($imageFocused)
                                    .onTapGesture { imageFocused = true }
                                    .onCopyCommand {
                                        guard let content = try? WorkspaceClipboard.image(data) else { return [] }
                                        let provider = NSItemProvider()
                                        provider.registerDataRepresentation(
                                            forTypeIdentifier: content.kind == .png ? UTType.png.identifier : UTType.jpeg.identifier,
                                            visibility: .all
                                        ) { completion in
                                            completion(content.data, nil)
                                            return nil
                                        }
                                        return [provider]
                                    }
                            #endif
                        }
                    } else if imageFailed {
                        Text("This image cannot be decoded.")
                    } else {
                        ProgressView()
                    }
                case .pdf: FileBrowserPDF(data: data, capture: capture, position: position)
                default: Text("Preview unavailable")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: data) {
                guard kind == .image, image == nil else { return }
                image = await Task.detached(priority: .utility) {
                    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil as CGImage? }
                    return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 2_048,
                    ] as CFDictionary)
                }.value
                imageFailed = image == nil
            }
        }
    }

    #if os(macOS)
        private struct FileBrowserPDF: NSViewRepresentable {
            let data: Data
            let capture: FilePreviewCapture
            let position: FileBrowserPreviewPosition
            func makeNSView(context: Context) -> PDFView {
                let view = PDFView()
                view.autoScales = true
                registerPDFCapture(view, capture: capture, owner: context.coordinator.owner)
                return view
            }

            func updateNSView(_ view: PDFView, context: Context) {
                if context.coordinator.data != data {
                    view.document = PDFDocument(data: data)
                    context.coordinator.data = data
                    restorePDFPosition(view, position: position)
                }
            }

            func makeCoordinator() -> Coordinator {
                Coordinator()
            }

            final class Coordinator { var data: Data?
                let owner = UUID()
            }
        }
    #else
        private struct FileBrowserPDF: UIViewRepresentable {
            let data: Data
            let capture: FilePreviewCapture
            let position: FileBrowserPreviewPosition
            func makeUIView(context: Context) -> PDFView {
                let view = PDFView()
                view.autoScales = true
                registerPDFCapture(view, capture: capture, owner: context.coordinator.owner)
                return view
            }

            func updateUIView(_ view: PDFView, context: Context) {
                if context.coordinator.data != data {
                    view.document = PDFDocument(data: data)
                    context.coordinator.data = data
                    restorePDFPosition(view, position: position)
                }
            }

            func makeCoordinator() -> Coordinator {
                Coordinator()
            }

            final class Coordinator { var data: Data?
                let owner = UUID()
            }
        }
    #endif

    @MainActor
    private func restorePDFPosition(_ view: PDFView, position: FileBrowserPreviewPosition) {
        if let page = view.document?.page(at: position.pdfPage) {
            if let point = position.pdfPoint {
                view.go(to: PDFDestination(page: page, at: point))
            } else {
                view.go(to: page)
            }
        }
        position.isContentPannedOrZoomed = { [weak view] in
            guard let view else { return false }
            let fitScale = view.scaleFactorForSizeToFit
            return fitScale > 0 && view.scaleFactor > fitScale * 1.05
        }
        position.capturePDF = { [weak view, weak position] in
            guard
                let position, let view, let document = view.document, let destination = view.currentDestination,
                let page = destination.page else { return }
            position.pdfPage = document.index(for: page)
            position.pdfPoint = destination.point
        }
    }

    /// Pure policy governing iOS in-page preview swipe-back so horizontally scrolled
    /// documents, zoomed images/PDFs, annotations, and the system Back edge (<32 pt)
    /// always keep gesture priority.
    enum FileBrowserPreviewSwipePolicy {
        static let minimumStartX: CGFloat = 32
        static let maximumStartX: CGFloat = 88
        static let commitDistance: CGFloat = 72

        static func shouldBegin(
            startX: CGFloat,
            translation: CGSize,
            isAnnotating: Bool,
            allowsLeadingEdgeSwipeBack: Bool
        ) -> Bool {
            guard !isAnnotating, allowsLeadingEdgeSwipeBack else { return false }
            guard startX > minimumStartX, startX <= maximumStartX else { return false }
            return translation.width > 0 && translation.width > abs(translation.height) * 1.5
        }

        static func shouldDismiss(translationX: CGFloat, velocityX: CGFloat) -> Bool {
            FluidPhysics.projectedDirection(
                offset: max(0, translationX),
                velocity: velocityX,
                commitDistance: commitDistance,
                decelerationRate: FluidPhysics.snappyDecelerationRate
            ) == 1
        }
    }

    /// Per-gesture tri-state tracker for iOS in-page preview swipe-back.
    /// Once a drag is rejected (because content owns horizontal/vertical scrolling, zoom,
    /// annotation, or out-of-edge start), it stays `.rejected` until lift-off or reset so
    /// scrolling back to the leading edge within the same drag never triggers dismissal.
    struct FileBrowserPreviewSwipeTracker: Equatable {
        enum Phase: Equatable {
            case undecided
            case active
            case rejected
        }

        struct Settlement: Equatable {
            let shouldDismiss: Bool
            let remainingOffset: CGFloat
        }

        private(set) var phase: Phase = .undecided
        private(set) var offset: CGFloat = 0

        mutating func update(
            startX: CGFloat,
            translation: CGSize,
            isAnnotating: Bool,
            allowsLeadingEdgeSwipeBack: Bool
        ) -> CGFloat {
            switch phase {
            case .undecided:
                guard
                    FileBrowserPreviewSwipePolicy.shouldBegin(
                        startX: startX,
                        translation: translation,
                        isAnnotating: isAnnotating,
                        allowsLeadingEdgeSwipeBack: allowsLeadingEdgeSwipeBack
                    ) else {
                    phase = .rejected
                    offset = 0
                    return 0
                }
                phase = .active
            case .active:
                guard !isAnnotating, allowsLeadingEdgeSwipeBack else {
                    phase = .rejected
                    offset = 0
                    return 0
                }
            case .rejected:
                offset = 0
                return 0
            }

            offset = FluidPhysics.previewOffset(
                translation: max(0, translation.width),
                hasTargetInDirection: true,
                dimension: 220,
                maxFreeShift: 180
            )
            return offset
        }

        mutating func end(
            translationX: CGFloat,
            velocityX: CGFloat,
            isAnnotating: Bool,
            allowsLeadingEdgeSwipeBack: Bool
        ) -> Settlement? {
            let wasActive = phase == .active
            let remaining = max(24, offset)
            phase = .undecided
            offset = 0
            guard wasActive else { return nil }
            let shouldDismiss = !isAnnotating
                && allowsLeadingEdgeSwipeBack
                && FileBrowserPreviewSwipePolicy.shouldDismiss(
                    translationX: translationX,
                    velocityX: velocityX
                )
            return Settlement(shouldDismiss: shouldDismiss, remainingOffset: remaining)
        }

        mutating func reject() {
            phase = .rejected
            offset = 0
        }

        mutating func reset() {
            phase = .undecided
            offset = 0
        }
    }

    @MainActor
    private func registerPDFCapture(_ view: PDFView, capture: FilePreviewCapture, owner: UUID) {
        capture.bind(owner: owner) { [weak view] in
            guard let view, let document = view.document, let page = view.currentPage else {
                throw FileBrowserError.message("Wait for the PDF preview to load.")
            }
            return try .init(image: FilePreviewCapture.snapshot(view), detail: "Page \(document.index(for: page) + 1)")
        }
    }
#endif
