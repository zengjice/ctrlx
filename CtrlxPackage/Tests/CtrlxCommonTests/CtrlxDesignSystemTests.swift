import CoreGraphics
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

@Suite("CtrlX Design System")
struct CtrlxDesignSystemTests {
    // MARK: - Brand Copper WCAG AA Contrast

    @Test("All warm copper foreground and fill pairs meet WCAG AA (>= 4.5:1)")
    func warmCopperContrastMeetsWCAGAA() {
        let white = CtrlxSRGB(hex: 0xFFFFFF)
        let lightGrouped = CtrlxSRGB(hex: 0xF2F2F7)
        let darkSurface = CtrlxSRGB(hex: 0x1C1C1E)
        let darkElevated = CtrlxSRGB(hex: 0x2C2C2E)

        // Light foreground copper on white & grouped background
        #expect(CtrlxColors.copperLight.contrastRatio(against: white) >= 4.5)
        #expect(CtrlxColors.copperLight.contrastRatio(against: lightGrouped) >= 4.5)
        #expect(CtrlxColors.copperLightHighContrast.contrastRatio(against: white) >= 7)
        #expect(CtrlxColors.copperLightHighContrast.contrastRatio(against: lightGrouped) >= 7)

        // Dark foreground copper on dark surfaces
        #expect(CtrlxColors.copperDark.contrastRatio(against: darkSurface) >= 4.5)
        #expect(CtrlxColors.copperDark.contrastRatio(against: darkElevated) >= 4.5)
        #expect(CtrlxColors.copperDarkHighContrast.contrastRatio(against: darkSurface) >= 7)
        #expect(CtrlxColors.copperDarkHighContrast.contrastRatio(against: darkElevated) >= 7)

        // Button fill tokens paired with white glyphs
        #expect(CtrlxColors.copperFillToken(isDark: false, highContrast: false).contrastRatio(against: white) >= 4.5)
        #expect(CtrlxColors.copperFillToken(isDark: false, highContrast: true).contrastRatio(against: white) >= 7)
        #expect(CtrlxColors.copperFillToken(isDark: true, highContrast: false).contrastRatio(against: white) >= 4.5)
        #expect(CtrlxColors.copperFillToken(isDark: true, highContrast: true).contrastRatio(against: white) >= 4.5)
    }

    @Test("Quota tint thresholds classify critical, caution, and healthy consistently")
    func quotaTintThresholds() {
        #expect(CtrlxColors.quotaTint(remainingPercent: 0) == .red)
        #expect(CtrlxColors.quotaTint(remainingPercent: 10) == .red)
        #expect(CtrlxColors.quotaTint(remainingPercent: 10.1) == .orange)
        #expect(CtrlxColors.quotaTint(remainingPercent: 20) == .orange)
        #expect(CtrlxColors.quotaTint(remainingPercent: 20.1) == .green)
        #expect(CtrlxColors.quotaTint(remainingPercent: 100) == .green)
    }

    // MARK: - Fluid Physics

    @Test("Velocity projection matches exponential decay and guards non-finite or invalid rates")
    func velocityProjection() {
        let projected = FluidPhysics.project(velocity: 1_000, decelerationRate: FluidPhysics.snappyDecelerationRate)
        // (1000 / 1000) * 0.992 / 0.008 == 124
        #expect(abs(projected - 124) < 0.01)
        #expect(FluidPhysics.project(velocity: -1_000, decelerationRate: FluidPhysics.snappyDecelerationRate) < -120)
        #expect(FluidPhysics.project(velocity: .nan) == 0)
        #expect(FluidPhysics.project(velocity: .infinity) == 0)
        #expect(FluidPhysics.project(velocity: 500, decelerationRate: 1) == 0)
        #expect(FluidPhysics.project(velocity: 500, decelerationRate: 0) == 0)
    }

    @Test("Rubber-banding is symmetric, monotonic, and strictly diminishing past the edge")
    func rubberbandProperties() {
        let dimension: CGFloat = 200
        let small = FluidPhysics.rubberband(overshoot: 20, dimension: dimension)
        let medium = FluidPhysics.rubberband(overshoot: 100, dimension: dimension)
        let large = FluidPhysics.rubberband(overshoot: 500, dimension: dimension)

        #expect(small > 0 && small < 20)
        #expect(medium > small && medium < 100)
        #expect(large > medium && large < dimension)
        // Diminishing marginal gain
        let slope1 = small / 20
        let slope2 = (large - medium) / 400
        #expect(slope2 < slope1)
        // Odd symmetry
        #expect(abs(FluidPhysics.rubberband(overshoot: -100, dimension: dimension) + medium) < 0.001)
        // Invalid bounds degrade safely
        #expect(FluidPhysics.rubberband(overshoot: 50, dimension: 0) == 0)
        #expect(FluidPhysics.rubberband(overshoot: .nan, dimension: dimension) == 0)
    }

    @Test("Relative velocity normalizes and clamps safely near zero remaining distance")
    func relativeVelocityClamping() {
        #expect(abs(FluidPhysics.relativeVelocity(gestureVelocity: 600, remainingDistance: 200) - 3) < 0.001)
        #expect(FluidPhysics.relativeVelocity(gestureVelocity: 50_000, remainingDistance: 10, maxMagnitude: 18) == 18)
        #expect(FluidPhysics.relativeVelocity(gestureVelocity: -50_000, remainingDistance: 10, maxMagnitude: 18) == -18)
        #expect(FluidPhysics.relativeVelocity(gestureVelocity: 500, remainingDistance: 0.2) == 0)
        #expect(FluidPhysics.relativeVelocity(gestureVelocity: .nan, remainingDistance: 100) == 0)
    }

    @Test("Projected direction commits fast flicks, honors slow drags, and cancels mid-drag reversals")
    func projectedDirectionCases() {
        // Fast flick below distance threshold commits
        #expect(FluidPhysics.projectedDirection(offset: -20, velocity: -600, commitDistance: 64) == -1)
        #expect(FluidPhysics.projectedDirection(offset: 20, velocity: 600, commitDistance: 64) == 1)
        // Slow drag past threshold commits even at zero release velocity
        #expect(FluidPhysics.projectedDirection(offset: -64, velocity: 0, commitDistance: 64) == -1)
        #expect(FluidPhysics.projectedDirection(offset: 64, velocity: 0, commitDistance: 64) == 1)
        // Slow drag short of threshold snaps back
        #expect(FluidPhysics.projectedDirection(offset: -40, velocity: 0, commitDistance: 64) == 0)
        // Drag past threshold reversed at release cancels cleanly
        #expect(FluidPhysics.projectedDirection(offset: 70, velocity: -800, commitDistance: 64) == 0)
        #expect(FluidPhysics.projectedDirection(offset: -70, velocity: 800, commitDistance: 64) == 0)
    }

    @Test("Preview offset tracks 1:1 with target up to maxFreeShift and rubber-bands at boundaries")
    func previewOffsetResistance() {
        // 1:1 tracking inside free shift when a target exists
        #expect(FluidPhysics.previewOffset(translation: 40, hasTargetInDirection: true, dimension: 400, maxFreeShift: 48) == 40)
        #expect(FluidPhysics.previewOffset(translation: -40, hasTargetInDirection: true, dimension: 400, maxFreeShift: 48) == -40)
        // Smooth damping past maxFreeShift
        let withTarget = FluidPhysics.previewOffset(translation: 80, hasTargetInDirection: true, dimension: 400, maxFreeShift: 48)
        let withoutTarget = FluidPhysics.previewOffset(translation: 80, hasTargetInDirection: false, dimension: 400, maxFreeShift: 48)
        #expect(withTarget > 48 && withTarget < 80)
        #expect(withTarget > withoutTarget)
        #expect(withoutTarget > 0 && withoutTarget < 40)
    }

    // MARK: - Surface Material & Reduce Motion Matrix

    @Test("Surface appearance adapts across Liquid Glass, Material fallback, Reduce Transparency, and High Contrast")
    func surfaceAppearanceMatrix() {
        let glassPanel = CtrlxSurfaceAppearance.resolve(
            role: .floatingPanel,
            supportsLiquidGlass: true,
            reduceTransparency: false,
            highContrast: false
        )
        #expect(glassPanel.backing == .liquidGlass)
        #expect(!glassPanel.hasShadow)

        let fallbackPanel = CtrlxSurfaceAppearance.resolve(
            role: .floatingPanel,
            supportsLiquidGlass: false,
            reduceTransparency: false,
            highContrast: false
        )
        #expect(fallbackPanel.backing == .thinMaterial)
        #expect(fallbackPanel.hasShadow)

        let reducedPanel = CtrlxSurfaceAppearance.resolve(
            role: .floatingPanel,
            supportsLiquidGlass: true,
            reduceTransparency: true,
            highContrast: false
        )
        #expect(reducedPanel.backing == .solid)
        #expect(reducedPanel.borderLineWidth >= 1)

        let highContrastBanner = CtrlxSurfaceAppearance.resolve(
            role: .banner,
            supportsLiquidGlass: true,
            reduceTransparency: false,
            highContrast: true
        )
        let standardBanner = CtrlxSurfaceAppearance.resolve(
            role: .banner,
            supportsLiquidGlass: true,
            reduceTransparency: false,
            highContrast: false
        )
        #expect(highContrastBanner.borderLineWidth > standardBanner.borderLineWidth)

        let chromeBar = CtrlxSurfaceAppearance.resolve(
            role: .chromeBar,
            supportsLiquidGlass: true,
            reduceTransparency: false,
            highContrast: false
        )
        #expect(chromeBar.backing == .barMaterial)
        #expect(!chromeBar.hasShadow)
    }

    @Test("Motion helpers degrade cleanly under Reduce Motion")
    func motionReduceMotionDegradation() {
        #expect(CtrlxMotion.optionalAnimation(.standard, reduceMotion: false, skipWhenReduced: true) != nil)
        #expect(CtrlxMotion.optionalAnimation(.standard, reduceMotion: true, skipWhenReduced: true) == nil)
        #expect(CtrlxMotion.optionalAnimation(.standard, reduceMotion: true, skipWhenReduced: false) != nil)
    }
}
