import AntigravityPluginCore
import Darwin
import Dependencies
import DependenciesMacros
import Foundation

package enum AntigravityLivePresenceState: Sendable, Equatable {
    case verified(String, configurationRoot: String?)
    case absent(configurationRoot: String)
    case unknown
    case unavailable
}

@DependencyClient
package struct AntigravityProcessSessionClient: Sendable {
    package var sessionID: @Sendable (_ processID: String, _ runtimeID: String) async -> String? = { _, _ in nil }
    package var livePresence: @Sendable (_ processID: String, _ runtimeID: String) async -> AntigravityLivePresenceState = { _, _ in .unavailable }
    package var livePresenceAtLaunch: @Sendable (_ processID: String, _ runtimeID: String, _ configurationRoot: String?) -> AntigravityLivePresenceState = { _, _, _ in .unavailable }
}

extension AntigravityProcessSessionClient: DependencyKey {
    private static func validatedConfigurationRoot(from configurationRoots: [String: String]) -> String? {
        guard configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil else {
            return nil
        }
        if let override = configurationRoots["ANTIGRAVITY_GEMINI_DIR"] {
            guard override.hasPrefix("/"), !override.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return nil
            }
            return URL(fileURLWithPath: override).standardizedFileURL.path
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini")
            .standardizedFileURL
            .path
    }

    package static let testValue = Self(
        sessionID: { _, _ in nil },
        livePresence: { _, _ in .unavailable },
        livePresenceAtLaunch: { _, _, _ in .unavailable }
    )
    private static func resolveConfigurationRoot(processID pid: String, runtimeID runtime: String) async -> String? {
        @Dependency(WorkspaceAgentProcessClient.self) var processes
        guard let invocation = try? await WorkspaceAgentProcessClient.$configurationRootsOnly.withValue(true, operation: {
            try await processes.invocation(pid, runtime)
        }) else {
            return nil
        }
        return validatedConfigurationRoot(from: invocation.configurationRoots)
    }

    package static let liveValue: Self = {
        let reader = AntigravityProcessSessionReader()
        return Self(
            sessionID: { pid, runtime in
                guard let root = await Self.resolveConfigurationRoot(processID: pid, runtimeID: runtime) else {
                    return nil
                }
                return await reader.sessionID(processID: pid, runtimeID: runtime, configurationRoot: root)
            },
            livePresence: { pid, runtime in
                guard let root = await Self.resolveConfigurationRoot(processID: pid, runtimeID: runtime) else {
                    return .unknown
                }
                switch await reader.presenceState(processID: pid, runtimeID: runtime, configurationRoot: root) {
                case let .verified(id):
                    return .verified(id, configurationRoot: root)
                case .unknown:
                    return .unknown
                case .none:
                    return .absent(configurationRoot: root)
                }
            },
            livePresenceAtLaunch: { pid, runtime, root in
                guard let root else { return .unavailable }
                switch AntigravityDaemonDiscovery.livePresenceOwnershipAtLaunch(
                    processID: pid,
                    runtimeID: runtime,
                    configurationRoot: root
                ) {
                case let .verified(id):
                    return .verified(id, configurationRoot: root)
                case .unknown:
                    return .unknown
                case .none:
                    return .absent(configurationRoot: root)
                }
            }
        )
    }()
}

/// The native CLI keeps an exclusive presence handle for its current conversation,
/// including an idle Resume. Startup arguments and saved history are not ownership.
package actor AntigravityProcessSessionReader {
    @concurrent
    package nonisolated func sessionID(processID: String, runtimeID: String, configurationRoot: String) async -> String? {
        guard
            case let .verified(id) = await presenceState(
                processID: processID,
                runtimeID: runtimeID,
                configurationRoot: configurationRoot
            ) else { return nil }
        return id
    }

    @concurrent
    package nonisolated func presenceState(
        processID: String,
        runtimeID: String,
        configurationRoot: String
    ) async -> AntigravityPresenceOwnershipState {
        AntigravityDaemonDiscovery.livePresenceOwnership(
            processID: processID,
            runtimeID: runtimeID,
            configurationRoot: configurationRoot
        )
    }
}
