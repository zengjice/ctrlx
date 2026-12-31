import AppKit
import ConcurrencyExtras
import CryptoKit
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Observation
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Suite("Room Notes UX redesign, terminal locking, and cache badges", .serialized)
struct RoomNotesUXRedesignTests {
    @Test("Cold-cache direct New Note allows immediate typing and saving without waiting for list load")
    func coldCacheDirectNewNoteSavesImmediately() async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let listGate = AsyncStream<Void>.makeStream()
                defer { listGate.continuation.finish() }
                let access = RoomNotesAccess(revision: { store.revision }) { operation in
                    if case .list = operation {
                        for await _ in listGate.stream {
                            break
                        }
                    }
                    return try store.apply(operation, for: scope)
                }
                var closed = false
                let window = Self.makeWindow()
                let host = NSHostingView(rootView: RoomNotesView(
                    access: access,
                    title: "Cold Cache Room",
                    newNote: true,
                    close: { closed = true }
                ).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }
                let editor = try await Self.waitForEditor(in: host)
                editor.insertText("Instant cold-cache thought", replacementRange: .init(location: 0, length: 0))
                await Task.megaYield()
                // Header '+' and Save & Close must stay usable while background `.list` has not finished.
                let headerNew = try await Self.waitFor("agent-note-header-new", in: window)
                #expect(Self.enabled(headerNew))
                try await Self.press("agent-note-editor-save", in: window)
                try await Self.wait { closed }
                #expect(store.notes(for: scope).map(\.text) == ["Instant cold-cache thought"])
            }
        }
    }

    @Test("Empty room auto-opens New Note once and pressing Back never loops back into editor")
    func emptyRoomAutoNewDoesNotLoopOnBack() async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let window = Self.makeWindow()
                let host = NSHostingView(rootView: RoomNotesView(
                    access: store.access(for: scope),
                    title: "Empty Room",
                    newNote: false,
                    close: { }
                ).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }
                // Opens straight into New Note because activeCount == 0.
                _ = try await Self.waitForEditor(in: host)
                // Pressing Back lands on the empty list and stays there (no bounce-back loop).
                try await Self.press("agent-note-back", in: window)
                _ = try await Self.waitFor("agent-notes-active-list", in: window)
                try await Task.sleep(for: .milliseconds(80))
                #expect(Self.editor(in: host) == nil)
                #expect(store.notes(for: scope).isEmpty)
            }
        }
    }

    @Test("Done-only room auto-opens New Note once and pressing Back jumps directly to Done Notes")
    func doneOnlyRoomAutoNewBackReachesDoneNotes() async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let doneID = try #require(try store.save("Finished task", for: scope))
                _ = try store.apply(.setCompleted(id: doneID, completed: true), for: scope)
                let window = Self.makeWindow()
                let host = NSHostingView(rootView: RoomNotesView(
                    access: store.access(for: scope),
                    title: "Done Only Room",
                    newNote: false,
                    close: { }
                ).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }
                // Auto-opens New Note because activeCount == 0.
                _ = try await Self.waitForEditor(in: host)
                // Tapping Back with no unsaved text opens Done Notes directly in 1 step.
                try await Self.press("agent-note-back", in: window)
                _ = try await Self.waitFor("agent-note-open-\(doneID)", in: window)
                #expect(Self.editor(in: host) == nil)
            }
        }
    }

    @Test("Discard cancels an unsaved new draft without persisting anything")
    func discardCancelsUnsavedDraft() async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                var closed = false
                let window = Self.makeWindow()
                let host = NSHostingView(rootView: RoomNotesView(
                    access: store.access(for: scope),
                    title: "Discard Room",
                    newNote: true,
                    close: { closed = true }
                ).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }
                let editor = try await Self.waitForEditor(in: host)
                editor.insertText("Accidental scratch text", replacementRange: .init(location: 0, length: 0))
                await Task.megaYield()
                try await Self.press("agent-note-editor-discard", in: window)
                try await Self.wait { closed }
                #expect(store.notes(for: scope).isEmpty)
            }
        }
    }

    @Test("Send to Terminal locks target before async save and refuses to redirect after terminal switch or disconnect")
    func sendToTerminalLocksTargetAcrossAsyncSave() async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let saveGate = AsyncStream<Void>.makeStream()
                defer { saveGate.continuation.finish() }
                var saveInFlight = false
                let access = RoomNotesAccess(revision: { store.revision }) { operation in
                    if case .save = operation {
                        saveInFlight = true
                        for await _ in saveGate.stream {
                            break
                        }
                    }
                    return try store.apply(operation, for: scope)
                }

                // Simulate terminal target A locked on click, then switched to terminal B while saveDraft() is in flight.
                var activeTerminal = "pane-A"
                var sentPayloads: [(pane: String, text: String)] = []
                let sender = RoomNoteTerminalSender(canSendImages: { true }) {
                    let lockedPane = activeTerminal
                    return RoomNoteTerminalTarget(canSendImages: true) { content in
                        guard activeTerminal == lockedPane else {
                            throw RoomNotesWire.Failure("The target terminal changed or closed.")
                        }
                        sentPayloads.append((lockedPane, content.plainText))
                    }
                }

                var closed = false
                let window = Self.makeWindow()
                let host = NSHostingView(rootView: RoomNotesView(
                    access: access,
                    title: "Locked Send Room",
                    newNote: true,
                    terminalSender: sender,
                    close: { closed = true }
                ).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }

                let editor = try await Self.waitForEditor(in: host)
                editor.insertText("git status", replacementRange: .init(location: 0, length: 0))
                await Task.megaYield()
                try await Self.press("agent-note-editor-send", in: window)
                try await Self.wait { saveInFlight }
                // Terminal switches mid-save: must NOT redirect to pane-B.
                activeTerminal = "pane-B"
                saveGate.continuation.yield()
                try await Self.wait { Self.values(in: window).contains { $0.contains("target terminal changed") } }
                #expect(sentPayloads.isEmpty)
                #expect(!closed)
                #expect(store.notes(for: scope).map(\.text) == ["git status"])
                #expect(Self.editor(in: host)?.string == "git status")
            }
        }
    }

    @Test("Offline save failure during Send to Terminal never writes to terminal and keeps draft and Note ID for safe retry")
    func sendToTerminalOfflineSaveFailureRetainsDraftAndNoteID() async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                var failSave = true
                var attemptedIDs: [UUID] = []
                let access = RoomNotesAccess(revision: { store.revision }) { operation in
                    if case let .save(id, _, _) = operation {
                        attemptedIDs.append(id)
                        if failSave {
                            throw RoomNotesWire.Failure("Host offline")
                        }
                    }
                    return try store.apply(operation, for: scope)
                }

                var sent: [String] = []
                let sender = RoomNoteTerminalSender(canSendImages: { true }) {
                    RoomNoteTerminalTarget(canSendImages: true) { content in
                        sent.append(content.plainText)
                    }
                }
                var closed = false
                let window = Self.makeWindow()
                let host = NSHostingView(rootView: RoomNotesView(
                    access: access,
                    title: "Offline Retry Room",
                    newNote: true,
                    terminalSender: sender,
                    close: { closed = true }
                ).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }

                let editor = try await Self.waitForEditor(in: host)
                editor.insertText("retry me", replacementRange: .init(location: 0, length: 0))
                await Task.megaYield()
                try await Self.press("agent-note-editor-send", in: window)
                try await Self.wait { attemptedIDs.count == 1 && Self.values(in: window).contains { $0.contains("Host offline") } }
                #expect(sent.isEmpty)
                #expect(!closed)
                #expect(Self.editor(in: host)?.string == "retry me")

                // Reconnect and retry: reuses the exact same Note ID without duplicating, then sends once.
                failSave = false
                try await Self.press("agent-note-editor-send", in: window)
                try await Self.wait { closed }
                #expect(attemptedIDs.count == 2 && Set(attemptedIDs).count == 1)
                #expect(store.notes(for: scope).count == 1)
                #expect(store.notes(for: scope).first?.id == attemptedIDs.first)
                #expect(sent == ["retry me"])
            }
        }
    }

    @Test("Single-line sends directly without adding Enter; first multiline send requires confirmation and remembers choice")
    func multilineSendConfirmationAndNoExtraEnter() async throws {
        try await withMainSerialExecutor {
            let preferences = PreferencesService.inMemory()
            try await withDependencies {
                $0[PreferencesService.self] = preferences
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                var sent: [String] = []
                let sender = RoomNoteTerminalSender(canSendImages: { true }) {
                    RoomNoteTerminalTarget(canSendImages: true) { content in
                        sent.append(content.plainText)
                    }
                }

                // 1. Single-line note pastes verbatim immediately without adding Enter.
                var closed = false
                let window1 = Self.makeWindow()
                let host1 = NSHostingView(rootView: RoomNotesView(
                    access: store.access(for: scope),
                    title: "Single Line Room",
                    newNote: true,
                    terminalSender: sender,
                    close: { closed = true }
                ).transaction { $0.disablesAnimations = true })
                window1.contentView = host1
                window1.orderBack(nil)
                let editor1 = try await Self.waitForEditor(in: host1)
                editor1.insertText("swift test", replacementRange: .init(location: 0, length: 0))
                await Task.megaYield()
                try await Self.press("agent-note-editor-send", in: window1)
                try await Self.wait { closed }
                #expect(sent == ["swift test"])
                #expect(preferences.optionalBool(RoomNotesView.confirmedMultilinePasteKey) != true)
                window1.contentView = nil
                window1.close()

                // 2. First multiline note shows confirmation alert; Cancel sends nothing and does not persist consent.
                #expect(RoomNoteTerminalPaste.containsNewline(RoomNoteContent(text: "echo 1\necho 2")))
                #expect(!RoomNoteTerminalPaste.containsNewline(RoomNoteContent(text: "echo 1")))

                closed = false
                let window2 = Self.makeWindow()
                let host2 = NSHostingView(rootView: RoomNotesView(
                    access: store.access(for: scope),
                    title: "Multi Line Room",
                    newNote: true,
                    terminalSender: sender,
                    close: { closed = true }
                ).transaction { $0.disablesAnimations = true })
                window2.contentView = host2
                window2.orderBack(nil)
                defer {
                    if let sheet = window2.attachedSheet {
                        window2.endSheet(sheet)
                    }
                    window2.contentView = nil
                    window2.close()
                }
                let editor2 = try await Self.waitForEditor(in: host2)
                editor2.insertText("echo 1\necho 2", replacementRange: .init(location: 0, length: 0))
                await Task.megaYield()
                try await Self.press("agent-note-editor-send", in: window2)
                try await Self.wait { window2.attachedSheet != nil }
                #expect(sent == ["swift test"])
                let cancelSheet = try #require(window2.attachedSheet)
                let cancelRoot = try #require(cancelSheet.contentView)
                try #require(Self.button(cancelRoot, title: "Cancel")).performClick(nil)
                try await Self.wait { window2.attachedSheet == nil }
                #expect(sent == ["swift test"])
                #expect(!closed)
                #expect(preferences.optionalBool(RoomNotesView.confirmedMultilinePasteKey) != true)

                // Confirming "Paste to Terminal" sends verbatim without extra Enter and persists consent.
                try await Self.press("agent-note-editor-send", in: window2)
                try await Self.wait { window2.attachedSheet != nil }
                let confirmSheet = try #require(window2.attachedSheet)
                let confirmRoot = try #require(confirmSheet.contentView)
                try #require(Self.button(confirmRoot, title: "Paste to Terminal")).performClick(nil)
                try await Self.wait { closed }
                #expect(sent == ["swift test", "echo 1\necho 2"])
                #expect(preferences.optionalBool(RoomNotesView.confirmedMultilinePasteKey) == true)

                // 3. Subsequent multiline note skips confirmation alert and pastes verbatim directly.
                closed = false
                let window3 = Self.makeWindow()
                let host3 = NSHostingView(rootView: RoomNotesView(
                    access: store.access(for: scope),
                    title: "Multi Line Confirmed Room",
                    newNote: true,
                    terminalSender: sender,
                    close: { closed = true }
                ).transaction { $0.disablesAnimations = true })
                window3.contentView = host3
                window3.orderBack(nil)
                defer {
                    window3.contentView = nil
                    window3.close()
                }
                let editor3 = try await Self.waitForEditor(in: host3)
                editor3.insertText("line a\nline b", replacementRange: .init(location: 0, length: 0))
                await Task.megaYield()
                try await Self.press("agent-note-editor-send", in: window3)
                try await Self.wait { closed }
                #expect(window3.attachedSheet == nil)
                #expect(sent == ["swift test", "echo 1\necho 2", "line a\nline b"])
            }
        }
    }

    @Test("Opening an existing note selects all without writing the clipboard; Cmd+C copies full, empty-selection whole note, or partial selection")
    func existingNoteSelectsAllAndSupportsCopy() async throws {
        try await withMainSerialExecutor {
            var copied: RoomNoteContent?
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.continuousClock = ContinuousClock()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
                $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { copied = $0 })
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let id = try #require(try store.save("Hello CtrlX Notes", for: scope))
                let window = Self.makeWindow()
                let host = NSHostingView(rootView: RoomNotesView(
                    access: store.access(for: scope),
                    title: "Editor Copy Room",
                    newNote: false,
                    close: { }
                ).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer {
                    window.contentView = nil
                    window.close()
                }

                try await Self.press("agent-note-open-\(id)", in: window)
                let editor = try await Self.waitForEditor(in: host)
                try await Self.wait { editor.string == "Hello CtrlX Notes" }
                // Opening an existing note auto-selects all text for immediate Cmd+C without overwriting the clipboard.
                let fullLength = (editor.string as NSString).length
                try await Self.wait { editor.selectedRange() == NSRange(location: 0, length: fullLength) }
                #expect(copied == nil)

                // Pressing Cmd+C immediately copies the selected full note and shows Copied feedback.
                editor.copy(nil)
                #expect(copied?.plainText == "Hello CtrlX Notes")
                try await Self.wait { Self.node("agent-note-copy-feedback", in: window) != nil }

                // Empty-selection Cmd+C still copies the entire note as a fallback.
                copied = nil
                editor.setSelectedRange(NSRange(location: fullLength, length: 0))
                editor.copy(nil)
                #expect(copied?.plainText == "Hello CtrlX Notes")

                // Non-empty partial selection Cmd+C copies only the selected text via RoomNoteClipboardClient.
                copied = nil
                editor.setSelectedRange(NSRange(location: 6, length: 5))
                editor.copy(nil)
                #expect(copied?.plainText == "CtrlX")

                // Working path: creating a new note starts unselected with cursor ready for typing.
                try await Self.press("agent-note-header-new", in: window)
                try await Self.wait {
                    guard let fresh = Self.editor(in: host) else { return false }
                    return fresh !== editor && fresh.string.isEmpty && !fresh.selectOnFocus
                }
                let fresh = try #require(Self.editor(in: host))
                fresh.insertText("Fresh note", replacementRange: NSRange(location: 0, length: 0))
                await Task.megaYield()
                #expect(fresh.selectedRange() == NSRange(location: 10, length: 0))
            }
        }
    }

    @Test("Partial text+image send failure stops immediately without retrying and advises checking the terminal")
    func partialTextImageSendStopsWithoutRetry() async throws {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let imageData = try #require(bitmap.representation(using: .png, properties: [:]))
        let image = try RoomNoteImage(data: imageData, format: .png)
        let content = RoomNoteContent(blocks: [.text("Before image"), .image(image), .text("After image")])

        var dispatchedItems: [RoomNoteTerminalPaste.Item] = []
        do {
            try await RoomNoteTerminalPaste.send(content) { item in
                dispatchedItems.append(item)
                if case .image = item {
                    throw RoomNotesWire.Failure("Upload timed out")
                }
            }
            Issue.record("Expected partial send failure")
        } catch {
            // Item 0 ("Before image") and item 1 (" ") succeeded; item 2 (image) failed.
            // Remaining blocks (" " and "After image") must NOT be sent and NO retry may occur.
            #expect(dispatchedItems.count == 3)
            #expect(error.localizedDescription.contains("Sending stopped partway through"))
            #expect(error.localizedDescription.contains("Check the terminal before trying again"))
            #expect(error.localizedDescription.contains("The note has been kept"))
        }
    }

    @Test("Remote cache badge updates reactively on catalog write, invalidation, revision change, and disconnect reset")
    func remoteCacheBadgeReactivityAndInvalidation() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let today = RoomNoteDate(now)
        let cache = RoomNotesMemoryCache()
        let roomID = UUID()
        let rev1 = UUID()
        let rev2 = UUID()

        #expect(cache.catalogVersion == 0)
        #expect(cache.peekCatalog(roomID: roomID, revision: rev1) == nil)

        let activeNote = RoomNote(id: UUID(), text: "Active", createdAt: now, updatedAt: now)
        let dueNote = RoomNote(id: UUID(), text: "Due", createdAt: now, updatedAt: now, reminderDate: today)
        let doneNote = RoomNote(id: UUID(), text: "Done", createdAt: now, updatedAt: now, completedAt: now, reminderDate: today)
        let summaries = [RoomNoteSummary(activeNote), RoomNoteSummary(dueNote), RoomNoteSummary(doneNote)]

        let observationFired = LockIsolated(false)
        withObservationTracking {
            _ = cache.peekCatalog(roomID: roomID, revision: rev1)
        } onChange: {
            observationFired.setValue(true)
        }

        cache.rememberCatalog(summaries, roomID: roomID, revision: rev1)
        #expect(observationFired.value)
        #expect(cache.catalogVersion == 1)

        let cached = cache.peekCatalog(roomID: roomID, revision: rev1)
        let badge = cached.map { RoomNotesBadge.from(summaries: $0, at: now) }
        #expect(badge == RoomNotesBadge(activeCount: 2, hasDueReminder: true, earliestReminderDate: today))
        #expect(badge?.accessibilitySummary == "2 active notes, reminder due")

        // Revision mismatch immediately hides stale badge without extra network call.
        #expect(cache.peekCatalog(roomID: roomID, revision: rev2) == nil)

        // Invalidation notifies observers and clears cached badge.
        observationFired.setValue(false)
        withObservationTracking {
            _ = cache.peekCatalog(roomID: roomID, revision: rev1)
        } onChange: {
            observationFired.setValue(true)
        }
        cache.invalidateCatalog(roomID: roomID)
        #expect(observationFired.value)
        #expect(cache.peekCatalog(roomID: roomID, revision: rev1) == nil)

        // Reset on disconnect also increments catalogVersion and clears all rooms.
        cache.rememberCatalog(summaries, roomID: roomID, revision: rev1)
        let versionBeforeReset = cache.catalogVersion
        cache.reset()
        #expect(cache.catalogVersion == versionBeforeReset + 1)
        #expect(cache.peekCatalog(roomID: roomID, revision: rev1) == nil)
    }

    @Test("Pure availability checks and cancelling multiline send do not invalidate an active Workflow claim (#1)")
    func pureAvailabilityCheckPreservesWorkflowClaim() async throws {
        try await withMainSerialExecutor {
            let preferences = PreferencesService.inMemory()
            try await withDependencies {
                $0[PreferencesService.self] = preferences
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let gate = AgentWorkflowInputGate()
                let claim = gate.claim(paneID: "%1")
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                var sent: [String] = []
                let sender = RoomNoteTerminalSender(canSendImages: { true }) {
                    guard gate.canAcceptEdit(paneID: "%1") else { return nil }
                    return RoomNoteTerminalTarget(canSendImages: true) { content in
                        guard gate.admitEdit(paneID: "%1") else {
                            throw RoomNoteTerminalPaste.PreSendError("The target terminal changed or closed.")
                        }
                        sent.append(content.plainText)
                    }
                }

                var closed = false
                let window = Self.makeWindow()
                let host = NSHostingView(rootView: RoomNotesView(
                    access: store.access(for: scope),
                    title: "Workflow Guard Room",
                    newNote: true,
                    terminalSender: sender,
                    close: { closed = true }
                ).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer {
                    if let sheet = window.attachedSheet {
                        window.endSheet(sheet)
                    }
                    window.contentView = nil
                    window.close()
                }

                // Opening editor and typing multiple edits must not invalidate the workflow claim.
                let editor = try await Self.waitForEditor(in: host)
                editor.insertText("line 1\nline 2", replacementRange: .init(location: 0, length: 0))
                await Task.megaYield()
                #expect(gate.canAcceptEdit(paneID: "%1"))
                try gate.validate(claim)

                // Clicking Send and cancelling the multiline confirmation must also keep the workflow claim intact.
                try await Self.press("agent-note-editor-send", in: window)
                try await Self.wait { window.attachedSheet != nil }
                try gate.validate(claim)
                let cancelRoot = try #require(window.attachedSheet?.contentView)
                try #require(Self.button(cancelRoot, title: "Cancel")).performClick(nil)
                try await Self.wait { window.attachedSheet == nil }
                try gate.validate(claim)
                #expect(sent.isEmpty)

                // Actually confirming Send admits the edit and invalidates the pending claim.
                try await Self.press("agent-note-editor-send", in: window)
                try await Self.wait { window.attachedSheet != nil }
                let confirmRoot = try #require(window.attachedSheet?.contentView)
                try #require(Self.button(confirmRoot, title: "Paste to Terminal")).performClick(nil)
                try await Self.wait { closed }
                #expect(sent == ["line 1\nline 2"])
                #expect(throws: AgentWorkflowError.self) {
                    try gate.validate(claim)
                }
            }
        }
    }

    @Test("Card-initiated Send to Terminal survives contentRequest completion and surfaces send failures (#2)")
    func cardSendToTerminalSurvivesAsyncDelayAndSurfacesFailure() async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let id = try #require(try store.save("echo from-card", for: scope))

                // 1. Slow async send completes after contentRequest clears instead of self-cancelling.
                let sendGate = AsyncStream<Void>.makeStream()
                defer { sendGate.continuation.finish() }
                var sendStarted = false
                var sent: [String] = []
                let slowSender = RoomNoteTerminalSender(canSendImages: { true }) {
                    RoomNoteTerminalTarget(canSendImages: true) { content in
                        sendStarted = true
                        for await _ in sendGate.stream {
                            break
                        }
                        try Task.checkCancellation()
                        sent.append(content.plainText)
                    }
                }
                var closed = false
                let window1 = Self.makeWindow()
                let host1 = NSHostingView(rootView: RoomNotesView(
                    access: store.access(for: scope),
                    title: "Card Send Success",
                    newNote: false,
                    terminalSender: slowSender,
                    close: { closed = true }
                ).transaction { $0.disablesAnimations = true })
                window1.contentView = host1
                window1.orderBack(nil)
                defer {
                    window1.contentView = nil
                    window1.close()
                }
                _ = try await Self.waitFor("agent-note-open-\(id)", in: window1)
                try await Self.performAccessibilityAction("Send to Terminal", on: "agent-note-open-\(id)", in: window1)
                try await Self.wait { sendStarted }
                sendGate.continuation.yield()
                try await Self.wait { closed }
                #expect(sent == ["echo from-card"])

                // 2. Card send failure surfaces the error message and keeps the note open.
                let failGate = AsyncStream<Void>.makeStream()
                defer { failGate.continuation.finish() }
                var failStarted = false
                let failingSender = RoomNoteTerminalSender(canSendImages: { true }) {
                    RoomNoteTerminalTarget(canSendImages: true) { _ in
                        failStarted = true
                        for await _ in failGate.stream {
                            break
                        }
                        throw RoomNotesWire.Failure("Remote paste rejected")
                    }
                }
                var failedClosed = false
                let window2 = Self.makeWindow()
                let host2 = NSHostingView(rootView: RoomNotesView(
                    access: store.access(for: scope),
                    title: "Card Send Failure",
                    newNote: false,
                    terminalSender: failingSender,
                    close: { failedClosed = true }
                ).transaction { $0.disablesAnimations = true })
                window2.contentView = host2
                window2.orderBack(nil)
                defer {
                    window2.contentView = nil
                    window2.close()
                }
                _ = try await Self.waitFor("agent-note-open-\(id)", in: window2)
                try await Self.performAccessibilityAction("Send to Terminal", on: "agent-note-open-\(id)", in: window2)
                try await Self.wait { failStarted }
                failGate.continuation.yield()
                try await Self.wait { Self.values(in: window2).contains { $0.contains("Remote paste rejected") } }
                #expect(!failedClosed)
            }
        }
    }

    @Test("Multi-block send aborts when active terminal changes mid-send and distinguishes block-0 timeout from pre-send guard (#3, #5)")
    func multiBlockTargetSwitchAndBlockZeroTimeoutGuidance() async throws {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let image = try RoomNoteImage(data: #require(bitmap.representation(using: .png, properties: [:])), format: .png)
        let richContent = RoomNoteContent(blocks: [.text("first"), .image(image), .text("last")])

        // 1. Pre-send guard failing before block 0 keeps exact message without false uncertain-delivery warning.
        var preSendCalls = 0
        do {
            try await RoomNoteTerminalPaste.send(RoomNoteContent(text: "echo hi")) { _ in
                preSendCalls += 1
                throw RoomNoteTerminalPaste.PreSendError("The target terminal changed, disconnected, or closed. Try sending again.")
            }
            Issue.record("Expected pre-send error")
        } catch {
            #expect(preSendCalls == 1)
            #expect(error.localizedDescription == "The target terminal changed, disconnected, or closed. Try sending again.")
        }

        // 2. Block-0 timeout (request already dispatched, reply lost) warns user to check terminal without retrying.
        var timeoutCalls = 0
        do {
            try await RoomNoteTerminalPaste.send(RoomNoteContent(text: "echo hi")) { _ in
                timeoutCalls += 1
                throw ViewerRelayClientError.timeout
            }
            Issue.record("Expected timeout error")
        } catch {
            #expect(timeoutCalls == 1)
            #expect(error.localizedDescription.contains("Could not confirm whether the note reached the terminal"))
            #expect(error.localizedDescription.contains("Check the terminal before trying again"))
            #expect(error.localizedDescription.contains("The note has been kept"))
        }

        // 3. Multi-block paste stops immediately when a subsequent block fails pre-send validation.
        var activePane = "%1"
        var dispatchedOnPane: [(String, RoomNoteTerminalPaste.Item)] = []
        do {
            try await RoomNoteTerminalPaste.send(richContent) { item in
                guard activePane == "%1" else {
                    throw RoomNoteTerminalPaste.PreSendError("The target terminal changed, disconnected, or closed. Try sending again.")
                }
                dispatchedOnPane.append((activePane, item))
                activePane = "%2"
            }
            Issue.record("Expected mid-send terminal switch failure")
        } catch {
            #expect(dispatchedOnPane.count == 1)
            #expect(dispatchedOnPane.first?.0 == "%1")
            #expect(error.localizedDescription.contains("Sending stopped partway through"))
            #expect(error.localizedDescription.contains("Check the terminal before trying again"))
        }
    }

    @Test("Delayed local Send to Terminal after an Agent restart is rejected using lock-time timestamp without revoking fresh claim (#9)")
    func delayedLocalSendAfterAgentRestartIsRejectedWithoutRevokingFreshClaim() async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let gate = AgentWorkflowInputGate()
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let saveGate = AsyncStream<Void>.makeStream()
                defer { saveGate.continuation.finish() }
                var saveInFlight = false
                let access = RoomNotesAccess(revision: { store.revision }) { operation in
                    if case .save = operation {
                        saveInFlight = true
                        for await _ in saveGate.stream {
                            break
                        }
                    }
                    return try store.apply(operation, for: scope)
                }

                // Mirror MainView.lockRoomNoteTerminalTarget: pure canAcceptEdit + capture lockedAt once on click,
                // then pass lockedAt to admitEdit + $receivedAt when writing.
                let written = LockIsolated<[String]>([])
                let sender = RoomNoteTerminalSender(canSendImages: { true }) {
                    guard gate.canAcceptEdit(paneID: "%1") else { return nil }
                    let lockedAt = ContinuousClock.now
                    return RoomNoteTerminalTarget(canSendImages: true) { content in
                        guard gate.admitEdit(paneID: "%1", receivedAt: lockedAt) else {
                            throw RoomNotesWire.Failure("The target terminal changed or closed.")
                        }
                        try await AgentWorkflowInputGate.$receivedAt.withValue(lockedAt) {
                            try await gate.human(paneID: "%1") {
                                written.withValue { $0.append(content.plainText) }
                            }
                        }
                    }
                }

                var closed = false
                let window = Self.makeWindow()
                let host = NSHostingView(rootView: RoomNotesView(
                    access: access,
                    title: "Restart Guard Room",
                    newNote: true,
                    terminalSender: sender,
                    close: { closed = true }
                ).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer {
                    window.contentView = nil
                    window.close()
                }

                let editor = try await Self.waitForEditor(in: host)
                editor.insertText("stale note after restart", replacementRange: .init(location: 0, length: 0))
                await Task.megaYield()
                try await Self.press("agent-note-editor-send", in: window)
                try await Self.wait { saveInFlight }

                // Agent completes a restart on the same pane %1 while saveDraft() is still in flight.
                try await gate.restart(paneID: "%1", inputClaim: nil) { claim in
                    try gate.perform(claim, beginsAgentExit: true) { }
                }
                let freshClaim = gate.claim(paneID: "%1")

                saveGate.continuation.yield()
                try await Self.wait { Self.values(in: window).contains { $0.contains("target terminal changed or closed") } }
                #expect(written.value.isEmpty)
                #expect(!closed)
                #expect(store.notes(for: scope).map(\.text) == ["stale note after restart"])
                // The restarted Agent's fresh workflow claim must remain intact.
                try gate.validate(freshClaim)
            }
        }
    }

    @Test("Reopening a hidden Mac panel on an empty Room auto-opens New Note once again without back-button loop (#4)")
    func macRetainedPanelReopenEmptyRoomAutoOpensNewNoteOnce() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
            let parent = KeyWindow(contentRect: .init(x: -10_000, y: -10_000, width: 1_000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            let originalResponder = NSTextView()
            parent.contentView = originalResponder
            parent.makeKeyAndOrderFront(nil)
            #expect(parent.makeFirstResponder(originalResponder))
            let controller = AgentNotesPanelController { frame in
                TestPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
            }
            controller.attach(to: parent)
            defer {
                controller.window?.contentView = nil
                controller.window?.close()
                parent.close()
            }

            // First open on empty Room auto-enters New Note.
            let shortcuts = MacKeyboardShortcuts(preferences: .inMemory())
            await controller.show(scope: scope, access: store.access(for: scope), title: "Empty Mac Room", newNote: false, shortcuts: shortcuts)
            let panel = try #require(controller.window)
            panel.setFrameOrigin(.init(x: -10_000, y: -10_000))
            let contentView = try #require(panel.contentView)
            _ = try await Self.waitForEditor(in: contentView)

            // Back returns to empty list without looping.
            try await Self.press("agent-note-back", in: panel)
            try await Self.wait { Self.editor(in: contentView) == nil && Self.node("agent-notes-active-list", in: panel) != nil }

            // Hide retained panel via Cmd+J.
            let hideEvent = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, characters: "j", charactersIgnoringModifiers: "j",
                isARepeat: false, keyCode: 38
            ))
            #expect(panel.performKeyEquivalent(with: hideEvent))
            try await Self.wait { !panel.isVisible }

            // Reopening the same retained panel on the still-empty Room auto-enters New Note once again.
            await controller.show(scope: scope, access: store.access(for: scope), title: "Empty Mac Room", newNote: false, shortcuts: shortcuts)
            #expect(controller.window === panel)
            _ = try await Self.waitForEditor(in: contentView)

            // Clicking Back again exits cleanly to empty list with no loop.
            try await Self.press("agent-note-back", in: panel)
            try await Self.wait { Self.editor(in: contentView) == nil && Self.node("agent-notes-active-list", in: panel) != nil }
        }
    }

    @Test("Deleting the last Done note, hiding, and reopening retained Mac panel auto-opens New Note once (#4)")
    func macRetainedPanelDeletingLastDoneNoteReopensToNewNote() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
            let doneID = try #require(try store.save("Last done note", for: scope))
            _ = try store.apply(.setStatus(id: doneID, status: .done), for: scope)

            let parent = KeyWindow(contentRect: .init(x: -10_000, y: -10_000, width: 1_000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            let originalResponder = NSTextView()
            parent.contentView = originalResponder
            parent.makeKeyAndOrderFront(nil)
            #expect(parent.makeFirstResponder(originalResponder))
            let controller = AgentNotesPanelController { frame in
                TestPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
            }
            controller.attach(to: parent)
            defer {
                if let sheet = controller.window?.attachedSheet {
                    controller.window?.endSheet(sheet)
                }
                controller.window?.contentView = nil
                controller.window?.close()
                parent.close()
            }

            let shortcuts = MacKeyboardShortcuts(preferences: .inMemory())
            await controller.show(scope: scope, access: store.access(for: scope), title: "Done Empty Room", newNote: false, shortcuts: shortcuts)
            let panel = try #require(controller.window)
            panel.setFrameOrigin(.init(x: -10_000, y: -10_000))
            let contentView = try #require(panel.contentView)
            _ = try await Self.waitForEditor(in: contentView)

            // Back jumps to Done Notes (showingDone == true).
            try await Self.press("agent-note-back", in: panel)
            _ = try await Self.waitFor("agent-note-open-\(doneID)", in: panel)

            // Open the last Done note and permanently delete it so the Room is completely empty while showingDone is true.
            try await Self.press("agent-note-open-\(doneID)", in: panel)
            _ = try await Self.waitForEditor(in: contentView)
            try await Self.press("agent-note-editor-delete", in: panel)
            try await Self.wait { panel.attachedSheet != nil }
            let deleteRoot = try #require(panel.attachedSheet?.contentView)
            try #require(Self.button(deleteRoot, title: "Delete")).performClick(nil)
            try await Self.wait { store.notes(for: scope).isEmpty && Self.editor(in: contentView) == nil }

            // Hide retained panel via Cmd+J, then reopen via Show Notes.
            let hideEvent = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, characters: "j", charactersIgnoringModifiers: "j",
                isARepeat: false, keyCode: 38
            ))
            #expect(panel.performKeyEquivalent(with: hideEvent))
            try await Self.wait { !panel.isVisible }

            await controller.show(scope: scope, access: store.access(for: scope), title: "Done Empty Room", newNote: false, shortcuts: shortcuts)
            #expect(controller.window === panel)
            _ = try await Self.waitForEditor(in: contentView)

            // Pressing Back exits to Active empty state without looping.
            try await Self.press("agent-note-back", in: panel)
            try await Self.wait { Self.editor(in: contentView) == nil && Self.node("agent-notes-active-list", in: panel) != nil }
        }
    }

    @Test("Reminder badge transitions to due across midnight without extra cache writes or network calls (#6)")
    func reminderBadgeUpdatesAcrossMidnight() throws {
        var gmt = Calendar(identifier: .gregorian)
        gmt.timeZone = .gmt
        let beforeMidnight = try #require(gmt.date(from: DateComponents(year: 2_026, month: 6, day: 10, hour: 23, minute: 59)))
        let afterMidnight = try #require(gmt.date(from: DateComponents(year: 2_026, month: 6, day: 11, hour: 0, minute: 1)))
        let reminderDate = try #require(RoomNoteDate(year: 2_026, month: 6, day: 11))

        let note = RoomNote(id: UUID(), text: "Standup", createdAt: beforeMidnight, updatedAt: beforeMidnight, reminderDate: reminderDate)
        let badgeBefore = RoomNotesBadge.from(summaries: [RoomNoteSummary(note)], at: beforeMidnight, calendar: gmt)
        #expect(badgeBefore.activeCount == 1)
        #expect(!badgeBefore.hasDueReminder)
        #expect(badgeBefore.earliestReminderDate == reminderDate)
        #expect(badgeBefore.accessibilitySummary == "1 active note")

        let badgeAfter = badgeBefore.resolved(at: afterMidnight, calendar: gmt)
        #expect(badgeAfter.activeCount == 1)
        #expect(badgeAfter.hasDueReminder)
        #expect(badgeAfter.earliestReminderDate == reminderDate)
        #expect(badgeAfter.accessibilitySummary == "1 active note, reminder due")
    }

    @Test("Resizable Mac panel preserves grid keyboard navigation and restores focus on close")
    func resizablePanelKeyboardNavigationAndFocusRestore() async throws {
        var copied: RoomNoteContent?
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { copied = $0 })
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
            for index in 0..<6 {
                _ = try store.save("Grid Note \(index)", for: scope)
            }
            let parent = KeyWindow(contentRect: .init(x: -10_000, y: -10_000, width: 1_000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            let originalResponder = NSTextView()
            parent.contentView = originalResponder
            parent.makeKeyAndOrderFront(nil)
            #expect(parent.makeFirstResponder(originalResponder))
            let controller = AgentNotesPanelController { frame in
                TestPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
            }
            controller.attach(to: parent)
            defer {
                controller.window?.contentView = nil
                controller.window?.close()
                parent.close()
            }

            await controller.show(scope: scope, access: store.access(for: scope), title: "Grid Room", newNote: false, shortcuts: MacKeyboardShortcuts(preferences: .inMemory()))
            let panel = try #require(controller.window)
            panel.setFrameOrigin(.init(x: -10_000, y: -10_000))
            #expect(panel.styleMask.contains(.resizable))
            #expect(panel.minSize == NSSize(width: 520, height: 400))

            // Resize to narrow width (2 columns) and navigate down one row via Down Arrow, then copy via Cmd+C.
            panel.setFrame(.init(x: -10_000, y: -10_000, width: 520, height: 420), display: true)
            panel.contentView?.layoutSubtreeIfNeeded()
            try await Self.wait { Self.node("agent-notes-active-list", in: panel) != nil }
            try await Task.sleep(for: .milliseconds(60))
            let downEvent = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}",
                isARepeat: false, keyCode: 125
            ))
            panel.sendEvent(downEvent)
            try await Task.sleep(for: .milliseconds(50))
            let copyEvent = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, characters: "c", charactersIgnoringModifiers: "c",
                isARepeat: false, keyCode: 8
            ))
            #expect(panel.performKeyEquivalent(with: copyEvent))
            try await Self.wait { copied != nil }
            // Newest-first store order: row 0 has indices [0, 1], pressing Down lands on index 2 ("Grid Note 3").
            #expect(copied?.plainText == "Grid Note 3")

            // Closing via Cmd+J restores focus back to originalResponder on parent window.
            let hideEvent = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, characters: "j", charactersIgnoringModifiers: "j",
                isARepeat: false, keyCode: 38
            ))
            #expect(panel.performKeyEquivalent(with: hideEvent))
            try await Self.wait { !panel.isVisible }
            #expect(parent.firstResponder === originalResponder)
        }
    }

    @Test("Cross-room New Note requests during an in-flight save serialize to the latest target without dropping either room")
    func crossRoomSwitchWhileSavingOpensLatestTarget() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore()
            let scopeA = RoomNoteScope(hostID: nil, roomID: UUID())
            let scopeB = RoomNoteScope(hostID: nil, roomID: UUID())
            let scopeC = RoomNoteScope(hostID: nil, roomID: UUID())
            _ = try store.save("Existing A note", for: scopeA)

            var saveStarted = false
            var releaseSave: CheckedContinuation<Void, Never>?
            let delayedAccessA = RoomNotesAccess(
                revision: { store.revision },
                perform: { operation in
                    if case .save = operation {
                        saveStarted = true
                        await withCheckedContinuation { continuation in
                            releaseSave = continuation
                        }
                    }
                    return try store.apply(operation, for: scopeA)
                }
            )

            let parent = KeyWindow(contentRect: .init(x: -10_000, y: -10_000, width: 1_000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            parent.contentView = NSTextView()
            parent.makeKeyAndOrderFront(nil)
            let controller = AgentNotesPanelController { frame in
                TestPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
            }
            controller.attach(to: parent)
            defer {
                controller.window?.contentView = nil
                controller.window?.close()
                parent.close()
            }

            let shortcuts = MacKeyboardShortcuts(preferences: .inMemory())
            await controller.show(scope: scopeA, access: delayedAccessA, title: "Room A", newNote: true, shortcuts: shortcuts)
            let panelA = try #require(controller.window)
            panelA.setFrameOrigin(.init(x: -10_000, y: -10_000))
            let contentA = try #require(panelA.contentView)
            let editorA = try await Self.waitForEditor(in: contentA)
            editorA.insertText("Unsaved draft in Room A", replacementRange: .init(location: NSNotFound, length: 0))

            // Start switching to Room B (begins async save of Room A), then immediately request Room C while A is still saving.
            let switchB = Task {
                await controller.show(scope: scopeB, access: store.access(for: scopeB), title: "Room B", newNote: true, shortcuts: shortcuts)
            }
            try await Self.wait { saveStarted }
            await controller.show(scope: scopeC, access: store.access(for: scopeC), title: "Room C", newNote: true, shortcuts: shortcuts)

            // Unblock Room A's save -> Room A disposes, superseded Room B is skipped, and Room C opens cleanly.
            releaseSave?.resume()
            releaseSave = nil
            await switchB.value

            let panelC = try #require(controller.window)
            #expect(panelC !== panelA)
            panelC.setFrameOrigin(.init(x: -10_000, y: -10_000))
            try await Self.wait {
                Self.values(in: panelC).contains("Room C") && Self.editor(in: panelC.contentView ?? NSView()) != nil
            }
            #expect(store.notes(for: scopeA).contains { $0.content.plainText == "Unsaved draft in Room A" })
        }
    }

    @Test("Cross-room New Note switch preserves the active draft and aborts switching when the in-flight save fails")
    func crossRoomSwitchPreservesDraftWhenInFlightSaveFails() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore()
            let scopeA = RoomNoteScope(hostID: nil, roomID: UUID())
            let scopeB = RoomNoteScope(hostID: nil, roomID: UUID())
            let scopeC = RoomNoteScope(hostID: nil, roomID: UUID())

            var saveStarted = false
            var releaseSave: CheckedContinuation<Void, Never>?
            let failingAccessA = RoomNotesAccess(
                revision: { store.revision },
                perform: { operation in
                    if case .save = operation {
                        saveStarted = true
                        await withCheckedContinuation { continuation in
                            releaseSave = continuation
                        }
                        throw RoomNotesWire.Failure("Disk full")
                    }
                    return try store.apply(operation, for: scopeA)
                }
            )

            let parent = KeyWindow(contentRect: .init(x: -10_000, y: -10_000, width: 1_000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            parent.contentView = NSTextView()
            parent.makeKeyAndOrderFront(nil)
            let controller = AgentNotesPanelController { frame in
                TestPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
            }
            controller.attach(to: parent)
            defer {
                controller.window?.contentView = nil
                controller.window?.close()
                parent.close()
            }

            let shortcuts = MacKeyboardShortcuts(preferences: .inMemory())
            await controller.show(scope: scopeA, access: failingAccessA, title: "Room A", newNote: true, shortcuts: shortcuts)
            let panelA = try #require(controller.window)
            panelA.setFrameOrigin(.init(x: -10_000, y: -10_000))
            let contentA = try #require(panelA.contentView)
            let editorA = try await Self.waitForEditor(in: contentA)
            editorA.insertText("Draft that must survive failure", replacementRange: .init(location: NSNotFound, length: 0))

            let switchB = Task {
                await controller.show(scope: scopeB, access: store.access(for: scopeB), title: "Room B", newNote: true, shortcuts: shortcuts)
            }
            try await Self.wait { saveStarted }
            await controller.show(scope: scopeC, access: store.access(for: scopeC), title: "Room C", newNote: true, shortcuts: shortcuts)

            releaseSave?.resume()
            releaseSave = nil
            await switchB.value

            #expect(controller.window === panelA)
            #expect(panelA.isVisible)
            #expect(Self.editor(in: contentA)?.string == "Draft that must survive failure")
        }
    }

    @Test("AppSettings showHiddenFilesByDefault defaults to true, persists false, and is discoverable in SettingsSearch")
    func fileOpeningHiddenFilesSettingAndSearch() {
        let preferences = PreferencesService.inMemory()
        withDependencies { $0[PreferencesService.self] = preferences } operation: {
            let settings = AppSettings()
            #expect(settings.showHiddenFilesByDefault)
            #expect(FileOpeningPreferences.showHiddenFilesByDefault(in: preferences))

            settings.showHiddenFilesByDefault = false
            #expect(preferences.optionalBool(FileOpeningPreferences.showHiddenFilesByDefaultKey) == false)
            #expect(!FileOpeningPreferences.showHiddenFilesByDefault(in: preferences))
            #expect(!AppSettings().showHiddenFilesByDefault)

            #expect(SettingsSearchItem.matching("hidden").contains { $0.section == .fileOpening })
            #expect(SettingsSearchItem.matching("隐藏").contains { $0.section == .fileOpening })
        }
    }

    @Test("Panel-initiated Cmd+S save coordinates cross-room switch on success and preserves draft on failure", arguments: [false, true])
    func panelInitiatedSaveCoordinatesCrossRoomSwitchAndFailure(shouldFailSave: Bool) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore()
            let scopeA = RoomNoteScope(hostID: nil, roomID: UUID())
            let scopeB = RoomNoteScope(hostID: nil, roomID: UUID())
            var saveStarted = false
            var releaseSave: CheckedContinuation<Void, Never>?
            let delayedAccessA = RoomNotesAccess(
                revision: { store.revision },
                perform: { operation in
                    if case .save = operation {
                        saveStarted = true
                        await withCheckedContinuation { continuation in
                            releaseSave = continuation
                        }
                        if shouldFailSave {
                            throw RoomNotesWire.Failure("Disk full")
                        }
                    }
                    return try store.apply(operation, for: scopeA)
                }
            )

            let parent = KeyWindow(contentRect: .init(x: -10_000, y: -10_000, width: 1_000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            parent.contentView = NSTextView()
            parent.makeKeyAndOrderFront(nil)
            let controller = AgentNotesPanelController { frame in
                TestPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
            }
            controller.attach(to: parent)
            defer {
                controller.window?.contentView = nil
                controller.window?.close()
                parent.close()
            }

            let shortcuts = MacKeyboardShortcuts(preferences: .inMemory())
            await controller.show(scope: scopeA, access: delayedAccessA, title: "Room A", newNote: true, shortcuts: shortcuts)
            let panelA = try #require(controller.window)
            panelA.setFrameOrigin(.init(x: -10_000, y: -10_000))
            let contentA = try #require(panelA.contentView)
            let editorA = try await Self.waitForEditor(in: contentA)
            let draftText = shouldFailSave ? "Cmd+S failing draft" : "Cmd+S succeeded draft"
            editorA.insertText(draftText, replacementRange: .init(location: NSNotFound, length: 0))

            // Trigger panel-initiated Cmd+S while controller.isTransitioning is still false.
            let saveEvent = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command],
                timestamp: 0, windowNumber: panelA.windowNumber, context: nil,
                characters: "s", charactersIgnoringModifiers: "s",
                isARepeat: false, keyCode: 1
            ))
            #expect(panelA.performKeyEquivalent(with: saveEvent))
            try await Self.wait { saveStarted }

            // Click Room B New Note while Room A's panel-initiated save is still in flight.
            let switchB = Task {
                await controller.show(scope: scopeB, access: store.access(for: scopeB), title: "Room B", newNote: true, shortcuts: shortcuts)
            }
            try await Task.sleep(for: .milliseconds(40))
            releaseSave?.resume()
            releaseSave = nil
            await switchB.value

            if shouldFailSave {
                #expect(controller.window === panelA)
                #expect(panelA.isVisible)
                #expect(Self.editor(in: contentA)?.string == draftText)
            } else {
                let panelB = try #require(controller.window)
                #expect(panelB !== panelA)
                panelB.setFrameOrigin(.init(x: -10_000, y: -10_000))
                try await Self.wait {
                    Self.values(in: panelB).contains("Room B") && Self.editor(in: panelB.contentView ?? NSView()) != nil
                }
                #expect(store.notes(for: scopeA).contains { $0.content.plainText == draftText })
            }
        }
    }

    @Test("Consecutive dismiss calls during an in-flight save do not close the subsequent show")
    func consecutiveDismissCallsDoNotCloseNextShow() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore()
            let scopeA = RoomNoteScope(hostID: nil, roomID: UUID())
            let scopeB = RoomNoteScope(hostID: nil, roomID: UUID())

            var saveStarted = false
            var releaseSave: CheckedContinuation<Void, Never>?
            let delayedAccessA = RoomNotesAccess(
                revision: { store.revision },
                perform: { operation in
                    if case .save = operation {
                        saveStarted = true
                        await withCheckedContinuation { continuation in
                            releaseSave = continuation
                        }
                    }
                    return try store.apply(operation, for: scopeA)
                }
            )

            let parent = KeyWindow(contentRect: .init(x: -10_000, y: -10_000, width: 1_000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            parent.contentView = NSTextView()
            parent.makeKeyAndOrderFront(nil)
            let controller = AgentNotesPanelController { frame in
                TestPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
            }
            controller.attach(to: parent)
            defer {
                controller.window?.contentView = nil
                controller.window?.close()
                parent.close()
            }

            let shortcuts = MacKeyboardShortcuts(preferences: .inMemory())
            await controller.show(scope: scopeA, access: delayedAccessA, title: "Room A", newNote: true, shortcuts: shortcuts)
            let panelA = try #require(controller.window)
            panelA.setFrameOrigin(.init(x: -10_000, y: -10_000))
            let contentA = try #require(panelA.contentView)
            let editorA = try await Self.waitForEditor(in: contentA)
            editorA.insertText("Draft before double dismiss", replacementRange: .init(location: NSNotFound, length: 0))

            // Simulate consecutive room switches triggering overlapping dismiss() calls.
            controller.dismiss()
            try await Self.wait { saveStarted }
            controller.dismiss()

            releaseSave?.resume()
            releaseSave = nil
            try await Self.wait { controller.window == nil }
            try await Task.sleep(for: .milliseconds(50))

            // Subsequent New Note request must remain visible and not be closed by stale pendingDismiss.
            await controller.show(scope: scopeB, access: store.access(for: scopeB), title: "Room B", newNote: true, shortcuts: shortcuts)
            let panelB = try #require(controller.window)
            panelB.setFrameOrigin(.init(x: -10_000, y: -10_000))
            try await Task.sleep(for: .milliseconds(80))
            #expect(controller.window === panelB)
            #expect(panelB.isVisible)
            try await Self.wait {
                Self.values(in: panelB).contains("Room B") && Self.editor(in: panelB.contentView ?? NSView()) != nil
            }
            #expect(store.notes(for: scopeA).contains { $0.content.plainText == "Draft before double dismiss" })
        }
    }

    @Test("Unpairing a Host while editing a Room Note keeps the draft mounted, blocks saving, and leaves Copy and Discard usable")
    func liveRoomNotesAccessPreservesDraftAfterHostUnpair() async throws {
        var copied: RoomNoteContent?
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[RoomNoteClipboardClient.self] = .init(hasContent: { copied != nil }, read: { copied }, write: { copied = $0 })
            $0.continuousClock = ImmediateClock()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let manager = try await ViewerConnectionManager()
            let partnerKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let host = PairedHost(
                id: "unpair-host",
                hostName: "Remote Mac",
                username: "dev",
                partnerPublicKey: partnerKey.base64EncodedString(),
                partnerPublicKeyId: "k1"
            )
            let e2ee = try await E2EEService()
            let connection = ViewerConnection(pairedDevice: host, e2eeService: e2ee)
            var commandCount = 0
            let emptyPayload = Data("[]".utf8)
            connection.relayClient.testCommandHandler = { command in
                commandCount += 1
                return CommandResponseMessage(
                    commandId: command.id,
                    success: true,
                    roomNotes: .chunk(.init(revision: UUID(), offset: 0, total: emptyPayload.count, data: emptyPayload))
                )
            }
            manager.registerConnectionForTesting(connection)

            let roomID = UUID()
            let access = manager.liveRoomNotesAccess(hostID: host.id, roomID: roomID)
            var closeHandler: ((Bool) async -> Bool)?
            var closed = false
            let window = Self.makeWindow()
            let view = RoomNotesView(
                access: access,
                title: "Room A",
                newNote: true,
                terminalSender: nil,
                registerClose: { closeHandler = $0 },
                close: { closed = true }
            ).transaction { $0.disablesAnimations = true }
            window.contentView = NSHostingView(rootView: view)
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            let content = try #require(window.contentView)
            let editor = try await Self.waitForEditor(in: content)
            editor.insertText("Unsaved draft before unpair", replacementRange: .init(location: NSNotFound, length: 0))

            // Remove Host connection just like ViewerConnectionManager.onUnpaired.
            await manager.disconnect(from: host.id)
            let commandsAtUnpair = commandCount

            // Attempting to close/save must fail cleanly without sending to the removed Host or losing the draft.
            let closeSucceeded = await closeHandler?(false)
            #expect(closeSucceeded == false)
            #expect(!closed)
            #expect(commandCount == commandsAtUnpair)
            #expect(Self.editor(in: content)?.string == "Unsaved draft before unpair")
            try await Self.wait {
                Self.values(in: window).contains { $0.contains("no longer paired") }
            }

            // User can still copy the draft to rescue it and explicitly discard to close.
            try await Self.press("agent-note-editor-copy", in: window)
            try await Self.wait { copied?.plainText == "Unsaved draft before unpair" }

            try await Self.press("agent-note-editor-discard", in: window)
            try await Self.wait { closed }
        }
    }

    @Test("Same-room presentation save failure aborts queued cross-room switch without retrying", arguments: [false, true])
    func sameRoomPresentationSaveFailureStopsQueuedSwitchWithoutRetrying(shouldFailFirstSave: Bool) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[RoomNotesStorageClient.self] = .inMemory()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore()
            let scopeA = RoomNoteScope(hostID: nil, roomID: UUID())
            let scopeB = RoomNoteScope(hostID: nil, roomID: UUID())

            var saveCount = 0
            var releaseFirstSave: CheckedContinuation<Void, Never>?
            let delayedAccessA = RoomNotesAccess(
                revision: { store.revision },
                perform: { operation in
                    if case .save = operation {
                        saveCount += 1
                        let attempt = saveCount
                        if attempt == 1 {
                            await withCheckedContinuation { continuation in
                                releaseFirstSave = continuation
                            }
                            if shouldFailFirstSave {
                                throw RoomNotesWire.Failure("Disk full")
                            }
                        }
                    }
                    return try store.apply(operation, for: scopeA)
                }
            )

            let parent = KeyWindow(contentRect: .init(x: -10_000, y: -10_000, width: 1_000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            parent.contentView = NSTextView()
            parent.makeKeyAndOrderFront(nil)
            let controller = AgentNotesPanelController { frame in
                TestPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
            }
            controller.attach(to: parent)
            defer {
                controller.window?.contentView = nil
                controller.window?.close()
                parent.close()
            }

            let shortcuts = MacKeyboardShortcuts(preferences: .inMemory())
            await controller.show(scope: scopeA, access: delayedAccessA, title: "Room A", newNote: true, shortcuts: shortcuts)
            let panelA = try #require(controller.window)
            panelA.setFrameOrigin(.init(x: -10_000, y: -10_000))
            let contentA = try #require(panelA.contentView)
            let editorA = try await Self.waitForEditor(in: contentA)
            editorA.insertText("Same-room draft", replacementRange: .init(location: NSNotFound, length: 0))

            // 1. Trigger same-room New Note (suspends on save #1 inside registerPresentation -> beginNew).
            let sameRoomShow = Task {
                await controller.show(scope: scopeA, access: delayedAccessA, title: "Room A", newNote: true, shortcuts: shortcuts)
            }
            try await Self.wait { saveCount == 1 }

            // 2. While save #1 is in flight, queue cross-room New Note for Room B.
            await controller.show(scope: scopeB, access: store.access(for: scopeB), title: "Room B", newNote: true, shortcuts: shortcuts)

            // 3. Release save #1 and verify failure stops without retry while success proceeds once to Room B.
            releaseFirstSave?.resume()
            releaseFirstSave = nil
            await sameRoomShow.value

            #expect(saveCount == 1)
            if shouldFailFirstSave {
                #expect(controller.window === panelA)
                #expect(panelA.isVisible)
                #expect(Self.editor(in: contentA)?.string == "Same-room draft")
            } else {
                let panelB = try #require(controller.window)
                #expect(panelB !== panelA)
                panelB.setFrameOrigin(.init(x: -10_000, y: -10_000))
                try await Self.wait {
                    Self.values(in: panelB).contains("Room B") && Self.editor(in: panelB.contentView ?? NSView()) != nil
                }
                #expect(store.notes(for: scopeA).contains { $0.content.plainText == "Same-room draft" })
            }
        }
    }

    @Test("Unpairing the last paired Host keeps the root-hosted Room Notes sheet mounted with its draft intact")
    func lastPairedHostUnpairKeepsRootNotesSheetMountedWithDraft() async throws {
        var copied: RoomNoteContent?
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[RoomNoteClipboardClient.self] = .init(hasContent: { copied != nil }, read: { copied }, write: { copied = $0 })
            $0.continuousClock = ImmediateClock()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let manager = try await ViewerConnectionManager()
            let partnerKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let host = PairedHost(
                id: "only-host",
                hostName: "Only Mac",
                username: "dev",
                partnerPublicKey: partnerKey.base64EncodedString(),
                partnerPublicKeyId: "k-only"
            )
            let e2ee = try await E2EEService()
            let connection = ViewerConnection(pairedDevice: host, e2eeService: e2ee)
            var commandCount = 0
            let emptyPayload = Data("[]".utf8)
            connection.relayClient.testCommandHandler = { command in
                commandCount += 1
                return CommandResponseMessage(
                    commandId: command.id,
                    success: true,
                    roomNotes: .chunk(.init(revision: UUID(), offset: 0, total: emptyPayload.count, data: emptyPayload))
                )
            }
            manager.registerConnectionForTesting(connection)

            let rootState = PairingRootState(pairedHostIDs: [host.id])
            let presenter = RoomNotesSheetPresenter()
            let clipboardClient = RoomNoteClipboardClient(hasContent: { copied != nil }, read: { copied }, write: { copied = $0 })
            var closeHandler: ((Bool) async -> Bool)?
            let window = Self.makeWindow()
            window.contentView = NSHostingView(rootView: RootSheetShell(
                state: rootState,
                presenter: presenter,
                clipboard: clipboardClient,
                registerClose: { closeHandler = $0 }
            ).transaction { $0.disablesAnimations = true })
            window.orderBack(nil)
            defer {
                for sheet in window.sheets {
                    window.endSheet(sheet)
                    sheet.close()
                }
                window.contentView = nil
                window.close()
            }

            try await Self.wait { Self.values(in: window).contains("Paired Main Root") }

            presenter.present(.init(
                access: manager.liveRoomNotesAccess(hostID: host.id, roomID: UUID()),
                title: "Only Room",
                newNote: true,
                terminalSender: nil
            ))
            try await Self.wait { window.sheets.first != nil }
            let sheetBefore = try #require(window.sheets.first)
            let sheetContent = try #require(sheetBefore.contentView)
            let editor = try await Self.waitForEditor(in: sheetContent)
            editor.insertText("Last host unsaved draft", replacementRange: .init(location: NSNotFound, length: 0))

            // Remove the LAST paired Host just like ContentView.onUnpaired -> settings.isPaired becomes false.
            await manager.disconnect(from: host.id)
            rootState.pairedHostIDs.removeAll { $0 == host.id }
            #expect(!rootState.isPaired)
            try await Self.wait { Self.values(in: window).contains("Pairing Root") }
            let commandsAtUnpair = commandCount

            // The root-hosted sheet remains the exact same mounted window with the draft preserved.
            #expect(presenter.isPresented)
            #expect(window.sheets.first === sheetBefore)
            #expect(Self.editor(in: sheetContent)?.string == "Last host unsaved draft")

            let closeSucceeded = await closeHandler?(false)
            #expect(closeSucceeded == false)
            #expect(presenter.isPresented)
            #expect(commandCount == commandsAtUnpair)

            try await Self.press("agent-note-editor-copy", in: sheetBefore)
            try await Self.wait { copied?.plainText == "Last host unsaved draft" }

            try await Self.press("agent-note-editor-discard", in: sheetBefore)
            try await Self.wait { !presenter.isPresented }
        }
    }

    @Test("Existing note unsaved changes after Host unpair expose Discard and exit with zero writes")
    func existingNoteUnsavedChangesAfterUnpairCanCopyAndDiscardWithoutWrites() async throws {
        var copied: RoomNoteContent?
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[RoomNoteClipboardClient.self] = .init(hasContent: { copied != nil }, read: { copied }, write: { copied = $0 })
            $0.continuousClock = ImmediateClock()
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let store = AgentNotesStore()
            let roomID = UUID()
            let existingID = try #require(try store.save("Original saved note", for: .init(hostID: nil, roomID: roomID)))

            let manager = try await ViewerConnectionManager()
            let partnerKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let host = PairedHost(
                id: "existing-note-host",
                hostName: "Remote Mac",
                username: "dev",
                partnerPublicKey: partnerKey.base64EncodedString(),
                partnerPublicKeyId: "k-existing"
            )
            let e2ee = try await E2EEService()
            let connection = ViewerConnection(pairedDevice: host, e2eeService: e2ee)
            var commandCount = 0
            connection.relayClient.testCommandHandler = { command in
                commandCount += 1
                guard case let .manageRoomNotes(request) = command.command else {
                    return CommandResponseMessage.success(for: command.id)
                }
                do {
                    let reply = try await store.handleRequest(request, senderID: "viewer-test", isAvailable: { true })
                    return CommandResponseMessage(commandId: command.id, success: true, roomNotes: reply)
                } catch {
                    return CommandResponseMessage(commandId: command.id, success: false, error: error.localizedDescription)
                }
            }
            manager.registerConnectionForTesting(connection)

            let liveAccess = manager.liveRoomNotesAccess(hostID: host.id, roomID: roomID)
            let localScope = RoomNoteScope(hostID: nil, roomID: roomID)
            let localAccess = store.access(for: localScope)
            var writeCount = 0
            let access = RoomNotesAccess(
                revision: { manager.connection(for: host.id) != nil ? localAccess.revision() : liveAccess.revision() },
                supportsImages: { manager.connection(for: host.id) != nil ? localAccess.supportsImages() : liveAccess.supportsImages() },
                supportsCompletion: { manager.connection(for: host.id) != nil ? localAccess.supportsCompletion() : liveAccess.supportsCompletion() },
                supportsStatus: { manager.connection(for: host.id) != nil ? localAccess.supportsStatus() : liveAccess.supportsStatus() },
                supportsDates: { manager.connection(for: host.id) != nil ? localAccess.supportsDates() : liveAccess.supportsDates() },
                load: { operation in
                    if manager.connection(for: host.id) == nil {
                        return try await liveAccess.load(operation)
                    }
                    if case .save = operation {
                        writeCount += 1
                    }
                    if case .saveContent = operation {
                        writeCount += 1
                    }
                    return try await localAccess.load(operation)
                },
                content: { summary in
                    if manager.connection(for: host.id) == nil {
                        return try await liveAccess.content(summary)
                    }
                    return try await localAccess.content(summary)
                },
                perform: { operation in
                    if manager.connection(for: host.id) == nil {
                        return try await liveAccess.perform(operation)
                    }
                    if case .save = operation {
                        writeCount += 1
                    }
                    if case .saveContent = operation {
                        writeCount += 1
                    }
                    return try await localAccess.perform(operation)
                }
            )

            var closeHandler: ((Bool) async -> Bool)?
            var closed = false
            let window = Self.makeWindow()
            window.contentView = NSHostingView(rootView: RoomNotesView(
                access: access,
                title: "Existing Room",
                newNote: false,
                terminalSender: nil,
                registerClose: { closeHandler = $0 },
                close: { closed = true }
            ).transaction { $0.disablesAnimations = true })
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            let content = try #require(window.contentView)
            try await Self.press("agent-note-open-\(existingID)", in: window)
            let editor = try await Self.waitForEditor(in: content)
            #expect(editor.string == "Original saved note")
            // Healthy existing-note editing does not clutter the header with Discard.
            #expect(Self.node("agent-note-editor-discard", in: window) == nil)

            editor.setSelectedRange(.init(location: editor.string.utf16.count, length: 0))
            editor.insertText(" + edited offline", replacementRange: .init(location: editor.string.utf16.count, length: 0))

            // Unpair the Host while editing the existing note.
            await manager.disconnect(from: host.id)
            let commandsAtUnpair = commandCount
            let writesAtUnpair = writeCount

            // Saving/closing must fail without writing to the unpaired Host and reveal Discard.
            let closeBeforeDiscard = await closeHandler?(false)
            #expect(closeBeforeDiscard == false)
            #expect(!closed)
            #expect(commandCount == commandsAtUnpair)
            #expect(writeCount == writesAtUnpair)
            #expect(Self.editor(in: content)?.string == "Original saved note + edited offline")
            try await Self.wait {
                Self.values(in: window).contains { $0.contains("no longer paired") }
            }
            _ = try await Self.waitFor("agent-note-editor-discard", in: window)

            // User can rescue modified text via Copy, then Discard and exit cleanly with zero writes.
            try await Self.press("agent-note-editor-copy", in: window)
            try await Self.wait { copied?.plainText == "Original saved note + edited offline" }

            try await Self.press("agent-note-editor-discard", in: window)
            try await Self.wait { Self.editor(in: content) == nil }
            #expect(commandCount == commandsAtUnpair)
            #expect(writeCount == writesAtUnpair)

            let closeAfterDiscard = await closeHandler?(false)
            #expect(closeAfterDiscard == true)
            #expect(closed)
            #expect(commandCount == commandsAtUnpair)
            #expect(writeCount == writesAtUnpair)
        }
    }

    @Test("SidebarRoomNewNoteContainer invokes New Note action without selecting the room and hides action when unavailable")
    func sidebarRoomNewNoteActionDoesNotSelectRoom() async throws {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        var selectedCount = 0
        var newNoteCount = 0
        let window = NSWindow(
            contentRect: .init(x: -10_000, y: -10_000, width: 320, height: 180),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: VStack {
            SidebarRoomNewNoteContainer(
                roomName: "alpha",
                accessibilityID: "room-row-new-note-local-alpha",
                onNewNote: { newNoteCount += 1 }
            ) {
                Button("alpha") { selectedCount += 1 }
            }
            .accessibilityIdentifier("sidebar-room-container-alpha")
            SidebarRoomNewNoteContainer(
                roomName: "offline",
                accessibilityID: "room-row-new-note-remote-offline",
                onNewNote: nil
            ) {
                Button("offline") { selectedCount += 1 }
            }
            .accessibilityIdentifier("sidebar-room-container-offline")
        })
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        try await Self.performAccessibilityAction("New Note", on: "sidebar-room-container-alpha", in: window)
        #expect(newNoteCount == 1)
        #expect(selectedCount == 0)

        let disabledContainer = try await Self.waitFor("sidebar-room-container-offline", in: window)
        let actionsSelector = NSSelectorFromString("accessibilityCustomActions")
        let disabledActions = disabledContainer.responds(to: actionsSelector)
            ? (disabledContainer.perform(actionsSelector)?.takeUnretainedValue() as? [NSAccessibilityCustomAction] ?? [])
            : []
        #expect(!disabledActions.contains { $0.name == "New Note" })
    }

    @Test("Old Host capability gating disables image terminal paste when host lacks image support")
    func oldHostCapabilityGatingDisablesImageSend() async throws {
        try await withMainSerialExecutor {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let store = AgentNotesStore(), scope = RoomNoteScope(hostID: nil, roomID: UUID())
                let bitmap = try #require(NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
                ))
                let image = try RoomNoteImage(data: #require(bitmap.representation(using: .png, properties: [:])), format: .png)
                let id = UUID()
                _ = try store.apply(.saveContent(id: id, content: .init(blocks: [.text("Pic"), .image(image)]), expectedContent: nil), for: scope)

                let sender = RoomNoteTerminalSender(canSendImages: { false }) {
                    RoomNoteTerminalTarget(canSendImages: false) { _ in
                        Issue.record("Must not send image note when target lacks image support")
                    }
                }
                let access = RoomNotesAccess(revision: { store.revision }, supportsImages: { false }, supportsCompletion: { false }, supportsStatus: { false }, supportsDates: { false }) {
                    try store.apply($0, for: scope)
                }
                let window = Self.makeWindow()
                let host = NSHostingView(rootView: RoomNotesView(
                    access: access,
                    title: "Legacy Host",
                    newNote: false,
                    terminalSender: sender,
                    close: { }
                ).transaction { $0.disablesAnimations = true })
                window.contentView = host
                window.orderBack(nil)
                defer { window.contentView = nil
                    window.close()
                }
                try await Self.press("agent-note-open-\(id)", in: window)
                let sendButton = try await Self.waitFor("agent-note-editor-send", in: window)
                let addImages = try await Self.waitFor("agent-note-add-images", in: window)
                let statusButton = try await Self.waitFor("agent-note-editor-done", in: window)
                let reminder = try await Self.waitFor("agent-note-reminder-add", in: window)
                #expect(!Self.enabled(sendButton))
                #expect(!Self.enabled(addImages))
                #expect(!Self.enabled(statusButton))
                #expect(!Self.enabled(reminder))
            }
        }
    }

    // MARK: - Helpers

    @Observable
    @MainActor
    final class PairingRootState {
        var pairedHostIDs: [String]
        var isPaired: Bool {
            !pairedHostIDs.isEmpty
        }

        init(pairedHostIDs: [String]) {
            self.pairedHostIDs = pairedHostIDs
        }
    }

    @MainActor
    private struct RootSheetShell: View {
        let state: PairingRootState
        @Bindable var presenter: RoomNotesSheetPresenter
        let clipboard: RoomNoteClipboardClient
        let registerClose: (@escaping (Bool) async -> Bool) -> Void

        var body: some View {
            Group {
                if state.isPaired {
                    Text("Paired Main Root")
                } else {
                    Text("Pairing Root")
                }
            }
            .frame(width: 640, height: 480)
            .sheet(item: $presenter.presentation) { presentation in
                withDependencies {
                    $0[PreferencesService.self] = .inMemory()
                    $0[RoomNoteClipboardClient.self] = clipboard
                    $0.continuousClock = ImmediateClock()
                    $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
                } operation: {
                    RoomNotesView(
                        access: presentation.access,
                        title: presentation.title,
                        newNote: presentation.newNote,
                        terminalSender: presentation.terminalSender,
                        registerClose: registerClose,
                        close: { presenter.dismiss() }
                    )
                    .frame(width: 540, height: 420)
                }
            }
        }
    }

    final private class KeyWindow: NSWindow {
        override var isKeyWindow: Bool {
            true
        }
    }

    final private class TestPanel: NSPanel {
        override var isKeyWindow: Bool {
            isVisible
        }

        override var canBecomeKey: Bool {
            true
        }
    }

    private static func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 540),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    private static func button(_ view: NSView, title: String) -> NSButton? {
        if let button = view as? NSButton, button.title == title {
            return button
        }
        return view.subviews.lazy.compactMap { button($0, title: title) }.first
    }

    private static func editor(in view: NSView) -> AgentNoteNativeTextView? {
        (view as? AgentNoteNativeTextView) ?? view.subviews.lazy.compactMap { editor(in: $0) }.first
    }

    private static func waitForEditor(in view: NSView) async throws -> AgentNoteNativeTextView {
        for _ in 0..<100 {
            if let found = editor(in: view), found.isEditable {
                return found
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw RoomNotesWire.Failure("Note editor did not appear")
    }

    private static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<120 {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw RoomNotesWire.Failure("Timed out waiting for Notes UI state")
    }

    private static func nodes(_ root: NSObject) -> [NSObject] {
        var queue = [root], result: [NSObject] = [], seen: Set<ObjectIdentifier> = []
        while !queue.isEmpty {
            let item = queue.removeFirst()
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            result.append(item)
            let selector = NSSelectorFromString("accessibilityChildren")
            if item.responds(to: selector), let children = item.perform(selector)?.takeUnretainedValue() as? [NSObject] {
                queue.append(contentsOf: children)
            }
            if let view = item as? NSView {
                queue.append(contentsOf: view.subviews)
            }
        }
        return result
    }

    private static func node(_ id: String, in window: NSWindow) -> NSObject? {
        let selector = NSSelectorFromString("accessibilityIdentifier")
        return nodes(window).first {
            $0.responds(to: selector) && $0.perform(selector)?.takeUnretainedValue() as? String == id
        }
    }

    private static func waitFor(_ id: String, in window: NSWindow) async throws -> NSObject {
        for _ in 0..<120 {
            if let found = node(id, in: window) {
                return found
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw RoomNotesWire.Failure("Missing accessibility node: \(id)")
    }

    private static func enabled(_ node: NSObject) -> Bool {
        let selector = NSSelectorFromString("isAccessibilityEnabled")
        guard node.responds(to: selector), let method = node.method(for: selector) else { return false }
        return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
    }

    private static func press(_ id: String, in window: NSWindow) async throws {
        let target = try await waitFor(id, in: window)
        let selector = NSSelectorFromString("accessibilityPerformPress")
        let method = try #require(target.method(for: selector))
        _ = unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(target, selector)
        await Task.megaYield()
    }

    private static func performAccessibilityAction(_ name: String, on id: String, in window: NSWindow) async throws {
        let target = try await waitFor(id, in: window)
        let actionsSelector = NSSelectorFromString("accessibilityCustomActions")
        guard
            target.responds(to: actionsSelector),
            let actions = target.perform(actionsSelector)?.takeUnretainedValue() as? [NSAccessibilityCustomAction],
            let action = actions.first(where: { $0.name == name }) else {
            throw RoomNotesWire.Failure("Missing custom accessibility action '\(name)' on \(id)")
        }
        if let handler = action.handler {
            #expect(handler())
        } else if let actionTarget = action.target, let selector = action.selector {
            _ = actionTarget.perform(selector)
        } else {
            throw RoomNotesWire.Failure("Custom accessibility action '\(name)' has no handler")
        }
        await Task.megaYield()
    }

    private static func values(in window: NSWindow) -> [String] {
        let selector = NSSelectorFromString("accessibilityValue")
        let titleSelector = NSSelectorFromString("accessibilityTitle")
        return nodes(window).flatMap { item -> [String] in
            var strings: [String] = []
            if item.responds(to: selector), let value = item.perform(selector)?.takeUnretainedValue() as? String {
                strings.append(value)
            }
            if item.responds(to: titleSelector), let title = item.perform(titleSelector)?.takeUnretainedValue() as? String {
                strings.append(title)
            }
            return strings
        }
    }
}
