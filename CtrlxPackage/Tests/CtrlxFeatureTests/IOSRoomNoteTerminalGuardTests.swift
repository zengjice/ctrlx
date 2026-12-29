#if os(macOS)
    import AppKit
    import CtrlxCommon
    import CtrlxNetworking
    import Dependencies
    import Foundation
    import SwiftUI
    import Testing
    @testable import CtrlxFeature

    @MainActor
    @Suite("iOS Room Notes root-sheet terminal target guard", .serialized)
    struct IOSRoomNoteTerminalGuardTests {
        @Test(
            "Switching rooms via notification during an in-flight Send to Terminal rejects pasting into both Room A and Room B while keeping the draft",
            arguments: ["navigation-and-disappear", "navigation-epoch-only", "disappear-only"]
        )
        func notificationRoomSwitchDuringInFlightSaveBlocksTerminalPaste(invalidationMode: String) async throws {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.continuousClock = ImmediateClock()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

                let roomAID = UUID()
                let paneIdentityA = WorkspacePaneIdentity(
                    serverID: "srv-1",
                    sessionID: roomAID,
                    windowID: UUID(),
                    paneID: UUID()
                )
                let bindingA = ViewerWorkspaceInputBinding.pane(pairID: "host-1", hostID: UUID(), identity: paneIdentityA)
                let epochA = UUID()

                let workspaceA = IOSRoomNoteWorkspaceLifetime(isActive: true)
                let navigationEpoch = IOSRoomNavigationEpoch()
                var pastedToRoomA: [String] = []
                var pastedToRoomB: [String] = []

                // Room A stays connected and online throughout the notification jump to Room B.
                let sender = IOSRoomNoteTerminalGuard.makeSender(
                    roomID: roomAID,
                    workspace: workspaceA,
                    navigationEpoch: { navigationEpoch.value },
                    canSendImages: { true },
                    currentSnapshot: {
                        IOSRoomNoteTerminalGuard.Snapshot(
                            roomID: roomAID,
                            paneID: "%1",
                            binding: bindingA,
                            epoch: epochA,
                            canSendImages: true
                        )
                    },
                    paste: { content, locked, validateTarget in
                        guard validateTarget() else {
                            throw RoomNotesWire.Failure("The target terminal changed, disconnected, or closed. Try sending again.")
                        }
                        if locked.roomID == roomAID {
                            pastedToRoomA.append(content.plainText)
                        } else {
                            pastedToRoomB.append(content.plainText)
                        }
                    }
                )

                var savedNotes: [RoomNote] = []
                var saveStarted = false
                var releaseSave: CheckedContinuation<Void, Never>?
                let revision = UUID()
                let access = RoomNotesAccess(
                    revision: { revision },
                    perform: { operation in
                        if case let .save(id, text, _) = operation {
                            saveStarted = true
                            await withCheckedContinuation { continuation in
                                releaseSave = continuation
                            }
                            let now = Date(timeIntervalSince1970: 1_700_000_000)
                            savedNotes = [RoomNote(id: id, text: text, createdAt: now, updatedAt: now)]
                        }
                        return savedNotes
                    }
                )

                let window = NSWindow(
                    contentRect: .init(x: -10_000, y: -10_000, width: 620, height: 480),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: RoomNotesView(
                    access: access,
                    title: "Room A",
                    newNote: true,
                    terminalSender: sender,
                    close: { }
                ).transaction { $0.disablesAnimations = true })
                window.orderBack(nil)
                defer {
                    window.contentView = nil
                    window.close()
                }

                let content = try #require(window.contentView)
                let editor = try await Self.waitForEditor(in: content)
                editor.insertText("Do not leak to Room A", replacementRange: .init(location: NSNotFound, length: 0))

                // 1. User taps Send to Terminal in Room A's Notes sheet; saveDraft() suspends.
                let initialSendButton = try await Self.waitFor("agent-note-editor-send", in: window)
                try await Self.wait { Self.enabled(initialSendButton) }
                try await Self.press("agent-note-editor-send", in: window)
                try await Self.wait { saveStarted }

                // 2. Notification jumps root navigation from Room A to Room B while Room A stays online.
                switch invalidationMode {
                case "navigation-and-disappear":
                    navigationEpoch.advance()
                    workspaceA.deactivate()
                case "navigation-epoch-only":
                    navigationEpoch.advance()
                case "disappear-only":
                    workspaceA.deactivate()
                default:
                    Issue.record("Unexpected invalidation mode: \(invalidationMode)")
                }

                // 3. Release Room A's save -> paste must be rejected for both Room A and Room B.
                releaseSave?.resume()
                releaseSave = nil

                try await Self.wait {
                    Self.values(in: window).contains { $0.contains("target terminal changed") }
                }
                #expect(pastedToRoomA.isEmpty)
                #expect(pastedToRoomB.isEmpty)
                #expect(Self.editor(in: content)?.string == "Do not leak to Room A")
                #expect(!sender.isAvailable)
                let sendButton = try await Self.waitFor("agent-note-editor-send", in: window)
                #expect(!Self.enabled(sendButton))
            }
        }

        @Test("Normal in-room Send to Terminal succeeds while source workspace stays active behind the root sheet")
        func normalInRoomSendToTerminalSucceeds() async throws {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.continuousClock = ImmediateClock()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

                let roomAID = UUID()
                let paneIdentityA = WorkspacePaneIdentity(
                    serverID: "srv-1",
                    sessionID: roomAID,
                    windowID: UUID(),
                    paneID: UUID()
                )
                let bindingA = ViewerWorkspaceInputBinding.pane(pairID: "host-1", hostID: UUID(), identity: paneIdentityA)
                let epochA = UUID()

                let workspaceA = IOSRoomNoteWorkspaceLifetime(isActive: true)
                let navigationEpoch = IOSRoomNavigationEpoch()
                var pastedToRoomA: [String] = []
                let sender = IOSRoomNoteTerminalGuard.makeSender(
                    roomID: roomAID,
                    workspace: workspaceA,
                    navigationEpoch: { navigationEpoch.value },
                    canSendImages: { true },
                    currentSnapshot: {
                        IOSRoomNoteTerminalGuard.Snapshot(
                            roomID: roomAID,
                            paneID: "%1",
                            binding: bindingA,
                            epoch: epochA,
                            canSendImages: true
                        )
                    },
                    paste: { content, _, validateTarget in
                        guard validateTarget() else {
                            throw RoomNotesWire.Failure("The target terminal changed, disconnected, or closed. Try sending again.")
                        }
                        pastedToRoomA.append(content.plainText)
                    }
                )

                var savedNotes: [RoomNote] = []
                let revision = UUID()
                let access = RoomNotesAccess(
                    revision: { revision },
                    perform: { operation in
                        if case let .save(id, text, _) = operation {
                            let now = Date(timeIntervalSince1970: 1_700_000_000)
                            savedNotes = [RoomNote(id: id, text: text, createdAt: now, updatedAt: now)]
                        }
                        return savedNotes
                    }
                )

                var closed = false
                let window = NSWindow(
                    contentRect: .init(x: -10_000, y: -10_000, width: 620, height: 480),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: RoomNotesView(
                    access: access,
                    title: "Room A",
                    newNote: true,
                    terminalSender: sender,
                    close: { closed = true }
                ).transaction { $0.disablesAnimations = true })
                window.orderBack(nil)
                defer {
                    window.contentView = nil
                    window.close()
                }

                let content = try #require(window.contentView)
                let editor = try await Self.waitForEditor(in: content)
                editor.insertText("Send while staying in Room A", replacementRange: .init(location: NSNotFound, length: 0))

                let sendButton = try await Self.waitFor("agent-note-editor-send", in: window)
                try await Self.wait { Self.enabled(sendButton) }
                try await Self.press("agent-note-editor-send", in: window)
                try await Self.wait { pastedToRoomA == ["Send while staying in Room A"] && closed }
            }
        }

        @Test("Card-initiated Send to Terminal rejects pasting after workspace switches mid-content-fetch")
        func cardInitiatedSendRejectsAfterWorkspaceSwitch() async throws {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0.continuousClock = ImmediateClock()
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

                let roomAID = UUID()
                let paneIdentityA = WorkspacePaneIdentity(
                    serverID: "srv-1",
                    sessionID: roomAID,
                    windowID: UUID(),
                    paneID: UUID()
                )
                let bindingA = ViewerWorkspaceInputBinding.pane(pairID: "host-1", hostID: UUID(), identity: paneIdentityA)
                let epochA = UUID()

                let workspaceA = IOSRoomNoteWorkspaceLifetime(isActive: true)
                let navigationEpoch = IOSRoomNavigationEpoch()
                var pastedToRoomA: [String] = []
                let sender = IOSRoomNoteTerminalGuard.makeSender(
                    roomID: roomAID,
                    workspace: workspaceA,
                    navigationEpoch: { navigationEpoch.value },
                    canSendImages: { true },
                    currentSnapshot: {
                        IOSRoomNoteTerminalGuard.Snapshot(
                            roomID: roomAID,
                            paneID: "%1",
                            binding: bindingA,
                            epoch: epochA,
                            canSendImages: true
                        )
                    },
                    paste: { content, _, validateTarget in
                        guard validateTarget() else {
                            throw RoomNotesWire.Failure("The target terminal changed, disconnected, or closed. Try sending again.")
                        }
                        pastedToRoomA.append(content.plainText)
                    }
                )

                let now = Date(timeIntervalSince1970: 1_700_000_000)
                let noteID = UUID()
                let note = RoomNote(id: noteID, text: "Card note in Room A", createdAt: now, updatedAt: now)
                let summary = RoomNoteSummary(note, contentID: "cid-1", imageID: nil)
                var fetchStarted = false
                var releaseFetch: CheckedContinuation<Void, Never>?
                let revision = UUID()
                let access = RoomNotesAccess(
                    revision: { revision },
                    load: { _ in ([summary], revision) },
                    content: { _ in
                        fetchStarted = true
                        await withCheckedContinuation { continuation in
                            releaseFetch = continuation
                        }
                        return note
                    },
                    perform: { _ in [note] }
                )

                let window = NSWindow(
                    contentRect: .init(x: -10_000, y: -10_000, width: 620, height: 480),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: RoomNotesView(
                    access: access,
                    title: "Room A",
                    newNote: false,
                    terminalSender: sender,
                    close: { }
                ).transaction { $0.disablesAnimations = true })
                window.orderBack(nil)
                defer {
                    window.contentView = nil
                    window.close()
                }

                try await Self.performAccessibilityAction("Send to Terminal", on: "agent-note-open-\(noteID)", in: window)
                try await Self.wait { fetchStarted }

                // Notification switches away while note content is being fetched for card paste.
                navigationEpoch.advance()
                workspaceA.deactivate()

                releaseFetch?.resume()
                releaseFetch = nil

                try await Self.wait {
                    Self.values(in: window).contains { $0.contains("target terminal changed") }
                }
                #expect(pastedToRoomA.isEmpty)
                #expect(!sender.isAvailable)
            }
        }

        // MARK: - Helpers

        private static func editor(in view: NSView) -> NSTextView? {
            (view as? NSTextView) ?? view.subviews.lazy.compactMap { editor(in: $0) }.first
        }

        private static func waitForEditor(in view: NSView) async throws -> NSTextView {
            for _ in 0..<120 {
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
            throw RoomNotesWire.Failure("Timed out waiting for Notes guard state")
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
        }

        private static func values(in window: NSWindow) -> [String] {
            let valueSelector = NSSelectorFromString("accessibilityValue")
            let titleSelector = NSSelectorFromString("accessibilityTitle")
            let labelSelector = NSSelectorFromString("accessibilityLabel")
            return nodes(window).flatMap { item -> [String] in
                [valueSelector, titleSelector, labelSelector].compactMap { selector in
                    guard item.responds(to: selector) else { return nil }
                    return item.perform(selector)?.takeUnretainedValue() as? String
                }
            }
        }
    }
#endif
