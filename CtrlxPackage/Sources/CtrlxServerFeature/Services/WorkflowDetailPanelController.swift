import AppKit
import CtrlxCommon
import CtrlxNetworking
import Observation
import SwiftUI

/// Observable visibility and focus state for the Mac main window's non-modal
/// floating Workflow detail panel.
@MainActor
@Observable
final class WorkflowDetailPanelState {
    /// True only while the floating panel is mounted and visible to the user
    /// (false when closed, temporarily hidden behind a main-window sheet, or
    /// when the parent window is miniaturized).
    var isVisible = false
    /// True while the floating panel itself or any sheet attached to it is key.
    var isPanelOrSheetKey = false
    /// Live `ScenePhase` forwarded from the hosting main window's SwiftUI scene.
    /// AppKit-hosted `NSHostingView` panels otherwise remain at `.background`.
    var scenePhase: ScenePhase = .background
}

/// Manages the non-modal floating `NSPanel` that presents Workflow Quick Start,
/// Configuration Details, and Run views for the Mac main window without hiding
/// or replacing the right-hand Room workbench.
@MainActor
final class WorkflowDetailPanelController: NSObject, NSWindowDelegate {
    private static let minPanelSize = NSSize(width: 540, height: 460)

    let state = WorkflowDetailPanelState()

    private let makePanel: (NSRect) -> WorkflowDetailPanel
    private let performMainWindowClose: @MainActor (NSWindow) -> Void
    private(set) var window: WorkflowDetailPanel?
    private weak var parentWindow: NSWindow?
    private weak var returnResponder: NSResponder?
    private var closeProxy: MainWindowCloseProxy?
    private nonisolated(unsafe) var parentObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var keyWindowObservers: [NSObjectProtocol] = []

    private var navigation: AgentWorkflowNavigation?
    private var desiredDetail: AgentWorkflowNavigation.Destination?
    private var selectedHostRoute: String?
    private var contentFactory: (() -> AnyView)?
    private var lastHandledRequestToken = -1
    private var savedFrame: NSRect?
    private var isApplyingProgrammaticFrame = false
    private var suspendedForParentSheet = false
    private var parentMiniaturized = false
    private var pendingFocusAfterSheet = false
    private var pendingFocusAfterAttach = false
    private var bypassMainWindowCloseCheck = false

    init(
        makePanel: ((NSRect) -> WorkflowDetailPanel)? = nil,
        performMainWindowClose: (@MainActor (NSWindow) -> Void)? = nil
    ) {
        self.makePanel = makePanel ?? { frame in
            WorkflowDetailPanel(
                contentRect: frame,
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
        }
        self.performMainWindowClose = performMainWindowClose ?? { window in
            if window.delegate?.windowShouldClose?(window) ?? true {
                window.close()
            }
        }
        super.init()
        installKeyWindowObservers()
    }

    deinit {
        for observer in parentObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        for observer in keyWindowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    var attachedParentWindow: NSWindow? {
        parentWindow
    }

    var lastSavedFrame: NSRect? {
        savedFrame
    }

    var isSuspendedForParentSheet: Bool {
        suspendedForParentSheet
    }

    static func windowBelongsToPanel(_ candidate: NSWindow?, panel: NSWindow?) -> Bool {
        guard let candidate, let panel else { return false }
        var current: NSWindow? = candidate
        while let win = current {
            if win === panel {
                return true
            }
            current = win.sheetParent
        }
        return false
    }

    static func clampedFrame(
        _ frame: NSRect,
        minSize: NSSize = minPanelSize,
        visibleFrame: NSRect
    ) -> NSRect {
        let maxWidth = max(minSize.width, visibleFrame.width - 24)
        let maxHeight = max(minSize.height, visibleFrame.height - 24)
        let width = min(max(frame.width, minSize.width), maxWidth)
        let height = min(max(frame.height, minSize.height), maxHeight)
        let minX = visibleFrame.minX + 12
        let maxX = max(minX, visibleFrame.maxX - width - 12)
        let minY = visibleFrame.minY + 12
        let maxY = max(minY, visibleFrame.maxY - height - 12)
        let x = min(max(frame.origin.x, minX), maxX)
        let y = min(max(frame.origin.y, minY), maxY)
        return NSRect(x: x, y: y, width: width, height: height)
    }

    static func defaultFrame(for parent: NSWindow, visibleFrame: NSRect) -> NSRect {
        let idealWidth = min(760, max(640, parent.frame.width - 80))
        let idealHeight = min(680, max(560, parent.frame.height - 80))
        let width = min(max(idealWidth, minPanelSize.width), max(minPanelSize.width, visibleFrame.width - 32))
        let height = min(max(idealHeight, minPanelSize.height), max(minPanelSize.height, visibleFrame.height - 32))
        let origin = NSPoint(
            x: parent.frame.midX - width / 2,
            y: parent.frame.midY - height / 2
        )
        return clampedFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), visibleFrame: visibleFrame)
    }

    /// Attaches to the main `NSWindow`. Transient `nil` values (e.g. fullscreen
    /// transitions or SwiftUI reparenting) are intentionally ignored so drafts
    /// and open panels are never discarded.
    func attach(to window: NSWindow?) {
        guard let window, parentWindow !== window else { return }
        if let previous = parentWindow {
            detachParentWindow(previous, restoreDelegate: true)
        }
        parentWindow = window
        installParentObservers(on: window)
        installCloseProxy(on: window)
        suspendedForParentSheet = window.attachedSheet != nil
        parentMiniaturized = window.isMiniaturized

        if let panel = self.window {
            if !suspendedForParentSheet {
                attachChildIfNeeded(panel, to: window)
                state.isVisible = !parentMiniaturized && panel.isVisible
            }
        } else if desiredDetail != nil, !suspendedForParentSheet {
            let shouldFocus = pendingFocusAfterAttach
            pendingFocusAfterAttach = false
            presentPanelIfPossible(focus: shouldFocus)
        }
    }

    /// Synchronizes the floating panel with the main window's resolved Workflow detail
    /// destination and presentation request token.
    func sync(
        detail: AgentWorkflowNavigation.Destination?,
        hostRoute: String?,
        requestToken: Int,
        navigation: AgentWorkflowNavigation,
        makeContent: @escaping () -> AnyView
    ) {
        self.navigation = navigation
        selectedHostRoute = hostRoute
        contentFactory = makeContent
        let tokenChanged = requestToken != lastHandledRequestToken
        lastHandledRequestToken = requestToken

        guard let detail else {
            desiredDetail = nil
            pendingFocusAfterSheet = false
            pendingFocusAfterAttach = false
            disposePanel(restoreFocus: true)
            return
        }

        let detailChanged = desiredDetail != detail
        desiredDetail = detail

        if parentWindow == nil {
            pendingFocusAfterAttach = true
            return
        }

        if suspendedForParentSheet {
            if tokenChanged || detailChanged {
                pendingFocusAfterSheet = true
            }
            return
        }

        if window == nil {
            presentPanelIfPossible(focus: true)
        } else if tokenChanged || detailChanged {
            bringToFront()
        }
    }

    /// Requests closing the floating panel from `×`, `⌘W`, or `Esc`.
    /// Honors blocking internal sheets, attached sheets, in-flight draft discard,
    /// dirty drafts, and unconfirmed starts.
    func requestClose() {
        guard let panel = window else { return }
        if panel.attachedSheet != nil || navigation?.hasBlockingInternalSheet == true || navigation?.isDiscardingActiveDraft == true {
            bringToFront()
            return
        }
        guard let navigation else {
            disposePanel(restoreFocus: true)
            return
        }
        let route = selectedHostRoute ?? navigation.path.first?.route
        navigation.requestCloseDetail(hostRoute: route)
        if
            navigation.pendingUserNavigation == nil,
            navigation.activeStartDraft?.blocksNavigation != true,
            !navigation.hasBlockingInternalSheet,
            !navigation.isDiscardingActiveDraft,
            AgentWorkflowRouteResolution.resolvedSplitDetail(for: route, navigation: navigation) == nil {
            resetClosedDetailNavigation()
            disposePanel(restoreFocus: true)
        } else {
            bringToFront()
        }
    }

    func bringToFront() {
        guard let panel = window else {
            if desiredDetail != nil {
                if suspendedForParentSheet {
                    pendingFocusAfterSheet = true
                } else {
                    presentPanelIfPossible(focus: true)
                }
            }
            return
        }
        guard !suspendedForParentSheet else {
            pendingFocusAfterSheet = true
            return
        }
        captureMainWindowResponderIfValid(from: parentWindow)
        if let parentWindow {
            panel.appearance = parentWindow.effectiveAppearance
            attachChildIfNeeded(panel, to: parentWindow)
        }
        panel.makeKeyAndOrderFront(nil)
        if let sheet = panel.attachedSheet {
            sheet.makeKeyAndOrderFront(nil)
        }
        state.isVisible = !parentMiniaturized
        updateKeyWindowState(keyWindow: panel.attachedSheet ?? panel)
    }

    /// Updates `state.isPanelOrSheetKey` for the given key window (called by
    /// window key notifications and directly in unit tests).
    func updateKeyWindowState(keyWindow: NSWindow?) {
        let isPanelKey = Self.windowBelongsToPanel(keyWindow, panel: window)
        if isPanelKey {
            captureMainWindowResponderIfValid(from: parentWindow)
        }
        state.isPanelOrSheetKey = isPanelKey
    }

    /// Forwards the hosting SwiftUI scene's live `ScenePhase` into the floating
    /// panel so hosted views (`AgentWorkflowRunView`, `AgentWorkflowTaskInput`,
    /// `AgentWorkflowAgentListView`) run and pause with the main window.
    func updateScenePhase(_ phase: ScenePhase) {
        guard state.scenePhase != phase else { return }
        state.scenePhase = phase
    }

    // MARK: - Parent Sheet & Miniaturize Lifecycle (Internal for Tests)

    func handleParentWillBeginSheet() {
        suspendedForParentSheet = true
        guard let panel = window else { return }
        state.isVisible = false
        parentWindow?.removeChildWindow(panel)
        panel.orderOut(nil)
        updateKeyWindowState(keyWindow: NSApp?.keyWindow)
    }

    func handleParentDidEndSheet() {
        suspendedForParentSheet = false
        guard desiredDetail != nil else {
            disposePanel(restoreFocus: false)
            return
        }
        guard let parent = parentWindow else { return }
        if let panel = window {
            panel.appearance = parent.effectiveAppearance
            attachChildIfNeeded(panel, to: parent)
            if pendingFocusAfterSheet {
                pendingFocusAfterSheet = false
                panel.makeKeyAndOrderFront(nil)
                if let sheet = panel.attachedSheet {
                    sheet.makeKeyAndOrderFront(nil)
                }
            } else {
                // Restore panel visibility without stealing terminal focus from the main window.
                panel.orderFront(nil)
            }
            state.isVisible = !parentMiniaturized
            updateKeyWindowState(keyWindow: NSApp?.keyWindow)
        } else {
            let shouldFocus = pendingFocusAfterSheet
            pendingFocusAfterSheet = false
            presentPanelIfPossible(focus: shouldFocus)
        }
    }

    func handleParentDidMiniaturize() {
        parentMiniaturized = true
        state.isVisible = false
    }

    func handleParentDidDeminiaturize() {
        parentMiniaturized = false
        if let panel = window, desiredDetail != nil, !suspendedForParentSheet, panel.isVisible {
            state.isVisible = true
        }
    }

    // MARK: - Main Window Close Guard (Constraint #2)

    func handleMainWindowShouldClose(_ sender: NSWindow) -> Bool {
        if bypassMainWindowCloseCheck {
            bypassMainWindowCloseCheck = false
            resetClosedDetailNavigation(clearQueuedNotifications: true)
            disposePanel(restoreFocus: false)
            return closeProxy?.originalDelegate?.windowShouldClose?(sender) ?? true
        }
        if window?.attachedSheet != nil || navigation?.hasBlockingInternalSheet == true || navigation?.isDiscardingActiveDraft == true {
            bringToFront()
            return false
        }
        if let navigation, navigation.activeStartDraft?.blocksNavigation != true, navigation.promoteNextQueuedRemovedHostDraftIfNeeded() {
            bringToFront()
            return false
        }
        if let navigation, navigation.activeStartDraft?.blocksNavigation == true {
            bringToFront()
            if navigation.pendingUserNavigation == nil {
                navigation.requestProtectedAction(isCloseDetail: true) { [weak self, weak sender] in
                    guard let self, let sender else { return }
                    self.completeApprovedMainWindowClose(sender)
                }
            }
            return false
        }
        let shouldClose = closeProxy?.originalDelegate?.windowShouldClose?(sender) ?? true
        if shouldClose {
            resetClosedDetailNavigation(clearQueuedNotifications: true)
            disposePanel(restoreFocus: false)
        }
        return shouldClose
    }

    func handleMainWindowWillClose(_ notification: Notification) {
        resetClosedDetailNavigation(clearQueuedNotifications: true)
        disposePanel(restoreFocus: false)
        if let closingWindow = notification.object as? NSWindow, closingWindow === parentWindow {
            let original = closeProxy?.originalDelegate
            original?.windowWillClose?(notification)
            detachParentWindow(closingWindow, restoreDelegate: true)
            parentWindow = nil
        }
    }

    private func completeApprovedMainWindowClose(_ sender: NSWindow) {
        resetClosedDetailNavigation(clearQueuedNotifications: true)
        disposePanel(restoreFocus: false)
        bypassMainWindowCloseCheck = true
        performMainWindowClose(sender)
    }

    /// Clears panel detail selection and clean Quick Start draft metadata on an
    /// actual panel/main-window close while keeping `unconfirmedStartStore` intact.
    /// Never invoked on transient fullscreen reparenting, parent sheets, or miniaturize.
    private func resetClosedDetailNavigation(clearQueuedNotifications: Bool = false) {
        desiredDetail = nil
        pendingFocusAfterSheet = false
        pendingFocusAfterAttach = false
        guard let navigation else { return }
        let route = selectedHostRoute ?? navigation.path.first?.route
        if let route {
            navigation.applyNavigationImmediately(to: [.host(route)])
        } else {
            navigation.applyNavigationImmediately(to: [])
        }
        if navigation.activeStartDraft?.blocksNavigation != true {
            navigation.activeStartDraft = nil
            navigation.pendingStartDraftCleanup = nil
        }
        if clearQueuedNotifications {
            navigation.dismissQueuedExternalNavigation()
        }
    }

    private func captureMainWindowResponderIfValid(from parent: NSWindow?) {
        guard let parent, let responder = parent.firstResponder as? NSView, responder.window === parent else { return }
        returnResponder = responder
    }

    // MARK: - NSWindowDelegate (Floating Panel)

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === window else { return true }
        requestClose()
        return false
    }

    func windowDidMove(_ notification: Notification) {
        recordPanelFrameIfUserDriven(notification)
    }

    func windowDidResize(_ notification: Notification) {
        recordPanelFrameIfUserDriven(notification)
    }

    private func recordPanelFrameIfUserDriven(_ notification: Notification) {
        guard
            !isApplyingProgrammaticFrame,
            let moved = notification.object as? NSWindow,
            moved === window,
            moved.isVisible else { return }
        savedFrame = moved.frame
    }

    // MARK: - Panel Lifecycle Helpers

    private func presentPanelIfPossible(focus: Bool) {
        guard let parent = parentWindow, let contentFactory else { return }
        captureMainWindowResponderIfValid(from: parent)
        let visible = parent.screen?.visibleFrame ?? parent.frame
        let targetFrame = if let savedFrame {
            Self.clampedFrame(savedFrame, visibleFrame: visible)
        } else {
            Self.defaultFrame(for: parent, visibleFrame: visible)
        }

        let panel = makePanel(targetFrame)
        panel.minSize = Self.minPanelSize
        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovable = true
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.appearance = parent.effectiveAppearance
        panel.delegate = self
        panel.setAccessibilityIdentifier("workflow-detail-panel")
        panel.onCancelClose = { [weak self] in
            self?.requestClose()
        }
        isApplyingProgrammaticFrame = true
        panel.setFrame(targetFrame, display: false)
        isApplyingProgrammaticFrame = false

        state.isVisible = !parentMiniaturized
        panel.contentView = NSHostingView(
            rootView: WorkflowDetailPanelHostView(
                state: state,
                content: contentFactory()
            )
        )
        window = panel
        attachChildIfNeeded(panel, to: parent)
        if focus {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFront(nil)
        }
        if focus {
            updateKeyWindowState(keyWindow: panel)
        } else {
            updateKeyWindowState(keyWindow: NSApp?.keyWindow)
        }
    }

    private func attachChildIfNeeded(_ panel: NSPanel, to parent: NSWindow) {
        if panel.parent !== parent {
            panel.parent?.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
    }

    func disposePanel(restoreFocus: Bool) {
        guard let panel = window else {
            state.isVisible = false
            state.isPanelOrSheetKey = false
            return
        }
        let parent = panel.parent ?? parentWindow
        let wasKey = Self.windowBelongsToPanel(NSApp?.keyWindow, panel: panel) || panel.isKeyWindow || state.isPanelOrSheetKey
        if panel.isVisible {
            savedFrame = panel.frame
        }
        state.isVisible = false
        state.isPanelOrSheetKey = false
        panel.onCancelClose = nil
        panel.delegate = nil
        panel.parent?.removeChildWindow(panel)
        panel.contentView = nil
        panel.close()
        window = nil
        if restoreFocus, wasKey, let parent {
            let currentValidView = (parent.firstResponder as? NSView).flatMap { $0.window === parent ? $0 : nil }
            let fallbackView = (returnResponder as? NSView).flatMap { $0.window === parent ? $0 : nil }
            parent.makeKeyAndOrderFront(nil)
            if let target = currentValidView ?? fallbackView {
                parent.makeFirstResponder(target)
            }
        }
        returnResponder = nil
    }

    private func installCloseProxy(on window: NSWindow) {
        if let existing = window.delegate as? MainWindowCloseProxy, existing === closeProxy {
            return
        }
        let proxy = MainWindowCloseProxy(controller: self, originalDelegate: window.delegate)
        closeProxy = proxy
        window.delegate = proxy
    }

    private func installParentObservers(on window: NSWindow) {
        let center = NotificationCenter.default
        parentObservers = [
            center.addObserver(forName: NSWindow.willBeginSheetNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleParentWillBeginSheet() }
            },
            center.addObserver(forName: NSWindow.didEndSheetNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleParentDidEndSheet() }
            },
            center.addObserver(forName: NSWindow.didMiniaturizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleParentDidMiniaturize() }
            },
            center.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleParentDidDeminiaturize() }
            },
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated { self?.captureMainWindowResponderIfValid(from: window) }
            },
        ]
    }

    private func installKeyWindowObservers() {
        let center = NotificationCenter.default
        keyWindowObservers = [
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] notification in
                let becameKey = notification.object as? NSWindow
                MainActor.assumeIsolated {
                    self?.updateKeyWindowState(keyWindow: becameKey)
                }
            },
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateKeyWindowState(keyWindow: NSApp?.keyWindow)
                }
            },
        ]
    }

    private func detachParentWindow(_ window: NSWindow, restoreDelegate: Bool) {
        for observer in parentObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        parentObservers.removeAll()
        if restoreDelegate, let closeProxy, window.delegate === closeProxy {
            window.delegate = closeProxy.originalDelegate
        }
        closeProxy = nil
    }
}

/// Forwarding `NSWindowDelegate` proxy installed on the main window so SwiftUI's
/// native delegate receives every callback while `windowShouldClose` and
/// `windowWillClose` enforce Workflow draft/sheet protection.
final class MainWindowCloseProxy: NSObject, NSWindowDelegate {
    nonisolated(unsafe) weak var originalDelegate: (any NSWindowDelegate)?
    private weak var controller: WorkflowDetailPanelController?

    @MainActor
    init(controller: WorkflowDetailPanelController, originalDelegate: (any NSWindowDelegate)?) {
        self.controller = controller
        self.originalDelegate = originalDelegate
        super.init()
    }

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (originalDelegate?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let originalDelegate, originalDelegate.responds(to: aSelector) {
            return originalDelegate
        }
        return super.forwardingTarget(for: aSelector)
    }

    @MainActor
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        controller?.handleMainWindowShouldClose(sender) ?? originalDelegate?.windowShouldClose?(sender) ?? true
    }

    @MainActor
    func windowWillClose(_ notification: Notification) {
        if let controller {
            controller.handleMainWindowWillClose(notification)
        } else {
            originalDelegate?.windowWillClose?(notification)
        }
    }
}

/// Non-modal floating `NSPanel` for Workflow Quick Start / Run details.
final class WorkflowDetailPanel: NSPanel {
    var onCancelClose: (@MainActor () -> Void)?

    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        false
    }

    override func cancelOperation(_ sender: Any?) {
        guard attachedSheet == nil else {
            super.cancelOperation(sender)
            return
        }
        onCancelClose?()
    }
}

/// Reactive environment wrapper so toggling `state.isVisible` or
/// `state.scenePhase` updates hosted SwiftUI views (`AgentWorkflowRunView` /
/// `AgentWorkflowStartView`) without rebuilding the panel's view hierarchy or
/// losing in-progress drafts.
@MainActor
private struct WorkflowDetailPanelHostView: View {
    let state: WorkflowDetailPanelState
    let content: AnyView

    var body: some View {
        content
            .environment(\.isWorkflowWorkspaceVisible, state.isVisible)
            .environment(\.scenePhase, state.scenePhase)
    }
}

/// Captures the hosting `NSWindow` and forwards its SwiftUI `ScenePhase` into
/// `WorkflowDetailPanelController`.
struct WorkflowDetailWindowAnchor: View {
    let controller: WorkflowDetailPanelController
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        AnchorRepresentable(controller: controller)
            .onChange(of: scenePhase, initial: true) { _, newPhase in
                controller.updateScenePhase(newPhase)
            }
    }

    private struct AnchorRepresentable: NSViewRepresentable {
        let controller: WorkflowDetailPanelController

        func makeNSView(context _: Context) -> Anchor {
            let view = Anchor()
            view.controller = controller
            return view
        }

        func updateNSView(_ view: Anchor, context _: Context) {
            view.controller = controller
            controller.attach(to: view.window)
        }

        final class Anchor: NSView {
            weak var controller: WorkflowDetailPanelController?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                controller?.attach(to: window)
            }

            override func hitTest(_: NSPoint) -> NSView? {
                nil
            }
        }
    }
}
