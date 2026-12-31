import CtrlxNetworking
import CtrlxPluginProtocol
import Darwin
import Foundation

package enum IngressAcknowledgementError: Error {
    case fcntlFailed
    case unexpectedByte(expected: UInt8, actual: UInt8)
    case readFailed(Int32)
}

/// Yield while the real socket server runs on Swift's executor; a blocking
/// read here can starve ingress when parameterized tests run concurrently.
package func awaitIngressAcknowledgement(_ fd: Int32, expected: UInt8 = 1) async throws {
    let flags = fcntl(fd, F_GETFL)
    guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
        throw IngressAcknowledgementError.fcntlFailed
    }
    defer { _ = fcntl(fd, F_SETFL, flags) }
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    var ack: UInt8 = 0
    while ContinuousClock.now < deadline {
        let count = Darwin.read(fd, &ack, 1)
        if count == 1 {
            guard ack == expected else {
                throw IngressAcknowledgementError.unexpectedByte(expected: expected, actual: ack)
            }
            return
        }
        guard count < 0, errno == EAGAIN || errno == EWOULDBLOCK else {
            throw IngressAcknowledgementError.readFailed(errno)
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw POSIXError(.ETIMEDOUT)
}

package actor MockPluginHost: PluginHost {
    package private(set) var projectsCalls: [[AgentProject]] = []
    package private(set) var emittedEvents: [PluginEvent] = []
    package private(set) var sentText: [(sessionID: String, text: String)] = []
    package private(set) var sentKeys: [(sessionID: String, keys: [PluginTmuxKey])] = []
    package private(set) var logLines: [LogLine] = []
    private let onResponse: (@Sendable () -> Void)?

    package init(onResponse: (@Sendable () -> Void)? = nil) {
        self.onResponse = onResponse
    }

    package func setProjects(_ projects: [AgentProject]) async {
        projectsCalls.append(projects)
    }

    package func emit(_ event: PluginEvent) async {
        emittedEvents.append(event)
    }

    package func sendText(sessionID: String, _ text: String) async {
        onResponse?()
        sentText.append((sessionID, text))
    }

    package func sendKeys(sessionID: String, _ keys: [PluginTmuxKey]) async {
        onResponse?()
        sentKeys.append((sessionID, keys))
    }

    package func log(_ line: LogLine) async {
        logLines.append(line)
    }
}

package actor SessionLaunchTestCore: PluginCore {
    package let launch: LaunchCommand?
    package let launchLimit: Int?
    package private(set) var paths: [String] = []

    package init(launch: LaunchCommand? = nil, launchLimit: Int? = nil) {
        self.launch = launch
        self.launchLimit = launchLimit
    }

    package func commandForLaunch(projectPath: String) async -> LaunchCommand? {
        paths.append(projectPath)
        if let launchLimit, paths.count > launchLimit {
            return nil
        }
        return launch
    }

    package func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
    package func handleIngress(_: IngressFrame) async -> PluginEvent? {
        nil
    }

    package func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
    package func refreshProjects() async { }
    package func install(configRoot _: String?) async throws -> InstallResult {
        .alreadyInstalled
    }

    package func uninstall(configRoot _: String?) async throws { }
    package func installStatus(configRoot _: String?) async -> PluginInstallStatus {
        .installed(version: "1")
    }

    package func applySettings(_: Data) async -> SettingsResult {
        .applied
    }

    package func shutdown() async { }
}
