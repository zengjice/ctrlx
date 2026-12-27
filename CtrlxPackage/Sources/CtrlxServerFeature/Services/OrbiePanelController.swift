import AppKit
import CtrlxCommon
import Dependencies
import Observation

/// Presentation lifetime only; Agent work and drafts belong to the existing services.
@MainActor
@Observable
final class OrbiePanelController {
    static let localHostID = "local"

    private(set) var isVisible = false
    private(set) var shortcutIssue: String?
    var selectedHostID: String = OrbiePanelController.localHostID {
        didSet {
            if selectedHostID != oldValue {
                selectedChatID = nil
                latestHistoryRequestID = nil
                pagination = ChatPaginationState()
            }
        }
    }

    var selectedExpectedHostUUID: UUID?
    var selectedChatID: String? {
        didSet {
            if selectedChatID != oldValue {
                latestHistoryRequestID = nil
                pagination = ChatPaginationState()
            }
        }
    }

    var pagination = ChatPaginationState()

    private(set) var navigationID = UUID()
    private(set) var latestHistoryRequestID: UUID?
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var hasPositionedWindow = false
    @ObservationIgnored private var previousApp: NSRunningApplication?
    @ObservationIgnored private var presentWindow: (() -> Void)?
    @ObservationIgnored private var active = false
    @ObservationIgnored private var desiredVisible = false
    @ObservationIgnored private var registration: OrbieHotkeyRegistration?
    @ObservationIgnored private var registeredValue: String?
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let enabled: () -> Bool
    @ObservationIgnored @Dependency(OrbieHotkeyClient.self) private var hotkeys

    init(settings: AppSettings, enabled: @escaping () -> Bool) {
        self.settings = settings
        self.enabled = enabled
    }

    func start(present: @escaping () -> Void) {
        presentWindow = present
        guard !active else { return }
        active = true
        observeShortcut()
    }

    func stop() {
        active = false
        registration?.cancel()
        registration = nil
        registeredValue = nil
        dismiss(restoreFocus: false)
    }

    private var origin: OrbieService.Origin?

    func takeOrigin() -> OrbieService.Origin? {
        defer { origin = nil }
        return origin
    }

    func show(origin: OrbieService.Origin? = nil) {
        self.origin = origin
        if !desiredVisible {
            let frontmost = NSWorkspace.shared.frontmostApplication
            previousApp = frontmost?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : frontmost
        }
        desiredVisible = true
        if let window {
            display(window)
        } else {
            presentWindow?()
        }
    }

    func toggle() {
        if desiredVisible {
            dismiss(restoreFocus: true)
        } else {
            show()
        }
    }

    func showHost(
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

    func showConversation(_ id: String?) {
        requestConversation(id)
        show()
    }

    func requestConversation(_ id: String?) {
        selectedHostID = Self.localHostID
        selectedExpectedHostUUID = nil
        selectedChatID = id
        pagination.returnToLatest()
        navigationID = UUID()
        latestHistoryRequestID = navigationID
    }

    func resolveSelectedChatID(_ id: String) {
        let request = latestHistoryRequestID
        let savedPagination = pagination
        selectedChatID = id
        latestHistoryRequestID = request
        pagination = savedPagination
    }

    func markVisibleForTesting() {
        desiredVisible = true
        isVisible = true
    }

    func completeLatestHistoryRequest(_ id: UUID) {
        guard latestHistoryRequestID == id, navigationID == id else { return }
        latestHistoryRequestID = nil
    }

    func attach(_ window: NSWindow) {
        self.window = window
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.setAccessibilityIdentifier("orbie-panel")
        if desiredVisible {
            display(window)
        } else {
            window.orderOut(nil)
        }
    }

    func dismiss(restoreFocus: Bool) {
        origin = nil
        let ownedFocus = window?.isKeyWindow == true || NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        let restoreTo = previousApp
        previousApp = nil
        desiredVisible = false
        isVisible = false
        if let window {
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                window.orderOut(nil)
            } else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.14
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    window.animator().alphaValue = 0
                } completionHandler: { [weak self, weak window] in
                    Task { @MainActor in
                        guard let self, !self.desiredVisible, let window else { return }
                        window.orderOut(nil)
                        window.alphaValue = 1
                    }
                }
            }
        }
        if restoreFocus, ownedFocus, let restoreTo, !restoreTo.isTerminated {
            restoreTo.activate()
        }
    }

    func becameKey() {
        if !desiredVisible {
            window?.orderOut(nil)
        }
    }

    static func frame(size: NSSize, visibleFrame: NSRect) -> NSRect {
        let width = min(size.width, visibleFrame.width - 32), height = min(size.height, visibleFrame.height - 32)
        return .init(x: visibleFrame.midX - width / 2, y: visibleFrame.midY - height / 2, width: width, height: height)
    }

    private func display(_ window: NSWindow) {
        let intersectsAnyScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(window.frame) }
        if !hasPositionedWindow || !intersectsAnyScreen {
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
                window.setFrame(Self.frame(size: window.frame.size, visibleFrame: screen.visibleFrame), display: true)
                hasPositionedWindow = true
            }
        }
        isVisible = true
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            window.alphaValue = 1
            window.makeKeyAndOrderFront(nil)
        } else {
            let wasVisible = window.isVisible && window.alphaValue > 0.9
            if !wasVisible {
                window.alphaValue = 0
            }
            window.makeKeyAndOrderFront(nil)
            if !wasVisible {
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
        let state = withObservationTracking { (settings.orbieShortcutRaw, enabled() && !settings.keyboardShortcuts.isRecording) } onChange: { [weak self] in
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
                guard let self, active, enabled(), !settings.keyboardShortcuts.isRecording, registeredValue == shortcut.rawValue else { return }
                toggle()
            }
        } catch { shortcutIssue = error.localizedDescription }
    }
}
