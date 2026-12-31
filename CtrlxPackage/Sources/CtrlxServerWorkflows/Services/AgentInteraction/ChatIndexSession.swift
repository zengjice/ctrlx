import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

package struct ChatIndexProgress: Codable {
    package var main: ChatLogCursor
    package var full: ChatLogCursor?
    package var generation = UUID()
    package var revision = UUID()
    package var rollback = 0
    package var leaf: String?
    package var ancestor: String?
    package var needsRecovery = false
    package var headerReady = false
}

/// Accessed only on the history actor. Reverse backfill and forward appends
/// have independent partial lines but commit against the same coverage interval.
final package class ChatIndexSession {
    package let source: AgentChatSource
    package let database: AgentChatDatabase
    package private(set) var progress: ChatIndexProgress?
    private var reverse = ChatLogScanner()
    private var forward = ChatLogScanner()
    private var fullReverse = ChatLogScanner()
    private var missingFull = false
    private var fullForward = ChatLogScanner()
    private var reopened = true
    private var waitingForHeader: ChatLogStamp?
    package private(set) var bytesRead = 0
    package private(set) var parsed = 0
    private var hasSpace = true
    private var cache: (request: ChatIndexRequest, instance: AgentWorkflowInstance, completion: PluginWorkflowTurn?, page: ChatIndexPage)?

    package init(source: AgentChatSource, database: AgentChatDatabase) throws {
        self.source = source
        self.database = database
        self.progress = try database.checkpoint()
        if progress != nil {
            self.hasSpace = try database.hasBackfillSpace()
        }
    }

    package var prioritizesTail: Bool {
        guard let progress else { return true }
        return forward.hasAppend(progress.main) || (try? database.number("SELECT pos FROM events WHERE message IS NOT NULL LIMIT 1")) == nil
    }

    package var allowsBackfill: Bool {
        guard hasSpace else { return false }
        guard database.temporary, let progress else { return true }
        let covered = progress.main.stamp.size - progress.main.low
        return covered < 4 * 1_024 * 1_024 || (covered < 64 * 1_024 * 1_024 && prioritizesTail)
    }

    package var hasWork: Bool {
        guard let progress else { return waitingForHeader == nil }
        if !progress.headerReady {
            return false
        }
        if forward.hasAppend(progress.main) {
            return true
        }
        guard allowsBackfill else { return false }
        if !progress.main.seeded || progress.main.low > 0 {
            return true
        }
        if progress.needsRecovery, progress.full == nil, source.fullPath != nil, !missingFull {
            return true
        }
        if let full = progress.full, progress.needsRecovery {
            return full.low > 0 || fullForward.hasAppend(full)
        }
        return false
    }

    package func reset() throws {
        try database.transaction { try database.reset() }
        progress = nil
        hasSpace = true
        missingFull = false
        waitingForHeader = nil
        cache = nil
        reverse = ChatLogScanner()
        forward = ChatLogScanner()
        fullReverse = ChatLogScanner()
        fullForward = ChatLogScanner()
    }

    private func agrees(_ file: ChatLogFile, with cursor: ChatLogCursor) throws -> Bool {
        guard
            cursor.low >= 0, cursor.low <= cursor.next, cursor.next <= cursor.stamp.size,
            cursor.stamp.permits(file.stamp) else { return false }
        if !reopened, cursor.stamp == file.stamp {
            return true
        }
        return try file.fingerprint(cursor) == cursor.fingerprint
    }

    package func advance(instance: AgentWorkflowInstance, backfill: Bool = true) throws {
        try autoreleasepool { try advanceBatch(instance: instance, backfill: backfill) }
    }

    private func advanceBatch(instance: AgentWorkflowInstance, backfill: Bool) throws {
        let file = try ChatLogFile(path: source.path, root: source.root)
        defer { bytesRead += file.bytesRead }
        if waitingForHeader == file.stamp {
            return
        }
        waitingForHeader = nil
        if let main = progress?.main, try !agrees(file, with: main) {
            try reset()
        }
        var state = progress ?? ChatIndexProgress(main: ChatLogCursor(file.stamp))
        let changed = progress == nil || file.stamp != state.main.stamp
        if reopened || !state.headerReady {
            guard try file.validateHeader(source) else {
                if progress?.headerReady == true {
                    try reset()
                }
                waitingForHeader = file.stamp
                return
            }
            state.headerReady = true
        }
        let full = try recoveryFile(state: &state)
        defer { bytesRead += full?.bytesRead ?? 0 }
        let fullChanged = progress?.full?.stamp != full?.stamp || progress?.full?.seeded != state.full?.seeded
        let resetFull = fullChanged && (state.full == nil || state.full?.seeded == false)
        reopened = false
        state.main.stamp = file.stamp
        if !changed, !fullChanged, !hasWork {
            return
        }
        let deadline = ContinuousClock.now + .milliseconds(22)
        let ascending = forward.hasAppend(state.main)
        var lines: [ChatLogScanner.Line] = []
        let oldNext = state.main.next
        if ascending || (backfill && allowsBackfill && (!state.main.seeded || state.main.low > 0)) {
            let scanner = ascending ? forward : reverse
            let parsedBefore = scanner.parsed
            lines = try scanner.scan(file, cursor: &state.main, source: source, backwards: !ascending, deadline: deadline)
            parsed += scanner.parsed - parsedBefore
        }

        var overrides: [ChatLogScanner.Line] = []
        if let full, var cursor = state.full, backfill, allowsBackfill, !ascending, ContinuousClock.now < deadline {
            let appending = fullForward.hasAppend(cursor)
            let scanner = appending ? fullForward : fullReverse
            overrides = try scanner.scan(full, cursor: &cursor, source: source, backwards: !appending, deadline: deadline)
            cursor.fingerprint = try full.fingerprint(cursor)
            state.full = cursor
        }
        if fullChanged, let full, let cursor = state.full {
            state.full?.fingerprint = try full.fingerprint(cursor)
        }
        if
            !changed, !fullChanged, lines.isEmpty, overrides.isEmpty, state.main.low == progress?.main.low,
            state.main.next == progress?.main.next, state.full?.low == progress?.full?.low, state.full?.next == progress?.full?.next,
            state.main.seeded == progress?.main.seeded {
            if ascending, !forward.hasAppend(state.main) {
                cache = nil
            }
            return
        }
        state.main.fingerprint = try file.fingerprint(state.main)
        try file.checkPath()
        try full?.checkPath()
        try Task.checkCancellation()
        do {
            try database.transaction {
                if progress == nil {
                    try database.reset()
                }
                if resetFull {
                    try database.run("DELETE FROM recovery")
                }
                if let full {
                    for line in overrides where !line.record.truncated {
                        guard let key = line.record.stepKey else { continue }
                        try database.run("INSERT OR IGNORE INTO recovery VALUES(?,?,?,?,?)", [
                            .text(key), .integer(line.range.lowerBound), .integer(line.range.upperBound), .blob(full.signature(line.range)),
                            line.record.input.map { .blob(AgentChatDatabase.digest($0)) } ?? .null,
                        ])
                    }
                }
                for line in lines {
                    try consume(line, backwards: !ascending, file: file, instance: instance, state: &state)
                }
                if ascending, oldNext != state.main.next, !lines.isEmpty {
                    state.revision = UUID()
                }
                try database.save(state)
            }
        } catch is BranchChanged {
            // A rewind can select a leaf whose ancestors were intentionally
            // excluded. Walk back from that leaf instead of joining branches.
            try reset()
            return
        }
        progress = state
        let hadSpace = hasSpace
        hasSpace = try database.hasBackfillSpace()
        // Older batches cannot move a full page with an indexed predecessor.
        // Re-read at the end of backfill for ancestry/rollback diagnostics.
        if
            ascending || changed || fullChanged || !overrides.isEmpty || hadSpace != hasSpace
            || state.main.low == 0 || cache?.page.independentOfOlderRecords != true
            || cache?.page.pageID == nil {
            cache = nil
        }
    }

    private func recoveryFile(state: inout ChatIndexProgress) throws -> ChatLogFile? {
        guard state.needsRecovery, let path = source.fullPath else { return nil }
        let file: ChatLogFile
        do { file = try ChatLogFile(path: path, root: source.root) }
        catch {
            missingFull = true
            state.full = nil
            return nil
        }
        missingFull = false
        if var cursor = state.full, try agrees(file, with: cursor) {
            cursor.stamp = file.stamp
            state.full = cursor
        } else {
            fullReverse = ChatLogScanner()
            fullForward = ChatLogScanner()
            state.full = ChatLogCursor(file.stamp)
        }
        return file
    }

    private struct BranchChanged: Error { }

    private func consume(
        _ line: ChatLogScanner.Line,
        backwards: Bool,
        file: ChatLogFile,
        instance: AgentWorkflowInstance,
        state: inout ChatIndexProgress
    ) throws {
        let record = line.record
        if let link = record.link {
            if backwards {
                if state.leaf == nil {
                    guard link.leaf else { return }
                    state.leaf = link.id
                } else if link.id != state.ancestor {
                    return
                }
                state.ancestor = link.parent
            } else {
                if !link.leaf {
                    return
                }
                guard state.leaf == link.parent else { throw BranchChanged() }
                state.leaf = link.id
            }
        }
        if var count = record.rollback {
            if !backwards, count > 0 {
                let cut = try database.number("SELECT pos FROM events WHERE message IS NOT NULL ORDER BY pos DESC LIMIT 1 OFFSET ?", [.integer(Int64(count - 1))])
                if let cut {
                    try database.run("DELETE FROM events WHERE pos>=?", [.integer(cut)])
                    count = 0
                } else {
                    let known = try database.number("SELECT count(*) FROM events WHERE message IS NOT NULL") ?? 0
                    count -= Int(known)
                    try database.run("DELETE FROM events")
                }
                // A partially backfilled page must not carry rolled-back rows
                // forward while the next verified input is still being sought.
                state.generation = UUID()
            }
            state.rollback = min(Int.max - state.rollback, count) + state.rollback
            return
        }
        if backwards, state.rollback > 0 {
            if record.input != nil {
                state.rollback -= 1
            }
            return
        }
        if record.truncated, record.stepKey != nil {
            state.needsRecovery = true
        }
        var id: UUID?
        if record.input != nil {
            let native = record.nativeID.flatMap { $0.isEmpty ? nil : $0 } ?? "\(state.generation)-\(line.range.lowerBound)"
            id = AgentChatHistory.identifier(native, instance: instance)
        }
        try database.insert(line, id: id, file: file)
    }

    package func page(_ request: ChatIndexRequest, instance: AgentWorkflowInstance, completion: PluginWorkflowTurn?) throws -> ChatIndexPage {
        guard let progress else { return .init(syncing: true, invalidAnchor: true) }
        if let cache, cache.request == request, cache.instance.matchesBinding(instance), cache.instance.workingDirectory == instance.workingDirectory, cache.instance.readiness == instance.readiness, cache.completion == completion {
            return cache.page
        }
        let file = try ChatLogFile(path: source.path, root: source.root)
        defer { bytesRead += file.bytesRead }
        guard try agrees(file, with: progress.main) else { throw AgentChatSourceError.identity }
        var page = try autoreleasepool {
            try database.page(
                request,
                file: file,
                source: source,
                progress: progress,
                instance: instance,
                completion: completion?.transcriptPath == source.path ? completion : nil,
                appending: forward.hasAppend(progress.main),
                allowsBackfill: allowsBackfill
            )
        }
        try file.checkPath()
        if request.detail == nil, !page.syncing, !page.invalidAnchor, page.issue == nil {
            page.pageID = UUID()
        }
        cache = (request, instance, completion, page)
        return page
    }
}
