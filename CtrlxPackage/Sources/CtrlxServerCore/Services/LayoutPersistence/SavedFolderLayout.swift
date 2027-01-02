#if os(macOS)
    import CtrlxCore
    import Foundation

    /// A logical, serializable snapshot of a session's workbench layout — the
    /// open file tabs, open browser tabs, the split-view arrangement, and the
    /// file-tree chrome. Persisted per folder so a session can restore its
    /// layout across app restarts (see `docs/folder-layout-persistence-plan.md`).
    ///
    /// "Logical" because it cannot store the live runtime types verbatim:
    /// `TabDragPayload.window(String)` references a tmux window id that is
    /// session-name-scoped, and `BrowserTabState` wraps a `WKWebView` that can't
    /// be serialized. File/browser tab UUIDs *are* preserved (a freshly restored
    /// session has no tabs to collide with), so only window references need to be
    /// re-mapped — by tmux window *index* — at restore time.
    package struct SavedFolderLayout: Codable, Sendable, Equatable {
        /// Reserved for a future wire-format change; informational for now. It is
        /// deliberately **not** gated on load — a structurally-decodable record is
        /// applied regardless of version, so an additive change doesn't discard a
        /// user's layout. Only an outright decode failure falls back to empty.
        package var schemaVersion: Int

        package var fileTabs: [SavedFileTab]
        package var browserTabs: [SavedBrowserTab]

        /// Unified tab-strip ordering, as logical references.
        package var tabOrder: [SavedTabRef]
        /// Order only: never recreates transient Host pages or devices.
        package var linkedTabOrder: [PaneLinkedTabID]?
        package var ordersTabGroups: Bool?
        /// Tab-strip entries that were moved to the right split pane.
        package var rightSide: [SavedTabRef]
        /// Active tab in the left pane (`nil` → file tree / terminal).
        package var selectedLeft: SavedTabRef?
        /// Active tab in the right pane.
        package var selectedRight: SavedTabRef?
        /// Shared terminal selection while the Host is showing a private tab on the right.
        package var selectedRightTerminalIndex: Int?
        /// Terminal shown on the Host's right beside a private resource.
        package var localRightTerminalIndex: Int?
        /// Left-pane width fraction, clamped to `SplitLayout.minRatio…maxRatio`.
        package var splitRatio: CGFloat

        /// File-tree chrome (sidebar width + expanded folders). `nil` when no
        /// file browser was materialized for the session.
        package var fileTree: SavedFileTree?

        package static let currentSchemaVersion = 1

        package init(
            schemaVersion: Int = SavedFolderLayout.currentSchemaVersion,
            fileTabs: [SavedFileTab] = [],
            browserTabs: [SavedBrowserTab] = [],
            tabOrder: [SavedTabRef] = [],
            linkedTabOrder: [PaneLinkedTabID]? = nil,
            ordersTabGroups: Bool? = nil,
            rightSide: [SavedTabRef] = [],
            selectedLeft: SavedTabRef? = nil,
            selectedRight: SavedTabRef? = nil,
            selectedRightTerminalIndex: Int? = nil,
            localRightTerminalIndex: Int? = nil,
            splitRatio: CGFloat = 0.5,
            fileTree: SavedFileTree? = nil
        ) {
            self.schemaVersion = schemaVersion
            self.fileTabs = fileTabs
            self.browserTabs = browserTabs
            self.tabOrder = tabOrder
            self.linkedTabOrder = linkedTabOrder
            self.ordersTabGroups = ordersTabGroups
            self.rightSide = rightSide
            self.selectedLeft = selectedLeft
            self.selectedRight = selectedRight
            self.selectedRightTerminalIndex = selectedRightTerminalIndex
            self.localRightTerminalIndex = localRightTerminalIndex
            self.splitRatio = splitRatio
            self.fileTree = fileTree
        }

        /// True when there's nothing worth persisting or restoring. Used to avoid
        /// writing empty records and to short-circuit seeding.
        package var isEmpty: Bool {
            fileTabs.isEmpty && browserTabs.isEmpty && tabOrder.isEmpty && rightSide.isEmpty && (linkedTabOrder?.isEmpty ?? true)
        }

        package func isSameWorkbench(as other: Self) -> Bool {
            guard Set(rightSide) == Set(other.rightSide) else { return false }
            var layout = self
            layout.rightSide = other.rightSide
            return layout == other
        }
    }

    /// An open file tab. `id` is preserved across restore so `SavedTabRef.file`
    /// references stay valid in the rebuilt session.
    package struct SavedFileTab: Codable, Sendable, Equatable, Hashable {
        package var id: UUID
        package var path: String
        package var directoryPath: String
        package var browser: FileBrowserTabSnapshot? = nil
        package var sourcePaneID: String?
        package var sourcePaneUUID: UUID?
        package var sourceRoomID: UUID?

        package init(
            id: UUID,
            path: String,
            directoryPath: String,
            browser: FileBrowserTabSnapshot? = nil,
            sourcePaneID: String? = nil,
            sourcePaneUUID: UUID? = nil,
            sourceRoomID: UUID? = nil
        ) {
            self.id = id
            self.path = path
            self.directoryPath = directoryPath
            self.browser = browser
            self.sourcePaneID = sourcePaneID
            self.sourcePaneUUID = sourcePaneUUID
            self.sourceRoomID = sourceRoomID
        }
    }

    /// An open browser tab. The live `WKWebView` is not stored — it is recreated
    /// from `url` at restore time. `id`/`parentId` are preserved so tab
    /// relationships and `SavedTabRef.browser` references survive.
    package struct SavedBrowserTab: Codable, Sendable, Equatable, Hashable {
        package var id: UUID
        package var url: URL
        package var displayTitle: String?
        package var parentId: UUID?
        package var sourceRoomID: UUID?

        package init(
            id: UUID,
            url: URL,
            displayTitle: String? = nil,
            parentId: UUID? = nil,
            sourceRoomID: UUID? = nil
        ) {
            self.id = id
            self.url = url
            self.displayTitle = displayTitle
            self.parentId = parentId
            self.sourceRoomID = sourceRoomID
        }
    }

    /// File-tree chrome worth restoring. Scroll offsets and the search query are
    /// deliberately excluded — too ephemeral to be useful across restarts.
    package struct SavedFileTree: Codable, Sendable, Equatable {
        package var sidebarWidth: CGFloat
        package var expandedPaths: [String]

        package init(sidebarWidth: CGFloat, expandedPaths: [String] = []) {
            self.sidebarWidth = sidebarWidth
            self.expandedPaths = expandedPaths
        }
    }

    /// A logical reference to one tab-strip entry, decoupled from the runtime
    /// `TabDragPayload` so the persisted format doesn't depend on a UI enum's
    /// synthesized `Codable` shape.
    ///
    /// - `.window(index:)` is best-effort: it re-maps to whatever tmux window
    ///   occupies that index in the restored session, and is dropped if no such
    ///   window exists (terminal windows are live tmux state, not restorable).
    /// - `.file`/`.browser` reference a `SavedFileTab`/`SavedBrowserTab` by its
    ///   preserved `id`.
    package enum SavedTabRef: Codable, Sendable, Equatable, Hashable {
        case window(index: Int)
        case fileExplorer
        case git
        case file(id: UUID)
        case browser(id: UUID)

        package var isWindow: Bool {
            windowIndex != nil
        }

        package var windowIndex: Int? {
            guard case let .window(index) = self else { return nil }
            return index
        }
    }
#endif
