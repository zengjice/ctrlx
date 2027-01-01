import CtrlxCommon
import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing

@MainActor
struct ResourceKindTabStyleAndSnapshotTests {
    @Test("PaneTabGroupStyle provides distinct symbols and colors for Files, Browser, and Simulator")
    func resourceKindStyles() {
        #expect(PaneTabGroupStyle.symbol(for: .files) == .folder)
        #expect(PaneTabGroupStyle.symbol(for: .browser) == .globe)
        #expect(PaneTabGroupStyle.symbol(for: .simulator) == .iphone)
        #expect(PaneTabGroupStyle.color(for: .files) != PaneTabGroupStyle.color(for: .browser))
        #expect(PaneTabGroupStyle.color(for: .browser) != PaneTabGroupStyle.color(for: .simulator))
    }

    @Test("FileBrowserTab preserves sourceRoomID from HostFileTab and across snapshot round-trip")
    func fileBrowserTabSourceRoomIDRoundTrip() throws {
        let roomID = UUID()
        let hostTab = HostFileTab(sessionName: "main", initialDirectory: "/tmp", resourceSessionID: UUID(), sourceRoomID: roomID)
        let tab = FileBrowserTab(hostTab: hostTab)
        #expect(tab.sourceRoomID == roomID)

        let snap = try #require(tab.snapshot)
        #expect(snap.sourceRoomID == roomID)
        let encoded = try JSONEncoder().encode(snap)
        let decoded = try JSONDecoder().decode(FileBrowserTabSnapshot.self, from: encoded)
        #expect(decoded.sourceRoomID == roomID)

        let restored = FileBrowserTab(snapshot: decoded)
        #expect(restored.sourceRoomID == roomID)
    }
}
