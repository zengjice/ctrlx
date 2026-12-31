#if os(macOS)
    @testable import CtrlxCore
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows
    @testable import CtrlxServerRuntime
    @testable import CtrlxServerFeature

    @Suite("Sidebar session selection")
    struct SidebarRoomSelectionTests {
        @Test("Identical names on different Hosts are distinct selection targets")
        func hostScopedNames() {
            let selections: Set<SidebarRoomSelection> = [
                .local(sessionName: "codex"),
                .remote(hostID: "office", sessionName: "codex"),
                .remote(hostID: "home", sessionName: "codex"),
                .remote(hostID: "office", sessionName: "terminal"),
            ]
            #expect(selections.count == 4)
            #expect(selections.contains(.remote(hostID: "office", sessionName: "codex")))
        }
    }
#endif
