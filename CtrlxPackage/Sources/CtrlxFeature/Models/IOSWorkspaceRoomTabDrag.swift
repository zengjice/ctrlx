import CoreTransferable
import CtrlxCore
import CtrlxNetworking
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Drag-and-drop payload and pure planner for cross-Host unified `WorkspaceRoom` tabs on iOS.
///
/// Mirrors `IOSRoomTabDrag` / `IOSRoomTabDrop` for `WorkspaceRoomTabStrip` & `WorkspaceRoomTabLayout`,
/// supporting single-tab reordering, whole-group dragging (automatic or manual), and single-displayed-member
/// merging onto automatic resource capsules while blocking device-local private tabs from entering shared layouts.
struct IOSWorkspaceRoomTabDrag: Codable, Equatable, Sendable, Transferable {
    static let contentType = UTType(exportedAs: "com.jicezeng.ctrlx.ios-workspace-room-tab")
    static let processToken = UUID()
    @MainActor static var active: Self?

    let id: UUID
    let roomID: UUID
    let tab: WorkspaceRoomTabID
    var group: [WorkspaceRoomTabID]?
    var manualGroupID: UUID?
    var resourceKind: ResourceTabKind?
    let token: UUID

    init(
        id: UUID = UUID(),
        roomID: UUID,
        tab: WorkspaceRoomTabID,
        group: [WorkspaceRoomTabID]? = nil,
        manualGroupID: UUID? = nil,
        resourceKind: ResourceTabKind? = nil,
        token: UUID = Self.processToken
    ) {
        self.id = id
        self.roomID = roomID
        self.tab = tab
        self.group = group
        self.manualGroupID = manualGroupID
        self.resourceKind = resourceKind
        self.token = token
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: contentType)
    }

    @MainActor
    static func begin(
        roomID: UUID,
        tab: WorkspaceRoomTabID,
        group: [WorkspaceRoomTabID]? = nil,
        manualGroupID: UUID? = nil,
        resourceKind: ResourceTabKind? = nil
    ) -> Self {
        let drag = Self(
            roomID: roomID,
            tab: tab,
            group: group,
            manualGroupID: manualGroupID,
            resourceKind: resourceKind
        )
        active = drag
        return drag
    }

    @MainActor
    static func provider(
        roomID: UUID,
        tab: WorkspaceRoomTabID,
        group: [WorkspaceRoomTabID]? = nil,
        manualGroupID: UUID? = nil,
        resourceKind: ResourceTabKind? = nil
    ) -> NSItemProvider {
        let drag = begin(
            roomID: roomID,
            tab: tab,
            group: group,
            manualGroupID: manualGroupID,
            resourceKind: resourceKind
        )
        let provider = NSItemProvider()
        provider.register(drag)
        return provider
    }
}

@MainActor
struct IOSWorkspaceRoomTabDrop {
    enum Destination: Equatable {
        case row(WorkspaceRoomTabID, group: RoomTabGroup?, members: [WorkspaceRoomTabID]?)
        case groupHeader(group: RoomTabGroup, members: [WorkspaceRoomTabID], mergeTargets: [WorkspaceRoomTabID])
        case end
    }

    enum InsertionKind: Equatable {
        case before
        case after
        case group
    }

    struct Plan: Equatable {
        let edit: WorkspaceRoomTabLayout.Edit
        let insertion: InsertionKind

        var groupsTabs: Bool {
            insertion == .group
        }
    }

    enum Rejection: Error, LocalizedError, Equatable, Sendable {
        case differentRoom
        case unsupported
        case privateTab
        case dropOnHeaderToGroup
        case invalidDrop

        var errorDescription: String? { message }

        var message: String {
            switch self {
            case .differentRoom:
                "Tabs can only be reordered or grouped within the same Room."
            case .unsupported:
                "Update the Room service or Primary Host to sync cross-Host Room tab layouts."
            case .privateTab:
                "Device-local tabs cannot be added to synced Room groups."
            case .dropOnHeaderToGroup:
                "Drop on the group header to add this tab to the group."
            case .invalidDrop:
                "This tab move is no longer valid. Refresh the Room tabs and try again."
            }
        }
    }

    let roomID: UUID
    let strip: WorkspaceRoomTabStrip
    let supportsTabLayout: Bool
    let destination: Destination

    func plan(_ drag: IOSWorkspaceRoomTabDrag, position: CGFloat, height: CGFloat) -> Result<Plan?, Rejection> {
        guard drag.token == IOSWorkspaceRoomTabDrag.processToken else {
            return .failure(.invalidDrop)
        }
        guard drag.roomID == roomID else {
            return .failure(.differentRoom)
        }
        guard supportsTabLayout else {
            return .failure(.unsupported)
        }

        let fraction = height > 0 ? min(max(position / height, 0), 1) : 0.5

        if let groupMembers = drag.group {
            let sharedMembers = groupMembers.filter { !strip.isPrivate($0) }
            guard !sharedMembers.isEmpty else {
                return .failure(.privateTab)
            }
            let movingSet = Set(groupMembers)
            switch destination {
            case .end:
                return .success(.init(
                    edit: .moveGroup(sharedMembers, before: nil, groupID: drag.manualGroupID, resourceKind: drag.resourceKind),
                    insertion: .after
                ))
            case let .row(target, _, members):
                if movingSet.contains(target) || members.map({ !movingSet.isDisjoint(with: $0) }) == true {
                    return .success(nil)
                }
                let anchor = groupInsertionAnchor(forRowContaining: target, after: fraction >= 0.5)
                return .success(.init(
                    edit: .moveGroup(sharedMembers, before: anchor, groupID: drag.manualGroupID, resourceKind: drag.resourceKind),
                    insertion: fraction < 0.5 ? .before : .after
                ))
            case let .groupHeader(_, members, _):
                if !movingSet.isDisjoint(with: members) {
                    return .success(nil)
                }
                guard let first = members.first else { return .failure(.invalidDrop) }
                let anchor = groupInsertionAnchor(forRowContaining: first, after: fraction >= 0.5)
                return .success(.init(
                    edit: .moveGroup(sharedMembers, before: anchor, groupID: drag.manualGroupID, resourceKind: drag.resourceKind),
                    insertion: fraction < 0.5 ? .before : .after
                ))
            }
        }

        // Single-tab drag
        guard !strip.isPrivate(drag.tab) else {
            return .failure(.privateTab)
        }

        switch destination {
        case .end:
            return .success(.init(
                edit: .moveToEnd(drag.tab, after: nil, groupMembership: .leave),
                insertion: .after
            ))

        case let .groupHeader(_, members, mergeTargets):
            if members.contains(drag.tab) {
                return .success(nil)
            }
            if fraction >= 0.25, fraction <= 0.75 {
                guard !mergeTargets.isEmpty else { return .failure(.invalidDrop) }
                guard !mergeTargets.contains(where: { strip.isPrivate($0) }) else {
                    return .failure(.privateTab)
                }
                return .success(.init(
                    edit: .group(drag.tab, with: mergeTargets),
                    insertion: .group
                ))
            }
            if fraction < 0.25 {
                guard let first = members.first else { return .failure(.invalidDrop) }
                return .success(.init(
                    edit: .move(drag.tab, before: first, groupMembership: .leave),
                    insertion: .before
                ))
            }
            guard let first = members.first else { return .failure(.invalidDrop) }
            guard let edit = Self.crossGroupMoveAfterEdit(moving: drag.tab, afterEntryContaining: first, in: strip) else {
                return .success(nil)
            }
            return .success(.init(edit: edit, insertion: .after))

        case let .row(target, group, members):
            if drag.tab == target {
                return .success(nil)
            }
            if let group, let members {
                // Expanded member row inside a group
                guard members.contains(drag.tab) else {
                    return .failure(.dropOnHeaderToGroup)
                }
                let membership: WorkspaceRoomTabLayout.GroupMembership = group.isAutomatic ? .leave : .keep
                if fraction < 0.5 {
                    return .success(.init(
                        edit: .move(drag.tab, before: target, groupMembership: membership),
                        insertion: .before
                    ))
                }
                return .success(.init(
                    edit: .moveToEnd(drag.tab, after: target, groupMembership: membership),
                    insertion: .after
                ))
            }
            // Top-level standalone row
            if fraction >= 0.25, fraction <= 0.75 {
                guard !strip.isPrivate(target) else { return .failure(.privateTab) }
                return .success(.init(
                    edit: .group(drag.tab, with: [target]),
                    insertion: .group
                ))
            }
            if fraction < 0.25 {
                return .success(.init(
                    edit: .move(drag.tab, before: target, groupMembership: .leave),
                    insertion: .before
                ))
            }
            guard let edit = Self.crossGroupMoveAfterEdit(moving: drag.tab, afterEntryContaining: target, in: strip) else {
                return .success(nil)
            }
            return .success(.init(edit: edit, insertion: .after))
        }
    }

    /// Returns the cross-group layout edit placing `tab` immediately after the visible strip entry
    /// containing `target`:
    /// - For a standalone `.tab` target, anchors directly after `target` via `.moveToEnd(after: target)`
    ///   so Agent-to-Agent reorders never touch automatic resource groups or enable `ordersGroups`,
    ///   while manual group members dropped below a preceding row still execute `.leave`.
    /// - For a `.group` capsule target, uses the next visible entry's first non-`tab` member as a
    ///   `.move(before:)` boundary so late-arriving members in `target`'s group never cause `tab`
    ///   to skip later groups.
    /// - Returns `nil` only when `tab` is already a standalone `.tab` immediately after `target`'s entry.
    static func crossGroupMoveAfterEdit(
        moving tab: WorkspaceRoomTabID,
        afterEntryContaining target: WorkspaceRoomTabID,
        in strip: WorkspaceRoomTabStrip
    ) -> WorkspaceRoomTabLayout.Edit? {
        guard let entryIndex = strip.entries.firstIndex(where: { $0.tabs.contains(target) }) else {
            return .moveToEnd(tab, after: target, groupMembership: .leave)
        }
        let nextIndex = entryIndex + 1
        if strip.entries.indices.contains(nextIndex), strip.entries[nextIndex] == .tab(tab) {
            return nil
        }
        if case let .tab(standaloneTarget) = strip.entries[entryIndex] {
            return .moveToEnd(tab, after: standaloneTarget, groupMembership: .leave)
        }
        if strip.entries.indices.contains(nextIndex) {
            if let nextAnchor = strip.entries[nextIndex].tabs.first(where: { $0 != tab }) {
                return .move(tab, before: nextAnchor, groupMembership: .leave)
            }
            let afterNextIndex = nextIndex + 1
            if strip.entries.indices.contains(afterNextIndex), let laterAnchor = strip.entries[afterNextIndex].tabs.first {
                return .move(tab, before: laterAnchor, groupMembership: .leave)
            }
        }
        return .moveToEnd(tab, after: nil, groupMembership: .leave)
    }

    private func groupInsertionAnchor(forRowContaining tab: WorkspaceRoomTabID, after: Bool) -> WorkspaceRoomTabID? {
        Self.insertionAnchor(forRowContaining: tab, after: after, in: strip)
    }

    private static func insertionAnchor(
        forRowContaining tab: WorkspaceRoomTabID,
        after: Bool,
        in strip: WorkspaceRoomTabStrip
    ) -> WorkspaceRoomTabID? {
        guard let entryIndex = strip.entries.firstIndex(where: { $0.tabs.contains(tab) }) else {
            return after ? nil : tab
        }
        if !after {
            return strip.entries[entryIndex].tabs.first
        }
        let nextIndex = entryIndex + 1
        return strip.entries.indices.contains(nextIndex) ? strip.entries[nextIndex].tabs.first : nil
    }

    func perform(
        _ providers: [NSItemProvider],
        position: CGFloat,
        height: CGFloat,
        completion: @escaping @MainActor @Sendable (Result<Plan?, Rejection>) -> Void
    ) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(IOSWorkspaceRoomTabDrag.contentType.identifier) }) else {
            return false
        }
        let drop = self
        _ = provider.loadTransferable(type: IOSWorkspaceRoomTabDrag.self) { result in
            Task { @MainActor in
                switch result {
                case let .success(drag):
                    completion(drop.plan(drag, position: position, height: height))
                case .failure:
                    completion(.failure(.invalidDrop))
                }
            }
        }
        return true
    }
}

@MainActor
struct IOSWorkspaceRoomTabDropTarget: ViewModifier, DropDelegate {
    let drop: IOSWorkspaceRoomTabDrop
    let apply: @MainActor @Sendable (WorkspaceRoomTabLayout.Edit) -> Void
    let onFailure: @MainActor @Sendable (IOSWorkspaceRoomTabDrop.Rejection) -> Void

    @State private var height: CGFloat = 0
    @State private var hoverInsertion: IOSWorkspaceRoomTabDrop.InsertionKind?

    func body(content: Content) -> some View {
        content
            .background {
                if hoverInsertion == .group {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.accentColor.opacity(0.15))
                        .padding(.horizontal, 4)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: hoverInsertion == .after ? .bottom : .top) {
                if hoverInsertion == .before || hoverInsertion == .after {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(height: 2)
                        .padding(.horizontal, 8)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                if hoverInsertion == .group {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .padding(.horizontal, 4)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 }
            .onDrop(of: [IOSWorkspaceRoomTabDrag.contentType], delegate: self)
            .onDisappear { hoverInsertion = nil }
    }

    func dropEntered(info: DropInfo) {
        _ = dropUpdated(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if
            let drag = IOSWorkspaceRoomTabDrag.active,
            case let .success(plan?) = drop.plan(drag, position: info.location.y, height: height) {
            hoverInsertion = plan.insertion
        } else {
            hoverInsertion = nil
        }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        hoverInsertion = nil
    }

    func performDrop(info: DropInfo) -> Bool {
        defer {
            hoverInsertion = nil
            IOSWorkspaceRoomTabDrag.active = nil
        }
        return drop.perform(
            info.itemProviders(for: [IOSWorkspaceRoomTabDrag.contentType]),
            position: info.location.y,
            height: height
        ) { result in
            switch result {
            case let .success(plan?):
                apply(plan.edit)
            case .success(nil):
                break
            case let .failure(rejection):
                onFailure(rejection)
            }
        }
    }
}
