import CtrlxCommon
import CtrlxNetworking
import Foundation
import Observation
import SwiftUI

/// Monotonic navigation epoch advanced whenever the iOS root Rooms navigation
/// path or selected root tab changes, allowing root-hosted sheets to detect
/// background workspace switches immediately even if UIKit defers `onDisappear`.
@Observable
@MainActor
final public class IOSRoomNavigationEpoch {
    public private(set) var value = 0

    public init() { }

    public func advance() {
        value += 1
    }
}

public extension EnvironmentValues {
    @Entry var iosRoomNavigationEpoch: IOSRoomNavigationEpoch?
}

/// Reference-type liveness token for an iOS `WindowLayoutView` workspace.
/// Captured by root-hosted `RoomNotesView` terminal senders so leaving the room
/// invalidates terminal pasting without reading dismantled SwiftUI `@State`.
@Observable
@MainActor
final public class IOSRoomNoteWorkspaceLifetime {
    public private(set) var isActive = false
    public private(set) var generation = 0

    public init(isActive: Bool = false) {
        self.isActive = isActive
    }

    public func activate() {
        isActive = true
    }

    public func deactivate() {
        guard isActive else { return }
        isActive = false
        generation += 1
    }
}

/// Shared target-locking and post-save revalidation policy for iOS
/// `WindowLayoutView` Room Notes terminal pasting.
@MainActor
public enum IOSRoomNoteTerminalGuard {
    public struct Snapshot: Equatable {
        public let roomID: UUID
        public let paneID: String
        public let binding: ViewerWorkspaceInputBinding
        public let epoch: UUID
        public let canSendImages: Bool

        public init(
            roomID: UUID,
            paneID: String,
            binding: ViewerWorkspaceInputBinding,
            epoch: UUID,
            canSendImages: Bool
        ) {
            self.roomID = roomID
            self.paneID = paneID
            self.binding = binding
            self.epoch = epoch
            self.canSendImages = canSendImages
        }
    }

    public static func makeSender(
        roomID: UUID,
        workspace: IOSRoomNoteWorkspaceLifetime,
        navigationEpoch: @escaping @MainActor () -> Int,
        canSendImages: @escaping @MainActor () -> Bool,
        currentSnapshot: @escaping @MainActor () -> Snapshot?,
        paste: @escaping @MainActor (
            RoomNoteContent,
            Snapshot,
            @escaping @MainActor () -> Bool
        ) async throws -> Void
    ) -> RoomNoteTerminalSender {
        let lockedNavigationEpoch = navigationEpoch()
        return RoomNoteTerminalSender(
            canSendImages: {
                guard workspace.isActive, navigationEpoch() == lockedNavigationEpoch else { return false }
                return canSendImages()
            },
            lockTarget: {
                guard
                    workspace.isActive,
                    navigationEpoch() == lockedNavigationEpoch,
                    let locked = currentSnapshot(),
                    locked.roomID == roomID else { return nil }
                let lockedGeneration = workspace.generation
                return RoomNoteTerminalTarget(canSendImages: locked.canSendImages) { content in
                    let isTargetStillActive: @MainActor () -> Bool = {
                        guard
                            workspace.isActive,
                            workspace.generation == lockedGeneration,
                            navigationEpoch() == lockedNavigationEpoch,
                            let current = currentSnapshot() else { return false }
                        return current.roomID == locked.roomID
                            && current.paneID == locked.paneID
                            && current.binding == locked.binding
                            && current.epoch == locked.epoch
                    }
                    guard isTargetStillActive() else {
                        throw RoomNotesWire.Failure("The target terminal changed, disconnected, or closed. Try sending again.")
                    }
                    try await paste(content, locked, isTargetStillActive)
                }
            }
        )
    }
}
