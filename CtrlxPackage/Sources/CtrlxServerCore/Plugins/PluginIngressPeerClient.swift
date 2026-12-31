#if os(macOS)
    import CtrlxPluginProtocol
    import Darwin
    import Dependencies
    import DependenciesMacros

    @DependencyClient
    package struct PluginIngressPeerClient: Sendable {
        package var captureProcess: @Sendable (Int32) -> PluginIngressPeer? = { _ in nil }
        package var capture: @Sendable (_ socketFD: Int32) -> PluginIngressPeer? = { _ in nil }
    }

    extension PluginIngressPeerClient: DependencyKey {
        package static let testValue = Self(captureProcess: { _ in nil }, capture: { _ in nil })
        package static let liveValue = Self(captureProcess: { pid in PluginIngressPeer.capture(peerPID: pid, userID: getuid(), inspect: inspect) }, capture: { fd in
            var pid: Int32 = 0
            var size = socklen_t(MemoryLayout.size(ofValue: pid))
            guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 1 else { return nil }
            return PluginIngressPeer.capture(peerPID: pid, userID: getuid(), inspect: inspect)
        })

        private static func inspect(_ pid: Int32) -> PluginIngressPeer.Process? {
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) == MemoryLayout.size(ofValue: info) else { return nil }
            let rawSID = Darwin.getsid(pid)
            let sessionID: Int32? = rawSID > 0 ? rawSID : nil
            let controllingTTY: UInt32? = (info.e_tdev != 0 && info.e_tdev != UInt32(bitPattern: -1)) ? info.e_tdev : nil
            return .init(
                processID: pid,
                parentProcessID: Int32(info.pbi_ppid),
                userID: info.pbi_uid,
                startSeconds: info.pbi_start_tvsec,
                startMicroseconds: info.pbi_start_tvusec,
                sessionID: sessionID,
                controllingTTY: controllingTTY
            )
        }
    }
#endif
