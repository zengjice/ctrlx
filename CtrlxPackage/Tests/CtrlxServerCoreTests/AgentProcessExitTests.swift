@testable import CtrlxCore
import Darwin
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore

struct AgentProcessExitTests {
    @Test
    func exitProofDistinguishesReusedPIDFromUninspectableLiveProcess() throws {
        let pid = getpid()
        let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(String(pid)))
        let fields = runtime.split(separator: ":")
        let earlier = try "\(fields[0]):\(pid):\(#require(UInt64(fields[2])) - 1):\(fields[3])"
        withDependencies {
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in runtime }
        } operation: {
            let client = AgentProcessExitClient.liveValue
            #expect(!client.hasExited(pid, runtime))
            #expect(client.hasExited(pid, earlier))
            #expect(!client.hasExited(pid, "unknown-runtime"))
            #expect(!client.hasExited(0, runtime))
        }
        withDependencies {
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in nil }
        } operation: {
            #expect(!AgentProcessExitClient.liveValue.hasExited(pid, runtime))
        }
    }
}
