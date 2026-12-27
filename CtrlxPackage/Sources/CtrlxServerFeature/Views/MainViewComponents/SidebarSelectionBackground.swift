import AppKit
import SwiftUI

/// Keeps native List selection for navigation and exposes room drop identity
/// to `SidebarAgentTabDrop`. When `suppressNativeHighlight` is false, restores
/// macOS native `.regular` sidebar selection highlighting; when true, leaves
/// selection background transparent so a custom non-background indicator renders.
@MainActor
struct SidebarSelectionBackground: NSViewRepresentable {
    let room: SidebarRoomSelection
    let roomID: UUID?
    var suppressNativeHighlight = true

    func makeNSView(context: Context) -> SidebarSelectionBackgroundView {
        SidebarSelectionBackgroundView()
    }

    func updateNSView(_ view: SidebarSelectionBackgroundView, context: Context) {
        view.room = room
        view.roomID = roomID
        view.suppressesNativeHighlight = suppressNativeHighlight
        view.applyHighlightStyle()
    }
}

@MainActor
final class SidebarSelectionBackgroundView: NSView {
    var room: SidebarRoomSelection?
    var roomID: UUID?
    var suppressesNativeHighlight = true

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        applyHighlightStyle()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyHighlightStyle()
    }

    override func layout() {
        super.layout()
        applyHighlightStyle()
    }

    func suppressNativeHighlight() {
        suppressesNativeHighlight = true
        applyHighlightStyle()
    }

    func applyHighlightStyle() {
        var ancestor = superview
        while let view = ancestor {
            if let table = view as? NSTableView {
                let desired: NSTableView.SelectionHighlightStyle = suppressesNativeHighlight ? .none : .regular
                if table.selectionHighlightStyle != desired {
                    table.selectionHighlightStyle = desired
                }
                return
            }
            ancestor = view.superview
        }
    }
}
