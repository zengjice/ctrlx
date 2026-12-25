#if os(iOS) || os(macOS)
    import os
    import Photos
    import SwiftUI

    #if os(macOS)
        import AppKit

        package typealias PhotoPreviewImage = NSImage
    #else
        import UIKit

        package typealias PhotoPreviewImage = UIImage
    #endif

    package enum PhotoLibraryImageUpdate: Sendable {
        case image(PhotoPreviewImage, isDegraded: Bool)
        case downloading(Double)
    }

    /// Thread-safe handle that cancels an active PhotoKit image request when its
    /// consumer terminates or moves to a different photo.
    final class PhotoLibraryRequestHandle: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<PHImageRequestID?>(initialState: nil)
        private let manager: PHImageManager

        init(manager: PHImageManager = .default()) {
            self.manager = manager
        }

        func set(_ requestID: PHImageRequestID) {
            let cancelImmediately = lock.withLock { state -> Bool in
                if state == PHInvalidImageRequestID {
                    return true
                }
                state = requestID
                return false
            }
            if cancelImmediately {
                manager.cancelImageRequest(requestID)
            }
        }

        func cancel() {
            let pending = lock.withLock { state -> PHImageRequestID? in
                let existing = state
                state = PHInvalidImageRequestID
                return existing
            }
            if let pending, pending != PHInvalidImageRequestID {
                manager.cancelImageRequest(pending)
            }
        }
    }

    package struct PhotoLibraryPreheatWindow: Equatable, Sendable {
        package let collectionToken: Int
        package let pixelSize: Int
        package let range: Range<Int>
        package let count: Int

        package init(collectionToken: Int, pixelSize: Int, range: Range<Int>, count: Int) {
            self.collectionToken = collectionToken
            self.pixelSize = pixelSize
            self.range = range
            self.count = count
        }
    }

    package struct PhotoLibraryPreheatDiff: Equatable, Sendable {
        package let resetAll: Bool
        package let startIndices: [Int]
        package let stopIndices: [Int]
        package let nextWindow: PhotoLibraryPreheatWindow?
    }

    /// Computes safe incremental preheating index ranges and resets whenever
    /// the backing fetch result, item count, or target pixel size changes.
    package enum PhotoLibraryPreheatPlanner {
        package static func plan(
            previous: PhotoLibraryPreheatWindow?,
            collectionToken: Int,
            count: Int,
            around index: Int,
            pixelSize: Int
        ) -> PhotoLibraryPreheatDiff {
            guard count > 0, pixelSize > 0 else {
                return PhotoLibraryPreheatDiff(
                    resetAll: previous != nil,
                    startIndices: [],
                    stopIndices: [],
                    nextWindow: nil
                )
            }

            let clamped = min(max(0, index), count - 1)
            let lower = max(0, clamped - 16)
            let upper = min(count, clamped + 32)
            let nextRange = lower..<upper
            let nextWindow = PhotoLibraryPreheatWindow(
                collectionToken: collectionToken,
                pixelSize: pixelSize,
                range: nextRange,
                count: count
            )

            guard
                let previous,
                previous.collectionToken == collectionToken,
                previous.pixelSize == pixelSize,
                previous.count == count
            else {
                return PhotoLibraryPreheatDiff(
                    resetAll: true,
                    startIndices: Array(nextRange),
                    stopIndices: [],
                    nextWindow: nextWindow
                )
            }

            guard nextRange != previous.range else {
                return PhotoLibraryPreheatDiff(
                    resetAll: false,
                    startIndices: [],
                    stopIndices: [],
                    nextWindow: previous
                )
            }

            let added = nextRange.filter { !previous.range.contains($0) }
            let removed = previous.range.filter { !nextRange.contains($0) && $0 < count }
            return PhotoLibraryPreheatDiff(
                resetAll: false,
                startIndices: added,
                stopIndices: removed,
                nextWindow: nextWindow
            )
        }
    }

    /// Caches thumbnail images and manages PhotoKit preheating for the active album.
    @MainActor
    final class PhotoLibraryThumbnailCache {
        private let manager = PHCachingImageManager()
        private let memoryCache = NSCache<NSString, PhotoPreviewImage>()
        private var cachedAssets: PHFetchResult<PHAsset>?
        private var cachedWindow: PhotoLibraryPreheatWindow?

        init() {
            memoryCache.countLimit = 240
        }

        func cachedImage(for photo: PhotoLibraryPhoto, targetPixels: Int) -> PhotoPreviewImage? {
            memoryCache.object(forKey: cacheKey(for: photo, targetPixels: targetPixels))
        }

        func anyCachedImage(for photo: PhotoLibraryPhoto, preferredPixels: [Int]) -> PhotoPreviewImage? {
            for pixels in preferredPixels {
                if let image = cachedImage(for: photo, targetPixels: pixels) {
                    return image
                }
            }
            return nil
        }

        func loadThumbnail(
            for asset: PHAsset,
            photo: PhotoLibraryPhoto,
            targetPixels: Int,
            onUpdate: @escaping @MainActor (PhotoPreviewImage) -> Void
        ) async {
            if let cached = cachedImage(for: photo, targetPixels: targetPixels) {
                onUpdate(cached)
                return
            }

            let options = thumbnailOptions()
            let size = CGSize(width: targetPixels, height: targetPixels)
            let stream = progressiveImageStream(
                manager: manager,
                asset: asset,
                targetSize: size,
                contentMode: .aspectFill,
                options: options
            )
            do {
                for try await update in stream {
                    try Task.checkCancellation()
                    if case let .image(image, isDegraded) = update {
                        if !isDegraded {
                            memoryCache.setObject(image, forKey: cacheKey(for: photo, targetPixels: targetPixels))
                        }
                        onUpdate(image)
                    }
                }
            } catch {
                // Thumbnails fall back to their placeholder icon on transient failure.
            }
        }

        func preheat(
            assets: PHFetchResult<PHAsset>,
            around index: Int,
            targetPixels: Int
        ) {
            let count = assets.count
            let token = ObjectIdentifier(assets).hashValue
            let previousWindow = (cachedAssets === assets) ? cachedWindow : nil
            let diff = PhotoLibraryPreheatPlanner.plan(
                previous: previousWindow,
                collectionToken: token,
                count: count,
                around: index,
                pixelSize: targetPixels
            )

            if diff.resetAll {
                manager.stopCachingImagesForAllAssets()
            }

            let targetSize = CGSize(width: targetPixels, height: targetPixels)
            let options = thumbnailOptions()

            if !diff.startIndices.isEmpty {
                let added = diff.startIndices.compactMap { i -> PHAsset? in
                    guard i >= 0, i < count else { return nil }
                    return assets.object(at: i)
                }
                if !added.isEmpty {
                    manager.startCachingImages(for: added, targetSize: targetSize, contentMode: .aspectFill, options: options)
                }
            }

            if !diff.stopIndices.isEmpty, let stopSource = cachedAssets {
                let stopCount = stopSource.count
                let removed = diff.stopIndices.compactMap { i -> PHAsset? in
                    guard i >= 0, i < stopCount else { return nil }
                    return stopSource.object(at: i)
                }
                if !removed.isEmpty {
                    manager.stopCachingImages(for: removed, targetSize: targetSize, contentMode: .aspectFill, options: options)
                }
            }

            cachedAssets = diff.nextWindow == nil ? nil : assets
            cachedWindow = diff.nextWindow
        }

        func resetPreheat() {
            manager.stopCachingImagesForAllAssets()
            cachedAssets = nil
            cachedWindow = nil
        }

        private func thumbnailOptions() -> PHImageRequestOptions {
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .opportunistic
            options.resizeMode = .fast
            return options
        }

        private func cacheKey(for photo: PhotoLibraryPhoto, targetPixels: Int) -> NSString {
            "\(photo.cacheKeyToken)|\(targetPixels)" as NSString
        }
    }

    @MainActor
    struct PhotoLibraryThumbnail: View {
        let asset: PHAsset?
        let photo: PhotoLibraryPhoto
        let targetPixels: Int
        let cache: PhotoLibraryThumbnailCache
        @State private var image: PhotoPreviewImage?

        var body: some View {
            Group {
                if let image {
                    Image(photo: image).resizable().scaledToFill()
                } else {
                    Symbols.photo.image.foregroundStyle(.secondary)
                }
            }
            .accessibilityHidden(true)
            .task(id: "\(photo.cacheKeyToken)|\(targetPixels)") {
                if let cached = cache.cachedImage(for: photo, targetPixels: targetPixels) {
                    image = cached
                    return
                }
                guard let resolvedAsset = asset ?? (try? photo.currentAsset()) else { return }
                await cache.loadThumbnail(for: resolvedAsset, photo: photo, targetPixels: targetPixels) { updated in
                    image = updated
                }
            }
        }
    }

    @MainActor
    struct PhotoLibraryPreview: View {
        let photo: PhotoLibraryPhoto
        var initialImage: PhotoPreviewImage?
        @State private var image: PhotoPreviewImage?
        @State private var isFullQuality = false
        @State private var isDownloading = false
        @State private var failed = false
        @State private var reloadToken = 0

        var body: some View {
            Group {
                if let image {
                    ZoomablePhotoPreview(image: image, identity: photo.id)
                        .overlay(alignment: .bottom) {
                            if isDownloading {
                                ProgressView("Downloading…")
                                    .font(.caption)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(.regularMaterial, in: .capsule)
                                    .padding(.bottom, 12)
                            } else if failed, !isFullQuality {
                                HStack(spacing: 10) {
                                    Text("Full-resolution photo unavailable")
                                        .font(.caption)
                                    Button("Retry") {
                                        reloadToken += 1
                                    }
                                    .font(.caption.weight(.semibold))
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(.regularMaterial, in: .capsule)
                                .padding(.bottom, 12)
                            }
                        }
                } else if failed {
                    ContentUnavailableView {
                        Label("Photo Unavailable", symbol: .photo)
                    } description: {
                        Text("The photo could not be loaded. Check your connection and try again.")
                    } actions: {
                        Button("Retry") {
                            reloadToken += 1
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    ProgressView("Loading Photo…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: "\(photo.cacheKeyToken)|\(reloadToken)") {
                failed = false
                isDownloading = false
                isFullQuality = false
                if image == nil, let initialImage {
                    image = initialImage
                }
                do {
                    let asset = try photo.currentAsset()
                    let stream = progressivePreviewImageStream(asset: asset, maxPixels: 4_096)
                    for try await update in stream {
                        try Task.checkCancellation()
                        switch update {
                        case let .image(updated, isDegraded):
                            image = updated
                            if !isDegraded {
                                isFullQuality = true
                                isDownloading = false
                            }
                        case let .downloading(progress):
                            isDownloading = progress < 1
                        }
                    }
                    isDownloading = false
                    if !isFullQuality {
                        failed = true
                    }
                } catch is CancellationError {
                    return
                } catch {
                    isDownloading = false
                    failed = true
                }
            }
        }
    }

    @MainActor
    struct ZoomablePhotoPreview: View {
        let image: PhotoPreviewImage
        var identity = "file"
        #if os(macOS)
            @State private var zoom: CGFloat = 1
            @GestureState private var magnification: CGFloat = 1
        #endif

        var body: some View {
            #if os(iOS)
                LocalImagePreview(photo: image, identity: identity)
            #else
                VStack(spacing: 8) {
                    GeometryReader { geometry in
                        ScrollView([.horizontal, .vertical]) {
                            let size = fittedSize(in: geometry.size)
                            let scale = clampedZoom(zoom * magnification)
                            Image(photo: image).resizable().interpolation(.high)
                                .frame(width: size.width * scale, height: size.height * scale)
                                .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                                .accessibilityLabel("Image preview")
                                .onTapGesture(count: 2) { zoom = zoom == 1 ? 2 : 1 }
                        }
                        .simultaneousGesture(MagnifyGesture()
                            .updating($magnification) { value, state, _ in state = value.magnification }
                            .onEnded { zoom = clampedZoom(zoom * $0.magnification) })
                    }
                    HStack {
                        Button { zoom = clampedZoom(zoom / 1.5) } label: { Label("Zoom Out", symbol: .minus) }
                            .disabled(zoom <= 1)
                        Button("Fit") { zoom = 1 }
                        Button { zoom = clampedZoom(zoom * 1.5) } label: { Label("Zoom In", symbol: .plus) }
                            .disabled(zoom >= 6)
                    }
                    .padding(.bottom, 8)
                }
            #endif
        }

        #if os(macOS)
            private func fittedSize(in viewport: CGSize) -> CGSize {
                let size = image.size
                let fit = min(viewport.width / max(1, size.width), viewport.height / max(1, size.height))
                return .init(width: size.width * fit, height: size.height * fit)
            }

            private func clampedZoom(_ scale: CGFloat) -> CGFloat {
                min(6, max(1, scale))
            }
        #endif
    }

    private extension Image {
        init(photo: PhotoPreviewImage) {
            #if os(macOS)
                self.init(nsImage: photo)
            #else
                self.init(uiImage: photo)
            #endif
        }
    }

    func progressivePreviewImageStream(
        asset: PHAsset,
        maxPixels: CGFloat = 4_096
    ) -> AsyncThrowingStream<PhotoLibraryImageUpdate, any Error> {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .opportunistic
        options.resizeMode = .exact
        return progressiveImageStream(
            manager: .default(),
            asset: asset,
            targetSize: CGSize(width: maxPixels, height: maxPixels),
            contentMode: .aspectFit,
            options: options
        )
    }

    func progressiveImageStream(
        manager: PHImageManager,
        asset: PHAsset,
        targetSize: CGSize,
        contentMode: PHImageContentMode,
        options: PHImageRequestOptions
    ) -> AsyncThrowingStream<PhotoLibraryImageUpdate, any Error> {
        AsyncThrowingStream { continuation in
            let handle = PhotoLibraryRequestHandle(manager: manager)
            let finished = OSAllocatedUnfairLock(initialState: false)
            options.progressHandler = { progress, _, _, _ in
                let isDone = finished.withLock { $0 }
                if !isDone {
                    continuation.yield(.downloading(progress))
                }
            }
            continuation.onTermination = { _ in
                finished.withLock { $0 = true }
                handle.cancel()
            }
            let requestID = manager.requestImage(
                for: asset,
                targetSize: targetSize,
                contentMode: contentMode,
                options: options
            ) { image, info in
                let cancelled = (info?[PHImageCancelledKey] as? Bool) == true
                if cancelled {
                    let shouldFinish = finished.withLock { state -> Bool in
                        guard !state else { return false }
                        state = true
                        return true
                    }
                    if shouldFinish {
                        continuation.finish()
                    }
                    return
                }
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
                if let image {
                    let isDone = finished.withLock { $0 }
                    if !isDone {
                        continuation.yield(.image(image, isDegraded: isDegraded))
                    }
                }
                guard !isDegraded else { return }
                let shouldFinish = finished.withLock { state -> Bool in
                    guard !state else { return false }
                    state = true
                    return true
                }
                guard shouldFinish else { return }
                if image != nil {
                    continuation.finish()
                } else {
                    let error = info?[PHImageErrorKey] as? Error ?? PhotoLibraryReadError.unavailable
                    continuation.finish(throwing: error)
                }
            }
            handle.set(requestID)
        }
    }
#endif
