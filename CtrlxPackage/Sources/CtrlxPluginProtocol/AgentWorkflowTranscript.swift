import CtrlxNetworking
import Foundation

public enum AgentWorkflowTranscriptOutcome: Equatable, Sendable {
    case succeeded(String)
    case failed(String)
    case interrupted(String)

    public var failureReason: String? {
        switch self {
        case let .failed(reason),
             let .interrupted(reason): reason
        case .succeeded: nil
        }
    }
}

public struct AgentTurnActivity: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case update
        case command
        case file
        case search
        case tool
    }

    public let id: String
    public let kind: Kind
    public let text: String
    public let sequence: Int?
    public var timestamp: Date?
    public let hasAlignedSequence: Bool?

    public static func parseTimestamp(_ value: String?) -> Date? {
        guard let value else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
            ?? (try? Date.ISO8601FormatStyle().parse(value))
    }
}

/// Bounded, display-only events from one native turn. Never carries raw tool
/// inputs, outputs or model reasoning.
public struct AgentTurnActivityLog: Sendable {
    public static let maximumEntries = 18
    private let savedSequences: [String: Int]
    private let latestSavedSequence: Int
    private var recorded: [AgentTurnActivity] = []
    public var trackedEvictionIDs: Set<String> {
        didSet { evictedActivityIDs.formIntersection(trackedEvictionIDs) }
    }

    public private(set) var evictedActivityIDs: Set<String> = []
    /// Monotonic set of activity kinds observed in this turn before any 18-entry display truncation.
    public private(set) var recordedKinds: Set<AgentTurnActivity.Kind> = []
    /// Independent of display kind classification: true whenever any native command,
    /// file, search, or tool execution was observed in this turn.
    public private(set) var recordedExecutionActivity = false
    private var sequence = 0
    private var lastSharedSequence: Int?
    private var isAppending = false

    public init(aligningWith saved: [AgentTurnActivity] = []) {
        let sequences = Dictionary(saved.enumerated().map { ($1.id, $1.sequence ?? ($0 + 1)) }, uniquingKeysWith: max)
        self.savedSequences = sequences
        self.latestSavedSequence = sequences.values.max() ?? 0
        self.trackedEvictionIDs = Set(saved.suffix(Self.maximumEntries).map(\.id))
    }

    public var entries: [AgentTurnActivity] {
        // Later matches can establish more of the replayed history. Only the
        // suffix after the last match continues beyond the saved sequence.
        guard let lastSharedSequence else { return recorded }
        let shift = max(0, latestSavedSequence - lastSharedSequence)
        return recorded.map { entry in
            guard let sequence = entry.sequence, sequence > lastSharedSequence else { return entry }
            return .init(id: entry.id, kind: entry.kind, text: entry.text, sequence: sequence + shift, timestamp: entry.timestamp, hasAlignedSequence: true)
        }
    }

    public mutating func beginAppending() {
        isAppending = true
        if lastSharedSequence == nil {
            sequence = max(sequence, latestSavedSequence)
        }
    }

    public mutating func recordExecution() {
        recordedExecutionActivity = true
    }

    public mutating func record(id: String, kind: AgentTurnActivity.Kind, text: String, timestamp: Date? = nil) {
        if kind != .update {
            recordedExecutionActivity = true
        }
        guard !id.isEmpty, id.utf8.count <= 256, !recorded.contains(where: { $0.id == id }) else { return }
        let preview = String(String.UnicodeScalarView(text.unicodeScalars.prefix(360).filter {
            !CharacterSet.controlCharacters.contains($0) || $0 == "\n"
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !preview.isEmpty else { return }
        recordedKinds.insert(kind)
        if recorded.count == Self.maximumEntries {
            let evicted = recorded.removeFirst().id
            if trackedEvictionIDs.contains(evicted) {
                evictedActivityIDs.insert(evicted)
            }
        }
        evictedActivityIDs.remove(id)
        sequence += 1
        if let savedSequence = savedSequences[id] {
            sequence = max(sequence, savedSequence)
            lastSharedSequence = sequence
        }
        recorded.append(.init(id: id, kind: kind, text: preview, sequence: sequence, timestamp: timestamp, hasAlignedSequence: isAppending ? true : nil))
    }
}

/// Consume complete JSONL records in file order. A partial trailing record is
/// retained by the reader, never interpreted as an empty or completed answer.
public protocol AgentWorkflowTranscriptParser: Sendable {
    /// Cheap byte markers locate candidate records without decoding old history.
    var startMarkers: [String] { get }
    var readsSessionHeader: Bool { get }
    /// A durable native completion, independent of a Stop callback lost on restart.
    var recoveredCompletion: AgentWorkflowTranscriptOutcome? { get }
    /// Whether a nil recovery result also invalidates earlier terminal records.
    var tracksCompletionAtEnd: Bool { get }
    var activity: [AgentTurnActivity] { get }
    var evictedActivityIDs: Set<String> { get }
    var recordedActivityKinds: Set<AgentTurnActivity.Kind> { get }
    var recordedExecutionActivity: Bool { get }
    mutating func trackActivityEvictions(for ids: Set<String>)
    mutating func captureActivity(aligningWith saved: [AgentTurnActivity])
    mutating func beginAppendingActivity()
    mutating func bindTranscriptPath(_ path: String)
    func isTurnStart(_ line: Data) throws -> Bool
    mutating func submittedTurnID(in line: Data) throws -> String?
    mutating func resumedTurnID(in line: Data) throws -> String?
    /// Native user input, excluding generated tool results and hook feedback.
    func submittedInput(in line: Data) throws -> String?
    var submissionRejectionMarker: String? { get }
    func rejectsSubmission(_ line: Data, during: Range<Date>) throws -> Bool
    /// Update Stop text without resetting the turn; return matching evidence
    /// already consumed so a late callback or inspection retry needs no replay.
    mutating func updateCandidate(_ candidate: String) -> AgentWorkflowTranscriptOutcome?
    /// True when a transient external verification (such as a locked native DB)
    /// is still pending on this parser and may settle on a later recheck.
    var hasPendingVerification: Bool { get }
    /// Re-verify any deferred external checks (e.g. a transiently locked native DB)
    /// without re-reading already consumed JSONL bytes.
    mutating func recheckPendingVerification() -> AgentWorkflowTranscriptOutcome?
    mutating func consume(_ line: Data) throws -> AgentWorkflowTranscriptOutcome?
}

public extension AgentWorkflowTranscriptParser {
    var tracksCompletionAtEnd: Bool {
        false
    }

    var activity: [AgentTurnActivity] {
        []
    }

    var evictedActivityIDs: Set<String> {
        []
    }

    var recordedActivityKinds: Set<AgentTurnActivity.Kind> {
        Set(activity.map(\.kind))
    }

    var recordedExecutionActivity: Bool {
        recordedActivityKinds.contains { $0 != .update }
    }

    mutating func trackActivityEvictions(for _: Set<String>) { }

    mutating func captureActivity() {
        captureActivity(aligningWith: [])
    }

    mutating func captureActivity(aligningWith _: [AgentTurnActivity]) { }

    mutating func bindTranscriptPath(_: String) { }

    mutating func beginAppendingActivity() { }

    var hasPendingVerification: Bool {
        false
    }

    mutating func recheckPendingVerification() -> AgentWorkflowTranscriptOutcome? {
        nil
    }

    var recoveredCompletion: AgentWorkflowTranscriptOutcome? {
        nil
    }

    var startMarkers: [String] {
        []
    }

    var readsSessionHeader: Bool {
        false
    }

    func isTurnStart(_: Data) throws -> Bool {
        false
    }

    mutating func submittedTurnID(in _: Data) throws -> String? {
        nil
    }

    mutating func resumedTurnID(in line: Data) throws -> String? {
        try submittedTurnID(in: line)
    }

    func submittedInput(in _: Data) throws -> String? {
        nil
    }

    var submissionRejectionMarker: String? {
        nil
    }

    func rejectsSubmission(_: Data, during _: Range<Date>) throws -> Bool {
        false
    }
}

/// Optional capability implemented by native Agent plugins. The Host owns I/O
/// and scheduling; each core owns its provider's durable completion semantics.
public protocol AgentWorkflowProviding: Actor {
    nonisolated var workflowCapabilities: AgentWorkflowCapabilities { get }
    nonisolated var workflowComposer: AgentWorkflowComposer { get }
    nonisolated var workflowCLIVersionSupport: String? { get }
    nonisolated func supportsWorkflowCLI(_ version: String) -> Bool
    nonisolated func workflowTranscript(
        conversationID: String,
        nativeTurnID: String,
        prompt: String,
        candidate: String
    ) -> any AgentWorkflowTranscriptParser
}

/// Distinguishes fresh CtrlX launches, Native Forks, and session Resumes so
/// each plugin verifies the exact expected startup invocation before confirming
/// a persisted folder-trust prompt.
public enum AgentFolderTrustLaunchMode: Equatable, Sendable {
    case fresh
    case fork(conversationID: String)
    case resume(conversationID: String)
}

/// Exact directory comparison with macOS root system symlink aliases only
/// (`/tmp`, `/var`, `/etc` <-> `/private/...`). Arbitrary symlinks are never expanded.
public enum AgentFolderTrustPath {
    public static func normalizeMacOSSystemAlias(_ path: String) -> String {
        for prefix in ["/tmp", "/var", "/etc"] {
            if path == prefix || path.hasPrefix(prefix + "/") {
                return "/private" + path
            }
        }
        return path
    }

    public static func macOSSystemAliasCandidates(_ path: String) -> [String] {
        for prefix in ["/tmp", "/var", "/etc"] {
            if path == prefix || path.hasPrefix(prefix + "/") {
                return [path, "/private" + path]
            }
            let privatePrefix = "/private" + prefix
            if path == privatePrefix || path.hasPrefix(privatePrefix + "/") {
                return [path, String(path.dropFirst("/private".count))]
            }
        }
        return [path]
    }

    public static func matches(_ lhs: String, _ rhs: String) -> Bool {
        if lhs.utf8.elementsEqual(rhs.utf8) {
            return true
        }
        return normalizeMacOSSystemAlias(lhs).utf8.elementsEqual(normalizeMacOSSystemAlias(rhs).utf8)
    }

    /// Reconstructs terminal-wrapped directory lines against `expected` without
    /// collapsing interior spaces. At each wrap boundary, accepts either a mid-token
    /// split (0 spaces) or a space-boundary wrap (1 space). System alias equivalence
    /// is applied only to the complete `expected` path, never to a single wrapped prefix.
    public static func matchesWrappedDirectory(_ pathLines: [String], expected: String) -> Bool {
        guard !pathLines.isEmpty, pathLines.count <= 16 else { return false }
        if pathLines.count == 1 {
            return matches(pathLines[0], expected)
        }
        return macOSSystemAliasCandidates(expected).contains { target in
            matchesRawWrappedDirectory(pathLines, target: target)
        }
    }

    private static func matchesRawWrappedDirectory(_ pathLines: [String], target: String) -> Bool {
        var remaining = target[...]
        for (offset, segment) in pathLines.enumerated() {
            if offset > 0 {
                if remaining.hasPrefix(segment) {
                    // Mid-token wrap (no space consumed).
                } else if remaining.first == " ", remaining.dropFirst().hasPrefix(segment) {
                    // Space-boundary wrap (single space consumed).
                    remaining = remaining.dropFirst()
                } else {
                    return false
                }
            } else {
                guard remaining.hasPrefix(segment) else { return false }
            }
            remaining = remaining.dropFirst(segment.count)
        }
        return remaining.isEmpty
    }
}

/// Recognition only. The Host must independently authorize the folder for this recovery.
public protocol AgentStartupFolderTrustProviding: AgentPromptProviding {
    nonisolated func isStartupFolderTrust(_ lines: [String], directory: String) -> Bool
    nonisolated func isFolderTrustResume(_ invocation: AgentResumeInvocation, conversationID: String, directory: String) -> Bool
    nonisolated func isFolderTrustLaunch(_ invocation: AgentResumeInvocation, mode: AgentFolderTrustLaunchMode, directory: String) -> Bool
}

public extension AgentStartupFolderTrustProviding {
    nonisolated func isFolderTrustLaunch(_ invocation: AgentResumeInvocation, mode: AgentFolderTrustLaunchMode, directory: String) -> Bool {
        switch mode {
        case let .resume(conversationID):
            isFolderTrustResume(invocation, conversationID: conversationID, directory: directory)
        case .fresh,
             .fork:
            false
        }
    }
}

public extension AgentWorkflowProviding {
    nonisolated var workflowCLIVersionSupport: String? {
        nil
    }

    nonisolated func supportsWorkflowCLI(_: String) -> Bool {
        false
    }

    /// Version admission is separate from native hook and instance validation.
    nonisolated func workflowRuntimeIssue(cliVersion: String?) -> String? {
        guard let cliVersion, !cliVersion.isEmpty else {
            // CLI upgrades can remove the executable while its Agent is still running.
            return nil
        }
        guard supportsWorkflowCLI(cliVersion) else {
            return "Workflows do not support \(cliVersion)."
                + (workflowCLIVersionSupport.map { " Supported range: \($0)." } ?? " This plugin has no supported workflow CLI versions.")
        }
        return nil
    }
}
