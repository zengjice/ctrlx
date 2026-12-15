import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
struct CodexTurnStateClient: Sendable {
    var isIdle: @Sendable (_ processID: String, _ runtimeID: String) async -> Bool = { _, _ in false }
    var turnEnded: @Sendable (_ processID: String, _ runtimeID: String, _ conversationID: String, _ turnID: UUID) async -> Bool = { _, _, _, _ in false }
    var wasAbortedOrFailed: @Sendable (_ processID: String, _ runtimeID: String, _ conversationID: String, _ turnID: UUID) async -> Bool = { _, _, _, _ in false }
    var resolvedQuestionIDs: @Sendable (_ processID: String, _ runtimeID: String, _ conversationID: String, _ questionIDs: [String]) async -> [String] = { _, _, _, _ in [] }
}

extension CodexTurnStateClient: DependencyKey {
    static let liveValue: Self = {
        let reader = CodexProcessSessionReader()
        return Self(
            isIdle: { await reader.turnCompleted(processID: $0, runtimeID: $1) },
            turnEnded: { await reader.turnEnded(processID: $0, runtimeID: $1, conversationID: $2, turnID: $3) },
            wasAbortedOrFailed: { await reader.turnAbortedOrFailed(processID: $0, runtimeID: $1, conversationID: $2, turnID: $3) },
            resolvedQuestionIDs: { await reader.resolvedQuestionIDs(processID: $0, runtimeID: $1, conversationID: $2, questionIDs: $3) }
        )
    }()

    static let testValue = Self(isIdle: { _, _ in false }, turnEnded: { _, _, _, _ in false }, wasAbortedOrFailed: { _, _, _, _ in false }, resolvedQuestionIDs: { _, _, _, _ in [] })
}
