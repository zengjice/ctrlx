@testable import CtrlxCore
import CtrlxCommon
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
struct SharedTerminalLayoutSyncTests {
    @Test("A committed reply preserves a later reversal before its full snapshot", arguments: [false, true], [false, true])
    func reversalAfterCommit(resizes: Bool, editBeforeReply: Bool) throws {
        let store = RoomStore()
        let tabs = RoomFileTabsState()
        let ids = ["@1", "@2", "@3"]
        let identity = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let scope = WorkspaceIdentityScope(hostID: UUID(), serverID: identity.serverID)
        let binding = ViewerWorkspaceInputBinding.session(pairID: "host", hostID: scope.hostID, identity: identity)
        func snapshot(_ layout: SharedTerminalLayout) -> SessionStateMessage {
            .init(
                pairId: "host", paneStates: ["%1": .init(paneId: "%1", sessionName: "work", tmuxWindowId: "@1", workspaceIdentity: identity)],
                sharedTerminalLayouts: ["work": layout], workspaceIdentity: scope
            )
        }
        func shared() throws -> SharedTerminalLayout {
            try #require(store.sharedTerminalLayout(for: "host", sessionName: "work"))
        }
        func request() throws -> SetSharedTerminalLayout {
            try #require(tabs.remoteTerminalLayoutRequest(
                sessionName: "work", sessionWindowIDs: ids, visibleWindowIDs: ids, selectedLeftWindowID: "@1", shared: shared()
            ))
        }
        func edit(reverts: Bool) {
            if resizes {
                tabs.splitRatio = reverts ? 0.5 : 0.6
                tabs.recordRemoteSplitRatio(tabs.splitRatio)
            } else {
                tabs.selectRemoteRightTerminal(reverts ? "@2" : "@3")
            }
        }
        func acknowledge(_ layout: SharedTerminalLayout) throws {
            store.acceptSharedTerminalLayout(layout, sessionName: "work", binding: binding)
            // Keep the original submission while projecting its committed revision,
            // so an edit made during the request remains protected.
            try tabs.applySharedTerminalLayout(shared(), liveWindowIds: Set(ids))
            tabs.remoteTerminalLayoutInFlight = nil
        }
        let original = SharedTerminalLayout(leftWindowId: "@1", rightWindowIds: ["@2", "@3"], selectedRightWindowId: "@2", revision: 1, sessionWindowIds: ids)
        store.handleStateUpdate(snapshot(original))
        tabs.applySharedTerminalLayout(original, liveWindowIds: Set(ids))
        edit(reverts: false)
        let first = try request()
        tabs.remoteTerminalLayoutInFlight = .init(baseline: original, request: first)
        let committed = SharedTerminalLayout(
            leftWindowId: first.leftWindowId, rightWindowIds: first.rightWindowIds, selectedRightWindowId: first.selectedRightWindowId,
            splitRatio: first.splitRatio, revision: 2, sessionWindowIds: ids
        )
        if editBeforeReply {
            edit(reverts: true)
        }
        try acknowledge(committed)
        if !editBeforeReply {
            edit(reverts: true)
        }
        let reversal = try request()
        #expect(reversal.splitRatio == 0.5 && reversal.selectedRightWindowId == "@2")
        #expect(reversal != first)
        #expect(try shared() == committed)

        // An older full snapshot cannot restore the pre-commit comparison base.
        store.handleStateUpdate(snapshot(original))
        #expect(try shared() == committed)
        #expect(try request() == reversal)
        tabs.remoteTerminalLayoutInFlight = .init(baseline: committed, request: reversal)
        let reverted = SharedTerminalLayout(leftWindowId: "@1", rightWindowIds: ["@2", "@3"], selectedRightWindowId: "@2", revision: 3, sessionWindowIds: ids)
        try acknowledge(reverted)
        store.handleStateUpdate(snapshot(committed))
        try tabs.applySharedTerminalLayout(shared(), liveWindowIds: Set(ids))
        #expect(try shared() == reverted)
        #expect(tabs.splitRatio == 0.5 && tabs.selectedRight == .window("@2"))
        tabs.clearMatchingRemoteTerminalEdits(reverted)
        #expect(tabs.pendingRemoteSplitRatio == nil && tabs.explicitRemoteRightTerminalID == nil)
    }

    @Test("A successful layout update has no error")
    func success() {
        #expect(MainView.sharedTerminalLayoutSyncError(.success(.success(for: UUID()))) == nil)
    }

    @Test("A cancellation response is normal control flow even before the caller's cancellation flag is set")
    func cancellationResponse() {
        #expect(!Task.isCancelled)
        #expect(MainView.sharedTerminalLayoutSyncError(.failure(CancellationError())) == nil)
    }

    @Test(
        "Current requests still report disconnects, timeouts and Host rejection",
        arguments: [ViewerRelayClientError.notConnected, .timeout, .commandFailed("Left window no longer exists")]
    )
    func genuineFailure(error: ViewerRelayClientError) {
        #expect(MainView.sharedTerminalLayoutSyncError(.failure(error)) == "Failed to update shared layout: \(error.localizedDescription)")
    }

    @Test("Cancelling during a remote request ignores any late response", arguments: ["cancelled", "timeout", "success"])
    func cancelledDuringSend(outcome: String) async throws {
        let reply = PendingReply()
        let task = Task {
            MainView.sharedTerminalLayoutSyncError(await reply.receive())
        }
        defer {
            task.cancel()
            reply.finish(.failure(CancellationError()))
        }
        try await reply.waitUntilPending()
        task.cancel()
        switch outcome {
        case "cancelled": reply.finish(.failure(CancellationError()))
        case "timeout": reply.finish(.failure(ViewerRelayClientError.timeout))
        default: reply.finish(.success(.success(for: UUID())))
        }
        #expect(await task.value == nil)
    }

    @Test("Rapid window switches preserve the newest update and ignore older failures", arguments: [false, true])
    func consecutiveSwitches(latestFails: Bool) async throws {
        let windowIDs = ["@review", "@intermediate", "@feature-bug"]
        let replies = windowIDs.map { _ in PendingReply() }
        var tasks: [Task<Void, Never>] = []
        var sentWindows: [String] = []
        var alert: String?
        defer {
            tasks.forEach { $0.cancel() }
            replies.forEach { $0.finish(.failure(CancellationError())) }
        }

        for (windowID, reply) in zip(windowIDs, replies) {
            tasks.last?.cancel()
            tasks.append(Task {
                sentWindows.append(windowID)
                let result = await reply.receive()
                if let message = MainView.sharedTerminalLayoutSyncError(result) {
                    alert = message
                }
            })
            try await reply.waitUntilPending()
        }

        let currentError = ViewerRelayClientError.timeout
        replies[2].finish(latestFails ? .failure(currentError) : .success(.success(for: UUID())))
        await tasks[2].value
        let expected = latestFails ? "Failed to update shared layout: \(currentError.localizedDescription)" : nil
        #expect(alert == expected)

        for index in 0..<2 {
            replies[index].finish(.failure(ViewerRelayClientError.commandFailed("Obsolete window \(windowIDs[index])")))
            await tasks[index].value
            #expect(alert == expected, "Old requests must not overwrite the latest window's error state")
        }
        #expect(sentWindows == windowIDs)
    }

    @MainActor
    final private class PendingReply {
        private var continuation: CheckedContinuation<Result<CommandResponseMessage, Error>, Never>?

        func receive() async -> Result<CommandResponseMessage, Error> {
            await withCheckedContinuation { continuation = $0 }
        }

        func waitUntilPending() async throws {
            for _ in 0..<1_000 where continuation == nil {
                await Task.yield()
            }
            try #require(continuation != nil)
        }

        func finish(_ result: Result<CommandResponseMessage, Error>) {
            let pending = continuation
            continuation = nil
            pending?.resume(returning: result)
        }
    }
}
