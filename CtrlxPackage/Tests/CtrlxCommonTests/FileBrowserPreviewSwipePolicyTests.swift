import CoreGraphics
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

@Suite("File browser preview swipe-back priority")
struct FileBrowserPreviewSwipePolicyTests {
    @Test("Leading-edge swipe-back defers to horizontal scroll, zoomed images/PDFs, annotations, and system back edge")
    @MainActor
    func swipeBackPrioritizesContentAndSystemEdges() {
        let position = FileBrowserPreviewPosition()
        #expect(position.allowsLeadingEdgeSwipeBack)
        #expect(FileBrowserPreviewSwipePolicy.shouldBegin(
            startX: 52,
            translation: CGSize(width: 24, height: 4),
            isAnnotating: false,
            allowsLeadingEdgeSwipeBack: position.allowsLeadingEdgeSwipeBack
        ))

        // System Back edge (<= 32 pt) and interior content (> 88 pt) never capture swipe-back.
        #expect(!FileBrowserPreviewSwipePolicy.shouldBegin(
            startX: 20,
            translation: CGSize(width: 24, height: 0),
            isAnnotating: false,
            allowsLeadingEdgeSwipeBack: position.allowsLeadingEdgeSwipeBack
        ))
        #expect(!FileBrowserPreviewSwipePolicy.shouldBegin(
            startX: 120,
            translation: CGSize(width: 24, height: 0),
            isAnnotating: false,
            allowsLeadingEdgeSwipeBack: position.allowsLeadingEdgeSwipeBack
        ))

        // Horizontally scrolled content keeps panning priority.
        position.scroll = CGPoint(x: 24, y: 0)
        #expect(!position.allowsLeadingEdgeSwipeBack)
        #expect(!FileBrowserPreviewSwipePolicy.shouldBegin(
            startX: 52,
            translation: CGSize(width: 30, height: 0),
            isAnnotating: false,
            allowsLeadingEdgeSwipeBack: position.allowsLeadingEdgeSwipeBack
        ))

        // Returning to leading edge restores eligibility unless zoomed or annotating.
        position.scroll = .zero
        position.isZoomed = true
        #expect(!position.allowsLeadingEdgeSwipeBack)

        position.isZoomed = false
        position.isContentPannedOrZoomed = { true }
        #expect(!position.allowsLeadingEdgeSwipeBack)

        // Switching to a new file revision resets prior scroll/zoom state.
        position.validate(revision: "rev-1")
        position.scroll = CGPoint(x: 40, y: 10)
        position.isZoomed = true
        position.validate(revision: "rev-2")
        #expect(position.allowsLeadingEdgeSwipeBack)

        // Active annotation always blocks swipe-back.
        #expect(!FileBrowserPreviewSwipePolicy.shouldBegin(
            startX: 52,
            translation: CGSize(width: 30, height: 0),
            isAnnotating: true,
            allowsLeadingEdgeSwipeBack: position.allowsLeadingEdgeSwipeBack
        ))
    }

    @Test("Swipe-back dismissal commits on fast flicks and cancels on short or reversed drags")
    func swipeBackDismissalProjection() {
        #expect(FileBrowserPreviewSwipePolicy.shouldDismiss(translationX: 40, velocityX: 600))
        #expect(FileBrowserPreviewSwipePolicy.shouldDismiss(translationX: 80, velocityX: 0))
        #expect(!FileBrowserPreviewSwipePolicy.shouldDismiss(translationX: 30, velocityX: 0))
        #expect(!FileBrowserPreviewSwipePolicy.shouldDismiss(translationX: 80, velocityX: -600))
    }

    @Test("Continuous horizontal content scroll reaching x == 0 stays rejected until lift-off, then next drag from leading edge dismisses")
    @MainActor
    func continuousHorizontalScrollNeverArmsMidDragThenNextDragWorks() {
        let position = FileBrowserPreviewPosition()
        var tracker = FileBrowserPreviewSwipeTracker()

        // Drag 1: wide text starts scrolled right (x = 80), drags continuously past x = 0 to 100 pt.
        position.scroll = CGPoint(x: 80, y: 0)
        #expect(tracker.update(startX: 52, translation: CGSize(width: 16, height: 0), isAnnotating: false, allowsLeadingEdgeSwipeBack: position.allowsLeadingEdgeSwipeBack) == 0)
        #expect(tracker.phase == .rejected)

        position.scroll = CGPoint(x: 40, y: 0)
        #expect(tracker.update(startX: 52, translation: CGSize(width: 56, height: 0), isAnnotating: false, allowsLeadingEdgeSwipeBack: position.allowsLeadingEdgeSwipeBack) == 0)
        #expect(tracker.phase == .rejected)

        position.scroll = .zero
        #expect(position.allowsLeadingEdgeSwipeBack)
        #expect(tracker.update(startX: 52, translation: CGSize(width: 96, height: 0), isAnnotating: false, allowsLeadingEdgeSwipeBack: position.allowsLeadingEdgeSwipeBack) == 0)
        #expect(tracker.phase == .rejected)

        #expect(tracker.update(startX: 52, translation: CGSize(width: 100, height: 0), isAnnotating: false, allowsLeadingEdgeSwipeBack: position.allowsLeadingEdgeSwipeBack) == 0)
        let firstEnd = tracker.end(
            translationX: 100,
            velocityX: 0,
            isAnnotating: false,
            allowsLeadingEdgeSwipeBack: position.allowsLeadingEdgeSwipeBack
        )
        #expect(firstEnd == nil)
        #expect(tracker.phase == .undecided)

        // Drag 2: fresh gesture starting at leading edge (x == 0) activates, tracks, and dismisses.
        let shift = tracker.update(startX: 52, translation: CGSize(width: 80, height: 2), isAnnotating: false, allowsLeadingEdgeSwipeBack: position.allowsLeadingEdgeSwipeBack)
        #expect(tracker.phase == .active)
        #expect(shift > 70)
        let secondEnd = tracker.end(
            translationX: 80,
            velocityX: 0,
            isAnnotating: false,
            allowsLeadingEdgeSwipeBack: position.allowsLeadingEdgeSwipeBack
        )
        #expect(secondEnd?.shouldDismiss == true)
        #expect(tracker.phase == .undecided)
        #expect(tracker.offset == 0)
    }

    @Test("Vertical start curving right and mid-drag revocation both stay rejected until end or cancellation reset")
    @MainActor
    func verticalDragAndMidDragRevocationNeverRearmBeforeReset() {
        var tracker = FileBrowserPreviewSwipeTracker()

        // Vertical scroll start that later curves right stays rejected.
        #expect(tracker.update(startX: 52, translation: CGSize(width: 4, height: 24), isAnnotating: false, allowsLeadingEdgeSwipeBack: true) == 0)
        #expect(tracker.phase == .rejected)
        #expect(tracker.update(startX: 52, translation: CGSize(width: 96, height: 24), isAnnotating: false, allowsLeadingEdgeSwipeBack: true) == 0)
        #expect(tracker.phase == .rejected)

        // Simulated system cancellation (onEnded never fires) clears rejected state for next drag.
        tracker.reset()
        #expect(tracker.phase == .undecided)

        // Active drag revoked mid-drag by zoom/annotation locks into rejected and never re-arms while finger remains down.
        #expect(tracker.update(startX: 52, translation: CGSize(width: 30, height: 0), isAnnotating: false, allowsLeadingEdgeSwipeBack: true) > 0)
        #expect(tracker.phase == .active)
        #expect(tracker.update(startX: 52, translation: CGSize(width: 45, height: 0), isAnnotating: false, allowsLeadingEdgeSwipeBack: false) == 0)
        #expect(tracker.phase == .rejected)
        #expect(tracker.update(startX: 52, translation: CGSize(width: 96, height: 0), isAnnotating: false, allowsLeadingEdgeSwipeBack: true) == 0)
        #expect(tracker.phase == .rejected)
        #expect(tracker.end(translationX: 96, velocityX: 600, isAnnotating: false, allowsLeadingEdgeSwipeBack: true) == nil)
        #expect(tracker.phase == .undecided)
    }
}
