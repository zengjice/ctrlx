import CtrlxCommon
import Testing

@Suite("iOS root tab bar visibility policy")
struct IOSRootTabBarVisibilityPolicyTests {
    @Test("Hides root tab bar only when Rooms tab has pushed navigation depth")
    func hidesOnlyForPushedRoomsTab() {
        #expect(!IOSRootTab.hidesTabBar(selectedTab: .rooms, roomsNavigationDepth: 0))
        #expect(IOSRootTab.hidesTabBar(selectedTab: .rooms, roomsNavigationDepth: 1))
        #expect(IOSRootTab.hidesTabBar(selectedTab: .rooms, roomsNavigationDepth: 2))
        #expect(!IOSRootTab.hidesTabBar(selectedTab: .workflows, roomsNavigationDepth: 0))
        #expect(!IOSRootTab.hidesTabBar(selectedTab: .workflows, roomsNavigationDepth: 1))
        #expect(!IOSRootTab.hidesTabBar(selectedTab: .workflows, roomsNavigationDepth: 2))
    }
}
