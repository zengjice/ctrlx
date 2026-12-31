#if os(macOS)
    import CtrlxCore
    import CtrlxNetworking
    import Foundation

    /// Pure non-UI shared terminal layout calculation shared between `MirrorWindowManager`
    /// (Core) and `LayoutSnapshotMapper` (UI).
    package enum SharedTerminalLayoutMapper {
        package struct TerminalWindow: Sendable, Equatable {
            package let index: Int
            package let stableId: String
            package let isActive: Bool

            package init(index: Int, stableId: String, isActive: Bool = false) {
                self.index = index
                self.stableId = stableId
                self.isActive = isActive
            }
        }

        package static func sharedTerminalLayoutRequest(
            from layout: SavedFolderLayout?,
            sessionName: String,
            windows: [TerminalWindow],
            preferredLeftWindowId: String? = nil
        ) -> SetSharedTerminalLayout? {
            let orderedWindows = windows.sorted { lhs, rhs in
                if lhs.index != rhs.index {
                    return lhs.index < rhs.index
                }
                return lhs.stableId < rhs.stableId
            }
            guard !sessionName.isEmpty, !orderedWindows.isEmpty else { return nil }

            let rightIndices = Set((layout?.rightSide ?? []).compactMap(\.windowIndex))
            let localRightID = orderedWindows.first { $0.index == layout?.localRightTerminalIndex }?.stableId
            var seen: Set<String> = []
            var rightWindowIds = orderedWindows
                .filter { $0.stableId != localRightID && rightIndices.contains($0.index) && seen.insert($0.stableId).inserted }
                .map(\.stableId)

            let leftWindows = orderedWindows.filter { !rightWindowIds.contains($0.stableId) }
            let sharedLeft = leftWindows.filter { $0.stableId != localRightID }
            let leftCandidates = sharedLeft.isEmpty ? leftWindows : sharedLeft
            let preferredLeft = preferredLeftWindowId.flatMap { id in leftCandidates.contains { $0.stableId == id } ? id : nil }
            let leftWindowId = preferredLeft
                ?? leftCandidates.first(where: \.isActive)?.stableId
                ?? leftCandidates.first?.stableId
                ?? orderedWindows.first(where: \.isActive)?.stableId
                ?? orderedWindows[0].stableId

            rightWindowIds.removeAll { $0 == leftWindowId }

            let preferredRightIndices = [layout?.selectedRightTerminalIndex, layout?.selectedRight?.windowIndex].compactMap { $0 }
            let selectedRightWindowId = preferredRightIndices.lazy.compactMap { index in
                orderedWindows.first { $0.index == index && rightWindowIds.contains($0.stableId) }?.stableId
            }.first ?? rightWindowIds.first

            return SetSharedTerminalLayout(
                sessionName: sessionName,
                leftWindowId: leftWindowId,
                rightWindowIds: rightWindowIds,
                selectedRightWindowId: selectedRightWindowId,
                splitRatio: Double(layout?.splitRatio ?? 0.5)
            )
        }

        package static func applyingSharedTerminalLayout(
            _ shared: SharedTerminalLayout, previousLeftWindowID: String?, indices windowIndices: [String: [Int]], to layout: SavedFolderLayout
        ) -> SavedFolderLayout {
            let indices = preferredWindowIndices(windowIndices, in: layout)
            guard indices[shared.leftWindowId] != nil else { return layout }
            let right = Set(layout.rightSide)
            let hasLeftResource = layout.fileTabs.contains { !right.contains(.file(id: $0.id)) }
                || layout.browserTabs.contains { !right.contains(.browser(id: $0.id)) }
                || layout.tabOrder.contains { ($0 == .git || $0 == .fileExplorer) && !right.contains($0) }
            let sharedRight = shared.rightWindowIds.compactMap { indices[$0].map(SavedTabRef.window(index:)) }
            let localIndex: Int? = if let index = layout.localRightTerminalIndex, indices.values.contains(index) {
                index
            } else if hasLeftResource, indices.values.allSatisfy({ right.contains(.window(index: $0)) }) {
                previousLeftWindowID.flatMap { indices[$0] }
            } else {
                nil
            }
            let localRight = localIndex.map(SavedTabRef.window(index:)).flatMap { sharedRight.contains($0) ? nil : $0 }
            var result = layout
            result.rightSide.removeAll(where: \.isWindow)
            result.rightSide += sharedRight
            if let localRight {
                result.rightSide.append(localRight)
            }
            result.localRightTerminalIndex = localRight?.windowIndex
            result.selectedRightTerminalIndex = shared.selectedRightWindowId.flatMap { indices[$0] }
            if result.selectedRight?.isWindow != false, localRight == nil || result.selectedRight != localRight {
                result.selectedRight = result.selectedRightTerminalIndex.map(SavedTabRef.window(index:))
                    ?? localRight
            }
            result.splitRatio = CGFloat(shared.splitRatio)
            return result
        }

        package static func preferredWindowIndices(_ windowIndices: [String: [Int]], in saved: SavedFolderLayout) -> [String: Int] {
            let preferred = [saved.localRightTerminalIndex, saved.selectedRightTerminalIndex, saved.selectedRight?.windowIndex].compactMap { $0 }
                + saved.rightSide.compactMap(\.windowIndex) + saved.tabOrder.compactMap(\.windowIndex)
            return windowIndices.compactMapValues { choices in preferred.first(where: choices.contains) ?? choices.min() }
        }
    }
#endif
