import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation
import os
#if os(macOS)
    import Darwin
#endif

private struct OpenCodeControlReply: Decodable {
    let state: String
    let title: String?
    let fallbackEligible: Bool?
    let issue: String?
}

@DependencyClient
public struct OpenCodeNativeControlClient: Sendable {
    public var rename: @Sendable (
        _ processID: Int32,
        _ runtimeID: String,
        _ sessionID: String,
        _ title: String,
        _ timeout: TimeInterval,
        _ beforeWrite: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<String> = { _, _, _, _, _, _ in
        .unsupported(reason: "OpenCode native control socket is not configured.")
    }
}

extension OpenCodeNativeControlClient: DependencyKey {
    public static let liveValue = Self(rename: { processID, _, sessionID, title, timeout, beforeWrite in
        #if os(macOS)
            let dir = "/tmp/ctrlx-agent-ctl-\(getuid())"
            let sockPath = "\(dir)/opencode-\(processID).sock"
            guard verifyPrivateSocket(directory: dir, socketPath: sockPath) else {
                return .notSent(reason: "OpenCode native control socket is unavailable.", fallbackEligible: true)
            }
            let totalTimeout = max(2.0, timeout)
            let readbackTimeout = min(2.5, totalTimeout * 0.35)
            let rpcTimeout = max(1.0, totalTimeout - readbackTimeout)

            let payload: Data
            do {
                var encoded = try JSONSerialization.data(withJSONObject: [
                    "action": "rename",
                    "sessionID": sessionID,
                    "title": title,
                ])
                encoded.append(0x0A)
                payload = encoded
            } catch {
                return .notSent(reason: "Could not encode OpenCode rename request.", fallbackEligible: false)
            }

            let sent = OSAllocatedUnfairLock(initialState: false)
            guard let fd = connectVerifiedSocket(path: sockPath, expectedPID: processID, timeout: rpcTimeout) else {
                return .notSent(reason: "Could not connect to OpenCode's private control socket.", fallbackEligible: true)
            }
            defer { close(fd) }

            do {
                try await MainActor.run {
                    try beforeWrite {
                        try writeAll(fd: fd, data: payload)
                        sent.withLock { $0 = true }
                    }
                }
            } catch {
                if sent.withLock({ $0 }) {
                    return verifyReadback(sockPath: sockPath, expectedPID: processID, sessionID: sessionID, expectedTitle: title, timeout: readbackTimeout, fallbackIssue: error.localizedDescription)
                }
                return .notSent(reason: error.localizedDescription, fallbackEligible: false)
            }

            let responseData = await Task.detached(priority: .userInitiated) {
                readLine(fd: fd, maxBytes: 16_384)
            }.value
            guard
                let responseData,
                let reply = try? JSONDecoder().decode(OpenCodeControlReply.self, from: responseData) else {
                return verifyReadback(sockPath: sockPath, expectedPID: processID, sessionID: sessionID, expectedTitle: title, timeout: readbackTimeout, fallbackIssue: "OpenCode did not confirm the session rename.")
            }
            switch reply.state {
            case "applied":
                guard reply.title == title else {
                    return .uncertain(reason: "OpenCode did not confirm the updated title.")
                }
                return .applied(title)
            case "unsupported":
                return .unsupported(reason: reply.issue ?? "OpenCode does not support native session renaming.")
            case "rejected":
                return .rejected(reason: reply.issue ?? "OpenCode rejected the session rename.")
            case "notSent":
                return .notSent(reason: reply.issue ?? "OpenCode rename was cancelled before sending.", fallbackEligible: reply.fallbackEligible == true)
            default:
                return .uncertain(reason: reply.issue ?? "OpenCode did not confirm the session rename.")
            }
        #else
            return .unsupported(reason: "OpenCode native control is only available on macOS.")
        #endif
    })

    public static let testValue = Self(rename: { _, _, _, _, _, _ in
        .unsupported(reason: "OpenCode native control socket is not configured.")
    })

    #if os(macOS)
        private static func verifyPrivateSocket(directory: String, socketPath: String) -> Bool {
            var dirStat = stat()
            guard
                lstat(directory, &dirStat) == 0,
                dirStat.st_mode & S_IFMT == S_IFDIR,
                dirStat.st_uid == getuid(),
                dirStat.st_mode & 0o077 == 0 else { return false }
            var sockStat = stat()
            guard
                lstat(socketPath, &sockStat) == 0,
                sockStat.st_mode & S_IFMT == S_IFSOCK,
                sockStat.st_uid == getuid(),
                sockStat.st_mode & 0o077 == 0 else { return false }
            return true
        }

        private static func connectVerifiedSocket(path: String, expectedPID: Int32, timeout: TimeInterval) -> Int32? {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8CString)
            guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
                close(fd)
                return nil
            }
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                raw.copyBytes(from: bytes.map { UInt8(bitPattern: $0) })
            }
            let connected = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connected == 0 else {
                close(fd)
                return nil
            }
            var peerPID: pid_t = 0
            var pidLen = socklen_t(MemoryLayout<pid_t>.size)
            // SOL_LOCAL (0) / LOCAL_PEERPID (2) authenticates the server process on macOS.
            guard getsockopt(fd, 0, 2, &peerPID, &pidLen) == 0, peerPID == expectedPID else {
                close(fd)
                return nil
            }
            return fd
        }

        private static func writeAll(fd: Int32, data: Data) throws {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < data.count {
                    let count = Darwin.write(fd, base.advanced(by: written), data.count - written)
                    if count <= 0 {
                        throw AgentWorkflowError("Failed to write to OpenCode control socket.")
                    }
                    written += count
                }
            }
        }

        private static func readLine(fd: Int32, maxBytes: Int) -> Data? {
            var result = Data()
            var buffer = [UInt8](repeating: 0, count: 1_024)
            while result.count < maxBytes {
                let n = Darwin.read(fd, &buffer, min(buffer.count, maxBytes - result.count))
                if n <= 0 {
                    break
                }
                result.append(contentsOf: buffer[0..<n])
                if buffer[0..<n].contains(0x0A) {
                    break
                }
            }
            return result.isEmpty ? nil : result
        }

        private static func verifyReadback(
            sockPath: String,
            expectedPID: Int32,
            sessionID: String,
            expectedTitle: String,
            timeout: TimeInterval,
            fallbackIssue: String
        ) -> AgentControlWriteOutcome<String> {
            guard let fd = connectVerifiedSocket(path: sockPath, expectedPID: expectedPID, timeout: timeout) else {
                return .uncertain(reason: fallbackIssue)
            }
            defer { close(fd) }
            guard var encoded = try? JSONSerialization.data(withJSONObject: ["action": "get", "sessionID": sessionID]) else {
                return .uncertain(reason: fallbackIssue)
            }
            encoded.append(0x0A)
            guard
                (try? writeAll(fd: fd, data: encoded)) != nil,
                let data = readLine(fd: fd, maxBytes: 16_384),
                let reply = try? JSONDecoder().decode(OpenCodeControlReply.self, from: data),
                reply.state == "ok", reply.title == expectedTitle else {
                return .uncertain(reason: fallbackIssue)
            }
            return .applied(expectedTitle)
        }
    #endif
}

public extension OpenCodePluginCore {
    func renameSessionNative(
        _ title: String,
        context: AgentSessionControlContext,
        beforeWrite: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<String> {
        guard case let .verified(sessionID) = context.identityState, sessionID.hasPrefix("ses_") else {
            return .notSent(reason: "The active OpenCode session could not be verified.", fallbackEligible: false)
        }
        guard let processID = Int32(context.processID) else {
            return .notSent(reason: "The OpenCode process identity could not be verified.", fallbackEligible: false)
        }
        let timeoutSeconds: TimeInterval = {
            guard let duration = context.timeout else { return 7.0 }
            let components = duration.components
            return max(2.0, Double(components.seconds) + Double(components.attoseconds) / 1E18)
        }()
        @Dependency(OpenCodeNativeControlClient.self) var control
        return await control.rename(processID, context.runtimeID, sessionID, title, timeoutSeconds, beforeWrite)
    }
}
