@testable import CtrlxCore
import AppKit
import CtrlxCommon
import CtrlxNetworking
import SwiftUI
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct ArchivedAgentsUITests {
    private func makeSummary(
        id: UUID = UUID(),
        roomID: UUID = UUID(),
        roomName: String = "ctrlx",
        pluginID: String = "claude-code",
        title: String = "Investigate streaming stall",
        gitBranch: String? = "fix/stream-stall",
        note: String? = nil,
        isPinned: Bool = false,
        archivedAt: Date = Date(timeIntervalSince1970: 1_766_000_000)
    ) -> ArchivedAgentTabSummary {
        ArchivedAgentTabSummary(
            id: id,
            roomID: roomID,
            roomName: roomName,
            pluginID: pluginID,
            providerID: "anthropic",
            sessionID: UUID().uuidString,
            title: title,
            projectPath: "/Users/dev/ctrlx",
            gitBranch: gitBranch,
            firstPromptPreview: "Why does scrolling lag when streaming large output?",
            lastReplyPreview: "Coalesced terminal frames to 60fps.",
            note: note,
            forkedFromTitle: "Performance baseline",
            isPinned: isPinned,
            archivedAt: archivedAt,
            lastActiveAt: archivedAt
        )
    }

    private func element(identifier: String, in root: Any) -> NSObject? {
        guard let object = root as? NSObject else { return nil }
        let idSelector = NSSelectorFromString("accessibilityIdentifier")
        if object.responds(to: idSelector), (object.perform(idSelector)?.takeUnretainedValue() as? String) == identifier {
            return object
        }
        let childrenSelector = NSSelectorFromString("accessibilityChildren")
        if object.responds(to: childrenSelector), let values = object.perform(childrenSelector)?.takeUnretainedValue() as? [Any] {
            for child in values {
                if let found = element(identifier: identifier, in: child) {
                    return found
                }
            }
        }
        if let view = object as? NSView {
            for subview in view.subviews {
                if let found = element(identifier: identifier, in: subview) {
                    return found
                }
            }
        }
        return nil
    }

    private func waitForElement(identifier: String, in window: NSWindow, timeout: Duration = .seconds(3)) async throws -> NSObject {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if let found = element(identifier: identifier, in: window) {
                return found
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw NSError(domain: "ArchivedAgentsUITests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for \(identifier)"])
    }

    private func press(_ identifier: String, in window: NSWindow) async throws {
        let target = try await waitForElement(identifier: identifier, in: window)
        let sel = NSSelectorFromString("accessibilityPerformPress")
        let method = try #require(target.method(for: sel))
        #expect(unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(target, sel))
        try await Task.sleep(for: .milliseconds(40))
    }

    private func setSearchQuery(_ value: String, fieldIdentifier: String = "session-switcher-search", in window: NSWindow) async throws {
        let searchField = try await waitForElement(identifier: fieldIdentifier, in: window)
        if let tf = findNSTextField(in: window.contentView) {
            window.makeFirstResponder(tf)
        }
        if let textView = window.firstResponder as? NSTextView {
            textView.string = value
            textView.didChangeText()
            try await Task.sleep(for: .milliseconds(25))
            return
        }
        let setValueSel = NSSelectorFromString("setAccessibilityValue:")
        if searchField.responds(to: setValueSel) {
            _ = searchField.perform(setValueSel, with: value)
        }
        if let tf = findNSTextField(in: window.contentView) {
            tf.stringValue = value
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: tf)
        }
        try await Task.sleep(for: .milliseconds(25))
    }

    private func frame(of object: NSObject) -> NSRect {
        (object as? NSAccessibilityElementProtocol)?.accessibilityFrame() ?? .zero
    }

    @Test("ArchivedAgentsView supports narrow 375pt and Mac 520pt layouts with 44pt targets and zero button overlap", arguments: [375, 520])
    func responsiveCardLayoutAndTouchTargets(width: Double) async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        let entry = makeSummary(
            title: "Long conversation title investigating multi-host archive reconciliation edge case",
            note: "Verified on macOS and iOS narrow viewport",
            isPinned: true
        )
        let rev = UUID()
        let access = ArchivedAgentsAccess(
            revision: { rev },
            list: { _, _ in
                ArchivedAgentsPage(revision: rev, entries: [entry], offset: 0, totalCount: 1, hasMore: false)
            },
            setPinned: { _, _ in entry },
            setNote: { _, _ in entry },
            delete: { _ in },
            resume: { _, _ in
                ArchivedAgentLaunchResult(roomID: entry.roomID, roomName: entry.roomName, windowID: "@1", paneID: "%1")
            },
            fork: { _, _ in
                ArchivedAgentLaunchResult(roomID: entry.roomID, roomName: entry.roomName, windowID: "@2", paneID: "%2")
            }
        )

        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: width, height: 640),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: ArchivedAgentsView(
                access: access,
                title: "ctrlx",
                isHiddenRoomPreview: true,
                highlightedEntryID: entry.id,
                close: { }
            )
            .environment(\.dynamicTypeSize, width <= 375 ? .accessibility1 : .large)
            .frame(width: width, height: 640)
            .transaction { $0.disablesAnimations = true }
        )
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        _ = try await waitForElement(identifier: "archived-agents-hidden-room-banner", in: window)
        let resumeBtn = try await waitForElement(identifier: "archived-agent-resume-\(entry.id.uuidString)", in: window)
        let forkBtn = try await waitForElement(identifier: "archived-agent-fork-\(entry.id.uuidString)", in: window)
        let pinBtn = try await waitForElement(identifier: "archived-agent-pin-\(entry.id.uuidString)", in: window)
        let noteBtn = try await waitForElement(identifier: "archived-agent-edit-note-\(entry.id.uuidString)", in: window)
        let deleteBtn = try await waitForElement(identifier: "archived-agent-delete-\(entry.id.uuidString)", in: window)

        let buttons = [resumeBtn, forkBtn, pinBtn, noteBtn, deleteBtn]
        let frames = buttons.map(frame(of:))

        for rect in frames {
            #expect(rect.width >= 43.5)
            #expect(rect.height >= 43.5)
        }
        // Verify pairwise non-overlap across all 5 action buttons!
        for i in 0..<frames.count {
            for j in (i + 1)..<frames.count {
                let intersection = frames[i].intersection(frames[j])
                #expect(intersection.isNull || intersection.width <= 1 || intersection.height <= 1)
            }
        }
    }

    @Test("Inline note save failure keeps editor and draft intact; Load More appends second page")
    func noteSaveFailurePreservesDraftAndPaginationLoadsMore() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        let first = makeSummary(title: "Entry One", note: "Original note")
        let second = makeSummary(title: "Entry Two")
        let rev = UUID()
        var failSave = true
        var savedNotes: [String?] = []

        let access = ArchivedAgentsAccess(
            revision: { rev },
            list: { offset, _ in
                if offset == 0 {
                    return ArchivedAgentsPage(revision: rev, entries: [first], offset: 0, totalCount: 2, hasMore: true)
                }
                return ArchivedAgentsPage(revision: rev, entries: [second], offset: 1, totalCount: 2, hasMore: false)
            },
            setPinned: { _, _ in first },
            setNote: { _, note in
                savedNotes.append(note)
                if failSave {
                    throw ArchivedAgentsWire.Failure("Host disk unavailable")
                }
                var updated = first
                updated.note = note
                return updated
            },
            delete: { _ in },
            resume: { _, _ in ArchivedAgentLaunchResult(roomID: first.roomID, roomName: "ctrlx", windowID: "@1", paneID: "%1") },
            fork: { _, _ in ArchivedAgentLaunchResult(roomID: first.roomID, roomName: "ctrlx", windowID: "@2", paneID: "%2") }
        )

        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 580, height: 600),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: ArchivedAgentsView(access: access, title: "ctrlx", close: { })
                .frame(width: 580, height: 600)
                .transaction { $0.disablesAnimations = true }
        )
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        // Open inline note editor and trigger a failed save -> editor stays open and error banner appears.
        try await press("archived-agent-edit-note-\(first.id.uuidString)", in: window)
        _ = try await waitForElement(identifier: "archived-agent-note-field-\(first.id.uuidString)", in: window)
        try await press("archived-agent-note-save-\(first.id.uuidString)", in: window)
        _ = try await waitForElement(identifier: "archived-agents-error-banner", in: window)
        // Editor field is STILL present so the draft was preserved!
        #expect(element(identifier: "archived-agent-note-field-\(first.id.uuidString)", in: window) != nil)

        // Retry save when Host recovers -> succeeds and closes editor.
        failSave = false
        try await press("archived-agent-note-save-\(first.id.uuidString)", in: window)
        #expect(savedNotes.count == 2)

        // Load More appends second entry without dropping first.
        try await press("archived-agents-load-more", in: window)
        _ = try await waitForElement(identifier: "archived-agent-card-\(second.id.uuidString)", in: window)
        #expect(element(identifier: "archived-agent-card-\(first.id.uuidString)", in: window) != nil)
    }

    @Test("RoomSwitcherView keeps empty query unchanged and previews hidden-room archived hits without launching")
    func roomSwitcherArchivedSearchAndHiddenRoomPreview() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        let roomItem = RoomSwitcherItem(id: .local(sessionName: "main"), name: "main", title: "Main", host: "This Mac")
        let hiddenArchive = makeSummary(roomName: "retired-proj", title: "Production hotfix")
        let archivedHit = RoomSwitcherArchivedResult(
            hostID: nil,
            hostName: "This Mac",
            summary: hiddenArchive,
            isHiddenRoom: true
        )

        var searchQueries: [String] = []
        var selectedRooms: [SidebarRoomSelection] = []
        var previewedArchived: [RoomSwitcherArchivedResult] = []

        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 480, height: 420),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: RoomSwitcherView(
                items: [roomItem],
                current: .local(sessionName: "main"),
                onSelect: { selectedRooms.append($0) },
                searchArchived: { query in
                    searchQueries.append(query)
                    if query == "stale" {
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                    return [archivedHit]
                },
                onSelectArchived: { previewedArchived.append($0) },
                archivedSearchDebounce: .milliseconds(20)
            )
            .transaction { $0.disablesAnimations = true }
        )
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        // Empty query -> archived section MUST NOT appear and search callback MUST NOT fire!
        _ = try await waitForElement(identifier: "session-switcher-result-local-main", in: window)
        try await Task.sleep(for: .milliseconds(60))
        #expect(searchQueries.isEmpty)
        #expect(element(identifier: "session-switcher-archived-section", in: window) == nil)

        // Type query into search field -> debounced archived search shows hidden room result.
        try await setSearchQuery("hotfix", in: window)

        _ = try await waitForElement(identifier: archivedHit.accessibilityID, in: window)
        try await press(archivedHit.accessibilityID, in: window)

        #expect(previewedArchived == [archivedHit])
        #expect(selectedRooms.isEmpty) // Did NOT directly recreate or switch to the hidden room!
    }

    @Test("RoomSwitcherView discards stale out-of-order archived search responses")
    func roomSwitcherDiscardsStaleArchivedResults() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        let roomItem = RoomSwitcherItem(id: .local(sessionName: "main"), name: "main", title: "Main", host: "This Mac")
        let slowResult = RoomSwitcherArchivedResult(
            hostID: nil,
            hostName: "This Mac",
            summary: makeSummary(title: "Stale slow match"),
            isHiddenRoom: false
        )
        let fastResult = RoomSwitcherArchivedResult(
            hostID: nil,
            hostName: "This Mac",
            summary: makeSummary(title: "Fresh fast match"),
            isHiddenRoom: false
        )

        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 480, height: 420),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: RoomSwitcherView(
                items: [roomItem],
                current: .local(sessionName: "main"),
                onSelect: { _ in },
                searchArchived: { query in
                    if query == "slow" {
                        try? await Task.sleep(for: .milliseconds(250))
                        return [slowResult]
                    }
                    return [fastResult]
                },
                onSelectArchived: { _ in },
                archivedSearchDebounce: .milliseconds(10)
            )
            .transaction { $0.disablesAnimations = true }
        )
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        // Start slow query, wait just past debounce so it enters searchArchived, then supersede with fast query!
        try await setSearchQuery("slow", in: window)
        try await Task.sleep(for: .milliseconds(35))
        try await setSearchQuery("fast", in: window)

        _ = try await waitForElement(identifier: fastResult.accessibilityID, in: window)
        // Wait beyond slow query's 250ms completion to verify stale result never overwrites fast result.
        try await Task.sleep(for: .milliseconds(300))
        #expect(element(identifier: fastResult.accessibilityID, in: window) != nil)
        #expect(element(identifier: slowResult.accessibilityID, in: window) == nil)
    }

    @Test("ArchivedAgentsView auto-loads subsequent pages for highlighted global-search targets and in-panel search")
    func paginationAutoLoadsForHighlightedTargetAndSearch() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        let page1Entry = makeSummary(title: "Page One Entry")
        let page2Entry = makeSummary(title: "Needle On Page Two", note: "deep-archive-hit")
        let rev = UUID()
        var requestedOffsets: [Int] = []

        let access = ArchivedAgentsAccess(
            revision: { rev },
            list: { offset, _ in
                requestedOffsets.append(offset)
                if offset == 0 {
                    return ArchivedAgentsPage(revision: rev, entries: [page1Entry], offset: 0, totalCount: 2, hasMore: true)
                }
                return ArchivedAgentsPage(revision: rev, entries: [page2Entry], offset: 1, totalCount: 2, hasMore: false)
            },
            setPinned: { _, _ in page1Entry },
            setNote: { _, _ in page1Entry },
            delete: { _ in },
            resume: { _, _ in ArchivedAgentLaunchResult(roomID: page1Entry.roomID, roomName: "ctrlx", windowID: "@1", paneID: "%1") },
            fork: { _, _ in ArchivedAgentLaunchResult(roomID: page1Entry.roomID, roomName: "ctrlx", windowID: "@2", paneID: "%2") }
        )

        // 1. Global search highlighted entry lives on page 2 -> automatically fetches page 2 and renders target card!
        let highlightWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 560, height: 600),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        highlightWindow.isReleasedWhenClosed = false
        highlightWindow.contentView = NSHostingView(
            rootView: ArchivedAgentsView(
                access: access,
                title: "ctrlx",
                highlightedEntryID: page2Entry.id,
                close: { }
            )
            .frame(width: 560, height: 600)
            .transaction { $0.disablesAnimations = true }
        )
        highlightWindow.orderBack(nil)
        defer {
            highlightWindow.contentView = nil
            highlightWindow.close()
        }

        _ = try await waitForElement(identifier: "archived-agent-card-\(page2Entry.id.uuidString)", in: highlightWindow)
        #expect(requestedOffsets.contains(1))

        // 2. In-panel search matching an entry only on page 2 -> automatically scans remaining pages instead of empty state!
        requestedOffsets.removeAll()
        let searchWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 560, height: 600),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        searchWindow.isReleasedWhenClosed = false
        searchWindow.contentView = NSHostingView(
            rootView: ArchivedAgentsView(access: access, title: "ctrlx", close: { })
                .frame(width: 560, height: 600)
                .transaction { $0.disablesAnimations = true }
        )
        searchWindow.orderBack(nil)
        defer {
            searchWindow.contentView = nil
            searchWindow.close()
        }

        _ = try await waitForElement(identifier: "archived-agent-card-\(page1Entry.id.uuidString)", in: searchWindow)
        #expect(requestedOffsets == [0])

        try await setSearchQuery("deep-archive-hit", fieldIdentifier: "archived-agents-search", in: searchWindow)
        _ = try await waitForElement(identifier: "archived-agent-card-\(page2Entry.id.uuidString)", in: searchWindow)
        #expect(element(identifier: "archived-agents-empty", in: searchWindow) == nil)
    }

    @Test("RoomSwitcherView immediately revokes stale archived results when switching queries")
    func roomSwitcherRevokesStaleArchivedSelectionWhileSwitchingQuery() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        let roomItem = RoomSwitcherItem(id: .local(sessionName: "main"), name: "main", title: "Main", host: "This Mac")
        let alphaHit = RoomSwitcherArchivedResult(
            hostID: nil,
            hostName: "This Mac",
            summary: makeSummary(title: "Alpha archived tab"),
            isHiddenRoom: false
        )
        let betaHit = RoomSwitcherArchivedResult(
            hostID: nil,
            hostName: "This Mac",
            summary: makeSummary(title: "Beta archived tab"),
            isHiddenRoom: false
        )

        var betaContinuation: CheckedContinuation<[RoomSwitcherArchivedResult], Never>?
        var openedArchived: [RoomSwitcherArchivedResult] = []

        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 480, height: 420),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: RoomSwitcherView(
                items: [roomItem],
                current: .local(sessionName: "main"),
                onSelect: { _ in },
                searchArchived: { query in
                    if query == "alpha" {
                        return [alphaHit]
                    }
                    return await withCheckedContinuation { continuation in
                        betaContinuation = continuation
                    }
                },
                onSelectArchived: { openedArchived.append($0) },
                archivedSearchDebounce: .milliseconds(10)
            )
            .transaction { $0.disablesAnimations = true }
        )
        window.orderBack(nil)
        defer {
            betaContinuation?.resume(returning: [])
            window.contentView = nil
            window.close()
        }

        // Query A resolves and renders alphaHit.
        try await setSearchQuery("alpha", in: window)
        _ = try await waitForElement(identifier: alphaHit.accessibilityID, in: window)

        // Switch to query B while B is still pending -> alphaHit MUST immediately disappear and be unselectable!
        try await setSearchQuery("beta", in: window)
        let deadline = ContinuousClock().now + .seconds(1)
        while ContinuousClock().now < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if element(identifier: alphaHit.accessibilityID, in: window) == nil {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(element(identifier: alphaHit.accessibilityID, in: window) == nil)
        #expect(openedArchived.isEmpty)

        // Release query B -> betaHit appears and can be opened cleanly.
        try await Task.sleep(for: .milliseconds(30))
        betaContinuation?.resume(returning: [betaHit])
        betaContinuation = nil
        _ = try await waitForElement(identifier: betaHit.accessibilityID, in: window)
        try await press(betaHit.accessibilityID, in: window)
        #expect(openedArchived == [betaHit])
    }

    @Test("Async note save disables switching Edit Note to another card until save completes")
    func asyncNoteSavePreventsSwitchingCardsMidSave() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        let entryA = makeSummary(title: "Card A", note: "Note A")
        let entryB = makeSummary(title: "Card B", note: "Note B")
        let rev = UUID()
        var saveContinuation: CheckedContinuation<ArchivedAgentTabSummary?, Never>?

        let access = ArchivedAgentsAccess(
            revision: { rev },
            list: { _, _ in
                ArchivedAgentsPage(revision: rev, entries: [entryA, entryB], offset: 0, totalCount: 2, hasMore: false)
            },
            setPinned: { _, _ in entryA },
            setNote: { _, _ in
                await withCheckedContinuation { continuation in
                    saveContinuation = continuation
                }
            },
            delete: { _ in },
            resume: { _, _ in ArchivedAgentLaunchResult(roomID: entryA.roomID, roomName: "ctrlx", windowID: "@1", paneID: "%1") },
            fork: { _, _ in ArchivedAgentLaunchResult(roomID: entryA.roomID, roomName: "ctrlx", windowID: "@2", paneID: "%2") }
        )

        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 580, height: 640),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: ArchivedAgentsView(access: access, title: "ctrlx", close: { })
                .frame(width: 580, height: 640)
                .transaction { $0.disablesAnimations = true }
        )
        window.orderBack(nil)
        defer {
            saveContinuation?.resume(returning: nil)
            window.contentView = nil
            window.close()
        }

        // Open note editor for Card A and initiate an in-flight async save.
        try await press("archived-agent-edit-note-\(entryA.id.uuidString)", in: window)
        _ = try await waitForElement(identifier: "archived-agent-note-field-\(entryA.id.uuidString)", in: window)
        try await press("archived-agent-note-save-\(entryA.id.uuidString)", in: window)

        let waitGate = ContinuousClock().now + .seconds(2)
        while saveContinuation == nil, ContinuousClock().now < waitGate {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(saveContinuation != nil)

        // While A's save is in flight, both Card B's Edit Note button AND Card A's active note TextField must be disabled!
        let editB = try await waitForElement(identifier: "archived-agent-edit-note-\(entryB.id.uuidString)", in: window)
        let fieldA = try await waitForElement(identifier: "archived-agent-note-field-\(entryA.id.uuidString)", in: window)
        let enabledSel = NSSelectorFromString("isAccessibilityEnabled")
        if editB.responds(to: enabledSel), let method = editB.method(for: enabledSel) {
            let isEnabled = unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(editB, enabledSel)
            #expect(!isEnabled)
        }
        if fieldA.responds(to: enabledSel), let method = fieldA.method(for: enabledSel) {
            let isEnabled = unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(fieldA, enabledSel)
            #expect(!isEnabled)
        }
        #expect(element(identifier: "archived-agent-note-field-\(entryB.id.uuidString)", in: window) == nil)

        // Finish A's save -> A closes cleanly and B can now be edited without losing its draft!
        var updatedA = entryA
        updatedA.note = "Saved A"
        saveContinuation?.resume(returning: updatedA)
        saveContinuation = nil

        let closeDeadline = ContinuousClock().now + .seconds(2)
        while ContinuousClock().now < closeDeadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if element(identifier: "archived-agent-note-field-\(entryA.id.uuidString)", in: window) == nil {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await press("archived-agent-edit-note-\(entryB.id.uuidString)", in: window)
        _ = try await waitForElement(identifier: "archived-agent-note-field-\(entryB.id.uuidString)", in: window)
    }

    @Test("Starting search during an in-flight manual pagination awaits page 2 and continues scanning page 3")
    func inFlightManualPaginationContinuesAutoScanWhenSearchStarts() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

        let page1Entry = makeSummary(title: "Page One")
        let page2Entry = makeSummary(title: "Page Two")
        let page3Entry = makeSummary(title: "Page Three Target", note: "third-page-needle")
        let rev = UUID()
        var page2Continuation: CheckedContinuation<ArchivedAgentsPage, Never>?
        var requestedOffsets: [Int] = []

        let access = ArchivedAgentsAccess(
            revision: { rev },
            list: { offset, _ in
                requestedOffsets.append(offset)
                if offset == 0 {
                    return ArchivedAgentsPage(revision: rev, entries: [page1Entry], offset: 0, totalCount: 3, hasMore: true)
                }
                if offset == 1 {
                    return await withCheckedContinuation { continuation in
                        page2Continuation = continuation
                    }
                }
                return ArchivedAgentsPage(revision: rev, entries: [page3Entry], offset: 2, totalCount: 3, hasMore: false)
            },
            setPinned: { _, _ in page1Entry },
            setNote: { _, _ in page1Entry },
            delete: { _ in },
            resume: { _, _ in ArchivedAgentLaunchResult(roomID: page1Entry.roomID, roomName: "ctrlx", windowID: "@1", paneID: "%1") },
            fork: { _, _ in ArchivedAgentLaunchResult(roomID: page1Entry.roomID, roomName: "ctrlx", windowID: "@2", paneID: "%2") }
        )

        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 560, height: 600),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: ArchivedAgentsView(access: access, title: "ctrlx", close: { })
                .frame(width: 560, height: 600)
                .transaction { $0.disablesAnimations = true }
        )
        window.orderBack(nil)
        defer {
            page2Continuation?.resume(returning: ArchivedAgentsPage(revision: rev, entries: [page2Entry], offset: 1, totalCount: 3, hasMore: true))
            window.contentView = nil
            window.close()
        }

        _ = try await waitForElement(identifier: "archived-agent-card-\(page1Entry.id.uuidString)", in: window)

        // Start manual Load More (suspends on page 2).
        try await press("archived-agents-load-more", in: window)
        let waitGate = ContinuousClock().now + .seconds(2)
        while page2Continuation == nil, ContinuousClock().now < waitGate {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(page2Continuation != nil)

        // While page 2 is still in flight, enter search query matching only page 3!
        try await setSearchQuery("third-page-needle", fieldIdentifier: "archived-agents-search", in: window)
        try await Task.sleep(for: .milliseconds(50))

        // Release page 2 -> auto-scan must await page 2's completion and continue to fetch page 3!
        page2Continuation?.resume(returning: ArchivedAgentsPage(revision: rev, entries: [page2Entry], offset: 1, totalCount: 3, hasMore: true))
        page2Continuation = nil

        _ = try await waitForElement(identifier: "archived-agent-card-\(page3Entry.id.uuidString)", in: window)
        #expect(requestedOffsets.contains(2))
        #expect(element(identifier: "archived-agents-empty", in: window) == nil)
    }

    private func findNSTextField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let tf = view as? NSTextField, tf.isEditable {
            return tf
        }
        for sub in view.subviews {
            if let found = findNSTextField(in: sub) {
                return found
            }
        }
        return nil
    }
}
