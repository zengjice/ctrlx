import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

struct RoomDirectoryBrowseStateTests {
    private func query(host: String = "office", path: String = "~/", retry: Int = 0) -> RoomDirectoryBrowseState.Query {
        .init(hostID: host, path: path, includeHidden: false, unavailableReason: nil, retry: retry)
    }
    private let result = RoomDirectoryListing(directory: "/Users/office", parentDirectory: "/Users", isExactDirectory: true, entries: [])

    @Test("Late results and errors cannot overwrite a newer path or Host")
    func outdatedReplies() {
        var state = RoomDirectoryBrowseState()
        let old = state.begin(query())
        let new = state.begin(query(host: "home", path: "~/Projects/"))
        state.finish(old, listing: result)
        state.fail(old, message: "Old connection failed")
        #expect(state.listing == nil)
        #expect(state.error == nil)
        #expect(state.isLoading)
        state.finish(new, listing: result)
        #expect(state.listing == result)
        #expect(!state.isLoading)
    }

    @Test("A → B → A and retry have distinct request ownership")
    func samePathAgain() {
        var state = RoomDirectoryBrowseState()
        let first = state.begin(query())
        _ = state.begin(query(path: "~/Projects/"))
        let last = state.begin(query())
        state.finish(first, listing: result)
        #expect(state.listing == nil)
        state.finish(last, listing: result)
        #expect(state.listing != nil)
        let retry = state.begin(query(retry: 1))
        #expect(state.listing == nil)
        state.fail(last, message: "Late failure")
        #expect(state.error == nil)
        state.fail(retry, message: "Permission denied")
        #expect(state.error == "Permission denied")
        #expect(!state.isLoading)
    }

    @Test("Only free-form path edits debounce; opens, navigation, Refresh, hidden toggles, and Host changes load immediately")
    func debouncePolicy() {
        let initial = query(path: "~/")
        #expect(!RoomDirectoryBrowseState.shouldDebounce(previous: nil, next: initial, immediatePath: nil))

        // Typing into the text field debounces.
        let typed = query(path: "~/Pro")
        #expect(RoomDirectoryBrowseState.shouldDebounce(previous: initial, next: typed, immediatePath: nil))

        // Explicit navigation (folder click, Up, Home, created folder) loads immediately.
        let navigated = query(path: "~/Projects/")
        #expect(!RoomDirectoryBrowseState.shouldDebounce(previous: initial, next: navigated, immediatePath: "~/Projects/"))

        // If typing changed the path before the task ran, stale immediatePath still debounces.
        #expect(RoomDirectoryBrowseState.shouldDebounce(previous: initial, next: typed, immediatePath: "~/Projects/"))

        // Refresh, hidden toggle, Host switch, and reconnect load immediately.
        #expect(!RoomDirectoryBrowseState.shouldDebounce(previous: initial, next: query(path: "~/", retry: 1), immediatePath: nil))
        let hidden = RoomDirectoryBrowseState.Query(hostID: "office", path: "~/", includeHidden: true, unavailableReason: nil, retry: 0)
        #expect(!RoomDirectoryBrowseState.shouldDebounce(previous: initial, next: hidden, immediatePath: nil))
        #expect(!RoomDirectoryBrowseState.shouldDebounce(previous: initial, next: query(host: "home", path: "~/"), immediatePath: nil))
        let offline = RoomDirectoryBrowseState.Query(hostID: "office", path: "~/", includeHidden: false, unavailableReason: "Host is offline", retry: 0)
        #expect(!RoomDirectoryBrowseState.shouldDebounce(previous: offline, next: initial, immediatePath: nil))
    }
}

@MainActor
struct SessionDirectoryCapabilityTests {
    @Test("Capabilities are isolated by Host and removed on downgrade/disconnect")
    func hostCapabilities() {
        let store = RoomStore()
        store.handleStateUpdate(.init(pairId: "office", paneStates: [:], supportsDirectoryBrowsing: true))
        store.handleStateUpdate(.init(pairId: "home", paneStates: [:]))
        #expect(store.hostsSupportingDirectoryBrowsing == ["office"])
        store.handleStateUpdate(.init(pairId: "home", paneStates: [:], supportsDirectoryBrowsing: true))
        store.handleStateUpdate(.init(pairId: "office", paneStates: [:], supportsDirectoryBrowsing: false))
        #expect(store.hostsSupportingDirectoryBrowsing == ["home"])
        store.clearRooms(for: "home")
        #expect(store.hostsSupportingDirectoryBrowsing.isEmpty)
    }

    @Test("Offline sources fail without routing a request elsewhere")
    func offline() async {
        let source = RoomDirectorySource.remote(hostID: "office", connection: nil, supportsBrowsing: true)
        #expect(source.id == "office")
        #expect(source.unavailableReason?.contains("offline") == true)
        await #expect(throws: RoomDirectorySource.LookupError.self) {
            try await source.list(.init(path: "~/"))
        }
        await #expect(throws: RoomDirectorySource.LookupError.self) {
            try await source.create?(.init(parentDirectory: "/Host", name: "new"))
        }
    }

    @Test("Folder creation needs explicit capability and is cleared on downgrade/disconnect")
    func creationCapabilities() {
        let store = RoomStore()
        store.handleStateUpdate(.init(pairId: "office", paneStates: [:], supportsDirectoryBrowsing: true, supportsDirectoryCreation: true))
        store.handleStateUpdate(.init(pairId: "home", paneStates: [:], supportsDirectoryBrowsing: true))
        #expect(store.hostsSupportingDirectoryCreation == ["office"])
        store.handleStateUpdate(.init(pairId: "office", paneStates: [:], supportsDirectoryBrowsing: true))
        #expect(store.hostsSupportingDirectoryCreation.isEmpty)
        store.handleStateUpdate(.init(pairId: "home", paneStates: [:], supportsDirectoryCreation: true))
        store.clearRooms(for: "home")
        #expect(store.hostsSupportingDirectoryCreation.isEmpty)
        #expect(RoomDirectorySource.creationUnavailableReason(isConnected: true, supportsCreation: false)?.contains("Update") == true)
        #expect(RoomDirectorySource.creationUnavailableReason(isConnected: true, supportsCreation: true) == nil)
        #expect(RoomDirectorySource.creationUnavailableReason(isConnected: false, supportsCreation: true)?.contains("offline") == true)
    }
}
