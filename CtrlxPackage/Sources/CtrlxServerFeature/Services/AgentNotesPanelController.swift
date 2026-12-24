import AppKit
import CtrlxCommon
import SwiftUI

@MainActor
final class AgentNotesPanelController: NSObject, NSWindowDelegate {
    private let makePanel: (NSRect) -> NSPanel
    private(set) var window: NSPanel?
    private var closeRequest: ((Bool) async -> Bool)?
    private var presentationRequest: (@MainActor (RoomNotesView.PresentationAction) async -> Bool)?
    private var pendingAction: RoomNotesView.PresentationAction?
    private var scope: RoomNoteScope?
    private weak var parentWindow: NSWindow?
    private weak var returnResponder: NSResponder?
    private var discarding = false
    private var presentationID = UUID()

    init(makePanel: ((NSRect) -> NSPanel)? = nil) {
        self.makePanel = makePanel ?? { frame in
            NotesPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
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
        let requestID = UUID()
        presentationID = requestID
        guard
            let parent = window?.parent ?? parentWindow,
            parent.isKeyWindow || window?.isKeyWindow == true,
            parent.attachedSheet == nil, window?.attachedSheet == nil else { return }
        if let panel = window, self.scope == scope, !discarding {
            if parent.isKeyWindow {
                returnResponder = parent.firstResponder
            }
            let action: RoomNotesView.PresentationAction = newNote ? .newNote : toggle && panel.isVisible ? .toggleList : .showList
            if let presentationRequest {
                let shouldShow = await presentationRequest(action)
                guard
                    presentationID == requestID, window === panel, shouldShow,
                    parent.isKeyWindow || panel.isKeyWindow else { return }
            } else {
                pendingAction = action
            }
            display(panel)
            return
        }
        if let old = window {
            discarding = true
            if await closeRequest?(false) == false, window === old {
                discarding = false
                if parent.isKeyWindow || old.isKeyWindow {
                    display(old)
                }
                return
            }
            dispose(old)
            discarding = false
        }
        guard presentationID == requestID, parent.isKeyWindow else { return }
        let visible = parent.screen?.visibleFrame ?? parent.frame
        let defaultWidth = min(max(620, min(880, parent.frame.width - 32)), max(520, visible.width - 24))
        let defaultHeight = min(max(480, min(600, parent.frame.height - 80)), max(400, visible.height - 32))
        let panel = makePanel(.init(x: 0, y: 0, width: defaultWidth, height: defaultHeight))
        panel.minSize = NSSize(width: 520, height: 400)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = true
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.appearance = parent.effectiveAppearance
        panel.delegate = self
        panel.setAccessibilityIdentifier("agent-notes-panel")
        panel.contentView = NSHostingView(rootView: RoomNotesView(
            access: access, title: title, newNote: newNote,
            terminalSender: terminalSender,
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
        ).environment(\.macKeyboardShortcuts, shortcuts))
        panel.setFrameOrigin(.init(
            x: min(max(parent.frame.midX - panel.frame.width / 2, visible.minX + 12), visible.maxX - panel.frame.width - 12),
            y: max(visible.minY + 16, min(parent.frame.midY - panel.frame.height / 2, visible.maxY - panel.frame.height - 16))
        ))
        window = panel
        self.scope = scope
        parentWindow = parent
        returnResponder = parent.firstResponder
        display(panel)
    }

    func dismiss() {
        presentationID = UUID()
        discarding = true
        if let closeRequest {
            Task {
                if await closeRequest(false) == false {
                    discarding = false
                    if let window, parentWindow?.isKeyWindow == true || window.isKeyWindow {
                        display(window)
                    }
                }
            }
        } else {
            dispose(window)
            discarding = false
        }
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
