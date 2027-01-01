import CtrlxNetworking
import Foundation
import SwiftUI
#if os(macOS)
    import AppKit
    import QuartzCore
#endif

/// Slim progress bar shared by session rows and window-tab labels on Mac and
/// iOS. Shows explicit terminal progress or a working-agent fallback.
///
/// Visuals follow the OSC 9;4 state convention:
/// - `.normal(percent)`: blue bar filled to `percent%`.
/// - `.indeterminate`:   blue scanner bouncing left-right (Knight Rider).
/// - `.error`:           full red bar.
/// - `.warning`:         full yellow bar.
/// - `.removed`:         the parent decides not to render this view at all.
public struct TerminalProgressBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public let state: TerminalProgressState

    private static let height: CGFloat = 3

    public init(state: TerminalProgressState) {
        self.state = state
    }

    public var body: some View {
        Group {
            #if os(macOS)
                if case .indeterminate = state {
                    MacScannerBarRepresentable(height: Self.height, reduceMotion: reduceMotion)
                        .frame(maxWidth: .infinity)
                        .frame(height: Self.height)
                        .allowsHitTesting(false)
                } else {
                    measuredFill
                }
            #else
                measuredFill
            #endif
        }
        .frame(height: Self.height)
        .accessibilityElement()
        .accessibilityLabel("Terminal progress")
        .accessibilityValue(state.accessibilityValueString)
    }

    private var measuredFill: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Color.clear
                fill(in: geo.size)
            }
        }
    }

    @ViewBuilder
    private func fill(in size: CGSize) -> some View {
        switch state {
        case let .normal(percent):
            Capsule()
                .fill(.blue)
                .frame(width: size.width * CGFloat(percent) / 100)
                .animation(CtrlxMotion.optionalAnimation(.snappy, reduceMotion: reduceMotion, skipWhenReduced: true), value: percent)
        case .error:
            Capsule().fill(.red)
        case .warning:
            Capsule().fill(.yellow)
        case .indeterminate:
            #if !os(macOS)
                ScannerBar(width: size.width, height: Self.height)
            #else
                EmptyView()
            #endif
        case .removed:
            EmptyView()
        }
    }
}

#if os(macOS)
    private struct MacScannerBarRepresentable: NSViewRepresentable {
        let height: CGFloat
        let reduceMotion: Bool

        func makeNSView(context: Context) -> MacScannerBarNSView {
            MacScannerBarNSView(height: height, reduceMotion: reduceMotion)
        }

        func updateNSView(_ view: MacScannerBarNSView, context: Context) {
            view.configure(height: height, reduceMotion: reduceMotion)
        }

        static func dismantleNSView(_ view: MacScannerBarNSView, coordinator: ()) {
            view.tearDown()
        }
    }

    /// GPU-composited CoreAnimation Knight-Rider scanner for macOS rows and tabs so
    /// active indeterminate progress bars never trigger periodic SwiftUI layouts.
    @MainActor
    final package class MacScannerBarNSView: NSView {
        private static let sweepAnimationKey = "ctrlx.scannerBar.sweep"
        private static let segmentFraction: CGFloat = 0.30
        private static let reducedFraction: CGFloat = 0.45
        private static let halfCycleDuration: CFTimeInterval = 0.8

        private let segmentLayer = CALayer()
        private let visibilityObserver = MacWindowVisibilityObserver()
        private var barHeight: CGFloat
        private var reduceMotion: Bool
        private var animatedWidth: CGFloat?

        /// Test seam allowing deterministic occlusion checks without WindowServer.
        package var isWindowVisible: @MainActor (NSWindow) -> Bool = MacWindowVisibilityObserver.isWindowVisible

        package var isAnimating: Bool {
            segmentLayer.animation(forKey: Self.sweepAnimationKey) != nil
        }

        package init(height: CGFloat, reduceMotion: Bool) {
            self.barHeight = height
            self.reduceMotion = reduceMotion
            super.init(frame: NSRect(x: 0, y: 0, width: 0, height: height))
            wantsLayer = true
            layer?.masksToBounds = true
            layer?.addSublayer(segmentLayer)
            updateSegmentColor()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        package override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: barHeight)
        }

        package override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        package override func isAccessibilityElement() -> Bool {
            false
        }

        package func configure(height: CGFloat, reduceMotion: Bool) {
            let heightChanged = barHeight != height
            let motionChanged = self.reduceMotion != reduceMotion
            barHeight = height
            self.reduceMotion = reduceMotion
            if heightChanged {
                invalidateIntrinsicContentSize()
                needsLayout = true
            }
            if motionChanged {
                updateSegmentColor()
                updateSegmentGeometryAndAnimation(forceResetAnimation: true)
            } else if heightChanged {
                updateSegmentGeometryAndAnimation(forceResetAnimation: false)
            }
        }

        package func tearDown() {
            visibilityObserver.stop()
            segmentLayer.removeAnimation(forKey: Self.sweepAnimationKey)
            animatedWidth = nil
        }

        package override func layout() {
            super.layout()
            updateSegmentGeometryAndAnimation(forceResetAnimation: false)
        }

        package override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateSegmentColor()
        }

        package override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            visibilityObserver.observe(window: window) { [weak self] in
                self?.updateSegmentGeometryAndAnimation(forceResetAnimation: false)
            }
            updateSegmentColor()
            updateSegmentGeometryAndAnimation(forceResetAnimation: false)
        }

        package override func viewDidHide() {
            super.viewDidHide()
            updateSegmentGeometryAndAnimation(forceResetAnimation: false)
        }

        package override func viewDidUnhide() {
            super.viewDidUnhide()
            updateSegmentGeometryAndAnimation(forceResetAnimation: false)
        }

        package func refreshVisibility() {
            updateSegmentGeometryAndAnimation(forceResetAnimation: false)
        }

        private var shouldAnimate: Bool {
            guard !reduceMotion, !isHiddenOrHasHiddenAncestor, let window else { return false }
            return isWindowVisible(window) && bounds.width > 0
        }

        private func updateSegmentColor() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let base = NSColor.systemBlue
                segmentLayer.backgroundColor = (reduceMotion ? base.withAlphaComponent(0.65) : base).cgColor
                CATransaction.commit()
            }
        }

        private func updateSegmentGeometryAndAnimation(forceResetAnimation: Bool) {
            let width = bounds.width
            let height = bounds.height > 0 ? bounds.height : barHeight
            let fraction = reduceMotion ? Self.reducedFraction : Self.segmentFraction
            let segmentWidth = max(0, width * fraction)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            segmentLayer.frame = CGRect(x: 0, y: 0, width: segmentWidth, height: height)
            segmentLayer.cornerRadius = height / 2
            CATransaction.commit()

            let travel = max(0, width - segmentWidth)
            guard shouldAnimate, travel > 0 else {
                segmentLayer.removeAnimation(forKey: Self.sweepAnimationKey)
                animatedWidth = nil
                return
            }

            if forceResetAnimation || animatedWidth != width || segmentLayer.animation(forKey: Self.sweepAnimationKey) == nil {
                segmentLayer.removeAnimation(forKey: Self.sweepAnimationKey)
                let animation = CABasicAnimation(keyPath: "position.x")
                animation.fromValue = segmentWidth / 2
                animation.toValue = segmentWidth / 2 + travel
                animation.duration = Self.halfCycleDuration
                animation.autoreverses = true
                animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                animation.repeatCount = .infinity
                animation.isRemovedOnCompletion = false
                segmentLayer.add(animation, forKey: Self.sweepAnimationKey)
                animatedWidth = width
            }
        }
    }
#else
    /// Knight-Rider scanner: a 30%-width blue segment animating from the left
    /// edge to the right edge and back, autoreversing forever. On iOS, all active
    /// bars share one fixed-epoch `TimelineView` schedule and draw inside `Canvas`
    /// without mutating SwiftUI layout per tick, pausing when the scene is inactive.
    private struct ScannerBar: View {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.scenePhase) private var scenePhase
        let width: CGFloat
        let height: CGFloat

        private static let timelineEpoch = Date(timeIntervalSinceReferenceDate: 0)
        private static let segmentFraction: CGFloat = 0.30
        private static let cycleDuration = 1.6
        private static let refreshInterval: TimeInterval = 1 / 12

        var body: some View {
            if reduceMotion || scenePhase != .active {
                Capsule()
                    .fill(.blue.opacity(reduceMotion ? 0.65 : 1))
                    .frame(width: width * (reduceMotion ? 0.45 : Self.segmentFraction), height: height)
            } else {
                TimelineView(.periodic(from: Self.timelineEpoch, by: Self.refreshInterval)) { context in
                    let segmentWidth = width * Self.segmentFraction
                    let travel = max(0, width - segmentWidth)
                    let phase = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: Self.cycleDuration) / Self.cycleDuration
                    let linear = phase < 0.5 ? phase * 2 : (1 - phase) * 2
                    let eased = linear * linear * (3 - 2 * linear)
                    let x = travel * eased

                    Canvas { gc, size in
                        let rect = CGRect(x: x, y: 0, width: segmentWidth, height: size.height)
                        let path = Path(roundedRect: rect, cornerRadius: size.height / 2)
                        gc.fill(path, with: .color(.blue))
                    }
                    .frame(width: width, height: height)
                }
            }
        }
    }
#endif
