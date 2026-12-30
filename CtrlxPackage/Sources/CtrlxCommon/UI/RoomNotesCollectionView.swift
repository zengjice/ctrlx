#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import SwiftUI

    /// Reusable AppKit grid backing the macOS Room Notes list.
    /// Avoids SwiftUI `LazyVGrid` per-scroll subgraph teardown/recreation while preserving
    /// keyboard focus in `RoomNotesView`, local hover highlights without scroll fighting,
    /// full VoiceOver/AX identifiers, and lazy right-click context menus.
    struct RoomNotesCollectionView: NSViewRepresentable {
        struct Configuration: Equatable {
            let notes: [RoomNoteSummary]
            let colorIndexByID: [UUID: Int]
            let showingDone: Bool
            let selectedIndex: Int
            let scrollSelectionNonce: Int
            let columns: Int
            let isActive: Bool
            let isEnabled: Bool
            let canChangeStatus: Bool
            let supportsStatus: Bool
            let supportsPinning: Bool
            let hasTerminalSender: Bool
            let terminalAvailable: Bool
            let terminalCanSendImages: Bool
            let reduceMotion: Bool
            let reminderNow: Date
            let calendar: Calendar
            let timeZone: TimeZone

            func dataDiffers(from other: Self) -> Bool {
                notes != other.notes
                    || colorIndexByID != other.colorIndexByID
                    || showingDone != other.showingDone
                    || isActive != other.isActive
                    || isEnabled != other.isEnabled
                    || canChangeStatus != other.canChangeStatus
                    || supportsStatus != other.supportsStatus
                    || supportsPinning != other.supportsPinning
                    || hasTerminalSender != other.hasTerminalSender
                    || terminalAvailable != other.terminalAvailable
                    || terminalCanSendImages != other.terminalCanSendImages
                    || reminderNow != other.reminderNow
                    || calendar != other.calendar
                    || timeZone != other.timeZone
            }
        }

        struct Callbacks {
            let fetchThumbnail: (RoomNoteSummary) async throws -> RoomNoteImage?
            let onOpen: (RoomNoteSummary) -> Void
            let onCopy: (RoomNoteSummary) -> Void
            let onSendToTerminal: (RoomNoteSummary) -> Void
            let onAdvance: (RoomNoteSummary) -> Void
            let onRevert: (RoomNoteSummary) -> Void
            let onTogglePin: (RoomNoteSummary) -> Void
            let onDelete: (RoomNoteSummary) -> Void
        }

        let configuration: Configuration
        let thumbnailCache: RoomNoteDecodedThumbnailCache
        let callbacks: Callbacks

        func makeCoordinator() -> Coordinator {
            Coordinator(configuration: configuration, thumbnailCache: thumbnailCache, callbacks: callbacks)
        }

        func makeNSView(context: Context) -> RoomNotesGridHostView {
            let view = RoomNotesGridHostView(coordinator: context.coordinator)
            context.coordinator.attach(hostView: view)
            return view
        }

        func updateNSView(_ nsView: RoomNotesGridHostView, context: Context) {
            context.coordinator.update(
                configuration: configuration,
                thumbnailCache: thumbnailCache,
                callbacks: callbacks
            )
        }

        static func dismantleNSView(_: RoomNotesGridHostView, coordinator: Coordinator) {
            coordinator.cancelAllThumbnailLoads()
        }
    }

    // MARK: - Coordinator & Collection DataSource / FlowLayout

    extension RoomNotesCollectionView {
        @MainActor
        final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
            private var configuration: Configuration
            private var thumbnailCache: RoomNoteDecodedThumbnailCache
            private var callbacks: Callbacks
            private weak var hostView: RoomNotesGridHostView?
            private let activeItems = NSHashTable<RoomNoteCollectionItem>.weakObjects()
            private var lastLaidOutWidth: CGFloat = 0
            private var lastColumnCount = 0
            private var needsReloadWhenActive = false
            private var pendingFilterChanged = false
            private var pendingScrollRequest: (index: Int, animated: Bool)?
            private var rowHeights: [CGFloat] = []
            private var formattedDates: [Date: String] = [:]

            private let dateFormatter: DateFormatter = {
                let formatter = DateFormatter()
                formatter.dateStyle = .medium
                formatter.timeStyle = .none
                return formatter
            }()

            init(
                configuration: Configuration,
                thumbnailCache: RoomNoteDecodedThumbnailCache,
                callbacks: Callbacks
            ) {
                self.configuration = configuration
                self.thumbnailCache = thumbnailCache
                self.callbacks = callbacks
                super.init()
                rebuildRowHeights(columns: max(1, configuration.columns))
                if configuration.selectedIndex > 0, configuration.notes.indices.contains(configuration.selectedIndex) {
                    self.pendingScrollRequest = (configuration.selectedIndex, false)
                }
            }

            func attach(hostView: RoomNotesGridHostView) {
                self.hostView = hostView
                hostView.isInteractive = configuration.isActive
                hostView.collectionView.dataSource = self
                hostView.collectionView.delegate = self
                hostView.collectionView.reloadData()
            }

            func update(
                configuration next: Configuration,
                thumbnailCache: RoomNoteDecodedThumbnailCache,
                callbacks: Callbacks
            ) {
                let previous = configuration
                configuration = next
                self.thumbnailCache = thumbnailCache
                self.callbacks = callbacks

                guard let hostView else { return }
                hostView.isInteractive = next.isActive
                let collectionView = hostView.collectionView

                let filterChanged = previous.showingDone != next.showingDone
                let dataChanged = next.dataDiffers(from: previous)
                let columnsChanged = previous.columns != next.columns

                if previous.calendar != next.calendar || previous.timeZone != next.timeZone {
                    dateFormatter.calendar = next.calendar
                    dateFormatter.timeZone = next.timeZone
                    formattedDates.removeAll(keepingCapacity: true)
                }

                // Avoid rebuilding heights and reloading an invisible `NSCollectionView`
                // while editing or closing; coalesce and apply once the list returns.
                if !next.isActive {
                    if previous.isActive {
                        deactivateVisibleItems()
                        needsReloadWhenActive = true
                    }
                    if dataChanged || columnsChanged {
                        needsReloadWhenActive = true
                        if filterChanged {
                            pendingFilterChanged = true
                            pendingScrollRequest = nil
                        }
                    }
                    if
                        next.scrollSelectionNonce != previous.scrollSelectionNonce,
                        !(filterChanged && next.selectedIndex == 0),
                        next.notes.indices.contains(next.selectedIndex) {
                        pendingScrollRequest = (next.selectedIndex, !next.reduceMotion && !filterChanged)
                    }
                    return
                }

                let effectiveDataChanged = dataChanged || needsReloadWhenActive
                let effectiveFilterChanged = filterChanged || pendingFilterChanged
                needsReloadWhenActive = false
                pendingFilterChanged = false

                if effectiveDataChanged || columnsChanged {
                    rebuildRowHeights(columns: max(1, next.columns))
                }

                if effectiveDataChanged {
                    let savedOffset = hostView.scrollView.contentView.bounds.origin
                    if effectiveFilterChanged {
                        pendingScrollRequest = nil
                        cancelAllThumbnailLoads()
                    }
                    collectionView.reloadData()
                    if effectiveFilterChanged {
                        scrollToTop(in: hostView)
                    } else if next.scrollSelectionNonce == previous.scrollSelectionNonce {
                        clampAndRestoreScrollOffset(savedOffset, in: hostView)
                    }
                } else {
                    if columnsChanged {
                        collectionView.collectionViewLayout?.invalidateLayout()
                    }
                    if previous.selectedIndex != next.selectedIndex {
                        updateSelectionVisuals(from: previous.selectedIndex, to: next.selectedIndex, in: collectionView)
                    }
                }

                if !previous.isActive, next.isActive {
                    resumeVisibleThumbnailLoads()
                }

                if
                    next.scrollSelectionNonce != previous.scrollSelectionNonce,
                    !(effectiveFilterChanged && next.selectedIndex == 0),
                    next.notes.indices.contains(next.selectedIndex) {
                    pendingScrollRequest = (next.selectedIndex, !next.reduceMotion && !effectiveFilterChanged)
                }
                flushPendingScrollIfReady(in: hostView)
            }

            func handleContainerLayout(size: NSSize) {
                guard size.width > 0, let hostView else { return }
                let columns = max(1, configuration.columns)
                if abs(size.width - lastLaidOutWidth) > 0.5 || columns != lastColumnCount {
                    lastLaidOutWidth = size.width
                    lastColumnCount = columns
                    guard configuration.isActive else {
                        needsReloadWhenActive = true
                        return
                    }
                    rebuildRowHeights(columns: columns)
                    hostView.collectionView.collectionViewLayout?.invalidateLayout()
                }
                if configuration.isActive, size.height > 0 {
                    flushPendingScrollIfReady(in: hostView)
                }
            }

            func cancelAllThumbnailLoads() {
                for item in activeItems.allObjects {
                    item.cancelThumbnailLoad()
                }
                guard let collectionView = hostView?.collectionView else { return }
                for item in collectionView.visibleItems() {
                    (item as? RoomNoteCollectionItem)?.cancelThumbnailLoad()
                }
            }

            private func deactivateVisibleItems() {
                for item in activeItems.allObjects {
                    item.deactivateForHiddenGrid()
                }
                guard let collectionView = hostView?.collectionView else { return }
                for item in collectionView.visibleItems() {
                    (item as? RoomNoteCollectionItem)?.deactivateForHiddenGrid()
                }
            }

            private func resumeVisibleThumbnailLoads() {
                guard configuration.isActive, let collectionView = hostView?.collectionView else { return }
                for item in collectionView.visibleItems() {
                    (item as? RoomNoteCollectionItem)?.resumeThumbnailIfNeeded(
                        cache: thumbnailCache,
                        fetchThumbnail: callbacks.fetchThumbnail
                    )
                }
            }

            // MARK: - NSCollectionViewDelegate

            func collectionView(
                _: NSCollectionView,
                willDisplay item: NSCollectionViewItem,
                forRepresentedObjectAt _: IndexPath
            ) {
                guard configuration.isActive else { return }
                (item as? RoomNoteCollectionItem)?.resumeThumbnailIfNeeded(
                    cache: thumbnailCache,
                    fetchThumbnail: callbacks.fetchThumbnail
                )
            }

            func collectionView(
                _: NSCollectionView,
                didEndDisplaying item: NSCollectionViewItem,
                forRepresentedObjectAt _: IndexPath
            ) {
                (item as? RoomNoteCollectionItem)?.cancelThumbnailLoad()
            }

            // MARK: - Pinned Context Menu & Accessibility Actions

            private func resolveLiveNote(from captured: RoomNoteSummary) -> RoomNoteSummary? {
                guard configuration.isEnabled else { return nil }
                return configuration.notes.first { $0.id == captured.id }
            }

            private func canSendToTerminal(for note: RoomNoteSummary) -> Bool {
                configuration.isEnabled
                    && configuration.hasTerminalSender
                    && configuration.terminalAvailable
                    && (note.imageID == nil || configuration.terminalCanSendImages)
            }

            func performPinnedAccessibilityRevert(noteID: UUID, expectedStatus: RoomNoteStatus) -> Bool {
                guard
                    configuration.isEnabled,
                    let live = configuration.notes.first(where: { $0.id == noteID }),
                    live.status == expectedStatus,
                    previousStatus(for: live) != nil else { return false }
                callbacks.onRevert(live)
                return true
            }

            func performPinnedAccessibilitySend(noteID: UUID, expectedContentID: String) -> Bool {
                guard
                    let live = configuration.notes.first(where: { $0.id == noteID }),
                    live.contentID == expectedContentID,
                    canSendToTerminal(for: live) else { return false }
                callbacks.onSendToTerminal(live)
                return true
            }

            func performPinnedAccessibilityTogglePin(noteID: UUID, expectedPinned: Bool) -> Bool {
                guard
                    configuration.isEnabled,
                    configuration.supportsPinning,
                    let live = configuration.notes.first(where: { $0.id == noteID }),
                    !live.isCompleted,
                    live.isPinned == expectedPinned else { return false }
                callbacks.onTogglePin(live)
                return true
            }

            @objc
            func handleContextMenuOpen(_ sender: NSMenuItem) {
                guard let captured = sender.representedObject as? RoomNoteSummary, let live = resolveLiveNote(from: captured) else { return }
                callbacks.onOpen(live)
            }

            @objc
            func handleContextMenuCopy(_ sender: NSMenuItem) {
                guard let captured = sender.representedObject as? RoomNoteSummary, let live = resolveLiveNote(from: captured) else { return }
                callbacks.onCopy(live)
            }

            @objc
            func handleContextMenuSend(_ sender: NSMenuItem) {
                guard
                    let captured = sender.representedObject as? RoomNoteSummary,
                    let live = resolveLiveNote(from: captured),
                    live.contentID == captured.contentID,
                    canSendToTerminal(for: live) else { return }
                callbacks.onSendToTerminal(live)
            }

            @objc
            func handleContextMenuAdvance(_ sender: NSMenuItem) {
                guard
                    configuration.canChangeStatus,
                    let captured = sender.representedObject as? RoomNoteSummary,
                    let live = resolveLiveNote(from: captured),
                    live.status == captured.status else { return }
                callbacks.onAdvance(live)
            }

            @objc
            func handleContextMenuRevert(_ sender: NSMenuItem) {
                guard
                    let captured = sender.representedObject as? RoomNoteSummary,
                    let live = resolveLiveNote(from: captured),
                    live.status == captured.status,
                    previousStatus(for: live) != nil else { return }
                callbacks.onRevert(live)
            }

            @objc
            func handleContextMenuTogglePin(_ sender: NSMenuItem) {
                guard
                    configuration.supportsPinning,
                    let captured = sender.representedObject as? RoomNoteSummary,
                    let live = resolveLiveNote(from: captured),
                    !live.isCompleted,
                    live.isPinned == captured.isPinned else { return }
                callbacks.onTogglePin(live)
            }

            @objc
            func handleContextMenuDelete(_ sender: NSMenuItem) {
                guard let captured = sender.representedObject as? RoomNoteSummary, let live = resolveLiveNote(from: captured) else { return }
                callbacks.onDelete(live)
            }

            // MARK: - NSCollectionViewDataSource

            func collectionView(_: NSCollectionView, numberOfItemsInSection _: Int) -> Int {
                configuration.notes.count
            }

            func collectionView(
                _ collectionView: NSCollectionView,
                itemForRepresentedObjectAt indexPath: IndexPath
            ) -> NSCollectionViewItem {
                guard
                    let item = collectionView.makeItem(
                        withIdentifier: RoomNoteCollectionItem.identifier,
                        for: indexPath
                    ) as? RoomNoteCollectionItem else {
                    return NSCollectionViewItem()
                }
                configureItem(item, at: indexPath.item)
                return item
            }

            // MARK: - NSCollectionViewDelegateFlowLayout

            func collectionView(
                _ collectionView: NSCollectionView,
                layout _: NSCollectionViewLayout,
                sizeForItemAt indexPath: IndexPath
            ) -> NSSize {
                let columns = max(1, configuration.columns)
                let contentWidth = max(
                    220,
                    hostView?.scrollView.contentView.bounds.width
                        ?? collectionView.enclosingScrollView?.contentView.bounds.width
                        ?? collectionView.bounds.width
                )
                let horizontalInsets: CGFloat = 32
                let interitemSpacing: CGFloat = 12
                let totalSpacing = CGFloat(max(0, columns - 1)) * interitemSpacing
                let itemWidth = max(180, floor((contentWidth - horizontalInsets - totalSpacing) / CGFloat(columns)))
                let row = indexPath.item / columns
                let itemHeight = row < rowHeights.count ? rowHeights[row] : 168
                return NSSize(width: itemWidth, height: itemHeight)
            }

            // MARK: - Private Helpers

            private func rebuildRowHeights(columns: Int) {
                let count = configuration.notes.count
                let cols = max(1, columns)
                let rows = (count + cols - 1) / cols
                rowHeights.removeAll(keepingCapacity: true)
                rowHeights.reserveCapacity(rows)
                for row in 0..<rows {
                    let start = row * cols
                    let end = min(count, start + cols)
                    var hasImage = false
                    var hasPending = false
                    for index in start..<end {
                        let note = configuration.notes[index]
                        if note.imageID != nil {
                            hasImage = true
                        }
                        if note.status == .pendingAcceptance {
                            hasPending = true
                        }
                    }
                    let height: CGFloat = if hasImage {
                        hasPending ? 236 : 226
                    } else {
                        168
                    }
                    rowHeights.append(height)
                }
            }

            private func formattedDate(for date: Date) -> String {
                if let cached = formattedDates[date] {
                    return cached
                }
                if formattedDates.count > 512 {
                    formattedDates.removeAll(keepingCapacity: true)
                }
                dateFormatter.calendar = configuration.calendar
                dateFormatter.timeZone = configuration.timeZone
                let value = dateFormatter.string(from: date)
                formattedDates[date] = value
                return value
            }

            private func nextStatus(for note: RoomNoteSummary) -> RoomNoteStatus {
                configuration.supportsStatus ? note.status.next : note.status == .done ? .active : .done
            }

            private func previousStatus(for note: RoomNoteSummary) -> RoomNoteStatus? {
                configuration.supportsStatus ? note.status.previous : nil
            }

            private func configureItem(_ item: RoomNoteCollectionItem, at index: Int) {
                guard configuration.notes.indices.contains(index) else { return }
                activeItems.add(item)
                let note = configuration.notes[index]
                var calendar = configuration.calendar
                calendar.timeZone = configuration.timeZone
                let isDue = note.isReminderDue(at: configuration.reminderNow, calendar: calendar)
                let colorIndex = configuration.colorIndexByID[note.id] ?? index
                let isSelected = configuration.selectedIndex == index
                let next = nextStatus(for: note)
                let previous = previousStatus(for: note)
                let canSendTerminal = configuration.hasTerminalSender
                    && configuration.terminalAvailable
                    && (note.imageID == nil || configuration.terminalCanSendImages)

                let model = RoomNoteCollectionItem.ViewModel(
                    note: note,
                    index: index,
                    colorIndex: colorIndex,
                    isSelected: isSelected,
                    isDue: isDue,
                    isActive: configuration.isActive,
                    isEnabled: configuration.isEnabled,
                    formattedDate: formattedDate(for: note.updatedAt),
                    nextStatusTitle: next.actionTitle,
                    previousStatus: previous,
                    canChangeStatus: configuration.isEnabled && configuration.canChangeStatus,
                    canPin: configuration.isEnabled && configuration.supportsPinning && !note.isCompleted,
                    supportsPinning: configuration.supportsPinning,
                    hasTerminalSender: configuration.hasTerminalSender,
                    canSendToTerminal: configuration.isEnabled && canSendTerminal
                )
                item.configure(
                    model: model,
                    coordinator: self,
                    allowsAsyncThumbnailLoad: configuration.isActive,
                    thumbnailCache: thumbnailCache,
                    fetchThumbnail: callbacks.fetchThumbnail,
                    actions: .init(
                        onOpen: { [weak self] in self?.callbacks.onOpen(note) },
                        onAdvance: { [weak self] in self?.callbacks.onAdvance(note) },
                        onRevert: { [weak self] in self?.callbacks.onRevert(note) },
                        onTogglePin: { [weak self] in
                            guard
                                let self,
                                self.configuration.supportsPinning,
                                let live = self.resolveLiveNote(from: note),
                                !live.isCompleted,
                                live.isPinned == note.isPinned else { return }
                            self.callbacks.onTogglePin(live)
                        }
                    )
                )
            }

            private func updateSelectionVisuals(from oldIndex: Int, to newIndex: Int, in collectionView: NSCollectionView) {
                for index in [oldIndex, newIndex] where configuration.notes.indices.contains(index) {
                    let indexPath = IndexPath(item: index, section: 0)
                    if let item = collectionView.item(at: indexPath) as? RoomNoteCollectionItem {
                        item.updateSelected(configuration.selectedIndex == index)
                    }
                }
            }

            private func scrollToTop(in hostView: RoomNotesGridHostView) {
                let clipView = hostView.scrollView.contentView
                clipView.layer?.removeAllAnimations()
                hostView.collectionView.layoutSubtreeIfNeeded()
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    clipView.animator().setBoundsOrigin(.zero)
                }
                clipView.scroll(to: .zero)
                hostView.scrollView.reflectScrolledClipView(clipView)
            }

            private func clampAndRestoreScrollOffset(_ origin: NSPoint, in hostView: RoomNotesGridHostView) {
                hostView.collectionView.layoutSubtreeIfNeeded()
                let docHeight = hostView.scrollView.documentView?.frame.height ?? 0
                let clipHeight = hostView.scrollView.contentView.bounds.height
                let maxY = max(0, docHeight - clipHeight)
                let clampedY = min(max(0, origin.y), maxY)
                if abs(hostView.scrollView.contentView.bounds.origin.y - clampedY) > 0.5 {
                    hostView.scrollView.contentView.scroll(to: NSPoint(x: 0, y: clampedY))
                    hostView.scrollView.reflectScrolledClipView(hostView.scrollView.contentView)
                }
            }

            private func flushPendingScrollIfReady(in hostView: RoomNotesGridHostView) {
                guard let request = pendingScrollRequest else { return }
                guard configuration.notes.indices.contains(request.index) else {
                    pendingScrollRequest = nil
                    return
                }
                let bounds = hostView.scrollView.contentView.bounds
                guard bounds.width > 0, bounds.height > 0 else { return }
                if scrollItemIntoView(at: request.index, in: hostView, animated: request.animated) {
                    pendingScrollRequest = nil
                }
            }

            @discardableResult
            private func scrollItemIntoView(at index: Int, in hostView: RoomNotesGridHostView, animated: Bool) -> Bool {
                let collectionView = hostView.collectionView
                let scrollView = hostView.scrollView
                collectionView.layoutSubtreeIfNeeded()
                let docHeight = scrollView.documentView?.frame.height ?? 0
                guard
                    let attributes = collectionView.layoutAttributesForItem(at: IndexPath(item: index, section: 0)),
                    docHeight >= attributes.frame.maxY else {
                    return false
                }
                let itemRect = attributes.frame.insetBy(dx: 0, dy: -8)
                let visibleRect = scrollView.contentView.bounds
                if visibleRect.contains(itemRect) {
                    return true
                }
                let targetY: CGFloat
                if itemRect.minY < visibleRect.minY {
                    targetY = max(0, itemRect.minY)
                } else {
                    let maxY = max(0, docHeight - visibleRect.height)
                    targetY = min(maxY, itemRect.maxY - visibleRect.height)
                }
                let targetOrigin = NSPoint(x: 0, y: targetY)
                if animated {
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0.15
                        context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        scrollView.contentView.animator().setBoundsOrigin(targetOrigin)
                    } completionHandler: { [weak scrollView] in
                        Task { @MainActor in
                            guard let scrollView else { return }
                            scrollView.reflectScrolledClipView(scrollView.contentView)
                        }
                    }
                } else {
                    scrollView.contentView.scroll(to: targetOrigin)
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
                return true
            }
        }
    }

    // MARK: - Non-Focusing AppKit Host & Collection View

    final class NonFocusingNotesCollectionView: NSCollectionView {
        override var acceptsFirstResponder: Bool {
            false
        }
    }

    final class RoomNotesScrollView: NSScrollView {
        var isScrollEnabled = true

        override func scrollWheel(with event: NSEvent) {
            guard isScrollEnabled else { return }
            super.scrollWheel(with: event)
        }
    }

    final class RoomNotesGridHostView: NSView {
        let scrollView = RoomNotesScrollView()
        let collectionView = NonFocusingNotesCollectionView()
        private weak var coordinator: RoomNotesCollectionView.Coordinator?
        var isInteractive = true {
            didSet {
                scrollView.isScrollEnabled = isInteractive
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            isInteractive ? super.hitTest(point) : nil
        }

        override func isAccessibilityElement() -> Bool {
            isInteractive ? super.isAccessibilityElement() : false
        }

        override func accessibilityChildren() -> [Any]? {
            isInteractive ? super.accessibilityChildren() : []
        }

        init(coordinator: RoomNotesCollectionView.Coordinator) {
            self.coordinator = coordinator
            super.init(frame: .zero)

            let layout = NSCollectionViewFlowLayout()
            layout.minimumInteritemSpacing = 12
            layout.minimumLineSpacing = 12
            layout.sectionInset = NSEdgeInsets(top: 6, left: 16, bottom: 6, right: 16)

            collectionView.collectionViewLayout = layout
            collectionView.backgroundColors = [.clear]
            collectionView.isSelectable = false
            collectionView.register(
                RoomNoteCollectionItem.self,
                forItemWithIdentifier: RoomNoteCollectionItem.identifier
            )

            scrollView.drawsBackground = false
            scrollView.borderType = .noBorder
            scrollView.hasVerticalScroller = true
            scrollView.hasHorizontalScroller = false
            scrollView.autohidesScrollers = true
            scrollView.documentView = collectionView
            addSubview(scrollView)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layout() {
            scrollView.frame = bounds
            super.layout()
            coordinator?.handleContainerLayout(size: scrollView.contentView.bounds.size)
        }
    }

    // MARK: - Reusable Collection Item & Card Views

    final class RoomNoteCollectionItem: NSCollectionViewItem {
        static let identifier = NSUserInterfaceItemIdentifier("RoomNoteCollectionItem")

        struct ViewModel {
            let note: RoomNoteSummary
            let index: Int
            let colorIndex: Int
            let isSelected: Bool
            let isDue: Bool
            let isActive: Bool
            let isEnabled: Bool
            let formattedDate: String
            let nextStatusTitle: String
            let previousStatus: RoomNoteStatus?
            let canChangeStatus: Bool
            let canPin: Bool
            let supportsPinning: Bool
            let hasTerminalSender: Bool
            let canSendToTerminal: Bool
        }

        struct Actions {
            let onOpen: () -> Void
            let onAdvance: () -> Void
            let onRevert: () -> Void
            let onTogglePin: () -> Void
        }

        private static let palette: [NSColor] = [
            .systemPink, .systemOrange, .systemYellow, .systemGreen, .systemMint, .systemCyan, .systemPurple,
        ]
        private static let bodyFont = NSFont.systemFont(ofSize: 14)
        private static let normalPreviewAttributes: [NSAttributedString.Key: Any] = [
            .font: bodyFont,
            .foregroundColor: NSColor.labelColor,
        ]
        private static let completedPreviewAttributes: [NSAttributedString.Key: Any] = [
            .font: bodyFont,
            .foregroundColor: NSColor.labelColor,
            .strikethroughStyle: NSUnderlineStyle.single.rawValue,
        ]
        private static let caption2Font = NSFont.systemFont(ofSize: 10)
        private static let caption2MediumFont = NSFont.systemFont(ofSize: 10, weight: .medium)
        private static let caption2SemiboldFont = NSFont.systemFont(ofSize: 10, weight: .semibold)
        private static let statusSymbolConfig = NSImage.SymbolConfiguration(pointSize: 22, weight: .medium)
        private static let pinSymbolConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        private static let photoSymbolImage = NSImage(systemSymbolName: Symbols.photo.rawValue, accessibilityDescription: nil)
        private static let pinSymbolImage = NSImage(systemSymbolName: Symbols.pin.rawValue, accessibilityDescription: nil)?
            .withSymbolConfiguration(pinSymbolConfig)
        private static let pinFillSymbolImage = NSImage(systemSymbolName: Symbols.pinFill.rawValue, accessibilityDescription: nil)?
            .withSymbolConfiguration(pinSymbolConfig)
        private static let calendarSymbolImage = NSImage(systemSymbolName: Symbols.calendar.rawValue, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .regular))
        private static let revertSymbolImage = NSImage(systemSymbolName: Symbols.arrowUturnBackwardCircle.rawValue, accessibilityDescription: nil)?
            .withSymbolConfiguration(statusSymbolConfig)
        private static let activeSymbolImage = NSImage(systemSymbolName: Symbols.circle.rawValue, accessibilityDescription: nil)?
            .withSymbolConfiguration(statusSymbolConfig)
        private static let pendingSymbolImage = NSImage(systemSymbolName: Symbols.clockCircle.rawValue, accessibilityDescription: nil)?
            .withSymbolConfiguration(statusSymbolConfig)
        private static let doneSymbolImage = NSImage(systemSymbolName: Symbols.checkmarkCircleFill.rawValue, accessibilityDescription: nil)?
            .withSymbolConfiguration(statusSymbolConfig)

        private let cardView = RoomNoteCardContainerView()
        private let accentBar = NSView()
        private let pinButton = RoomNoteOverlayButton()
        private let pendingPill = NSView()
        private let pendingLabel = NSTextField(labelWithString: "Pending Acceptance")
        private let thumbSlot = NSView()
        private let thumbImageView = NSImageView()
        private let thumbPlaceholderView = NSImageView()
        private let previewLabel = NSTextField(wrappingLabelWithString: "")
        private let footerRow = NSStackView()
        private let reminderBadge = RoomNoteReminderBadgeView()
        private let dateLabel = NSTextField(labelWithString: "")
        private let revertButton = RoomNoteOverlayButton()
        private let doneButton = RoomNoteOverlayButton()

        private var thumbHeightConstraint: NSLayoutConstraint?
        private var previewTopToThumbConstraint: NSLayoutConstraint?
        private var previewTopToHeaderConstraint: NSLayoutConstraint?
        private var footerTrailingConstraint: NSLayoutConstraint?

        private var currentModel: ViewModel?
        private var currentActions: Actions?
        private weak var coordinator: RoomNotesCollectionView.Coordinator?
        private var currentImageID: String?
        private var thumbnailTask: Task<Void, Never>?

        override func loadView() {
            let root = NSView()
            view = root

            cardView.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(cardView)

            accentBar.wantsLayer = true
            accentBar.layer?.cornerRadius = 2
            accentBar.translatesAutoresizingMaskIntoConstraints = false
            cardView.addSubview(accentBar)

            pinButton.translatesAutoresizingMaskIntoConstraints = false
            pinButton.target = self
            pinButton.action = #selector(handleTogglePin)
            cardView.addSubview(pinButton)

            pendingPill.wantsLayer = true
            pendingPill.layer?.cornerRadius = 8
            pendingPill.translatesAutoresizingMaskIntoConstraints = false
            pendingLabel.font = Self.caption2MediumFont
            pendingLabel.textColor = .secondaryLabelColor
            pendingLabel.lineBreakMode = .byTruncatingTail
            pendingLabel.translatesAutoresizingMaskIntoConstraints = false
            pendingPill.addSubview(pendingLabel)
            cardView.addSubview(pendingPill)

            thumbSlot.translatesAutoresizingMaskIntoConstraints = false
            thumbImageView.imageScaling = .scaleProportionallyDown
            thumbImageView.imageAlignment = .alignCenter
            thumbImageView.translatesAutoresizingMaskIntoConstraints = false
            thumbSlot.addSubview(thumbImageView)

            thumbPlaceholderView.image = Self.photoSymbolImage
            thumbPlaceholderView.contentTintColor = .secondaryLabelColor
            thumbPlaceholderView.imageScaling = .scaleProportionallyDown
            thumbPlaceholderView.translatesAutoresizingMaskIntoConstraints = false
            thumbSlot.addSubview(thumbPlaceholderView)
            cardView.addSubview(thumbSlot)

            previewLabel.isEditable = false
            previewLabel.isSelectable = false
            previewLabel.font = Self.bodyFont
            previewLabel.textColor = .labelColor
            previewLabel.lineBreakMode = .byTruncatingTail
            previewLabel.cell?.truncatesLastVisibleLine = true
            previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            previewLabel.translatesAutoresizingMaskIntoConstraints = false
            cardView.addSubview(previewLabel)

            footerRow.orientation = .horizontal
            footerRow.alignment = .centerY
            footerRow.spacing = 8
            footerRow.translatesAutoresizingMaskIntoConstraints = false
            reminderBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
            dateLabel.font = Self.caption2Font
            dateLabel.textColor = .secondaryLabelColor
            dateLabel.lineBreakMode = .byTruncatingTail
            dateLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            footerRow.addArrangedSubview(reminderBadge)
            footerRow.addArrangedSubview(dateLabel)
            cardView.addSubview(footerRow)

            revertButton.translatesAutoresizingMaskIntoConstraints = false
            revertButton.image = Self.revertSymbolImage
            revertButton.target = self
            revertButton.action = #selector(handleRevert)
            cardView.addSubview(revertButton)

            doneButton.translatesAutoresizingMaskIntoConstraints = false
            doneButton.target = self
            doneButton.action = #selector(handleAdvance)
            cardView.addSubview(doneButton)

            let thumbHeight = thumbSlot.heightAnchor.constraint(equalToConstant: 0)
            thumbHeightConstraint = thumbHeight
            let previewToThumb = previewLabel.topAnchor.constraint(equalTo: thumbSlot.bottomAnchor, constant: 10)
            previewTopToThumbConstraint = previewToThumb
            let previewToHeader = previewLabel.topAnchor.constraint(equalTo: accentBar.bottomAnchor, constant: 16)
            previewTopToHeaderConstraint = previewToHeader
            let footerTrailing = footerRow.trailingAnchor.constraint(lessThanOrEqualTo: cardView.trailingAnchor, constant: -54)
            footerTrailingConstraint = footerTrailing

            NSLayoutConstraint.activate([
                cardView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                cardView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                cardView.topAnchor.constraint(equalTo: root.topAnchor),
                cardView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

                accentBar.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 14),
                accentBar.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 16),
                accentBar.widthAnchor.constraint(equalToConstant: 28),
                accentBar.heightAnchor.constraint(equalToConstant: 4),

                pinButton.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -4),
                pinButton.centerYAnchor.constraint(equalTo: accentBar.centerYAnchor),
                pinButton.widthAnchor.constraint(equalToConstant: 32),
                pinButton.heightAnchor.constraint(equalToConstant: 32),

                pendingPill.trailingAnchor.constraint(equalTo: pinButton.leadingAnchor, constant: -4),
                pendingPill.leadingAnchor.constraint(greaterThanOrEqualTo: accentBar.trailingAnchor, constant: 8),
                pendingPill.centerYAnchor.constraint(equalTo: accentBar.centerYAnchor),
                pendingLabel.leadingAnchor.constraint(equalTo: pendingPill.leadingAnchor, constant: 6),
                pendingLabel.trailingAnchor.constraint(equalTo: pendingPill.trailingAnchor, constant: -6),
                pendingLabel.topAnchor.constraint(equalTo: pendingPill.topAnchor, constant: 2),
                pendingLabel.bottomAnchor.constraint(equalTo: pendingPill.bottomAnchor, constant: -2),

                thumbSlot.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 14),
                thumbSlot.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -14),
                thumbSlot.topAnchor.constraint(equalTo: accentBar.bottomAnchor, constant: 16),
                thumbHeight,

                thumbImageView.leadingAnchor.constraint(equalTo: thumbSlot.leadingAnchor),
                thumbImageView.trailingAnchor.constraint(equalTo: thumbSlot.trailingAnchor),
                thumbImageView.topAnchor.constraint(equalTo: thumbSlot.topAnchor),
                thumbImageView.bottomAnchor.constraint(equalTo: thumbSlot.bottomAnchor),

                thumbPlaceholderView.centerXAnchor.constraint(equalTo: thumbSlot.centerXAnchor),
                thumbPlaceholderView.centerYAnchor.constraint(equalTo: thumbSlot.centerYAnchor),

                previewLabel.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 14),
                previewLabel.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -14),
                previewToHeader,
                previewLabel.bottomAnchor.constraint(lessThanOrEqualTo: footerRow.topAnchor, constant: -8),

                footerRow.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 14),
                footerRow.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -14),
                footerTrailing,

                doneButton.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -4),
                doneButton.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -4),
                doneButton.widthAnchor.constraint(equalToConstant: 44),
                doneButton.heightAnchor.constraint(equalToConstant: 44),

                revertButton.trailingAnchor.constraint(equalTo: doneButton.leadingAnchor, constant: -2),
                revertButton.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -4),
                revertButton.widthAnchor.constraint(equalToConstant: 44),
                revertButton.heightAnchor.constraint(equalToConstant: 44),
            ])

            cardView.interactiveChildrenProvider = { [weak self] in
                guard let self else { return [] }
                var children: [Any] = []
                if !self.pinButton.isHidden {
                    children.append(self.pinButton)
                }
                if !self.reminderBadge.isHidden {
                    children.append(self.reminderBadge)
                }
                if !self.revertButton.isHidden {
                    children.append(self.revertButton)
                }
                children.append(self.doneButton)
                return children
            }
            cardView.onAppearanceOrHoverChange = { [weak self] in
                self?.applyColors()
            }
        }

        @MainActor
        func cancelThumbnailLoad() {
            guard let task = thumbnailTask else { return }
            task.cancel()
            thumbnailTask = nil
            if thumbImageView.isHidden {
                currentImageID = nil
            }
        }

        @MainActor
        func resumeThumbnailIfNeeded(
            cache: RoomNoteDecodedThumbnailCache,
            fetchThumbnail: @escaping (RoomNoteSummary) async throws -> RoomNoteImage?
        ) {
            guard let note = currentModel?.note, let imageID = note.imageID else { return }
            if currentImageID == imageID, !thumbImageView.isHidden || thumbnailTask != nil {
                return
            }
            configureThumbnail(note: note, allowsAsyncLoad: true, cache: cache, fetchThumbnail: fetchThumbnail)
        }

        func deactivateForHiddenGrid() {
            cancelThumbnailLoad()
            cardView.isInteractionEnabled = false
            cardView.resetHover()
            cardView.resetPointerTracking()
            cardView.configureAccessibility(id: "", label: "", value: "", customActions: [])
            pinButton.setAccessibilityIdentifier("")
            pinButton.setAccessibilityValue("")
            revertButton.setAccessibilityIdentifier("")
            doneButton.setAccessibilityIdentifier("")
            reminderBadge.clearAccessibility()
        }

        override func prepareForReuse() {
            super.prepareForReuse()
            cancelThumbnailLoad()
            currentImageID = nil
            currentModel = nil
            currentActions = nil
            coordinator = nil
            cardView.resetHover()
            cardView.resetPointerTracking()
            cardView.configureAccessibility(id: "", label: "", value: "", customActions: [])
            cardView.configureHandlers(onOpen: nil, menuProvider: nil)
            pinButton.setAccessibilityIdentifier("")
            pinButton.setAccessibilityValue("")
            revertButton.setAccessibilityIdentifier("")
            doneButton.setAccessibilityIdentifier("")
            reminderBadge.clearAccessibility()
            thumbImageView.image = nil
            thumbImageView.isHidden = true
            thumbPlaceholderView.isHidden = true
        }

        @MainActor
        func configure(
            model: ViewModel,
            coordinator: RoomNotesCollectionView.Coordinator,
            allowsAsyncThumbnailLoad: Bool,
            thumbnailCache: RoomNoteDecodedThumbnailCache,
            fetchThumbnail: @escaping (RoomNoteSummary) async throws -> RoomNoteImage?,
            actions: Actions
        ) {
            let noteChanged = currentModel?.note.id != model.note.id
            currentModel = model
            currentActions = actions
            self.coordinator = coordinator
            let note = model.note
            if noteChanged {
                cardView.resetPointerTracking()
            }

            pendingPill.isHidden = note.status != .pendingAcceptance

            if note.isCompleted {
                pinButton.isHidden = true
                pinButton.setAccessibilityIdentifier("")
                pinButton.setAccessibilityValue("")
            } else {
                pinButton.isHidden = false
                pinButton.image = note.isPinned ? Self.pinFillSymbolImage : Self.pinSymbolImage
                pinButton.contentTintColor = note.isPinned ? .systemOrange : .secondaryLabelColor
                pinButton.isEnabled = model.canPin
                let pinTitle = note.isPinned ? "Unpin Note" : "Pin Note"
                let pinHelp = model.supportsPinning ? pinTitle : "Update the Host Mac to pin Room notes."
                pinButton.toolTip = pinHelp
                pinButton.setAccessibilityIdentifier(model.isActive ? "agent-note-pin-\(note.id)" : "")
                pinButton.setAccessibilityLabel(model.isActive ? pinTitle : "")
                pinButton.setAccessibilityValue(model.isActive ? (note.isPinned ? "Pinned" : "Not pinned") : "")
                pinButton.setAccessibilityHelp(model.isActive ? pinHelp : "")
            }

            previewLabel.attributedStringValue = NSAttributedString(
                string: note.preview,
                attributes: note.isCompleted ? Self.completedPreviewAttributes : Self.normalPreviewAttributes
            )
            previewLabel.maximumNumberOfLines = note.imageID == nil ? 6 : 3

            if let reminder = note.reminderDate {
                reminderBadge.isHidden = false
                reminderBadge.configure(
                    dateText: reminder.description,
                    due: model.isDue,
                    calendarImage: Self.calendarSymbolImage,
                    captionFont: Self.caption2Font,
                    dueFont: Self.caption2SemiboldFont
                )
            } else {
                reminderBadge.isHidden = true
                reminderBadge.clearAccessibility()
            }

            dateLabel.stringValue = model.formattedDate
            footerTrailingConstraint?.constant = model.previousStatus != nil ? -100 : -54

            if let previous = model.previousStatus {
                revertButton.isHidden = false
                revertButton.isEnabled = model.isEnabled
                revertButton.toolTip = previous.revertActionTitle
                revertButton.setAccessibilityIdentifier(model.isActive ? "agent-note-revert-\(note.id)" : "")
                revertButton.setAccessibilityLabel(model.isActive ? "Previous Status" : "")
                revertButton.setAccessibilityValue(model.isActive ? previous.title : "")
                revertButton.setAccessibilityHelp(model.isActive ? previous.revertActionTitle : "")
            } else {
                revertButton.isHidden = true
                revertButton.setAccessibilityIdentifier("")
                revertButton.setAccessibilityValue("")
            }

            doneButton.image = switch note.status {
            case .active: Self.activeSymbolImage
            case .pendingAcceptance: Self.pendingSymbolImage
            case .done: Self.doneSymbolImage
            }
            doneButton.isEnabled = model.canChangeStatus
            let statusHelp = model.canChangeStatus ? model.nextStatusTitle : "Update the Host Mac to change Room note status."
            doneButton.toolTip = statusHelp
            doneButton.setAccessibilityIdentifier(model.isActive ? "agent-note-done-\(note.id)" : "")
            doneButton.setAccessibilityLabel(model.isActive ? "Note Status" : "")
            doneButton.setAccessibilityValue(model.isActive ? note.status.title : "")
            doneButton.setAccessibilityHelp(model.isActive ? statusHelp : "")

            if !model.isActive {
                cardView.resetHover()
                reminderBadge.clearAccessibility()
            }
            updateCardAccessibility(for: model)
            cardView.isInteractionEnabled = model.isEnabled
            cardView.configureHandlers(
                onOpen: { [weak self] in self?.currentActions?.onOpen() },
                menuProvider: { [weak self] in self?.buildContextMenu() }
            )

            configureThumbnail(
                note: note,
                allowsAsyncLoad: allowsAsyncThumbnailLoad,
                cache: thumbnailCache,
                fetchThumbnail: fetchThumbnail
            )
            applyColors()
        }

        @MainActor
        func updateSelected(_ selected: Bool) {
            guard let model = currentModel, model.isSelected != selected else { return }
            let updated = ViewModel(
                note: model.note,
                index: model.index,
                colorIndex: model.colorIndex,
                isSelected: selected,
                isDue: model.isDue,
                isActive: model.isActive,
                isEnabled: model.isEnabled,
                formattedDate: model.formattedDate,
                nextStatusTitle: model.nextStatusTitle,
                previousStatus: model.previousStatus,
                canChangeStatus: model.canChangeStatus,
                canPin: model.canPin,
                supportsPinning: model.supportsPinning,
                hasTerminalSender: model.hasTerminalSender,
                canSendToTerminal: model.canSendToTerminal
            )
            currentModel = updated
            updateCardAccessibility(for: updated)
            applyColors()
        }

        private func updateCardAccessibility(for model: ViewModel) {
            guard model.isActive else {
                cardView.configureAccessibility(id: "", label: "", value: "", customActions: [])
                return
            }
            let note = model.note
            var value = note.status.title
            if note.isPinned {
                value += ", Pinned"
            }
            if let date = note.reminderDate {
                value += ", Reminder date: \(date.description)"
            }
            if model.isSelected {
                value += ", Selected"
            }

            var customActions: [NSAccessibilityCustomAction] = []
            let pinnedNoteID = note.id
            let pinnedStatus = note.status
            let pinnedContentID = note.contentID
            let pinnedState = note.isPinned
            if !note.isCompleted, model.canPin {
                customActions.append(NSAccessibilityCustomAction(name: note.isPinned ? "Unpin Note" : "Pin Note") { [weak coordinator] in
                    coordinator?.performPinnedAccessibilityTogglePin(noteID: pinnedNoteID, expectedPinned: pinnedState) ?? false
                })
            }
            if let previous = model.previousStatus {
                customActions.append(NSAccessibilityCustomAction(name: previous.revertActionTitle) { [weak coordinator] in
                    coordinator?.performPinnedAccessibilityRevert(noteID: pinnedNoteID, expectedStatus: pinnedStatus) ?? false
                })
            }
            if model.canSendToTerminal {
                customActions.append(NSAccessibilityCustomAction(name: "Send to Terminal") { [weak coordinator] in
                    coordinator?.performPinnedAccessibilitySend(noteID: pinnedNoteID, expectedContentID: pinnedContentID) ?? false
                })
            }

            cardView.configureAccessibility(
                id: "agent-note-open-\(note.id)",
                label: "Note \(model.index + 1): \(String(note.preview.prefix(100)))",
                value: value,
                customActions: customActions
            )
        }

        private func configureThumbnail(
            note: RoomNoteSummary,
            allowsAsyncLoad: Bool,
            cache: RoomNoteDecodedThumbnailCache,
            fetchThumbnail: @escaping (RoomNoteSummary) async throws -> RoomNoteImage?
        ) {
            guard let imageID = note.imageID else {
                thumbnailTask?.cancel()
                thumbnailTask = nil
                currentImageID = nil
                thumbSlot.isHidden = true
                thumbHeightConstraint?.constant = 0
                previewTopToThumbConstraint?.isActive = false
                previewTopToHeaderConstraint?.isActive = true
                thumbImageView.image = nil
                thumbImageView.isHidden = true
                thumbPlaceholderView.isHidden = true
                return
            }

            thumbSlot.isHidden = false
            thumbHeightConstraint?.constant = 96
            previewTopToHeaderConstraint?.isActive = false
            previewTopToThumbConstraint?.isActive = true

            if let cached = cache.cachedImage(for: imageID) {
                thumbnailTask?.cancel()
                thumbnailTask = nil
                currentImageID = imageID
                thumbImageView.image = cached
                thumbImageView.isHidden = false
                thumbPlaceholderView.isHidden = true
                return
            }

            if cache.isKnownDecodeFailure(for: imageID) {
                thumbnailTask?.cancel()
                thumbnailTask = nil
                currentImageID = imageID
                thumbImageView.image = nil
                thumbImageView.isHidden = true
                thumbPlaceholderView.isHidden = false
                thumbPlaceholderView.setAccessibilityLabel("Image preview unavailable")
                return
            }

            if !allowsAsyncLoad {
                thumbnailTask?.cancel()
                thumbnailTask = nil
                currentImageID = nil
                thumbImageView.image = nil
                thumbImageView.isHidden = true
                thumbPlaceholderView.isHidden = false
                thumbPlaceholderView.setAccessibilityLabel("Image note")
                return
            }

            if currentImageID == imageID, thumbnailTask != nil {
                return
            }

            thumbnailTask?.cancel()
            currentImageID = imageID
            thumbImageView.image = nil
            thumbImageView.isHidden = true
            thumbPlaceholderView.isHidden = false
            thumbPlaceholderView.setAccessibilityLabel("Image note")

            thumbnailTask = Task { @MainActor [weak self] in
                do {
                    let loaded = try await cache.image(for: note, fetch: fetchThumbnail)
                    guard let self, !Task.isCancelled, self.currentImageID == imageID else { return }
                    self.thumbnailTask = nil
                    if let loaded {
                        self.thumbImageView.image = loaded
                        self.thumbImageView.isHidden = false
                        self.thumbPlaceholderView.isHidden = true
                    } else {
                        self.thumbPlaceholderView.setAccessibilityLabel("Image preview unavailable")
                    }
                } catch {
                    guard let self, !Task.isCancelled, self.currentImageID == imageID else { return }
                    self.thumbnailTask = nil
                    self.thumbPlaceholderView.setAccessibilityLabel("Image preview unavailable")
                }
            }
        }

        private func accentColor(for model: ViewModel) -> NSColor {
            if model.isDue {
                return .systemRed
            }
            if model.note.status == .pendingAcceptance {
                return .systemGray
            }
            return Self.palette[model.colorIndex % Self.palette.count]
        }

        private func applyColors() {
            guard let model = currentModel else { return }
            let color = accentColor(for: model)
            let highlighted = model.isDue
            let hovered = cardView.isHovered
            let selected = model.isSelected
            cardView.effectiveAppearance.performAsCurrentDrawingAppearance {
                let basePaper = NSColor.controlBackgroundColor.usingColorSpace(.sRGB) ?? NSColor.controlBackgroundColor
                let accent = color.usingColorSpace(.sRGB) ?? color
                let tintedPaper = basePaper.blended(withFraction: highlighted ? 0.22 : 0.12, of: accent) ?? basePaper
                cardView.layer?.backgroundColor = tintedPaper.cgColor
                accentBar.layer?.backgroundColor = color.withAlphaComponent(0.65).cgColor
                pendingPill.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
                if selected {
                    cardView.layer?.borderColor = color.withAlphaComponent(0.7).cgColor
                    cardView.layer?.borderWidth = 1.5
                } else if hovered {
                    cardView.layer?.borderColor = color.withAlphaComponent(0.45).cgColor
                    cardView.layer?.borderWidth = 1
                } else if highlighted {
                    cardView.layer?.borderColor = color.withAlphaComponent(0.5).cgColor
                    cardView.layer?.borderWidth = 0.5
                } else {
                    cardView.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.1).cgColor
                    cardView.layer?.borderWidth = 0.5
                }
                pinButton.updateBackdropColor()
                revertButton.updateBackdropColor()
                doneButton.updateBackdropColor()
            }
        }

        private func buildContextMenu() -> NSMenu? {
            guard let model = currentModel, model.isEnabled, let coordinator else { return nil }
            let capturedNote = model.note
            let menu = NSMenu()
            menu.autoenablesItems = false

            let openItem = NSMenuItem(
                title: "Open",
                action: #selector(RoomNotesCollectionView.Coordinator.handleContextMenuOpen(_:)),
                keyEquivalent: ""
            )
            openItem.target = coordinator
            openItem.representedObject = capturedNote
            menu.addItem(openItem)

            let copyItem = NSMenuItem(
                title: "Copy",
                action: #selector(RoomNotesCollectionView.Coordinator.handleContextMenuCopy(_:)),
                keyEquivalent: ""
            )
            copyItem.target = coordinator
            copyItem.representedObject = capturedNote
            menu.addItem(copyItem)

            if model.hasTerminalSender {
                let sendItem = NSMenuItem(
                    title: "Send to Terminal",
                    action: #selector(RoomNotesCollectionView.Coordinator.handleContextMenuSend(_:)),
                    keyEquivalent: ""
                )
                sendItem.target = coordinator
                sendItem.representedObject = capturedNote
                sendItem.image = NSImage(systemSymbolName: Symbols.paperplaneFill.rawValue, accessibilityDescription: nil)
                sendItem.isEnabled = model.canSendToTerminal
                menu.addItem(sendItem)
            }

            menu.addItem(.separator())

            if !capturedNote.isCompleted {
                let pinItem = NSMenuItem(
                    title: capturedNote.isPinned ? "Unpin Note" : "Pin Note",
                    action: #selector(RoomNotesCollectionView.Coordinator.handleContextMenuTogglePin(_:)),
                    keyEquivalent: ""
                )
                pinItem.target = coordinator
                pinItem.representedObject = capturedNote
                pinItem.image = NSImage(
                    systemSymbolName: (capturedNote.isPinned ? Symbols.pinSlash : Symbols.pin).rawValue,
                    accessibilityDescription: nil
                )
                pinItem.isEnabled = model.canPin
                menu.addItem(pinItem)
            }

            let advanceItem = NSMenuItem(
                title: model.nextStatusTitle,
                action: #selector(RoomNotesCollectionView.Coordinator.handleContextMenuAdvance(_:)),
                keyEquivalent: ""
            )
            advanceItem.target = coordinator
            advanceItem.representedObject = capturedNote
            advanceItem.isEnabled = model.canChangeStatus
            menu.addItem(advanceItem)

            if let previous = model.previousStatus {
                let revertItem = NSMenuItem(
                    title: previous.revertActionTitle,
                    action: #selector(RoomNotesCollectionView.Coordinator.handleContextMenuRevert(_:)),
                    keyEquivalent: ""
                )
                revertItem.target = coordinator
                revertItem.representedObject = capturedNote
                revertItem.image = NSImage(systemSymbolName: Symbols.annotationUndo.rawValue, accessibilityDescription: nil)
                menu.addItem(revertItem)
            }

            let deleteItem = NSMenuItem(
                title: "Delete",
                action: #selector(RoomNotesCollectionView.Coordinator.handleContextMenuDelete(_:)),
                keyEquivalent: ""
            )
            deleteItem.target = coordinator
            deleteItem.representedObject = capturedNote
            menu.addItem(deleteItem)

            return menu
        }

        @objc
        private func handleTogglePin() {
            currentActions?.onTogglePin()
        }

        @objc
        private func handleAdvance() {
            currentActions?.onAdvance()
        }

        @objc
        private func handleRevert() {
            currentActions?.onRevert()
        }
    }

    // MARK: - Card Container, Reminder Badge & Overlay Button

    final class RoomNoteCardContainerView: NSView {
        var interactiveChildrenProvider: (() -> [Any])?
        var onAppearanceOrHoverChange: (() -> Void)?
        var isInteractionEnabled = true {
            didSet {
                if !isInteractionEnabled {
                    mouseDownPoint = nil
                }
            }
        }

        private(set) var isHovered = false

        private var onOpen: (() -> Void)?
        private var menuProvider: (() -> NSMenu?)?
        private var axID = ""
        private var axLabel = ""
        private var axValue = ""
        private var axCustomActions: [NSAccessibilityCustomAction] = []
        private var trackingArea: NSTrackingArea?
        private var mouseDownPoint: NSPoint?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.cornerRadius = 13
            layer?.masksToBounds = true
            layer?.borderWidth = 0.5
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var acceptsFirstResponder: Bool {
            false
        }

        override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
            isInteractionEnabled
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let hit = super.hitTest(point) else { return nil }
            var current: NSView? = hit
            while let view = current, view !== self {
                if view is NSButton {
                    return hit
                }
                current = view.superview
            }
            return self
        }

        func configureHandlers(onOpen: (() -> Void)?, menuProvider: (() -> NSMenu?)?) {
            self.onOpen = onOpen
            self.menuProvider = menuProvider
        }

        func resetPointerTracking() {
            mouseDownPoint = nil
        }

        func configureAccessibility(
            id: String,
            label: String,
            value: String,
            customActions: [NSAccessibilityCustomAction]
        ) {
            axID = id
            axLabel = label
            axValue = value
            axCustomActions = customActions
        }

        func resetHover() {
            guard isHovered else { return }
            isHovered = false
            onAppearanceOrHoverChange?()
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea {
                removeTrackingArea(trackingArea)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            onAppearanceOrHoverChange?()
        }

        override func mouseEntered(with _: NSEvent) {
            guard !isHovered else { return }
            isHovered = true
            onAppearanceOrHoverChange?()
        }

        override func mouseExited(with _: NSEvent) {
            guard isHovered else { return }
            isHovered = false
            onAppearanceOrHoverChange?()
        }

        override func mouseDown(with event: NSEvent) {
            guard isInteractionEnabled, event.buttonNumber == 0, !event.modifierFlags.contains(.control) else {
                mouseDownPoint = nil
                super.mouseDown(with: event)
                return
            }
            mouseDownPoint = convert(event.locationInWindow, from: nil)
        }

        override func mouseUp(with event: NSEvent) {
            guard let downPoint = mouseDownPoint else {
                super.mouseUp(with: event)
                return
            }
            mouseDownPoint = nil
            guard isInteractionEnabled else { return }
            let point = convert(event.locationInWindow, from: nil)
            if bounds.contains(point), hypot(point.x - downPoint.x, point.y - downPoint.y) <= 8 {
                onOpen?()
            }
        }

        override func menu(for _: NSEvent) -> NSMenu? {
            isInteractionEnabled ? menuProvider?() : nil
        }

        // MARK: - Accessibility

        override func isAccessibilityElement() -> Bool {
            !axID.isEmpty
        }

        override func isAccessibilityEnabled() -> Bool {
            isInteractionEnabled
        }

        override func accessibilityRole() -> NSAccessibility.Role? {
            .button
        }

        override func accessibilityIdentifier() -> String {
            axID
        }

        override func accessibilityLabel() -> String? {
            axLabel
        }

        override func accessibilityHelp() -> String? {
            "Open and select all text"
        }

        override func accessibilityValue() -> Any? {
            axValue
        }

        override func accessibilityPerformPress() -> Bool {
            guard isInteractionEnabled, let onOpen else { return false }
            onOpen()
            return true
        }

        override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
            axCustomActions.isEmpty ? nil : axCustomActions
        }

        override func accessibilityChildren() -> [Any]? {
            interactiveChildrenProvider?()
        }
    }

    final class RoomNoteReminderBadgeView: NSView {
        private let iconView = NSImageView()
        private let dateLabel = NSTextField(labelWithString: "")
        private let dueLabel = NSTextField(labelWithString: "Due")
        private var axID = ""
        private var axLabel = ""

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            let stack = NSStackView(views: [iconView, dateLabel, dueLabel])
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = 4
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                stack.topAnchor.constraint(equalTo: topAnchor),
                stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            dateLabel.lineBreakMode = .byTruncatingTail
            dueLabel.lineBreakMode = .byClipping
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(
            dateText: String,
            due: Bool,
            calendarImage: NSImage?,
            captionFont: NSFont,
            dueFont: NSFont
        ) {
            iconView.image = calendarImage
            let color: NSColor = due ? .labelColor : .secondaryLabelColor
            iconView.contentTintColor = color
            dateLabel.font = captionFont
            dateLabel.textColor = color
            dateLabel.stringValue = dateText
            dueLabel.font = dueFont
            dueLabel.textColor = color
            dueLabel.isHidden = !due
            axID = "agent-note-card-reminder"
            axLabel = "Reminder date: \(dateText)\(due ? ", Due" : "")"
        }

        func clearAccessibility() {
            axID = ""
            axLabel = ""
        }

        override func isAccessibilityElement() -> Bool {
            !axID.isEmpty
        }

        override func accessibilityIdentifier() -> String {
            axID
        }

        override func accessibilityLabel() -> String? {
            axLabel
        }
    }

    final class RoomNoteOverlayButton: NSButton {
        private let backdropLayer = CALayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            isBordered = false
            title = ""
            imagePosition = .imageOnly
            focusRingType = .none
            contentTintColor = .secondaryLabelColor
            wantsLayer = true
            backdropLayer.cornerRadius = 12
            layer?.insertSublayer(backdropLayer, at: 0)
            updateBackdropColor()
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var acceptsFirstResponder: Bool {
            false
        }

        override func mouseDown(with event: NSEvent) {
            guard isEnabled || event.modifierFlags.contains(.control) else { return }
            super.mouseDown(with: event)
        }

        override func accessibilityPerformPress() -> Bool {
            guard isEnabled else { return false }
            return sendAction(action, to: target)
        }

        override func layout() {
            super.layout()
            let diameter: CGFloat = 24
            backdropLayer.frame = CGRect(
                x: (bounds.width - diameter) / 2,
                y: (bounds.height - diameter) / 2,
                width: diameter,
                height: diameter
            )
            backdropLayer.cornerRadius = diameter / 2
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateBackdropColor()
        }

        func updateBackdropColor() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                backdropLayer.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.85).cgColor
            }
        }
    }
#endif
