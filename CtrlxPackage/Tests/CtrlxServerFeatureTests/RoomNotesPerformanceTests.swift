import AppKit
import ConcurrencyExtras
import CtrlxNetworking
import Dependencies
import ImageIO
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
struct RoomNotesPerformanceTests {
    @Test("Thumbnail rendering is bounded and reused across unrelated UI updates")
    func thumbnails() async throws {
        let original = try image()
        let preview = try #require(await RoomNoteThumbnailClient.liveValue.render(original))
        let source = try #require(CGImageSourceCreateWithData(preview as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect((properties[kCGImagePropertyPixelWidth] as? Int ?? 0) == 400)
        #expect((properties[kCGImagePropertyPixelHeight] as? Int ?? 0) == 400)
        #expect(await RoomNoteThumbnailClient.liveValue.render(.init(data: Data([1]), format: .png)) == nil)
        let renders = LockIsolated(0)
        try await withDependencies {
            $0[RoomNoteThumbnailClient.self].render = { _ in renders.withValue { $0 += 1 }
                return preview
            }
        } operation: {
            _ = NSApplication.shared
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 300, height: 200), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            @MainActor
            func root(_ image: RoomNoteImage, label: String) -> some View {
                HStack { RoomNoteThumbnail(image: image)
                    Text(label)
                }
            }
            let hosting = NSHostingView(rootView: root(original, label: "Active"))
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.contentView = nil
                window.close()
            }
            for _ in 0..<100 where renders.value == 0 {
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(renders.value == 1)
            for label in ["Hovered", "Pending Acceptance", "Selected"] {
                hosting.rootView = root(original, label: label)
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
            #expect(renders.value == 1)
            let replacement = RoomNoteImage(data: original.data + Data([0]), format: original.format)
            hosting.rootView = root(replacement, label: "Changed image")
            for _ in 0..<100 where renders.value < 2 {
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(renders.value == 2)
        }
    }

    @Test("State and text-only edits reuse image bodies and take two bounded requests")
    func incrementalTransfers() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            let image = try image()
            for index in 0..<3 {
                _ = try host.apply(.saveContent(id: UUID(), content: .init(blocks: [.text("Note \(index)"), .image(image)]), expectedContent: nil), for: scope)
            }
            var calls = 0, uploaded = 0, downloaded = 0
            let access = RoomNotesAccess.remote(roomID: room, revision: { host.revision }, supportsStatus: { true }, supportsSync: { true }) { request in
                calls += 1
                let outgoing = try RelayPayloadLimits.encodeFrame(.command(.init(paneId: "", command: request.commandType)))
                #expect(outgoing.count <= RoomNotesWire.maximumMessageBytes)
                uploaded += outgoing.count
                let reply = try host.handle(request, senderID: "viewer")
                let incoming = try RelayPayloadLimits.encodeFrame(.commandResponse(.init(commandId: UUID(), success: true, roomNotes: reply)))
                #expect(incoming.count <= RoomNotesWire.maximumMessageBytes)
                downloaded += incoming.count
                return reply
            }
            let loaded = try await access.update(.list, [])
            let note = try #require(loaded.notes.first)
            #expect(loaded.notes == host.notes(for: scope))
            #expect(loaded.revision == host.revision)
            calls = 0
            uploaded = 0
            downloaded = 0
            var start = ContinuousClock.now
            let changed = try await access.update(.setStatus(id: note.id, status: .pendingAcceptance), loaded.notes)
            print("NOTES_OPTIMIZED status: requests=\(calls) upload=\(uploaded) download=\(downloaded) elapsed=\(start.duration(to: .now))")
            #expect(calls == 2 && uploaded < 8_192 && downloaded < 8_192)
            #expect(changed.notes == host.notes(for: scope) && changed.revision == host.revision)
            calls = 0
            uploaded = 0
            downloaded = 0
            let edited = RoomNoteContent(blocks: note.content.blocks + [.text(" text edit")])
            start = .now
            let saved = try await access.update(.saveContent(id: note.id, content: edited, expectedContent: note.content), changed.notes)
            print("NOTES_OPTIMIZED save: requests=\(calls) upload=\(uploaded) download=\(downloaded) elapsed=\(start.duration(to: .now))")
            #expect(calls == 2 && uploaded < 8_192 && downloaded < 8_192)
            #expect(saved.notes == host.notes(for: scope) && saved.revision == host.revision)
            #expect(saved.notes.first?.content == edited && saved.notes.first?.status == .pendingAcceptance)
        }
    }

    @Test("Measure the existing image-note status and save transfer costs")
    func baseline() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let host = AgentNotesStore(), room = UUID()
            let scope = RoomNoteScope(hostID: nil, roomID: room)
            let image = try image()
            for index in 0..<3 {
                _ = try host.apply(.saveContent(id: UUID(), content: .init(blocks: [.text("Note \(index)"), .image(image)]), expectedContent: nil), for: scope)
            }
            var calls = 0, uploaded = 0, downloaded = 0
            let access = RoomNotesAccess.remote(roomID: room, revision: { host.revision }, supportsStatus: { true }) { request in
                calls += 1
                uploaded += try RelayPayloadLimits.encodeFrame(.command(.init(paneId: "", command: request.commandType))).count
                let reply = try host.handle(request, senderID: "viewer")
                downloaded += try RelayPayloadLimits.encodeFrame(.commandResponse(.init(commandId: UUID(), success: true, roomNotes: reply))).count
                return reply
            }
            let notes = try await access.perform(.list)
            let note = try #require(notes.first)
            calls = 0
            uploaded = 0
            downloaded = 0
            var start = ContinuousClock.now
            _ = try await access.perform(.setStatus(id: note.id, status: .pendingAcceptance))
            print("NOTES_BASELINE status: requests=\(calls) upload=\(uploaded) download=\(downloaded) elapsed=\(start.duration(to: .now))")
            calls = 0
            uploaded = 0
            downloaded = 0
            let edited = RoomNoteContent(blocks: note.content.blocks + [.text(" text edit")])
            start = .now
            _ = try await access.perform(.saveContent(id: note.id, content: edited, expectedContent: note.content))
            print("NOTES_BASELINE save: requests=\(calls) upload=\(uploaded) download=\(downloaded) elapsed=\(start.duration(to: .now))")
        }
    }

    @Test("Decoded thumbnail cache skips PNG round-trip, bounds memory, negative-caches corrupt data, and keeps transient fetch errors retryable")
    func decodedThumbnailCacheBehavior() async throws {
        let original = try image()
        let decodedCG = try #require(await RoomNoteThumbnailClient.liveValue.decodeImage(original))
        #expect(decodedCG.width == 400 && decodedCG.height == 400)
        #expect(await RoomNoteThumbnailClient.liveValue.decodeImage(.init(data: Data([1, 2, 3]), format: .png)) == nil)

        let cache = RoomNoteDecodedThumbnailCache(maximumEntries: 2, maximumDecodedBytes: 8 * 1_024 * 1_024)
        let noteA = RoomNote(id: UUID(), text: "A", createdAt: .distantPast, updatedAt: .distantPast, richContent: .init(blocks: [.image(original)]))
        let summaryA = RoomNoteSummary(noteA)
        let idA = try #require(summaryA.imageID)

        var fetchCount = 0
        let first = try await cache.image(for: summaryA) { _ in
            fetchCount += 1
            return original
        }
        #expect(first != nil && fetchCount == 1 && cache.decodeCount == 1 && cache.entryCount == 1)
        #expect(cache.peekImage(for: idA) != nil)

        // Second lookup hits synchronously without fetching or re-decoding.
        let second = try await cache.image(for: summaryA) { _ in
            fetchCount += 1
            return original
        }
        #expect(second != nil && fetchCount == 1 && cache.decodeCount == 1 && cache.cacheHits >= 1)

        // Bounded LRU eviction honors maximumEntries and prefers recently used entries.
        let imageB = try image(seed: 19)
        let imageC = try image(seed: 43)
        let summaryB = RoomNoteSummary(RoomNote(id: UUID(), text: "B", createdAt: .distantPast, updatedAt: .distantPast, richContent: .init(blocks: [.image(imageB)])))
        let summaryC = RoomNoteSummary(RoomNote(id: UUID(), text: "C", createdAt: .distantPast, updatedAt: .distantPast, richContent: .init(blocks: [.image(imageC)])))
        let idB = try #require(summaryB.imageID)
        let idC = try #require(summaryC.imageID)
        _ = try await cache.image(for: summaryB) { _ in imageB }
        _ = cache.cachedImage(for: idA) // Touch A so B is LRU.
        _ = try await cache.image(for: summaryC) { _ in imageC }
        #expect(cache.entryCount == 2)
        #expect(cache.peekImage(for: idA) != nil && cache.peekImage(for: idC) != nil && cache.peekImage(for: idB) == nil)

        // Pruning drops images no longer in the catalog immediately.
        cache.prune(retaining: [idC])
        #expect(cache.entryCount == 1 && cache.peekImage(for: idA) == nil && cache.peekImage(for: idC) != nil)

        // Corrupt bytes are negative-cached so repeated scrolls do not re-fetch or re-decode.
        let corrupt = RoomNoteImage(data: Data([1, 2, 3, 4]), format: .png)
        let corruptSummary = RoomNoteSummary(RoomNote(id: UUID(), text: "Corrupt", createdAt: .distantPast, updatedAt: .distantPast, richContent: .init(blocks: [.image(corrupt)])))
        let corruptID = try #require(corruptSummary.imageID)
        var corruptFetches = 0
        #expect(try await cache.image(for: corruptSummary) { _ in
            corruptFetches += 1
            return corrupt
        } == nil)
        #expect(corruptFetches == 1 && cache.isKnownDecodeFailure(for: corruptID))
        #expect(try await cache.image(for: corruptSummary) { _ in
            corruptFetches += 1
            return corrupt
        } == nil)
        #expect(corruptFetches == 1 && cache.failureHits >= 2)

        // Transient fetch failures are NOT negative-cached and succeed on retry.
        let retryImage = try image(seed: 91)
        let retrySummary = RoomNoteSummary(RoomNote(id: UUID(), text: "Retry", createdAt: .distantPast, updatedAt: .distantPast, richContent: .init(blocks: [.image(retryImage)])))
        let retryID = try #require(retrySummary.imageID)
        var shouldFailFetch = true
        await #expect(throws: RoomNotesWire.Failure.self) {
            _ = try await cache.image(for: retrySummary) { _ in
                if shouldFailFetch {
                    throw RoomNotesWire.Failure("Temporary offline")
                }
                return retryImage
            }
        }
        #expect(!cache.isKnownDecodeFailure(for: retryID))
        shouldFailFetch = false
        #expect(try await cache.image(for: retrySummary) { _ in retryImage } != nil)
    }

    @Test("macOS Notes collection grid reuses cells, isolates hover from selection/scroll, caches thumbnails, and clears narrow dual buttons")
    func macNotesCollectionGridScrollHoverAndReuse() async throws {
        var copied: RoomNoteContent?
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { copied = $0 })
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
            let uniqueImages = try (0..<12).map { try image(seed: UInt32($0 + 13)) }
            let reminder = try #require(RoomNoteDate(year: 2_026, month: 12, day: 25))
            var createdIDs: [UUID] = []
            for index in 0..<72 {
                let id = UUID()
                if index < 36, index.isMultiple(of: 3) {
                    let img = uniqueImages[index / 3]
                    _ = try store.apply(.saveContent(id: id, content: .init(blocks: [.text("Image card \(index)"), .image(img)]), expectedContent: nil), for: scope)
                } else {
                    _ = try store.apply(.save(id: id, text: "Text card \(index)", expectedText: nil), for: scope)
                }
                if index == 71 {
                    _ = try store.apply(.setStatus(id: id, status: .pendingAcceptance), for: scope)
                    _ = try store.apply(.setReminderDate(id: id, date: reminder, expectedDate: nil), for: scope)
                }
                createdIDs.append(id)
            }
            let orderedNotes = store.notes(for: scope)
            let baseAccess = store.access(for: scope)
            var thumbnailFetchCounts: [String: Int] = [:]
            let trackedAccess = RoomNotesAccess(
                revision: baseAccess.revision,
                isAvailable: baseAccess.isAvailable,
                supportsImages: baseAccess.supportsImages,
                supportsCompletion: baseAccess.supportsCompletion,
                supportsStatus: baseAccess.supportsStatus,
                supportsDates: baseAccess.supportsDates,
                cachedCatalog: baseAccess.cachedCatalog,
                invalidateCatalog: baseAccess.invalidateCatalog,
                update: baseAccess.update,
                load: baseAccess.load,
                content: baseAccess.content,
                thumbnail: { summary in
                    if let key = summary.imageID {
                        thumbnailFetchCounts[key, default: 0] += 1
                    }
                    return try await baseAccess.thumbnail(summary)
                },
                perform: baseAccess.perform
            )
            let sender = RoomNoteTerminalSender(canSendImages: { true }) {
                RoomNoteTerminalTarget(canSendImages: true) { _ in }
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 880, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: RoomNotesView(
                access: trackedAccess,
                title: "Large Room",
                newNote: false,
                terminalSender: sender,
                close: { }
            ).transaction { $0.disablesAnimations = true })
            window.contentView = host
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            var collectionView: NSCollectionView?
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if let cv = findCollectionView(host), !cv.visibleItems().isEmpty {
                    collectionView = cv
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            let cv = try #require(collectionView)
            let scrollView = try #require(cv.enclosingScrollView)

            // Cell reuse keeps instantiated visible items bounded well below the 72-item dataset.
            #expect(cv.numberOfItems(inSection: 0) == 72)
            #expect(cv.visibleItems().count < 30)

            // Scroll partway down, then hover another visible card: hover must NOT change selection or fight scroll.
            let midY: CGFloat = 1_200
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: midY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            host.layoutSubtreeIfNeeded()
            let hoveredItem = try #require(cv.visibleItems().last)
            let hoveredCard = try #require(hoveredItem.view.subviews.first as? RoomNoteCardContainerView)
            let dummyEvent = try #require(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, subtype: 0, data1: 0, data2: 0))
            hoveredCard.mouseEntered(with: dummyEvent)
            #expect(hoveredCard.isHovered)
            #expect(abs(scrollView.contentView.bounds.origin.y - midY) < 1)

            // Cmd+C still copies keyboard-selected note 0 (hover did not hijack selection).
            let cmdC = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8))
            #expect(window.performKeyEquivalent(with: cmdC))
            for _ in 0..<100 where copied == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(copied?.plainText == orderedNotes[0].text)
            hoveredCard.mouseExited(with: dummyEvent)
            #expect(!hoveredCard.isHovered)

            // Wait for transient copy contentRequest to clear and re-enable card interactions.
            var activeCard: RoomNoteCardContainerView?
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if
                    let candidate = cv.visibleItems().last?.view.subviews.first as? RoomNoteCardContainerView,
                    candidate.isInteractionEnabled {
                    activeCard = candidate
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            let menuCard = try #require(activeCard)

            // Context menu builds lazily with expected actions.
            let menu = try #require(menuCard.menu(for: dummyEvent))
            let titles = menu.items.map(\.title)
            #expect(titles.contains("Open") && titles.contains("Copy") && titles.contains("Send to Terminal") && titles.contains("Delete"))

            // Repeated down+up scroll fetches each unique imageID at most once (decoded thumbnail cache hit).
            let positions = Array(stride(from: CGFloat(0), through: 3_600, by: 400)) + Array(stride(from: CGFloat(3_600), through: 0, by: -400))
            for y in positions {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(!thumbnailFetchCounts.isEmpty)
            for (_, count) in thumbnailFetchCounts {
                #expect(count == 1)
            }

            // Narrow width (520pt, 2 columns): first card (pending + reminder) clears dual 44x44 buttons without overlap.
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            window.setContentSize(NSSize(width: 520, height: 420))
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            host.layoutSubtreeIfNeeded()
            let firstItem = try #require(cv.item(at: IndexPath(item: 0, section: 0)))
            let firstCard = try #require(firstItem.view.subviews.first as? RoomNoteCardContainerView)
            let axChildren = try #require(firstCard.accessibilityChildren() as? [NSView])
            let reminderView = try #require(axChildren.first { $0.accessibilityIdentifier() == "agent-note-card-reminder" })
            let revertView = try #require(axChildren.first { $0.accessibilityIdentifier() == "agent-note-revert-\(orderedNotes[0].id)" })
            let doneView = try #require(axChildren.first { $0.accessibilityIdentifier() == "agent-note-done-\(orderedNotes[0].id)" })
            #expect(revertView.accessibilityFrame().width >= 44 && revertView.accessibilityFrame().height >= 44)
            #expect(doneView.accessibilityFrame().width >= 44 && doneView.accessibilityFrame().height >= 44)
            #expect(revertView.accessibilityFrame().maxX <= doneView.accessibilityFrame().minX)
            #expect(reminderView.accessibilityFrame().maxX <= revertView.accessibilityFrame().minX)
            #expect(!reminderView.accessibilityFrame().intersects(revertView.accessibilityFrame()))
            #expect(!reminderView.accessibilityFrame().intersects(doneView.accessibilityFrame()))
        }
    }

    @Test("Context menu and accessibility actions stay pinned to their captured note across cell reuse and status drift")
    func contextMenuAndAccessibilityActionsStayPinnedAcrossCellReuse() async throws {
        var copied: RoomNoteContent?
        var sent: [RoomNoteContent] = []
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { copied = $0 })
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
            for index in 0..<12 {
                _ = try store.apply(.save(id: UUID(), text: "Filler \(index)", expectedText: nil), for: scope)
            }
            let idA = UUID()
            _ = try store.apply(.save(id: idA, text: "Note A", expectedText: nil), for: scope)
            _ = try store.apply(.setStatus(id: idA, status: .pendingAcceptance), for: scope)

            let sender = RoomNoteTerminalSender(canSendImages: { true }) {
                RoomNoteTerminalTarget(canSendImages: true) { content in
                    sent.append(content)
                }
            }
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 520), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: RoomNotesView(
                access: store.access(for: scope),
                title: "Reuse Safety",
                newNote: false,
                terminalSender: sender,
                close: { }
            ).transaction { $0.disablesAnimations = true })
            window.contentView = host
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            let cv = try await waitForCollectionView(in: host)
            let item0 = try #require(cv.item(at: IndexPath(item: 0, section: 0)))
            let card0 = try #require(item0.view.subviews.first as? RoomNoteCardContainerView)
            #expect(card0.accessibilityIdentifier() == "agent-note-open-\(idA)")

            let dummyEvent = try #require(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, subtype: 0, data1: 0, data2: 0))
            let menuForA = try #require(card0.menu(for: dummyEvent))
            let axActionsForA = try #require(card0.accessibilityCustomActions())

            // Simulate another device inserting 16 newer notes, pushing Note A offscreen so card0 is reused for a different note.
            for index in 0..<15 {
                _ = try store.apply(.save(id: UUID(), text: "Concurrent \(index)", expectedText: nil), for: scope)
            }
            let idNew = UUID()
            _ = try store.apply(.save(id: idNew, text: "Note New", expectedText: nil), for: scope)
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                let reusedID = card0.accessibilityIdentifier()
                if cv.numberOfItems(inSection: 0) == 29, reusedID != "agent-note-open-\(idA)" {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(cv.numberOfItems(inSection: 0) == 29)
            #expect(card0.accessibilityIdentifier() != "agent-note-open-\(idA)")

            // Invoking Copy on the previously opened menu must still copy Note A, never the reused card's note.
            let copyIndex = try #require(menuForA.items.firstIndex { $0.title == "Copy" })
            menuForA.performActionForItem(at: copyIndex)
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if
                    copied != nil,
                    let topCard = cv.item(at: IndexPath(item: 0, section: 0))?.view.subviews.first as? RoomNoteCardContainerView,
                    topCard.isInteractionEnabled {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(copied?.plainText == "Note A")

            // Concurrent status drift: Note New starts Active at index 0; capture its menu, advance it remotely to Pending,
            // then trigger the stale "Mark Pending Acceptance" item — it must NOT double-advance to Done.
            let cardForNew = try #require(cv.item(at: IndexPath(item: 0, section: 0))?.view.subviews.first as? RoomNoteCardContainerView)
            #expect(cardForNew.accessibilityIdentifier() == "agent-note-open-\(idNew)")
            let menuForNew = try #require(cardForNew.menu(for: dummyEvent))
            let advanceNewIndex = try #require(menuForNew.items.firstIndex { $0.title == RoomNoteStatus.pendingAcceptance.actionTitle })
            _ = try store.apply(.setStatus(id: idNew, status: .pendingAcceptance), for: scope)
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if
                    let updatedCardForNew = cv.item(at: IndexPath(item: 0, section: 0))?.view.subviews.first as? RoomNoteCardContainerView,
                    updatedCardForNew.accessibilityIdentifier() == "agent-note-open-\(idNew)",
                    (updatedCardForNew.accessibilityValue() as? String)?.contains("Pending Acceptance") == true {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            menuForNew.performActionForItem(at: advanceNewIndex)
            try await Task.sleep(for: .milliseconds(60))
            #expect(store.notes(for: scope).first(where: { $0.id == idNew })?.status == .pendingAcceptance)

            // Preserved normal path: a fresh menu on index 0 (Note New) still copies Note New.
            copied = nil
            let liveCardForNew = try #require(cv.item(at: IndexPath(item: 0, section: 0))?.view.subviews.first as? RoomNoteCardContainerView)
            #expect(liveCardForNew.accessibilityIdentifier() == "agent-note-open-\(idNew)")
            let freshMenu = try #require(liveCardForNew.menu(for: dummyEvent))
            let freshCopyIndex = try #require(freshMenu.items.firstIndex { $0.title == "Copy" })
            freshMenu.performActionForItem(at: freshCopyIndex)
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if
                    copied != nil,
                    let topCard = cv.item(at: IndexPath(item: 0, section: 0))?.view.subviews.first as? RoomNoteCardContainerView,
                    topCard.isInteractionEnabled {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(copied?.plainText == "Note New")

            // Move Note A to Done remotely; stale menu Delete/Revert and stale AX Revert must safely no-op.
            _ = try store.apply(.setStatus(id: idA, status: .done), for: scope)
            for _ in 0..<100 where cv.numberOfItems(inSection: 0) != 28 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            let deleteAIndex = try #require(menuForA.items.firstIndex { $0.title == "Delete" })
            let revertAIndex = try #require(menuForA.items.firstIndex { $0.title == RoomNoteStatus.active.revertActionTitle })
            menuForA.performActionForItem(at: deleteAIndex)
            menuForA.performActionForItem(at: revertAIndex)
            let axRevertA = try #require(axActionsForA.first { $0.name == RoomNoteStatus.active.revertActionTitle })
            #expect(axRevertA.handler?() == false)
            try await Task.sleep(for: .milliseconds(60))
            let remaining = store.notes(for: scope)
            #expect(remaining.count == 29)
            #expect(remaining.first(where: { $0.id == idA })?.status == .done)
            #expect(remaining.contains { $0.id == idNew })

            // Concurrent body edit: stale menu Send to Terminal and stale AX Send must reject unreviewed body changes.
            let cardBeforeBodyEdit = try #require(cv.item(at: IndexPath(item: 0, section: 0))?.view.subviews.first as? RoomNoteCardContainerView)
            #expect(cardBeforeBodyEdit.accessibilityIdentifier() == "agent-note-open-\(idNew)")
            let menuBeforeBodyEdit = try #require(cardBeforeBodyEdit.menu(for: dummyEvent))
            let staleMenuSendIndex = try #require(menuBeforeBodyEdit.items.firstIndex { $0.title == "Send to Terminal" })
            let staleAXSendBeforeEdit = try #require(cardBeforeBodyEdit.accessibilityCustomActions()?.first { $0.name == "Send to Terminal" })
            _ = try store.apply(.save(id: idNew, text: "Edited unreviewed single line", expectedText: "Note New"), for: scope)
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if
                    let editedCard = cv.item(at: IndexPath(item: 0, section: 0))?.view.subviews.first as? RoomNoteCardContainerView,
                    editedCard.accessibilityIdentifier() == "agent-note-open-\(idNew)",
                    editedCard.accessibilityLabel()?.contains("Edited unreviewed single line") == true {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            menuBeforeBodyEdit.performActionForItem(at: staleMenuSendIndex)
            #expect(staleAXSendBeforeEdit.handler?() == false)
            try await Task.sleep(for: .milliseconds(60))
            #expect(sent.isEmpty)

            // Restore Note A back to Active with a reminder date (status & reminder changed, contentID unchanged):
            // stale menu Send to Terminal must still target Note A (preserved pure-status/reminder path).
            // Note: Sending to terminal intentionally closes the overlay, so run menu Send and AX Send in separate panels.
            let reminderForA = try #require(RoomNoteDate(year: 2_026, month: 12, day: 25))
            _ = try store.apply(.setStatus(id: idA, status: .active), for: scope)
            _ = try store.apply(.setReminderDate(id: idA, date: reminderForA, expectedDate: nil), for: scope)
            for _ in 0..<100 where cv.numberOfItems(inSection: 0) != 29 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            let sendIndex = try #require(menuForA.items.firstIndex { $0.title == "Send to Terminal" })
            menuForA.performActionForItem(at: sendIndex)
            for _ in 0..<100 where sent.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(sent.last?.plainText == "Note A")

            // Fresh panel for pinned AX Send: accepts cell reuse + pure status change, rejects concurrent body edit.
            let axHost = NSHostingView(rootView: RoomNotesView(
                access: store.access(for: scope),
                title: "AX Send Reuse Safety",
                newNote: false,
                terminalSender: sender,
                close: { }
            ).transaction { $0.disablesAnimations = true })
            window.contentView = axHost
            let axCV = try await waitForCollectionView(in: axHost)
            let axTopCard = try #require(axCV.item(at: IndexPath(item: 0, section: 0))?.view.subviews.first as? RoomNoteCardContainerView)
            #expect(axTopCard.accessibilityIdentifier() == "agent-note-open-\(idA)")
            let pinnedAXSend = try #require(axTopCard.accessibilityCustomActions()?.first { $0.name == "Send to Terminal" })
            // Pure status change (contentID unchanged) + cell reuse via 16 newer notes still allows AX Send for Note A.
            _ = try store.apply(.setStatus(id: idA, status: .pendingAcceptance), for: scope)
            for index in 0..<16 {
                _ = try store.apply(.save(id: UUID(), text: "AX Concurrent \(index)", expectedText: nil), for: scope)
            }
            for _ in 0..<100 {
                axHost.layoutSubtreeIfNeeded()
                if axCV.numberOfItems(inSection: 0) == 45, axTopCard.accessibilityIdentifier() != "agent-note-open-\(idA)" {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(axTopCard.accessibilityIdentifier() != "agent-note-open-\(idA)")
            #expect(pinnedAXSend.handler?() == true)
            for _ in 0..<100 where sent.count < 2 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(sent.last?.plainText == "Note A")
        }
    }

    @Test("macOS grid preserves scroll offset across reminder toggles and scrolls to deep selected note on return")
    func macGridPreservesScrollOnReminderToggleAndRestoresDeepSelectionOnReturn() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
            for index in 0..<60 {
                _ = try store.apply(.save(id: UUID(), text: "Scroll preservation note \(index)", expectedText: nil), for: scope)
            }
            let orderedNotes = store.notes(for: scope)
            let reminder = try #require(RoomNoteDate(year: 2_026, month: 12, day: 25))

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 840, height: 520), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: RoomNotesView(
                access: store.access(for: scope),
                title: "Scroll Preservation",
                newNote: false,
                close: { }
            ).transaction { $0.disablesAnimations = true })
            window.contentView = host
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            let cv = try await waitForCollectionView(in: host)
            let scrollView = try #require(cv.enclosingScrollView)
            let initialCollectionViewID = ObjectIdentifier(cv)

            // Scroll deep into the Active list before any reminder exists.
            let targetY: CGFloat = 1_100
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            host.layoutSubtreeIfNeeded()
            #expect(abs(scrollView.contentView.bounds.origin.y - targetY) < 2)

            // Adding the first active reminder must NOT recreate NSCollectionView or lose scroll offset.
            _ = try store.apply(.setReminderDate(id: orderedNotes[0].id, date: reminder, expectedDate: nil), for: scope)
            for _ in 0..<10 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            let afterAddCV = try #require(findCollectionView(host))
            #expect(ObjectIdentifier(afterAddCV) == initialCollectionViewID)
            #expect(abs(scrollView.contentView.bounds.origin.y - targetY) < 10)

            // Removing the last active reminder must ALSO keep NSCollectionView identity and scroll offset.
            _ = try store.apply(.setReminderDate(id: orderedNotes[0].id, date: nil, expectedDate: reminder), for: scope)
            for _ in 0..<10 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            let afterRemoveCV = try #require(findCollectionView(host))
            #expect(ObjectIdentifier(afterRemoveCV) == initialCollectionViewID)
            #expect(abs(scrollView.contentView.bounds.origin.y - targetY) < 10)

            // Open a deep note (index 45) far below the fold, then press Back to remount the list.
            let deepIndex = 45
            let deepNote = orderedNotes[deepIndex]
            let deepAttrs = try #require(cv.layoutAttributesForItem(at: IndexPath(item: deepIndex, section: 0)))
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, deepAttrs.frame.minY - 40)))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            host.layoutSubtreeIfNeeded()
            try await press("agent-note-open-\(deepNote.id)", in: window)

            // Wait for the editor to mount while the list grid remains mounted (hidden/non-interactive) to preserve scroll offset.
            _ = try await waitFor("agent-note-back", in: window)
            let hiddenCV = try #require(findCollectionView(host))
            #expect(ObjectIdentifier(hiddenCV) == initialCollectionViewID)
            #expect(element("agent-note-open-\(deepNote.id)", in: window) == nil)

            // Return to the list: the retained NSCollectionView keeps the deep note visible without jumping to top.
            try await press("agent-note-back", in: window)
            let returnedCV = try await waitForCollectionView(in: host)
            #expect(ObjectIdentifier(returnedCV) == initialCollectionViewID)
            let returnedScrollView = try #require(returnedCV.enclosingScrollView)
            var visibleAfterReturn = false
            for _ in 0..<60 {
                host.layoutSubtreeIfNeeded()
                if
                    let attrs = returnedCV.layoutAttributesForItem(at: IndexPath(item: deepIndex, section: 0)),
                    returnedScrollView.contentView.bounds.intersects(attrs.frame),
                    returnedScrollView.contentView.bounds.origin.y > 500 {
                    visibleAfterReturn = true
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(visibleAfterReturn)
        }
    }

    @Test("Leaving the list or scrolling offscreen cancels in-flight remote thumbnails and frees shared cache slots")
    func leavingListAndScrollingOffscreenCancelsInFlightRemoteThumbnails() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore()
            let sharedCache = RoomNotesMemoryCache()
            let roomA = UUID(), roomB = UUID()
            let scopeA = RoomNoteScope(hostID: nil, roomID: roomA)
            let scopeB = RoomNoteScope(hostID: nil, roomID: roomB)

            for index in 0..<4 {
                let img = try image(seed: UInt32(100 + index))
                _ = try store.apply(.saveContent(id: UUID(), content: .init(blocks: [.text("Room A \(index)"), .image(img)]), expectedContent: nil), for: scopeA)
            }
            let imageB = try image(seed: 205)
            _ = try store.apply(.saveContent(id: UUID(), content: .init(blocks: [.text("Room B 0"), .image(imageB)]), expectedContent: nil), for: scopeB)
            let summaryB = try RoomNoteSummary(#require(store.notes(for: scopeB).first))

            let roomAGate = TestGate<RoomNotesReply>()
            let accessA = RoomNotesAccess.remote(
                roomID: roomA,
                revision: { store.revision },
                supportsStatus: { true },
                supportsCatalog: { true },
                cache: sharedCache
            ) { request in
                if case .thumbnail = request.operation {
                    return try await roomAGate.wait()
                }
                return try await store.handleRequest(request, senderID: "viewer")
            }
            let accessB = RoomNotesAccess.remote(
                roomID: roomB,
                revision: { store.revision },
                supportsStatus: { true },
                supportsCatalog: { true },
                cache: sharedCache
            ) { request in
                try await store.handleRequest(request, senderID: "viewer")
            }

            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 760, height: 520), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: RoomNotesView(
                access: accessA,
                title: "Room A",
                newNote: false,
                close: { }
            ).transaction { $0.disablesAnimations = true })
            window.contentView = host
            window.orderBack(nil)
            defer {
                roomAGate.cancelAll()
                window.contentView = nil
                window.close()
            }

            // Wait until Room A occupies both shared remote thumbnail slots.
            _ = try await waitForCollectionView(in: host)
            for _ in 0..<100 where roomAGate.startedCount < 2 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(roomAGate.startedCount == 2)

            // Start a Room B thumbnail load; it must be queued while Room A holds both slots.
            let roomBResult = TestResultBox<RoomNoteImage?>()
            let roomBTask = Task { @MainActor in
                do {
                    roomBResult.outcome = try .success(await accessB.thumbnail(summaryB))
                } catch {
                    roomBResult.outcome = .failure(error)
                }
            }
            defer { roomBTask.cancel() }
            try await Task.sleep(for: .milliseconds(60))
            #expect(roomBResult.outcome == nil)

            // Leave Room A's list into the editor (dismantleNSView): Room A's requests must cancel and unblock Room B.
            try await press("agent-notes-footer-new", in: window)
            for _ in 0..<100 where roomBResult.outcome == nil {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            let roomBOutcome = try #require(roomBResult.outcome)
            let roomBImage = try roomBOutcome.get()
            #expect(roomBImage != nil)
            #expect(roomAGate.cancelledCount >= 2)

            // Sibling offscreen path: scrolling items offscreen cancels their pending fetches, and scrolling back resumes them.
            let scrollRoom = UUID()
            let scrollScope = RoomNoteScope(hostID: nil, roomID: scrollRoom)
            for index in 0..<30 {
                _ = try store.apply(.save(id: UUID(), text: "Filler \(index)", expectedText: nil), for: scrollScope)
            }
            let topImg = try image(seed: 311)
            let topID = UUID()
            _ = try store.apply(.saveContent(id: topID, content: .init(blocks: [.text("Top image"), .image(topImg)]), expectedContent: nil), for: scrollScope)

            var topFetchStarts = 0
            var gateTopFetch = true
            let topGate = TestGate<RoomNotesReply>()
            defer { topGate.cancelAll() }
            let scrollCache = RoomNotesMemoryCache()
            let scrollAccess = RoomNotesAccess.remote(
                roomID: scrollRoom,
                revision: { store.revision },
                supportsStatus: { true },
                supportsCatalog: { true },
                cache: scrollCache
            ) { request in
                if case .thumbnail = request.operation {
                    topFetchStarts += 1
                    if gateTopFetch {
                        return try await topGate.wait()
                    }
                }
                return try await store.handleRequest(request, senderID: "viewer")
            }

            let scrollHost = NSHostingView(rootView: RoomNotesView(
                access: scrollAccess,
                title: "Scroll Cancel",
                newNote: false,
                close: { }
            ).transaction { $0.disablesAnimations = true })
            window.contentView = scrollHost
            let scrollCV = try await waitForCollectionView(in: scrollHost)
            let scrollView = try #require(scrollCV.enclosingScrollView)
            for _ in 0..<100 where topFetchStarts == 0 {
                scrollHost.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(topFetchStarts == 1)

            // Scroll far away so the top card triggers didEndDisplaying and cancels its in-flight fetch.
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: 1_800))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            scrollHost.layoutSubtreeIfNeeded()
            for _ in 0..<100 where topGate.cancelledCount == 0 {
                scrollHost.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(topGate.cancelledCount == 1)

            // Ungate and scroll back to top: willDisplay / reconfigure must resume and load the thumbnail.
            gateTopFetch = false
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            scrollHost.layoutSubtreeIfNeeded()
            for _ in 0..<100 where topFetchStarts < 2 {
                scrollHost.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(topFetchStarts >= 2)
        }
    }

    @Test("Legacy full-read protocol rejects duplicate note IDs cleanly and RoomNotesView tolerates duplicate summaries")
    func legacyFullReadRejectsDuplicateNoteIDsAndViewToleratesDuplicateSummaries() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let duplicateID = UUID()
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let first = RoomNote(id: duplicateID, text: "First copy", createdAt: now, updatedAt: now)
            let second = RoomNote(id: duplicateID, text: "Second copy", createdAt: now, updatedAt: now)
            let malformedPayload = try RoomNotesWire.encode([first, second])

            // Legacy full-read path (supportsSync == false, supportsCatalog == false) must fail with a recoverable error, never trap.
            let legacyAccess = RoomNotesAccess.remote(
                roomID: UUID(),
                revision: { nil },
                supportsStatus: { false },
                supportsSync: { false },
                supportsCatalog: { false }
            ) { _ in
                .chunk(.init(revision: UUID(), offset: 0, total: malformedPayload.count, data: malformedPayload))
            }
            do {
                _ = try await legacyAccess.load(.list)
                Issue.record("Expected duplicate note IDs in legacy full-read payload to fail")
            } catch let failure as RoomNotesWire.Failure {
                #expect(failure.message == "The Host returned duplicate notes.")
            }

            // Preserved path: valid legacy full-read payload decodes cleanly.
            let validNoteA = RoomNote(id: UUID(), text: "Valid A", createdAt: now, updatedAt: now)
            let validNoteB = RoomNote(id: UUID(), text: "Valid B", createdAt: now, updatedAt: now)
            let validPayload = try RoomNotesWire.encode([validNoteA, validNoteB])
            let decoded = try await RoomNotesCoding.decode(validPayload, incremental: false, known: [])
            #expect(decoded.map(\.id) == [validNoteA.id, validNoteB.id])

            // Defensive view guard: duplicate summaries injected directly into RoomNotesView must not trap in colorIndexByID.
            _ = NSApplication.shared
            let duplicateSummaries = [RoomNoteSummary(first), RoomNoteSummary(second)]
            let directAccess = RoomNotesAccess(
                revision: { nil },
                isAvailable: { true },
                supportsImages: { true },
                supportsCompletion: { true },
                supportsStatus: { true },
                supportsDates: { true },
                cachedCatalog: { nil },
                invalidateCatalog: { },
                update: { _, _ in (notes: [first], revision: nil) },
                load: { _ in (notes: duplicateSummaries, revision: nil) },
                content: { _ in first },
                thumbnail: { _ in nil },
                perform: { _ in [first] }
            )
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 420), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: RoomNotesView(
                access: directAccess,
                title: "Duplicate Defense",
                newNote: false,
                close: { }
            ).transaction { $0.disablesAnimations = true })
            window.contentView = host
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }
            let cv = try await waitForCollectionView(in: host)
            #expect(cv.numberOfItems(inSection: 0) == 2)
        }
    }

    @Test("Decoded thumbnail cache coalesces concurrent loads per imageID and only cancels underlying fetch when last waiter leaves")
    func decodedThumbnailCacheCoalescesConcurrentLoadsAndCancellation() async throws {
        let img1 = try image(seed: 501)
        let summary1 = RoomNoteSummary(RoomNote(id: UUID(), text: "Shared 1", createdAt: .distantPast, updatedAt: .distantPast, richContent: .init(blocks: [.image(img1)])))
        let cache = RoomNoteDecodedThumbnailCache()

        // Part A: 4 concurrent cold callers for the same imageID share 1 fetch and 1 decode.
        let gate1 = TestGate<RoomNoteImage?>()
        defer { gate1.cancelAll() }
        let boxes1 = (0..<4).map { _ in TestResultBox<RoomNoteNativeImage?>() }
        let tasks1 = boxes1.map { box in
            Task { @MainActor in
                do {
                    box.outcome = try .success(await cache.image(for: summary1) { _ in try await gate1.wait() })
                } catch {
                    box.outcome = .failure(error)
                }
            }
        }
        defer { tasks1.forEach { $0.cancel() } }
        for _ in 0..<100 where gate1.pendingCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(30))
        try #require(gate1.startedCount == 1 && gate1.pendingCount == 1)
        gate1.resumeAll(returning: img1)
        for box in boxes1 {
            let outcome = try await waitForOutcome(box)
            #expect(try outcome.get() != nil)
        }
        #expect(gate1.startedCount == 1)
        #expect(cache.decodeCount == 1)

        // Part B: Cancelling 1 of 2 waiters keeps the shared fetch alive for the remaining waiter.
        let img2 = try image(seed: 502)
        let summary2 = RoomNoteSummary(RoomNote(id: UUID(), text: "Shared 2", createdAt: .distantPast, updatedAt: .distantPast, richContent: .init(blocks: [.image(img2)])))
        let gate2 = TestGate<RoomNoteImage?>()
        defer { gate2.cancelAll() }
        let boxA = TestResultBox<RoomNoteNativeImage?>()
        let boxB = TestResultBox<RoomNoteNativeImage?>()
        let waiterA = Task { @MainActor in
            do {
                boxA.outcome = try .success(await cache.image(for: summary2) { _ in try await gate2.wait() })
            } catch {
                boxA.outcome = .failure(error)
            }
        }
        let waiterB = Task { @MainActor in
            do {
                boxB.outcome = try .success(await cache.image(for: summary2) { _ in try await gate2.wait() })
            } catch {
                boxB.outcome = .failure(error)
            }
        }
        defer {
            waiterA.cancel()
            waiterB.cancel()
        }
        for _ in 0..<100 where gate2.pendingCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(gate2.startedCount == 1 && gate2.pendingCount == 1)
        waiterA.cancel()
        let outcomeA = try await waitForOutcome(boxA)
        #expect(throws: CancellationError.self) { _ = try outcomeA.get() }
        try await Task.sleep(for: .milliseconds(30))
        #expect(gate2.cancelledCount == 0)
        gate2.resumeAll(returning: img2)
        let outcomeB = try await waitForOutcome(boxB)
        #expect(try outcomeB.get() != nil)
        #expect(gate2.startedCount == 1)
        #expect(cache.decodeCount == 2)

        // Part C: Cancelling ALL waiters cancels the underlying fetch and allows a subsequent retry.
        let img3 = try image(seed: 503)
        let summary3 = RoomNoteSummary(RoomNote(id: UUID(), text: "Shared 3", createdAt: .distantPast, updatedAt: .distantPast, richContent: .init(blocks: [.image(img3)])))
        let gate3 = TestGate<RoomNoteImage?>()
        defer { gate3.cancelAll() }
        let boxC = TestResultBox<RoomNoteNativeImage?>()
        let boxD = TestResultBox<RoomNoteNativeImage?>()
        let waiterC = Task { @MainActor in
            do {
                boxC.outcome = try .success(await cache.image(for: summary3) { _ in try await gate3.wait() })
            } catch {
                boxC.outcome = .failure(error)
            }
        }
        let waiterD = Task { @MainActor in
            do {
                boxD.outcome = try .success(await cache.image(for: summary3) { _ in try await gate3.wait() })
            } catch {
                boxD.outcome = .failure(error)
            }
        }
        defer {
            waiterC.cancel()
            waiterD.cancel()
        }
        for _ in 0..<100 where gate3.pendingCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(gate3.pendingCount == 1)
        waiterC.cancel()
        waiterD.cancel()
        let outcomeC = try await waitForOutcome(boxC)
        let outcomeD = try await waitForOutcome(boxD)
        #expect(throws: CancellationError.self) { _ = try outcomeC.get() }
        #expect(throws: CancellationError.self) { _ = try outcomeD.get() }
        for _ in 0..<100 where gate3.cancelledCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(gate3.cancelledCount == 1)

        // Subsequent retry succeeds cleanly.
        var retryFetches = 0
        let retried = try await cache.image(for: summary3) { _ in
            retryFetches += 1
            return img3
        }
        #expect(retried != nil && retryFetches == 1 && cache.decodeCount == 3)

        // Part D: Cross-note failure isolation — two distinct notes share one imageID; when Note A fails
        // (e.g., deleted or image replaced on Host), Note B still retries via its own summary and succeeds.
        let img4 = try image(seed: 504)
        let noteA = RoomNote(id: UUID(), text: "Note A shared image", createdAt: .distantPast, updatedAt: .distantPast, richContent: .init(blocks: [.image(img4)]))
        let noteB = RoomNote(id: UUID(), text: "Note B shared image", createdAt: .distantPast, updatedAt: .distantPast, richContent: .init(blocks: [.image(img4)]))
        let summaryA = RoomNoteSummary(noteA)
        let summaryB = RoomNoteSummary(noteB)
        try #require(summaryA.id != summaryB.id && summaryA.imageID == summaryB.imageID)

        let gate4 = TestGate<RoomNoteImage?>()
        defer { gate4.cancelAll() }
        var fetchedNoteIDs: [UUID] = []
        let boxNoteA = TestResultBox<RoomNoteNativeImage?>()
        let boxNoteB = TestResultBox<RoomNoteNativeImage?>()
        let taskNoteA = Task { @MainActor in
            do {
                boxNoteA.outcome = try .success(await cache.image(for: summaryA) { summary in
                    fetchedNoteIDs.append(summary.id)
                    return try await gate4.wait()
                })
            } catch {
                boxNoteA.outcome = .failure(error)
            }
        }
        let taskNoteB = Task { @MainActor in
            do {
                boxNoteB.outcome = try .success(await cache.image(for: summaryB) { summary in
                    fetchedNoteIDs.append(summary.id)
                    return img4
                })
            } catch {
                boxNoteB.outcome = .failure(error)
            }
        }
        defer {
            taskNoteA.cancel()
            taskNoteB.cancel()
        }
        for _ in 0..<100 where gate4.pendingCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(gate4.pendingCount == 1)
        // Allow Note B to join the in-flight queue before failing Note A.
        try await Task.sleep(for: .milliseconds(30))
        #expect(fetchedNoteIDs == [summaryA.id])
        gate4.resumeAll(throwing: RoomNotesWire.Failure("This note image changed. Refresh Notes to try again."))

        let outcomeNoteA = try await waitForOutcome(boxNoteA)
        let outcomeNoteB = try await waitForOutcome(boxNoteB)
        #expect(throws: RoomNotesWire.Failure.self) { _ = try outcomeNoteA.get() }
        #expect(try outcomeNoteB.get() != nil)
        #expect(fetchedNoteIDs == [summaryA.id, summaryB.id])
        #expect(cache.decodeCount == 4)

        // Preserved cross-note happy path: distinct notes sharing a healthy imageID coalesce to 1 fetch + 1 decode.
        let img5 = try image(seed: 505)
        let summaryC = RoomNoteSummary(RoomNote(id: UUID(), text: "Note C healthy", createdAt: .distantPast, updatedAt: .distantPast, richContent: .init(blocks: [.image(img5)])))
        let summaryD = RoomNoteSummary(RoomNote(id: UUID(), text: "Note D healthy", createdAt: .distantPast, updatedAt: .distantPast, richContent: .init(blocks: [.image(img5)])))
        let gate5 = TestGate<RoomNoteImage?>()
        defer { gate5.cancelAll() }
        let boxNoteC = TestResultBox<RoomNoteNativeImage?>()
        let boxNoteD = TestResultBox<RoomNoteNativeImage?>()
        let taskNoteC = Task { @MainActor in
            do {
                boxNoteC.outcome = try .success(await cache.image(for: summaryC) { _ in try await gate5.wait() })
            } catch {
                boxNoteC.outcome = .failure(error)
            }
        }
        let taskNoteD = Task { @MainActor in
            do {
                boxNoteD.outcome = try .success(await cache.image(for: summaryD) { _ in try await gate5.wait() })
            } catch {
                boxNoteD.outcome = .failure(error)
            }
        }
        defer {
            taskNoteC.cancel()
            taskNoteD.cancel()
        }
        for _ in 0..<100 where gate5.pendingCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(30))
        try #require(gate5.startedCount == 1 && gate5.pendingCount == 1)
        gate5.resumeAll(returning: img5)
        #expect(try await waitForOutcome(boxNoteC).get() != nil)
        #expect(try await waitForOutcome(boxNoteD).get() != nil)
        #expect(gate5.startedCount == 1)
        #expect(cache.decodeCount == 5)
    }

    @Test("macOS note card single-clicks open from preview text and non-key panel without activating text selection while preserving buttons and drags")
    func macNoteCardSingleClickOpensFromTextAndNonKeyPanelWithoutEditingPreview() async throws {
        var copied: RoomNoteContent?
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { copied = $0 })
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
            let pendingNoteID = UUID()
            _ = try store.apply(.save(id: pendingNoteID, text: "Pending status card body", expectedText: nil), for: scope)
            _ = try store.apply(.setStatus(id: pendingNoteID, status: .pendingAcceptance), for: scope)
            let multilineNoteID = UUID()
            let multilineText = "Line 1 preview\nLine 2 preview\nLine 3 preview\nLine 4 preview\nLine 5 preview\nLine 6 preview\nLine 7 truncated"
            _ = try store.apply(.save(id: multilineNoteID, text: multilineText, expectedText: nil), for: scope)

            let parent = NSWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 900, height: 640),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            parent.isReleasedWhenClosed = false
            let panel = TestNotesPanel(
                contentRect: .init(x: -9_900, y: -9_900, width: 760, height: 520),
                styleMask: [.borderless, .nonactivatingPanel, .resizable],
                backing: .buffered,
                defer: false
            )
            panel.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: RoomNotesView(
                access: store.access(for: scope),
                title: "Click Behavior",
                newNote: false,
                close: { }
            ).transaction { $0.disablesAnimations = true })
            panel.contentView = host
            parent.addChildWindow(panel, ordered: .above)
            parent.orderBack(nil)
            panel.makeKeyAndOrderFront(nil)
            defer {
                parent.removeChildWindow(panel)
                panel.contentView = nil
                panel.close()
                parent.close()
            }

            let cv = try await waitForCollectionView(in: host)
            let cardA = try #require(findCard(id: "agent-note-open-\(multilineNoteID)", in: cv))
            let previewA = try #require(findTextField(prefix: "Line 1 preview", in: cardA))

            // 1. Primary regression: single-clicking the preview text must NOT make it selectable/mount a field editor,
            // and must immediately open the note on click 1.
            #expect(!previewA.isSelectable)
            let previewCenter = previewA.convert(NSPoint(x: previewA.bounds.midX, y: previewA.bounds.midY), to: nil)
            #expect(panel.contentView?.hitTest(previewCenter) === cardA)
            dispatchLeftMouseClick(from: previewCenter, to: previewCenter, in: panel)
            #expect(previewA.currentEditor() == nil)
            _ = try await waitFor("agent-note-editor", in: panel)

            // Return to list and wait for card interactivity to resume.
            try await press("agent-note-back", in: panel)
            let cardAAfterReturn = try await waitForInteractiveCard(id: "agent-note-open-\(multilineNoteID)", in: cv, host: host)

            // 2. Non-key panel first-mouse click on card padding opens on click 1 without requiring a second click.
            parent.makeKeyAndOrderFront(nil)
            let paddingPoint = cardAAfterReturn.convert(NSPoint(x: 10, y: cardAAfterReturn.bounds.maxY - 10), to: nil)
            let probeEvent = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: paddingPoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ))
            #expect(cardAAfterReturn.acceptsFirstMouse(for: probeEvent))
            dispatchLeftMouseClick(from: paddingPoint, to: paddingPoint, in: panel)
            _ = try await waitFor("agent-note-editor", in: panel)

            // Return to list for preserved-path checks.
            try await press("agent-note-back", in: panel)
            let liveCardA = try await waitForInteractiveCard(id: "agent-note-open-\(multilineNoteID)", in: cv, host: host)
            let livePreviewA = try #require(findTextField(prefix: "Line 1 preview", in: liveCardA))
            panel.makeKeyAndOrderFront(nil)

            // 3. Dragging > 8pt across the preview text does NOT open the note, does NOT activate a field editor,
            // and preserves list keyboard focus (Cmd+C still copies the selected note).
            let dragStart = livePreviewA.convert(NSPoint(x: 16, y: livePreviewA.bounds.midY), to: nil)
            let dragEnd = NSPoint(x: dragStart.x + 24, y: dragStart.y)
            dispatchLeftMouseClick(from: dragStart, to: dragEnd, in: panel)
            try await Task.sleep(for: .milliseconds(60))
            #expect(livePreviewA.currentEditor() == nil)
            #expect(element("agent-note-editor", in: panel) == nil)
            let cmdC = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: "c",
                charactersIgnoringModifiers: "c",
                isARepeat: false,
                keyCode: 8
            ))
            #expect(panel.performKeyEquivalent(with: cmdC))
            for _ in 0..<100 where copied == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(copied?.plainText == multilineText)
            _ = try await waitForInteractiveCard(id: "agent-note-open-\(multilineNoteID)", in: cv, host: host)

            // 4. Right-clicking on the preview text resolves the note card context menu (not a system text menu).
            let livePreviewCenter = livePreviewA.convert(NSPoint(x: livePreviewA.bounds.midX, y: livePreviewA.bounds.midY), to: nil)
            let rightEvent = try #require(NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: livePreviewCenter,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 1
            ))
            let previewHitView = try #require(panel.contentView?.hitTest(livePreviewCenter))
            #expect(previewHitView === liveCardA)
            let menuTitles = previewHitView.menu(for: rightEvent)?.items.map(\.title) ?? []
            #expect(menuTitles.contains("Open") && menuTitles.contains("Copy") && menuTitles.contains("Delete"))

            // 5. Overlay status buttons still receive hit-testing directly without opening the note.
            let cardB = try await waitForInteractiveCard(id: "agent-note-open-\(pendingNoteID)", in: cv, host: host)
            let revertButton = try #require(findButton(id: "agent-note-revert-\(pendingNoteID)", in: cardB))
            let revertCenter = revertButton.convert(NSPoint(x: revertButton.bounds.midX, y: revertButton.bounds.midY), to: nil)
            #expect(panel.contentView?.hitTest(revertCenter) === revertButton)
            #expect(revertButton.accessibilityPerformPress())
            for _ in 0..<100 where store.notes(for: scope).first(where: { $0.id == pendingNoteID })?.status != .active {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(store.notes(for: scope).first(where: { $0.id == pendingNoteID })?.status == .active)
            #expect(element("agent-note-editor", in: panel) == nil)

            let updatedCardB = try await waitForInteractiveCard(id: "agent-note-open-\(pendingNoteID)", in: cv, host: host)
            let doneButton = try #require(findButton(id: "agent-note-done-\(pendingNoteID)", in: updatedCardB))
            let doneCenter = doneButton.convert(NSPoint(x: doneButton.bounds.midX, y: doneButton.bounds.midY), to: nil)
            #expect(panel.contentView?.hitTest(doneCenter) === doneButton)
            #expect(doneButton.accessibilityPerformPress())
            for _ in 0..<100 where store.notes(for: scope).first(where: { $0.id == pendingNoteID })?.status != .pendingAcceptance {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(store.notes(for: scope).first(where: { $0.id == pendingNoteID })?.status == .pendingAcceptance)
            #expect(element("agent-note-editor", in: panel) == nil)

            // 6. Disabled status button stays hit-testable (does not fall through and accidentally open the note).
            let baseAccess = store.access(for: scope)
            let readOnlyStatusAccess = RoomNotesAccess(
                revision: baseAccess.revision,
                isAvailable: baseAccess.isAvailable,
                supportsImages: baseAccess.supportsImages,
                supportsCompletion: { false },
                supportsStatus: { false },
                supportsDates: baseAccess.supportsDates,
                cachedCatalog: baseAccess.cachedCatalog,
                invalidateCatalog: baseAccess.invalidateCatalog,
                update: baseAccess.update,
                load: baseAccess.load,
                content: baseAccess.content,
                thumbnail: baseAccess.thumbnail,
                perform: baseAccess.perform
            )
            let disabledHost = NSHostingView(rootView: RoomNotesView(
                access: readOnlyStatusAccess,
                title: "Disabled Status",
                newNote: false,
                close: { }
            ).transaction { $0.disablesAnimations = true })
            panel.contentView = disabledHost
            let disabledCV = try await waitForCollectionView(in: disabledHost)
            let disabledCard = try await waitForInteractiveCard(id: "agent-note-open-\(multilineNoteID)", in: disabledCV, host: disabledHost)
            let disabledDoneButton = try #require(findButton(id: "agent-note-done-\(multilineNoteID)", in: disabledCard))
            #expect(!disabledDoneButton.isEnabled)
            let disabledDoneCenter = disabledDoneButton.convert(NSPoint(x: disabledDoneButton.bounds.midX, y: disabledDoneButton.bounds.midY), to: nil)
            #expect(panel.contentView?.hitTest(disabledDoneCenter) === disabledDoneButton)
            dispatchLeftMouseClick(from: disabledDoneCenter, to: disabledDoneCenter, in: panel)
            try await Task.sleep(for: .milliseconds(60))
            #expect(store.notes(for: scope).first(where: { $0.id == multilineNoteID })?.status == .active)
            #expect(element("agent-note-editor", in: panel) == nil)

            // 7. Standalone card interaction guards: Control-click does not open, disabling/reusing mid-press cancels open.
            let probeWindow = NSWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 300, height: 220),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            probeWindow.isReleasedWhenClosed = false
            let probeCard = RoomNoteCardContainerView(frame: .init(x: 20, y: 20, width: 220, height: 140))
            var probeOpenCount = 0
            var probeMenuQueries = 0
            probeCard.configureHandlers(
                onOpen: { probeOpenCount += 1 },
                menuProvider: {
                    probeMenuQueries += 1
                    return nil
                }
            )
            let probeRoot = NSView(frame: .init(x: 0, y: 0, width: 300, height: 220))
            probeRoot.addSubview(probeCard)
            probeWindow.contentView = probeRoot
            probeWindow.orderBack(nil)
            defer {
                probeWindow.contentView = nil
                probeWindow.close()
            }

            let probePoint = probeCard.convert(NSPoint(x: 60, y: 60), to: nil)
            dispatchLeftMouseClick(from: probePoint, to: probePoint, in: probeWindow, modifiers: .control)
            #expect(probeOpenCount == 0)
            #expect(probeMenuQueries > 0)

            let midPressDown = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: probePoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: probeWindow.windowNumber,
                context: nil,
                eventNumber: 10,
                clickCount: 1,
                pressure: 1
            ))
            let midPressUp = try #require(NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: probePoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime + 0.01,
                windowNumber: probeWindow.windowNumber,
                context: nil,
                eventNumber: 11,
                clickCount: 1,
                pressure: 0
            ))
            probeWindow.sendEvent(midPressDown)
            probeCard.isInteractionEnabled = false
            #expect(!probeCard.acceptsFirstMouse(for: midPressDown))
            probeCard.isInteractionEnabled = true
            probeWindow.sendEvent(midPressUp)
            #expect(probeOpenCount == 0)

            probeWindow.sendEvent(midPressDown)
            probeCard.resetPointerTracking()
            probeWindow.sendEvent(midPressUp)
            #expect(probeOpenCount == 0)

            probeWindow.sendEvent(midPressDown)
            probeWindow.sendEvent(midPressUp)
            #expect(probeOpenCount == 1)
        }
    }

    final private class TestNotesPanel: NSPanel {
        override var canBecomeKey: Bool {
            true
        }

        override var canBecomeMain: Bool {
            false
        }
    }

    private func findCard(id: String, in collectionView: NSCollectionView) -> RoomNoteCardContainerView? {
        for item in collectionView.visibleItems() {
            if let card = item.view.subviews.first as? RoomNoteCardContainerView, card.accessibilityIdentifier() == id {
                return card
            }
        }
        return nil
    }

    private func waitForInteractiveCard(
        id: String,
        in collectionView: NSCollectionView,
        host: NSView
    ) async throws -> RoomNoteCardContainerView {
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if let card = findCard(id: id, in: collectionView), card.isInteractionEnabled {
                return card
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw RoomNotesWire.Failure("Missing interactive note card: \(id)")
    }

    private func findTextField(prefix: String, in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.stringValue.hasPrefix(prefix) {
            return field
        }
        for subview in view.subviews {
            if let field = findTextField(prefix: prefix, in: subview) {
                return field
            }
        }
        return nil
    }

    private func findButton(id: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.accessibilityIdentifier() == id {
            return button
        }
        for subview in view.subviews {
            if let button = findButton(id: id, in: subview) {
                return button
            }
        }
        return nil
    }

    private func dispatchLeftMouseClick(
        from start: NSPoint,
        to end: NSPoint,
        in window: NSWindow,
        modifiers: NSEvent.ModifierFlags = []
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        guard
            let down = NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: start,
                modifierFlags: modifiers,
                timestamp: now,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ),
            let up = NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: end,
                modifierFlags: modifiers,
                timestamp: now + 0.01,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 0
            ) else { return }
        window.sendEvent(down)
        window.sendEvent(up)
    }

    @MainActor
    final private class TestResultBox<Value> {
        var outcome: Result<Value, any Error>?
    }

    private func waitForOutcome<Value>(_ box: TestResultBox<Value>) async throws -> Result<Value, any Error> {
        for _ in 0..<100 where box.outcome == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        return try #require(box.outcome)
    }

    @MainActor
    final private class TestGate<Value: Sendable> {
        private var pending: [UUID: CheckedContinuation<Value, any Error>] = [:]
        private(set) var startedCount = 0
        private(set) var cancelledCount = 0

        var pendingCount: Int {
            pending.count
        }

        func wait() async throws -> Value {
            startedCount += 1
            let token = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled {
                        cancelledCount += 1
                        continuation.resume(throwing: CancellationError())
                    } else {
                        pending[token] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor in self.cancel(token) }
            }
        }

        private func cancel(_ token: UUID) {
            guard let continuation = pending.removeValue(forKey: token) else { return }
            cancelledCount += 1
            continuation.resume(throwing: CancellationError())
        }

        func resumeAll(returning value: Value) {
            let items = pending.values
            pending.removeAll()
            for continuation in items {
                continuation.resume(returning: value)
            }
        }

        func resumeAll(throwing error: any Error) {
            let items = pending.values
            pending.removeAll()
            for continuation in items {
                continuation.resume(throwing: error)
            }
        }

        func cancelAll() {
            let items = pending.values
            pending.removeAll()
            for continuation in items {
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func findCollectionView(_ view: NSView) -> NSCollectionView? {
        if let cv = view as? NSCollectionView {
            return cv
        }
        for subview in view.subviews {
            if let cv = findCollectionView(subview) {
                return cv
            }
        }
        return nil
    }

    private func waitForCollectionView(in host: NSView) async throws -> NSCollectionView {
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if let cv = findCollectionView(host), !cv.visibleItems().isEmpty {
                return cv
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw RoomNotesWire.Failure("Missing notes collection view")
    }

    private func element(_ id: String, in root: Any) -> NSObject? {
        guard let object = root as? NSObject else { return nil }
        let selector = NSSelectorFromString("accessibilityIdentifier")
        if object.responds(to: selector), object.perform(selector)?.takeUnretainedValue() as? String == id {
            return object
        }
        let children = NSSelectorFromString("accessibilityChildren")
        if object.responds(to: children), let values = object.perform(children)?.takeUnretainedValue() as? [Any] {
            for child in values {
                if let value = element(id, in: child) {
                    return value
                }
            }
        }
        if let view = object as? NSView {
            for child in view.subviews {
                if let value = element(id, in: child) {
                    return value
                }
            }
        }
        return nil
    }

    private func waitFor(_ id: String, in window: NSWindow) async throws -> NSObject {
        for _ in 0..<100 {
            window.contentView?.layoutSubtreeIfNeeded()
            if let object = element(id, in: window) {
                return object
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw RoomNotesWire.Failure("Missing note control: \(id)")
    }

    private func press(_ id: String, in window: NSWindow) async throws {
        let object = try await waitFor(id, in: window)
        let selector = NSSelectorFromString("accessibilityPerformPress")
        let method = try #require(object.method(for: selector))
        #expect(unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector))
        await Task.megaYield()
    }

    private func image(seed: UInt32 = 7) throws -> RoomNoteImage {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 512, pixelsHigh: 512, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try #require(bitmap.bitmapData)
        var state: UInt32 = seed
        for index in 0..<(bitmap.bytesPerRow * bitmap.pixelsHigh) {
            state = state &* 1_664_525 &+ 1_013_904_223
            bytes[index] = index % 4 == 3 ? 255 : UInt8(truncatingIfNeeded: state >> 24)
        }
        return try .init(data: #require(bitmap.representation(using: .png, properties: [:])), format: .png)
    }
}
