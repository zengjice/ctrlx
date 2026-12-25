#if os(iOS)
    import Photos
    import SwiftUI
    import UIKit

    /// Abstract O(1) page source for the iOS full-size photo pager so live PhotoKit
    /// fetch results, selected-only lists, and synthetic UIKit tests share one path.
    @MainActor
    package protocol PhotoLibraryPageSource: AnyObject {
        var count: Int { get }
        func photo(at index: Int) -> PhotoLibraryPhoto?
        func index(of photoID: String) -> Int?
        func initialImage(for photo: PhotoLibraryPhoto) -> UIImage?
        func loadStream(for photo: PhotoLibraryPhoto) -> AsyncThrowingStream<PhotoLibraryImageUpdate, any Error>
    }

    @MainActor
    final class PhotoLibraryAlbumPageSource: PhotoLibraryPageSource {
        private let assets: PHFetchResult<PHAsset>
        private let cache: PhotoLibraryThumbnailCache
        private let cachedPixelSizes: [Int]
        private let maxPreviewPixels: CGFloat

        init(
            assets: PHFetchResult<PHAsset>,
            cache: PhotoLibraryThumbnailCache,
            cachedPixelSizes: [Int],
            maxPreviewPixels: CGFloat = 4_096
        ) {
            self.assets = assets
            self.cache = cache
            self.cachedPixelSizes = cachedPixelSizes
            self.maxPreviewPixels = maxPreviewPixels
        }

        var count: Int {
            assets.count
        }

        func photo(at index: Int) -> PhotoLibraryPhoto? {
            guard index >= 0, index < assets.count else { return nil }
            return PhotoLibraryPhoto(asset: assets.object(at: index))
        }

        func index(of photoID: String) -> Int? {
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [photoID], options: nil).firstObject else {
                return nil
            }
            let index = assets.index(of: asset)
            return index == NSNotFound ? nil : index
        }

        func initialImage(for photo: PhotoLibraryPhoto) -> UIImage? {
            cache.anyCachedImage(for: photo, preferredPixels: cachedPixelSizes)
        }

        func loadStream(for photo: PhotoLibraryPhoto) -> AsyncThrowingStream<PhotoLibraryImageUpdate, any Error> {
            do {
                let asset = try photo.currentAsset()
                return progressivePreviewImageStream(asset: asset, maxPixels: maxPreviewPixels)
            } catch {
                return AsyncThrowingStream { $0.finish(throwing: error) }
            }
        }
    }

    @MainActor
    final class PhotoLibrarySelectedPageSource: PhotoLibraryPageSource {
        private let photos: [PhotoLibraryPhoto]
        private let cache: PhotoLibraryThumbnailCache
        private let cachedPixelSizes: [Int]
        private let maxPreviewPixels: CGFloat

        init(
            photos: [PhotoLibraryPhoto],
            cache: PhotoLibraryThumbnailCache,
            cachedPixelSizes: [Int],
            maxPreviewPixels: CGFloat = 4_096
        ) {
            self.photos = photos
            self.cache = cache
            self.cachedPixelSizes = cachedPixelSizes
            self.maxPreviewPixels = maxPreviewPixels
        }

        var count: Int {
            photos.count
        }

        func photo(at index: Int) -> PhotoLibraryPhoto? {
            guard index >= 0, index < photos.count else { return nil }
            return photos[index]
        }

        func index(of photoID: String) -> Int? {
            photos.firstIndex { $0.id == photoID }
        }

        func initialImage(for photo: PhotoLibraryPhoto) -> UIImage? {
            cache.anyCachedImage(for: photo, preferredPixels: cachedPixelSizes)
        }

        func loadStream(for photo: PhotoLibraryPhoto) -> AsyncThrowingStream<PhotoLibraryImageUpdate, any Error> {
            do {
                let asset = try photo.currentAsset()
                return progressivePreviewImageStream(asset: asset, maxPixels: maxPreviewPixels)
            } catch {
                return AsyncThrowingStream { $0.finish(throwing: error) }
            }
        }
    }

    @MainActor
    final package class PhotoLibraryZoomScrollView: UIScrollView {
        package override func accessibilityIncrement() {
            setZoomScale(min(maximumZoomScale, zoomScale + 1), animated: !UIAccessibility.isReduceMotionEnabled)
        }

        package override func accessibilityDecrement() {
            setZoomScale(max(minimumZoomScale, zoomScale - 1), animated: !UIAccessibility.isReduceMotionEnabled)
        }
    }

    private func symbolUIImage(_ symbol: Symbols) -> UIImage? {
        // swiftlint:disable:next custom_sf_symbols - Bridges the Symbols enum into UIKit.
        UIImage(systemName: symbol.rawValue)
    }

    /// Zoomable single-photo view controller inside `PhotoLibraryPagerController`.
    /// Preserves zoom/pan while upgrading from a fast/degraded preview frame to full resolution.
    @MainActor
    final package class PhotoLibraryZoomPageViewController: UIViewController, UIScrollViewDelegate {
        package private(set) var pageIndex: Int
        package private(set) var photo: PhotoLibraryPhoto
        private var sourceProvider: () -> (any PhotoLibraryPageSource)?
        private let onToggleChrome: () -> Void

        package let scrollView = PhotoLibraryZoomScrollView()
        package let imageView = UIImageView()
        private let loadingIndicator = UIActivityIndicatorView(style: .large)
        private let statusPill = UIView()
        private let statusStack = UIStackView()
        private let statusSpinner = UIActivityIndicatorView(style: .medium)
        private let statusLabel = UILabel()
        private let statusRetryButton = UIButton(type: .system)
        private let failureStack = UIStackView()
        private let failureRetryButton = UIButton(type: .system)

        private var loadTask: Task<Void, Never>?
        private var loadTaskGeneration: UInt64 = 0
        private var currentIdentity = ""
        private var aspectRatio: CGFloat = 0
        private var layoutAspectRatio: CGFloat = 0
        private var layoutSize = CGSize.zero
        private var hasFullQualityImage = false
        private var failedDueToMissingSource = false
        package private(set) var isShowingFailure = false
        package private(set) var isShowingDegradedRetry = false
        package var isLoadingActive: Bool {
            loadTask != nil
        }

        private lazy var doubleTapRecognizer: UITapGestureRecognizer = {
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
            tap.numberOfTapsRequired = 2
            return tap
        }()

        private lazy var singleTapRecognizer: UITapGestureRecognizer = {
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
            tap.numberOfTapsRequired = 1
            tap.require(toFail: doubleTapRecognizer)
            return tap
        }()

        package var isAtMinimumZoom: Bool {
            scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01
        }

        init(
            pageIndex: Int,
            photo: PhotoLibraryPhoto,
            sourceProvider: @escaping () -> (any PhotoLibraryPageSource)?,
            onToggleChrome: @escaping () -> Void
        ) {
            self.pageIndex = pageIndex
            self.photo = photo
            self.sourceProvider = sourceProvider
            self.onToggleChrome = onToggleChrome
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        package required init?(coder: NSCoder) {
            nil
        }

        isolated deinit {
            loadTask?.cancel()
        }

        package override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            configureScrollView()
            configureOverlays()
            startLoading()
        }

        package override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            if scrollView.bounds.size != layoutSize {
                layoutSize = scrollView.bounds.size
                resetZoom(animated: false)
            }
        }

        package override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            if !hasFullQualityImage, loadTask == nil, !isShowingFailure, !isShowingDegradedRetry {
                startLoading()
            }
        }

        package override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            cancelLoading()
            resetZoom(animated: false)
        }

        package func cancelLoading() {
            loadTaskGeneration &+= 1
            loadTask?.cancel()
            loadTask = nil
            loadingIndicator.stopAnimating()
            if !isShowingDegradedRetry {
                hideStatusPill()
            }
        }

        func update(
            pageIndex: Int,
            photo: PhotoLibraryPhoto,
            sourceProvider: @escaping () -> (any PhotoLibraryPageSource)?
        ) {
            self.pageIndex = pageIndex
            self.sourceProvider = sourceProvider
            let photoChanged = self.photo != photo
            self.photo = photo
            if isViewLoaded, photoChanged || (failedDueToMissingSource && sourceProvider() != nil) {
                startLoading()
            }
        }

        package func resetZoom(animated: Bool) {
            scrollView.setZoomScale(scrollView.minimumZoomScale, animated: animated)
            layoutAspectRatio = aspectRatio
            let bounds = scrollView.bounds
            let width = aspectRatio > 0 ? min(bounds.width, bounds.height * aspectRatio) : bounds.width
            let size = CGSize(width: width, height: aspectRatio > 0 ? width / aspectRatio : bounds.height)
            imageView.frame = CGRect(origin: .zero, size: size)
            scrollView.contentSize = size
            centerImage()
            scrollView.setContentOffset(
                CGPoint(x: -scrollView.contentInset.left, y: -scrollView.contentInset.top),
                animated: false
            )
        }

        func applyProgressiveImage(_ image: UIImage, isDegraded: Bool) {
            let ratio = image.size.height > 0 ? image.size.width / image.size.height : 0
            let tolerance = max(ratio, layoutAspectRatio) * 0.01
            let identityChanged = currentIdentity != photo.id
            let ratioChanged = layoutAspectRatio == 0 || abs(ratio - layoutAspectRatio) > tolerance
            currentIdentity = photo.id
            aspectRatio = ratio
            imageView.image = image
            if !isDegraded {
                hasFullQualityImage = true
                hideStatusPill()
            }
            loadingIndicator.stopAnimating()
            failureStack.isHidden = true
            isShowingFailure = false
            if identityChanged || ratioChanged {
                resetZoom(animated: false)
            }
        }

        package func triggerDoubleTap(at pointInImageView: CGPoint, animated: Bool = true) {
            if !isAtMinimumZoom {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: animated)
                return
            }
            let targetScale = min(3, scrollView.maximumZoomScale)
            let zoomSize = CGSize(
                width: scrollView.bounds.width / targetScale,
                height: scrollView.bounds.height / targetScale
            )
            let zoomRect = CGRect(
                x: pointInImageView.x - zoomSize.width / 2,
                y: pointInImageView.y - zoomSize.height / 2,
                width: zoomSize.width,
                height: zoomSize.height
            )
            scrollView.zoom(to: zoomRect, animated: animated)
        }

        package func triggerSingleTap() {
            onToggleChrome()
        }

        @objc
        package func retryLoading() {
            startLoading()
        }

        package func viewForZooming(in _: UIScrollView) -> UIView? {
            imageView
        }

        package func scrollViewDidZoom(_: UIScrollView) {
            centerImage()
        }

        @objc
        private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            triggerDoubleTap(at: gesture.location(in: imageView), animated: !UIAccessibility.isReduceMotionEnabled)
        }

        @objc
        private func handleSingleTap() {
            triggerSingleTap()
        }

        private func configureScrollView() {
            scrollView.delegate = self
            scrollView.minimumZoomScale = 1
            scrollView.maximumZoomScale = 6
            scrollView.bounces = true
            scrollView.bouncesZoom = true
            scrollView.decelerationRate = .fast
            scrollView.showsHorizontalScrollIndicator = false
            scrollView.showsVerticalScrollIndicator = false
            scrollView.contentInsetAdjustmentBehavior = .never
            scrollView.backgroundColor = .clear
            scrollView.translatesAutoresizingMaskIntoConstraints = false

            imageView.contentMode = .scaleAspectFit
            scrollView.addSubview(imageView)

            scrollView.addGestureRecognizer(doubleTapRecognizer)
            scrollView.addGestureRecognizer(singleTapRecognizer)

            scrollView.isAccessibilityElement = true
            scrollView.accessibilityLabel = "Photo preview"
            scrollView.accessibilityHint = "Pinch or double-tap to zoom. Swipe left or right to browse photos. Drag down to return."
            scrollView.accessibilityTraits = [.image, .adjustable]
            scrollView.accessibilityIdentifier = "photo-library-zoom-scrollview"

            view.addSubview(scrollView)
            NSLayoutConstraint.activate([
                scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                scrollView.topAnchor.constraint(equalTo: view.topAnchor),
                scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
        }

        private func configureOverlays() {
            loadingIndicator.color = .white
            loadingIndicator.hidesWhenStopped = true
            loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(loadingIndicator)

            let failureIcon = UIImageView(image: symbolUIImage(.photo))
            failureIcon.tintColor = .secondaryLabel
            failureIcon.preferredSymbolConfiguration = .init(pointSize: 36, weight: .regular)

            let failureTitle = UILabel()
            failureTitle.text = "Photo Unavailable"
            failureTitle.font = .preferredFont(forTextStyle: .headline)
            failureTitle.textColor = .white

            let failureBody = UILabel()
            failureBody.text = "The photo could not be loaded. Check your connection and try again."
            failureBody.font = .preferredFont(forTextStyle: .subheadline)
            failureBody.textColor = UIColor(white: 0.78, alpha: 1)
            failureBody.textAlignment = .center
            failureBody.numberOfLines = 0

            var retryConfig = UIButton.Configuration.borderedProminent()
            retryConfig.title = "Retry"
            retryConfig.image = symbolUIImage(.arrowClockwise)
            retryConfig.imagePadding = 6
            retryConfig.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 20, bottom: 12, trailing: 20)
            failureRetryButton.configuration = retryConfig
            failureRetryButton.accessibilityIdentifier = "photo-preview-retry"
            failureRetryButton.addTarget(self, action: #selector(retryLoading), for: .touchUpInside)

            failureStack.axis = .vertical
            failureStack.alignment = .center
            failureStack.spacing = 10
            failureStack.isHidden = true
            failureStack.translatesAutoresizingMaskIntoConstraints = false
            failureStack.addArrangedSubview(failureIcon)
            failureStack.addArrangedSubview(failureTitle)
            failureStack.addArrangedSubview(failureBody)
            failureStack.addArrangedSubview(failureRetryButton)
            view.addSubview(failureStack)

            statusPill.backgroundColor = UIColor.black.withAlphaComponent(0.72)
            statusPill.layer.cornerRadius = 20
            statusPill.layer.cornerCurve = .continuous
            statusPill.isHidden = true
            statusPill.translatesAutoresizingMaskIntoConstraints = false

            statusSpinner.color = .white
            statusSpinner.hidesWhenStopped = true

            statusLabel.font = .preferredFont(forTextStyle: .caption1)
            statusLabel.textColor = .white

            var pillRetryConfig = UIButton.Configuration.plain()
            pillRetryConfig.title = "Retry"
            pillRetryConfig.baseForegroundColor = .systemBlue
            pillRetryConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10)
            statusRetryButton.configuration = pillRetryConfig
            statusRetryButton.accessibilityIdentifier = "photo-preview-degraded-retry"
            statusRetryButton.addTarget(self, action: #selector(retryLoading), for: .touchUpInside)

            statusStack.axis = .horizontal
            statusStack.alignment = .center
            statusStack.spacing = 8
            statusStack.translatesAutoresizingMaskIntoConstraints = false
            statusStack.addArrangedSubview(statusSpinner)
            statusStack.addArrangedSubview(statusLabel)
            statusStack.addArrangedSubview(statusRetryButton)
            statusPill.addSubview(statusStack)
            view.addSubview(statusPill)

            NSLayoutConstraint.activate([
                loadingIndicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                loadingIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor),

                failureStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                failureStack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                failureStack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 32),
                failureStack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -32),
                failureRetryButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
                failureRetryButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 88),

                statusPill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                statusPill.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                statusStack.leadingAnchor.constraint(equalTo: statusPill.leadingAnchor, constant: 14),
                statusStack.trailingAnchor.constraint(equalTo: statusPill.trailingAnchor, constant: -14),
                statusStack.topAnchor.constraint(equalTo: statusPill.topAnchor, constant: 6),
                statusStack.bottomAnchor.constraint(equalTo: statusPill.bottomAnchor, constant: -6),
                statusRetryButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            ])
        }

        private func startLoading() {
            loadTaskGeneration &+= 1
            let generation = loadTaskGeneration
            loadTask?.cancel()
            loadTask = nil
            hasFullQualityImage = false
            failedDueToMissingSource = false
            isShowingFailure = false
            isShowingDegradedRetry = false
            failureStack.isHidden = true
            hideStatusPill()

            guard let source = sourceProvider() else {
                failedDueToMissingSource = true
                showFailure()
                return
            }

            if let cached = source.initialImage(for: photo) {
                applyProgressiveImage(cached, isDegraded: true)
            } else {
                imageView.image = nil
                currentIdentity = ""
                aspectRatio = 0
                layoutAspectRatio = 0
                loadingIndicator.startAnimating()
            }

            let targetPhoto = photo
            let stream = source.loadStream(for: targetPhoto)
            loadTask = Task { @MainActor [weak self] in
                defer {
                    if let self, self.loadTaskGeneration == generation {
                        self.loadTask = nil
                    }
                }
                do {
                    for try await update in stream {
                        try Task.checkCancellation()
                        guard let self, self.loadTaskGeneration == generation, self.photo == targetPhoto else { return }
                        switch update {
                        case let .image(image, isDegraded):
                            self.applyProgressiveImage(image, isDegraded: isDegraded)
                        case let .downloading(progress):
                            if !self.hasFullQualityImage, progress < 1 {
                                self.showDownloadingStatus()
                            }
                        }
                    }
                    guard !Task.isCancelled, let self, self.loadTaskGeneration == generation, self.photo == targetPhoto else { return }
                    if !self.hasFullQualityImage {
                        self.showFailure()
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard let self, self.loadTaskGeneration == generation, self.photo == targetPhoto else { return }
                    self.showFailure()
                }
            }
        }

        private func showDownloadingStatus() {
            guard imageView.image != nil else { return }
            isShowingDegradedRetry = false
            statusSpinner.startAnimating()
            statusLabel.text = "Downloading…"
            statusRetryButton.isHidden = true
            statusPill.isHidden = false
        }

        private func showFailure() {
            loadingIndicator.stopAnimating()
            if imageView.image != nil {
                isShowingFailure = false
                isShowingDegradedRetry = true
                statusSpinner.stopAnimating()
                statusLabel.text = "Full resolution unavailable"
                statusRetryButton.isHidden = false
                statusPill.isHidden = false
            } else {
                isShowingFailure = true
                isShowingDegradedRetry = false
                hideStatusPill()
                failureStack.isHidden = false
            }
        }

        private func hideStatusPill() {
            statusSpinner.stopAnimating()
            statusPill.isHidden = true
            isShowingDegradedRetry = false
        }

        private func centerImage() {
            let bounds = scrollView.bounds
            scrollView.contentInset = UIEdgeInsets(
                top: max(0, (bounds.height - imageView.frame.height) / 2),
                left: max(0, (bounds.width - imageView.frame.width) / 2),
                bottom: 0,
                right: 0
            )
            scrollView.accessibilityValue = "\(Int(scrollView.zoomScale * 100))%"
        }
    }

    /// UIKit paging container with inter-page spacing and interactive 1:1 vertical
    /// drag-to-dismiss when the active photo is at 1x zoom.
    @MainActor
    final package class PhotoLibraryPagerController: UIViewController,
        UIPageViewControllerDataSource,
        UIPageViewControllerDelegate,
        UIGestureRecognizerDelegate {
        package let pageViewController = UIPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: 16]
        )

        private var source: any PhotoLibraryPageSource
        private var sourceRevision: Int
        private var currentPhoto: PhotoLibraryPhoto
        private var currentIndex: Int
        private var isDismissDisabled = false
        private let onPageChange: (PhotoLibraryPhoto, Int) -> Void
        private let onToggleChrome: () -> Void
        private let onDragDismissProgress: (CGFloat) -> Void
        private let onRequestDismiss: () -> Void

        private(set) lazy var dismissPanGesture: UIPanGestureRecognizer = {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
            pan.delegate = self
            return pan
        }()

        package var activePageController: PhotoLibraryZoomPageViewController? {
            pageViewController.viewControllers?.first as? PhotoLibraryZoomPageViewController
        }

        package init(
            source: any PhotoLibraryPageSource,
            sourceRevision: Int = 0,
            initialPhoto: PhotoLibraryPhoto,
            onPageChange: @escaping (PhotoLibraryPhoto, Int) -> Void,
            onToggleChrome: @escaping () -> Void,
            onDragDismissProgress: @escaping (CGFloat) -> Void,
            onRequestDismiss: @escaping () -> Void
        ) {
            self.source = source
            self.sourceRevision = sourceRevision
            self.currentPhoto = initialPhoto
            self.currentIndex = source.index(of: initialPhoto.id) ?? 0
            self.onPageChange = onPageChange
            self.onToggleChrome = onToggleChrome
            self.onDragDismissProgress = onDragDismissProgress
            self.onRequestDismiss = onRequestDismiss
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        package required init?(coder: NSCoder) {
            nil
        }

        isolated deinit {
            activePageController?.cancelLoading()
        }

        package override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            activePageController?.cancelLoading()
        }

        package override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear

            pageViewController.dataSource = self
            pageViewController.delegate = self
            addChild(pageViewController)
            pageViewController.view.translatesAutoresizingMaskIntoConstraints = false
            pageViewController.view.backgroundColor = .clear
            view.addSubview(pageViewController.view)
            NSLayoutConstraint.activate([
                pageViewController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                pageViewController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                pageViewController.view.topAnchor.constraint(equalTo: view.topAnchor),
                pageViewController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
            pageViewController.didMove(toParent: self)

            view.addGestureRecognizer(dismissPanGesture)

            if let initial = makePageController(at: currentIndex, fallbackPhoto: currentPhoto) {
                pageViewController.setViewControllers([initial], direction: .forward, animated: false)
            }
        }

        package func update(
            source: any PhotoLibraryPageSource,
            sourceRevision: Int,
            currentPhoto: PhotoLibraryPhoto,
            isDismissDisabled: Bool
        ) {
            let sourceChanged = self.sourceRevision != sourceRevision
            self.source = source
            self.sourceRevision = sourceRevision
            self.isDismissDisabled = isDismissDisabled

            let resolvedIndex = source.index(of: currentPhoto.id) ?? min(currentIndex, max(0, source.count - 1))
            let sameID = activePageController?.photo.id == currentPhoto.id

            if sameID, let active = activePageController {
                let indexChanged = active.pageIndex != resolvedIndex
                currentIndex = resolvedIndex
                self.currentPhoto = currentPhoto
                active.update(pageIndex: resolvedIndex, photo: currentPhoto) { [weak self] in
                    self?.source
                }
                if sourceChanged || indexChanged {
                    // Re-anchor UIPageViewController's cached neighbors only when the page source changes.
                    pageViewController.dataSource = nil
                    pageViewController.dataSource = self
                }
                return
            }

            let direction: UIPageViewController.NavigationDirection =
                resolvedIndex >= currentIndex ? .forward : .reverse
            let animated = !UIAccessibility.isReduceMotionEnabled && isViewLoaded && activePageController != nil
            self.currentPhoto = currentPhoto
            currentIndex = resolvedIndex

            if let page = makePageController(at: resolvedIndex, fallbackPhoto: currentPhoto) {
                pageViewController.setViewControllers([page], direction: direction, animated: animated)
            }
        }

        package func pageViewController(
            _: UIPageViewController,
            viewControllerBefore viewController: UIViewController
        ) -> UIViewController? {
            guard let page = viewController as? PhotoLibraryZoomPageViewController else { return nil }
            return makePageController(at: page.pageIndex - 1)
        }

        package func pageViewController(
            _: UIPageViewController,
            viewControllerAfter viewController: UIViewController
        ) -> UIViewController? {
            guard let page = viewController as? PhotoLibraryZoomPageViewController else { return nil }
            return makePageController(at: page.pageIndex + 1)
        }

        package func pageViewController(
            _: UIPageViewController,
            didFinishAnimating _: Bool,
            previousViewControllers: [UIViewController],
            transitionCompleted completed: Bool
        ) {
            guard completed, let current = activePageController else { return }
            for previous in previousViewControllers {
                (previous as? PhotoLibraryZoomPageViewController)?.resetZoom(animated: false)
            }
            currentPhoto = current.photo
            currentIndex = current.pageIndex
            onPageChange(current.photo, current.pageIndex)
        }

        package func shouldBeginDismissPan(velocity: CGPoint) -> Bool {
            guard !isDismissDisabled else { return false }
            guard activePageController?.isAtMinimumZoom ?? true else { return false }
            return velocity.y > 0 && abs(velocity.y) > abs(velocity.x) * 1.2
        }

        package func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === dismissPanGesture else { return true }
            let velocity = dismissPanGesture.velocity(in: view)
            return shouldBeginDismissPan(velocity: velocity)
        }

        package func applyDismissDrag(translation: CGPoint, velocity: CGPoint, state: UIGestureRecognizer.State) {
            switch state {
            case .began,
                 .changed:
                let dy = max(0, translation.y)
                let progress = min(1, dy / 280)
                onDragDismissProgress(progress)
                if UIAccessibility.isReduceMotionEnabled {
                    pageViewController.view.transform = .identity
                } else {
                    let scale = 1 - progress * 0.14
                    pageViewController.view.transform = CGAffineTransform(translationX: translation.x * 0.25, y: dy)
                        .scaledBy(x: scale, y: scale)
                }
            case .ended:
                let dy = max(0, translation.y)
                let projected = dy + max(0, velocity.y) * 0.15
                if dy > 110 || projected > 220 {
                    onDragDismissProgress(1)
                    onRequestDismiss()
                } else {
                    restoreFromDismissDrag()
                }
            case .cancelled,
                 .failed:
                restoreFromDismissDrag()
            default:
                break
            }
        }

        @objc
        private func handleDismissPan(_ gesture: UIPanGestureRecognizer) {
            applyDismissDrag(
                translation: gesture.translation(in: view),
                velocity: gesture.velocity(in: view),
                state: gesture.state
            )
        }

        private func restoreFromDismissDrag() {
            onDragDismissProgress(0)
            if UIAccessibility.isReduceMotionEnabled {
                pageViewController.view.transform = .identity
            } else {
                UIView.animate(
                    withDuration: 0.28,
                    delay: 0,
                    usingSpringWithDamping: 1,
                    initialSpringVelocity: 0,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    self.pageViewController.view.transform = .identity
                }
            }
        }

        private func makePageController(
            at index: Int,
            fallbackPhoto: PhotoLibraryPhoto? = nil
        ) -> PhotoLibraryZoomPageViewController? {
            let resolvedPhoto = source.photo(at: index) ?? fallbackPhoto
            guard let resolvedPhoto else { return nil }
            let clampedIndex = max(0, min(index, max(0, source.count - 1)))
            return PhotoLibraryZoomPageViewController(
                pageIndex: clampedIndex,
                photo: resolvedPhoto,
                sourceProvider: { [weak self] in self?.source },
                onToggleChrome: onToggleChrome
            )
        }
    }

    @MainActor
    struct PhotoLibraryPagerView: UIViewControllerRepresentable {
        let source: any PhotoLibraryPageSource
        let sourceRevision: Int
        let currentPhoto: PhotoLibraryPhoto
        let isDismissDisabled: Bool
        let onPageChange: (PhotoLibraryPhoto, Int) -> Void
        let onToggleChrome: () -> Void
        let onDragDismissProgress: (CGFloat) -> Void
        let onRequestDismiss: () -> Void

        func makeUIViewController(context _: Context) -> PhotoLibraryPagerController {
            PhotoLibraryPagerController(
                source: source,
                sourceRevision: sourceRevision,
                initialPhoto: currentPhoto,
                onPageChange: onPageChange,
                onToggleChrome: onToggleChrome,
                onDragDismissProgress: onDragDismissProgress,
                onRequestDismiss: onRequestDismiss
            )
        }

        func updateUIViewController(_ controller: PhotoLibraryPagerController, context _: Context) {
            controller.update(
                source: source,
                sourceRevision: sourceRevision,
                currentPhoto: currentPhoto,
                isDismissDisabled: isDismissDisabled
            )
        }
    }
#endif
