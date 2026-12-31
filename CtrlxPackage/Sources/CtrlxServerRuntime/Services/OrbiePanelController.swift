import CtrlxServerCore
import CtrlxServerWorkflows
import AppKit
import CtrlxCore
import Dependencies
import Observation

/// Presentation lifetime only; Agent work and drafts belong to the existing services.
@MainActor
@Observable
final package class OrbiePanelController {
    package static let localHostID = "local"

    package private(set) var isVisible = false
    package private(set) var shortcutIssue: String?
    package var selectedHostID: String = OrbiePanelController.localHostID {
        didSet {
            if selectedHostID != oldValue {
                selectedChatID = nil
                latestHistoryRequestID = nil
                pagination = ChatPaginationState()
            }
        }
    }

    package var selectedExpectedHostUUID: UUID?
    package var selectedChatID: String? {
        didSet {
            if selectedChatID != oldValue {
                latestHistoryRequestID = nil
                pagination = ChatPaginationState()
            }
        }
    }

    package var pagination = ChatPaginationState()

    package struct FrontmostApp {
        package let processIdentifier: pid_t
        package let isTerminated: @MainActor () -> Bool
        package let activate: @MainActor () -> Void

        @MainActor
        package static func systemFrontmost() -> Self? {
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            return Self(
                processIdentifier: app.processIdentifier,
                isTerminated: { app.isTerminated },
                activate: { _ = app.activate() }
            )
        }
    }

    package private(set) var navigationID = UUID()
    package private(set) var latestHistoryRequestID: UUID?
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var hasPositionedWindow = false
    @ObservationIgnored private var previousApp: FrontmostApp?
    @ObservationIgnored private var presentWindow: (() -> Void)?
    @ObservationIgnored private var active = false
    @ObservationIgnored private var desiredVisible = false
    @ObservationIgnored private var preservePreviousAppOnNextDeminiaturize = false
    @ObservationIgnored private var presentationGeneration: UInt64 = 0
    @ObservationIgnored private var registration: OrbieHotkeyRegistration?
    @ObservationIgnored private var registeredValue: String?
    @ObservationIgnored private var remoteEditingTokens: [UUID: String] = [:]
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let enabled: () -> Bool
    @ObservationIgnored private let isApplicationActive: () -> Bool
    @ObservationIgnored private let isWindowOnActiveSpace: (NSWindow) -> Bool
    @ObservationIgnored private let frontmostApp: () -> FrontmostApp?
    @ObservationIgnored @Dependency(OrbieHotkeyClient.self) private var hotkeys
    @ObservationIgnored @Dependency(DockIconService.self) private var dockIcon

    package init(
        settings: AppSettings,
        enabled: @escaping () -> Bool,
        isApplicationActive: @escaping () -> Bool = { NSApp?.isActive == true },
        isWindowOnActiveSpace: @escaping (NSWindow) -> Bool = { $0.isOnActiveSpace },
        frontmostApp: @escaping () -> FrontmostApp? = { FrontmostApp.systemFrontmost() }
    ) {
        self.settings = settings
        self.enabled = enabled
        self.isApplicationActive = isApplicationActive
        self.isWindowOnActiveSpace = isWindowOnActiveSpace
        self.frontmostApp = frontmostApp
    }

    package func start(present: @escaping () -> Void) {
        presentWindow = present
        guard !active else { return }
        active = true
        observeShortcut()
    }

    package func stop() {
        active = false
        registration?.cancel()
        registration = nil
        registeredValue = nil
        remoteEditingTokens.removeAll()
        dismiss(restoreFocus: false)
    }

    package var hasActiveRemoteEditing: Bool {
        guard selectedHostID != Self.localHostID else { return false }
        return remoteEditingTokens.values.contains(selectedHostID)
    }

    package func setRemoteEditing(_ active: Bool, hostID: String, token: UUID) {
        if active {
            remoteEditingTokens[token] = hostID
        } else {
            remoteEditingTokens.removeValue(forKey: token)
        }
    }

    private var origin: OrbieService.Origin?

    package func takeOrigin() -> OrbieService.Origin? {
        defer { origin = nil }
        return origin
    }

    private var isActivelyFocused: Bool {
        guard desiredVisible, let window else { return false }
        let ownsKeyWindow = window.isKeyWindow || window.sheets.contains(where: \.isKeyWindow)
        return window.isVisible
            && !window.isMiniaturized
            && isWindowOnActiveSpace(window)
            && ownsKeyWindow
            && isApplicationActive()
    }

    private var shouldDismissOnToggle: Bool {
        guard desiredVisible else { return false }
        guard window != nil else { return true }
        return isActivelyFocused
    }

    package func show(origin: OrbieService.Origin? = nil, focusAttachedSheet: Bool = false) {
        self.origin = origin
        if !isActivelyFocused {
            if let frontmost = frontmostApp(), frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                previousApp = frontmost
            } else {
                previousApp = nil
            }
        }
        desiredVisible = true
        if let window {
            display(window, focusAttachedSheet: focusAttachedSheet)
        } else {
            presentWindow?()
        }
    }

    package func toggle() {
        if hasActiveRemoteEditing {
            show(focusAttachedSheet: true)
        } else if shouldDismissOnToggle, selectedHostID == Self.localHostID {
            dismiss(restoreFocus: true)
        } else {
            showHost(Self.localHostID, preserveConversationIfSameHost: true)
        }
    }

    package func showHost(
        _ hostID: String,
        conversationID: String? = nil,
        expectedHostUUID: UUID? = nil,
        origin: OrbieService.Origin? = nil,
        preserveConversationIfSameHost: Bool = false
    ) {
        let normalizedConversation = conversationID == OrbieChatWire.mainConversation ? nil : conversationID
        if preserveConversationIfSameHost, selectedHostID == hostID, normalizedConversation == nil {
            if let expectedHostUUID {
                selectedExpectedHostUUID = expectedHostUUID
            }
            show(origin: hostID == Self.localHostID ? origin : nil)
            return
        }
        selectedHostID = hostID
        selectedExpectedHostUUID = expectedHostUUID
        selectedChatID = normalizedConversation
        pagination.returnToLatest()
        navigationID = UUID()
        latestHistoryRequestID = navigationID
        show(origin: hostID == Self.localHostID ? origin : nil)
    }

    package func showConversation(_ id: String?) {
        requestConversation(id)
        show()
    }

    package func requestConversation(_ id: String?) {
        selectedHostID = Self.localHostID
        selectedExpectedHostUUID = nil
        selectedChatID = id
        pagination.returnToLatest()
        navigationID = UUID()
        latestHistoryRequestID = navigationID
    }

    package func resolveSelectedChatID(_ id: String) {
        let request = latestHistoryRequestID
        let savedPagination = pagination
        selectedChatID = id
        latestHistoryRequestID = request
        pagination = savedPagination
    }

    package func markVisibleForTesting() {
        desiredVisible = true
        isVisible = true
    }

    package func completeLatestHistoryRequest(_ id: UUID) {
        guard latestHistoryRequestID == id, navigationID == id else { return }
        latestHistoryRequestID = nil
    }

    package func attach(_ window: NSWindow) {
        self.window = window
        window.level = .normal
        window.collectionBehavior.remove([.canJoinAllSpaces, .fullScreenAuxiliary])
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.setAccessibilityIdentifier("orbie-panel")
        if desiredVisible {
            display(window)
        } else {
            window.orderOut(nil)
        }
    }

    package func dismiss(restoreFocus: Bool) {
        origin = nil
        presentationGeneration &+= 1
        let dismissGeneration = presentationGeneration
        let ownedFocus = window?.isKeyWindow == true
            || window?.sheets.contains(where: \.isKeyWindow) == true
            || frontmostApp()?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        let restoreTo = previousApp
        previousApp = nil
        preservePreviousAppOnNextDeminiaturize = false
        desiredVisible = false
        isVisible = false
        if let window {
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                window.orderOut(nil)
                window.alphaValue = 1
                dockIcon.refreshActivationPolicy()
            } else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.14
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    window.animator().alphaValue = 0
                } completionHandler: { [weak self, weak window] in
                    Task { @MainActor in
                        guard
                            let self,
                            self.presentationGeneration == dismissGeneration,
                            !self.desiredVisible,
                            let window else { return }
                        window.orderOut(nil)
                        window.alphaValue = 1
                        self.dockIcon.refreshActivationPolicy()
                    }
                }
            }
        }
        if restoreFocus, ownedFocus, let restoreTo, !restoreTo.isTerminated() {
            restoreTo.activate()
        }
    }

    package func didMiniaturize() {
        isVisible = false
        previousApp = nil
        preservePreviousAppOnNextDeminiaturize = false
    }

    package func didDeminiaturize() {
        desiredVisible = true
        isVisible = true
        if preservePreviousAppOnNextDeminiaturize {
            preservePreviousAppOnNextDeminiaturize = false
        } else {
            previousApp = nil
        }
    }

    package func resignedKey() {
        guard window?.sheets.contains(where: \.isKeyWindow) != true else { return }
        previousApp = nil
        preservePreviousAppOnNextDeminiaturize = false
    }

    package func becameKey() {
        if !desiredVisible {
            window?.orderOut(nil)
        }
    }

    package static func frame(size: NSSize, visibleFrame: NSRect) -> NSRect {
        let width = min(size.width, visibleFrame.width - 32), height = min(size.height, visibleFrame.height - 32)
        return .init(x: visibleFrame.midX - width / 2, y: visibleFrame.midY - height / 2, width: width, height: height)
    }

    private static func topmostAttachedSheet(of window: NSWindow) -> NSWindow? {
        var current = window.attachedSheet
        while let next = current?.attachedSheet {
            current = next
        }
        return current
    }

    private func display(_ window: NSWindow, focusAttachedSheet: Bool = false) {
        presentationGeneration &+= 1
        let intersectsAnyScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(window.frame) }
        if !hasPositionedWindow || !intersectsAnyScreen {
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
                window.setFrame(Self.frame(size: window.frame.size, visibleFrame: screen.visibleFrame), display: true)
                hasPositionedWindow = true
            }
        }
        if window.isMiniaturized {
            preservePreviousAppOnNextDeminiaturize = true
            window.deminiaturize(nil)
        }
        isVisible = true
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            window.alphaValue = 1
            window.makeKeyAndOrderFront(nil)
            if focusAttachedSheet {
                Self.topmostAttachedSheet(of: window)?.makeKeyAndOrderFront(nil)
            }
        } else {
            let wasVisible = window.isVisible && window.alphaValue > 0.9
            if !wasVisible {
                window.alphaValue = 0
            }
            window.makeKeyAndOrderFront(nil)
            if focusAttachedSheet {
                Self.topmostAttachedSheet(of: window)?.makeKeyAndOrderFront(nil)
            }
            if wasVisible {
                // Override any in-flight fade-out animation on rapid consecutive hotkey toggles.
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    window.animator().alphaValue = 1
                }
                window.alphaValue = 1
            } else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    window.animator().alphaValue = 1
                }
            }
        }
    }

    private func observeShortcut() {
        guard active else { return }
        let state = withObservationTracking { (settings.orbieShortcutRaw, enabled() && !settings.isRecordingKeyboardShortcut) } onChange: { [weak self] in
            Task { @MainActor in self?.observeShortcut() }
        }
        let value = state.1 ? state.0 : nil
        guard value != registeredValue || (value != nil && registration == nil && shortcutIssue == nil) else { return }
        registration?.cancel()
        registration = nil
        registeredValue = value
        shortcutIssue = nil
        guard let value else { return }
        guard let shortcut = OrbieShortcut(rawValue: value) else { shortcutIssue = "Choose a valid Orbie global shortcut in Keyboard Shortcuts settings."
            return
        }
        do {
            registration = try hotkeys.register(shortcut) { [weak self] in
                guard let self, active, enabled(), !settings.isRecordingKeyboardShortcut, registeredValue == shortcut.rawValue else { return }
                toggle()
            }
        } catch { shortcutIssue = error.localizedDescription }
    }
}
