public extension IOSRootTab {
    /// Single source of truth for hiding the root `Rooms` / `Projects` / `Workflows` tab bar:
    /// hidden while `Rooms` or `Projects` displays a pushed workspace.
    static func hidesTabBar(
        selectedTab: IOSRootTab,
        roomsNavigationDepth: Int,
        projectsNavigationDepth: Int = 0
    ) -> Bool {
        (selectedTab == .rooms && roomsNavigationDepth > 0)
            || (selectedTab == .projects && projectsNavigationDepth > 0)
    }
}
