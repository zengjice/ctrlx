import CtrlxServerCore
import AppKit
import CtrlxCommon
import SwiftUI

struct WorkbenchTabSwipeExclusionKey: PreferenceKey {
    static var defaultValue: [Anchor<CGRect>] {
        []
    }

    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value += nextValue()
    }
}

/// Live preview payload emitted while a locked horizontal trackpad swipe is in progress.
/// Carries the exact projected direction used by threshold haptics and lift-off commit so
/// preview readiness, alignment haptics, and actual tab switching never disagree.
struct WorkbenchTabSwipeProgress: Equatable, Sendable {
    let distance: CGFloat
    let velocityX: CGFloat
    let projectedDirection: Int
    let onRight: Bool
}

/// A physical scroll gesture owns one axis until lift-off; its momentum never
/// starts another tab switch or scrolls the newly selected tab.
struct WorkbenchTabSwipeGesture {
    static let commitDistance: CGFloat = 60

    private var isTracking = false
    private var isHorizontal: Bool?
    private(set) var distance: CGFloat = 0
    private var verticalDistance: CGFloat = 0
    private var lastTimestamp: TimeInterval?
    private(set) var velocityX: CGFloat = 0

    var lockedHorizontalDistance: CGFloat? {
        isTracking && isHorizontal == true ? distance : nil
    }

    /// Single source of truth for projected commit readiness used by preview UI,
    /// alignment haptic firing, and `.ended` commit.
    var projectedDirection: Int {
        guard distance != 0 else { return 0 }
        let projected = FluidPhysics.projectedDirection(
            offset: distance,
            velocity: velocityX,
            commitDistance: Self.commitDistance,
            decelerationRate: FluidPhysics.snappyDecelerationRate
        )
        // Follow the tab strip: physical left selects previous (-1), right selects next (+1).
        if projected < 0, distance < 0 {
            return -1
        }
        if projected > 0, distance > 0 {
            return 1
        }
        return 0
    }

    private var consumesScroll: Bool {
        isHorizontal ?? (abs(distance) > abs(verticalDistance) * 1.5)
    }

    mutating func reset() {
        self = Self()
    }

    mutating func consume(
        deltaX: CGFloat,
        deltaY: CGFloat,
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase = [],
        timestamp: TimeInterval? = nil
    ) -> (consumed: Bool, direction: Int?) {
        if phase.contains(.began) {
            reset()
            isTracking = true
            lastTimestamp = timestamp
        }
        if !momentumPhase.isEmpty {
            return (isHorizontal == true, nil)
        }
        guard isTracking else { return (false, nil) }
        if phase.contains(.cancelled) {
            let consumed = consumesScroll
            reset()
            return (consumed, nil)
        }
        if let timestamp, let previous = lastTimestamp {
            let dt = timestamp - previous
            if dt >= 0.004, dt <= 0.15 {
                let sample = deltaX / CGFloat(dt)
                velocityX = velocityX * 0.35 + sample * 0.65
            } else if dt > 0.15 {
                velocityX = 0
            }
            lastTimestamp = timestamp
        } else if let timestamp {
            lastTimestamp = timestamp
        }
        distance += deltaX
        verticalDistance += deltaY
        // Ignore initial finger jitter before locking the gesture's axis.
        if isHorizontal == nil, max(abs(distance), abs(verticalDistance)) >= 8 {
            isHorizontal = abs(distance) > abs(verticalDistance) * 1.5
        }
        let consumed = consumesScroll
        if phase.contains(.ended) {
            isTracking = false
            isHorizontal = consumed
            guard consumed, distance != 0 else { return (consumed, nil) }
            let projected = projectedDirection
            return (consumed, projected == 0 ? nil : projected)
        }
        return (consumed, nil)
    }
}

/// Observes only the content area's trackpad scrolls, leaving the tab strip,
/// sidebar and modified scrolls to their existing handlers. Interactive content
/// panes can opt out so horizontal scrolling stays inside the pane.
struct WorkbenchTabSwipe: NSViewRepresentable {
    let tabs: RoomFileTabsState
    let isEnabled: Bool
    var excludedRects: [CGRect] = []
    let allowsSwipe: @MainActor (_ onRight: Bool) -> Bool
    var hasTarget: (@MainActor (_ direction: Int, _ onRight: Bool) -> Bool)?
    var onProgress: (@MainActor (_ progress: WorkbenchTabSwipeProgress?) -> Void)?
    let onSwipe: @MainActor (_ direction: Int, _ onRight: Bool) -> Void

    func makeNSView(context: Context) -> WorkbenchTabSwipeView {
        WorkbenchTabSwipeView()
    }

    func updateNSView(_ view: WorkbenchTabSwipeView, context: Context) {
        view.tabs = tabs
        view.isEnabled = isEnabled
        view.excludedRects = excludedRects
        view.allowsSwipe = allowsSwipe
        view.hasTarget = hasTarget
        view.onProgress = onProgress
        view.onSwipe = onSwipe
    }

    static func dismantleNSView(_ view: WorkbenchTabSwipeView, coordinator: ()) {
        view.stop()
    }
}

extension RoomFileTabsState {
    func allowsTabSwipe(onRight: Bool, leftFileBrowserActive: Bool = false) -> Bool {
        if onRight {
            switch selectedRight {
            case .fileExplorer,
                 .file,
                 .browser:
                return false
            case .window,
                 .git,
                 nil:
                return true
            }
        }
        return !leftFileBrowserActive && selectedFileTabId == nil && selectedBrowserTabId == nil
    }
}

@MainActor
final class WorkbenchTabSwipeView: NSView {
    weak var tabs: RoomFileTabsState?
    var hasTarget: (@MainActor (_ direction: Int, _ onRight: Bool) -> Bool)?
    var onProgress: (@MainActor (_ progress: WorkbenchTabSwipeProgress?) -> Void)?
    var onSwipe: (@MainActor (_ direction: Int, _ onRight: Bool) -> Void)?
    var allowsSwipe: (@MainActor (_ onRight: Bool) -> Bool)?
    var onThresholdHaptic: (@MainActor () -> Void)?
    var excludedRects: [CGRect] = []
    var isEnabled = true {
        didSet {
            if !isEnabled {
                gesture.reset()
                lastHapticDirection = 0
                onProgress?(nil)
            }
        }
    }

    private var gesture = WorkbenchTabSwipeGesture()
    private var startsOnRight = false
    /// Latches the direction that already fired a threshold haptic within the active
    /// gesture so fast flicks never re-trigger alignment haptics multiple times.
    private var lastHapticDirection = 0
    private var monitor: Any?

    override var isFlipped: Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    func handle(_ event: NSEvent) -> NSEvent? {
        guard event.type == .scrollWheel else { return event }
        guard
            isEnabled, let window, event.window === window, window.isKeyWindow,
            window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor,
            event.hasPreciseScrollingDeltas,
            event.modifierFlags.intersection([.option, .command, .control, .shift]).isEmpty,
            !event.phase.isEmpty || !event.momentumPhase.isEmpty
        else {
            gesture.reset()
            lastHapticDirection = 0
            onProgress?(nil)
            return event
        }
        if event.phase.contains(.began) {
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point), !excludedRects.contains(where: { $0.contains(point) }) else {
                gesture.reset()
                lastHapticDirection = 0
                onProgress?(nil)
                return event
            }
            startsOnRight = tabs?.isSplit == true && point.x > bounds.width * (tabs?.splitRatio ?? 0.5)
            lastHapticDirection = 0
            guard allowsSwipe?(startsOnRight) ?? true else {
                gesture.reset()
                onProgress?(nil)
                return event
            }
        }
        // Keep physical left/right consistent when natural scrolling is off.
        let deltaX = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
        let result = gesture.consume(
            deltaX: deltaX,
            deltaY: event.scrollingDeltaY,
            phase: event.phase,
            momentumPhase: event.momentumPhase,
            timestamp: event.timestamp
        )
        if let distance = gesture.lockedHorizontalDistance {
            let projected = gesture.projectedDirection
            let canCommit = projected != 0 && (hasTarget?(projected, startsOnRight) ?? true)
            if canCommit, projected != lastHapticDirection {
                lastHapticDirection = projected
                if let onThresholdHaptic {
                    onThresholdHaptic()
                } else {
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
            }
            onProgress?(WorkbenchTabSwipeProgress(
                distance: distance,
                velocityX: gesture.velocityX,
                projectedDirection: canCommit ? projected : 0,
                onRight: startsOnRight
            ))
        } else if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            lastHapticDirection = 0
            onProgress?(nil)
        }
        if let direction = result.direction, hasTarget?(direction, startsOnRight) ?? true {
            onSwipe?(direction, startsOnRight)
        }
        return result.consumed ? nil : event
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
        gesture.reset()
        lastHapticDirection = 0
        onProgress?(nil)
    }
}
