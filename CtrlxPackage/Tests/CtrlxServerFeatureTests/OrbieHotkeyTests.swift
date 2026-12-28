import AppKit
import Carbon
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Observation
import SwiftUI
import Testing
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct OrbieHotkeyTests {
    @Test
    func notificationSelectsTheRequestedChatIncludingRepeatedTaps() {
        withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let controller = OrbiePanelController(settings: AppSettings(), enabled: { true })
            var presented = 0
            controller.start { presented += 1 }
            controller.showConversation("orbiter")
            #expect(controller.selectedChatID == "orbiter")
            let first = controller.navigationID
            #expect(controller.latestHistoryRequestID == first)
            controller.completeLatestHistoryRequest(UUID())
            #expect(controller.latestHistoryRequestID == first)
            controller.completeLatestHistoryRequest(first)
            #expect(controller.latestHistoryRequestID == nil)
            controller.showConversation(nil)
            #expect(controller.selectedChatID == nil && controller.navigationID != first)
            let second = controller.navigationID
            controller.showConversation(nil)
            #expect(controller.navigationID != second && presented == 3)
            controller.completeLatestHistoryRequest(second)
            #expect(controller.latestHistoryRequestID == controller.navigationID)
            controller.completeLatestHistoryRequest(controller.navigationID)
            controller.dismiss(restoreFocus: false)
            let navigation = controller.navigationID
            controller.show()
            #expect(controller.navigationID == navigation && controller.latestHistoryRequestID == nil)
            controller.stop()
        }
    }

    @Test
    func manualSelectionCancelsPendingNavigationButIdentityResolutionKeepsIt() {
        withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let controller = OrbiePanelController(settings: AppSettings(), enabled: { true })
            controller.requestConversation("creation/expert")
            let request = controller.navigationID
            controller.resolveSelectedChatID("expert")
            #expect(controller.selectedChatID == "expert" && controller.latestHistoryRequestID == request)
            controller.selectedChatID = nil
            controller.selectedChatID = "expert"
            controller.completeLatestHistoryRequest(request)
            #expect(controller.latestHistoryRequestID == nil)
        }
    }

    @Test
    func attachmentPreservesUserWindowSize() {
        withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            _ = NSApplication.shared
            let controller = OrbiePanelController(settings: AppSettings(), enabled: { true })
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 680), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let original = window.frame
            controller.attach(window)
            #expect(window.frame == original)
            window.setContentSize(.init(width: 900, height: 740))
            let resized = window.frame
            controller.attach(window)
            #expect(window.frame == resized)
            #expect(window.level == .normal)
            #expect(!window.collectionBehavior.contains(.canJoinAllSpaces))
            #expect(!window.collectionBehavior.contains(.fullScreenAuxiliary))
            #expect(window.collectionBehavior.contains(.moveToActiveSpace))
        }
    }

    @MainActor
    final private class TestOrbieWindow: NSWindow {
        var keyForTesting = false
        var visibleForTesting = false
        var miniaturizedForTesting = false
        var simulatedFullScreen = false
        var orderFrontCount = 0
        var orderOutCount = 0
        var deminiaturizeCount = 0
        var performDragCount = 0
        var onDeminiaturize: (() -> Void)?

        override var isKeyWindow: Bool {
            keyForTesting
        }

        override var isVisible: Bool {
            visibleForTesting
        }

        override var isMiniaturized: Bool {
            miniaturizedForTesting
        }

        override var styleMask: NSWindow.StyleMask {
            get { simulatedFullScreen ? super.styleMask.union(.fullScreen) : super.styleMask }
            set { super.styleMask = newValue }
        }

        override func makeKeyAndOrderFront(_ sender: Any?) {
            orderFrontCount += 1
            visibleForTesting = true
            keyForTesting = true
        }

        override func orderOut(_ sender: Any?) {
            orderOutCount += 1
            visibleForTesting = false
            keyForTesting = false
        }

        override func deminiaturize(_ sender: Any?) {
            deminiaturizeCount += 1
            miniaturizedForTesting = false
            onDeminiaturize?()
        }

        override func performDrag(with _: NSEvent) {
            performDragCount += 1
        }
    }

    @Test
    func dismissAfterSwitchingToCtrlXMainWindowDoesNotReactivatePreviousExternalApp() {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let externalPID: pid_t = currentPID == 42_424 ? 42_425 : 42_424
        var appAActivations = 0
        let appA = OrbiePanelController.FrontmostApp(
            processIdentifier: externalPID,
            isTerminated: { false },
            activate: { appAActivations += 1 }
        )
        let ctrlxApp = OrbiePanelController.FrontmostApp(
            processIdentifier: currentPID,
            isTerminated: { false },
            activate: { }
        )
        var currentFrontmost: OrbiePanelController.FrontmostApp? = appA
        var appActive = false

        withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[DockIconService.self].refreshActivationPolicy = { }
        } operation: {
            _ = NSApplication.shared
            let controller = OrbiePanelController(
                settings: AppSettings(),
                enabled: { true },
                isApplicationActive: { appActive },
                isWindowOnActiveSpace: { _ in true },
                frontmostApp: { currentFrontmost }
            )
            let window = TestOrbieWindow(
                contentRect: .init(x: 100, y: 100, width: 640, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.onDeminiaturize = { controller.didDeminiaturize() }
            defer { window.close() }
            controller.attach(window)

            // Regression (#1): App A -> hotkey opens Orbie -> click CtrlX Main Window ->
            // hotkey brings Orbie back -> hotkey hides Orbie -> must NOT reactivate App A.
            controller.toggle()
            #expect(controller.isVisible)
            appActive = true
            currentFrontmost = ctrlxApp
            window.keyForTesting = false // User clicked CtrlX Main Window while Orbie stayed open.
            controller.resignedKey()

            controller.toggle() // Re-focuses Orbie from inside CtrlX; clears stale previousApp (App A).
            #expect(controller.isVisible && window.keyForTesting)
            controller.toggle() // Hides Orbie -> focus stays in CtrlX, NOT App A.
            #expect(!controller.isVisible)
            #expect(appAActivations == 0)

            // Regression (#1 round 2): App A -> hotkey opens Orbie -> click CtrlX Main Window ->
            // click Orbie with mouse (becameKey without show()) -> hotkey hides Orbie -> must NOT reactivate App A.
            currentFrontmost = appA
            appActive = false
            controller.toggle()
            #expect(controller.isVisible)
            appActive = true
            currentFrontmost = ctrlxApp
            window.keyForTesting = false
            controller.resignedKey()
            // Mouse click directly refocuses Orbie via becameKey().
            window.keyForTesting = true
            controller.becameKey()
            controller.toggle()
            #expect(!controller.isVisible)
            #expect(appAActivations == 0)

            // Regression (#1 round 2): App A -> hotkey opens Orbie -> minimize ->
            // manually restore from Dock (didDeminiaturize without show()) -> hotkey hides Orbie -> must NOT reactivate App A.
            currentFrontmost = appA
            appActive = false
            controller.toggle()
            #expect(controller.isVisible)
            appActive = true
            currentFrontmost = ctrlxApp
            window.miniaturizedForTesting = true
            window.keyForTesting = false
            controller.didMiniaturize()
            window.miniaturizedForTesting = false
            window.keyForTesting = true
            controller.didDeminiaturize()
            controller.toggle()
            #expect(!controller.isVisible)
            #expect(appAActivations == 0)

            // Regression (#1 round 3): Orbie is minimized -> user works in external App A ->
            // hotkey restores minimized Orbie (triggering didDeminiaturize notification) ->
            // hotkey hides Orbie -> MUST restore focus to App A.
            currentFrontmost = ctrlxApp
            appActive = true
            controller.toggle()
            #expect(controller.isVisible)
            window.miniaturizedForTesting = true
            window.keyForTesting = false
            controller.didMiniaturize()
            currentFrontmost = appA
            appActive = false
            controller.toggle()
            #expect(controller.isVisible && !window.isMiniaturized && window.deminiaturizeCount == 1)
            currentFrontmost = ctrlxApp
            appActive = true
            controller.toggle()
            #expect(!controller.isVisible)
            #expect(appAActivations == 1)

            // Sibling path: App A -> Orbie -> click CtrlX Main Window -> showHost("local") -> dismiss.
            currentFrontmost = appA
            appActive = false
            controller.toggle()
            currentFrontmost = ctrlxApp
            appActive = true
            window.keyForTesting = false
            controller.resignedKey()
            controller.showHost(OrbiePanelController.localHostID)
            controller.dismiss(restoreFocus: true)
            #expect(appAActivations == 1)

            // Preserved path: App A -> hotkey opens Orbie -> hotkey immediately hides Orbie -> reactivates App A.
            currentFrontmost = appA
            appActive = false
            controller.toggle()
            currentFrontmost = ctrlxApp
            appActive = true
            controller.toggle()
            #expect(!controller.isVisible)
            #expect(appAActivations == 2)
            controller.stop()
        }
    }

    @Test
    func crossHostSwitchInMacOrbiePanelSurfacesInterruptedAttachmentNoticeAndIdleSwitchClearsIt() async throws {
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
        let clipboardImage = ClipboardImage(data: png, format: .png)
        let heldStage = LockIsolated<CheckedContinuation<[String], Error>?>(nil)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ClipboardClient.self].hasImage = { true }
            $0[ClipboardClient.self].getImage = { clipboardImage }
            $0[AgentChatAttachmentStore.self].stage = { _ in
                try await withCheckedThrowingContinuation { continuation in
                    heldStage.setValue(continuation)
                }
            }
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let f = try await AgentInteractionTestSupport(nativeChat: true)
            let orbie = await f.orbie()
            try await orbie.create(pluginID: "codex", providerID: nil)

            let remoteHost = PairedHost(
                id: "remote-target",
                hostName: "Remote Mac",
                username: "dev",
                partnerPublicKey: "",
                partnerPublicKeyId: "k1"
            )
            let coordinator = AppCoordinator()
            coordinator.orbie = orbie
            coordinator.settings.addHostPairing(remoteHost)
            coordinator.viewerConnectionManager = try await ViewerConnectionManager()
            coordinator.orbiePanel.markVisibleForTesting()

            let window = NSWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 920, height: 700),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator).environment(\.scenePhase, .active))
            hosting.frame = NSRect(x: 0, y: 0, width: 920, height: 700)
            window.contentView = hosting
            window.orderBack(nil)
            defer {
                heldStage.withValue { continuation in
                    continuation?.resume(throwing: CancellationError())
                    continuation = nil
                }
                window.contentView = nil
                window.close()
            }

            // Wait for local Orbie composer to become ready.
            var textView: ChatTextComposer.TextView?
            for _ in 0..<80 {
                hosting.layoutSubtreeIfNeeded()
                if let candidate = findEditor(in: hosting),
                   (findAccessible("agent-chat-attachments", in: hosting)?.value(forKey: "accessibilityEnabled") as? Bool) == true {
                    textView = candidate
                    break
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            let editor = try #require(textView)

            // Paste image to begin an in-flight local stageAttachments upload, then switch to Remote Host.
            editor.paste(nil)
            for _ in 0..<80 where heldStage.value == nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(heldStage.value != nil)

            let remoteHostButton = try #require(findAccessible("orbie-host-remote-target", in: hosting))
            try pressAccessible(remoteHostButton)

            // #4a: Switching Local -> Remote during active attachment work must surface the banner
            // in the surviving MacOrbiePanelView container while displaying Remote Host.
            for _ in 0..<80 where self.findAccessible("orbie-panel-attachment-interrupted", in: hosting) == nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(coordinator.orbiePanel.selectedHostID == "remote-target")
            #expect(findAccessible("orbie-panel-attachment-interrupted", in: hosting) != nil)

            // Idle switch back to This Mac clears the prior notice and must NOT re-report.
            let localHostButton = try #require(findAccessible("orbie-host-local", in: hosting))
            try pressAccessible(localHostButton)
            for _ in 0..<80 where self.findAccessible("orbie-panel-attachment-interrupted", in: hosting) != nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(coordinator.orbiePanel.selectedHostID == OrbiePanelController.localHostID)
            #expect(findAccessible("orbie-panel-attachment-interrupted", in: hosting) == nil)

            // #4a reverse/remote-to-remote path: RemoteOrbieConversation forwards interruption upward
            // when torn down during an active remote stageAttachments upload.
            let remoteHostID = UUID()
            let remoteInstance = AgentWorkflowInstance(
                hostID: remoteHostID,
                pluginID: "codex",
                processID: 77,
                processRuntimeID: "77:remote-cross",
                workspacePane: .init(serverID: "remote", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%7",
                conversationID: "native-remote",
                displayName: "Remote Orbie",
                workingDirectory: "/remote/repo",
                capabilities: nil,
                readiness: .ready
            )
            let remoteHeldStage = LockIsolated<CheckedContinuation<OrbieChatResponse, Error>?>(nil)
            let remoteEndpoint = OrbieChatEndpoint(id: remoteHost.id, name: remoteHost.displayName, connected: { true }, supported: { true }) { request in
                if case let .chat(_, operation) = request.operation, case .stageAttachments = operation {
                    return try await withCheckedThrowingContinuation { continuation in
                        remoteHeldStage.setValue(continuation)
                    }
                }
                var response = OrbieChatResponse(hostID: remoteHostID)
                var snap = OrbieChatSnapshot(hostID: remoteHostID)
                let requestedConversation: String = if case let .snapshot(conversationID, _) = request.operation {
                    conversationID
                } else {
                    OrbieChatWire.mainConversation
                }
                snap.conversationID = requestedConversation
                snap.title = requestedConversation == OrbieChatWire.mainConversation ? "Orbie" : "Second Orbiter"
                snap.enabled = true
                snap.hasCreation = true
                snap.creationID = UUID()
                snap.instance = remoteInstance
                snap.sharedChatVersion = AgentChatWire.version
                snap.capabilities = [.readOnlyHistory, .writeControls]
                snap.conversations = [
                    .init(id: OrbieChatWire.mainConversation, title: "Orbie"),
                    .init(id: "orbiter-2", title: "Second Orbiter"),
                ]
                response.snapshot = snap
                return response
            }
            var topLevelNotice: String? = "Prior cross-Host interruption"
            var switchClears = 0
            var forwardedNotices: [String] = []
            let remoteWindow = NSWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 920, height: 700),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            remoteWindow.isReleasedWhenClosed = false
            let remoteHosting = NSHostingView(rootView: RemoteOrbieConversation(
                host: remoteHost,
                target: .init(pairID: remoteHost.id, conversationID: OrbieChatWire.mainConversation, hostID: remoteHostID),
                manager: try #require(coordinator.viewerConnectionManager),
                endpoint: remoteEndpoint,
                externalIsVisible: true,
                usesHiddenTitleBar: true,
                onAttachmentInterrupted: {
                    topLevelNotice = $0
                    forwardedNotices.append($0)
                },
                onConversationSwitch: {
                    switchClears += 1
                    topLevelNotice = nil
                }
            ).environment(coordinator).environment(\.scenePhase, .active))
            remoteHosting.frame = NSRect(x: 0, y: 0, width: 920, height: 700)
            remoteWindow.contentView = remoteHosting
            remoteWindow.orderBack(nil)
            defer {
                remoteHeldStage.withValue { continuation in
                    continuation?.resume(throwing: CancellationError())
                    continuation = nil
                }
                remoteWindow.contentView = nil
                remoteWindow.close()
            }
            var remoteTextView: ChatTextComposer.TextView?
            for _ in 0..<80 {
                remoteHosting.layoutSubtreeIfNeeded()
                if let candidate = findEditor(in: remoteHosting),
                   findAccessible("orbie-sidebar-orbiter-2", in: remoteHosting) != nil,
                   (findAccessible("agent-chat-attachments", in: remoteHosting)?.value(forKey: "accessibilityEnabled") as? Bool) == true {
                    remoteTextView = candidate
                    break
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            #expect(remoteTextView != nil)

            // #4a round 3: Idle conversation switch within the same remote Host clears a prior
            // top-level cross-Host banner without emitting a false interruption notice.
            let secondConversationButton = try #require(findAccessible("orbie-sidebar-orbiter-2", in: remoteHosting))
            try pressAccessible(secondConversationButton)
            for _ in 0..<40 where switchClears == 0 {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(switchClears == 1)
            #expect(topLevelNotice == nil && forwardedNotices.isEmpty)

            // Wait for orbiter-2's composer to become ready, start an upload, then switch back to Orbie ->
            // clears old state and surfaces the new interruption notice upward.
            var orbiterTwoEditor: ChatTextComposer.TextView?
            for _ in 0..<80 {
                remoteHosting.layoutSubtreeIfNeeded()
                if let candidate = findEditor(in: remoteHosting),
                   (findAccessible("agent-chat-attachments", in: remoteHosting)?.value(forKey: "accessibilityEnabled") as? Bool) == true {
                    orbiterTwoEditor = candidate
                    break
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            let activeRemoteEditor = try #require(orbiterTwoEditor)
            activeRemoteEditor.paste(nil)
            for _ in 0..<80 where remoteHeldStage.value == nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(remoteHeldStage.value != nil)
            let mainConversationButton = try #require(findAccessible("orbie-sidebar-\(OrbieChatWire.mainConversation)", in: remoteHosting))
            try pressAccessible(mainConversationButton)
            for _ in 0..<40 where forwardedNotices.isEmpty {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(switchClears == 2)
            #expect(forwardedNotices.count == 1 && topLevelNotice == forwardedNotices.last)
        }
    }

    private func findEditor(in view: NSView) -> ChatTextComposer.TextView? {
        if let editor = view as? ChatTextComposer.TextView {
            return editor
        }
        return view.subviews.compactMap { findEditor(in: $0) }.first
    }

    @Test
    func normalWindowToggleBringsBackgroundMiniaturizedOrCrossSpaceOrbieForwardHandlesRapidTogglesAndRefreshesDock() async throws {
        var appActive = true
        var onActiveSpace = true
        let dockRefreshes = LockIsolated(0)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[DockIconService.self].refreshActivationPolicy = {
                dockRefreshes.withValue { $0 += 1 }
            }
        } operation: {
            _ = NSApplication.shared
            let controller = OrbiePanelController(
                settings: AppSettings(),
                enabled: { true },
                isApplicationActive: { appActive },
                isWindowOnActiveSpace: { _ in onActiveSpace }
            )
            let window = TestOrbieWindow(
                contentRect: .init(x: 100, y: 100, width: 640, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }

            controller.attach(window)
            #expect(window.level == .normal)
            #expect(!window.collectionBehavior.contains(.canJoinAllSpaces))
            #expect(!window.collectionBehavior.contains(.fullScreenAuxiliary))
            #expect(window.collectionBehavior.contains(.moveToActiveSpace))
            #expect(!window.collectionBehavior.contains(.fullScreenNone))
            #expect(!controller.isVisible)

            // First toggle brings Orbie into the foreground.
            controller.toggle()
            #expect(controller.isVisible)
            #expect(window.orderFrontCount == 1)

            // Buried behind another app -> toggle brings Orbie forward rather than dismissing.
            appActive = false
            controller.toggle()
            #expect(controller.isVisible)
            #expect(window.orderFrontCount == 2)
            #expect(dockRefreshes.value == 0)

            // App active, but another CtrlX window is key -> toggle focuses Orbie instead of dismissing.
            appActive = true
            window.keyForTesting = false
            controller.toggle()
            #expect(controller.isVisible)
            #expect(window.orderFrontCount == 3)

            // Window is open on another Space -> toggle moves it to the active Space instead of hiding it.
            onActiveSpace = false
            controller.toggle()
            #expect(controller.isVisible)
            #expect(window.orderFrontCount == 4)

            // Miniaturized -> didMiniaturize marks invisible; toggle deminiaturizes and brings forward.
            onActiveSpace = true
            window.miniaturizedForTesting = true
            controller.didMiniaturize()
            #expect(!controller.isVisible)
            controller.toggle()
            #expect(controller.isVisible)
            #expect(window.deminiaturizeCount == 1)
            #expect(!window.isMiniaturized)
            #expect(window.orderFrontCount == 5)

            // Rapid consecutive toggle: dismiss -> immediate re-show must NOT be hidden by stale fade completion.
            let orderOutsBeforeRapid = window.orderOutCount
            let dockBeforeRapid = dockRefreshes.value
            controller.toggle()
            #expect(!controller.isVisible)
            controller.toggle()
            #expect(controller.isVisible)
            try await Task.sleep(for: .milliseconds(250))
            #expect(controller.isVisible)
            #expect(window.alphaValue == 1)
            #expect(window.orderOutCount == orderOutsBeforeRapid)
            #expect(dockRefreshes.value == dockBeforeRapid)

            // Foreground + focused on active Space -> toggle dismisses and refreshes Dock activation policy.
            controller.toggle()
            #expect(!controller.isVisible)
            for _ in 0..<40 where dockRefreshes.value == dockBeforeRapid {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(window.orderOutCount == orderOutsBeforeRapid + 1)
            #expect(dockRefreshes.value == dockBeforeRapid + 1)
            controller.stop()
        }
    }

    @Test
    func doubleClickTitlebarMaximizesToVisibleFrameRestoresPreviousFrameAndKeepsHeaderButtonsIsolated() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            // 1. FloatingPanelDragArea.toggleMaximize: maximize, restore, fullscreen guard, non-resizable guard.
            let targetVisible = NSRect(x: 40, y: 60, width: 1_280, height: 820)
            let initialFrame = NSRect(x: 180, y: 140, width: 640, height: 600)
            let zoomWindow = TestOrbieWindow(
                contentRect: initialFrame,
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            zoomWindow.isReleasedWhenClosed = false
            defer { zoomWindow.close() }
            let exactInitial = zoomWindow.frame

            FloatingPanelDragArea.toggleMaximize(for: zoomWindow, targetVisibleFrame: targetVisible, animate: false)
            #expect(zoomWindow.frame == targetVisible)
            FloatingPanelDragArea.toggleMaximize(for: zoomWindow, targetVisibleFrame: targetVisible, animate: false)
            #expect(zoomWindow.frame == exactInitial)

            // Native full-screen windows must not be modified by double-click maximize.
            zoomWindow.simulatedFullScreen = true
            FloatingPanelDragArea.toggleMaximize(for: zoomWindow, targetVisibleFrame: targetVisible, animate: false)
            #expect(zoomWindow.frame == exactInitial)
            zoomWindow.simulatedFullScreen = false

            // Non-resizable windows must not be modified.
            let fixedWindow = NSWindow(
                contentRect: initialFrame,
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            fixedWindow.isReleasedWhenClosed = false
            defer { fixedWindow.close() }
            let fixedOriginal = fixedWindow.frame
            FloatingPanelDragArea.toggleMaximize(for: fixedWindow, targetVisibleFrame: targetVisible, animate: false)
            #expect(fixedWindow.frame == fixedOriginal)

            // Default FloatingPanelDragArea() (used by Room Notes / Archived Agents) must NOT opt into maximize.
            let optOutHost = NSHostingView(rootView: FloatingPanelDragArea())
            optOutHost.frame = NSRect(x: 0, y: 0, width: 300, height: 40)
            optOutHost.layoutSubtreeIfNeeded()
            let optOutDragViews = dragViews(in: optOutHost)
            #expect(optOutDragViews.count == 1)
            #expect(optOutDragViews.first?.allowsDoubleClickMaximize == false)

            // 2. Mounted MacOrbiePanelView: real window hitTest, single-click drag, double-click
            // maximize/restore, header button isolation, and collapsed-sidebar narrow layout.
            let coordinator = AppCoordinator()
            coordinator.orbiePanel.markVisibleForTesting()
            let panelWindow = TestOrbieWindow(
                contentRect: .init(x: 80, y: 80, width: 920, height: 700),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            panelWindow.isReleasedWhenClosed = false
            let panelHost = NSHostingView(rootView: MacOrbiePanelView().environment(coordinator).environment(\.scenePhase, .active))
            panelHost.frame = NSRect(x: 0, y: 0, width: 920, height: 700)
            panelWindow.contentView = panelHost
            panelWindow.orderBack(nil)
            defer {
                panelWindow.contentView = nil
                panelWindow.close()
            }
            panelHost.layoutSubtreeIfNeeded()
            for _ in 0..<20 where self.dragViews(in: panelHost).count < 2 {
                try await Task.sleep(for: .milliseconds(25))
                panelHost.layoutSubtreeIfNeeded()
            }
            let localDragViews = dragViews(in: panelHost)
            #expect(localDragViews.count >= 2)
            #expect(localDragViews.allSatisfy { $0.allowsDoubleClickMaximize })

            let headerDragView = try #require(localDragViews.max(by: { $0.frame.width < $1.frame.width }))
            let headerRectInWindow = headerDragView.convert(headerDragView.bounds, to: nil)
            // Real hitTest on empty center of the header resolves to DragNSView.
            let emptyHeaderPoint = NSPoint(x: headerRectInWindow.midX, y: headerRectInWindow.midY)
            let hitEmpty = panelWindow.contentView?.hitTest(emptyHeaderPoint)
            let hitDragView = try #require(hitEmpty as? FloatingPanelDragArea.DragNSView)
            #expect(hitDragView.allowsDoubleClickMaximize)

            // Real hitTest on header switcher button must NOT land on DragNSView, and pressing it keeps frame unchanged.
            let switcherButton = try #require(findAccessible("orbie-panel-switcher", in: panelHost))
            if let switcherScreenFrame = accessibilityFrame(of: switcherButton) {
                let buttonWindowRect = panelWindow.convertFromScreen(switcherScreenFrame)
                let buttonCenter = NSPoint(x: buttonWindowRect.midX, y: buttonWindowRect.midY)
                let hitButton = panelWindow.contentView?.hitTest(buttonCenter)
                #expect(!(hitButton is FloatingPanelDragArea.DragNSView))
            }
            let frameBeforeButton = panelWindow.frame
            try pressAccessible(switcherButton)
            #expect(panelWindow.frame == frameBeforeButton)

            // Single-click + drag dispatches performDrag(with:) and does NOT maximize.
            let beforeDoubleClick = panelWindow.frame
            let click1 = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: emptyHeaderPoint,
                modifierFlags: [],
                timestamp: 1,
                windowNumber: panelWindow.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ))
            let dragEvent = try #require(NSEvent.mouseEvent(
                with: .leftMouseDragged,
                location: .init(x: emptyHeaderPoint.x + 12, y: emptyHeaderPoint.y),
                modifierFlags: [],
                timestamp: 1.05,
                windowNumber: panelWindow.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 1
            ))
            let mouseUpEvent = try #require(NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: .init(x: emptyHeaderPoint.x + 12, y: emptyHeaderPoint.y),
                modifierFlags: [],
                timestamp: 1.08,
                windowNumber: panelWindow.windowNumber,
                context: nil,
                eventNumber: 3,
                clickCount: 1,
                pressure: 0
            ))
            hitDragView.mouseDown(with: click1)
            hitDragView.mouseDragged(with: dragEvent)
            hitDragView.mouseUp(with: mouseUpEvent)
            #expect(panelWindow.performDragCount == 1)
            #expect(panelWindow.frame == beforeDoubleClick)

            // Double-click on hit-tested DragNSView maximizes to visibleFrame without triggering drag,
            // and a second double-click restores the saved frame.
            let click2 = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: emptyHeaderPoint,
                modifierFlags: [],
                timestamp: 2.1,
                windowNumber: panelWindow.windowNumber,
                context: nil,
                eventNumber: 4,
                clickCount: 2,
                pressure: 1
            ))
            hitDragView.mouseDown(with: click1)
            hitDragView.mouseUp(with: mouseUpEvent)
            #expect(panelWindow.frame == beforeDoubleClick)
            #expect(panelWindow.performDragCount == 1)
            hitDragView.mouseDown(with: click2)
            let expectedMax = try #require((panelWindow.screen ?? NSScreen.main)?.visibleFrame)
            #expect(abs(panelWindow.frame.width - expectedMax.width) <= 2 && abs(panelWindow.frame.height - expectedMax.height) <= 2)
            #expect(panelWindow.performDragCount == 1)
            hitDragView.mouseDown(with: click2)
            #expect(abs(panelWindow.frame.width - beforeDoubleClick.width) <= 2 && abs(panelWindow.frame.height - beforeDoubleClick.height) <= 2)

            // Collapsed-sidebar narrow width (< 840pt) still hit-tests header DragNSView and double-clicks cleanly.
            panelWindow.setFrame(NSRect(x: 120, y: 120, width: 620, height: 640), display: true)
            panelHost.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            panelHost.layoutSubtreeIfNeeded()
            let narrowDragViews = dragViews(in: panelHost)
            let narrowHeaderDrag = try #require(narrowDragViews.max(by: { $0.frame.width < $1.frame.width }))
            let narrowRect = narrowHeaderDrag.convert(narrowHeaderDrag.bounds, to: nil)
            let narrowEmptyPoint = NSPoint(x: narrowRect.midX, y: narrowRect.midY)
            let hitNarrow = try #require(panelWindow.contentView?.hitTest(narrowEmptyPoint) as? FloatingPanelDragArea.DragNSView)
            let narrowBefore = panelWindow.frame
            hitNarrow.mouseDown(with: click2)
            #expect(abs(panelWindow.frame.width - expectedMax.width) <= 2 && abs(panelWindow.frame.height - expectedMax.height) <= 2)
            hitNarrow.mouseDown(with: click2)
            #expect(abs(panelWindow.frame.width - narrowBefore.width) <= 2 && abs(panelWindow.frame.height - narrowBefore.height) <= 2)

            // 3. RemoteOrbieConversation (embedded hiddenTitleBar=true AND standalone hiddenTitleBar=false)
            // both hit-test empty header space, drag on mouseDragged, and maximize/restore on double-click.
            let manager = try await ViewerConnectionManager()
            let remoteHost = PairedHost(id: "remote-zoom-host", hostName: "Remote Mac", username: "dev", partnerPublicKey: "", partnerPublicKeyId: "k1")
            let remoteHostID = UUID()
            let remoteEndpoint = OrbieChatEndpoint(id: remoteHost.id, name: remoteHost.displayName, connected: { true }, supported: { true }) { _ in
                var response = OrbieChatResponse(hostID: remoteHostID)
                var snapshot = OrbieChatSnapshot(hostID: remoteHostID)
                snapshot.conversationID = OrbieChatWire.mainConversation
                snapshot.conversations = [.init(id: OrbieChatWire.mainConversation, title: "Orbie")]
                response.snapshot = snapshot
                return response
            }
            for usesHiddenTitleBar in [true, false] {
                let remoteWindow = TestOrbieWindow(
                    contentRect: .init(x: 100, y: 100, width: 920, height: 700),
                    styleMask: [.titled, .closable, .miniaturizable, .resizable],
                    backing: .buffered,
                    defer: false
                )
                remoteWindow.isReleasedWhenClosed = false
                let remoteView = RemoteOrbieConversation(
                    host: remoteHost,
                    target: .init(pairID: remoteHost.id, conversationID: OrbieChatWire.mainConversation, hostID: remoteHostID),
                    manager: manager,
                    endpoint: remoteEndpoint,
                    usesHiddenTitleBar: usesHiddenTitleBar
                ).environment(coordinator).environment(\.scenePhase, .active)
                let remoteHosting = NSHostingView(rootView: remoteView)
                remoteHosting.frame = NSRect(x: 0, y: 0, width: 920, height: 700)
                remoteWindow.contentView = remoteHosting
                remoteWindow.orderBack(nil)
                defer {
                    remoteWindow.contentView = nil
                    remoteWindow.close()
                }
                remoteHosting.layoutSubtreeIfNeeded()
                let expectedMinCount = usesHiddenTitleBar ? 2 : 1
                for _ in 0..<20 where self.dragViews(in: remoteHosting).count < expectedMinCount {
                    try await Task.sleep(for: .milliseconds(25))
                    remoteHosting.layoutSubtreeIfNeeded()
                }
                let remoteDragViews = dragViews(in: remoteHosting)
                #expect(remoteDragViews.count >= expectedMinCount)
                #expect(remoteDragViews.allSatisfy { $0.allowsDoubleClickMaximize })

                let remoteHeader = try #require(remoteDragViews.max(by: { $0.frame.width < $1.frame.width }))
                let remoteRect = remoteHeader.convert(remoteHeader.bounds, to: nil)
                let remoteEmptyPoint = NSPoint(x: remoteRect.midX, y: remoteRect.midY)
                let hitRemote = try #require(remoteWindow.contentView?.hitTest(remoteEmptyPoint) as? FloatingPanelDragArea.DragNSView)
                let remoteBefore = remoteWindow.frame
                let remoteClick1 = try #require(NSEvent.mouseEvent(
                    with: .leftMouseDown,
                    location: remoteEmptyPoint,
                    modifierFlags: [],
                    timestamp: 3,
                    windowNumber: remoteWindow.windowNumber,
                    context: nil,
                    eventNumber: 10,
                    clickCount: 1,
                    pressure: 1
                ))
                let remoteDrag = try #require(NSEvent.mouseEvent(
                    with: .leftMouseDragged,
                    location: .init(x: remoteEmptyPoint.x + 10, y: remoteEmptyPoint.y),
                    modifierFlags: [],
                    timestamp: 3.05,
                    windowNumber: remoteWindow.windowNumber,
                    context: nil,
                    eventNumber: 11,
                    clickCount: 1,
                    pressure: 1
                ))
                let remoteClick2 = try #require(NSEvent.mouseEvent(
                    with: .leftMouseDown,
                    location: remoteEmptyPoint,
                    modifierFlags: [],
                    timestamp: 3.2,
                    windowNumber: remoteWindow.windowNumber,
                    context: nil,
                    eventNumber: 12,
                    clickCount: 2,
                    pressure: 1
                ))
                hitRemote.mouseDown(with: remoteClick1)
                hitRemote.mouseDragged(with: remoteDrag)
                #expect(remoteWindow.performDragCount == 1)
                #expect(remoteWindow.frame == remoteBefore)
                hitRemote.mouseDown(with: remoteClick2)
                let remoteMax = try #require((remoteWindow.screen ?? NSScreen.main)?.visibleFrame)
                #expect(abs(remoteWindow.frame.width - remoteMax.width) <= 2 && abs(remoteWindow.frame.height - remoteMax.height) <= 2)
                hitRemote.mouseDown(with: remoteClick2)
                #expect(abs(remoteWindow.frame.width - remoteBefore.width) <= 2 && abs(remoteWindow.frame.height - remoteBefore.height) <= 2)
            }
        }
    }

    private func accessibilityFrame(of object: NSObject) -> NSRect? {
        let selector = NSSelectorFromString("accessibilityFrame")
        guard object.responds(to: selector),
              let value = object.value(forKey: "accessibilityFrame") as? NSValue else {
            return nil
        }
        return value.rectValue
    }

    private func dragViews(in view: NSView) -> [FloatingPanelDragArea.DragNSView] {
        var result: [FloatingPanelDragArea.DragNSView] = []
        if let drag = view as? FloatingPanelDragArea.DragNSView {
            result.append(drag)
        }
        for child in view.subviews {
            result.append(contentsOf: dragViews(in: child))
        }
        return result
    }

    private func findAccessible(_ identifier: String, in object: NSObject) -> NSObject? {
        let selector = NSSelectorFromString("accessibilityIdentifier")
        if object.responds(to: selector), object.perform(selector)?.takeUnretainedValue() as? String == identifier {
            return object
        }
        let children = NSSelectorFromString("accessibilityChildren")
        if object.responds(to: children) {
            for child in object.perform(children)?.takeUnretainedValue() as? [NSObject] ?? [] {
                if let found = findAccessible(identifier, in: child) {
                    return found
                }
            }
        }
        for child in (object as? NSView)?.subviews ?? [] {
            if let found = findAccessible(identifier, in: child) {
                return found
            }
        }
        return nil
    }

    private func pressAccessible(_ object: NSObject) throws {
        if let button = (object as? NSButtonCell)?.controlView as? NSButton {
            button.performClick(nil)
            return
        }
        if let button = object as? any NSAccessibilityButton {
            #expect(button.accessibilityPerformPress())
            return
        }
        let selector = NSSelectorFromString("accessibilityPerformPress")
        try #require(object.responds(to: selector))
        let implementation = try #require(object.method(for: selector))
        let perform = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
        #expect(perform(object, selector))
    }

    @Observable
    final class Enabled { var value = true }
    final private class Backend {
        var installed: [OrbieShortcut] = []
        var cancelled = 0
        var action: (@MainActor @Sendable () -> Void)?
        var fail = false
    }

    @Test
    func shortcutValidationAllowsOneOrMoreModifiers() {
        let good = OrbieShortcut(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(controlKey | optionKey), keyLabel: "K")
        #expect(OrbieShortcut(rawValue: good.rawValue) == good)
        #expect(good.label == "⌃⌥K")
        for modifiers in [cmdKey, controlKey, optionKey, shiftKey, cmdKey | shiftKey] {
            let shortcut = OrbieShortcut(keyCode: good.keyCode, modifiers: UInt32(modifiers), keyLabel: "K")
            #expect(shortcut.isValid)
            #expect(OrbieShortcut(rawValue: shortcut.rawValue) == shortcut)
        }
        for modifiers in [0, alphaLock] {
            #expect(!OrbieShortcut(keyCode: good.keyCode, modifiers: UInt32(modifiers), keyLabel: "K").isValid)
        }
        for code in [kVK_Escape, kVK_Return, kVK_Delete, kVK_F1] {
            #expect(!OrbieShortcut(keyCode: UInt32(code), modifiers: good.modifiers, keyLabel: "Key").isValid)
        }
        #expect(OrbieShortcut(rawValue: "40:4352:") == nil)
        #expect(OrbieShortcut(rawValue: "garbage") == nil)
    }

    @Test
    func oneRegistrationTracksSettingAndFeatureLifetimeAndKeepsMenuOnConflict() async {
        let backend = Backend(), enabled = Enabled()
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[OrbieHotkeyClient.self] = .init(register: { shortcut, action in
                if backend.fail {
                    throw AgentWorkflowError("Shortcut conflict")
                }
                backend.installed.append(shortcut)
                backend.action = action
                return OrbieHotkeyRegistration { backend.cancelled += 1 }
            })
        } operation: {
            let settings = AppSettings()
            let controller = OrbiePanelController(settings: settings, enabled: { enabled.value })
            var presented = 0
            controller.start { presented += 1 }
            controller.start { presented += 1 }
            #expect(backend.installed.isEmpty)
            let first = OrbieShortcut(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(controlKey), keyLabel: "K")
            settings.orbieShortcutRaw = first.rawValue
            for _ in 0..<100 {
                await Task.yield()
            }
            #expect(backend.installed == [first])
            backend.action?()
            #expect(presented == 1)
            backend.action?()
            #expect(presented == 1 && !controller.isVisible)
            enabled.value = false
            for _ in 0..<100 {
                await Task.yield()
            }
            #expect(backend.cancelled == 1)
            backend.action?()
            #expect(presented == 1)
            backend.fail = true
            enabled.value = true
            for _ in 0..<100 {
                await Task.yield()
            }
            #expect(controller.shortcutIssue == "Shortcut conflict")
            controller.show()
            #expect(presented == 2)
            controller.stop()
            settings.orbieShortcutRaw = nil
            for _ in 0..<100 {
                await Task.yield()
            }
            #expect(backend.installed.count == 1 && backend.cancelled == 1)
        }
    }

    @Test(arguments: [NSRect(x: 0, y: 0, width: 1_440, height: 875), NSRect(x: -1_920, y: 100, width: 1_920, height: 1_080), NSRect(x: 1_440, y: -900, width: 800, height: 600)])
    func panelRemainsInsideTheChosenDisplay(visible: NSRect) {
        let frame = OrbiePanelController.frame(size: .init(width: 900, height: 700), visibleFrame: visible)
        #expect(visible.contains(frame))
        #expect(frame.midX == visible.midX && frame.midY == visible.midY)
    }

    @Test("Existing global binding is retained and suspended while recording any application shortcut")
    func recordingSuspendsGlobalBinding() async {
        let preferences = PreferencesService.inMemory()
        let shortcut = OrbieShortcut(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(controlKey | optionKey), keyLabel: "K")
        preferences.setString(shortcut.rawValue, AppSettings.Keys.orbieShortcut.rawValue)
        let backend = Backend()
        await withDependencies {
            $0[PreferencesService.self] = preferences
            $0[OrbieHotkeyClient.self] = .init(register: { value, action in
                backend.installed.append(value)
                backend.action = action
                return OrbieHotkeyRegistration { backend.cancelled += 1 }
            })
        } operation: {
            let settings = AppSettings()
            #expect(settings.orbieShortcutRaw == shortcut.rawValue)
            let controller = OrbiePanelController(settings: settings, enabled: { true })
            var presented = 0
            controller.start { presented += 1 }
            settings.keyboardShortcuts.isRecording = true
            backend.action?()
            #expect(presented == 0)
            for _ in 0..<100 {
                await Task.yield()
            }
            #expect(backend.cancelled == 1)
            settings.keyboardShortcuts.isRecording = false
            for _ in 0..<100 {
                await Task.yield()
            }
            #expect(backend.installed == [shortcut, shortcut])
            controller.stop()
        }
    }
}
