import Foundation

public struct TerminalFileLinkRequest: Hashable, Sendable {
    public let id = UUID()
    public let path: String
    public let paneID: String
    public let hostID: String?
    public let prefersPreview: Bool
    public let opensNewTab: Bool

    public init(path: String, paneID: String, hostID: String?, prefersPreview: Bool = true, opensNewTab: Bool = false) {
        self.path = path
        self.paneID = paneID
        self.hostID = hostID
        self.prefersPreview = prefersPreview
        self.opensNewTab = opensNewTab
    }
}
