import Foundation

/// Optional, local capability for the Agent-side plugin bundled with CtrlX.
/// This does not change the sidecar RPC contract or update the Agent executable.
public protocol AgentPluginMaintenance: PluginCore {
    /// Whether maintenance operations across distinct config roots share a single
    /// serialized helper (for example, a single-threaded stdio sidecar) and must
    /// queue before sending RPCs rather than consuming overlapping request timeouts.
    nonisolated var serializesConfigRoots: Bool { get }
    func bundledPluginVersion() async throws -> String
    func reinstall(configRoot: String?) async throws -> PluginInstallStatus
}

public extension AgentPluginMaintenance {
    nonisolated var serializesConfigRoots: Bool {
        false
    }
}

public struct AgentPluginInstallError: Error, LocalizedError, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}
