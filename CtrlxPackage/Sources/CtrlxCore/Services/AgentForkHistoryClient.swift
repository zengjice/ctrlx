import CtrlxNetworking
import Dependencies
import DependenciesMacros
import Foundation

public enum AgentForkHistoryLayout: Sendable {
    case codex
    case claude
    case traex

    package var directory: String {
        switch self {
        case .codex: "sessions"
        case .claude: "projects"
        case .traex: "cli/sessions"
        }
    }
}

public struct AgentForkHistoryLocation: Equatable, Sendable {
    public let root: String
    public let filePath: String

    public init(root: String, filePath: String) {
        self.root = root
        self.filePath = filePath
    }
}

@DependencyClient
public struct AgentForkHistoryClient: Sendable {
    public var root: @Sendable (_ sessionID: String, _ roots: [String], _ layout: AgentForkHistoryLayout) async throws -> String
    public var locate: @Sendable (_ sessionID: String, _ roots: [String], _ layout: AgentForkHistoryLayout) async throws -> AgentForkHistoryLocation
}

extension AgentForkHistoryClient: DependencyKey {
    public static let liveValue = Self(
        root: { try await AgentForkHistoryResolver.shared.locate(sessionID: $0, roots: $1, layout: $2).root },
        locate: { try await AgentForkHistoryResolver.shared.locate(sessionID: $0, roots: $1, layout: $2) }
    )
}

private actor AgentForkHistoryResolver {
    package static let shared = AgentForkHistoryResolver()

    package func locate(sessionID: String, roots: [String], layout: AgentForkHistoryLayout) throws -> AgentForkHistoryLocation {
        guard let uuid = UUID(uuidString: sessionID) else { throw AgentForkError("The Agent conversation ID is invalid.") }
        let id = uuid.uuidString.lowercased()
        let files = FileManager.default
        var matchedRoots: Set<String> = []
        var matchedFiles: [String: String] = [:]
        var seenRoots: Set<String> = []
        var canConfirmMissingHistory = true
        for root in roots {
            let trimmedRoot = root.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedRoot.isEmpty, trimmedRoot.hasPrefix("/") else { continue }
            let rootURL = URL(fileURLWithPath: trimmedRoot).resolvingSymlinksInPath()
            guard seenRoots.insert(rootURL.path).inserted else { continue }
            let storage = rootURL.appendingPathComponent(layout.directory).resolvingSymlinksInPath()
            guard storage.path.hasPrefix(rootURL.path + "/") else {
                canConfirmMissingHistory = false
                continue
            }
            do { _ = try files.attributesOfItem(atPath: storage.path) }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { continue }
            catch { throw AgentForkError("The Agent history directory cannot be inspected: \(error.localizedDescription)") }
            var scanError: (any Error)?
            guard
                let entries = files.enumerator(at: storage, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles], errorHandler: { _, error in
                    let error = error as NSError
                    if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoSuchFileError {
                        return true
                    }
                    scanError = error
                    return false
                }) else {
                throw AgentForkError("The Agent history directory cannot be inspected.")
            }
            for case let url as URL in entries {
                try Task.checkCancellation()
                let name = url.lastPathComponent.lowercased()
                let match = layout == .claude ? name == "\(id).jsonl" : name.hasSuffix("-\(id).jsonl")
                guard match else { continue }
                let resolved = url.resolvingSymlinksInPath()
                guard
                    resolved.path.hasPrefix(storage.path + "/"),
                    (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                    canConfirmMissingHistory = false
                    continue
                }
                matchedRoots.insert(rootURL.path)
                if let existing = matchedFiles[resolved.path], existing != rootURL.path {
                    throw AgentForkError("The conversation exists in multiple Agent config directories. Resolve the ambiguity before forking.")
                }
                matchedFiles[resolved.path] = rootURL.path
            }
            if let scanError {
                throw AgentForkError("The Agent history directory cannot be inspected: \(scanError.localizedDescription)")
            }
        }
        guard matchedRoots.count == 1, matchedFiles.count == 1, let match = matchedFiles.first else {
            throw AgentForkError(
                matchedFiles.isEmpty
                    ? "The source conversation history is unavailable. Check this Agent's config directory in Host Settings."
                    : "The conversation exists in multiple Agent config files or directories. Resolve the ambiguity before continuing.",
                reason: matchedFiles.isEmpty && canConfirmMissingHistory ? .historyMissing : nil
            )
        }
        return AgentForkHistoryLocation(root: match.value, filePath: match.key)
    }
}
