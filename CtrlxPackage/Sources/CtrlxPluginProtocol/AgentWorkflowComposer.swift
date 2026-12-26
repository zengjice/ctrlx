import Foundation

/// The native plugin describes its empty composer; the Host inspects actual
/// terminal cells before allowing an automatic paste. Unknown layouts fail closed.
public struct AgentWorkflowComposer: Sendable {
    public let usesMediaSummary: Bool
    public let prompt: String
    public let dimPlaceholder: String?
    public let allowsAnyDimPlaceholder: Bool
    public let enclosedByRules: Bool
    public let allowsTitleInTopRule: Bool
    public let allowsContextDividerInBottomRule: Bool
    public let busyFooterBelowHints: [String]
    public let enclosedByLeftBorder: Bool
    public let drawsInverseCursor: Bool
    public let pendingInputHints: [String]
    public let allowsLeadingWhitespace: Bool
    public let placeholderPrefix: String?
    public let placeholderForeground: UInt8?
    public let coloredPlaceholders: [String]
    public let startupBannerPrefix: String?
    public let startupHeaderBusyLine: String?
    public let startupBodyBusyLines: [String]

    public init(prompt: String, dimPlaceholder: String? = nil, allowsAnyDimPlaceholder: Bool = false, enclosedByRules: Bool = false, enclosedByLeftBorder: Bool = false, drawsInverseCursor: Bool = false, pendingInputHints: [String] = [], allowsLeadingWhitespace: Bool = false, placeholderPrefix: String? = nil, placeholderForeground: UInt8? = nil, coloredPlaceholders: [String] = [], allowsTitleInTopRule: Bool = false, allowsContextDividerInBottomRule: Bool = false, busyFooterBelowHints: [String] = [], usesMediaSummary: Bool = false, startupBannerPrefix: String? = nil, startupHeaderBusyLine: String? = nil, startupBodyBusyLines: [String] = []) {
        self.usesMediaSummary = usesMediaSummary
        self.prompt = prompt
        self.dimPlaceholder = dimPlaceholder
        self.allowsAnyDimPlaceholder = allowsAnyDimPlaceholder
        self.enclosedByRules = enclosedByRules
        self.allowsTitleInTopRule = allowsTitleInTopRule
        self.allowsContextDividerInBottomRule = allowsContextDividerInBottomRule
        self.busyFooterBelowHints = busyFooterBelowHints
        self.enclosedByLeftBorder = enclosedByLeftBorder
        self.drawsInverseCursor = drawsInverseCursor
        self.pendingInputHints = pendingInputHints
        self.allowsLeadingWhitespace = allowsLeadingWhitespace
        self.placeholderPrefix = placeholderPrefix
        self.placeholderForeground = placeholderForeground
        self.coloredPlaceholders = coloredPlaceholders
        self.startupBannerPrefix = startupBannerPrefix
        self.startupHeaderBusyLine = startupHeaderBusyLine
        self.startupBodyBusyLines = startupBodyBusyLines
    }
}
