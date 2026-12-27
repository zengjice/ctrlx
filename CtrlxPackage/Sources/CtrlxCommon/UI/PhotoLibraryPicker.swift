#if os(iOS) || os(macOS)
    import Photos
    import SwiftUI
    #if os(iOS)
        import PhotosUI
        import UIKit

        @MainActor
        final package class PhotoLibraryPickerTestBacking {
            package struct Driver {
                package let toggle: @MainActor (PhotoLibraryPhoto) -> Void
                package let openPreview: @MainActor (PhotoLibraryPhoto, Int) -> Void
                package let closePreview: @MainActor () -> Void
                package let submitFromPreview: @MainActor () -> Bool
                package let submitFromGrid: @MainActor () -> Bool
                package let isPreviewPresented: @MainActor () -> Bool
                package let canSubmitFromPreview: @MainActor () -> Bool
                package let isAdding: @MainActor () -> Bool
                package let errorMessage: @MainActor () -> String?
                package let selectionIDs: @MainActor () -> [String]
                package let setAuthorizingAccess: @MainActor (Bool) -> Void
            }

            package let photos: [PhotoLibraryPhoto]
            package let pageSource: any PhotoLibraryPageSource
            package let thumbnail: (PhotoLibraryPhoto) -> UIImage?
            package let validateBeforeAdd: (PhotoLibraryPhoto) throws -> Void
            package var driver: Driver?

            package init(
                photos: [PhotoLibraryPhoto],
                pageSource: any PhotoLibraryPageSource,
                thumbnail: @escaping (PhotoLibraryPhoto) -> UIImage?,
                validateBeforeAdd: @escaping (PhotoLibraryPhoto) throws -> Void = { _ in }
            ) {
                self.photos = photos
                self.pageSource = pageSource
                self.thumbnail = thumbnail
                self.validateBeforeAdd = validateBeforeAdd
            }
        }

        @MainActor
        private struct PhotoLibraryTestDriverBridge: UIViewRepresentable {
            let backing: PhotoLibraryPickerTestBacking
            let driver: PhotoLibraryPickerTestBacking.Driver

            func makeUIView(context _: Context) -> UIView {
                backing.driver = driver
                let view = UIView(frame: .zero)
                view.isHidden = true
                return view
            }

            func updateUIView(_: UIView, context _: Context) {
                backing.driver = driver
            }
        }

        @MainActor
        final private class PhotoLibraryTestSelectedPageSource: PhotoLibraryPageSource {
            private let photos: [PhotoLibraryPhoto]
            private let backing: PhotoLibraryPickerTestBacking

            init(photos: [PhotoLibraryPhoto], backing: PhotoLibraryPickerTestBacking) {
                self.photos = photos
                self.backing = backing
            }

            var count: Int {
                photos.count
            }

            func photo(at index: Int) -> PhotoLibraryPhoto? {
                photos.indices.contains(index) ? photos[index] : nil
            }

            func index(of photoID: String) -> Int? {
                photos.firstIndex { $0.id == photoID }
            }

            func initialImage(for photo: PhotoLibraryPhoto) -> UIImage? {
                backing.thumbnail(photo)
            }

            func loadStream(for photo: PhotoLibraryPhoto) -> AsyncThrowingStream<PhotoLibraryImageUpdate, any Error> {
                backing.pageSource.loadStream(for: photo)
            }
        }
    #endif

    @MainActor
    package struct PhotoLibraryPicker: View {
        package let limit: Int
        package let add: @MainActor ([PhotoLibraryPhoto]) async throws -> Void
        #if os(iOS)
            private let testBacking: PhotoLibraryPickerTestBacking?
        #endif
        @Environment(\.dismiss) private var dismiss
        @Environment(\.scenePhase) private var scenePhase
        @Environment(\.displayScale) private var displayScale
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        #if os(iOS)
            @Environment(\.horizontalSizeClass) private var horizontalSizeClass

            @MainActor
            final private class AuthorizationStateRelay {
                private var onFinish: (() -> Void)?

                func arm(_ action: @escaping () -> Void) {
                    onFinish = action
                }

                func finish() {
                    let action = onFinish
                    onFinish = nil
                    action?()
                }

                func cancel() {
                    onFinish = nil
                }
            }
        #endif

        @Binding private var isSubmitting: Bool
        @Binding private var isAuthorizingAccess: Bool
        #if os(iOS)
            @State private var authorizationRelay = AuthorizationStateRelay()
        #endif
        @State private var access = PHAuthorizationStatus.notDetermined
        @State private var assets: PHFetchResult<PHAsset>?
        #if os(iOS)
            @State private var recentPhotoCount = 0
            @State private var albums: [AlbumOption] = []
        #else
            @State private var macAlbums: [PHAssetCollection] = []
        #endif
        @State private var album: PHAssetCollection?
        @State private var model: PhotoLibraryPickerModel
        @State private var pendingAdd: PendingAddRequest?
        @State private var error: String?
        @State private var thumbnailCache = PhotoLibraryThumbnailCache()
        #if os(iOS)
            @State private var previewChromeVisible = true
            @State private var dragDismissProgress: CGFloat = 0
            @State private var pagerSourceRevision = 0
            @State private var limitNoticeToken: UUID?
            @State private var pendingGridScrollTarget: GridScrollTarget?
        #endif

        #if os(iOS)
            private struct AlbumOption: Identifiable {
                let collection: PHAssetCollection
                let title: String
                let count: Int
                let isSmartAlbum: Bool

                var id: String {
                    collection.localIdentifier
                }
            }

            private struct GridScrollTarget: Equatable {
                let id = UUID()
                let photoID: String
            }
        #endif

        private var adding: Bool {
            pendingAdd != nil
        }

        private var inlinePreview: PhotoLibraryPhoto? {
            #if os(macOS)
                model.preview?.currentPhoto
            #else
                nil
            #endif
        }

        private var thumbnailPixelSize: Int {
            let basePoints: CGFloat = 110
            return max(220, Int((basePoints * max(displayScale, 2)).rounded()))
        }

        private var stripThumbnailPixelSize: Int {
            max(96, Int((48 * max(displayScale, 2)).rounded()))
        }

        package init(
            limit: Int,
            isSubmitting: Binding<Bool> = .constant(false),
            isAuthorizingAccess: Binding<Bool> = .constant(false),
            add: @escaping @MainActor ([PhotoLibraryPhoto]) async throws -> Void
        ) {
            self.limit = limit
            _isSubmitting = isSubmitting
            _isAuthorizingAccess = isAuthorizingAccess
            self.add = add
            #if os(iOS)
                self.testBacking = nil
            #endif
            _model = State(initialValue: PhotoLibraryPickerModel(limit: limit))
        }

        #if os(iOS)
            package init(
                limit: Int,
                isSubmitting: Binding<Bool> = .constant(false),
                isAuthorizingAccess: Binding<Bool> = .constant(false),
                testBacking: PhotoLibraryPickerTestBacking,
                add: @escaping @MainActor ([PhotoLibraryPhoto]) async throws -> Void
            ) {
                self.limit = limit
                _isSubmitting = isSubmitting
                _isAuthorizingAccess = isAuthorizingAccess
                self.add = add
                self.testBacking = testBacking
                _model = State(initialValue: PhotoLibraryPickerModel(limit: limit))
            }
        #endif

        package var body: some View {
            #if os(macOS)
                macBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .frame(minWidth: 520, idealWidth: 680, minHeight: 430, idealHeight: 580)
                    .modifier(lifecycleModifier)
            #else
                iosBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .modifier(lifecycleModifier)
            #endif
        }

        private var usesLiveLibrary: Bool {
            #if os(iOS)
                testBacking == nil
            #else
                true
            #endif
        }

        private var lifecycleModifier: some ViewModifier {
            LifecycleModifier(
                usesLiveLibrary: usesLiveLibrary,
                isSubmitting: isSubmitting,
                isPreviewPresented: isIOSPreviewPresented,
                hasPhotoAccess: hasPhotoAccess,
                pendingAdd: $pendingAdd,
                scenePhase: scenePhase,
                onInitialAppear: {
                    guard usesLiveLibrary else { return }
                    if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
                        isAuthorizingAccess = true
                        defer { isAuthorizingAccess = false }
                        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                    }
                    if !Task.isCancelled {
                        refreshAccess()
                    }
                },
                onBecomeActive: {
                    guard usesLiveLibrary else { return }
                    let latest = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                    if latest != access || assets == nil || latest == .limited {
                        refreshAccess()
                    }
                },
                onLibraryChanged: {
                    guard usesLiveLibrary else { return }
                    refreshAccess()
                },
                onDisappear: {
                    isAuthorizingAccess = false
                    #if os(iOS)
                        authorizationRelay.cancel()
                        testBacking?.driver = nil
                    #endif
                    thumbnailCache.resetPreheat()
                },
                onRunAdd: { request in
                    error = nil
                    do {
                        for photo in request.photos {
                            #if os(iOS)
                                if let testBacking {
                                    try testBacking.validateBeforeAdd(photo)
                                } else {
                                    _ = try photo.currentAsset()
                                }
                            #else
                                _ = try photo.currentAsset()
                            #endif
                        }
                        try await add(request.photos)
                        try Task.checkCancellation()
                        dismiss()
                    } catch is CancellationError {
                        if pendingAdd?.id == request.id {
                            pendingAdd = nil
                        }
                    } catch {
                        if usesLiveLibrary {
                            refreshAccess()
                        }
                        self.error = error.localizedDescription
                        if pendingAdd?.id == request.id {
                            pendingAdd = nil
                        }
                    }
                }
            )
        }

        private var isIOSPreviewPresented: Bool {
            #if os(iOS)
                model.preview != nil
            #else
                false
            #endif
        }

        // MARK: - macOS Presentation

        #if os(macOS)
            private var macBody: some View {
                VStack(spacing: 0) {
                    HStack {
                        Button(inlinePreview == nil ? "Cancel" : "Back") {
                            if inlinePreview == nil {
                                dismiss()
                            } else {
                                _ = model.closePreview()
                            }
                        }
                        .keyboardShortcut(.cancelAction)
                        .disabled(isSubmitting)
                        Spacer()
                        if inlinePreview != nil {
                            Text("Photo Preview").font(.headline)
                        } else if assets != nil {
                            macAlbumMenu
                        } else {
                            Text("Photo Library").font(.headline)
                        }
                        Spacer()
                        Button(model.submitButtonTitle(fromPreview: false)) {
                            submit(fromPreview: false)
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.canSubmitFromGrid || adding)
                    }
                    .padding()
                    Divider()
                    ZStack {
                        macLibrary
                            .opacity(inlinePreview == nil ? 1 : 0)
                            .allowsHitTesting(inlinePreview == nil)
                            .accessibilityHidden(inlinePreview != nil)
                        if let preview = inlinePreview {
                            VStack(spacing: 12) {
                                PhotoLibraryPreview(
                                    photo: preview,
                                    initialImage: thumbnailCache.cachedImage(for: preview, targetPixels: thumbnailPixelSize)
                                )
                                .id(preview)
                                Button(model.isSelected(preview) ? "Deselect Photo" : "Select Photo") {
                                    _ = model.toggle(preview, isAdding: adding)
                                }
                                .disabled(!model.canToggle(preview, isAdding: adding))
                                .padding(.bottom, 12)
                            }
                            .background(.background)
                        }
                    }
                    if adding {
                        ProgressView("Adding Photos…").padding()
                    } else if let error {
                        Text(error).foregroundStyle(.red).font(.callout).padding()
                    }
                }
            }

            @ViewBuilder private var macLibrary: some View {
                if let assets {
                    if assets.firstObject != nil {
                        ScrollView {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 94), spacing: 8)], spacing: 8) {
                                ForEach(0..<assets.count, id: \.self) { index in
                                    let asset = assets.object(at: index)
                                    macCell(asset, index: index)
                                        .id(asset.localIdentifier)
                                }
                            }
                            .padding(12)
                        }
                        .id(album?.localIdentifier)
                        .disabled(adding)
                    } else {
                        ContentUnavailableView("No Photos", symbol: .photo)
                    }
                } else if access == .notDetermined {
                    ProgressView("Opening Photo Library…")
                } else {
                    ContentUnavailableView(
                        "Photo Library Access Required", symbol: .photo,
                        description: "Allow Photos access in Settings to browse and enlarge photos here."
                    )
                }
            }

            private func macCell(_ asset: PHAsset, index: Int) -> some View {
                let photo = PhotoLibraryPhoto(asset: asset)
                return ZStack(alignment: .bottomTrailing) {
                    Button {
                        model.openAlbumPreview(at: photo, albumIndex: index)
                    } label: {
                        GeometryReader { geometry in
                            PhotoLibraryThumbnail(
                                asset: asset,
                                photo: photo,
                                targetPixels: thumbnailPixelSize,
                                cache: thumbnailCache
                            )
                            .id(photo)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                        }
                        .aspectRatio(1, contentMode: .fit)
                        .background(.quaternary)
                        .clipShape(.rect(cornerRadius: 8))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(assetAccessibilityLabel(asset))
                    macSelectionButton(photo).padding(4)
                }
                .onAppear {
                    if let assets {
                        thumbnailCache.preheat(
                            assets: assets,
                            around: index,
                            targetPixels: thumbnailPixelSize
                        )
                    }
                }
            }

            private var macAlbumMenu: some View {
                Menu {
                    Button("Recent Photos") { loadPhotos(in: nil) }
                    ForEach(macAlbums, id: \.localIdentifier) { collection in
                        Button(collection.localizedTitle ?? "Album") { loadPhotos(in: collection) }
                    }
                } label: {
                    Text(album?.localizedTitle ?? "Recent Photos").font(.headline)
                }
                .accessibilityLabel("Photo album")
                .disabled(adding)
            }

            private func macSelectionButton(_ photo: PhotoLibraryPhoto) -> some View {
                Button {
                    _ = model.toggle(photo, isAdding: adding)
                } label: {
                    Label(model.isSelected(photo) ? "Deselect photo" : "Select photo", symbol: model.isSelected(photo) ? .checkmarkCircleFill : .circle)
                        .labelStyle(.iconOnly)
                        .font(.title3)
                        .padding(9)
                        .foregroundStyle(model.isSelected(photo) ? Color.accentColor : .primary)
                        .background(.regularMaterial, in: .circle)
                }
                .buttonStyle(.plain)
                .disabled(!model.canToggle(photo, isAdding: adding))
            }
        #endif

        // MARK: - iOS Presentation

        #if os(iOS)
            private var iosColumnCount: Int {
                horizontalSizeClass == .regular ? 6 : 4
            }

            private var iosBody: some View {
                ZStack {
                    iosGridScreen
                        .allowsHitTesting(model.preview == nil)
                        .accessibilityHidden(model.preview != nil)

                    if let session = model.preview {
                        iosPreviewOverlay(session)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
                            .zIndex(1)
                    }

                    if adding {
                        Color.black.opacity(0.35)
                            .ignoresSafeArea()
                            .overlay {
                                ProgressView("Adding Photos…")
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 14)
                                    .background(.regularMaterial, in: .rect(cornerRadius: 14))
                            }
                            .zIndex(2)
                    }
                }
                .background {
                    if let testBacking {
                        PhotoLibraryTestDriverBridge(
                            backing: testBacking,
                            driver: .init(
                                toggle: { handleToggle($0) },
                                openPreview: { openPreviewFromGrid($0, index: $1) },
                                closePreview: { closeIOSPreview() },
                                submitFromPreview: {
                                    guard model.canSubmitFromPreview, !adding else { return false }
                                    submit(fromPreview: true)
                                    return true
                                },
                                submitFromGrid: {
                                    guard model.canSubmitFromGrid, !adding else { return false }
                                    submit(fromPreview: false)
                                    return true
                                },
                                isPreviewPresented: { model.preview != nil },
                                canSubmitFromPreview: { model.canSubmitFromPreview },
                                isAdding: { adding },
                                errorMessage: { error },
                                selectionIDs: { model.selection.map(\.id) },
                                setAuthorizingAccess: { isAuthorizingAccess = $0 }
                            )
                        )
                    }
                }
                .task(id: limitNoticeToken) {
                    guard limitNoticeToken != nil else { return }
                    try? await Task.sleep(for: .milliseconds(2_200))
                    if !Task.isCancelled {
                        limitNoticeToken = nil
                    }
                }
            }

            private var iosGridScreen: some View {
                VStack(spacing: 0) {
                    iosTopBar
                    Divider()
                    if access == .limited {
                        limitedAccessBanner
                        Divider()
                    }
                    iosLibraryGrid
                    if let error {
                        iosBanner(message: error, isError: true) {
                            self.error = nil
                        }
                    } else if limitNoticeToken != nil {
                        iosBanner(message: "You can select up to \(limit) photos.", isError: false) {
                            limitNoticeToken = nil
                        }
                    }
                    if assets != nil || testBacking != nil {
                        iosGridBottomBar
                    }
                }
                .background(.background)
            }

            private var iosTopBar: some View {
                HStack(spacing: 8) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                    .contentShape(.rect)
                    .disabled(isSubmitting || adding)
                    .accessibilityIdentifier("photo-picker-cancel")

                    Spacer(minLength: 4)

                    if assets != nil {
                        iosAlbumMenu
                    } else if testBacking != nil {
                        Text("Recent Photos")
                            .font(.headline)
                    } else {
                        Text("Photo Library")
                            .font(.headline)
                    }

                    Spacer(minLength: 4)

                    Color.clear
                        .frame(width: 44, height: 44)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
            }

            private var limitedAccessBanner: some View {
                HStack(spacing: 10) {
                    Text("Showing selected photos only.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Select More…") {
                        presentLimitedLibraryPicker()
                    }
                    .font(.footnote.weight(.semibold))
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                    .disabled(adding)
                    .accessibilityIdentifier("photo-picker-limited-manage")
                }
                .padding(.horizontal, 14)
                .background(.secondary.opacity(0.08))
            }

            @ViewBuilder private var iosLibraryGrid: some View {
                if let testBacking {
                    if !testBacking.photos.isEmpty {
                        let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: iosColumnCount)
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVGrid(columns: columns, spacing: 2) {
                                    ForEach(Array(testBacking.photos.enumerated()), id: \.element.id) { index, photo in
                                        iosTestGridCell(photo, index: index, backing: testBacking)
                                            .id(photo.id)
                                    }
                                }
                                .padding(2)
                            }
                            .disabled(adding)
                            .onChange(of: pendingGridScrollTarget) { _, target in
                                guard let target else { return }
                                proxy.scrollTo(target.photoID, anchor: .center)
                                pendingGridScrollTarget = nil
                            }
                        }
                    } else {
                        ContentUnavailableView("No Photos", symbol: .photo)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if let assets {
                    if assets.firstObject != nil {
                        let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: iosColumnCount)
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVGrid(columns: columns, spacing: 2) {
                                    ForEach(0..<assets.count, id: \.self) { index in
                                        let asset = assets.object(at: index)
                                        iosGridCell(asset, index: index)
                                            .id(asset.localIdentifier)
                                    }
                                }
                                .padding(2)
                            }
                            .id(album?.localIdentifier ?? "recent")
                            .disabled(adding)
                            .onChange(of: pendingGridScrollTarget) { _, target in
                                guard let target else { return }
                                if reduceMotion {
                                    proxy.scrollTo(target.photoID, anchor: .center)
                                } else {
                                    withAnimation(CtrlxMotion.Preset.snappy.animation) {
                                        proxy.scrollTo(target.photoID, anchor: .center)
                                    }
                                }
                                pendingGridScrollTarget = nil
                            }
                        }
                    } else {
                        ContentUnavailableView("No Photos", symbol: .photo)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if access == .notDetermined {
                    ProgressView("Opening Photo Library…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView {
                        Label("Photo Library Access Required", symbol: .photo)
                    } description: {
                        Text("Allow Photos access in Settings to browse and enlarge photos here.")
                    } actions: {
                        Button {
                            openSettings()
                        } label: {
                            Label("Open Settings", symbol: .gearshape)
                                .frame(minHeight: 32)
                        }
                        .buttonStyle(.borderedProminent)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("photo-picker-open-settings")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            private func iosTestGridCell(
                _ photo: PhotoLibraryPhoto,
                index: Int,
                backing: PhotoLibraryPickerTestBacking
            ) -> some View {
                let order = model.selectionIndex(of: photo)
                let dimmed = model.isAtLimit && order == nil

                return ZStack(alignment: .topTrailing) {
                    Button {
                        openPreviewFromGrid(photo, index: index)
                    } label: {
                        Color.clear
                            .aspectRatio(1, contentMode: .fit)
                            .overlay {
                                if let image = backing.thumbnail(photo) {
                                    Image(uiImage: image).resizable().scaledToFill()
                                } else {
                                    Symbols.photo.image.foregroundStyle(.secondary)
                                }
                            }
                            .background(.quaternary)
                            .clipped()
                            .opacity(dimmed ? 0.55 : 1)
                            .overlay {
                                if order != nil {
                                    Rectangle()
                                        .strokeBorder(Color.accentColor, lineWidth: 2.5)
                                }
                            }
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("photo-picker-cell-\(photo.id)")

                    iosSelectionBadgeButton(photo, order: order, onDarkBackdrop: false)
                }
            }

            private func iosGridCell(_ asset: PHAsset, index: Int) -> some View {
                let photo = PhotoLibraryPhoto(asset: asset)
                let order = model.selectionIndex(of: photo)
                let dimmed = model.isAtLimit && order == nil

                return ZStack(alignment: .topTrailing) {
                    Button {
                        openPreviewFromGrid(photo, index: index)
                    } label: {
                        GeometryReader { geometry in
                            PhotoLibraryThumbnail(
                                asset: asset,
                                photo: photo,
                                targetPixels: thumbnailPixelSize,
                                cache: thumbnailCache
                            )
                            .id(photo.cacheKeyToken)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                        }
                        .aspectRatio(1, contentMode: .fit)
                        .background(.quaternary)
                        .opacity(dimmed ? 0.55 : 1)
                        .overlay {
                            if order != nil {
                                Rectangle()
                                    .strokeBorder(Color.accentColor, lineWidth: 2.5)
                            }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(assetAccessibilityLabel(asset))
                    .accessibilityHint("Double-tap to inspect full-size photo.")
                    .accessibilityIdentifier("photo-picker-cell-\(photo.id)")

                    iosSelectionBadgeButton(photo, order: order, onDarkBackdrop: false)
                }
                .onAppear {
                    if let assets {
                        thumbnailCache.preheat(
                            assets: assets,
                            around: index,
                            targetPixels: thumbnailPixelSize
                        )
                    }
                }
            }

            private func iosSelectionBadgeButton(
                _ photo: PhotoLibraryPhoto,
                order: Int?,
                onDarkBackdrop: Bool
            ) -> some View {
                let disabledAtLimit = model.isAtLimit && order == nil
                return Button {
                    handleToggle(photo)
                } label: {
                    ZStack {
                        if let order {
                            Circle()
                                .fill(Color.accentColor)
                            Circle()
                                .strokeBorder(.white, lineWidth: 1.5)
                            Text("\(order)")
                                .font(.caption2.weight(.bold))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                        } else {
                            Circle()
                                .fill(Color.black.opacity(onDarkBackdrop ? 0.42 : 0.28))
                            Circle()
                                .strokeBorder(Color.white.opacity(disabledAtLimit ? 0.45 : 0.92), lineWidth: 1.75)
                        }
                    }
                    .frame(width: 24, height: 24)
                    .padding(6)
                    .frame(minWidth: 44, minHeight: 44, alignment: .topTrailing)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(adding)
                .accessibilityLabel(order.map { "Selected photo \($0), deselect" } ?? "Select photo")
                .accessibilityIdentifier("photo-picker-select-\(photo.id)")
            }

            private var iosGridBottomBar: some View {
                VStack(spacing: 0) {
                    Divider()
                    HStack(spacing: 12) {
                        Button("Preview") {
                            openSelectedPreview()
                        }
                        .font(.body.weight(.medium))
                        .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                        .contentShape(.rect)
                        .disabled(model.selection.isEmpty || adding)
                        .accessibilityIdentifier("photo-picker-preview-selected")

                        Spacer()

                        if limit > 0, !model.selection.isEmpty {
                            Text("\(model.selection.count) / \(limit)")
                                .font(.footnote.weight(.medium))
                                .monospacedDigit()
                                .foregroundStyle(model.isAtLimit ? Color.accentColor : .secondary)
                        }

                        Button(model.submitButtonTitle(fromPreview: false)) {
                            submit(fromPreview: false)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                        .frame(minHeight: 44)
                        .disabled(!model.canSubmitFromGrid || adding)
                        .accessibilityIdentifier("photo-picker-grid-add")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .background(.bar)
            }

            private func iosPreviewOverlay(_ session: PhotoLibraryPreviewSession) -> some View {
                let pageSource = currentPageSource(for: session.scope)
                let totalCount = max(1, pageSource?.count ?? 1)
                let currentIndex: Int = switch session.scope {
                case .album:
                    min(max(0, model.lastAlbumPreviewIndex ?? 0), totalCount - 1)
                case .selected:
                    max(0, (model.selectionIndex(of: session.currentPhoto) ?? 1) - 1)
                }
                let backdropOpacity = Double(max(0.15, 1 - dragDismissProgress * 0.85))
                let showChrome = previewChromeVisible && dragDismissProgress < 0.05

                return ZStack {
                    Color.black
                        .opacity(backdropOpacity)
                        .ignoresSafeArea()

                    if let pageSource {
                        PhotoLibraryPagerView(
                            source: pageSource,
                            sourceRevision: pagerSourceRevision,
                            currentPhoto: session.currentPhoto,
                            isDismissDisabled: adding || isSubmitting,
                            onPageChange: { photo, index in
                                model.updatePreviewPhoto(
                                    photo,
                                    albumIndex: session.scope == .album ? index : nil
                                )
                            },
                            onToggleChrome: {
                                if reduceMotion {
                                    previewChromeVisible.toggle()
                                } else {
                                    withAnimation(CtrlxMotion.Preset.snappy.animation) {
                                        previewChromeVisible.toggle()
                                    }
                                }
                            },
                            onDragDismissProgress: { progress in
                                dragDismissProgress = progress
                            },
                            onRequestDismiss: {
                                closeIOSPreview()
                            }
                        )
                        .ignoresSafeArea()
                    } else {
                        PhotoLibraryPreview(
                            photo: session.currentPhoto,
                            initialImage: thumbnailCache.cachedImage(for: session.currentPhoto, targetPixels: thumbnailPixelSize)
                        )
                        .id(session.currentPhoto.cacheKeyToken)
                    }

                    VStack(spacing: 0) {
                        iosPreviewTopBar(
                            session: session,
                            currentIndex: currentIndex,
                            totalCount: totalCount
                        )
                        .opacity(showChrome ? 1 : 0)
                        .allowsHitTesting(showChrome)

                        Spacer()

                        iosPreviewBottomBar(session: session)
                            .opacity(showChrome ? 1 : 0)
                            .allowsHitTesting(showChrome)
                    }
                }
                .preferredColorScheme(.dark)
            }

            private func iosPreviewTopBar(
                session: PhotoLibraryPreviewSession,
                currentIndex: Int,
                totalCount: Int
            ) -> some View {
                let creationDate = session.currentPhoto.creationDate
                let order = model.selectionIndex(of: session.currentPhoto)

                return HStack(spacing: 8) {
                    Button {
                        closeIOSPreview()
                    } label: {
                        HStack(spacing: 4) {
                            Symbols.chevronLeft.image
                                .font(.body.weight(.semibold))
                            Text("Back")
                                .font(.body)
                        }
                        .foregroundStyle(.white)
                        .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(adding || isSubmitting)
                    .accessibilityIdentifier("photo-preview-back")

                    Spacer(minLength: 4)

                    VStack(spacing: 1) {
                        Text("\(min(currentIndex + 1, totalCount)) / \(totalCount)")
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                        if let creationDate {
                            Text(creationDate.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.75))
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    iosSelectionBadgeButton(session.currentPhoto, order: order, onDarkBackdrop: true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    LinearGradient(
                        colors: [.black.opacity(0.76), .black.opacity(0.45), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .ignoresSafeArea(edges: .top)
                )
            }

            private func iosPreviewBottomBar(session: PhotoLibraryPreviewSession) -> some View {
                VStack(spacing: 0) {
                    if let error {
                        iosBanner(message: error, isError: true, darkBackdrop: true) {
                            self.error = nil
                        }
                    } else if limitNoticeToken != nil {
                        iosBanner(message: "You can select up to \(limit) photos.", isError: false, darkBackdrop: true) {
                            limitNoticeToken = nil
                        }
                    }

                    if !model.selection.isEmpty {
                        iosSelectedThumbnailStrip(activePhotoID: session.currentPhoto.id)
                    }

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            if model.selection.isEmpty {
                                Text(
                                    model.requiresExplicitSelectionAfterExternalClear
                                        ? "Select a photo to add"
                                        : (limit >= 1 ? "Adds current photo" : "Selection limit reached")
                                )
                                .font(.footnote)
                                .foregroundStyle(.white.opacity(0.82))
                            } else {
                                Text("Selected \(model.selection.count) / \(limit)")
                                    .font(.footnote.weight(.medium))
                                    .monospacedDigit()
                                    .foregroundStyle(.white)
                                if session.scope == .selected {
                                    Text("Selected photos")
                                        .font(.caption2)
                                        .foregroundStyle(.white.opacity(0.68))
                                }
                            }
                        }

                        Spacer()

                        Button(model.submitButtonTitle(fromPreview: true)) {
                            submit(fromPreview: true)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                        .frame(minHeight: 44)
                        .disabled(!model.canSubmitFromPreview || adding)
                        .accessibilityIdentifier("photo-preview-add")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
                .background(
                    Color.black.opacity(0.76)
                        .ignoresSafeArea(edges: .bottom)
                )
            }

            private func iosSelectedThumbnailStrip(activePhotoID: String) -> some View {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(model.selection.enumerated()), id: \.element.id) { index, photo in
                                let isCurrent = photo.id == activePhotoID
                                Button {
                                    jumpToSelected(photo)
                                } label: {
                                    ZStack(alignment: .topTrailing) {
                                        Group {
                                            if let testBacking {
                                                if let image = testBacking.thumbnail(photo) {
                                                    Image(uiImage: image).resizable().scaledToFill()
                                                } else {
                                                    Symbols.photo.image.foregroundStyle(.secondary)
                                                }
                                            } else {
                                                PhotoLibraryThumbnail(
                                                    asset: nil,
                                                    photo: photo,
                                                    targetPixels: stripThumbnailPixelSize,
                                                    cache: thumbnailCache
                                                )
                                            }
                                        }
                                        .frame(width: 48, height: 48)
                                        .clipped()
                                        .background(Color.white.opacity(0.12))

                                        Text("\(index + 1)")
                                            .font(.system(size: 10, weight: .bold))
                                            .monospacedDigit()
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(Color.accentColor, in: .capsule)
                                            .padding(3)
                                    }
                                    .clipShape(.rect(cornerRadius: 7))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 7)
                                            .strokeBorder(isCurrent ? Color.white : Color.white.opacity(0.25), lineWidth: isCurrent ? 2 : 1)
                                    }
                                    .frame(width: 48, height: 48)
                                }
                                .buttonStyle(.plain)
                                .id(photo.id)
                                .accessibilityLabel("Selected photo \(index + 1)")
                                .accessibilityAddTraits(isCurrent ? .isSelected : [])
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 4)
                    }
                    .onChange(of: activePhotoID) { _, id in
                        guard model.selection.contains(where: { $0.id == id }) else { return }
                        if reduceMotion {
                            proxy.scrollTo(id, anchor: .center)
                        } else {
                            withAnimation(CtrlxMotion.Preset.snappy.animation) {
                                proxy.scrollTo(id, anchor: .center)
                            }
                        }
                    }
                }
            }

            private func iosBanner(
                message: String,
                isError: Bool,
                darkBackdrop: Bool = false,
                dismissAction: @escaping () -> Void
            ) -> some View {
                HStack(spacing: 8) {
                    (isError ? Symbols.exclamationmarkTriangle.image : Symbols.infoCircle.image)
                        .foregroundStyle(isError ? Color.red : (darkBackdrop ? Color.white.opacity(0.85) : Color.secondary))
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(isError ? Color.red : (darkBackdrop ? Color.white : Color.primary))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(isError ? "photo-picker-error" : "photo-picker-notice")
                    Spacer(minLength: 4)
                    Button {
                        dismissAction()
                    } label: {
                        Symbols.xmark.image
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(darkBackdrop ? Color.white.opacity(0.75) : Color.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss message")
                }
                .padding(.leading, 14)
                .padding(.trailing, 4)
                .background(
                    isError
                        ? Color.red.opacity(darkBackdrop ? 0.22 : 0.1)
                        : (darkBackdrop ? Color.white.opacity(0.12) : Color.secondary.opacity(0.1))
                )
            }

            private func currentPageSource(for scope: PhotoLibraryPreviewScope) -> (any PhotoLibraryPageSource)? {
                if let testBacking {
                    switch scope {
                    case .album:
                        return testBacking.pageSource
                    case .selected:
                        return PhotoLibraryTestSelectedPageSource(photos: model.selection, backing: testBacking)
                    }
                }
                let preferredPixels = [thumbnailPixelSize, stripThumbnailPixelSize]
                switch scope {
                case .album:
                    guard let assets else { return nil }
                    return PhotoLibraryAlbumPageSource(
                        assets: assets,
                        cache: thumbnailCache,
                        cachedPixelSizes: preferredPixels
                    )
                case .selected:
                    return PhotoLibrarySelectedPageSource(
                        photos: model.selection,
                        cache: thumbnailCache,
                        cachedPixelSizes: preferredPixels
                    )
                }
            }

            private func openPreviewFromGrid(_ photo: PhotoLibraryPhoto, index: Int) {
                previewChromeVisible = true
                dragDismissProgress = 0
                model.openAlbumPreview(at: photo, albumIndex: index)
                pagerSourceRevision &+= 1
            }

            private func openSelectedPreview() {
                guard !model.selection.isEmpty else { return }
                previewChromeVisible = true
                dragDismissProgress = 0
                model.openSelectedPreview()
                pagerSourceRevision &+= 1
            }

            private func jumpToSelected(_ photo: PhotoLibraryPhoto) {
                let previousScope = model.preview?.scope
                model.jumpToSelectedPhoto(photo, albumIndexForID: currentAlbumIndex(for:))
                if model.preview?.scope != previousScope {
                    pagerSourceRevision &+= 1
                }
            }

            private func closeIOSPreview() {
                let scrollTarget = model.closePreview()
                dragDismissProgress = 0
                previewChromeVisible = true
                if let scrollTarget {
                    pendingGridScrollTarget = GridScrollTarget(photoID: scrollTarget)
                }
            }

            private func handleToggle(_ photo: PhotoLibraryPhoto) {
                let previousScope = model.preview?.scope
                let outcome = model.toggle(photo, isAdding: adding)
                switch outcome {
                case .selected,
                     .deselected:
                    UISelectionFeedbackGenerator().selectionChanged()
                    if previousScope == .selected {
                        pagerSourceRevision &+= 1
                    }
                    if !model.isAtLimit {
                        limitNoticeToken = nil
                    }
                case .limitReached:
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                    limitNoticeToken = UUID()
                case .ignored:
                    break
                }
            }

            private func presentLimitedLibraryPicker() {
                guard let controller = topMostViewController() else { return }
                let authorizingBinding = _isAuthorizingAccess
                let relay = authorizationRelay
                authorizingBinding.wrappedValue = true
                relay.arm {
                    authorizingBinding.wrappedValue = false
                }
                PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: controller) { _ in
                    Task { @MainActor in
                        relay.finish()
                    }
                }
            }

            private func topMostViewController() -> UIViewController? {
                let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                let keyWindow = scenes
                    .first { $0.activationState == .foregroundActive }?
                    .windows
                    .first(where: \.isKeyWindow)
                    ?? scenes.flatMap(\.windows).first(where: \.isKeyWindow)
                    ?? scenes.flatMap(\.windows).first
                var current = keyWindow?.rootViewController
                while let presented = current?.presentedViewController {
                    current = presented
                }
                return current
            }

            private func openSettings() {
                guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                UIApplication.shared.open(url)
            }

            private var iosAlbumMenu: some View {
                Menu {
                    Button {
                        loadPhotos(in: nil)
                    } label: {
                        let label = recentPhotoCount > 0 ? "Recent Photos (\(recentPhotoCount))" : "Recent Photos"
                        if album == nil {
                            Label(label, symbol: .checkmark)
                        } else {
                            Text(label)
                        }
                    }
                    let smartAlbums = albums.filter(\.isSmartAlbum)
                    if !smartAlbums.isEmpty {
                        Divider()
                        ForEach(smartAlbums) { option in
                            iosAlbumMenuButton(option)
                        }
                    }
                    let userAlbums = albums.filter { !$0.isSmartAlbum }
                    if !userAlbums.isEmpty {
                        Divider()
                        ForEach(userAlbums) { option in
                            iosAlbumMenuButton(option)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(album?.localizedTitle ?? "Recent Photos")
                            .font(.headline)
                            .lineLimit(1)
                        Symbols.chevronDown.image
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(.primary)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .accessibilityLabel("Photo album")
                .disabled(adding)
            }

            private func iosAlbumMenuButton(_ option: AlbumOption) -> some View {
                Button {
                    loadPhotos(in: option.collection)
                } label: {
                    let label = "\(option.title) (\(option.count))"
                    if album?.localIdentifier == option.id {
                        Label(label, symbol: .checkmark)
                    } else {
                        Text(label)
                    }
                }
            }
        #endif

        // MARK: - Shared Controls & Data

        private func assetAccessibilityLabel(_ asset: PHAsset) -> String {
            asset.creationDate.map { "Preview photo from \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "Preview photo"
        }

        private func submit(fromPreview: Bool) {
            let photos = model.photosToSubmit(fromPreview: fromPreview)
            guard !photos.isEmpty, !adding else { return }
            pendingAdd = PendingAddRequest(photos: photos)
        }

        private var hasPhotoAccess: Bool {
            access == .authorized || access == .limited
        }

        private func currentAlbumIndex(for photoID: String) -> Int? {
            #if os(iOS)
                if let testBacking {
                    return testBacking.photos.firstIndex { $0.id == photoID }
                }
            #endif
            guard let assets else { return nil }
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [photoID], options: nil).firstObject else {
                return nil
            }
            let index = assets.index(of: asset)
            return index == NSNotFound ? nil : index
        }

        private func refreshAccess() {
            access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard hasPhotoAccess else {
                assets = nil
                #if os(iOS)
                    recentPhotoCount = 0
                    albums = []
                #else
                    macAlbums = []
                #endif
                album = nil
                model.clearForRevokedAccess()
                thumbnailCache.resetPreheat()
                return
            }

            let albumID = album?.localIdentifier
            #if os(iOS)
                let imageOptions = imageFetchOptions()
                recentPhotoCount = PHAsset.fetchAssets(with: .image, options: imageOptions).count
                albums = fetchIOSAlbumOptions(imageOptions: imageOptions)
                loadPhotos(in: albums.first { $0.id == albumID }?.collection)
                let fallbackToAdjacent = true
            #else
                let fetchedAlbums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
                macAlbums = (0..<fetchedAlbums.count).map(fetchedAlbums.object(at:))
                loadPhotos(in: macAlbums.first { $0.localIdentifier == albumID })
                let fallbackToAdjacent = false
            #endif

            let identifiers = model.selection.map(\.id) + (model.preview.map { [$0.currentPhoto.id] } ?? [])
            guard !identifiers.isEmpty else { return }
            let accessible = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
            let accessiblePhotos = (0..<accessible.count).map { PhotoLibraryPhoto(asset: accessible.object(at: $0)) }
            let result = model.reconcile(
                accessiblePhotos: accessiblePhotos,
                albumCount: assets?.count ?? 0,
                albumIndexForID: currentAlbumIndex(for:),
                albumPhotoAt: { index in
                    guard let assets, index >= 0, index < assets.count else { return nil }
                    return PhotoLibraryPhoto(asset: assets.object(at: index))
                },
                fallbackToAdjacentAlbumPhoto: fallbackToAdjacent
            )
            if result.editedSelectedPhoto {
                error = PhotoLibraryReadError.changed.localizedDescription
            } else {
                #if os(iOS)
                    if result.removedSelectedPhoto {
                        error = PhotoLibraryReadError.removed.localizedDescription
                    } else if result.replacedPreviewPhoto, model.selection.isEmpty {
                        error = PhotoLibraryReadError.previewRemoved.localizedDescription
                    }
                #endif
            }
            #if os(iOS)
                pagerSourceRevision &+= 1
            #endif
        }

        #if os(iOS)
            private func fetchIOSAlbumOptions(imageOptions: PHFetchOptions) -> [AlbumOption] {
                var seen = Set<String>()
                var options: [AlbumOption] = []

                let smartSubtypes: [PHAssetCollectionSubtype] = [
                    .smartAlbumScreenshots,
                    .smartAlbumFavorites,
                    .smartAlbumSelfPortraits,
                    .smartAlbumLivePhotos,
                    .smartAlbumPanoramas,
                ]
                for subtype in smartSubtypes {
                    let fetched = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil)
                    for index in 0..<fetched.count {
                        let collection = fetched.object(at: index)
                        guard seen.insert(collection.localIdentifier).inserted else { continue }
                        let count = PHAsset.fetchAssets(in: collection, options: imageOptions).count
                        guard count > 0 else { continue }
                        options.append(.init(
                            collection: collection,
                            title: collection.localizedTitle ?? "Album",
                            count: count,
                            isSmartAlbum: true
                        ))
                    }
                }

                let userAlbums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
                for index in 0..<userAlbums.count {
                    let collection = userAlbums.object(at: index)
                    guard seen.insert(collection.localIdentifier).inserted else { continue }
                    let count = PHAsset.fetchAssets(in: collection, options: imageOptions).count
                    guard count > 0 else { continue }
                    options.append(.init(
                        collection: collection,
                        title: collection.localizedTitle ?? "Album",
                        count: count,
                        isSmartAlbum: false
                    ))
                }
                return options
            }
        #endif

        private func imageFetchOptions() -> PHFetchOptions {
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
            return options
        }

        private func loadPhotos(in album: PHAssetCollection?) {
            self.album = album
            thumbnailCache.resetPreheat()
            let options = imageFetchOptions()
            if let album {
                assets = PHAsset.fetchAssets(in: album, options: options)
            } else {
                assets = PHAsset.fetchAssets(with: .image, options: options)
                #if os(iOS)
                    recentPhotoCount = assets?.count ?? 0
                #endif
            }
            #if os(iOS)
                pagerSourceRevision &+= 1
            #endif
        }
    }

    private struct PendingAddRequest: Equatable {
        let id = UUID()
        let photos: [PhotoLibraryPhoto]
    }

    @MainActor
    private struct LifecycleModifier: ViewModifier {
        let usesLiveLibrary: Bool
        let isSubmitting: Bool
        let isPreviewPresented: Bool
        let hasPhotoAccess: Bool
        @Binding var pendingAdd: PendingAddRequest?
        let scenePhase: ScenePhase
        let onInitialAppear: @MainActor () async -> Void
        let onBecomeActive: @MainActor () -> Void
        let onLibraryChanged: @MainActor () -> Void
        let onDisappear: @MainActor () -> Void
        let onRunAdd: @MainActor (PendingAddRequest) async -> Void

        func body(content: Content) -> some View {
            content
                .interactiveDismissDisabled(isSubmitting || isPreviewPresented)
                .task {
                    await onInitialAppear()
                }
                .onChange(of: scenePhase) {
                    if scenePhase == .active {
                        onBecomeActive()
                    }
                }
                .task(id: usesLiveLibrary && hasPhotoAccess) {
                    guard usesLiveLibrary, hasPhotoAccess else { return }
                    let library = PHPhotoLibrary.shared()
                    let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                    let observer = PhotoLibraryChanges(continuation: continuation)
                    library.register(observer)
                    defer { library.unregisterChangeObserver(observer) }
                    onLibraryChanged()
                    for await _ in changes {
                        onLibraryChanged()
                    }
                }
                .task(id: pendingAdd?.id) {
                    guard let pendingAdd else { return }
                    await onRunAdd(pendingAdd)
                }
                .onDisappear {
                    onDisappear()
                }
        }
    }

    final private class PhotoLibraryChanges: NSObject, PHPhotoLibraryChangeObserver {
        private let continuation: AsyncStream<Void>.Continuation

        init(continuation: AsyncStream<Void>.Continuation) {
            self.continuation = continuation
        }

        func photoLibraryDidChange(_: PHChange) {
            continuation.yield(())
        }
    }
#endif
