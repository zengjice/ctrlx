import CtrlxServerCore
import CryptoKit
import CtrlxNetworking
import CtrlxPluginProtocol
import Darwin
import Foundation
import Synchronization

/// Nonblocking vnode notifications. No terminal subscription and no blocking
/// thread. A periodic stat also catches missed hints and file replacement.
final private class ChatFileChanges {
    private let queue: Int32
    private let descriptor: Int32

    package init?(path: String) {
        self.queue = kqueue()
        self.descriptor = open(path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard queue >= 0, descriptor >= 0 else { return nil }
        var event = kevent64_s()
        event.ident = UInt64(descriptor)
        event.filter = Int16(EVFILT_VNODE)
        event.flags = UInt16(EV_ADD | EV_CLEAR)
        event.fflags = UInt32(NOTE_WRITE | NOTE_EXTEND | NOTE_RENAME | NOTE_DELETE | NOTE_ATTRIB | NOTE_REVOKE)
        guard kevent64(queue, &event, 1, nil, 0, 0, nil) == 0 else { return nil }
    }

    deinit {
        if queue >= 0 {
            close(queue)
        }
        if descriptor >= 0 {
            close(descriptor)
        }
    }

    package func changed() -> Bool {
        var event = kevent64_s()
        var timeout = timespec()
        return kevent64(queue, nil, 0, &event, 1, 0, &timeout) != 0
    }
}

/// No files, tasks or watchers are created until a visible history request.
/// One lease per source covers multiple paired devices and local windows.
package actor AgentChatIndex {
    package typealias Locate = @Sendable () async throws -> AgentChatSource

    private struct Binding: Hashable {
        package let host: UUID
        package let pane: UUID
        package let plugin: String
        package let conversation: String
        package let runtime: String
        package let directory: String

        package init(_ instance: AgentWorkflowInstance) {
            self.host = instance.hostID
            self.pane = instance.workspacePane.paneID
            self.plugin = instance.pluginID
            self.conversation = instance.conversationID
            self.runtime = instance.processRuntimeID
            self.directory = instance.workingDirectory
        }
    }

    final private class Lease {
        package let session: ChatIndexSession
        package let instance: AgentWorkflowInstance
        package let url: URL
        package var lastUse = ContinuousClock.now
        package var lastCheck = ContinuousClock.now
        package let changes: ChatFileChanges?
        package var task: Task<Void, Never>?
        package var priorityUntil = ContinuousClock.now

        package init(_ session: ChatIndexSession, instance: AgentWorkflowInstance, url: URL) {
            self.session = session
            self.instance = instance
            self.url = url
            self.changes = ChatFileChanges(path: session.source.path)
        }

        deinit { task?.cancel() }
    }

    private let directory: URL
    private var leases: [URL: Lease] = [:]
    private var bindings: [Binding: URL] = [:]
    private var locating: [Binding: Task<AgentChatSource, Error>] = [:]
    private let revisions = Mutex<[Binding: UUID]>([:])
    private let lifetime: Duration

    package init(directory: URL, lifetime: Duration = .seconds(6)) {
        self.directory = directory
        self.lifetime = lifetime
    }

    /// Controls can pick up a revision without waiting behind a file read.
    package nonisolated var isWatching: Bool {
        revisions.withLock { !$0.isEmpty }
    }

    package nonisolated func revision(for instance: AgentWorkflowInstance) -> UUID? {
        revisions.withLock { $0[Binding(instance)] }
    }

    package func wake(plugin: String, conversation: String) {
        for lease in leases.values where lease.instance.pluginID == plugin && lease.instance.conversationID == conversation {
            lease.lastCheck = .now - .seconds(2)
        }
    }

    package func stop() {
        for task in locating.values {
            task.cancel()
        }
        for lease in leases.values {
            lease.task?.cancel()
        }
        leases.removeAll()
        bindings.removeAll()
        locating.removeAll()
        revisions.withLock { $0.removeAll() }
    }

    package func clear() throws {
        stop()
        for item in try cacheFiles() {
            try FileManager.default.removeItem(at: item)
        }
    }

    package func diskBytes() throws -> Int64 {
        try cacheFiles().reduce(0) {
            try $0 + Int64($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
    }

    private func cacheFiles() throws -> [URL] {
        var info = stat()
        guard lstat(directory.path, &info) == 0 else {
            if errno == ENOENT {
                return []
            }
            throw CocoaError(.fileReadNoPermission)
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else { throw CocoaError(.fileReadNoPermission) }
        let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])
        return entries.filter { $0.lastPathComponent.wholeMatch(of: #/[0-9a-f]{64}\.sqlite(-journal|-wal|-shm)?/#) != nil }
    }

    private func prune() throws {
        let files = try cacheFiles().filter { $0.pathExtension == "sqlite" && leases[$0] == nil }
        let ordered = try files.map { try ($0, $0.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])) }
            .sorted { ($0.1.contentModificationDate ?? .distantPast) > ($1.1.contentModificationDate ?? .distantPast) }
        var retained = 0
        for (url, info) in ordered {
            retained += info.fileSize ?? 0
            if retained > 256 * 1_024 * 1_024 || (info.contentModificationDate ?? .distantPast).timeIntervalSinceNow < -30 * 86_400 {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    package func page(_ request: ChatIndexRequest, instance: AgentWorkflowInstance, completion: PluginWorkflowTurn?, locate: @escaping Locate) async throws -> ChatIndexPage {
        let key = Binding(instance)
        let lease: Lease
        if let url = bindings[key], let existing = leases[url] {
            lease = existing
        } else {
            let task = locating[key] ?? Task { try await locate() }
            locating[key] = task
            defer {
                if locating[key] == task {
                    locating[key] = nil
                }
            }
            let source = try await task.value
            guard !task.isCancelled else { throw CancellationError() }
            try Task.checkCancellation()
            let components = [String(source.projectionVersion), key.host.uuidString, key.plugin, key.conversation, source.root, source.path]
            let digest = try SHA256.hash(data: JSONEncoder().encode(components)).map { String(format: "%02x", $0) }.joined()
            let url = directory.appendingPathComponent(digest + ".sqlite")
            if let existing = leases[url] {
                lease = existing
            } else {
                try? prune()
                let session: ChatIndexSession
                do { session = try ChatIndexSession(source: source, database: AgentChatDatabase(url: url)) }
                catch {
                    if let failure = error as? AgentChatDatabase.Failure, failure.corrupt {
                        try? FileManager.default.removeItem(at: url)
                    }
                    session = try ChatIndexSession(source: source, database: AgentChatDatabase(url: nil))
                }
                lease = Lease(session, instance: instance, url: url)
                leases[url] = lease
                schedule(lease)
            }
            bindings[key] = url
        }
        lease.lastUse = .now
        if request.before != nil {
            lease.priorityUntil = .now + .seconds(1)
        }
        do {
            try lease.session.advance(instance: instance, backfill: lease.session.progress == nil || request.before != nil)
            let result = try lease.session.page(request, instance: instance, completion: completion)
            revisions.withLock { $0[key] = result.revision }
            return result
        } catch let error as AgentChatDatabase.Failure where !lease.session.database.temporary {
            remove(lease)
            if error.corrupt {
                try? FileManager.default.removeItem(at: lease.url)
            }
            let session = try ChatIndexSession(source: lease.session.source, database: AgentChatDatabase(url: nil))
            let fallback = Lease(session, instance: instance, url: lease.url)
            leases[lease.url] = fallback
            bindings[key] = lease.url
            schedule(fallback)
            try session.advance(instance: instance)
            return try session.page(request, instance: instance, completion: completion)
        } catch {
            invalidate(lease, error: error)
            throw error
        }
    }

    private func remove(_ lease: Lease) {
        lease.task?.cancel()
        leases[lease.url] = nil
        let keys = bindings.compactMap { $0.value == lease.url ? $0.key : nil }
        for key in keys {
            bindings[key] = nil
        }
        revisions.withLock { values in
            for key in keys {
                values[key] = nil
            }
        }
    }

    private func invalidate(_ lease: Lease, error: Error) {
        remove(lease)
        if error is AgentChatSourceError || error is DecodingError || (error as? CocoaError)?.code == .fileReadNoSuchFile {
            try? FileManager.default.removeItem(at: lease.url)
        }
    }

    private func schedule(_ lease: Lease) {
        let url = lease.url
        lease.task = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.tick(url) else { return }
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }

    private func tick(_ url: URL) -> Duration? {
        guard !Task.isCancelled, let lease = leases[url] else { return nil }
        guard ContinuousClock.now - lease.lastUse < lifetime else {
            remove(lease)
            return nil
        }
        let session = lease.session
        let canBackfill = session.allowsBackfill
        let work = session.hasWork
        if work || lease.changes?.changed() == true || ContinuousClock.now - lease.lastCheck > .seconds(1) {
            lease.lastCheck = .now
            let previous = session.progress?.revision
            do { try session.advance(instance: lease.instance, backfill: canBackfill) }
            catch {
                invalidate(lease, error: error)
                return nil
            }
            if previous != session.progress?.revision {
                for (binding, current) in bindings where current == url {
                    revisions.withLock { $0[binding] = session.progress?.revision }
                }
            }
        }
        if !work {
            return .milliseconds(150)
        }
        if lease.priorityUntil > .now || session.prioritizesTail {
            return .milliseconds(2)
        }
        return .milliseconds(35)
    }
}
