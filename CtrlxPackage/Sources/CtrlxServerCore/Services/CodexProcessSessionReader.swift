import CodexPluginCore
import CtrlxNetworking
import Darwin
import Foundation

/// Reads metadata and question outcomes from the active writer, never argv (which names the parent
/// of a fork) or a history-directory search (which can belong to another pane).
package actor CodexProcessSessionReader {
    package init() { }

    package static func supports(pluginID: String) -> Bool {
        pluginID == "codex" || pluginID == "traex"
    }

    package static let headerLimit = 256 * 1_024
    package static let completionLimit = 1_024 * 1_024
    private static let descriptorLimit = 4_096
    private struct QuestionKey: Hashable {
        package let processID: String
        package let runtimeID: String
        package let conversationID: String
    }

    private struct QuestionCall {
        package var turnID: UUID?
        package let offset: off_t
    }

    private struct QuestionRecords {
        package var resolved: Set<String> = []
        package var calls: [String: QuestionCall] = [:]
        package var end: off_t
    }

    private struct QuestionScan {
        package let writer: Rollout
        package var ids: Set<String> = []
        package var resolved: Set<String> = []
        package var calls: [String: QuestionCall] = [:]
        package var offset: off_t = 0
        package var modified = timespec()
    }

    private var questionScans: [QuestionKey: QuestionScan] = [:]

    package func resolvedQuestionIDs(processID: String, runtimeID: String, conversationID: String, questionIDs: [String]) -> [String] {
        let key = QuestionKey(processID: processID, runtimeID: runtimeID, conversationID: conversationID)
        let prefix = conversationID + ":"
        let ids = Set(questionIDs.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
        guard !ids.isEmpty else {
            questionScans.removeValue(forKey: key)
            return []
        }
        guard
            !Task.isCancelled, let pid = Int32(processID), let conversation = UUID(uuidString: conversationID),
            AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID,
            let writer = activeRollout(pid: pid, conversationID: conversation), let header = readHeader(writer),
            Self.sessionID(header: header, path: writer.path, allowsNativeChat: writer.nativeChat) == conversationID,
            let fd = openRollout(writer) else { return [] }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0 else { return [] }
        var scan = questionScans[key] ?? QuestionScan(writer: writer)
        if
            scan.writer != writer || before.st_size < scan.offset ||
            (before.st_size == scan.offset && (before.st_mtimespec.tv_sec != scan.modified.tv_sec || before.st_mtimespec.tv_nsec != scan.modified.tv_nsec)) {
            scan = QuestionScan(writer: writer)
        }
        let changed = before.st_size != scan.offset || before.st_mtimespec.tv_sec != scan.modified.tv_sec || before.st_mtimespec.tv_nsec != scan.modified.tv_nsec
        // A question hook can arrive before its native call has been flushed.
        let unlocated = ids.subtracting(scan.calls.keys).subtracting(scan.resolved)
        let newIDs = ids.subtracting(scan.ids).union(changed ? unlocated : [])
        let existing = scanQuestionRecords(fd, from: scan.offset, to: before.st_size, ids: ids.subtracting(newIDs), locatingCalls: false, calls: scan.calls)
        let added = scanQuestionRecords(fd, from: 0, to: before.st_size, ids: newIDs, locatingCalls: true)
        guard let existing, let added else { return [] }
        // Replays need the call's owning turn and position before checking for an end.
        // An earlier completion can reuse the same native turn ID.
        let ownedCalls = added.calls.filter { $0.value.turnID != nil }
        let completed: QuestionRecords?
        if let start = ownedCalls.values.map(\.offset).min() {
            completed = scanQuestionRecords(fd, from: start, to: before.st_size, ids: Set(ownedCalls.keys), locatingCalls: false, calls: ownedCalls)
        } else {
            completed = .init(end: scan.offset)
        }
        var after = stat()
        guard
            !Task.isCancelled, fstat(fd, &after) == 0, after.st_size == before.st_size,
            after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec, after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
            AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID,
            activeRollout(pid: pid, conversationID: conversation) == writer, readHeader(writer) == header,
            let completed else { return [] }
        scan.ids = ids
        scan.resolved = scan.resolved.intersection(ids).union(existing.resolved).union(added.resolved).union(completed.resolved)
        scan.calls = scan.calls.filter { ids.contains($0.key) }.merging(added.calls) { _, new in new }
        scan.offset = max(existing.end, added.end, completed.end)
        scan.modified = before.st_mtimespec
        // Retain only small cursors, bounded even as processes and conversations close.
        if questionScans[key] == nil, questionScans.count >= 32 {
            questionScans.removeAll()
        }
        questionScans[key] = scan
        return scan.resolved.sorted().map { prefix + $0 }
    }

    private func scanQuestionRecords(_ fd: Int32, from start: off_t, to end: off_t, ids: Set<String>, locatingCalls: Bool, calls: [String: QuestionCall] = [:]) -> QuestionRecords? {
        guard !ids.isEmpty else { return .init(end: start) }
        var remaining = ids
        var result = QuestionRecords(end: start)
        var chunkEnd = end
        var recordEnd: off_t?, completeEnd: off_t?
        let boundary = max(0, start - 1)
        while chunkEnd > boundary {
            let offset = max(boundary, chunkEnd - off_t(Self.completionLimit))
            guard !Task.isCancelled, let bytes = readChunk(fd, from: offset, to: chunkEnd) else { return nil }
            for index in bytes.indices.reversed() where bytes[index] == 10 {
                let newline = offset + off_t(index)
                if completeEnd == nil {
                    completeEnd = newline + 1
                }
                defer { recordEnd = newline }
                guard let recordEnd, newline + 1 < recordEnd else { continue }
                let line: Data?
                if recordEnd - newline - 1 > Self.completionLimit {
                    line = readSplitRecord(fd, from: newline + 1, to: recordEnd)
                } else {
                    line = recordEnd <= chunkEnd ? bytes[(index + 1)..<Int(recordEnd - offset)] : readChunk(fd, from: newline + 1, to: recordEnd)
                }
                guard
                    let line, let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                    let payload = record["payload"] as? [String: Any] else { continue }
                let recordType = record["type"] as? String
                let type = payload["type"] as? String
                let turn = (payload["turn_id"] as? String).flatMap(UUID.init(uuidString:))
                if
                    !locatingCalls, recordType == "event_msg", let turn,
                    ["task_complete", "turn_complete", "turn_aborted"].contains(type ?? ""),
                    payload["has_pending_work"] as? Bool != true {
                    for (id, call) in calls where ids.contains(id) && call.turnID == turn && call.offset < newline + 1 {
                        result.resolved.insert(id)
                    }
                }
                if
                    locatingCalls, let turn,
                    recordType == "turn_context" || (recordType == "event_msg" && ["task_started", "turn_started"].contains(type ?? "")) {
                    for id in result.calls.keys where result.calls[id]?.turnID == nil {
                        result.calls[id]?.turnID = turn
                        remaining.remove(id)
                    }
                    if remaining.isEmpty {
                        result.end = completeEnd ?? start
                        return result
                    }
                }
                guard recordType == "response_item", let id = payload["call_id"] as? String, ids.contains(id) else { continue }
                if type == "function_call_output", let output = payload["output"] as? String {
                    let output = output.trimmingCharacters(in: .whitespacesAndNewlines)
                    let message = "request_user_input was cancelled before receiving a response"
                    if output == message || output.wholeMatch(of: /aborted by user after [0-9]+\.[0-9]s/) != nil {
                        result.resolved.insert(id)
                        remaining.remove(id)
                    }
                }
                if
                    locatingCalls, type == "function_call", result.calls[id] == nil,
                    ["request_user_input", "functions.request_user_input", "request_user_input_async", "functions.request_user_input_async", "AskUserQuestion"].contains(payload["name"] as? String ?? "") {
                    result.calls[id] = .init(offset: newline + 1)
                }
                if locatingCalls, remaining.isEmpty {
                    result.end = completeEnd ?? start
                    return result
                }
            }
            chunkEnd = offset
        }
        result.end = completeEnd ?? start
        return result
    }

    package func sessionID(processID: String, runtimeID: String) -> String? {
        currentSessionID(processID: processID, runtimeID: runtimeID)
    }

    private nonisolated func currentSessionID(processID: String, runtimeID: String) -> String? {
        guard
            !Task.isCancelled, let pid = Int32(processID),
            AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID,
            let before = activeRollout(pid: pid, excludingSubagents: true),
            let header = readHeader(before),
            let id = Self.sessionID(header: header, path: before.path, allowsNativeChat: before.nativeChat),
            !Task.isCancelled,
            AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID,
            activeRollout(pid: pid, excludingSubagents: true) == before
        else { return nil }
        return id
    }

    package func navigationSessionID(processID: String, runtimeID: String) -> String? {
        navigationSessionIDAtLaunch(processID: processID, runtimeID: runtimeID)
    }

    /// Empty means a verified process without a conversation yet; nil also covers ambiguity.
    package nonisolated func navigationSessionIDAtLaunch(processID: String, runtimeID: String) -> String? {
        if let selected = currentSessionID(processID: processID, runtimeID: runtimeID) {
            return selected
        }
        guard
            !Task.isCancelled, let pid = Int32(processID),
            AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID,
            CodexNativeChatBinding.read(processID: pid, runtimeID: runtimeID) == nil,
            writableRollouts(pid: pid)?.isEmpty == true,
            writableRollouts(pid: pid)?.isEmpty == true,
            AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID else { return nil }
        return ""
    }

    package func turnCompleted(processID: String, runtimeID: String) -> Bool {
        hasCompletedTurn(processID: processID, runtimeID: runtimeID)
    }

    package func turnAbortedOrFailed(processID: String, runtimeID: String, conversationID: String, turnID: UUID) -> Bool {
        turnEnded(processID: processID, runtimeID: runtimeID, conversationID: conversationID, turnID: turnID, requireFailure: true)
    }

    package func turnEnded(processID: String, runtimeID: String, conversationID: String, turnID: UUID, requireFailure: Bool = false) -> Bool {
        guard let sessionID = UUID(uuidString: conversationID) else { return false }
        return hasCompletedTurn(processID: processID, runtimeID: runtimeID, conversationID: sessionID, scan: .init(expectedTurnID: turnID, requireFailure: requireFailure))
    }

    private func hasCompletedTurn(processID: String, runtimeID: String, conversationID: UUID? = nil, scan: TurnCompletion? = nil) -> Bool {
        guard
            !Task.isCancelled, let pid = Int32(processID),
            AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID,
            let writer = activeRollout(pid: pid, conversationID: conversationID),
            let header = readHeader(writer),
            let sessionID = Self.sessionID(header: header, path: writer.path, allowsNativeChat: writer.nativeChat),
            conversationID == nil || UUID(uuidString: sessionID) == conversationID,
            readCompletion(writer, scan: scan),
            !Task.isCancelled,
            AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID,
            activeRollout(pid: pid, conversationID: conversationID) == writer,
            conversationID == nil || readHeader(writer) == header
        else { return false }
        return true
    }

    /// Authenticated receipts already name a conversation. Verify that exact
    /// CLI writer even when /new has retained a previous conversation's file.
    package func ownsSession(processID: String, runtimeID: String, conversationID: String) -> Bool {
        transcriptPath(processID: processID, runtimeID: runtimeID, conversationID: conversationID) != nil
    }

    package func transcriptPath(processID: String, runtimeID: String, conversationID: String) -> String? {
        guard
            !Task.isCancelled, let pid = Int32(processID), let id = UUID(uuidString: conversationID),
            AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID,
            let writer = activeRollout(pid: pid, conversationID: id),
            let header = readHeader(writer),
            Self.sessionID(header: header, path: writer.path, allowsNativeChat: writer.nativeChat) == conversationID,
            !Task.isCancelled,
            AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID,
            activeRollout(pid: pid, conversationID: id) == writer
        else { return nil }
        return writer.path
    }

    private struct Rollout: Equatable {
        package let path: String
        package let device: UInt32
        package let inode: UInt64
        package var nativeChat = false
    }

    private nonisolated func activeRollout(pid: Int32, conversationID: UUID? = nil, excludingSubagents: Bool = false) -> Rollout? {
        let native = AgentSessionIdentityClient.processRuntimeID(String(pid)).flatMap {
            CodexNativeChatBinding.read(processID: pid, runtimeID: $0)
        }
        guard let writers = writableRollouts(pid: native?.serverPID ?? pid) else { return nil }
        var conversation = conversationID
        if let native {
            guard let selected = native.conversationID.flatMap(UUID.init(uuidString:)), conversation == nil || conversation == selected else { return nil }
            conversation = selected
        }
        var matches = writers.filter { conversation == nil || Self.filenameID($0.path) == conversation }
        if excludingSubagents {
            // Only identity discovery skips verified children; idle checks
            // retain their existing writer ambiguity checks.
            matches.removeAll { rollout in
                guard let header = readHeader(rollout), let metadata = Self.sessionMetadata(header: header, path: rollout.path) else { return false }
                return metadata.isSubagent
            }
        }
        guard let first = matches.first, matches.allSatisfy({ $0 == first }) else { return nil }
        var writer = first
        writer.nativeChat = native != nil
        return writer
    }

    private nonisolated func writableRollouts(pid: Int32) -> [Rollout]? {
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Self.descriptorLimit)
        let capacity = descriptors.count * MemoryLayout<proc_fdinfo>.stride
        let size = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard size > 0, size < capacity, Int(size) % MemoryLayout<proc_fdinfo>.stride == 0 else { return nil }
        var result: [Rollout] = []
        for descriptor in descriptors.prefix(Int(size) / MemoryLayout<proc_fdinfo>.stride) {
            guard descriptor.proc_fdtype == PROX_FDTYPE_VNODE else { continue }
            var info = vnode_fdinfowithpath()
            guard
                proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout.size(ofValue: info))) == MemoryLayout.size(ofValue: info),
                info.pfi.fi_openflags & UInt32(FWRITE) != 0,
                info.pvip.vip_vi.vi_stat.vst_mode & UInt16(S_IFMT) == UInt16(S_IFREG)
            else { continue }
            let path = withUnsafeBytes(of: info.pvip.vip_path) {
                String(bytes: $0.prefix(while: { $0 != 0 }), encoding: .utf8)
            }
            guard let path, Self.filenameID(path) != nil else { continue }
            let candidate = Rollout(path: path, device: info.pvip.vip_vi.vi_stat.vst_dev, inode: info.pvip.vip_vi.vi_stat.vst_ino)
            result.append(candidate)
        }
        return result
    }

    private nonisolated func openRollout(_ rollout: Rollout) -> Int32? {
        let fd = open(rollout.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard
            fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            UInt32(bitPattern: info.st_dev) == rollout.device, info.st_ino == rollout.inode
        else {
            close(fd)
            return nil
        }
        return fd
    }

    private nonisolated func readHeader(_ rollout: Rollout) -> Data? {
        guard let fd = openRollout(rollout) else { return nil }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: Self.headerLimit + 1)
        let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard count > 0, let newline = bytes.prefix(count).firstIndex(of: 10), newline <= Self.headerLimit else { return nil }
        return Data(bytes[..<newline])
    }

    private func readCompletion(_ rollout: Rollout, scan: TurnCompletion?) -> Bool {
        guard let fd = openRollout(rollout) else { return false }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_size > 0 else { return false }
        let matches: Bool
        if var scan {
            matches = readTurnEnd(fd, end: before.st_size, scan: &scan)
        } else {
            let offset = max(0, before.st_size - off_t(Self.completionLimit))
            guard let bytes = readChunk(fd, from: offset, to: before.st_size) else { return false }
            matches = Self.lastTurnCompleted(bytes, startsAtBeginning: offset == 0)
        }
        var after = stat()
        return matches && fstat(fd, &after) == 0 && after.st_size == before.st_size
            && after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec
            && after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
    }

    private func readTurnEnd(_ fd: Int32, end: off_t, scan: inout TurnCompletion) -> Bool {
        var chunkEnd = end
        var recordEnd: off_t?
        while chunkEnd > 0 {
            let offset = max(0, chunkEnd - off_t(Self.completionLimit))
            guard !Task.isCancelled, let bytes = readChunk(fd, from: offset, to: chunkEnd) else { return false }
            if chunkEnd == end, bytes.last != 10 {
                return false
            }
            for index in bytes.indices.reversed() where bytes[index] == 10 {
                let newline = offset + off_t(index)
                defer { recordEnd = newline }
                guard let recordEnd, newline + 1 < recordEnd else { continue }
                // Reread a split record from its start to validate the JSON while discarding large bodies.
                let line = recordEnd <= chunkEnd
                    ? bytes[(index + 1)..<Int(recordEnd - offset)]
                    : readSplitRecord(fd, from: newline + 1, to: recordEnd)
                guard let line else { return false }
                if let result = scan.consume(line) {
                    return result
                }
            }
            chunkEnd = offset
        }
        // The first line is the separately verified session header.
        return false
    }

    private func readSplitRecord(_ fd: Int32, from start: off_t, to end: off_t) -> Data? {
        var record = AgentWorkflowTranscriptRecord(turnMetadataOnly: true, retainTurnErrorPresence: true)
        var offset = start
        do {
            while offset < end {
                let next = min(end, offset + off_t(Self.completionLimit))
                guard !Task.isCancelled, let bytes = readChunk(fd, from: offset, to: next) else { return nil }
                try record.append(bytes)
                offset = next
            }
            return try record.finish()
        } catch {
            return nil
        }
    }

    private func readChunk(_ fd: Int32, from offset: off_t, to end: off_t) -> Data? {
        var bytes = Data(count: Int(end - offset))
        let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, offset) }
        return count == bytes.count ? bytes : nil
    }

    package static func lastTurnCompleted(_ data: Data, startsAtBeginning: Bool = true, abortedOrFailedTurnID: UUID? = nil) -> Bool {
        // A partial append may be a newer task start. Never fall back to an
        // older completion when the latest record is incomplete or malformed.
        guard data.count <= completionLimit, data.last == 10 else { return false }
        var lines = data.split(separator: 10)
        if !startsAtBeginning, !lines.isEmpty {
            lines.removeFirst()
        }
        var scan = TurnCompletion(expectedTurnID: abortedOrFailedTurnID, requireFailure: abortedOrFailedTurnID != nil)
        for line in lines.reversed() {
            if let result = scan.consume(line) {
                return result
            }
        }
        return false
    }

    private struct TurnCompletion {
        private struct Record: Decodable {
            package struct Payload: Decodable {
                package let type: String?
                package let turn_id: String?
            }

            package let type: String
            package let payload: Payload
        }

        private struct FailedCompletion: Decodable {
            package struct Payload: Decodable {
                package struct ErrorDetails: Decodable {
                    package let message: String

                    package init(from decoder: any Decoder) throws {
                        if let single = try? decoder.singleValueContainer(), let text = try? single.decode(String.self) {
                            self.message = text
                            return
                        }
                        let container = try decoder.container(keyedBy: CodingKeys.self)
                        self.message = try container.decode(String.self, forKey: .message)
                    }

                    private enum CodingKeys: String, CodingKey {
                        case message
                    }
                }

                package let error: ErrorDetails
            }

            package let payload: Payload

            package var hasMessage: Bool {
                !payload.error.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }

        package let expectedTurnID: UUID?
        package let requireFailure: Bool
        package var completedTurn: UUID?

        /// Continue only until the latest turn boundary or contradictory evidence.
        package mutating func consume(_ line: Data) -> Bool? {
            guard let record = try? JSONDecoder().decode(Record.self, from: line) else { return false }
            if record.type == "turn_context" {
                guard let id = record.payload.turn_id.flatMap(UUID.init(uuidString:)), id == completedTurn else { return false }
            }
            guard record.type == "event_msg" else {
                guard completedTurn != nil else { return false }
                return nil
            }
            switch record.payload.type {
            case "task_complete",
                 "turn_complete",
                 "turn_aborted":
                guard let id = record.payload.turn_id.flatMap(UUID.init(uuidString:)), completedTurn == nil || completedTurn == id else { return false }
                if let expectedTurnID, completedTurn == nil {
                    guard id == expectedTurnID else { return false }
                    if
                        requireFailure, record.payload.type != "turn_aborted",
                        (try? JSONDecoder().decode(FailedCompletion.self, from: line))?.hasMessage != true {
                        return false
                    }
                }
                completedTurn = id
            case "task_started",
                 "turn_started":
                return completedTurn != nil && record.payload.turn_id.flatMap(UUID.init(uuidString:)) == completedTurn
            default:
                let isThreadSettings = expectedTurnID != nil && record.payload.type == "thread_settings_applied"
                guard completedTurn != nil || record.payload.type == "token_count" || isThreadSettings else { return false }
                if let raw = record.payload.turn_id {
                    guard let id = UUID(uuidString: raw), id == completedTurn else { return false }
                }
            }
            return nil
        }
    }

    package static func sessionID(header: Data, path: String, allowsNativeChat: Bool = false) -> String? {
        guard
            let metadata = sessionMetadata(header: header, path: path),
            metadata.source == .string("cli") || (allowsNativeChat && metadata.source == .string("vscode") && metadata.originator == "codex-tui")
        else { return nil }
        return metadata.id
    }

    private struct SessionMetadata: Decodable {
        package let id: String
        package let source: JSONValue
        package let originator: String?

        package var isSubagent: Bool {
            guard case let .object(source) = source, source.count == 1 else { return false }
            switch source["subagent"] {
            case let .string(kind): return ["review", "compact", "memory_consolidation"].contains(kind)
            case let .object(kind):
                guard kind.count == 1 else { return false }
                if kind["other"]?.stringValue != nil {
                    return true
                }
                guard
                    let spawn = kind["thread_spawn"]?.objectValue,
                    let parent = spawn["parent_thread_id"]?.stringValue, UUID(uuidString: parent) != nil,
                    let depth = spawn["depth"]?.intValue, Int32(exactly: depth) != nil,
                    spawn["agent_role"] == nil || spawn["agent_type"] == nil else { return false }
                for key in ["agent_nickname", "agent_role", "agent_type"] {
                    if let value = spawn[key], value != .null, value.stringValue == nil {
                        return false
                    }
                }
                if let value = spawn["agent_path"], value != .null {
                    guard let path = value.stringValue, Self.validAgentPath(path) else { return false }
                }
                return true
            default: return false
            }
        }

        private static func validAgentPath(_ path: String) -> Bool {
            if path == "/morpheus" {
                return true
            }
            let segments = path.split(separator: "/", omittingEmptySubsequences: false)
            guard segments.count >= 2, segments[0].isEmpty, segments[1] == "root" else { return false }
            return segments.dropFirst(2).allSatisfy { segment in
                !segment.isEmpty && segment != "root" && segment.utf8.allSatisfy {
                    (97...122).contains($0) || (48...57).contains($0) || $0 == 95
                }
            }
        }
    }

    private static func sessionMetadata(header: Data, path: String) -> SessionMetadata? {
        struct Record: Decodable {
            let type: String
            let payload: SessionMetadata
        }
        guard
            header.count <= headerLimit,
            let filenameID = filenameID(path),
            let record = try? JSONDecoder().decode(Record.self, from: header),
            record.type == "session_meta",
            UUID(uuidString: record.payload.id) == filenameID
        else { return nil }
        return record.payload
    }

    private static func filenameID(_ path: String) -> UUID? {
        let name = URL(fileURLWithPath: path).lastPathComponent
        guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") else { return nil }
        let stem = name.dropLast(6)
        // A resumed Codex thread adds the rollout UUID after the thread UUID.
        if let separator = stem.firstIndex(of: "_") {
            guard UUID(uuidString: String(stem[stem.index(after: separator)...])) != nil else { return nil }
            return UUID(uuidString: String(stem[..<separator].suffix(36)))
        }
        return UUID(uuidString: String(stem.suffix(36)))
    }
}
