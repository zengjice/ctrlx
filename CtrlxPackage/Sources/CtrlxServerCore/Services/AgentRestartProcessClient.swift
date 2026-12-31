import CtrlxNetworking
import Darwin
import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
package struct AgentRestartProcessClient: Sendable {
    package var terminate: @Sendable (_ processID: String, _ runtimeID: String) throws -> Void
}

extension AgentRestartProcessClient: DependencyKey {
    package static let liveValue = Self(terminate: { processID, runtimeID in
        guard
            let pid = Int32(processID), pid > 1,
            AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID else {
            throw AgentRestartError("The Agent process changed before it could exit.")
        }
        guard Darwin.kill(pid, SIGTERM) == 0 else {
            throw AgentRestartError("Could not ask the Agent to exit: \(String(cString: strerror(errno)))")
        }
    })
    package static let testValue = Self()
}
