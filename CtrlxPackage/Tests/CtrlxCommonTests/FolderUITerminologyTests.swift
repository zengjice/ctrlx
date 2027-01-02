import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
#if os(macOS)
    import AppKit
    import SwiftUI
#endif

@Suite("Folder UI abstraction, symbols, and copy consistency")
struct FolderUITerminologyTests {
    @Test("Room and Folder SF Symbols are distinct and registered on Symbols")
    func symbolsDistinguishRoomAndFolder() {
        #expect(Symbols.rectangleStack.rawValue == "rectangle.stack")
        #expect(Symbols.rectangleStackFill.rawValue == "rectangle.stack.fill")
        #expect(Symbols.rectangleStackBadgePlus.rawValue == "rectangle.stack.badge.plus")
        #expect(Symbols.folder.rawValue == "folder")
        #expect(Symbols.folderFill.rawValue == "folder.fill")
        #expect(Symbols.folderBadgePlus.rawValue == "folder.badge.plus")
        #expect(Symbols.folderBadgeMinus.rawValue == "folder.badge.minus")
    }

    @Test("Host summaries, sidebar fields, shortcuts, and physical move preserve keys while using Folder terminology")
    func sharedModelsUseFolderTerminologyAndPreserveKeys() {
        let hostKey = RoomHostKey.local
        #expect(CrossHostHostSummary(host: hostKey, totalCount: 0).summaryText(isOnline: true) == "No active folders")
        #expect(CrossHostHostSummary(host: hostKey, totalCount: 1).summaryText(isOnline: true) == "1 folder")
        #expect(CrossHostHostSummary(host: hostKey, totalCount: 3).summaryText(isOnline: true) == "3 folders")
        #expect(CrossHostHostSummary(host: hostKey, totalCount: 0).summaryText(isOnline: false) == "Offline")
        #expect(CrossHostHostSummary(host: hostKey, totalCount: 0).summaryText(isOnline: false, isConnecting: true) == "Connecting…")

        #expect(SidebarField.sessionName.rawValue == "sessionName")
        #expect(SidebarField.sessionName.displayName == "Folder Label")
        #expect(SidebarSortMode.claudeFirst.rawValue == "claudeFirst")
        #expect(SidebarSortMode.claudeFirst.displayName == "Agent folders first")
        #expect(SidebarSortMode.sessionName.rawValue == "sessionName")
        #expect(SidebarSortMode.sessionName.displayName == "Folder label")

        #expect(MacShortcutAction.newRoom.rawValue == "newSession")
        #expect(MacShortcutAction.newRoom.title == "Start in Folder")
        #expect(MacShortcutAction.newAgentNote.rawValue == "newAgentNote")
        #expect(MacShortcutAction.newAgentNote.title == "New Note")
        #expect(MacShortcutAction.showAgentNotes.rawValue == "showAgentNotes")
        #expect(MacShortcutAction.showAgentNotes.title == "Show / Hide Notes")
        #expect(MacShortcutAction.switchRoom.rawValue == "switchSession")
        #expect(MacShortcutAction.switchRoom.title == "Switch Room or Folder")
        #expect(MacShortcutAction.previousRoom.rawValue == "previousSession")
        #expect(MacShortcutAction.previousRoom.title == "Previous Room or Folder")
        #expect(MacShortcutAction.nextRoom.rawValue == "nextSession")
        #expect(MacShortcutAction.nextRoom.title == "Next Room or Folder")
    }

    @Test("Physical Agent move explanation, Workflow destinations, badges, and shared rejection errors use Folder wording")
    func workflowAndMoveModelsUseFolderTerminology() {
        let hostID = UUID()
        let sessionID = UUID()
        let paneID = UUID()
        let identity = WorkspacePaneIdentity(serverID: "srv", sessionID: sessionID, windowID: UUID(), paneID: paneID)
        let pane = PaneState(
            paneId: "%1",
            sessionName: "repo",
            currentPath: "/tmp/repo",
            windowName: "codex",
            agentSession: .init(paneId: "%1", pluginID: "codex", detectedProjectPath: "/tmp/repo", state: .idle),
            workspaceIdentity: identity
        )
        let room = ResourceRoom(id: sessionID, name: "repo", directory: "/tmp/repo")
        let keepSource = AgentTabMoveOptions(
            pane: pane,
            hostID: hostID,
            rooms: [room],
            moves: .init(paneIDs: [paneID], roomIDs: [sessionID], disappearingRoomIDs: [])
        )
        let dropSource = AgentTabMoveOptions(
            pane: pane,
            hostID: hostID,
            rooms: [room],
            moves: .init(paneIDs: [paneID], roomIDs: [sessionID], disappearingRoomIDs: [sessionID])
        )
        #expect(keepSource?.explanation == "The working folder stays the same.")
        #expect(dropSource?.explanation == "The working folder stays the same. The empty source folder will disappear.")

        #expect(AgentWorkflowAgentLaunchSpec.Destination.followBoundRole.title == "Same folder as bound role")
        #expect(AgentWorkflowAgentLaunchSpec.Destination.existingRoom.title == "Specific existing folder")
        #expect(AgentWorkflowAgentLaunchSpec.Destination.newRoom.title == "New folder session")

        #expect(AgentWorkflowAgentPickerModel.RecommendationReason.sameSessionSameEngine.badgeTitle == "Same folder session · Same engine")
        #expect(AgentWorkflowAgentPickerModel.RecommendationReason.sameSession.badgeTitle == "Same folder session")
        #expect(AgentWorkflowAgentPickerModel.RecommendationReason.sameDirectory.badgeTitle == "Same working folder")
        #expect(AgentWorkflowAgentPickerModel.RecommendationReason.sameSession.badgeTitle != AgentWorkflowAgentPickerModel.RecommendationReason.sameDirectory.badgeTitle)

        let roleA = UUID()
        let roleB = UUID()
        let check = AgentWorkflowDirectoryCheck(
            targetDirectory: "/tmp/target",
            normalizedTargetDirectory: "/tmp/target",
            roles: [
                .init(roleID: roleA, roleName: "Dev", source: .boundAgent, rawDirectory: "/tmp/a", normalizedDirectory: "/tmp/a", differsFromTarget: true, differsFromPeers: true),
                .init(roleID: roleB, roleName: "Rev", source: .boundAgent, rawDirectory: "/tmp/b", normalizedDirectory: "/tmp/b", differsFromTarget: true, differsFromPeers: true),
            ],
            distinctDirectories: ["/tmp/a", "/tmp/b"],
            isStrictScenario: true,
            deviatesFromTargetDirectory: true,
            hasCrossRoleMismatch: true,
            hasUnresolvedRoles: false,
            fingerprint: "fp"
        )
        let message = check.rejectionMessage()
        #expect(message.contains("workflow target folder"))
        #expect(message.contains("same folder"))
        #expect(!message.localizedCaseInsensitiveContains("directory"))
        #expect(!message.localizedCaseInsensitiveContains("directories"))

        let peerMismatch = AgentWorkflowDirectoryCheck(
            targetDirectory: nil,
            normalizedTargetDirectory: nil,
            roles: [
                .init(roleID: roleA, roleName: "Dev", source: .boundAgent, rawDirectory: "/tmp/a", normalizedDirectory: "/tmp/a", differsFromTarget: false, differsFromPeers: true),
                .init(roleID: roleB, roleName: "Rev", source: .boundAgent, rawDirectory: "/tmp/b", normalizedDirectory: "/tmp/b", differsFromTarget: false, differsFromPeers: true),
            ],
            distinctDirectories: ["/tmp/a", "/tmp/b"],
            isStrictScenario: true,
            deviatesFromTargetDirectory: false,
            hasCrossRoleMismatch: true,
            hasUnresolvedRoles: false,
            fingerprint: "fp2"
        )
        let peerMessage = peerMismatch.rejectionMessage()
        #expect(peerMessage.contains("different working folders"))
        #expect(peerMessage.contains("same folder"))
        #expect(!peerMessage.localizedCaseInsensitiveContains("directory"))
        #expect(!peerMessage.localizedCaseInsensitiveContains("directories"))
    }

    @MainActor
    @Test("Disconnect, close guard, and Fork validation errors use Folder wording while preserving Room membership semantics")
    func failurePathsUseFolderWording() throws {
        let offlineSource = RoomDirectorySource.remote(
            hostID: "host-1",
            connection: nil,
            supportsBrowsing: true,
            supportsCreation: true,
            supportsWorktrees: false
        )
        #expect(offlineSource.unavailableReason == "Host is offline. Reconnect to browse its folders.")

        let hostUUID = UUID()
        let paneUUID = UUID()
        let identity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: paneUUID)
        let pane = PaneState(
            paneId: "%1",
            sessionName: "repo",
            currentPath: "/tmp/repo",
            windowName: "codex",
            agentSession: .init(paneId: "%1", pluginID: "codex", detectedProjectPath: "/tmp/repo", state: .idle),
            claudeSessionID: "01955555-5555-7555-8555-555555555555",
            workspaceIdentity: identity
        )
        let claimedID = AgentID(hostID: hostUUID, paneID: paneUUID)
        let unclaimedError = WorkspaceRoomCloseGuard.validateWindowCloseOwnership(
            windowPanes: [pane],
            hostUUID: hostUUID,
            expectedRoomID: nil,
            expectedAgentID: nil,
            rooms: [],
            claimedAgentIDs: []
        )
        #expect(unclaimedError == nil)

        let claimedError = WorkspaceRoomCloseGuard.validateWindowCloseOwnership(
            windowPanes: [pane],
            hostUUID: hostUUID,
            expectedRoomID: nil,
            expectedAgentID: nil,
            rooms: [],
            claimedAgentIDs: [claimedID]
        )
        #expect(claimedError == "This Agent now belongs to a Room and cannot be closed from this folder.")

        let forkSource = try #require(AgentForkSource(pane: pane))
        let badRequest = ForkAgentSession(
            source: forkSource,
            windowName: "fork",
            worktree: nil,
            workingDirectory: "relative/path"
        )
        do {
            try badRequest.validateName()
            Issue.record("Expected relative folder path validation error")
        } catch {
            #expect(error.localizedDescription.contains("Host folder"))
            #expect(!error.localizedDescription.localizedCaseInsensitiveContains("directory"))
        }
    }

    #if os(macOS)
        @MainActor
        private func visibleStrings(in root: NSObject) -> [String] {
            var queue: [NSObject] = [root]
            var seen: [ObjectIdentifier: Bool] = [:]
            var texts: [String] = []
            while !queue.isEmpty {
                let current = queue.removeFirst()
                let id = ObjectIdentifier(current)
                guard seen[id] == nil else { continue }
                seen[id] = true
                for name in ["accessibilityTitle", "accessibilityLabel", "accessibilityValue", "accessibilityPlaceholderValue"] {
                    let selector = NSSelectorFromString(name)
                    if
                        current.responds(to: selector),
                        let text = current.perform(selector)?.takeUnretainedValue() as? String,
                        !text.isEmpty {
                        texts.append(text)
                    }
                }
                if let view = current as? NSView {
                    queue.append(contentsOf: view.subviews)
                }
                let selector = NSSelectorFromString("accessibilityChildren")
                if
                    current.responds(to: selector),
                    let children = current.perform(selector)?.takeUnretainedValue() as? [NSObject] {
                    queue.append(contentsOf: children)
                }
            }
            return texts
        }

        @MainActor
        private func waitForVisibleStrings(
            in host: NSView,
            until predicate: ([String]) -> Bool
        ) async throws -> [String] {
            let deadline = ContinuousClock.now + .seconds(2)
            while true {
                host.layoutSubtreeIfNeeded()
                let texts = visibleStrings(in: host)
                if predicate(texts) || ContinuousClock.now >= deadline {
                    return texts
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        @MainActor
        @Test("DirectoryRoomForm distinguishes Start in Folder from New Folder and omits directory copy")
        func directoryRoomFormRendersFolderCopy() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let listing = RoomDirectoryListing(
                directory: "/tmp/projects",
                parentDirectory: "/tmp",
                isExactDirectory: true,
                entries: [.init(name: "alpha", path: "/tmp/projects/alpha")],
                isTruncated: false
            )
            let source = RoomDirectorySource(
                id: "test-host",
                create: { _ in "/tmp/projects/new" },
                list: { _ in listing }
            )
            let view = DirectoryRoomForm(
                agents: [.init(id: "codex", name: "Codex")],
                directorySource: source,
                isCreating: false,
                onStart: { _ in },
                onCancel: { }
            )
            let host = NSHostingView(rootView: view)
            let window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: 460, height: 640),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            let texts = try await waitForVisibleStrings(in: host) {
                $0.contains { $0.contains("Start in Folder") } && $0.contains { $0.contains("New Folder") }
            }
            #expect(texts.contains { $0.contains("Start in Folder") })
            #expect(texts.contains { $0.contains("Start in This Folder") })
            #expect(texts.contains { $0.contains("New Folder") })
            #expect(!texts.contains { $0.localizedCaseInsensitiveContains("directory") || $0.localizedCaseInsensitiveContains("directories") })
        }

        @MainActor
        @Test("Shared RoomNotesView uses neutral Notes copy while preserving target name")
        func sharedNotesViewUsesNeutralCopy() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let access = RoomNotesAccess(
                revision: { nil },
                isAvailable: { true },
                supportsImages: { true },
                supportsDates: { true },
                supportsPinning: { true },
                load: { _ in ([], UUID()) },
                perform: { _ in [] }
            )
            let view = RoomNotesView(
                access: access,
                title: "Target Workspace",
                newNote: false,
                autoEnterNewWhenEmpty: false,
                close: { }
            )
            let host = NSHostingView(rootView: view)
            let window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: 480, height: 520),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            let texts = try await waitForVisibleStrings(in: host) {
                $0.contains("Notes") && $0.contains("No active notes")
            }
            #expect(texts.contains("Notes"))
            #expect(texts.contains("Target Workspace"))
            #expect(texts.contains("No active notes"))
            #expect(!texts.contains { $0.contains("Room Notes") || $0.contains("for this Room") })
        }
    #endif
}
