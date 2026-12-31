import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCommon
import SwiftUI

@MainActor
struct RoomReorderableRows<Session: Identifiable, Row: View>: View {
    @Environment(\.colorSchemeContrast) private var contrast
    let sessions: [Session]
    let sessionName: KeyPath<Session, String>
    let selection: (Session) -> SidebarRoomSelection
    let roomID: (Session) -> UUID?
    let onMove: (String, RoomDropTarget) -> Void
    let rowBackground: (Session) -> Color?
    var isSelected: (Session) -> Bool = { _ in false }
    var usesNativeHighlight = false
    var onDetach: ((Session, CGPoint?) -> Void)? = nil
    var canReorder: (Session) -> Bool = { _ in true }
    @ViewBuilder let row: (Session) -> Row

    @State private var rowFrameCache = SidebarFrameCache()
    @State private var dragSource: String?
    @State private var dropTarget: RoomDropTarget?

    private var sessionNames: [String] {
        sessions.filter(canReorder).map { $0[keyPath: sessionName] }
    }

    var body: some View {
        ForEach(sessions) { session in
            let name = session[keyPath: sessionName]
            let selected = isSelected(session)
            HStack(spacing: 4) {
                row(session)
                    .accessibilityIdentifier("session-row-\(name)")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(dragSource == name ? 0.55 : 1)
                    .ctrlxAnimation(.snappy, value: dragSource == name, skipWhenReduced: true)
                    .background {
                        if let onDetach {
                            WindowTabDragSource(windowID: "", label: name, sessionName: name) { point in
                                onDetach(session, point)
                            }
                        }
                    }
                if canReorder(session) {
                    dragHandle(for: name)
                }
            }
            .overlay(alignment: .leading) {
                if selected, !usesNativeHighlight {
                    Capsule()
                        .fill(Color.accentColor.opacity(contrast == .increased ? 1 : 0.85))
                        .frame(width: 3, height: 18)
                        .padding(.leading, -7)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .background(
                usesNativeHighlight ? Color.clear : (rowBackground(session) ?? .clear),
                in: RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
            )
            .background(
                SidebarSelectionBackground(
                    room: selection(session),
                    roomID: roomID(session),
                    suppressNativeHighlight: !usesNativeHighlight
                )
                .accessibilityHidden(true)
            )
            .listRowBackground(usesNativeHighlight ? nil : Color.clear)
            .overlay(alignment: dropTarget?.insertAfter == true ? .bottom : .top) {
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(height: 2)
                    .opacity(dropTarget?.sessionName == name ? 1 : 0)
                    .ctrlxAnimation(.snappy, value: dropTarget?.sessionName == name, skipWhenReduced: true)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                if rowFrameCache.frames[name] != frame {
                    rowFrameCache.frames[name] = frame
                }
            }
            .onDisappear {
                rowFrameCache.frames.removeValue(forKey: name)
                if dragSource == name {
                    clearDrag()
                }
            }
            .tag(selection(session))
        }
    }

    private func dragHandle(for name: String) -> some View {
        RoomReorderHandle(
            isDragging: dragSource == name,
            onChanged: { location in
                if dragSource != name {
                    dragSource = name
                }
                let target = target(for: name, at: location)
                if dropTarget != target {
                    dropTarget = target
                }
            },
            onEnded: { location in
                defer { clearDrag() }
                guard let target = target(for: name, at: location) else { return }
                onMove(name, target)
            },
            onCancelled: clearDrag
        )
        .accessibilityElement()
        .accessibilityLabel("Reorder \(name)")
        .accessibilityHint("Drag within this room group")
        .accessibilityAction(named: "Move Up") { move(name, by: -1) }
        .accessibilityAction(named: "Move Down") { move(name, by: 1) }
        .help("Drag to reorder rooms")
    }

    private func target(for source: String, at location: CGPoint) -> RoomDropTarget? {
        RoomDropTarget.resolve(at: location, sessionNames: sessionNames, rowFrames: rowFrameCache.frames, excluding: source)
    }

    private func move(_ name: String, by offset: Int) {
        let names = sessionNames
        guard let index = names.firstIndex(of: name), names.indices.contains(index + offset) else { return }
        onMove(name, RoomDropTarget(sessionName: names[index + offset], insertAfter: offset > 0))
    }

    private func clearDrag() {
        dragSource = nil
        dropTarget = nil
    }
}
