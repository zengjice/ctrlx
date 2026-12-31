import AntigravityPluginCore
import Darwin
import Foundation

/// An updater can unlink the old executable while its process and startup log
/// remain open. Only that process's original log can supply legacy mode evidence.
package enum AntigravityProcessVersionReader {
    package enum StartupVersion: Equatable {
        case unrelated
        case invalid
        case version(String)
    }

    package struct Log: Equatable {
        package let descriptor: Int32
        package let path: String
        package let device: UInt32
        package let inode: UInt64
    }

    package static func version(processID: String, runtimeID: String, configurationRoot: String) -> String? {
        guard
            !Task.isCancelled, let pid = Int32(processID), configurationRoot.hasPrefix("/"),
            AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID,
            let started = AgentSessionIdentityClient.startDate(runtimeID: runtimeID, processID: pid)
        else { return nil }
        let directory = URL(fileURLWithPath: configurationRoot).appendingPathComponent("antigravity-cli/log").resolvingSymlinksInPath()
        guard let before = logs(pid: pid, directory: directory) else { return nil }
        var versions: Set<String> = []
        for log in before {
            let fd = open(log.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { return nil }
            let evidence: StartupVersion = {
                defer { close(fd) }
                var info = stat()
                guard
                    fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                    info.st_uid == getuid(), info.st_mode & 0o022 == 0,
                    RoomDirectoryResolver.onlyOwnerCanModify(fd, owner: info.st_uid),
                    UInt32(bitPattern: info.st_dev) == log.device, info.st_ino == log.inode
                else { return .invalid }
                let created = Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000
                guard abs(created - started.timeIntervalSince1970) < 5 else { return .unrelated }
                var bytes = [UInt8](repeating: 0, count: 4_096)
                let count = read(fd, &bytes, bytes.count)
                guard count > 0 else { return .invalid }
                return startupVersion(Data(bytes.prefix(count)), processID: processID)
            }()
            switch evidence {
            case .unrelated: continue
            case .invalid: return nil
            case let .version(value): versions.insert(value)
            }
        }
        guard
            versions.count == 1, !Task.isCancelled,
            AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID,
            logs(pid: pid, directory: directory) == before
        else { return nil }
        return versions.first
    }

    package static func startupVersion(_ data: Data, processID: String) -> StartupVersion {
        // Read only complete startup records, never later tool output or prompts.
        let fragments = data.split(separator: 10, omittingEmptySubsequences: false)
        if fragments.count <= 8, let last = fragments.last {
            let partial = String(decoding: last, as: UTF8.self)
            guard !partial.contains("Starting language server process"), !partial.contains("Language server version:") else { return .invalid }
        }
        let records = fragments.dropLast().prefix(8)
        let rows = records.compactMap { String(data: $0, encoding: .utf8) }
        guard rows.count == records.count else { return .invalid }
        let startupRows = rows.filter { $0.contains("Starting language server process") }
        let processIDs = startupRows.compactMap { row in
            row.wholeMatch(of: /I[0-9]{4} [0-9:.]+\s+[0-9]+ server\.go:[0-9]+\] Starting language server process with pid ([0-9]+)/).map { String($0.output.1) }
        }
        guard !processIDs.isEmpty, rows.first == startupRows.first, processIDs.count == startupRows.count else { return .invalid }
        guard processIDs.contains(processID) else { return .unrelated }
        // Another startup record makes subsequent version lines ambiguous, even
        // when it reuses the same PID. Never pair records across startup segments.
        guard processIDs.count == 1 else { return .invalid }
        let versions = rows.filter { $0.contains("Language server version:") }
        guard
            versions.count == 1, let row = versions.first,
            let version = row.wholeMatch(of: /I[0-9]{4} [0-9:.]+\s+[0-9]+ server\.go:[0-9]+\] Language server version: ([0-9]+\.[0-9]+\.[0-9]+)/)
        else { return .invalid }
        return .version(String(version.output.1))
    }

    private static func logs(pid: Int32, directory: URL) -> [Log]? {
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: 4_096)
        let capacity = descriptors.count * MemoryLayout<proc_fdinfo>.stride
        let size = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard size > 0, size < capacity, Int(size) % MemoryLayout<proc_fdinfo>.stride == 0 else { return nil }
        return scanLogs(
            pid: pid,
            descriptors: descriptors.prefix(Int(size) / MemoryLayout<proc_fdinfo>.stride),
            directory: directory
        )
    }

    package static func scanLogs(
        pid: Int32,
        descriptors: ArraySlice<proc_fdinfo>,
        directory: URL,
        vnodePathProbe: (Int32, Int32) -> AntigravityDaemonDiscovery.VnodePathProbeResult = AntigravityDaemonDiscovery.inspectVnodePath,
        vnodeInfoProbe: (Int32, Int32) -> AntigravityDaemonDiscovery.VnodeInfoProbeResult = AntigravityDaemonDiscovery.inspectVnodeInfo
    ) -> [Log]? {
        var result: [Log] = []
        var readablePathVnodeCount = 0
        var permissionDeniedVnodeCount = 0
        for descriptor in descriptors where descriptor.proc_fdtype == PROX_FDTYPE_VNODE {
            let openFlags: UInt32
            let mode: UInt16
            let device: UInt32
            let inode: UInt64
            let path: String?
            switch vnodePathProbe(pid, descriptor.proc_fd) {
            case let .vnode(flags, vnodeMode, dev, ino, vnodePath):
                openFlags = flags
                mode = vnodeMode
                device = dev
                inode = ino
                path = vnodePath.flatMap { $0.isEmpty ? nil : $0 }
                if path != nil {
                    readablePathVnodeCount += 1
                }
            case let .error(code):
                switch AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(
                    pid: pid,
                    fd: descriptor.proc_fd,
                    errorCode: code,
                    vnodeInfoProbe: vnodeInfoProbe
                ) {
                case let .skip(permissionDenied):
                    if permissionDenied {
                        permissionDeniedVnodeCount += 1
                    }
                    continue
                case .retryable,
                     .failed:
                    return nil
                }
            case .shortRead:
                return nil
            }
            guard
                openFlags & UInt32(FWRITE) != 0,
                mode & UInt16(S_IFMT) == UInt16(S_IFREG)
            else { continue }
            guard let path else { return nil }
            let file = URL(fileURLWithPath: path)
            guard
                file.lastPathComponent.wholeMatch(of: /cli-[0-9]{8}_[0-9]{6}\.log/) != nil,
                file.deletingLastPathComponent().resolvingSymlinksInPath().path == directory.path
            else { continue }
            result.append(Log(descriptor: descriptor.proc_fd, path: path, device: device, inode: inode))
        }
        if permissionDeniedVnodeCount > 0, readablePathVnodeCount == 0 {
            return nil
        }
        return result
    }
}
