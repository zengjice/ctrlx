import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AntigravityPluginCore: AgentSessionTitleProviding {
    public func nativeSessionTitle(for query: AgentSessionTitleQuery) async -> String? {
        guard UUID(uuidString: query.sessionID) != nil else { return nil }
        // Account isolation (D5, R5): require verified process roots, never fall
        // back to another managed account or default root when unknown, and fail
        // closed when ANTIGRAVITY_APP_DATA_DIR relocates the database.
        guard let invocation = query.invocation else { return nil }
        guard invocation.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil else {
            return nil
        }
        let root: String
        if let override = invocation.configurationRoots["ANTIGRAVITY_GEMINI_DIR"] {
            guard override.hasPrefix("/"), !override.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return nil
            }
            root = URL(fileURLWithPath: override).standardizedFileURL.path
        } else {
            root = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".gemini")
                .standardizedFileURL
                .path
        }
        @Dependency(AntigravityNativeStateClient.self) var nativeState
        return try? await nativeState.title(root, query.sessionID)
    }
}
