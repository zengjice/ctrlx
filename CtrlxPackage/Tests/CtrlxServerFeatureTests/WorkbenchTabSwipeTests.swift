@testable import CtrlxCore
import AppKit
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

struct WorkbenchTabSwipeGestureTests {
    @Test("A completed horizontal gesture switches once and consumes its momentum", arguments: [-1.0, 1.0])
    func horizontal(sign: Double) {
        var gesture = WorkbenchTabSwipeGesture()
        #expect(gesture.consume(deltaX: 10 * sign, deltaY: 1, phase: .began).consumed)
        #expect(gesture.consume(deltaX: 80 * sign, deltaY: 2, phase: .changed).direction == nil)
        let end = gesture.consume(deltaX: 0, deltaY: 0, phase: .ended)
        #expect(end.consumed)
        #expect(end.direction == (sign < 0 ? -1 : 1))
        for phase: NSEvent.Phase in [.began, .changed, .ended] {
            let momentum = gesture.consume(deltaX: 120 * sign, deltaY: 0, phase: [], momentumPhase: phase)
            #expect(momentum.consumed)
            #expect(momentum.direction == nil)
        }
        #expect(gesture.consume(deltaX: 100, deltaY: 0, phase: .changed).direction == nil)
        #expect(gesture.consume(deltaX: 0, deltaY: 0, phase: .ended).direction == nil)
    }

    @Test("Vertical and diagonal scrolling cannot turn into tab navigation")
    func vertical() {
        for initialX in [0.0, 8.0] {
            var gesture = WorkbenchTabSwipeGesture()
            #expect(!gesture.consume(deltaX: 0, deltaY: 0, phase: .began).consumed)
            #expect(!gesture.consume(deltaX: initialX, deltaY: 10, phase: .changed).consumed)
            #expect(!gesture.consume(deltaX: 150, deltaY: 1, phase: .changed).consumed)
            #expect(gesture.consume(deltaX: 0, deltaY: 0, phase: .ended).direction == nil)
            #expect(!gesture.consume(deltaX: 100, deltaY: 0, phase: [], momentumPhase: .began).consumed)
        }
    }

    @Test("Short, reversed and cancelled gestures do not switch; the next gesture starts fresh")
    func abortedGestures() {
        var gesture = WorkbenchTabSwipeGesture()
        _ = gesture.consume(deltaX: -20, deltaY: 0, phase: .began)
        #expect(gesture.consume(deltaX: 0, deltaY: 0, phase: .ended).direction == nil)
        _ = gesture.consume(deltaX: -100, deltaY: 0, phase: .began)
        _ = gesture.consume(deltaX: 100, deltaY: 0, phase: .changed)
        #expect(gesture.consume(deltaX: 0, deltaY: 0, phase: .ended).direction == nil)
        _ = gesture.consume(deltaX: -100, deltaY: 0, phase: .began)
        #expect(gesture.consume(deltaX: 0, deltaY: 0, phase: .cancelled).direction == nil)
        _ = gesture.consume(deltaX: 80, deltaY: 0, phase: .began)
        #expect(gesture.consume(deltaX: 0, deltaY: 0, phase: .ended).direction == 1)
    }

    @Test("Tiny initial drift does not lock a vertical scroll into horizontal navigation")
    func initialDrift() {
        var gesture = WorkbenchTabSwipeGesture()
        _ = gesture.consume(deltaX: -0.5, deltaY: 0, phase: .began)
        #expect(!gesture.consume(deltaX: 0, deltaY: 20, phase: .changed).consumed)
        #expect(!gesture.consume(deltaX: -100, deltaY: 20, phase: .changed).consumed)
        #expect(gesture.consume(deltaX: 0, deltaY: 0, phase: .ended).direction == nil)
        _ = gesture.consume(deltaX: 0, deltaY: 0.5, phase: .began)
        #expect(gesture.consume(deltaX: -80, deltaY: 0, phase: .changed).consumed)
        #expect(gesture.consume(deltaX: 0, deltaY: 0, phase: .ended).direction == -1)
    }

    @Test("Timestamped quick flicks commit under 60 pt and velocity reversals cancel past-threshold drags")
    func velocityProjection() {
        var gesture = WorkbenchTabSwipeGesture()
        _ = gesture.consume(deltaX: -12, deltaY: 0, phase: .began, timestamp: 1)
        _ = gesture.consume(deltaX: -18, deltaY: 0, phase: .changed, timestamp: 1.02)
        let flickEnd = gesture.consume(deltaX: -10, deltaY: 0, phase: .ended, timestamp: 1.03)
        // Total distance = -40 pt (< 60), but high velocity projects past -60 pt.
        #expect(flickEnd.consumed)
        #expect(flickEnd.direction == -1)

        // Past-threshold drag violently reversed at lift-off must snap back cleanly.
        _ = gesture.consume(deltaX: 35, deltaY: 0, phase: .began, timestamp: 2)
        _ = gesture.consume(deltaX: 40, deltaY: 0, phase: .changed, timestamp: 2.02)
        _ = gesture.consume(deltaX: -12, deltaY: 0, phase: .changed, timestamp: 2.03)
        let reversedEnd = gesture.consume(deltaX: -8, deltaY: 0, phase: .ended, timestamp: 2.04)
        #expect(reversedEnd.consumed)
        #expect(reversedEnd.direction == nil)
    }
}

@MainActor
@Suite(.serialized)
struct WorkbenchTabSwipeRoutingTests {
    @Test("Status bars pass through the whole gesture, including momentum and movement into content")
    func statusBars() {
        let fixture = SwipeFixture()
        defer { fixture.close() }
        fixture.view.excludedRects = [CGRect(x: 0, y: 450, width: 680, height: 50), CGRect(x: 680, y: 420, width: 120, height: 80)]
        for x in [120.0, 880.0] {
            // The representable uses SwiftUI's top-down coordinates.
            #expect(fixture.send(x: x, y: 70, dx: -80, phase: .began) != nil)
            #expect(fixture.send(x: x, y: 200, dx: -80, phase: .changed) != nil)
            #expect(fixture.send(x: x, y: 200, phase: .ended) != nil)
            #expect(fixture.send(x: x, y: 200, dx: -80, phase: [], momentum: .began) != nil)
        }
        #expect(fixture.switches.isEmpty)
        fixture.view.excludedRects = [CGRect(x: 0, y: 300, width: 800, height: 200)]
        #expect(fixture.send(x: 200, y: 200, dx: -80, phase: .began) != nil)
        fixture.view.excludedRects = []
        #expect(fixture.send(x: 200, y: 200, dx: -80, phase: .began) == nil)
        _ = fixture.send(phase: .ended)
        #expect(fixture.switches.count == 1)
    }

    @Test("Physical left selects previous and right selects next in the starting split, with natural scrolling on or off", arguments: [true, false])
    func splitAndDirection(natural: Bool) {
        let fixture = SwipeFixture()
        defer { fixture.close() }
        let leftwardDelta: CGFloat = natural ? -80 : 80
        #expect(fixture.send(x: 880, dx: leftwardDelta, phase: .began, natural: natural) == nil)
        #expect(fixture.send(x: 120, phase: .ended, natural: natural) == nil)
        #expect(fixture.switches.map(\.direction) == [-1])
        #expect(fixture.switches.map(\.onRight) == [true])
        #expect(fixture.send(x: 120, dx: -leftwardDelta, phase: .began, natural: natural) == nil)
        _ = fixture.send(x: 880, phase: .ended, natural: natural)
        #expect(fixture.switches.map(\.direction) == [-1, 1])
        #expect(fixture.switches.map(\.onRight) == [true, false])
        #expect(fixture.view.hitTest(.init(x: 10, y: 10)) == nil)
    }

    @Test("Sidebar, tab strip, hidden and inactive workbenches cannot capture a swipe")
    func scope() {
        let fixture = SwipeFixture()
        defer { fixture.close() }
        for point in [NSPoint(x: 20, y: 200), NSPoint(x: 200, y: 580)] {
            #expect(fixture.send(x: point.x, y: point.y, dx: -80, phase: .began) != nil)
            #expect(fixture.send(phase: .ended) != nil)
        }
        fixture.view.isHidden = true
        #expect(fixture.send(dx: -80, phase: .began) != nil)
        fixture.view.isHidden = false
        #expect(fixture.send(phase: .ended) != nil)
        fixture.view.isEnabled = false
        #expect(fixture.send(dx: -80, phase: .began) != nil)
        fixture.view.isEnabled = true
        fixture.window.keyForTesting = false
        #expect(fixture.send(dx: -80, phase: .began) != nil)
        #expect(fixture.switches.isEmpty)
    }

    @Test("Modified scrolling and mouse wheels keep their existing routing")
    func bypass() {
        let fixture = SwipeFixture()
        defer { fixture.close() }
        for flags: NSEvent.ModifierFlags in [.option, .command, .control, .shift] {
            #expect(fixture.send(dx: -80, phase: .began, modifiers: flags) != nil)
            #expect(fixture.send(phase: .ended, modifiers: flags) != nil)
        }
        #expect(fixture.send(dx: -80, phase: [], precise: false) != nil)
        #expect(fixture.send(dx: -80, phase: []) != nil)
        #expect(fixture.send(dy: 20, phase: .began) != nil)
        #expect(fixture.send(phase: .ended) != nil)
        #expect(fixture.switches.isEmpty)
    }

    @Test("Once the content owns a swipe, neither its tail nor momentum reaches the next tab")
    func momentum() {
        let fixture = SwipeFixture()
        defer { fixture.close() }
        #expect(fixture.send(dx: -80, phase: .began) == nil)
        #expect(fixture.send(phase: .ended) == nil)
        for phase: NSEvent.Phase in [.began, .changed, .ended] {
            #expect(fixture.send(x: 20, dx: -120, phase: [], momentum: phase) == nil)
        }
        #expect(fixture.switches.count == 1)
        #expect(fixture.send(dy: 20, phase: .began) != nil)
        #expect(fixture.send(phase: .ended) != nil)
    }

    @Test("Browser, file and simulator content keep swipes inside their pane")
    func interactiveContent() {
        let fixture = SwipeFixture()
        defer { fixture.close() }

        fixture.tabs.selectedFileTabId = UUID()
        #expect(fixture.send(x: 120, dx: -80, phase: .began) != nil)
        #expect(fixture.send(x: 120, phase: .ended) != nil)
        #expect(fixture.switches.isEmpty)

        fixture.tabs.selectedFileTabId = nil
        #expect(fixture.send(x: 120, dx: -80, phase: .began) == nil)
        _ = fixture.send(x: 120, phase: .ended)
        #expect(fixture.switches.count == 1)

        fixture.tabs.selectedBrowserTabId = UUID()
        #expect(fixture.send(x: 120, dx: -80, phase: .began) != nil)
        #expect(fixture.send(x: 120, phase: .ended) != nil)
        #expect(fixture.switches.count == 1)

        let browser = UUID()
        fixture.tabs.rightSide.insert(.browser(browser))
        fixture.tabs.selectedRight = .browser(browser)
        #expect(fixture.send(x: 880, dx: -80, phase: .began) != nil)
        #expect(fixture.send(x: 880, phase: .ended) != nil)
        #expect(fixture.switches.count == 1)
    }

    @Test("Locked horizontal drag reports live preview progress without switching before release")
    func livePreviewProgressDoesNotSwitchEarly() {
        let fixture = SwipeFixture()
        defer { fixture.close() }
        var progressUpdates: [WorkbenchTabSwipeProgress?] = []
        fixture.view.onProgress = { progress in
            progressUpdates.append(progress)
        }

        #expect(fixture.send(x: 200, dx: -12, phase: .began) == nil)
        #expect(fixture.send(x: 200, dx: -30, phase: .changed) == nil)
        #expect(fixture.switches.isEmpty)
        #expect(progressUpdates.contains { ($0?.distance ?? 0) < -30 && $0?.onRight == false })

        #expect(fixture.send(x: 200, dx: -30, phase: .changed) == nil)
        #expect(fixture.switches.isEmpty)

        #expect(fixture.send(x: 200, phase: .ended) == nil)
        #expect(fixture.switches.count == 1)
        #expect(progressUpdates.last == .some(nil))
    }

    @Test("Fast flick fires threshold haptic once, matches preview readiness, and suppresses haptic when no target exists")
    func thresholdHapticMatchesPreviewAndFiresOncePerDirection() {
        let fixture = SwipeFixture()
        defer { fixture.close() }
        var hapticCount = 0
        var targetExists = true
        var progressUpdates: [WorkbenchTabSwipeProgress?] = []
        fixture.view.hasTarget = { _, _ in targetExists }
        fixture.view.onThresholdHaptic = { hapticCount += 1 }
        fixture.view.onProgress = { progressUpdates.append($0) }

        // Fast flick staying under 44 pt total distance must fire haptic at most ONCE
        // and mark preview ready using the same velocity projection as commit.
        #expect(fixture.send(x: 200, dx: -10, phase: .began, timestamp: 1) == nil)
        #expect(fixture.send(x: 200, dx: -14, phase: .changed, timestamp: 1.015) == nil)
        #expect(fixture.send(x: 200, dx: -6, phase: .changed, timestamp: 1.03) == nil)
        #expect(fixture.send(x: 200, dx: -12, phase: .changed, timestamp: 1.045) == nil)
        #expect(hapticCount == 1)
        #expect(progressUpdates.compactMap(\.self).contains { $0.projectedDirection == -1 && abs($0.distance) < 44 })
        #expect(fixture.send(x: 200, dx: 0, phase: .ended, timestamp: 1.055) == nil)
        #expect(fixture.switches.map(\.direction) == [-1])

        // Without a valid target in the swipe direction, no threshold haptic fires, preview is not ready,
        // and lift-off must NOT invoke onSwipe (preserving split-pane focus).
        targetExists = false
        hapticCount = 0
        fixture.switches.removeAll()
        progressUpdates.removeAll()
        #expect(fixture.send(x: 200, dx: -20, phase: .began, timestamp: 2) == nil)
        #expect(fixture.send(x: 200, dx: -50, phase: .changed, timestamp: 2.02) == nil)
        #expect(hapticCount == 0)
        #expect(progressUpdates.compactMap(\.self).allSatisfy { $0.projectedDirection == 0 })
        #expect(fixture.send(x: 200, dx: 0, phase: .ended, timestamp: 2.04) == nil)
        #expect(fixture.switches.isEmpty)
    }
}

@MainActor
final private class SwipeFixture {
    let window: SwipeTestWindow
    let view = WorkbenchTabSwipeView(frame: NSRect(x: 100, y: 50, width: 800, height: 500))
    let tabs = RoomFileTabsState()
    var switches: [(direction: Int, onRight: Bool)] = []

    init() {
        _ = NSApplication.shared
        self.window = SwipeTestWindow(contentRect: .init(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: .init(x: 0, y: 0, width: 900, height: 600))
        window.contentView?.addSubview(view)
        tabs.rightSide = [.window("@2")]
        tabs.splitRatio = 0.85
        view.tabs = tabs
        view.allowsSwipe = { [weak tabs] onRight in tabs?.allowsTabSwipe(onRight: onRight) ?? true }
        view.onSwipe = { [weak self] direction, onRight in self?.switches.append((direction, onRight)) }
    }

    func send(
        x: CGFloat = 200, y: CGFloat = 200, dx: CGFloat = 0, dy: CGFloat = 0,
        phase: NSEvent.Phase, momentum: NSEvent.Phase = [],
        modifiers: NSEvent.ModifierFlags = [], precise: Bool = true, natural: Bool = true,
        timestamp: TimeInterval = 0
    ) -> NSEvent? {
        view.handle(SwipeTestEvent(window: window, point: .init(x: x, y: y), dx: dx, dy: dy, phase: phase, momentum: momentum, modifiers: modifiers, precise: precise, natural: natural, eventTimestamp: timestamp))
    }

    func close() {
        view.stop()
        window.close()
    }
}

@MainActor
final private class SwipeTestWindow: NSWindow {
    var keyForTesting = true
    override var isKeyWindow: Bool {
        keyForTesting
    }
}

final private class SwipeTestEvent: NSEvent {
    private let targetWindow: NSWindow
    private let point: NSPoint
    private let dx: CGFloat
    private let dy: CGFloat
    private let eventPhase: NSEvent.Phase
    private let momentum: NSEvent.Phase
    private let flags: NSEvent.ModifierFlags
    private let precise: Bool
    private let natural: Bool
    private let eventTimestamp: TimeInterval

    init(
        window: NSWindow,
        point: NSPoint,
        dx: CGFloat,
        dy: CGFloat,
        phase: NSEvent.Phase,
        momentum: NSEvent.Phase,
        modifiers: NSEvent.ModifierFlags,
        precise: Bool,
        natural: Bool,
        eventTimestamp: TimeInterval = 0
    ) {
        self.targetWindow = window
        self.point = point
        self.dx = dx
        self.dy = dy
        self.eventPhase = phase
        self.momentum = momentum
        self.flags = modifiers
        self.precise = precise
        self.natural = natural
        self.eventTimestamp = eventTimestamp
        super.init()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var timestamp: TimeInterval {
        eventTimestamp
    }

    override var type: NSEvent.EventType {
        .scrollWheel
    }

    override var window: NSWindow? {
        targetWindow
    }

    override var locationInWindow: NSPoint {
        point
    }

    override var scrollingDeltaX: CGFloat {
        dx
    }

    override var scrollingDeltaY: CGFloat {
        dy
    }

    override var phase: NSEvent.Phase {
        eventPhase
    }

    override var momentumPhase: NSEvent.Phase {
        momentum
    }

    override var modifierFlags: NSEvent.ModifierFlags {
        flags
    }

    override var hasPreciseScrollingDeltas: Bool {
        precise
    }

    override var isDirectionInvertedFromDevice: Bool {
        natural
    }
}
