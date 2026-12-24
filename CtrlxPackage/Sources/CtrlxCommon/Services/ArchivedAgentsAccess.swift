import CtrlxNetworking
import Foundation

/// Tracks a recently launched archived Agent tab while waiting for the Host's
/// `SessionStateMessage` snapshot to surface the new window/pane on a Viewer.
public struct PendingArchivedLaunchTarget: Equatable, Sendable {
    public let id: UUID
    public let hostID: String?
    public let roomID: UUID
    public let roomName: String
    public let windowID: String
    public let paneID: String
    public let hostConnectionEpoch: UUID?

    public init(
        id: UUID = UUID(),
        hostID: String?,
        roomID: UUID,
        roomName: String,
        windowID: String,
        paneID: String,
        hostConnectionEpoch: UUID? = nil
    ) {
        self.id = id
        self.hostID = hostID
        self.roomID = roomID
        self.roomName = roomName
        self.windowID = windowID
        self.paneID = paneID
        self.hostConnectionEpoch = hostConnectionEpoch
    }

    public func matches(pane: PaneState, hostID: String?) -> Bool {
        guard self.hostID == hostID else { return false }
        guard pane.paneId == paneID else { return false }
        if let identity = pane.workspaceIdentity {
            return identity.sessionID == roomID
        }
        return pane.sessionName == roomName
    }

    public func matches(window: TmuxWindow, hostID: String?) -> Bool {
        guard self.hostID == hostID else { return false }
        let matchedPane: PaneState? = if !paneID.isEmpty {
            window.panes.first(where: { $0.paneId == paneID })
        } else if window.stableId == windowID {
            window.panes.first
        } else {
            nil
        }
        guard let matchedPane else {
            return false
        }
        if let sessionID = matchedPane.workspaceIdentity?.sessionID ?? window.panes.first?.workspaceIdentity?.sessionID {
            return sessionID == roomID
        }
        return window.sessionName == roomName
    }
}

/// Unified local/remote interface for reading and operating on a Room's archived Agent tabs.
@MainActor
public struct ArchivedAgentsAccess {
    public let isAvailable: () -> Bool
    public let supportsArchivedAgents: () -> Bool
    public let revision: () -> UUID?
    public let cachedPage: () -> ArchivedAgentsPage?
    public let invalidate: () -> Void
    public let list: (_ offset: Int, _ limit: Int) async throws -> ArchivedAgentsPage
    public let setPinned: (_ id: UUID, _ pinned: Bool) async throws -> ArchivedAgentTabSummary?
    public let setNote: (_ id: UUID, _ note: String?) async throws -> ArchivedAgentTabSummary?
    public let delete: (_ id: UUID) async throws -> Void
    public let resume: (_ id: UUID, _ requestID: UUID) async throws -> ArchivedAgentLaunchResult
    public let fork: (_ id: UUID, _ requestID: UUID) async throws -> ArchivedAgentLaunchResult

    public init(
        isAvailable: @escaping () -> Bool = { true },
        supportsArchivedAgents: @escaping () -> Bool = { true },
        revision: @escaping () -> UUID?,
        cachedPage: @escaping () -> ArchivedAgentsPage? = { nil },
        invalidate: @escaping () -> Void = { },
        list: @escaping (_ offset: Int, _ limit: Int) async throws -> ArchivedAgentsPage,
        setPinned: @escaping (_ id: UUID, _ pinned: Bool) async throws -> ArchivedAgentTabSummary?,
        setNote: @escaping (_ id: UUID, _ note: String?) async throws -> ArchivedAgentTabSummary?,
        delete: @escaping (_ id: UUID) async throws -> Void,
        resume: @escaping (_ id: UUID, _ requestID: UUID) async throws -> ArchivedAgentLaunchResult,
        fork: @escaping (_ id: UUID, _ requestID: UUID) async throws -> ArchivedAgentLaunchResult
    ) {
        self.isAvailable = isAvailable
        self.supportsArchivedAgents = supportsArchivedAgents
        self.revision = revision
        self.cachedPage = cachedPage
        self.invalidate = invalidate
        self.list = list
        self.setPinned = setPinned
        self.setNote = setNote
        self.delete = delete
        self.resume = resume
        self.fork = fork
    }
}

public extension ArchivedAgentsAccess {
    static func remote(
        roomID: UUID,
        revision: @escaping () -> UUID?,
        supportsArchivedAgents: @escaping () -> Bool,
        isAvailable: @escaping () -> Bool = { true },
        cache: ArchivedAgentsMemoryCache? = nil,
        request: @escaping (ManageArchivedAgents) async throws -> ArchivedAgentsReply
    ) -> Self {
        let cache = cache ?? ArchivedAgentsMemoryCache()

        let send: @MainActor (ManageArchivedAgents.Operation) async throws -> ArchivedAgentsReply = { operation in
            guard supportsArchivedAgents() else {
                throw ArchivedAgentsWire.Failure("Update the Host Mac to use Archived Agent Tabs.")
            }
            let epoch = cache.epoch
            try cache.check(epoch)
            let command = ManageArchivedAgents(operation: operation)
            try ArchivedAgentsWire.validate(command)
            let reply = try await request(command)
            try cache.check(epoch)
            return reply
        }

        return ArchivedAgentsAccess(
            isAvailable: isAvailable,
            supportsArchivedAgents: supportsArchivedAgents,
            revision: revision,
            cachedPage: {
                guard supportsArchivedAgents(), let current = revision() else { return nil }
                return cache.page(roomID: roomID, revision: current)
            },
            invalidate: {
                cache.invalidate(roomID: roomID)
            },
            list: { offset, limit in
                if offset == 0, let current = revision(), let cached = cache.page(roomID: roomID, revision: current) {
                    return cached
                }
                let reply = try await send(.list(roomID: roomID, offset: offset, limit: limit))
                guard case let .page(page) = reply else {
                    throw ArchivedAgentsWire.Failure("The Host did not return archived Agent tabs.")
                }
                cache.rememberPage(page, roomID: roomID)
                return page
            },
            setPinned: { id, pinned in
                let reply = try await send(.setPinned(roomID: roomID, id: id, pinned: pinned))
                cache.invalidate(roomID: roomID)
                guard case let .updated(_, entry) = reply else {
                    throw ArchivedAgentsWire.Failure("The Host did not confirm the pin update.")
                }
                return entry
            },
            setNote: { id, note in
                let reply = try await send(.setNote(roomID: roomID, id: id, note: note))
                cache.invalidate(roomID: roomID)
                guard case let .updated(_, entry) = reply else {
                    throw ArchivedAgentsWire.Failure("The Host did not confirm the note update.")
                }
                return entry
            },
            delete: { id in
                let reply = try await send(.delete(roomID: roomID, id: id))
                cache.invalidate(roomID: roomID)
                guard case .updated = reply else {
                    throw ArchivedAgentsWire.Failure("The Host did not confirm deleting the archived Agent tab.")
                }
            },
            resume: { id, requestID in
                let reply = try await send(.resume(roomID: roomID, id: id, requestID: requestID))
                guard case let .launched(result) = reply else {
                    throw ArchivedAgentsWire.Failure("The Host did not confirm resuming the archived Agent tab.")
                }
                return result
            },
            fork: { id, requestID in
                let reply = try await send(.fork(roomID: roomID, id: id, requestID: requestID))
                guard case let .launched(result) = reply else {
                    throw ArchivedAgentsWire.Failure("The Host did not confirm forking the archived Agent tab.")
                }
                return result
            }
        )
    }
}

public extension ViewerRelayClient {
    func archivedAgentsAccess(roomID: UUID) -> ArchivedAgentsAccess {
        .remote(
            roomID: roomID,
            revision: { self.archivedAgentsRevision },
            supportsArchivedAgents: { self.hostSupportsArchivedAgents },
            isAvailable: { self.isHostConnected && self.hostSupportsArchivedAgents },
            cache: archivedAgentsCache
        ) { request in
            let timeout: TimeInterval = switch request.operation {
            case .resume,
                 .fork:
                90
            case .list,
                 .search,
                 .setPinned,
                 .setNote,
                 .delete:
                25
            }
            let response = try await self.sendCommand(request, paneId: "", timeout: timeout).get()
            guard response.success, let reply = response.archivedAgents else {
                throw ViewerRelayClientError.commandFailed(response.error ?? "The Host did not return archived Agent tabs.")
            }
            return reply
        }
    }

    /// Searches archived Agent tabs across all Rooms on this connected remote Host.
    /// Returns an empty list if the Host does not advertise `supportsArchivedAgents`.
    func searchArchivedAgents(
        query: String,
        limit: Int = ArchivedAgentsWire.maxSearchLimit
    ) async throws -> [ArchivedAgentTabSummary] {
        guard isHostConnected, hostSupportsArchivedAgents else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let bounded = ArchivedAgentsWire.bounded(trimmed, limit: ArchivedAgentsWire.maxSearchQueryChars)
        let command = ManageArchivedAgents(operation: .search(query: bounded, limit: min(max(1, limit), ArchivedAgentsWire.maxSearchLimit)))
        try ArchivedAgentsWire.validate(command)
        let response = try await sendCommand(command, paneId: "", timeout: 15).get()
        guard response.success, case let .searchResults(_, entries) = response.archivedAgents else {
            throw ViewerRelayClientError.commandFailed(response.error ?? "The Host did not return archived Agent search results.")
        }
        return entries
    }
}
