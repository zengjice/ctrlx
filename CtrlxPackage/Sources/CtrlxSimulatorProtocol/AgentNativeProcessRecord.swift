#if os(macOS)
    import Darwin
    import Foundation

    /// Private native-runtime ownership shared by the Host and resource CLI.
    /// Call through their I/O dependencies, never through caller-supplied evidence.
    public struct AgentNativeProcessRecord: Sendable {
        public let data: Data
        public let serverPID: Int32
        public let serverRuntimeID: String

        public static func read(directory: String, processID: Int32, runtimeID: String) -> Self? {
            var root = stat()
            guard
                lstat(directory, &root) == 0, root.st_mode & S_IFMT == S_IFDIR,
                root.st_uid == getuid(), root.st_mode & 0o077 == 0 else { return nil }
            let descriptor = open("\(directory)/\(processID).json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard descriptor >= 0 else { return nil }
            defer { close(descriptor) }
            var file = stat()
            guard
                fstat(descriptor, &file) == 0, file.st_mode & S_IFMT == S_IFREG,
                file.st_uid == getuid(), file.st_mode & 0o077 == 0, file.st_size > 0, file.st_size <= 65_536 else { return nil }
            var bytes = [UInt8](repeating: 0, count: Int(file.st_size))
            struct Identity: Decodable {
                let runtimeID: String
                let serverPID: Int32
                let serverRuntimeID: String
            }
            guard Darwin.read(descriptor, &bytes, bytes.count) == bytes.count else { return nil }
            let data = Data(bytes)
            guard
                let saved = try? JSONDecoder().decode(Identity.self, from: data), saved.runtimeID == runtimeID,
                let parent = process(processID), parent.key == runtimeID,
                let child = process(saved.serverPID), child.key == saved.serverRuntimeID,
                child.parentPID == processID,
                AgentExecutableIdentity.matches(parent.executable, child.executable),
                process(processID)?.key == runtimeID, process(saved.serverPID)?.key == saved.serverRuntimeID else { return nil }
            return Self(data: data, serverPID: saved.serverPID, serverRuntimeID: saved.serverRuntimeID)
        }

        private static func process(_ pid: Int32) -> (key: String, parentPID: Int32, executable: String)? {
            var info = proc_bsdinfo()
            guard
                pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) == MemoryLayout.size(ofValue: info),
                info.pbi_uid == getuid(), info.pbi_start_tvsec > 0, info.pbi_status != SZOMB else { return nil }
            var bytes = [UInt8](repeating: 0, count: 4_096)
            let count = proc_pidpath(pid, &bytes, UInt32(bytes.count))
            let error = count > 0 ? 0 : errno
            let path = count > 0 ? String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8) : nil
            let name = withUnsafeBytes(of: info.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard let executable = AgentExecutableIdentity.resolve(path: path, errorCode: error, kernelName: name) else { return nil }
            return ("\(info.pbi_uid):\(pid):\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)", Int32(info.pbi_ppid), executable)
        }
    }
#endif
