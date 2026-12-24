import AppKit
import CtrlxCommon
import CtrlxNetworking
import SwiftUI

@MainActor
final class ArchivedAgentsPanelController: NSObject, NSWindowDelegate {
    private let makePanel: (NSRect) -> NSPanel
    private(set) var window: NSPanel?
    private var scope: RoomNoteScope?
    private weak var parentWindow: NSWindow?
    private weak var returnResponder: NSResponder?

    init(makePanel: ((NSRect) -> NSPanel)? = nil) {
        self.makePanel = makePanel ?? { frame in
            ArchivedAgentsPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel, .resizable],
                backing: .buffered,
                defer: false
            )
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
        access: ArchivedAgentsAccess,
        title: String,
        isHiddenRoomPreview: Bool = false,
        highlightedEntryID: UUID? = nil,
        onLaunched: @escaping (ArchivedAgentLaunchResult) -> Void
    ) {
        guard
            let parent = window?.parent ?? parentWindow,
            parent.isKeyWindow || window?.isKeyWindow == true,
            parent.attachedSheet == nil, window?.attachedSheet == nil else {
            return
        }

        if let existing = window {
            dispose(existing)
        }

        let visible = parent.screen?.visibleFrame ?? parent.frame
        let defaultWidth = min(max(580, min(780, parent.frame.width - 32)), max(520, visible.width - 24))
        let defaultHeight = min(max(480, min(620, parent.frame.height - 80)), max(420, visible.height - 32))
        let panel = makePanel(.init(x: 0, y: 0, width: defaultWidth, height: defaultHeight))
        panel.minSize = NSSize(width: 520, height: 420)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = true
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.appearance = parent.effectiveAppearance
        panel.delegate = self
        panel.setAccessibilityIdentifier("archived-agents-panel")
        panel.contentView = NSHostingView(rootView: ArchivedAgentsView(
            access: access,
            title: title,
            isHiddenRoomPreview: isHiddenRoomPreview,
            highlightedEntryID: highlightedEntryID,
            onLaunched: onLaunched,
            close: { [weak self, weak panel] in self?.close(panel) }
        ))
        panel.setFrameOrigin(.init(
            x: min(max(parent.frame.midX - panel.frame.width / 2, visible.minX + 12), visible.maxX - panel.frame.width - 12),
            y: max(visible.minY + 16, min(parent.frame.midY - panel.frame.height / 2, visible.maxY - panel.frame.height - 16))
        ))
        window = panel
        self.scope = scope
        parentWindow = parent
        if parent.isKeyWindow {
            returnResponder = parent.firstResponder
        }
        display(panel)
    }

    func dismiss() {
        close(window)
    }

    func windowShouldClose(_: NSWindow) -> Bool {
        close(window)
        return false
    }

    private func close(_ panel: NSPanel?) {
        guard let panel, window === panel else { return }
        let parent = panel.parent ?? parentWindow
        let restoreFocus = panel.isKeyWindow
        dispose(panel)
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
        scope = nil
    }
}

struct ArchivedAgentsWindowAnchor: NSViewRepresentable {
    let controller: ArchivedAgentsPanelController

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
        weak var controller: ArchivedAgentsPanelController?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            controller?.attach(to: window)
        }

        override func hitTest(_: NSPoint) -> NSView? {
            nil
        }
    }
}

final private class ArchivedAgentsPanel: NSPanel {
    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        false
    }
}
