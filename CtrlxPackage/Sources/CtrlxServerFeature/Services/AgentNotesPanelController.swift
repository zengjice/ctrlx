import CtrlxServerCore
import AppKit
import CtrlxCommon
import SwiftUI

@MainActor
final class AgentNotesPanelController: NSObject, NSWindowDelegate {
    private struct ShowRequest {
        let scope: RoomNoteScope
        let access: RoomNotesAccess
        let title: String
        let newNote: Bool
        let toggle: Bool
        let shortcuts: MacKeyboardShortcuts?
        let terminalSender: RoomNoteTerminalSender?
    }

    private let makePanel: (NSRect) -> NSPanel
    private(set) var window: NSPanel?
    private var closeRequest: ((Bool) async -> Bool)?
    private var presentationRequest: (@MainActor (RoomNotesView.PresentationAction) async -> RoomNotesView.PresentationOutcome)?
    private var pendingAction: RoomNotesView.PresentationAction?
    private var scope: RoomNoteScope?
    private weak var parentWindow: NSWindow?
    private weak var returnResponder: NSResponder?
    private var discarding = false
    private var discardedPanelWasKey = false
    private var isTransitioning = false
    private var queuedShow: ShowRequest?
    private var pendingDismiss = false

    init(makePanel: ((NSRect) -> NSPanel)? = nil) {
        self.makePanel = makePanel ?? { frame in
            NotesPanel(contentRect: frame, styleMask: FloatingUtilityPanelStyle.styleMask, backing: .buffered, defer: false)
        }
        super.init()
    }

    func attach(to window: NSWindow?) {
        if let window {
            parentWindow = window
        }
    }

    func show(
        scope: RoomNoteScope,
        access: RoomNotesAccess,
        title: String,
        newNote: Bool,
        toggle: Bool = false,
        shortcuts: MacKeyboardShortcuts? = nil,
        terminalSender: RoomNoteTerminalSender? = nil
    ) async {
        let request = ShowRequest(
            scope: scope,
            access: access,
            title: title,
            newNote: newNote,
            toggle: toggle,
            shortcuts: shortcuts,
            terminalSender: terminalSender
        )
        if isTransitioning {
            // Serialize cross-room switches while an existing draft save is in flight:
            // keep only the latest target without firing a second overlapping closeRequest.
            queuedShow = request
            pendingDismiss = false
            return
        }
        await drainTransitions(initial: request)
    }

    func dismiss() {
        if isTransitioning {
            queuedShow = nil
            pendingDismiss = true
            return
        }
        Task { await drainTransitions(initial: nil, dismissFirst: true) }
    }

    private func drainTransitions(initial: ShowRequest?, dismissFirst: Bool = false) async {
        isTransitioning = true
        defer { isTransitioning = false }

        if let initial {
            queuedShow = initial
        }
        if dismissFirst {
            pendingDismiss = true
        }

        while true {
            if pendingDismiss {
                pendingDismiss = false
                if window != nil {
                    guard await performDismiss() else {
                        queuedShow = nil
                        pendingDismiss = false
                        return
                    }
                    // Duplicate dismiss() requests queued while closing this panel are now satisfied.
                    if window == nil, queuedShow == nil {
                        pendingDismiss = false
                    }
                }
                continue
            }
            guard let request = takeQueuedShow() else {
                return
            }
            guard await performShow(request) else {
                // Save failed on the current panel; preserve its draft and drop pending switches.
                queuedShow = nil
                pendingDismiss = false
                return
            }
        }
    }

    private func takeQueuedShow() -> ShowRequest? {
        let next = queuedShow
        queuedShow = nil
        return next
    }

    private func performShow(_ request: ShowRequest) async -> Bool {
        guard
            let parent = window?.parent ?? parentWindow,
            parent.isKeyWindow || window?.isKeyWindow == true,
            parent.attachedSheet == nil, window?.attachedSheet == nil else { return true }
        if let panel = window, scope == request.scope, !discarding {
            if parent.isKeyWindow {
                returnResponder = parent.firstResponder
            }
            let action: RoomNotesView.PresentationAction = request.newNote ? .newNote : request.toggle && panel.isVisible ? .toggleList : .showList
            if let presentationRequest {
                switch await presentationRequest(action) {
                case .failed:
                    if window === panel, parent.isKeyWindow || panel.isKeyWindow {
                        display(panel)
                    }
                    return false
                case .hidden:
                    return true
                case .show:
                    guard
                        window === panel,
                        queuedShow == nil, !pendingDismiss,
                        parent.isKeyWindow || panel.isKeyWindow else { return true }
                }
            } else {
                pendingAction = action
            }
            display(panel)
            return true
        }
        var restoredFocusAfterSave = false
        if let old = window {
            discarding = true
            discardedPanelWasKey = false
            if await closeRequest?(false) == false, window === old {
                discarding = false
                discardedPanelWasKey = false
                if parent.isKeyWindow || old.isKeyWindow {
                    display(old)
                }
                return false
            }
            // Re-check live focus after the async save completes so switching away
            // during a slow save cannot steal focus back when the new panel opens.
            restoredFocusAfterSave = (window === old && old.isKeyWindow) || discardedPanelWasKey
            dispose(old)
            discarding = false
            discardedPanelWasKey = false
            // If a newer room request or dismiss arrived while saving the previous panel,
            // skip constructing the superseded intermediate panel.
            if queuedShow != nil || pendingDismiss {
                return true
            }
        }
        guard parent.isKeyWindow || restoredFocusAfterSave, parent.attachedSheet == nil else { return true }
        let visible = parent.screen?.visibleFrame ?? parent.frame
        let defaultWidth = min(max(620, min(880, parent.frame.width - 32)), max(520, visible.width - 24))
        let defaultHeight = min(max(480, min(600, parent.frame.height - 80)), max(400, visible.height - 32))
        let panel = makePanel(.init(x: 0, y: 0, width: defaultWidth, height: defaultHeight))
        panel.minSize = NSSize(width: 520, height: 400)
        FloatingUtilityPanelStyle.configure(panel, parent: parent, accessibilityIdentifier: "agent-notes-panel")
        panel.delegate = self
        panel.contentView = FloatingUtilityPanelStyle.makeContentView(rootView: RoomNotesView(
            access: request.access, title: request.title, newNote: request.newNote,
            terminalSender: request.terminalSender,
            registerClose: { [weak self, weak panel] handler in
                guard let self, self.window === panel else { return }
                self.closeRequest = handler
            },
            registerPresentation: { [weak self, weak panel] handler in
                guard let self, let panel, self.window === panel else { return }
                self.presentationRequest = handler
                if let action = self.pendingAction {
                    self.pendingAction = nil
                    Task { _ = await handler(action) }
                }
            },
            close: { [weak self, weak panel] in self?.close(panel) }
        ).environment(\.macKeyboardShortcuts, request.shortcuts))
        panel.setFrameOrigin(.init(
            x: min(max(parent.frame.midX - panel.frame.width / 2, visible.minX + 12), visible.maxX - panel.frame.width - 12),
            y: max(visible.minY + 16, min(parent.frame.midY - panel.frame.height / 2, visible.maxY - panel.frame.height - 16))
        ))
        window = panel
        scope = request.scope
        parentWindow = parent
        if parent.isKeyWindow {
            returnResponder = parent.firstResponder
        }
        display(panel)
        return true
    }

    private func performDismiss() async -> Bool {
        discarding = true
        if let closeRequest, let old = window {
            if await closeRequest(false) == false, window === old {
                discarding = false
                if parentWindow?.isKeyWindow == true || old.isKeyWindow {
                    display(old)
                }
                return false
            }
            dispose(old)
            discarding = false
            return true
        }
        dispose(window)
        discarding = false
        return true
    }

    func windowShouldClose(_: NSWindow) -> Bool {
        if let closeRequest {
            Task { _ = await closeRequest(true) }
        } else {
            close(window)
        }
        return false
    }

    private func close(_ panel: NSPanel?) {
        guard let panel, window === panel else { return }
        let parent = panel.parent ?? parentWindow
        let restoreFocus = panel.isKeyWindow
        parent?.removeChildWindow(panel)
        if discarding {
            discardedPanelWasKey = restoreFocus
            dispose(panel)
        } else {
            panel.orderOut(nil)
        }
        discarding = false
        if restoreFocus {
            parent?.makeKeyAndOrderFront(nil)
            if let view = returnResponder as? NSView, view.window === parent {
                parent?.makeFirstResponder(view)
            }
        }
    }

    private func display(_ panel: NSPanel) {
        panel.appearance = parentWindow?.effectiveAppearance
        if let parentWindow, panel.parent == nil {
            parentWindow.addChildWindow(panel, ordered: .above)
        }
        panel.makeKeyAndOrderFront(nil)
    }

    private func dispose(_ panel: NSPanel?) {
        guard let panel, window === panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.close()
        window = nil
        closeRequest = nil
        presentationRequest = nil
        pendingAction = nil
        scope = nil
    }
}

struct AgentNotesWindowAnchor: NSViewRepresentable {
    let controller: AgentNotesPanelController

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.controller = controller
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) {
        view.controller = controller
        controller.attach(to: view.window)
    }

    final class Anchor: NSView {
        weak var controller: AgentNotesPanelController?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            controller?.attach(to: window)
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }
    }
}

final private class NotesPanel: NSPanel {
    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        false
    }
}
