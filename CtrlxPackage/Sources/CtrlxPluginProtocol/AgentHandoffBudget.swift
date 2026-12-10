import Foundation

/// Latest native context occupancy, never cumulative session billing counters.
public struct AgentContextUsage: Codable, Equatable, Sendable {
    public let model: String?
    public let windowTokens: Int?
    public let usedTokens: Int?
    public let usedTokensEstimated: Bool

    public init(model: String? = nil, windowTokens: Int? = nil, usedTokens: Int? = nil, usedTokensEstimated: Bool = false) {
        self.model = model
        self.windowTokens = windowTokens.flatMap { $0 > 0 ? $0 : nil }
        self.usedTokens = usedTokens.flatMap { $0 >= 0 ? $0 : nil }
        self.usedTokensEstimated = usedTokensEstimated
    }
}

public struct AgentHandoffBudget: Codable, Equatable, Sendable {
    public let model: String?
    public let byteLimit: Int
    public let windowTokens: Int
    public let usedTokens: Int
    public let reservedTokens: Int
    public let estimated: Bool

    /// One UTF-8 byte per remaining token deliberately overestimates ordinary
    /// prose. Unknown windows use a labelled 128k fallback, never an invented
    /// model-specific capacity. All arithmetic saturates before subtracting.
    public init(usage: AgentContextUsage?, estimatedUsedBytes: Int = 0, maximumInputBytes: Int) {
        let window = usage?.windowTokens ?? 128_000
        let used = min(window, max(0, usage?.usedTokens ?? estimatedUsedBytes))
        let reserve = min(window / 2, max(16_000, window / 4))
        self.model = usage?.model
        self.windowTokens = window
        self.usedTokens = used
        self.reservedTokens = reserve
        self.estimated = usage?.windowTokens == nil || usage?.usedTokens == nil || usage?.usedTokensEstimated == true
        self.byteLimit = min(AgentHandoffBuilder.defaultByteBudget, max(0, maximumInputBytes), max(0, window - used - reserve))
    }
}
