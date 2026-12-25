#if os(iOS)
    import CtrlxNetworking
    import Foundation
    import os
    import SwiftUI
    import Testing
    import UIKit
    @testable import CtrlxCommon

    @Suite("iOS PhotoLibraryPager UIKit interactions", .serialized) @MainActor
    struct PhotoLibraryPagerUIKitTests {
        private enum FixtureError: Error {
            case failed
        }

        @MainActor
        final private class SyntheticPageSource: PhotoLibraryPageSource {
            var photos: [PhotoLibraryPhoto]
            var thumbnails: [String: UIImage] = [:]
            var streamProvider: (PhotoLibraryPhoto) -> AsyncThrowingStream<PhotoLibraryImageUpdate, any Error>
            var loadCountByKey: [String: Int] = [:]

            init(
                photos: [PhotoLibraryPhoto],
                streamProvider: @escaping (PhotoLibraryPhoto) -> AsyncThrowingStream<PhotoLibraryImageUpdate, any Error>
            ) {
                self.photos = photos
                self.streamProvider = streamProvider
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
                thumbnails[photo.id]
            }

            func loadStream(for photo: PhotoLibraryPhoto) -> AsyncThrowingStream<PhotoLibraryImageUpdate, any Error> {
                loadCountByKey[photo.cacheKeyToken, default: 0] += 1
                return streamProvider(photo)
            }
        }

        private enum SubmissionFixtureError: LocalizedError {
            case temporaryFailure

            var errorDescription: String? {
                "Temporary upload failure"
            }
        }

        @MainActor
        final fileprivate class ReleaseToken { }

        @MainActor
        @Observable
        final fileprivate class ReleaseHarnessState {
            var isPresented = false
            var isAuthorizingAccess = false
            var activeToken: ReleaseToken?
        }

        @MainActor
        private struct ReleaseSheetHost: View {
            @Bindable var state: ReleaseHarnessState
            let backing: PhotoLibraryPickerTestBacking

            var body: some View {
                Color.clear
                    .sheet(isPresented: $state.isPresented) {
                        let token = state.activeToken
                        PhotoLibraryPicker(
                            limit: 5,
                            isAuthorizingAccess: $state.isAuthorizingAccess,
                            testBacking: backing
                        ) { _ in
                            _ = token
                        }
                    }
            }
        }

        @MainActor
        @Observable
        final fileprivate class SheetHarnessState {
            var isPresented = false
            var shouldFailAdd = true
            var submittedBatches: [[String]] = []
            var dismissCount = 0
        }

        @MainActor
        private struct SheetHost: View {
            @Bindable var state: SheetHarnessState
            let backing: PhotoLibraryPickerTestBacking

            var body: some View {
                Color.clear
                    .sheet(isPresented: $state.isPresented, onDismiss: { state.dismissCount += 1 }) {
                        PhotoLibraryPicker(limit: 5, testBacking: backing) { photos in
                            state.submittedBatches.append(photos.map(\.id))
                            if state.shouldFailAdd {
                                throw SubmissionFixtureError.temporaryFailure
                            }
                        }
                    }
            }
        }

        @MainActor
        @Observable
        final fileprivate class AgentChatIOSBox {
            var text = ""
            var scenePhase: ScenePhase = .active
            var enabled = true
            var uploading = false
            var imagePaste: AgentChatImagePaste?
            var openPhotoTrigger: UUID?
            var reports: [String] = []
            var stagedFiles: [[DroppedFile]] = []
            var receivedAttachments: [[ChatDraftAttachment]] = []
        }

        @MainActor
        private struct AgentChatIOSHarness: View {
            @Bindable var box: AgentChatIOSBox
            let instance: AgentWorkflowInstance
            let backing: PhotoLibraryPickerTestBacking
            let imageData: Data

            var body: some View {
                AgentChatInputTools(
                    text: $box.text,
                    title: "Codex",
                    pluginID: "codex",
                    instance: instance,
                    draftID: "draft-ios",
                    isVisible: true,
                    enabled: box.enabled,
                    openTerminal: { },
                    report: { box.reports.append($0) },
                    stageFiles: { files, _ in
                        box.stagedFiles.append(files)
                        return files.map { "/tmp/\($0.name)" }
                    },
                    imagePaste: $box.imagePaste,
                    uploading: $box.uploading,
                    receiveAttachments: { _, attachments in
                        box.receivedAttachments.append(attachments)
                    },
                    editor: { Color.clear.frame(height: 36) },
                    model: { EmptyView() },
                    refresh: { EmptyView() },
                    navigation: { EmptyView() }
                )
                .testPhotoLibrary(backing: backing, triggerID: box.openPhotoTrigger) { _ in imageData }
                .environment(\.scenePhase, box.scenePhase)
            }
        }

        private func hasMountedZoomPager(in view: UIView) -> Bool {
            if let scrollView = view as? UIScrollView, scrollView.maximumZoomScale == 6 {
                return true
            }
            return view.subviews.contains { hasMountedZoomPager(in: $0) }
        }

        private func makeImage(width: CGFloat, height: CGFloat, color: UIColor = .systemBlue) -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
                color.setFill()
                context.fill(CGRect(origin: .zero, size: CGSize(width: width, height: height)))
            }
        }

        private func mount(_ controller: UIViewController) -> UIWindow {
            let app = UIApplication.perform(#selector(getter: UIApplication.shared))?.takeUnretainedValue() as? UIApplication
            let window = if let scene = app?.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
                UIWindow(windowScene: scene)
            } else {
                UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            }
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            controller.view.layoutIfNeeded()
            return window
        }

        private func waitUntil(
            _ label: String = "condition",
            timeout: Duration = .seconds(3),
            diagnostics: (@MainActor () -> String)? = nil,
            condition: @MainActor () -> Bool
        ) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !condition() {
                if ContinuousClock.now >= deadline {
                    let detail = diagnostics?() ?? ""
                    Issue.record("Timed out waiting for \(label).\(detail.isEmpty ? "" : " \(detail)")")
                    throw FixtureError.failed
                }
                try await Task.sleep(for: .milliseconds(15))
            }
        }

        @Test
        func progressiveLoadShowsInitialThumbnailAndUpgradesWithoutResettingZoom() async throws {
            let photo = PhotoLibraryPhoto(id: "photo-1")
            let thumb = makeImage(width: 200, height: 100, color: .systemGray)
            let full = makeImage(width: 1_600, height: 800, color: .systemBlue)
            var streamContinuation: AsyncThrowingStream<PhotoLibraryImageUpdate, any Error>.Continuation?

            let source = SyntheticPageSource(photos: [photo]) { _ in
                AsyncThrowingStream { continuation in
                    streamContinuation = continuation
                }
            }
            source.thumbnails[photo.id] = thumb

            let pager = PhotoLibraryPagerController(
                source: source,
                initialPhoto: photo,
                onPageChange: { _, _ in },
                onToggleChrome: { },
                onDragDismissProgress: { _ in },
                onRequestDismiss: { }
            )
            let window = mount(pager)
            defer { window.isHidden = true }

            let page = try #require(pager.activePageController)
            page.view.layoutIfNeeded()
            #expect(page.imageView.image != nil)
            #expect(page.imageView.image?.size == CGSize(width: 200, height: 100))

            try await waitUntil { streamContinuation != nil }

            // User zooms in on the fast thumbnail before full-resolution finishes loading.
            page.scrollView.setZoomScale(3, animated: false)
            page.scrollView.contentOffset = CGPoint(x: 120, y: 20)
            let savedOffset = page.scrollView.contentOffset

            try #require(streamContinuation).yield(.image(full, isDegraded: false))
            streamContinuation?.finish()

            try await waitUntil {
                page.imageView.image?.size == CGSize(width: 1_600, height: 800)
            }
            #expect(abs(page.scrollView.zoomScale - 3) < 0.01)
            #expect(page.scrollView.contentOffset == savedOffset)
        }

        @Test
        func doubleTapZoomsAndReturnsToMinimumAndSingleTapTogglesChrome() throws {
            let photo = PhotoLibraryPhoto(id: "photo-zoom")
            let image = makeImage(width: 800, height: 600)
            let source = SyntheticPageSource(photos: [photo]) { _ in
                AsyncThrowingStream { continuation in
                    continuation.yield(.image(image, isDegraded: false))
                    continuation.finish()
                }
            }
            source.thumbnails[photo.id] = image

            var chromeToggles = 0
            let pager = PhotoLibraryPagerController(
                source: source,
                initialPhoto: photo,
                onPageChange: { _, _ in },
                onToggleChrome: { chromeToggles += 1 },
                onDragDismissProgress: { _ in },
                onRequestDismiss: { }
            )
            let window = mount(pager)
            defer { window.isHidden = true }

            let page = try #require(pager.activePageController)
            page.view.layoutIfNeeded()
            #expect(page.isAtMinimumZoom)
            #expect(page.scrollView.maximumZoomScale == 6)

            page.triggerDoubleTap(at: CGPoint(x: 100, y: 100), animated: false)
            #expect(!page.isAtMinimumZoom)
            #expect(page.scrollView.zoomScale > 2)

            page.triggerDoubleTap(at: CGPoint(x: 100, y: 100), animated: false)
            #expect(page.isAtMinimumZoom)

            page.triggerSingleTap()
            #expect(chromeToggles == 1)
        }

        @Test
        func horizontalPagingReportsChangesAndResetsPreviousZoom() throws {
            let p0 = PhotoLibraryPhoto(id: "p0")
            let p1 = PhotoLibraryPhoto(id: "p1")
            let p2 = PhotoLibraryPhoto(id: "p2")
            let img = makeImage(width: 600, height: 600)
            let source = SyntheticPageSource(photos: [p0, p1, p2]) { _ in
                AsyncThrowingStream { continuation in
                    continuation.yield(.image(img, isDegraded: false))
                    continuation.finish()
                }
            }
            source.thumbnails = ["p0": img, "p1": img, "p2": img]

            var reported: [(String, Int)] = []
            let pager = PhotoLibraryPagerController(
                source: source,
                initialPhoto: p0,
                onPageChange: { photo, index in reported.append((photo.id, index)) },
                onToggleChrome: { },
                onDragDismissProgress: { _ in },
                onRequestDismiss: { }
            )
            let window = mount(pager)
            defer { window.isHidden = true }

            let page0 = try #require(pager.activePageController)
            page0.view.layoutIfNeeded()
            #expect(pager.pageViewController(pager.pageViewController, viewControllerBefore: page0) == nil)

            let nextVC = try #require(pager.pageViewController(pager.pageViewController, viewControllerAfter: page0) as? PhotoLibraryZoomPageViewController)
            #expect(nextVC.photo == p1)
            #expect(nextVC.pageIndex == 1)

            // Zoom page0, then simulate completing swipe to page1 -> page0 resets zoom and callback fires.
            page0.scrollView.setZoomScale(3, animated: false)
            pager.pageViewController.setViewControllers([nextVC], direction: .forward, animated: false)
            pager.pageViewController(
                pager.pageViewController,
                didFinishAnimating: true,
                previousViewControllers: [page0],
                transitionCompleted: true
            )
            #expect(page0.isAtMinimumZoom)
            #expect(reported.count == 1)
            #expect(reported[0].0 == "p1" && reported[0].1 == 1)

            let page2 = try #require(pager.pageViewController(pager.pageViewController, viewControllerAfter: nextVC) as? PhotoLibraryZoomPageViewController)
            #expect(page2.photo == p2)
            #expect(pager.pageViewController(pager.pageViewController, viewControllerAfter: page2) == nil)
        }

        @Test
        func dismissPanRespectsZoomSubmittingAndVelocityThresholds() throws {
            let photo = PhotoLibraryPhoto(id: "p-dismiss")
            let image = makeImage(width: 600, height: 800)
            let source = SyntheticPageSource(photos: [photo]) { _ in
                AsyncThrowingStream { continuation in
                    continuation.yield(.image(image, isDegraded: false))
                    continuation.finish()
                }
            }
            source.thumbnails[photo.id] = image

            var progressValues: [CGFloat] = []
            var dismissCount = 0
            let pager = PhotoLibraryPagerController(
                source: source,
                initialPhoto: photo,
                onPageChange: { _, _ in },
                onToggleChrome: { },
                onDragDismissProgress: { progressValues.append($0) },
                onRequestDismiss: { dismissCount += 1 }
            )
            let window = mount(pager)
            defer { window.isHidden = true }

            let page = try #require(pager.activePageController)
            page.view.layoutIfNeeded()

            // Horizontal or upward velocity does not begin dismiss pan.
            #expect(!pager.shouldBeginDismissPan(velocity: CGPoint(x: -500, y: 40)))
            #expect(!pager.shouldBeginDismissPan(velocity: CGPoint(x: 0, y: -300)))
            #expect(pager.shouldBeginDismissPan(velocity: CGPoint(x: 15, y: 400)))

            // Zoomed photo blocks drag-to-dismiss so panning pans the zoomed photo.
            page.scrollView.setZoomScale(2.5, animated: false)
            #expect(!pager.shouldBeginDismissPan(velocity: CGPoint(x: 0, y: 400)))
            page.resetZoom(animated: false)

            // Submitting disables drag-to-dismiss.
            pager.update(source: source, sourceRevision: 0, currentPhoto: photo, isDismissDisabled: true)
            #expect(!pager.shouldBeginDismissPan(velocity: CGPoint(x: 0, y: 400)))
            pager.update(source: source, sourceRevision: 0, currentPhoto: photo, isDismissDisabled: false)

            // Short drag below threshold springs back without dismissing.
            pager.applyDismissDrag(translation: CGPoint(x: 0, y: 40), velocity: CGPoint(x: 0, y: 50), state: .changed)
            #expect((progressValues.last ?? 0) > 0)
            pager.applyDismissDrag(translation: CGPoint(x: 0, y: 40), velocity: CGPoint(x: 0, y: 50), state: .ended)
            #expect(dismissCount == 0)
            #expect(progressValues.last == 0)

            // Drag past threshold dismisses preview.
            pager.applyDismissDrag(translation: CGPoint(x: 0, y: 150), velocity: CGPoint(x: 0, y: 600), state: .ended)
            #expect(dismissCount == 1)
        }

        @Test
        func loadFailureAndDegradedFailureSupportInlineRetry() async throws {
            let photo = PhotoLibraryPhoto(id: "p-retry")
            let full = makeImage(width: 900, height: 600)
            var shouldFail = true
            let source = SyntheticPageSource(photos: [photo]) { _ in
                AsyncThrowingStream { continuation in
                    if shouldFail {
                        continuation.finish(throwing: FixtureError.failed)
                    } else {
                        continuation.yield(.image(full, isDegraded: false))
                        continuation.finish()
                    }
                }
            }

            let pager = PhotoLibraryPagerController(
                source: source,
                initialPhoto: photo,
                onPageChange: { _, _ in },
                onToggleChrome: { },
                onDragDismissProgress: { _ in },
                onRequestDismiss: { }
            )
            let window = mount(pager)
            defer { window.isHidden = true }

            let page = try #require(pager.activePageController)
            try await waitUntil { page.isShowingFailure }
            #expect(!page.isShowingDegradedRetry)

            // Retry recovers cleanly.
            shouldFail = false
            page.retryLoading()
            try await waitUntil { !page.isShowingFailure && page.imageView.image != nil }

            // Degraded thumbnail shown followed by full-resolution failure shows inline retry pill.
            let photo2 = PhotoLibraryPhoto(id: "p-degraded")
            let thumb = makeImage(width: 200, height: 150)
            shouldFail = true
            source.photos = [photo, photo2]
            source.thumbnails[photo2.id] = thumb

            pager.update(source: source, sourceRevision: 1, currentPhoto: photo2, isDismissDisabled: false)
            let page2 = try #require(pager.activePageController)
            try await waitUntil { page2.isShowingDegradedRetry }
            #expect(!page2.isShowingFailure)
            #expect(page2.imageView.image != nil)

            shouldFail = false
            page2.retryLoading()
            try await waitUntil { !page2.isShowingDegradedRetry && page2.imageView.image?.size == CGSize(width: 900, height: 600) }
        }

        @Test
        func externalUpdateReloadsEditedPhotoWithoutRestartingUnchangedPhoto() async throws {
            let original = PhotoLibraryPhoto(id: "p-edit", modificationDate: Date(timeIntervalSince1970: 100))
            let edited = PhotoLibraryPhoto(id: "p-edit", modificationDate: Date(timeIntervalSince1970: 200))
            let img = makeImage(width: 500, height: 500)
            let source = SyntheticPageSource(photos: [original]) { _ in
                AsyncThrowingStream { continuation in
                    continuation.yield(.image(img, isDegraded: false))
                    continuation.finish()
                }
            }

            let pager = PhotoLibraryPagerController(
                source: source,
                initialPhoto: original,
                onPageChange: { _, _ in },
                onToggleChrome: { },
                onDragDismissProgress: { _ in },
                onRequestDismiss: { }
            )
            let window = mount(pager)
            defer { window.isHidden = true }

            try await waitUntil { source.loadCountByKey[original.cacheKeyToken] == 1 }

            // Redundant SwiftUI re-render with unchanged photo does not restart loading.
            pager.update(source: source, sourceRevision: 0, currentPhoto: original, isDismissDisabled: false)
            #expect(source.loadCountByKey[original.cacheKeyToken] == 1)

            // Background edit updates modificationDate -> reloads the updated photo.
            source.photos = [edited]
            pager.update(source: source, sourceRevision: 1, currentPhoto: edited, isDismissDisabled: false)
            try await waitUntil { source.loadCountByKey[edited.cacheKeyToken] == 1 }
        }

        @Test
        func localImageScrollViewPreservesLegacyDefaultsAndIdentityReset() {
            let view = LocalImageScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
            #expect(view.maximumZoomScale == 4)
            #expect(!view.bounces)

            let imageA = makeImage(width: 800, height: 400)
            let imageAHiRes = makeImage(width: 1_600, height: 800)
            view.update(photo: imageA, identity: "photo-a")
            view.layoutIfNeeded()
            view.setZoomScale(3, animated: false)
            view.contentOffset = CGPoint(x: 100, y: 0)
            let offset = view.contentOffset

            // Same identity higher resolution keeps zoom and offset.
            view.update(photo: imageAHiRes, identity: "photo-a")
            view.layoutIfNeeded()
            #expect(view.zoomScale == 3)
            #expect(view.contentOffset == offset)

            // Distinct identity resets zoom cleanly.
            view.update(photo: imageA, identity: "photo-b")
            #expect(view.zoomScale == 1)
        }

        @Test
        func iosModelAndAgentChatLifecycleBehaviorsHoldOnIOS() {
            var model = PhotoLibraryPickerModel(limit: 5)
            let p1 = PhotoLibraryPhoto(id: "ios-1")
            let p2 = PhotoLibraryPhoto(id: "ios-2")
            model.openAlbumPreview(at: p1, albumIndex: 0)
            #expect(model.photosToSubmit(fromPreview: true) == [p1])
            #expect(model.toggle(p1) == .selected(1))
            #expect(model.toggle(p2) == .selected(2))
            model.openSelectedPreview()
            #expect(model.toggle(p1) == .deselected)
            #expect(model.toggle(p2) == .deselected)
            #expect(model.preview == nil)

            #expect(AgentChatPhotoPickerLifecycle.shouldPreservePickerOnSceneDeactivation(
                isPickingPhotos: true,
                isAuthorizingPhotos: true,
                scenePhase: .inactive,
                isIOS: true
            ))
            #expect(!AgentChatPhotoPickerLifecycle.shouldPreservePickerOnSceneDeactivation(
                isPickingPhotos: true,
                isAuthorizingPhotos: false,
                scenePhase: .inactive,
                isIOS: true
            ))
            #expect(!AgentChatPhotoPickerLifecycle.shouldPreservePickerOnSceneDeactivation(
                isPickingPhotos: true,
                isAuthorizingPhotos: true,
                scenePhase: .background,
                isIOS: true
            ))
        }

        @Test
        func pageDisappearCancelsInFlightLoadAndReappearResumes() async throws {
            let photo = PhotoLibraryPhoto(id: "p-cancel-resume")
            let full = makeImage(width: 1_000, height: 750)
            let terminationCount = OSAllocatedUnfairLock(initialState: 0)
            var attempt = 0
            var pendingContinuation: AsyncThrowingStream<PhotoLibraryImageUpdate, any Error>.Continuation?

            let source = SyntheticPageSource(photos: [photo]) { _ in
                attempt += 1
                let currentAttempt = attempt
                return AsyncThrowingStream { continuation in
                    continuation.onTermination = { _ in
                        terminationCount.withLock { $0 += 1 }
                    }
                    if currentAttempt == 1 {
                        pendingContinuation = continuation
                    } else {
                        continuation.yield(.image(full, isDegraded: false))
                        continuation.finish()
                    }
                }
            }

            let pager = PhotoLibraryPagerController(
                source: source,
                initialPhoto: photo,
                onPageChange: { _, _ in },
                onToggleChrome: { },
                onDragDismissProgress: { _ in },
                onRequestDismiss: { }
            )
            let window = mount(pager)
            defer { window.isHidden = true }

            let page = try #require(pager.activePageController)
            try await waitUntil { pendingContinuation != nil && page.isLoadingActive }
            #expect(attempt == 1)

            // Leaving the page cancels the in-flight slow download immediately.
            page.beginAppearanceTransition(false, animated: false)
            page.endAppearanceTransition()
            #expect(!page.isLoadingActive)
            try await waitUntil("cancellation termination") { terminationCount.withLock { $0 } == 1 }
            _ = pendingContinuation

            // Returning to the page resumes loading and delivers the full-resolution image.
            page.beginAppearanceTransition(true, animated: false)
            page.endAppearanceTransition()
            try await waitUntil("resumed full image") { attempt == 2 && page.imageView.image?.size == CGSize(width: 1_000, height: 750) }
        }

        @Test
        func deallocatingPageWithNeverEndingStreamCancelsLoadWithoutRetainCycle() async throws {
            let photo = PhotoLibraryPhoto(id: "p-no-leak")
            let terminated = OSAllocatedUnfairLock(initialState: false)
            var started = false
            let source = SyntheticPageSource(photos: [photo]) { _ in
                AsyncThrowingStream { continuation in
                    started = true
                    continuation.onTermination = { _ in
                        terminated.withLock { $0 = true }
                    }
                    // Intentionally never yields or finishes.
                }
            }

            weak var weakPage: PhotoLibraryZoomPageViewController?
            weak var weakPager: PhotoLibraryPagerController?

            do {
                let pager = PhotoLibraryPagerController(
                    source: source,
                    initialPhoto: photo,
                    onPageChange: { _, _ in },
                    onToggleChrome: { },
                    onDragDismissProgress: { _ in },
                    onRequestDismiss: { }
                )
                weakPager = pager
                let window = mount(pager)
                let page = try #require(pager.activePageController)
                weakPage = page
                try await waitUntil { started && page.isLoadingActive }

                // Detach and drop all strong references without calling viewDidDisappear manually.
                window.rootViewController = nil
                window.isHidden = true
            }

            try await waitUntil { weakPage == nil && weakPager == nil && terminated.withLock { $0 } }
            #expect(weakPage == nil)
            #expect(weakPager == nil)
            #expect(terminated.withLock { $0 })
        }

        @Test
        func cachedPageAutoResumesDownloadAfterSourceReplacementWithoutManualRetry() async throws {
            let photoA = PhotoLibraryPhoto(id: "cache-A")
            let photoB = PhotoLibraryPhoto(id: "cache-B")
            let thumbA = makeImage(width: 120, height: 90, color: .systemGray)
            let fullA = makeImage(width: 1_200, height: 900, color: .systemBlue)
            let fullB = makeImage(width: 800, height: 600, color: .systemOrange)
            let source1Terminations = OSAllocatedUnfairLock(initialState: 0)
            var source1StartedA = false
            var source1ContinuationA: AsyncThrowingStream<PhotoLibraryImageUpdate, any Error>.Continuation?

            weak var weakSource1: SyntheticPageSource?
            var source1: SyntheticPageSource? = SyntheticPageSource(photos: [photoA, photoB]) { photo in
                AsyncThrowingStream { continuation in
                    if photo.id == photoA.id {
                        source1StartedA = true
                        source1ContinuationA = continuation
                        continuation.onTermination = { _ in
                            source1Terminations.withLock { $0 += 1 }
                        }
                    } else {
                        continuation.yield(.image(fullB, isDegraded: false))
                        continuation.finish()
                    }
                }
            }
            source1?.thumbnails = [photoA.id: thumbA, photoB.id: fullB]
            weakSource1 = source1

            let pager = try PhotoLibraryPagerController(
                source: #require(source1),
                initialPhoto: photoA,
                onPageChange: { _, _ in },
                onToggleChrome: { },
                onDragDismissProgress: { _ in },
                onRequestDismiss: { }
            )
            let window = mount(pager)
            defer {
                window.rootViewController = nil
                window.isHidden = true
            }

            let cachedPageA = try #require(pager.activePageController)
            try await waitUntil("initial A slow load started") { source1StartedA && cachedPageA.isLoadingActive }

            // Swipe A -> B: cachedPageA disappears and cancels its slow source1 download.
            let pageB = try #require(
                pager.pageViewController(pager.pageViewController, viewControllerAfter: cachedPageA)
                    as? PhotoLibraryZoomPageViewController
            )
            pager.pageViewController.setViewControllers([pageB], direction: .forward, animated: false)
            pager.pageViewController(
                pager.pageViewController,
                didFinishAnimating: true,
                previousViewControllers: [cachedPageA],
                transitionCompleted: true
            )
            try await waitUntil("source1 download cancelled on swipe away") {
                source1Terminations.withLock { $0 } == 1 && !cachedPageA.isLoadingActive
            }

            // SwiftUI re-renders on page change to B and replaces pager's source with a new instance (source2).
            let source2 = SyntheticPageSource(photos: [photoA, photoB]) { photo in
                AsyncThrowingStream { continuation in
                    let image = photo.id == photoA.id ? fullA : fullB
                    continuation.yield(.image(image, isDegraded: false))
                    continuation.finish()
                }
            }
            source2.thumbnails = [photoA.id: thumbA, photoB.id: fullB]
            pager.update(source: source2, sourceRevision: 0, currentPhoto: photoB, isDismissDisabled: false)
            source1ContinuationA = nil
            source1 = nil
            _ = source1ContinuationA

            // Verify source1 is genuinely released while cachedPageA is still cached.
            try await waitUntil("old source1 deallocated") { weakSource1 == nil }

            // Swipe B -> A reusing the exact cachedPageA instance: must auto-resume from live source2 without failure.
            pager.pageViewController.setViewControllers([cachedPageA], direction: .reverse, animated: false)
            pager.pageViewController(
                pager.pageViewController,
                didFinishAnimating: true,
                previousViewControllers: [pageB],
                transitionCompleted: true
            )

            try await waitUntil("cached page A resumed full-res from source2") {
                cachedPageA.imageView.image?.size == CGSize(width: 1_200, height: 900)
            }
            #expect(!cachedPageA.isShowingFailure)
            #expect(source2.loadCountByKey[photoA.cacheKeyToken] == 1)

            // Follow-up SwiftUI source3 update on A must not redundantly restart the completed download.
            let source3 = SyntheticPageSource(photos: [photoA, photoB]) { photo in
                AsyncThrowingStream { continuation in
                    continuation.yield(.image(photo.id == photoA.id ? fullA : fullB, isDegraded: false))
                    continuation.finish()
                }
            }
            pager.update(source: source3, sourceRevision: 0, currentPhoto: photoA, isDismissDisabled: false)
            #expect(!cachedPageA.isShowingFailure)
            #expect(source3.loadCountByKey[photoA.cacheKeyToken] == nil)
        }

        @Test
        func singleSheetPreviewAddSubmitsOnceDismissesOnceAndRetainsStateOnFailure() async throws {
            let p1 = PhotoLibraryPhoto(id: "p1")
            let p2 = PhotoLibraryPhoto(id: "p2")
            let image = makeImage(width: 600, height: 600, color: .systemTeal)
            let source = SyntheticPageSource(photos: [p1, p2]) { _ in
                AsyncThrowingStream { continuation in
                    continuation.yield(.image(image, isDegraded: false))
                    continuation.finish()
                }
            }
            source.thumbnails = ["p1": image, "p2": image]
            let backing = PhotoLibraryPickerTestBacking(
                photos: [p1, p2],
                pageSource: source,
                thumbnail: { _ in image }
            )

            // Part A: Explicit selection retained across failed preview Add, then retry succeeds with single dismiss.
            let state = SheetHarnessState()
            let host = UIHostingController(rootView: SheetHost(state: state, backing: backing))
            let window = mount(host)
            defer {
                host.dismiss(animated: false)
                window.isHidden = true
                window.rootViewController = nil
            }

            state.isPresented = true
            try await waitUntil("initial sheet presentation") {
                host.presentedViewController != nil && backing.driver != nil
            }
            let sheetVC = try #require(host.presentedViewController)
            let sheetView = try #require(sheetVC.view)

            // Select p2 in grid, then open full-size preview on p1 inside the same single sheet.
            try #require(backing.driver).toggle(p2)
            try #require(backing.driver).openPreview(p1, 0)
            try await waitUntil("single-sheet zoom pager mounted") {
                backing.driver?.isPreviewPresented() == true && hasMountedZoomPager(in: sheetView)
            }
            // Confirm single-sheet architecture: no nested modal presented over the picker sheet.
            #expect(sheetVC.presentedViewController == nil)
            #expect(backing.driver?.selectionIDs() == ["p2"])

            // 1. Failing Add keeps preview open, keeps selection p2, shows error, and does not dismiss.
            #expect(backing.driver?.submitFromPreview() == true)
            try await waitUntil("failed submission error retained") {
                state.submittedBatches.count == 1
                    && backing.driver?.isAdding() == false
                    && backing.driver?.errorMessage() == "Temporary upload failure"
            }
            #expect(state.submittedBatches == [["p2"]])
            #expect(state.isPresented)
            #expect(state.dismissCount == 0)
            #expect(host.presentedViewController != nil)
            #expect(backing.driver?.isPreviewPresented() == true)
            #expect(backing.driver?.selectionIDs() == ["p2"])
            #expect(hasMountedZoomPager(in: sheetView))

            // 2. Retry Add succeeds with preserved selection p2, dismisses single sheet once, and fires onDismiss once.
            state.shouldFailAdd = false
            #expect(backing.driver?.submitFromPreview() == true)
            try await waitUntil("single sheet dismissal after retry", timeout: .seconds(4)) {
                !state.isPresented && state.dismissCount == 1 && host.presentedViewController == nil
            }
            #expect(state.submittedBatches == [["p2"], ["p2"]])
            #expect(state.dismissCount == 1)

            // Part B: Empty-selection direct Add (1A) from preview submits current photo once and fires onDismiss once.
            state.submittedBatches = []
            backing.driver = nil
            state.isPresented = true
            try await waitUntil("second sheet presentation") {
                host.presentedViewController != nil && backing.driver != nil
            }
            let secondSheetVC = try #require(host.presentedViewController)
            let secondSheetView = try #require(secondSheetVC.view)
            try #require(backing.driver).openPreview(p1, 0)
            try await waitUntil("second sheet zoom pager mounted") {
                backing.driver?.isPreviewPresented() == true && hasMountedZoomPager(in: secondSheetView)
            }
            #expect(secondSheetVC.presentedViewController == nil)
            #expect(backing.driver?.selectionIDs().isEmpty == true)
            #expect(backing.driver?.submitFromPreview() == true)
            try await waitUntil("second sheet single dismissal", timeout: .seconds(4)) {
                !state.isPresented && state.dismissCount == 2 && host.presentedViewController == nil
            }
            #expect(state.submittedBatches == [["p1"]])
            #expect(state.dismissCount == 2)
        }

        @Test
        func agentChatSurvivesInactiveRefreshShowsRetryableErrorAndCancelsOnBackground() async throws {
            let pngImage = makeImage(width: 64, height: 64, color: .systemGreen)
            let pngData = try #require(pngImage.pngData())
            let samplePhoto = PhotoLibraryPhoto(id: "chat-p1")
            let source = SyntheticPageSource(photos: [samplePhoto]) { _ in
                AsyncThrowingStream { continuation in
                    continuation.yield(.image(pngImage, isDegraded: false))
                    continuation.finish()
                }
            }
            source.thumbnails = [samplePhoto.id: pngImage]
            let backing = PhotoLibraryPickerTestBacking(
                photos: [samplePhoto],
                pageSource: source,
                thumbnail: { _ in pngImage }
            )
            let box = AgentChatIOSBox()
            let instance = try AgentWorkflowInstance(
                hostID: #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001")),
                pluginID: "codex",
                processID: 100,
                processRuntimeID: "runtime-1",
                workspacePane: .init(
                    serverID: "host-1",
                    sessionID: #require(UUID(uuidString: "00000000-0000-0000-0000-000000000010")),
                    windowID: #require(UUID(uuidString: "00000000-0000-0000-0000-000000000020")),
                    paneID: #require(UUID(uuidString: "00000000-0000-0000-0000-000000000030"))
                ),
                paneID: "%1",
                conversationID: "conv-1",
                displayName: "Codex",
                workingDirectory: "/tmp/repo",
                capabilities: nil,
                readiness: .ready
            )
            let host = UIHostingController(rootView: AgentChatIOSHarness(box: box, instance: instance, backing: backing, imageData: pngData))
            let window = mount(host)
            defer {
                host.dismiss(animated: false)
                window.isHidden = true
                window.rootViewController = nil
            }

            // 1. Open PhotoLibraryPicker from real AgentChatInputTools.
            box.openPhotoTrigger = UUID()
            try await waitUntil("initial AgentChat picker sheet") {
                host.presentedViewController != nil && backing.driver != nil
            }
            let sheetView = try #require(host.presentedViewController?.view)

            // 2. Simulate Photos permission prompt: active authorization + `.inactive` + parent clears verifiedReadID (`enabled = false`).
            try #require(backing.driver).setAuthorizingAccess(true)
            box.enabled = false
            box.scenePhase = .inactive
            try await Task.sleep(for: .milliseconds(80))
            #expect(host.presentedViewController != nil)

            // 3. Return to `.active` as authorization finishes while parent async `loadSnapshot` has not yet restored `enabled`.
            box.scenePhase = .active
            try #require(backing.driver).setAuthorizingAccess(false)
            try await Task.sleep(for: .milliseconds(80))
            #expect(host.presentedViewController != nil)

            // 4. Enter preview and tap Add while `enabled == false` -> shows retryable error inside preview without dismissing!
            try #require(backing.driver).openPreview(samplePhoto, 0)
            try await waitUntil("AgentChat preview mounted") {
                backing.driver?.isPreviewPresented() == true && hasMountedZoomPager(in: sheetView)
            }
            #expect(backing.driver?.submitFromPreview() == true)
            try await waitUntil("AgentChat retryable error banner") {
                backing.driver?.isAdding() == false
                    && backing.driver?.errorMessage()?.contains("Reconnecting") == true
            }
            #expect(host.presentedViewController != nil)
            #expect(backing.driver?.isPreviewPresented() == true)
            #expect(box.stagedFiles.isEmpty)

            // 5. Parent async refresh finishes (`enabled = true`) -> retry Add succeeds, stages image, and dismisses sheet.
            box.enabled = true
            try await Task.sleep(for: .milliseconds(60))
            #expect(backing.driver?.submitFromPreview() == true)
            try await waitUntil("AgentChat dismissal and attachment receipt", timeout: .seconds(4)) {
                host.presentedViewController == nil && box.receivedAttachments.count == 1
            }
            #expect(box.stagedFiles.count == 1)
            #expect(box.receivedAttachments[0].count == 1)

            // 6. Re-open picker WITHOUT active authorization and transition to `.inactive` (e.g. Control Center) -> cancels & dismisses!
            backing.driver = nil
            box.openPhotoTrigger = UUID()
            try await waitUntil("AgentChat re-opened picker sheet for non-auth inactive") {
                host.presentedViewController != nil && backing.driver != nil
            }
            box.scenePhase = .inactive
            try await waitUntil("AgentChat non-auth inactive dismissal", timeout: .seconds(4)) {
                host.presentedViewController == nil
            }
            box.scenePhase = .active

            // 7. Re-open picker WITH active authorization and transition to `.background` -> cancels & dismisses cleanly!
            backing.driver = nil
            box.openPhotoTrigger = UUID()
            try await waitUntil("AgentChat re-opened picker sheet for background") {
                host.presentedViewController != nil && backing.driver != nil
            }
            try #require(backing.driver).setAuthorizingAccess(true)
            box.scenePhase = .background
            try await waitUntil("AgentChat background dismissal", timeout: .seconds(4)) { host.presentedViewController == nil }
        }

        @Test
        func dismissingPhotoLibraryPickerReleasesPickerStateAndCallerClosures() async throws {
            let photo = PhotoLibraryPhoto(id: "release-p1")
            let image = makeImage(width: 200, height: 200, color: .systemIndigo)
            let source = SyntheticPageSource(photos: [photo]) { _ in
                AsyncThrowingStream { continuation in
                    continuation.yield(.image(image, isDegraded: false))
                    continuation.finish()
                }
            }
            source.thumbnails = [photo.id: image]
            let backing = PhotoLibraryPickerTestBacking(
                photos: [photo],
                pageSource: source,
                thumbnail: { _ in image }
            )
            let state = ReleaseHarnessState()
            let host = UIHostingController(rootView: ReleaseSheetHost(state: state, backing: backing))
            let window = mount(host)
            defer {
                host.dismiss(animated: false)
                window.isHidden = true
                window.rootViewController = nil
            }

            // 1. Normal already-authorized open and dismiss must not leak picker state or caller closures.
            weak var weakToken1: ReleaseToken?
            weak var weakSheet1: UIViewController?
            do {
                let token1 = ReleaseToken()
                weakToken1 = token1
                state.activeToken = token1
                state.isPresented = true
                try await waitUntil("first release-check sheet presented") {
                    host.presentedViewController != nil && backing.driver != nil
                }
                weakSheet1 = host.presentedViewController
                state.activeToken = nil
            }
            #expect(weakToken1 != nil)
            state.isPresented = false
            try await waitUntil("first picker sheet and caller closure released", timeout: .seconds(4)) {
                host.presentedViewController == nil && weakSheet1 == nil && weakToken1 == nil
            }
            #expect(backing.driver == nil)
            #expect(!state.isAuthorizingAccess)

            // 2. Opening, toggling authorization state, and dismissing must also release cleanly.
            weak var weakToken2: ReleaseToken?
            weak var weakSheet2: UIViewController?
            do {
                let token2 = ReleaseToken()
                weakToken2 = token2
                state.activeToken = token2
                state.isPresented = true
                try await waitUntil("second release-check sheet presented") {
                    host.presentedViewController != nil && backing.driver != nil
                }
                weakSheet2 = host.presentedViewController
                try #require(backing.driver).setAuthorizingAccess(true)
                #expect(state.isAuthorizingAccess)
                state.activeToken = nil
            }
            #expect(weakToken2 != nil)
            state.isPresented = false
            try await waitUntil("second picker sheet and caller closure released", timeout: .seconds(4)) {
                host.presentedViewController == nil && weakSheet2 == nil && weakToken2 == nil
            }
            #expect(backing.driver == nil)
            #expect(!state.isAuthorizingAccess)
        }
    }
#endif
