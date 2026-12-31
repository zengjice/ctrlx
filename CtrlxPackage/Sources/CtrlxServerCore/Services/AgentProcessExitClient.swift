import Darwin
import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
package struct AgentProcessExitClient: Sendable {
    package var hasExited: @Sendable (_ processID: Int32, _ runtimeID: String) -> Bool = { _, _ in false }
}

extension AgentProcessExitClient: DependencyKey {
    package static let testValue = Self(hasExited: { _, _ in false })
    package static let liveValue = Self(hasExited: { pid, runtime in
        guard AgentSessionIdentityClient.startDate(runtimeID: runtime, processID: pid) != nil else { return false }
        @Dependency(AgentSessionIdentityClient.self) var identity
        if let current = identity.runtimeID(String(pid)) {
            return current != runtime
        }
        // A failed identity read is not proof of exit while the PID still exists.
        return kill(pid, 0) == -1 && errno == ESRCH
    })
}
