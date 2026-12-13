import Darwin
import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
struct AntigravityProcessSessionClient: Sendable {
    var sessionID: @Sendable (_ processID: String, _ runtimeID: String) async -> String? = { _, _ in nil }
}

extension AntigravityProcessSessionClient: DependencyKey {
    static let testValue = Self(sessionID: { _, _ in nil })
    static let liveValue: Self = {
        let reader = AntigravityProcessSessionReader()
        return Self(sessionID: { pid, runtime in
            @Dependency(WorkspaceAgentProcessClient.self) var processes
            guard
                let invocation = try? await processes.invocation(pid, runtime),
                invocation.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil
            else { return nil }
            let root = invocation.configurationRoots["ANTIGRAVITY_GEMINI_DIR"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
            return await reader.sessionID(processID: pid, runtimeID: runtime, configurationRoot: root)
        })
    }()
}

/// The native CLI keeps an exclusive presence handle for its current conversation,
/// including an idle Resume. Startup arguments and saved history are not ownership.
actor AntigravityProcessSessionReader {
    private struct Presence: Equatable {
        let path: String
        let sessionID: String
        let device: UInt32
        let inode: UInt64
    }

    func sessionID(processID: String, runtimeID: String, configurationRoot: String) -> String? {
        guard
            !Task.isCancelled, configurationRoot.hasPrefix("/"), let pid = Int32(processID),
            AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID
        else { return nil }
        let directory = URL(fileURLWithPath: configurationRoot).appendingPathComponent("antigravity-cli/presence").resolvingSymlinksInPath()
        guard let before = presence(pid: pid, directory: directory), isLocked(before) else { return nil }
        guard
            !Task.isCancelled, AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID,
            presence(pid: pid, directory: directory) == before
        else { return nil }
        return before.sessionID
    }

    private func presence(pid: Int32, directory: URL) -> Presence? {
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: 4_096)
        let capacity = descriptors.count * MemoryLayout<proc_fdinfo>.stride
        let size = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard size > 0, size < capacity, Int(size) % MemoryLayout<proc_fdinfo>.stride == 0 else { return nil }
        var current: Presence?
        for descriptor in descriptors.prefix(Int(size) / MemoryLayout<proc_fdinfo>.stride) where descriptor.proc_fdtype == PROX_FDTYPE_VNODE {
            var info = vnode_fdinfowithpath()
            // An unreadable vnode makes uniqueness unprovable; retry on the next scan.
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout.size(ofValue: info))) == MemoryLayout.size(ofValue: info) else { return nil }
            guard
                info.pfi.fi_openflags & UInt32(FWRITE) != 0,
                info.pvip.vip_vi.vi_stat.vst_mode & UInt16(S_IFMT) == UInt16(S_IFREG),
                let path = withUnsafeBytes(of: info.pvip.vip_path, { String(bytes: $0.prefix(while: { $0 != 0 }), encoding: .utf8) })
            else { continue }
            let file = URL(fileURLWithPath: path)
            guard
                file.pathExtension == "lock", UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
                file.deletingLastPathComponent().resolvingSymlinksInPath().path == directory.path
            else { continue }
            let candidate = Presence(path: path, sessionID: file.deletingPathExtension().lastPathComponent, device: info.pvip.vip_vi.vi_stat.vst_dev, inode: info.pvip.vip_vi.vi_stat.vst_ino)
            guard current == nil || current == candidate else { return nil }
            current = candidate
        }
        return current
    }

    private func isLocked(_ presence: Presence) -> Bool {
        let fd = open(presence.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard
            fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            UInt32(bitPattern: info.st_dev) == presence.device, info.st_ino == presence.inode
        else { return false }
        var lock = flock()
        lock.l_type = Int16(F_RDLCK)
        lock.l_whence = Int16(SEEK_SET)
        // F_GETLK observes the native exclusive lock without taking or releasing it.
        return fcntl(fd, F_GETLK, &lock) == 0 && lock.l_type == F_WRLCK
    }
}
