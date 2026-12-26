import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AntigravityPluginCore: AgentSessionTitleProviding {
    public func nativeSessionTitle(for query: AgentSessionTitleQuery) async -> String? {
        guard UUID(uuidString: query.sessionID) != nil else { return nil }
        // Account isolation (D5, R5): require verified process roots, never fall
        // back to another managed account or default root when unknown, and fail
        // closed when ANTIGRAVITY_APP_DATA_DIR relocates the database.
        guard let invocation = query.invocation, let root = Self.verifiedConfigurationRoot(from: invocation) else {
            return nil
        }
        @Dependency(AntigravityNativeStateClient.self) var nativeState
        return try? await nativeState.title(root, query.sessionID)
    }
}
