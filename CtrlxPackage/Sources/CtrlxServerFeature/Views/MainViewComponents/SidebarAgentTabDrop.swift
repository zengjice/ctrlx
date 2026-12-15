import AppKit
import CtrlxCommon
import SwiftUI
import UniformTypeIdentifiers

/// Keep the identities from mouse-down local to the AppKit drag. A later
/// catalog must not retarget a drop to a replacement with the same name.
struct SidebarTabDrag {
    let drag: WorkbenchTabDrag
    let options: AgentTabMoveOptions

    func accepts(_ room: SidebarRoomSelection, id: UUID) -> Bool {
        guard id != options.source.sessionID else { return false }
        switch room {
        case let .local(name):
            return drag.hostID == nil && options.rooms.contains { $0.id == id && $0.name == name }
        case let .remote(pairID, name):
            return drag.hostID == pairID && options.rooms.contains { $0.id == id && $0.name == name }
        }
    }

    func isCurrent(_ current: AgentTabMoveOptions?, roomID: UUID?) -> Bool {
        guard
            let current, current.hostID == options.hostID, current.source == options.source,
            current.paneID == options.paneID else { return false }
        guard let roomID else { return true }
        guard roomID != options.source.sessionID, let room = options.rooms.first(where: { $0.id == roomID }) else { return false }
        return current.rooms.contains { $0.id == roomID && $0.name == room.name }
    }
}

/// One destination covers the whole List, including native cell insets and
/// the empty space below the last row. Headers and status rows are off limits.
struct SidebarAgentTabDrop: NSViewRepresentable {
    let currentOptions: (WorkbenchTabDrag) -> AgentTabMoveOptions?
    let move: (AgentTabMoveOptions, String?, UUID?) -> Void

    func makeNSView(context: Context) -> DropView {
        let view = DropView()
        view.registerForDraggedTypes([.init(UTType.ctrlxWorkbenchTab.identifier)])
        return view
    }

    func updateNSView(_ view: DropView, context: Context) {
        view.destination = self
    }

    final class DropView: NSView {
        var destination: SidebarAgentTabDrop?
        private weak var table: NSTableView?
        private var highlight: Highlight? {
            didSet {
                if oldValue != highlight {
                    needsDisplay = true
                }
            }
        }

        struct Highlight: Equatable {
            let frame: CGRect
            let roomID: UUID?
            let allowed: Bool
        }

        override var isFlipped: Bool {
            true
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard WindowTabDragSource.DragView.activeTab != nil else { return nil }
            return super.hitTest(point)
        }

        func containsScreenPoint(_ point: CGPoint) -> Bool {
            guard let window else { return false }
            return bounds.intersection(visibleRect).contains(convert(window.convertPoint(fromScreen: point), from: nil))
        }

        private func marker(in view: NSView) -> SidebarSelectionBackgroundView? {
            if let row = view as? SidebarSelectionBackgroundView {
                return row
            }
            for child in view.subviews {
                if let row = marker(in: child) {
                    return row
                }
            }
            return nil
        }

        private func target(at point: CGPoint, source: SidebarTabDrag?) -> Highlight? {
            guard
                let table, table.window === window,
                table.numberOfRows > 0, bounds.contains(point) else { return nil }
            let y = table.convert(point, from: self).y
            let index = table.row(at: CGPoint(x: table.bounds.midX, y: y))
            if index < 0 {
                let bottom = table.rect(ofRow: table.numberOfRows - 1).maxY
                guard y >= bottom, source != nil else { return nil }
                let top = convert(CGPoint(x: 0, y: bottom), from: table).y
                return Highlight(frame: CGRect(x: 0, y: top, width: bounds.width, height: bounds.maxY - top), roomID: nil, allowed: true)
            }
            guard
                let view = table.rowView(atRow: index, makeIfNecessary: false),
                let marker = marker(in: view), let room = marker.room else { return nil }
            let frame = convert(table.rect(ofRow: index), from: table)
            let allowed = marker.roomID.map { source?.accepts(room, id: $0) == true } ?? false
            return Highlight(frame: frame, roomID: marker.roomID, allowed: allowed)
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            draggingUpdated(sender)
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
            guard let source = sender.draggingSource as? WindowTabDragSource.DragView else { return [] }
            return updateTarget(at: convert(sender.draggingLocation, from: nil), source: source)
        }

        override func wantsPeriodicDraggingUpdates() -> Bool {
            true
        }

        func updateTarget(at point: CGPoint, source: WindowTabDragSource.DragView) -> NSDragOperation {
            source.sidebar = self
            // The first screen can contain only Host status rows. Resolve the List
            // independently of lazy Room cells and cache it for this drag.
            if table?.window !== window {
                table = ListScrollViewLocator.find(near: self)?.documentView as? NSTableView
            }
            if source.roomDrag != nil, let table, bounds.contains(point) {
                let y = table.convert(point, from: self).y
                table.scrollToVisible(CGRect(x: table.bounds.midX, y: y - 16, width: 1, height: 32))
            }
            highlight = target(at: point, source: source.roomDrag)
            return highlight?.allowed == true ? .move : []
        }

        override func draggingExited(_ sender: (any NSDraggingInfo)?) {
            clear()
        }

        func clear() {
            table = nil
            highlight = nil
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            guard let source = sender.draggingSource as? WindowTabDragSource.DragView else { return false }
            return performDrop(at: convert(sender.draggingLocation, from: nil), source: source)
        }

        func performDrop(at point: CGPoint, source: WindowTabDragSource.DragView) -> Bool {
            defer { clear() }
            guard
                WindowTabDragSource.DragView.activeTab === source,
                let destination, let drag = source.roomDrag,
                let target = target(at: point, source: drag),
                target.allowed, highlight?.allowed == true, target.roomID == highlight?.roomID,
                drag.isCurrent(destination.currentOptions(drag.drag), roomID: target.roomID) else { return false }
            destination.move(drag.options, drag.drag.hostID, target.roomID)
            return true
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let highlight else { return }
            let color = highlight.allowed ? NSColor.controlAccentColor : NSColor.systemRed
            let rect = highlight.frame.insetBy(dx: 6, dy: 2)
            let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
            let newRoom = highlight.allowed && highlight.roomID == nil
            if newRoom {
                path.setLineDash([5, 4], count: 2, phase: 0)
            }
            color.withAlphaComponent(newRoom ? 0.06 : 0.12).setFill()
            path.fill()
            color.setStroke()
            path.lineWidth = 1.5
            path.stroke()
            if !highlight.allowed {
                let icon = NSImage(systemSymbolName: Symbols.minusCircleFill.rawValue, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(paletteColors: [.white, .systemRed]))
                icon?.draw(in: CGRect(x: rect.maxX - 34, y: rect.midY - 10, width: 20, height: 20))
            } else if highlight.roomID == nil, rect.height >= 24 {
                let text = "Move to New Room…" as NSString
                let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.labelColor]
                let size = text.size(withAttributes: attributes)
                text.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
            }
        }
    }
}
