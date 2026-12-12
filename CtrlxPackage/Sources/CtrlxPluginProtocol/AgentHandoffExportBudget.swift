import Foundation

/// Bounds retained decoded history, independently of discarded native payloads
/// such as images and thinking traces. Exporters validate their working sets
/// during streaming, before constructing the final snapshot.
public struct AgentHandoffExportBudget: Sendable {
    private let maximumBytes: Int
    private let maximumRecords: Int
    private var bytes = 0
    private var records = 0

    public init(maximumBytes: Int = 256 * 1_024 * 1_024, maximumRecords: Int = 262_144) {
        self.maximumBytes = max(0, maximumBytes)
        self.maximumRecords = max(0, maximumRecords)
    }

    public mutating func addRecords(_ count: Int) throws {
        guard count >= 0, count <= maximumRecords - records else {
            throw AgentHandoffExportError("The decoded conversation history contains too many records to export safely. Compact the source conversation and try again.")
        }
        records += count
    }

    public mutating func addBytes(_ count: Int) throws {
        guard count >= 0, count <= maximumBytes - bytes else {
            throw AgentHandoffExportError("The decoded conversation history exceeds the safe export memory budget. Compact the source conversation and try again.")
        }
        bytes += count
    }

    public mutating func add(_ text: String?) throws {
        if let text {
            try addBytes(text.utf8.count)
        }
    }

    public mutating func add(_ item: AgentHandoffItem) throws {
        try addRecords(1)
        try add(item.id)
        try add(item.text)
        try add(item.nativeTurnID)
        try add(item.nativeItemID)
        try add(item.sourcePluginID)
        try add(item.sourceConversationID)
        try add(item.status)
        if let paths = item.filePaths {
            try addRecords(paths.count)
            for path in paths {
                try add(path)
            }
        }
    }

    public mutating func add(_ digest: AgentHandoffUserDigest?) throws {
        if let digest {
            try addRecords(1)
            try add(digest.promptSHA256)
            try add(digest.nativeTurnID)
            try add(digest.sourcePluginID)
            try add(digest.sourceConversationID)
            try add(digest.itemID)
        }
    }

    /// AGY recovery retains decoded JSON until the second transcript pass.
    /// Bound its nested containers too, not just the number of top-level rows.
    public mutating func addJSON(_ value: Any) throws {
        try addRecords(1)
        switch value {
        case let text as String:
            try add(text)
        case let object as [String: Any]:
            for (key, value) in object {
                try add(key)
                try addJSON(value)
            }
        case let values as [Any]:
            for value in values {
                try addJSON(value)
            }
        default:
            break
        }
    }
}
