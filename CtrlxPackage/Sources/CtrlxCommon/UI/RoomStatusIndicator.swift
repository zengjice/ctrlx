import CtrlxNetworking
import Foundation
import SwiftUI
#if os(macOS)
    import AppKit
    import QuartzCore
#endif

public extension AgentAttention {
    var symbol: Symbols {
        self == .question ? .questionmarkCircle : .bellBadgeFill
    }
}

public struct RoomStatusPresentation: Equatable, Sendable {
    enum Indicator: Equatable, Sendable {
        case attention(AgentAttention)
        case working
        case idle
    }

    let indicator: Indicator
    public let label: String

    public init?(agent: AgentSession?, cliState: CLIRoomState?, panes: some Sequence<PaneState>) {
        if let cliState {
            self = .init(cliState: cliState)
            return
        }
        guard let agent else { return nil }
        if AgentAttention(panes: panes) == .question {
            self.indicator = .attention(.question)
            self.label = AgentAttention.question.accessibilityLabel
            return
        }
        if let attention = AgentAttention(session: agent) {
            self.indicator = .attention(attention)
        } else {
            self.indicator = agent.isWorking ? .working : .idle
        }
        self.label = agent.statusLabel
    }

    public init(cliState: CLIRoomState) {
        switch cliState {
        case .working: self.indicator = .working
        case .idle: self.indicator = .idle
        case .waiting: self.indicator = .attention(.other)
        }
        self.label = cliState.statusLabel
    }
}

public struct RoomStatusIndicator: View {
    private let status: RoomStatusPresentation

    public init(status: RoomStatusPresentation) {
        self.status = status
    }

    public var body: some View {
        Group {
            switch status.indicator {
            case let .attention(attention):
                attention.symbol.image
                    .foregroundStyle(.orange)
            case .working:
                WorkingSpinner()
            case .idle:
                Symbols.sparkles.image
                    .foregroundStyle(.secondary)
            }
        }
        .contentTransition(.symbolEffect(.replace))
        .accessibilityLabel(status.label)
    }
}

private struct WorkingSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption) private var diameter: CGFloat = 12

    #if !os(macOS)
        @Environment(\.scenePhase) private var scenePhase
        private static let timelineEpoch = Date(timeIntervalSinceReferenceDate: 0)
        private static let refreshInterval: TimeInterval = 1 / 12
        private static let cycleDuration: TimeInterval = 1
    #endif

    var body: some View {
        let size = min(max(diameter, 12), 20)
        #if os(macOS)
            MacWorkingSpinnerRepresentable(size: size, reduceMotion: reduceMotion)
                .frame(width: size, height: size)
                .allowsHitTesting(false)
        #else
            Group {
                if reduceMotion || scenePhase != .active {
                    staticSpinnerCanvas(phase: 0)
                } else {
                    TimelineView(.periodic(from: Self.timelineEpoch, by: Self.refreshInterval)) { context in
                        let phase = context.date.timeIntervalSinceReferenceDate
                            .truncatingRemainder(dividingBy: Self.cycleDuration)
                            / Self.cycleDuration
                        staticSpinnerCanvas(phase: phase)
                    }
                }
            }
            .frame(width: size, height: size)
            .allowsHitTesting(false)
        #endif
    }

    #if !os(macOS)
        private func staticSpinnerCanvas(phase: Double) -> some View {
            Canvas { context, canvasSize in
                let lineWidth: CGFloat = 1.5
                let radius = max(1, min(canvasSize.width, canvasSize.height) / 2 - lineWidth / 2)
                let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
                let startAngle = Angle.degrees((phase + 0.12) * 360)
                let endAngle = Angle.degrees((phase + 0.82) * 360)
                var path = Path()
                path.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
                context.stroke(
                    path,
                    with: .style(.secondary),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
            }
        }
    #endif
}

#if os(macOS)
    private struct MacWorkingSpinnerRepresentable: NSViewRepresentable {
        let size: CGFloat
        let reduceMotion: Bool

        func makeNSView(context: Context) -> MacWorkingSpinnerNSView {
            return MacWorkingSpinnerNSView(size: size, reduceMotion: reduceMotion)
        }

        func updateNSView(_ view: MacWorkingSpinnerNSView, context: Context) {
            view.configure(size: size, reduceMotion: reduceMotion)
        }

        static func dismantleNSView(_ view: MacWorkingSpinnerNSView, coordinator: ()) {
            view.tearDown()
        }
    }

    /// GPU-composited CoreAnimation spinner for macOS rows/tabs so active working
    /// indicators never schedule periodic SwiftUI `ViewGraph` updates.
    @MainActor
    final package class MacWorkingSpinnerNSView: NSView {
        private static let rotationAnimationKey = "ctrlx.workingSpinner.rotation"
        private static let cycleDuration: CFTimeInterval = 1
        private static let lineWidth: CGFloat = 1.5

        private let arcLayer = CAShapeLayer()
        private let visibilityObserver = MacWindowVisibilityObserver()
        private var spinnerSize: CGFloat
        private var reduceMotion: Bool
        private var lastAppliedBounds: CGRect = .zero

        /// Test seam allowing deterministic occlusion checks without WindowServer.
        package var isWindowVisible: @MainActor (NSWindow) -> Bool = MacWindowVisibilityObserver.isWindowVisible

        package var isAnimating: Bool {
            arcLayer.animation(forKey: Self.rotationAnimationKey) != nil
        }

        package init(size: CGFloat, reduceMotion: Bool) {
            self.spinnerSize = size
            self.reduceMotion = reduceMotion
            super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
            wantsLayer = true
            arcLayer.fillColor = nil
            arcLayer.lineWidth = Self.lineWidth
            arcLayer.lineCap = .round
            arcLayer.strokeStart = 0.12
            arcLayer.strokeEnd = 0.82
            layer?.addSublayer(arcLayer)
            updateStrokeColor()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        package override var intrinsicContentSize: NSSize {
            NSSize(width: spinnerSize, height: spinnerSize)
        }

        package override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        package override func isAccessibilityElement() -> Bool {
            false
        }

        package func configure(size: CGFloat, reduceMotion: Bool) {
            let sizeChanged = spinnerSize != size
            let motionChanged = self.reduceMotion != reduceMotion
            spinnerSize = size
            self.reduceMotion = reduceMotion
            if sizeChanged {
                invalidateIntrinsicContentSize()
                needsLayout = true
            }
            if sizeChanged || motionChanged {
                updateAnimationState()
            }
        }

        package func tearDown() {
            visibilityObserver.stop()
            arcLayer.removeAnimation(forKey: Self.rotationAnimationKey)
        }

        package override func layout() {
            super.layout()
            guard bounds != lastAppliedBounds else { return }
            lastAppliedBounds = bounds
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            arcLayer.frame = bounds
            let side = min(bounds.width, bounds.height)
            let radius = max(1, (side - Self.lineWidth) / 2)
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let path = CGMutablePath()
            // Clockwise in standard bottom-left AppKit coordinates matches SwiftUI `.trim`.
            path.addArc(center: center, radius: radius, startAngle: 0, endAngle: -.pi * 2, clockwise: true)
            arcLayer.path = path
            CATransaction.commit()
        }

        package override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateStrokeColor()
        }

        package override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            visibilityObserver.observe(window: window) { [weak self] in
                self?.updateAnimationState()
            }
            updateStrokeColor()
            updateAnimationState()
        }

        package override func viewDidHide() {
            super.viewDidHide()
            updateAnimationState()
        }

        package override func viewDidUnhide() {
            super.viewDidUnhide()
            updateAnimationState()
        }

        package func refreshVisibility() {
            updateAnimationState()
        }

        private var shouldAnimate: Bool {
            guard !reduceMotion, !isHiddenOrHasHiddenAncestor, let window else { return false }
            return isWindowVisible(window)
        }

        private func updateStrokeColor() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                arcLayer.strokeColor = NSColor.secondaryLabelColor.cgColor
                CATransaction.commit()
            }
        }

        private func updateAnimationState() {
            if shouldAnimate {
                if arcLayer.animation(forKey: Self.rotationAnimationKey) == nil {
                    let animation = CABasicAnimation(keyPath: "transform.rotation.z")
                    animation.fromValue = 0
                    animation.toValue = -Double.pi * 2
                    animation.duration = Self.cycleDuration
                    animation.repeatCount = .infinity
                    animation.isRemovedOnCompletion = false
                    arcLayer.add(animation, forKey: Self.rotationAnimationKey)
                }
            } else {
                arcLayer.removeAnimation(forKey: Self.rotationAnimationKey)
            }
        }
    }
#endif
