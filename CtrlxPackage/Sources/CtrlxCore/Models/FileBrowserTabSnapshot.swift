import Foundation

public struct FileBrowserTabSnapshot: Codable, Sendable, Hashable {
    public let id: UUID
    public let path: String
    public let includeHidden: Bool
    public let expanded: [String]
    public let selectedFile: String?
    public var hostOwned: Bool?
    public var sourceRoomID: UUID?

    public init(
        id: UUID,
        path: String,
        includeHidden: Bool,
        expanded: [String],
        selectedFile: String?,
        hostOwned: Bool? = nil,
        sourceRoomID: UUID? = nil
    ) {
        self.id = id
        self.path = path
        self.includeHidden = includeHidden
        self.expanded = expanded
        self.selectedFile = selectedFile
        self.hostOwned = hostOwned
        self.sourceRoomID = sourceRoomID
    }
}
