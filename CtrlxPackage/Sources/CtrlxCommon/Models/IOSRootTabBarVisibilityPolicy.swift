public extension IOSRootTab {
    /// Single source of truth for hiding the root `Rooms` / `Workflows` tab bar:
    /// hidden while `Rooms` displays a pushed workspace.
    static func hidesTabBar(
        selectedTab: IOSRootTab,
        roomsNavigationDepth: Int
    ) -> Bool {
        selectedTab == .rooms && roomsNavigationDepth > 0
    }
}
