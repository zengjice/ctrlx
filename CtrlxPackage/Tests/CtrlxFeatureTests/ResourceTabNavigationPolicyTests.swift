import Foundation
import Testing
@testable import CtrlxFeature

struct ResourceTabNavigationPolicyTests {
    @Test(arguments: [-1.0, 1.0])
    func horizontalNavigationUsesExistingDirectionAndThreshold(sign: Double) {
        let action: ResourceTabNavigationPolicy.Action = sign < 0 ? .next : .previous
        #expect(ResourceTabNavigationPolicy.start(translation: CGPoint(x: sign * 20, y: 1)) == action)
        #expect(!ResourceTabNavigationPolicy.completes(translation: CGPoint(x: sign * 63, y: 0), action: action))
        #expect(ResourceTabNavigationPolicy.completes(translation: CGPoint(x: sign * 64, y: 0), action: action))
        #expect(!ResourceTabNavigationPolicy.completes(translation: CGPoint(x: sign * -80, y: 0), action: action))
        #expect(!ResourceTabNavigationPolicy.completes(translation: CGPoint(x: 0, y: -80), action: action))
    }

    @Test
    func allResourceTabsOfferUpwardNavigation() {
        #expect(ResourceTabNavigationPolicy.start(translation: CGPoint(x: 1, y: -20)) == .tabs)
        #expect(!ResourceTabNavigationPolicy.completes(translation: CGPoint(x: 1, y: -31), action: .tabs))
        #expect(ResourceTabNavigationPolicy.completes(translation: CGPoint(x: 1, y: -32), action: .tabs))
        #expect(!ResourceTabNavigationPolicy.completes(translation: CGPoint(x: 1, y: 80), action: .tabs))
    }

    @Test(arguments: [CGPoint.zero, CGPoint(x: 20, y: 20), CGPoint(x: 1, y: 80)])
    func ambiguousAndDownwardGesturesDoNothing(translation: CGPoint) {
        #expect(ResourceTabNavigationPolicy.start(translation: translation) == nil)
    }

    @Test("Quick flicks commit horizontal and upward resource-tab navigation")
    func velocityProjectedNavigation() {
        #expect(ResourceTabNavigationPolicy.completes(
            translation: CGPoint(x: -24, y: 2),
            velocity: CGPoint(x: -600, y: 0),
            action: .next
        ))
        #expect(ResourceTabNavigationPolicy.completes(
            translation: CGPoint(x: 24, y: 2),
            velocity: CGPoint(x: 600, y: 0),
            action: .previous
        ))
        #expect(ResourceTabNavigationPolicy.completes(
            translation: CGPoint(x: 1, y: -14),
            velocity: CGPoint(x: 0, y: -500),
            action: .tabs
        ))
    }
}
