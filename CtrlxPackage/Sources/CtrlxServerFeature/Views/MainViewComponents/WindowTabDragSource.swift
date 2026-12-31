import CtrlxServerCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Keep SwiftUI's click, rename and context-menu handling; take over only an actual drag.
/// AppKit supplies the end position on macOS 15 as well as newer releases.
struct WindowTabDragSource: NSViewRepresentable {
    let tab: TabDragPayload
    let label: String
    let sessionName: String?
    let explicitDrag: WorkbenchTabDrag?
    let allowsDetach: Bool
    let detach: (CGPoint) -> Void
    @Environment(\.workbenchTabContext) private var tabContext

    init(
        windowID: String,
        label: String,
        sessionName: String? = nil,
        explicitDrag: WorkbenchTabDrag? = nil,
        allowsDetach: Bool = true,
        detach: @escaping (CGPoint) -> Void
    ) {
        self.init(
            tab: .window(windowID),
            label: label,
            sessionName: sessionName,
            explicitDrag: explicitDrag,
            allowsDetach: allowsDetach,
            detach: detach
        )
    }

    init(
        tab: TabDragPayload,
        label: String,
        sessionName: String? = nil,
        explicitDrag: WorkbenchTabDrag? = nil,
        allowsDetach: Bool = true,
        detach: @escaping (CGPoint) -> Void
    ) {
        self.tab = tab
        self.label = label
        self.sessionName = sessionName
        self.explicitDrag = explicitDrag
        self.allowsDetach = allowsDetach
        self.detach = detach
    }

    func makeNSView(context: Context) -> DragView {
        DragView()
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.tab = tab
        view.label = label
        view.sessionName = sessionName
        view.explicitDrag = explicitDrag
        view.allowsDetach = allowsDetach
        view.dragContext = tabContext
        view.detach = detach
    }

    static func dismantleNSView(_ view: DragView, coordinator: ()) {
        view.stopMonitoring()
    }

    static func containsDragOrigin(_ point: CGPoint, bounds: CGRect, visibleRect: CGRect) -> Bool {
        // A SwiftUI hosting ancestor can expose a visibleRect larger than this tab.
        bounds.intersection(visibleRect).contains(point)
    }

    static func shouldDetach(
        operation: NSDragOperation,
        cancelled: Bool,
        mouseReleased: Bool,
        point: CGPoint,
        tabStripFrame: CGRect
    ) -> Bool {
        operation.isEmpty && !cancelled && mouseReleased && !tabStripFrame.insetBy(dx: -24, dy: -24).contains(point)
    }

    static func tabStripFrame(tabFrame: CGRect, windowFrame: CGRect, isSession: Bool = false) -> CGRect {
        if isSession {
            return windowFrame
        }
        // Horizontal movement within the window remains tab reordering, even over an empty slot.
        return CGRect(x: windowFrame.minX, y: tabFrame.minY, width: windowFrame.width, height: tabFrame.height)
    }

    /// Keep self-contained so standalone AppKit drag tests can compile this file directly.
    static let maxTabPreviewTextWidth: CGFloat = 140

    static func dragPreviewTextRect(for size: CGSize, lineHeight: CGFloat) -> CGRect {
        let leading = min(8, size.width / 4)
        let trailing = min(4, size.width / 6)
        let availableWidth = max(0, size.width - leading - trailing)
        let width = min(availableWidth, maxTabPreviewTextWidth)
        let height = min(size.height, lineHeight)
        let y = max(0, floor((size.height - height) / 2))
        return CGRect(x: leading, y: y, width: width, height: height)
    }

    static func dragPreview(label: String, size: CGSize, truncatesTail: Bool) -> NSImage {
        guard size.width > 0, size.height > 0 else {
            return NSImage(size: size)
        }
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let background = CGRect(origin: .zero, size: size)
        if !truncatesTail {
            return NSImage(size: size, flipped: false) { _ in
                let path = NSBezierPath(roundedRect: background.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
                NSColor.windowBackgroundColor.setFill()
                path.fill()
                NSColor.separatorColor.setStroke()
                path.lineWidth = 1
                path.stroke()
                (label as NSString).draw(at: NSPoint(x: 8, y: 5), withAttributes: [
                    .font: font,
                    .foregroundColor: NSColor.labelColor,
                ])
                return true
            }
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ]
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let textRect = dragPreviewTextRect(for: size, lineHeight: lineHeight)
        return NSImage(size: size, flipped: true) { _ in
            let path = NSBezierPath(roundedRect: background.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
            NSColor.windowBackgroundColor.setFill()
            path.fill()
            NSColor.separatorColor.setStroke()
            path.lineWidth = 1
            path.stroke()
            (label as NSString).draw(
                with: textRect,
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: attributes,
                context: nil
            )
            return true
        }
    }

    static func screenPoint(for event: NSEvent) -> CGPoint {
        let point = event.locationInWindow
        // Windowless mouse events already carry screen coordinates.
        return event.window?.convertPoint(toScreen: point) ?? point
    }

    final class DragView: NSView, NSDraggingSource {
        var tab = TabDragPayload.window("")
        var label = ""
        var sessionName: String?
        var explicitDrag: WorkbenchTabDrag?
        var allowsDetach = true
        var dragContext: WorkbenchTabContext?
        private(set) weak static var activeTab: DragView?
        private(set) var roomDrag: SidebarTabDrag?
        private(set) var workbenchDrag: WorkbenchTabDrag?
        weak var sidebar: SidebarAgentTabDrop.DropView?
        var detach: ((CGPoint) -> Void)?
        private var monitor: Any?
        private var mouseDown: NSEvent?
        private var dragSession: NSDraggingSession?
        private var tabStripFrame = CGRect.zero
        private var cancelled = false
        private var mouseReleasePoint: CGPoint?

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] event in
                let consumed = MainActor.assumeIsolated {
                    guard let self else { return false }
                    return self.handle(event) == nil
                }
                return consumed ? nil : event
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
            monitor = nil
            mouseDown = nil
        }

        isolated deinit { stopMonitoring() }

        private func handle(_ event: NSEvent) -> NSEvent? {
            if event.type == .keyDown, event.keyCode == 53 {
                cancelled = true
                mouseDown = nil
                dragSession?.animatesToStartingPositionsOnCancelOrFail = true
                return event
            }
            if dragSession != nil {
                // AppKit can finish the drag after a later mouse-move event has arrived.
                if event.type == .leftMouseUp {
                    mouseReleasePoint = WindowTabDragSource.screenPoint(for: event)
                }
                return event
            }
            switch event.type {
            case .leftMouseDown:
                guard
                    event.window === window, !isHiddenOrHasHiddenAncestor,
                    WindowTabDragSource.containsDragOrigin(
                        convert(event.locationInWindow, from: nil), bounds: bounds, visibleRect: visibleRect
                    ),
                    !event.modifierFlags.contains(.control) else { return event }
                mouseDown = event
                cancelled = false
            case .leftMouseUp:
                mouseDown = nil
            case .leftMouseDragged:
                guard let start = mouseDown, let window, event.window === window else { return event }
                guard
                    hypot(
                        event.locationInWindow.x - start.locationInWindow.x,
                        event.locationInWindow.y - start.locationInWindow.y
                    ) >= 5 else { return event }
                mouseDown = nil
                beginDrag(event)
                return nil
            default: break
            }
            return event
        }

        private func beginDrag(_ event: NSEvent) {
            guard let window else { return }
            mouseReleasePoint = nil
            let item = NSPasteboardItem()
            do {
                if let sessionName {
                    item.setString(sessionName, forType: .init("com.jicezeng.ctrlx.session-window"))
                } else {
                    let data = try JSONEncoder().encode(tab)
                    item.setData(data, forType: NSPasteboard.PasteboardType(UTType.ctrlxTabDrag.identifier))
                    let drag = explicitDrag ?? dragContext?.drag(tab)
                    if let drag {
                        try item.setData(JSONEncoder().encode(drag), forType: NSPasteboard.PasteboardType(UTType.ctrlxWorkbenchTab.identifier))
                    }
                    beginTabDrag(drag)
                }
            } catch {
                assertionFailure("Cannot encode a workbench tab: \(error)")
                return
            }
            let preview = WindowTabDragSource.dragPreview(
                label: label,
                size: bounds.size,
                truncatesTail: sessionName == nil
            )
            let draggingItem = NSDraggingItem(pasteboardWriter: item)
            draggingItem.setDraggingFrame(bounds, contents: preview)
            tabStripFrame = WindowTabDragSource.tabStripFrame(
                tabFrame: window.convertToScreen(convert(bounds, to: nil)), windowFrame: window.frame, isSession: sessionName != nil
            )
            dragSession = beginDraggingSession(with: [draggingItem], event: event, source: self)
            // Start with spring-back enabled; dynamically disable while outside
            // the tab strip for detachable drags so detaching never flies back.
            dragSession?.animatesToStartingPositionsOnCancelOrFail = true
        }

        func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
            let canDetachHere = allowsDetach
                && detach != nil
                && !cancelled
                && sidebar?.containsScreenPoint(screenPoint) != true
                && WindowTabDragSource.shouldDetach(
                    operation: [],
                    cancelled: false,
                    mouseReleased: true,
                    point: screenPoint,
                    tabStripFrame: tabStripFrame
                )
            session.animatesToStartingPositionsOnCancelOrFail = !canDetachHere
        }

        func beginTabDrag(_ drag: WorkbenchTabDrag?) {
            workbenchDrag = drag
            if explicitDrag == nil, let drag, let options = dragContext?.roomMoveOptions(drag) {
                roomDrag = SidebarTabDrag(drag: drag, options: options)
            } else {
                roomDrag = nil
            }
            Self.activeTab = self
            WorkbenchTabDrag.active = (tab, drag)
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            guard context == .withinApplication else { return [] }
            return sessionName == nil ? [.move, .copy] : .move
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            dragSession = nil
            let mouseUp = NSApp.currentEvent.flatMap { $0.type == .leftMouseUp ? WindowTabDragSource.screenPoint(for: $0) : nil }
            let release = mouseReleasePoint ?? mouseUp
            finishDrag(at: release ?? screenPoint, operation: operation, mouseReleased: release != nil)
        }

        func finishDrag(at release: CGPoint, operation: NSDragOperation, mouseReleased: Bool) {
            if Self.activeTab === self {
                Self.activeTab = nil
                WorkbenchTabDrag.active = nil
                roomDrag = nil
                workbenchDrag = nil
                let overSidebar = sidebar?.containsScreenPoint(release) == true
                sidebar?.clear()
                sidebar = nil
                // AppKit also reports an empty operation for a forbidden sidebar drop.
                if overSidebar {
                    return
                }
            }
            if
                allowsDetach,
                WindowTabDragSource.shouldDetach(
                    operation: operation,
                    cancelled: cancelled,
                    mouseReleased: mouseReleased,
                    point: release,
                    tabStripFrame: tabStripFrame
                ) {
                detach?(release)
            }
        }
    }
}
