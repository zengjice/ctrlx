public extension IOSRootTab {
    /// Single source of truth for hiding the root `Rooms` / `Workflows` tab bar:
    /// hidden only while the `Rooms` tab displays a pushed room workspace.
    static func hidesTabBar(
        selectedTab: IOSRootTab,
        roomsNavigationDepth: Int
    ) -> Bool {
        selectedTab == .rooms && roomsNavigationDepth > 0
    }
}
