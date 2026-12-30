import ConcurrencyExtras
import CSQLite
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Darwin
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

@Suite(.serialized)
struct AntigravityNativeRenameTests {
    private actor InvocationHost: PluginHost {
        let invocation: AgentResumeInvocation?
        let currentOrigin: PluginEventOrigin?
        var seenOrigins: [PluginEventOrigin] = []

        init(invocation: AgentResumeInvocation?, origin: PluginEventOrigin? = nil) {
            self.invocation = invocation
            self.currentOrigin = origin
        }

        func eventOrigin(paneID _: String) async -> PluginEventOrigin? {
            currentOrigin
        }

        func setProjects(_: [AgentProject]) async { }
        func emit(_: PluginEvent) async { }
        func sendText(sessionID _: String, _: String) async { }
        func sendKeys(sessionID _: String, _: [PluginTmuxKey]) async { }
        func sendPermissionKeys(sessionID _: String, _: [PluginTmuxKey]) async -> Bool {
            false
        }

        func terminalSnapshot(paneID _: String) async -> [String]? {
            nil
        }

        func agentPanes() async -> [String] {
            []
        }

        func log(_: LogLine) async { }

        func processInvocation(matching origin: PluginEventOrigin) async -> AgentResumeInvocation? {
            seenOrigins.append(origin)
            return invocation
        }
    }

    final private class LoopbackDaemonFixture: @unchecked Sendable {
        let root: URL
        let daemonDir: URL
        let presenceDir: URL
        let pid = getpid()
        let processID: String
        let runtimeID: String
        var listenFD: Int32
        let port: UInt16
        let csrfToken = "test-csrf-\(UUID().uuidString)"
        private var lockFDs: [Int32] = []

        init(ipv6: Bool = false) throws {
            self.root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-agy-daemon-\(UUID())")
                .resolvingSymlinksInPath()
            self.daemonDir = root.appendingPathComponent("antigravity-cli/daemon")
            self.presenceDir = root.appendingPathComponent("antigravity-cli/presence")
            self.processID = String(pid)
            self.runtimeID = try #require(AntigravityDaemonDiscovery.processRuntimeID(pid: pid))

            try FileManager.default.createDirectory(at: daemonDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: presenceDir, withIntermediateDirectories: true)
            try #require(chmod(daemonDir.path, 0o700) == 0)

            if ipv6 {
                let sock = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
                try #require(sock >= 0)
                var v6only: Int32 = 1
                setsockopt(sock, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size))
                var addr = sockaddr_in6()
                addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                addr.sin6_family = sa_family_t(AF_INET6)
                addr.sin6_port = 0
                addr.sin6_addr = in6addr_loopback
                let bound = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                    }
                }
                guard bound == 0, Darwin.listen(sock, 4) == 0 else {
                    Darwin.close(sock)
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                var actual = sockaddr_in6()
                var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
                let gotName = withUnsafeMutablePointer(to: &actual) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.getsockname(sock, $0, &length)
                    }
                }
                guard gotName == 0 else {
                    Darwin.close(sock)
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                self.listenFD = sock
                self.port = UInt16(bigEndian: actual.sin6_port)
            } else {
                let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
                try #require(sock >= 0)
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = 0
                addr.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
                let bound = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard bound == 0, Darwin.listen(sock, 4) == 0 else {
                    Darwin.close(sock)
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                var actual = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let gotName = withUnsafeMutablePointer(to: &actual) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.getsockname(sock, $0, &length)
                    }
                }
                guard gotName == 0 else {
                    Darwin.close(sock)
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                self.listenFD = sock
                self.port = UInt16(bigEndian: actual.sin_port)
            }
        }

        func writeDiscoveryFile(
            fileName: String? = nil,
            pid overridePID: Int32? = nil,
            httpPort overridePort: Int? = nil,
            csrfToken overrideToken: String? = nil,
            subclientType: String? = "cli",
            mode: mode_t = 0o600
        ) throws -> URL {
            let name = fileName ?? "cli_\(port).json"
            let url = daemonDir.appendingPathComponent(name)
            var json: [String: Any] = [
                "pid": Int(overridePID ?? pid),
                "httpsPort": 0,
                "httpPort": overridePort ?? Int(port),
                "lsVersion": "1.6.4",
                "csrfToken": overrideToken ?? csrfToken,
            ]
            if let subclientType {
                json["subclientType"] = subclientType
            }
            let data = try JSONSerialization.data(withJSONObject: json)
            try data.write(to: url, options: .atomic)
            try #require(chmod(url.path, mode) == 0)
            return url
        }

        @discardableResult
        func lockPresence(_ conversationID: String, locked: Bool = true) throws -> Int32 {
            let path = presenceDir.appendingPathComponent(conversationID + ".lock").path
            let fd = Darwin.open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            try #require(fd >= 0)
            if locked {
                try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            }
            lockFDs.append(fd)
            return fd
        }

        func closeLock(_ fd: Int32) {
            Darwin.close(fd)
            lockFDs.removeAll { $0 == fd }
        }

        func closeListener() {
            if listenFD >= 0 {
                Darwin.close(listenFD)
                listenFD = -1
            }
        }

        func close() {
            closeListener()
            for fd in lockFDs {
                Darwin.close(fd)
            }
            lockFDs.removeAll()
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test("agy 1.6.4 native rename discovers loopback daemon endpoint when hooks omit LS env vars", arguments: [false, true])
    func agy16NativeRenameWithoutHookEnvVars(ipv6: Bool) async throws {
        let fixture = try LoopbackDaemonFixture(ipv6: ipv6)
        defer { fixture.close() }
        let convID = UUID().uuidString.lowercased()
        _ = try fixture.writeDiscoveryFile()
        try fixture.lockPresence(convID)

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let invocation = AgentResumeInvocation(
            executable: "/usr/local/bin/agy",
            arguments: ["--no-server"],
            configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": fixture.root.path],
            version: "1.6.4"
        )
        let host = InvocationHost(invocation: invocation)
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        try await core.initialize(
            .init(pluginRoot: fixture.root, stateDir: fixture.root, appVersion: "test", settings: Data(), marketplaceSource: fixture.root),
            host: host
        )
        defer { Task { await core.shutdown() } }

        // Real agy 1.6.4 SessionStart hook never supplies CTRLX_AGY_LS_ADDRESS / CTRLX_AGY_CSRF_TOKEN.
        let hookPayload = try JSONSerialization.data(withJSONObject: [
            "hookEventName": "SessionStart",
            "conversationId": convID,
            "sourceSequence": 1,
        ])
        let hookFrame = IngressFrame(pluginID: "antigravity", context: ["TMUX_PANE": "%1"], payload: hookPayload)
        _ = await core.handleIngress(hookFrame)

        let ctx = AgentSessionControlContext(
            paneID: "%1",
            workspacePane: workspace,
            pluginID: "antigravity",
            processID: fixture.processID,
            runtimeID: fixture.runtimeID,
            identityState: .verified(convID),
            workingDirectory: "/repo"
        )
        let seenEndpoint = LockIsolated<AntigravityLSEndpoint?>(nil)
        await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self] = .liveValue
            $0[AntigravityConversationClient.self].rename = { endpoint, id, title, _, beforeWrite in
                seenEndpoint.setValue(endpoint)
                #expect(id == convID)
                do {
                    try await MainActor.run { try beforeWrite { } }
                    return .applied(title)
                } catch {
                    return .notSent(reason: error.localizedDescription, fallbackEligible: false)
                }
            }
        } operation: {
            let outcome = await core.renameSessionNative("Renamed Title", context: ctx) { try $0() }
            #expect(outcome == .applied("Renamed Title"))
            let expectedHost = ipv6 ? "[::1]" : "127.0.0.1"
            #expect(seenEndpoint.value == AntigravityLSEndpoint(address: "\(expectedHost):\(fixture.port)", csrfToken: fixture.csrfToken))
        }
    }

    @Test("Hook-provided LS endpoint remains authoritative over daemon discovery")
    func hookProvidedEndpointStillTakesPrecedence() async throws {
        let fixture = try LoopbackDaemonFixture()
        defer { fixture.close() }
        let convID = UUID().uuidString.lowercased()
        _ = try fixture.writeDiscoveryFile()
        try fixture.lockPresence(convID)

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let peer = try #require(PluginIngressPeer.capture(peerPID: 124, userID: 501) { pid in
            if pid == 124 {
                return .init(processID: 124, parentProcessID: 123, userID: 501, startSeconds: 1_000, startMicroseconds: 2)
            }
            if pid == 123 {
                return .init(processID: 123, parentProcessID: 1, userID: 501, startSeconds: 1_000, startMicroseconds: 1)
            }
            return nil
        })
        let frame = try IngressFrame(
            pluginID: "antigravity",
            context: [
                "TMUX_PANE": "%1",
                "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:5387",
                "CTRLX_AGY_CSRF_TOKEN": "hook-secret",
            ],
            payload: JSONSerialization.data(withJSONObject: [
                "hookEventName": "SessionStart",
                "conversationId": convID,
                "sourceSequence": 1,
            ])
        )
        _ = await PluginIngressPeer.$current.withValue(peer) { await core.handleIngress(frame) }

        let ctx = AgentSessionControlContext(
            paneID: "%1", workspacePane: workspace, pluginID: "antigravity",
            processID: "123", runtimeID: "501:123:1000:1", identityState: .verified(convID), workingDirectory: "/repo"
        )
        let seenEndpoint = LockIsolated<AntigravityLSEndpoint?>(nil)
        await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self] = .liveValue
            $0[AntigravityConversationClient.self].rename = { endpoint, _, title, _, beforeWrite in
                seenEndpoint.setValue(endpoint)
                do {
                    try await MainActor.run { try beforeWrite { } }
                    return .applied(title)
                } catch {
                    return .notSent(reason: error.localizedDescription, fallbackEligible: false)
                }
            }
        } operation: {
            let outcome = await core.renameSessionNative("Hook Title", context: ctx) { try $0() }
            #expect(outcome == .applied("Hook Title"))
            #expect(seenEndpoint.value == AntigravityLSEndpoint(address: "127.0.0.1:5387", csrfToken: "hook-secret"))
        }
    }

    @Test("Daemon discovery fails closed without TUI fallback on process/conversation mismatch", arguments: ["stale-runtime", "wrong-presence", "multiple-presence", "unlocked-presence", "missing-presence"])
    func daemonDiscoveryFailsClosedOnIdentityMismatch(scenario: String) async throws {
        let fixture = try LoopbackDaemonFixture()
        defer { fixture.close() }
        let convA = UUID().uuidString.lowercased()
        let convB = UUID().uuidString.lowercased()
        _ = try fixture.writeDiscoveryFile()

        switch scenario {
        case "wrong-presence":
            try fixture.lockPresence(convB)
        case "multiple-presence":
            try fixture.lockPresence(convA)
            try fixture.lockPresence(convB)
        case "unlocked-presence":
            try fixture.lockPresence(convA, locked: false)
        case "missing-presence":
            break
        default:
            try fixture.lockPresence(convA)
        }

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let invocation = AgentResumeInvocation(
            executable: "/usr/local/bin/agy",
            arguments: ["--no-server"],
            configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": fixture.root.path],
            version: "1.6.4"
        )
        let host = InvocationHost(invocation: invocation)
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        try await core.initialize(
            .init(pluginRoot: fixture.root, stateDir: fixture.root, appVersion: "test", settings: Data(), marketplaceSource: fixture.root),
            host: host
        )
        defer { Task { await core.shutdown() } }

        let ctx = AgentSessionControlContext(
            paneID: "%1",
            workspacePane: workspace,
            pluginID: "antigravity",
            processID: fixture.processID,
            runtimeID: scenario == "stale-runtime" ? "501:\(fixture.pid):1:1" : fixture.runtimeID,
            identityState: .verified(convA),
            workingDirectory: "/repo"
        )
        let calls = LockIsolated(0)
        await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self] = .liveValue
            $0[AntigravityConversationClient.self].rename = { _, _, title, _, _ in
                calls.withValue { $0 += 1 }
                return .applied(title)
            }
        } operation: {
            let outcome = await core.renameSessionNative("Blocked", context: ctx) { try $0() }
            guard case let .notSent(_, fallbackEligible) = outcome else {
                Issue.record("Expected .notSent(fallbackEligible: false) for \(scenario), got \(outcome)")
                return
            }
            #expect(fallbackEligible == false)
            #expect(calls.value == 0)
        }
    }

    @Test("After in-process /new without a new SessionStart hook, daemon discovery renames the live presence conversation and rejects the old one")
    func inProcessNewWithoutHookRenamesLiveConversationOnly() async throws {
        let fixture = try LoopbackDaemonFixture()
        defer { fixture.close() }
        let convA = UUID().uuidString.lowercased()
        let convB = UUID().uuidString.lowercased()
        _ = try fixture.writeDiscoveryFile()
        // Live presence now belongs to convB after /new (no SessionStart hook fired for convB).
        try fixture.lockPresence(convB)

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let invocation = AgentResumeInvocation(
            executable: "/usr/local/bin/agy",
            arguments: ["--no-server"],
            configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": fixture.root.path],
            version: "1.6.4"
        )
        let host = InvocationHost(invocation: invocation)
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        try await core.initialize(
            .init(pluginRoot: fixture.root, stateDir: fixture.root, appVersion: "test", settings: Data(), marketplaceSource: fixture.root),
            host: host
        )
        defer { Task { await core.shutdown() } }

        let parts = fixture.runtimeID.split(separator: ":")
        let uid = try #require(UInt32(parts[0]))
        let startSec = try #require(UInt64(parts[2]))
        let startUsec = try #require(UInt64(parts[3]))
        let peer = try #require(PluginIngressPeer.capture(peerPID: fixture.pid + 1, userID: uid) { pid in
            if pid == fixture.pid + 1 {
                return .init(processID: fixture.pid + 1, parentProcessID: fixture.pid, userID: uid, startSeconds: startSec, startMicroseconds: startUsec + 1)
            }
            if pid == fixture.pid {
                return .init(processID: fixture.pid, parentProcessID: 1, userID: uid, startSeconds: startSec, startMicroseconds: startUsec)
            }
            return nil
        })
        // Older SessionStart from convA (no LS env vars, matching agy 1.6.4).
        let frameA = try IngressFrame(
            pluginID: "antigravity",
            context: ["TMUX_PANE": "%1"],
            payload: JSONSerialization.data(withJSONObject: [
                "hookEventName": "SessionStart",
                "conversationId": convA,
                "sourceSequence": 1,
            ])
        )
        _ = await PluginIngressPeer.$current.withValue(peer) { await core.handleIngress(frameA) }

        let calls = LockIsolated<[String]>([])
        await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self] = .liveValue
            $0[AntigravityConversationClient.self].rename = { _, id, title, _, beforeWrite in
                do {
                    try await MainActor.run { try beforeWrite { calls.withValue { $0.append(id) } } }
                    return .applied(title)
                } catch {
                    return .notSent(reason: error.localizedDescription, fallbackEligible: false)
                }
            }
        } operation: {
            // Renaming live convB succeeds via daemon discovery + presence verification.
            let ctxB = AgentSessionControlContext(
                paneID: "%1", workspacePane: workspace, pluginID: "antigravity",
                processID: fixture.processID, runtimeID: fixture.runtimeID, identityState: .verified(convB), workingDirectory: "/repo"
            )
            let outcomeB = await core.renameSessionNative("New Conv Title", context: ctxB) { try $0() }
            #expect(outcomeB == .applied("New Conv Title"))
            #expect(calls.value == [convB])

            // Stale target convA still fails closed without TUI fallback.
            let ctxA = AgentSessionControlContext(
                paneID: "%1", workspacePane: workspace, pluginID: "antigravity",
                processID: fixture.processID, runtimeID: fixture.runtimeID, identityState: .verified(convA), workingDirectory: "/repo"
            )
            let outcomeA = await core.renameSessionNative("Old Conv Title", context: ctxA) { try $0() }
            guard case let .notSent(_, fallbackEligible) = outcomeA else {
                Issue.record("Expected stale convA to fail closed, got \(outcomeA)")
                return
            }
            #expect(fallbackEligible == false)
            #expect(calls.value == [convB])
        }
    }

    @Test("Daemon discovery falls back cleanly when daemon metadata is missing, insecure, relocated, or ambiguous", arguments: ["missing-file", "wrong-pid", "closed-listener", "port-mismatch", "non-cli-subclient", "duplicate-files", "group-readable-file", "group-readable-dir", "symlink-file", "relocated-app-data"])
    func daemonDiscoveryRejectsUnsafeOrUnavailableFiles(scenario: String) async throws {
        let fixture = try LoopbackDaemonFixture()
        defer { fixture.close() }
        let convID = UUID().uuidString.lowercased()
        try fixture.lockPresence(convID)

        switch scenario {
        case "missing-file":
            break
        case "wrong-pid":
            _ = try fixture.writeDiscoveryFile(pid: fixture.pid + 10_000)
        case "closed-listener":
            _ = try fixture.writeDiscoveryFile()
            fixture.closeListener()
        case "port-mismatch":
            let otherPort = fixture.port == 65_535 ? 65_534 : Int(fixture.port) + 1
            _ = try fixture.writeDiscoveryFile(fileName: "cli_\(otherPort).json", httpPort: Int(fixture.port))
        case "non-cli-subclient":
            _ = try fixture.writeDiscoveryFile(subclientType: "ide")
        case "duplicate-files":
            _ = try fixture.writeDiscoveryFile()
            let otherPort = fixture.port == 65_535 ? 65_534 : Int(fixture.port) + 1
            _ = try fixture.writeDiscoveryFile(fileName: "cli_\(otherPort).json", httpPort: otherPort)
        case "group-readable-file":
            _ = try fixture.writeDiscoveryFile(mode: 0o640)
        case "group-readable-dir":
            _ = try fixture.writeDiscoveryFile()
            try #require(chmod(fixture.daemonDir.path, 0o750) == 0)
        case "symlink-file":
            let real = try fixture.writeDiscoveryFile(fileName: "real.json")
            try FileManager.default.createSymbolicLink(
                at: fixture.daemonDir.appendingPathComponent("cli_\(fixture.port).json"),
                withDestinationURL: real
            )
        case "relocated-app-data":
            _ = try fixture.writeDiscoveryFile()
        default:
            break
        }

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        var configRoots = ["ANTIGRAVITY_GEMINI_DIR": fixture.root.path]
        if scenario == "relocated-app-data" {
            configRoots["ANTIGRAVITY_APP_DATA_DIR"] = fixture.root.appendingPathComponent("custom-app-data").path
        }
        let invocation = AgentResumeInvocation(
            executable: "/usr/local/bin/agy",
            arguments: ["--no-server"],
            configurationRoots: configRoots,
            version: "1.6.4"
        )
        let host = InvocationHost(invocation: invocation)
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        try await core.initialize(
            .init(pluginRoot: fixture.root, stateDir: fixture.root, appVersion: "test", settings: Data(), marketplaceSource: fixture.root),
            host: host
        )
        defer { Task { await core.shutdown() } }

        let ctx = AgentSessionControlContext(
            paneID: "%1", workspacePane: workspace, pluginID: "antigravity",
            processID: fixture.processID, runtimeID: fixture.runtimeID, identityState: .verified(convID), workingDirectory: "/repo"
        )
        let calls = LockIsolated(0)
        await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self] = .liveValue
            $0[AntigravityConversationClient.self].rename = { _, _, title, _, _ in
                calls.withValue { $0 += 1 }
                return .applied(title)
            }
        } operation: {
            let outcome = await core.renameSessionNative("Fallback", context: ctx) { try $0() }
            guard case let .notSent(_, fallbackEligible) = outcome else {
                Issue.record("Expected fallback-eligible .notSent for \(scenario), got \(outcome)")
                return
            }
            #expect(fallbackEligible == true)
            #expect(calls.value == 0)
        }
    }

    @Test("Launch-boundary verifyAtLaunch aborts native write with zero transmission if conversation or socket changes after discovery", arguments: ["conversation-switch", "listener-closed"])
    func verifyAtLaunchBlocksPostDiscoveryRace(scenario: String) async throws {
        let fixture = try LoopbackDaemonFixture()
        defer { fixture.close() }
        let convA = UUID().uuidString.lowercased()
        let convB = UUID().uuidString.lowercased()
        _ = try fixture.writeDiscoveryFile()
        let lockA = try fixture.lockPresence(convA)

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let invocation = AgentResumeInvocation(
            executable: "/usr/local/bin/agy",
            arguments: ["--no-server"],
            configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": fixture.root.path],
            version: "1.6.4"
        )
        let host = InvocationHost(invocation: invocation)
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        try await core.initialize(
            .init(pluginRoot: fixture.root, stateDir: fixture.root, appVersion: "test", settings: Data(), marketplaceSource: fixture.root),
            host: host
        )
        defer { Task { await core.shutdown() } }

        let ctx = AgentSessionControlContext(
            paneID: "%1", workspacePane: workspace, pluginID: "antigravity",
            processID: fixture.processID, runtimeID: fixture.runtimeID, identityState: .verified(convA), workingDirectory: "/repo"
        )
        let launched = LockIsolated(false)
        await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self] = .liveValue
            $0[AntigravityConversationClient.self].rename = { endpoint, _, title, _, beforeWrite in
                // Mutate kernel state AFTER discovery succeeded, BEFORE launch gate fires.
                if scenario == "conversation-switch" {
                    fixture.closeLock(lockA)
                    do {
                        _ = try fixture.lockPresence(convB)
                    } catch {
                        Issue.record("Failed to lock switched conversation: \(error)")
                        return .notSent(reason: error.localizedDescription, fallbackEligible: false)
                    }
                } else {
                    fixture.closeListener()
                }
                guard let url = endpoint.url(method: "UpdateConversation") else {
                    Issue.record("Failed to build UpdateConversation URL")
                    return .notSent(reason: "Invalid endpoint URL", fallbackEligible: false)
                }
                return await AntigravityConversationClient.executeRename(
                    request: URLRequest(url: url),
                    beforeWrite: beforeWrite,
                    makeTask: { _, _ in
                        .init(resume: { launched.setValue(true) }, cancel: { })
                    },
                    confirmReadback: { false },
                    title: title
                )
            }
        } operation: {
            let outcome = await core.renameSessionNative("Raced", context: ctx) { try $0() }
            guard case let .notSent(_, fallbackEligible) = outcome else {
                Issue.record("Expected .notSent(fallbackEligible: false) on launch-boundary race (\(scenario)), got \(outcome)")
                return
            }
            #expect(fallbackEligible == false)
            #expect(launched.value == false)
        }
    }

    @Test(
        "R1: Missing discovery file or closed listener still fails closed without TUI fallback when presence switched to another conversation",
        arguments: ["missing-file", "closed-listener"]
    )
    func endpointUnavailableWithSwitchedConversationBlocksFallback(scenario: String) async throws {
        let fixture = try LoopbackDaemonFixture()
        defer { fixture.close() }
        let convA = UUID().uuidString.lowercased()
        let convB = UUID().uuidString.lowercased()
        if scenario == "closed-listener" {
            _ = try fixture.writeDiscoveryFile()
            fixture.closeListener()
        }
        try fixture.lockPresence(convB)

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let invocation = AgentResumeInvocation(
            executable: "/usr/local/bin/agy",
            arguments: ["--no-server"],
            configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": fixture.root.path],
            version: "1.6.4"
        )
        let host = InvocationHost(invocation: invocation)
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        try await core.initialize(
            .init(pluginRoot: fixture.root, stateDir: fixture.root, appVersion: "test", settings: Data(), marketplaceSource: fixture.root),
            host: host
        )
        defer { Task { await core.shutdown() } }

        let ctx = AgentSessionControlContext(
            paneID: "%1",
            workspacePane: workspace,
            pluginID: "antigravity",
            processID: fixture.processID,
            runtimeID: fixture.runtimeID,
            identityState: .verified(convA),
            workingDirectory: "/repo"
        )
        let calls = LockIsolated(0)
        await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self] = .liveValue
            $0[AntigravityConversationClient.self].rename = { _, _, title, _, _ in
                calls.withValue { $0 += 1 }
                return .applied(title)
            }
        } operation: {
            let outcome = await core.renameSessionNative("Stale A Title", context: ctx) { try $0() }
            guard case let .notSent(_, fallbackEligible) = outcome else {
                Issue.record("Expected .notSent(fallbackEligible: false) for switched presence under \(scenario), got \(outcome)")
                return
            }
            #expect(fallbackEligible == false)
            #expect(calls.value == 0)
        }
    }

    @Test(
        "R3: Dual-process competing presence lock blocks native rename and launch verification while allowing benign read-only probes",
        arguments: ["unlocked-target-competitor-flock", "sticky-fhaslock-competitor-flock", "posix-fcntl-competitor", "benign-readonly-probe"]
    )
    func dualProcessCompetingPresenceLockOwnership(scenario: String) async throws {
        let fixture = try LoopbackDaemonFixture()
        defer { fixture.close() }
        let convID = UUID().uuidString.lowercased()
        _ = try fixture.writeDiscoveryFile()
        let lockPath = fixture.presenceDir.appendingPathComponent(convID + ".lock").path

        let targetFD: Int32
        if scenario == "sticky-fhaslock-competitor-flock" {
            // Acquire and release flock so parent FD retains sticky XNU FHASLOCK (0x4000) without holding the lock.
            targetFD = try fixture.lockPresence(convID, locked: true)
            try #require(flock(targetFD, LOCK_UN) == 0)
        } else if scenario == "benign-readonly-probe" {
            targetFD = try fixture.lockPresence(convID, locked: true)
        } else {
            targetFD = try fixture.lockPresence(convID, locked: false)
        }
        _ = targetFD

        let childScript: String
        switch scenario {
        case "posix-fcntl-competitor":
            childScript = """
            import fcntl, os, sys, time
            fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o600)
            fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            print("ready", flush=True)
            sys.stdin.read()
            """
        case "benign-readonly-probe":
            childScript = """
            import os, sys
            fd = os.open(sys.argv[1], os.O_RDONLY)
            print("ready", flush=True)
            sys.stdin.read()
            """
        default:
            childScript = """
            import fcntl, os, sys
            fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            print("ready", flush=True)
            sys.stdin.read()
            """
        }

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", childScript, lockPath]
        let outPipe = Pipe()
        let inPipe = Pipe()
        child.standardOutput = outPipe
        child.standardInput = inPipe
        try child.run()
        defer {
            try? inPipe.fileHandleForWriting.close()
            if child.isRunning {
                child.terminate()
                child.waitUntilExit()
            }
        }
        var readyLine = Data()
        while let byte = try outPipe.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data([10]) {
            readyLine.append(byte)
        }
        try #require(String(bytes: readyLine, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) == "ready")

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let invocation = AgentResumeInvocation(
            executable: "/usr/local/bin/agy",
            arguments: ["--no-server"],
            configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": fixture.root.path],
            version: "1.6.4"
        )
        let host = InvocationHost(invocation: invocation)
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        try await core.initialize(
            .init(pluginRoot: fixture.root, stateDir: fixture.root, appVersion: "test", settings: Data(), marketplaceSource: fixture.root),
            host: host
        )
        defer { Task { await core.shutdown() } }

        let ctx = AgentSessionControlContext(
            paneID: "%1",
            workspacePane: workspace,
            pluginID: "antigravity",
            processID: fixture.processID,
            runtimeID: fixture.runtimeID,
            identityState: .verified(convID),
            workingDirectory: "/repo"
        )
        let endpoint = try #require(AntigravityLSEndpoint(address: "127.0.0.1:\(fixture.port)", csrfToken: fixture.csrfToken))
        let launchAllowed = AntigravityDaemonDiscovery.verifyAtLaunch(
            processID: fixture.processID,
            runtimeID: fixture.runtimeID,
            conversationID: convID,
            configurationRoot: fixture.root.path,
            endpoint: endpoint
        )
        let calls = LockIsolated(0)
        await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self] = .liveValue
            $0[AntigravityConversationClient.self].rename = { _, _, title, _, beforeWrite in
                do {
                    try await MainActor.run {
                        try beforeWrite { calls.withValue { $0 += 1 } }
                    }
                    return .applied(title)
                } catch {
                    return .notSent(reason: error.localizedDescription, fallbackEligible: false)
                }
            }
        } operation: {
            let outcome = await core.renameSessionNative("Title", context: ctx) { try $0() }
            if scenario == "benign-readonly-probe" {
                #expect(launchAllowed == true)
                #expect(outcome == .applied("Title"))
                #expect(calls.value == 1)
            } else {
                #expect(launchAllowed == false)
                guard case let .notSent(_, fallbackEligible) = outcome else {
                    Issue.record("Expected .notSent(fallbackEligible: false) for \(scenario), got \(outcome)")
                    return
                }
                #expect(fallbackEligible == false)
                #expect(calls.value == 0)
            }
        }
    }

    @Test(
        "Live isolated agy 1.6.4 native rename succeeds over an unsent draft via real daemon discovery and HTTP readback",
        .enabled(if: ProcessInfo.processInfo.environment["CTRLX_AGY_LIVE_RENAME_TEST"] == "1")
    )
    func liveIsolatedAgy16NativeRenameOverDraft() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-agy-live-rename-\(UUID())")
            .resolvingSymlinksInPath()
        let gemini = root.appendingPathComponent(".gemini")
        let appData = gemini.appendingPathComponent("antigravity-cli")
        try FileManager.default.createDirectory(at: appData, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let settingsJSON: [String: Any] = [
            "onboardingComplete": true,
            "modelProvider": "gemini",
            "model": "Fixture",
            "customModelsConfig": ["customModels": ["fixture": [
                "modelName": "gemini-api://fixture",
                "label": "Fixture",
                "toolFormatterType": "TOOL_FORMATTER_TYPE_NONE",
                "modelFeatures": ["supportsThinking": false],
            ]]],
        ]
        try JSONSerialization.data(withJSONObject: settingsJSON)
            .write(to: appData.appendingPathComponent("settings.json"))

        let agyPath = ProcessInfo.processInfo.environment["CTRLX_AGY_BIN"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path
        guard FileManager.default.isExecutableFile(atPath: agyPath) else {
            Issue.record("agy executable not found at \(agyPath)")
            return
        }

        let tmuxCandidates = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
        let tmuxPath = try #require(tmuxCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }))
        let socketName = "ctrlx-agy-live-\(UUID().uuidString.prefix(8))"

        func runTmux(_ args: [String], allowFailure: Bool = false) throws -> String {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: tmuxPath)
            task.arguments = ["-L", socketName, "-f", "/dev/null"] + args
            var env = ProcessInfo.processInfo.environment
            for key in env.keys where key.hasPrefix("ANTIGRAVITY_") || key == "TMUX" || key == "TMUX_PANE" {
                env.removeValue(forKey: key)
            }
            task.environment = env
            let out = Pipe()
            task.standardOutput = out
            task.standardError = out
            try task.run()
            task.waitUntilExit()
            let text = String(bytes: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            if !allowFailure {
                try #require(task.terminationStatus == 0, "tmux \(args) failed: \(text)")
            }
            return text
        }

        defer {
            _ = try? runTmux(["kill-server"], allowFailure: true)
        }

        let agySettings = #"{"modelProvider":"gemini","altScreenMode":"never","agentViewOnStart":false}"#
        _ = try runTmux([
            "new-session", "-d", "-x", "100", "-y", "30", "-c", root.path,
            "-e", "HOME=\(root.path)",
            "-e", "XDG_CONFIG_HOME=\(root.appendingPathComponent(".config").path)",
            "-e", "AGY_CLI_DISABLE_AUTO_UPDATE=1",
            "-e", "ANTIGRAVITY_GEMINI_DIR=\(gemini.path)",
            "-e", "GEMINI_API_KEY=private-fixture-only",
            "-e", "AGY_ADC_AUTH=false",
            "-e", "TERM=xterm-256color",
            "-e", "HTTPS_PROXY=http://127.0.0.1:1",
            "-e", "HTTP_PROXY=http://127.0.0.1:1",
            "-e", "ALL_PROXY=http://127.0.0.1:1",
            "-e", "NO_PROXY=",
            agyPath, "--no-server", "--gemini_dir", gemini.path, "--settings", agySettings,
        ])

        func capturePane() throws -> String {
            try runTmux(["capture-pane", "-p"])
        }

        func waitForScreen(matching predicate: (String) -> Bool, timeoutSeconds: TimeInterval = 20) async throws -> String {
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            var last = ""
            while Date() < deadline {
                last = try capturePane()
                if predicate(last) {
                    return last
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            return last
        }

        let trustMarker = "Do you trust the contents of this project?"
        let readyMarker = "? for shortcuts"
        let initialScreen = try await waitForScreen { $0.contains(trustMarker) || $0.contains(readyMarker) }
        if initialScreen.contains(trustMarker) {
            _ = try runTmux(["send-keys", "Enter"])
            let readyScreen = try await waitForScreen { $0.contains(readyMarker) }
            try #require(readyScreen.contains(readyMarker))
        } else {
            try #require(initialScreen.contains(readyMarker))
        }

        // Trigger /new so agy creates a live conversation and acquires presence/<uuid>.lock.
        _ = try runTmux(["send-keys", "-l", "--", "/new"])
        _ = try runTmux(["send-keys", "Enter"])
        let presenceDir = appData.appendingPathComponent("presence")
        var convID: String?
        let waitDeadline = Date().addingTimeInterval(10)
        while Date() < waitDeadline {
            let locks = (try? FileManager.default.contentsOfDirectory(at: presenceDir, includingPropertiesForKeys: nil)) ?? []
            if let lock = locks.first(where: { $0.pathExtension == "lock" }) {
                let stem = lock.deletingPathExtension().lastPathComponent
                if UUID(uuidString: stem) != nil {
                    convID = stem
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let activeConvID = try #require(convID)

        // R4: Type unsent draft into the real tmux-backed composer and verify it renders before native rename.
        let draft = "unsent user draft"
        _ = try runTmux(["send-keys", "-l", "--", draft])
        let beforeScreen = try await waitForScreen(matching: { $0.contains("> \(draft)") }, timeoutSeconds: 5)
        try #require(beforeScreen.contains("> \(draft)"))

        let pidText = try runTmux(["display-message", "-p", "#{pane_pid}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try #require(Int32(pidText))
        let runtimeID = try #require(AntigravityDaemonDiscovery.processRuntimeID(pid: pid))
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let invocation = AgentResumeInvocation(
            executable: agyPath,
            arguments: ["--no-server", "--gemini_dir", gemini.path],
            configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": gemini.path],
            version: "1.6.4"
        )
        let host = InvocationHost(invocation: invocation)
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        try await core.initialize(
            .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: Data(), marketplaceSource: root),
            host: host
        )
        defer { Task { await core.shutdown() } }

        let ctx = AgentSessionControlContext(
            paneID: "%1",
            workspacePane: workspace,
            pluginID: "antigravity",
            processID: String(pid),
            runtimeID: runtimeID,
            identityState: .verified(activeConvID),
            workingDirectory: root.path
        )
        await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self] = .liveValue
            $0[AntigravityConversationClient.self] = .liveValue
        } operation: {
            let outcome = await core.renameSessionNative("Live Native Renamed", context: ctx) { try $0() }
            #expect(outcome == .applied("Live Native Renamed"))
        }

        // R4: Confirm the full unsent draft is STILL intact on screen after rename,
        // and appending a suffix produces "> unsent user draft +kept" (never cleared or submitted).
        let afterScreen = try capturePane()
        #expect(afterScreen.contains("> \(draft)"))
        let suffix = " +kept"
        _ = try runTmux(["send-keys", "-l", "--", suffix])
        let appendedScreen = try await waitForScreen(matching: { $0.contains("> \(draft)\(suffix)") }, timeoutSeconds: 5)
        #expect(appendedScreen.contains("> \(draft)\(suffix)"))
    }

    private func writeSummaryRow(
        databaseURL: URL,
        conversationID: String,
        parentID: String,
        spawnerID: String,
        nestingDepth: Int,
        nonTopLevel: Int,
        battleID: String
    ) throws {
        var db: OpaquePointer?
        try #require(sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let createSQL = """
        CREATE TABLE IF NOT EXISTS conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            parent_conversation_id TEXT NOT NULL DEFAULT '',
            spawner_conversation_id TEXT NOT NULL DEFAULT '',
            nesting_depth INTEGER NOT NULL DEFAULT 0,
            non_top_level NUMERIC NOT NULL DEFAULT 0,
            battle_id TEXT NOT NULL DEFAULT ''
        );
        """
        try #require(sqlite3_exec(db, createSQL, nil, nil, nil) == SQLITE_OK)
        let insertSQL = """
        INSERT OR REPLACE INTO conversation_summaries
            (conversation_id, parent_conversation_id, spawner_conversation_id, nesting_depth, non_top_level, battle_id)
        VALUES (?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        try #require(sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        conversationID.withCString { _ = sqlite3_bind_text(stmt, 1, $0, -1, transient) }
        parentID.withCString { _ = sqlite3_bind_text(stmt, 2, $0, -1, transient) }
        spawnerID.withCString { _ = sqlite3_bind_text(stmt, 3, $0, -1, transient) }
        sqlite3_bind_int64(stmt, 4, Int64(nestingDepth))
        sqlite3_bind_int64(stmt, 5, Int64(nonTopLevel))
        battleID.withCString { _ = sqlite3_bind_text(stmt, 6, $0, -1, transient) }
        try #require(sqlite3_step(stmt) == SQLITE_DONE)
    }

    @Test(
        "Subagent SessionStart is dropped before polluting LS endpoints, knownConversationRoots, or pending Stops while root /new still succeeds",
        arguments: [
            "presence-before-summary",
            "presence-before-summary-nil-origin",
            "missing-peer-before-summary",
            "unknown-presence-before-summary",
            "no-lock-before-summary",
            "sqlite-busy-unknown-presence",
            "summary-subagent",
            "summary-battle",
            "root-new-switch",
            "root-new-switch-nil-origin",
        ]
    )
    func subagentSessionStartDroppedInCore(scenario: String) async throws {
        let fixture = try LoopbackDaemonFixture()
        defer { fixture.close() }
        let convA = UUID().uuidString.lowercased()
        let convSub = UUID().uuidString.lowercased()
        let convB = UUID().uuidString.lowercased()
        let lockA = try fixture.lockPresence(convA)

        let cliDir = fixture.root.appendingPathComponent("antigravity-cli")
        let artifactA = cliDir.appendingPathComponent("brain/\(convA)")
        let artifactSub = cliDir.appendingPathComponent("brain/\(convSub)")
        let artifactB = cliDir.appendingPathComponent("brain/\(convB)")
        try FileManager.default.createDirectory(at: artifactA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: artifactSub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: artifactB, withIntermediateDirectories: true)

        let summaryDB = cliDir.appendingPathComponent("conversation_summaries.db")
        var busyLockDB: OpaquePointer?
        defer {
            if let busyLockDB {
                _ = sqlite3_exec(busyLockDB, "ROLLBACK;", nil, nil, nil)
                sqlite3_close(busyLockDB)
            }
        }
        switch scenario {
        case "summary-subagent":
            try writeSummaryRow(databaseURL: summaryDB, conversationID: convSub, parentID: convA, spawnerID: convA, nestingDepth: 1, nonTopLevel: 1, battleID: "")
        case "summary-battle":
            try writeSummaryRow(databaseURL: summaryDB, conversationID: convSub, parentID: "", spawnerID: "", nestingDepth: 0, nonTopLevel: 0, battleID: "arm-1")
        case "root-new-switch",
             "root-new-switch-nil-origin":
            try writeSummaryRow(databaseURL: summaryDB, conversationID: convB, parentID: "", spawnerID: "", nestingDepth: 0, nonTopLevel: 0, battleID: "")
        case "sqlite-busy-unknown-presence":
            try writeSummaryRow(databaseURL: summaryDB, conversationID: convSub, parentID: convA, spawnerID: convA, nestingDepth: 1, nonTopLevel: 1, battleID: "")
            try #require(sqlite3_open_v2(summaryDB.path, &busyLockDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            try #require(sqlite3_exec(busyLockDB, "BEGIN EXCLUSIVE;", nil, nil, nil) == SQLITE_OK)
        default:
            break
        }

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let originA = PluginEventOrigin(
            pluginID: "antigravity",
            paneID: "%1",
            workspacePane: workspace,
            conversationID: convA,
            processID: fixture.processID,
            runtimeID: fixture.runtimeID
        )
        let invocation = AgentResumeInvocation(
            executable: "/usr/local/bin/agy",
            arguments: ["--no-server"],
            configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": fixture.root.path],
            version: "1.6.4"
        )
        let usesNilOrigin = [
            "summary-subagent",
            "summary-battle",
            "presence-before-summary-nil-origin",
            "root-new-switch-nil-origin",
        ].contains(scenario)
        let host = InvocationHost(invocation: invocation, origin: usesNilOrigin ? nil : originA)
        let sidecarCalls = LockIsolated(0)
        actor CountingSidecar: PluginCore {
            static let pluginID = "antigravity"
            let calls: LockIsolated<Int>
            init(calls: LockIsolated<Int>) { self.calls = calls }
            func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
            func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
                let payload = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
                // Keep deferred parent Stops unsettled so we can verify subagent
                // SessionStart does not cancel them while root /new does.
                if payload?["hookEventName"] as? String == "Stop" {
                    return nil
                }
                calls.withValue { $0 += 1 }
                let id = payload?["conversationId"] as? String ?? "unknown"
                return PluginEvent(pluginID: "antigravity", sessionID: id, tmuxPane: frame.tmuxPane, conversationStarted: true)
            }
            func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
            func refreshProjects() async { }
            func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
            func install(configRoot _: String?) async throws -> InstallResult { .alreadyInstalled }
            func uninstall(configRoot _: String?) async throws { }
            func installStatus(configRoot _: String?) async -> PluginInstallStatus { .installed(version: "test") }
            func applySettings(_: Data) async -> SettingsResult { .applied }
            func shutdown() async { }
        }
        let core = AntigravityPluginCore(sidecar: CountingSidecar(calls: sidecarCalls))
        let settingsPayload = try JSONSerialization.data(withJSONObject: [
            "additional_config_folders": [fixture.root.path],
        ])
        try await core.initialize(
            .init(pluginRoot: fixture.root, stateDir: fixture.root, appVersion: "test", settings: settingsPayload, marketplaceSource: fixture.root),
            host: host
        )
        defer { Task { await core.shutdown() } }

        let runtimeComponents = fixture.runtimeID.split(separator: ":")
        let peer = try #require(PluginIngressPeer.capture(peerPID: fixture.pid, userID: getuid()) { pid in
            guard pid == fixture.pid else { return nil }
            return .init(
                processID: fixture.pid,
                parentProcessID: 1,
                userID: getuid(),
                startSeconds: UInt64(runtimeComponents[2]) ?? 1,
                startMicroseconds: UInt64(runtimeComponents[3]) ?? 0
            )
        })

        // Seed parent convA LS endpoint + active pendingStop before incoming SessionStart.
        let parentStart = try IngressFrame(
            pluginID: "antigravity",
            context: [
                "TMUX_PANE": "%1",
                "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:5387",
                "CTRLX_AGY_CSRF_TOKEN": "parent-csrf",
            ],
            payload: JSONSerialization.data(withJSONObject: [
                "hookEventName": "SessionStart",
                "conversationId": convA,
                "artifactDirectoryPath": artifactA.path,
                "sourceSequence": 1,
            ])
        )
        let parentStop = try IngressFrame(
            pluginID: "antigravity",
            context: ["TMUX_PANE": "%1"],
            payload: JSONSerialization.data(withJSONObject: [
                "hookEventName": "Stop",
                "conversationId": convA,
                "nativeTurnID": "step-0",
                "fullyIdle": true,
                "terminationReason": "NO_TOOL_CALL",
                "sourceSequence": 2,
            ])
        )

        let isRootSwitch = scenario == "root-new-switch" || scenario == "root-new-switch-nil-origin"
        let incomingID = isRootSwitch ? convB : convSub
        let incomingArtifact = isRootSwitch ? artifactB : artifactSub
        let incomingFrame = try IngressFrame(
            pluginID: "antigravity",
            context: [
                "TMUX_PANE": "%1",
                "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:5388",
                "CTRLX_AGY_CSRF_TOKEN": "incoming-csrf",
            ],
            payload: JSONSerialization.data(withJSONObject: [
                "hookEventName": "SessionStart",
                "conversationId": incomingID,
                "artifactDirectoryPath": incomingArtifact.path,
                "sourceSequence": 3,
            ])
        )

        let forcePresenceOverride = LockIsolated<AntigravityPresenceOwnershipState?>(nil)
        let emitted = LockIsolated(0)
        try await withDependencies {
            var discovery = AntigravityLSEndpointDiscoveryClient.liveValue
            let liveCheck = discovery.livePresence
            discovery.livePresence = { pid, runtime, root in
                if let forced = forcePresenceOverride.value {
                    return forced
                }
                return await liveCheck(pid, runtime, root)
            }
            $0[AntigravityLSEndpointDiscoveryClient.self] = discovery
        } operation: {
            try await PluginIngressPeer.$current.withValue(peer) {
                let deferredParentStart = await core.deferIngress(parentStart) { _ in }
                #expect(deferredParentStart == false)
                let deferredParentStop = await core.deferIngress(parentStop) { _ in }
                #expect(deferredParentStop == true)

                if isRootSwitch {
                    fixture.closeLock(lockA)
                    _ = try fixture.lockPresence(convB)
                } else if scenario == "no-lock-before-summary" {
                    fixture.closeLock(lockA)
                } else if scenario == "unknown-presence-before-summary" || scenario == "sqlite-busy-unknown-presence" {
                    forcePresenceOverride.setValue(.unknown)
                }

                let deferredIncoming: Bool
                let directHandled: PluginEvent?
                if scenario == "missing-peer-before-summary" {
                    (deferredIncoming, directHandled) = await PluginIngressPeer.$current.withValue(nil) {
                        let d = await core.deferIngress(incomingFrame) { _ in
                            emitted.withValue { $0 += 1 }
                        }
                        let h = await core.handleIngress(incomingFrame)
                        return (d, h)
                    }
                } else {
                    deferredIncoming = await core.deferIngress(incomingFrame) { _ in
                        emitted.withValue { $0 += 1 }
                    }
                    directHandled = await core.handleIngress(incomingFrame)
                }

                if isRootSwitch {
                    #expect(deferredIncoming == false)
                    #expect(directHandled?.sessionID == convB)
                    #expect(sidecarCalls.value == 1)
                    let endpointB = await core.resolvedLSEndpoint(paneID: "%1", processID: fixture.processID, runtimeID: fixture.runtimeID, conversationID: convB)
                    #expect(endpointB == AntigravityLSEndpoint(address: "127.0.0.1:5388", csrfToken: "incoming-csrf"))
                    #expect(await core.pendingStops["%1"] == nil)
                } else {
                    #expect(deferredIncoming == true)
                    #expect(directHandled == nil)
                    #expect(emitted.value == 0)
                    #expect(sidecarCalls.value == 0)
                    let endpointA = await core.resolvedLSEndpoint(paneID: "%1", processID: fixture.processID, runtimeID: fixture.runtimeID, conversationID: convA)
                    #expect(endpointA == AntigravityLSEndpoint(address: "127.0.0.1:5387", csrfToken: "parent-csrf"))
                    #expect(await core.pendingStops["%1"]?.conversationID == convA)
                    #expect(await core.supersededStops["%1"] == nil)
                    #expect(await core.knownConversationRoots[convSub] == nil)
                }
            }
        }
    }

    @Test("R4: Historical top-level Stop after switching to B still settles as workflow-only without mutating B state while confirmed subagent Stop is dropped")
    func historicalTopLevelStopAfterSwitchSettlesAsWorkflowOnlyWhileSubagentStopDropped() async throws {
        let fixture = try LoopbackDaemonFixture()
        defer { fixture.close() }
        let convA = UUID().uuidString.lowercased()
        let convB = UUID().uuidString.lowercased()
        let convSub = UUID().uuidString.lowercased()
        _ = try fixture.lockPresence(convB)

        let cliDir = fixture.root.appendingPathComponent("antigravity-cli")
        let artifactA = cliDir.appendingPathComponent("brain/\(convA)")
        let artifactB = cliDir.appendingPathComponent("brain/\(convB)")
        let artifactSub = cliDir.appendingPathComponent("brain/\(convSub)")
        try FileManager.default.createDirectory(at: artifactA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: artifactB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: artifactSub, withIntermediateDirectories: true)

        let summaryDB = cliDir.appendingPathComponent("conversation_summaries.db")
        try writeSummaryRow(databaseURL: summaryDB, conversationID: convA, parentID: "", spawnerID: "", nestingDepth: 0, nonTopLevel: 0, battleID: "")
        try writeSummaryRow(databaseURL: summaryDB, conversationID: convB, parentID: "", spawnerID: "", nestingDepth: 0, nonTopLevel: 0, battleID: "")
        try writeSummaryRow(databaseURL: summaryDB, conversationID: convSub, parentID: convA, spawnerID: convA, nestingDepth: 1, nonTopLevel: 1, battleID: "")

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let originB = PluginEventOrigin(
            pluginID: "antigravity",
            paneID: "%1",
            workspacePane: workspace,
            conversationID: convB,
            processID: fixture.processID,
            runtimeID: fixture.runtimeID
        )
        let invocation = AgentResumeInvocation(
            executable: "/usr/local/bin/agy",
            arguments: ["--no-server"],
            configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": fixture.root.path],
            version: "1.6.4"
        )
        let host = InvocationHost(invocation: invocation, origin: originB)

        actor HistoricalStopSidecar: PluginCore {
            static let pluginID = "antigravity"
            let convB: String
            init(convB: String) { self.convB = convB }
            func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
            func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
                let payload = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
                let eventName = payload?["hookEventName"] as? String
                let id = payload?["conversationId"] as? String ?? "unknown"
                if eventName == "Stop", id == convB {
                    // Keep B's own pendingStop unsettled while A's historical Stop settles.
                    return nil
                }
                guard eventName == "Stop" else {
                    return PluginEvent(pluginID: "antigravity", sessionID: id, tmuxPane: frame.tmuxPane, conversationStarted: true)
                }
                let reason = payload?["terminationReason"] as? String ?? "NO_TOOL_CALL"
                let turnID = payload?["nativeTurnID"] as? String ?? "step-0"
                let kind: PluginWorkflowEvent.Kind = reason == "ERROR" ? .failed : .stopCandidate
                var event = PluginEvent(
                    pluginID: "antigravity",
                    sessionID: id,
                    state: .doneWorking(summary: "Historical \(reason)"),
                    notification: .init(title: "Antigravity CLI", body: "Historical \(reason)", kind: .replyEnded),
                    tmuxPane: frame.tmuxPane,
                    workflow: .init(kind: kind, nativeTurnID: turnID, transcriptPath: "/fixture/\(id)/transcript.jsonl", text: "Historical \(reason)"),
                    workflowBridgeVersion: 1,
                    sourceSequence: payload?["sourceSequence"] as? UInt64
                )
                event.allQuestionsResolved = true
                return event
            }
            func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
            func refreshProjects() async { }
            func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
            func install(configRoot _: String?) async throws -> InstallResult { .alreadyInstalled }
            func uninstall(configRoot _: String?) async throws { }
            func installStatus(configRoot _: String?) async -> PluginInstallStatus { .installed(version: "test") }
            func applySettings(_: Data) async -> SettingsResult { .applied }
            func shutdown() async { }
        }

        let core = AntigravityPluginCore(sidecar: HistoricalStopSidecar(convB: convB))
        let settingsPayload = try JSONSerialization.data(withJSONObject: [
            "additional_config_folders": [fixture.root.path],
        ])
        try await core.initialize(
            .init(pluginRoot: fixture.root, stateDir: fixture.root, appVersion: "test", settings: settingsPayload, marketplaceSource: fixture.root),
            host: host
        )
        defer { Task { await core.shutdown() } }

        let runtimeComponents = fixture.runtimeID.split(separator: ":")
        let peer = try #require(PluginIngressPeer.capture(peerPID: fixture.pid, userID: getuid()) { pid in
            guard pid == fixture.pid else { return nil }
            return .init(
                processID: fixture.pid,
                parentProcessID: 1,
                userID: getuid(),
                startSeconds: UInt64(runtimeComponents[2]) ?? 1,
                startMicroseconds: UInt64(runtimeComponents[3]) ?? 0
            )
        })

        // Seed B's active LS endpoint and pendingStop.
        let startB = try IngressFrame(
            pluginID: "antigravity",
            context: [
                "TMUX_PANE": "%1",
                "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:5490",
                "CTRLX_AGY_CSRF_TOKEN": "csrf-b",
            ],
            payload: JSONSerialization.data(withJSONObject: [
                "hookEventName": "SessionStart",
                "conversationId": convB,
                "artifactDirectoryPath": artifactB.path,
                "sourceSequence": 10,
            ])
        )
        let pendingStopB = try IngressFrame(
            pluginID: "antigravity",
            context: ["TMUX_PANE": "%1"],
            payload: JSONSerialization.data(withJSONObject: [
                "hookEventName": "Stop",
                "conversationId": convB,
                "nativeTurnID": "step-0",
                "fullyIdle": true,
                "terminationReason": "NO_TOOL_CALL",
                "sourceSequence": 11,
            ])
        )
        let historicalFinalStopA = try IngressFrame(
            pluginID: "antigravity",
            context: [
                "TMUX_PANE": "%1",
                "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:5300",
                "CTRLX_AGY_CSRF_TOKEN": "stale-csrf-a",
            ],
            payload: JSONSerialization.data(withJSONObject: [
                "hookEventName": "Stop",
                "conversationId": convA,
                "artifactDirectoryPath": artifactA.path,
                "nativeTurnID": "step-0",
                "fullyIdle": true,
                "terminationReason": "NO_TOOL_CALL",
                "sourceSequence": 5,
            ])
        )
        let historicalFailedStopA = try IngressFrame(
            pluginID: "antigravity",
            context: [
                "TMUX_PANE": "%1",
                "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:5301",
                "CTRLX_AGY_CSRF_TOKEN": "stale-csrf-a-err",
            ],
            payload: JSONSerialization.data(withJSONObject: [
                "hookEventName": "Stop",
                "conversationId": convA,
                "artifactDirectoryPath": artifactA.path,
                "nativeTurnID": "step-0",
                "fullyIdle": true,
                "terminationReason": "ERROR",
                "sourceSequence": 6,
            ])
        )
        let subagentStop = try IngressFrame(
            pluginID: "antigravity",
            context: ["TMUX_PANE": "%1"],
            payload: JSONSerialization.data(withJSONObject: [
                "hookEventName": "Stop",
                "conversationId": convSub,
                "artifactDirectoryPath": artifactSub.path,
                "nativeTurnID": "step-0",
                "fullyIdle": true,
                "terminationReason": "NO_TOOL_CALL",
                "sourceSequence": 12,
            ])
        )

        let emitted = LockIsolated<[PluginEvent]>([])
        try await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self] = .liveValue
        } operation: {
            try await PluginIngressPeer.$current.withValue(peer) {
                #expect(await core.deferIngress(startB) { _ in } == false)
                #expect(await core.deferIngress(pendingStopB) { _ in } == true)

                // 1. Delayed top-level A Stop settles in supersededStops and emits workflow-only evidence.
                #expect(await core.deferIngress(historicalFinalStopA) { event in
                    emitted.withValue { $0.append(event) }
                } == true)
                for _ in 0..<50 where emitted.value.isEmpty {
                    try await Task.sleep(for: .milliseconds(20))
                }
                let settledA = try #require(emitted.value.first)
                #expect(settledA.sessionID == convA)
                #expect(settledA.workflow?.kind == .stopCandidate)
                #expect(settledA.workflow?.nativeTurnID == "step-0")
                #expect(settledA.state == nil)
                #expect(settledA.notification == nil)
                #expect(settledA.allQuestionsResolved == nil)

                // 2. Direct historical failed Stop through handleIngress returns workflow-only without touching B.
                let directFailed = try #require(await core.handleIngress(historicalFailedStopA))
                #expect(directFailed.sessionID == convA)
                #expect(directFailed.workflow?.kind == .failed)
                #expect(directFailed.state == nil)
                #expect(directFailed.notification == nil)

                // 3. Confirmed subagent Stop is still dropped on both deferIngress and handleIngress.
                let subEmitted = LockIsolated(0)
                #expect(await core.deferIngress(subagentStop) { _ in subEmitted.withValue { $0 += 1 } } == true)
                #expect(await core.handleIngress(subagentStop) == nil)
                try await Task.sleep(for: .milliseconds(50))
                #expect(subEmitted.value == 0)

                // 4. B's LS endpoint and active pendingStop remain completely untouched.
                let endpointB = await core.resolvedLSEndpoint(paneID: "%1", processID: fixture.processID, runtimeID: fixture.runtimeID, conversationID: convB)
                #expect(endpointB == AntigravityLSEndpoint(address: "127.0.0.1:5490", csrfToken: "csrf-b"))
                #expect(await core.pendingStops["%1"]?.conversationID == convB)
            }
        }
    }

    @Test("R4: No-SessionStart /new via PreInvocation retains A's settling Stop once as workflow-only while B proceeds cleanly")
    func preInvocationSwitchWithoutSessionStartRetainsPriorSettlingStop() async throws {
        let fixture = try LoopbackDaemonFixture()
        defer { fixture.close() }
        let convA = UUID().uuidString.lowercased()
        let convB = UUID().uuidString.lowercased()
        let lockA = try fixture.lockPresence(convA)

        let cliDir = fixture.root.appendingPathComponent("antigravity-cli")
        let artifactA = cliDir.appendingPathComponent("brain/\(convA)")
        let artifactB = cliDir.appendingPathComponent("brain/\(convB)")
        try FileManager.default.createDirectory(at: artifactA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: artifactB, withIntermediateDirectories: true)

        let summaryDB = cliDir.appendingPathComponent("conversation_summaries.db")
        try writeSummaryRow(databaseURL: summaryDB, conversationID: convA, parentID: "", spawnerID: "", nestingDepth: 0, nonTopLevel: 0, battleID: "")
        try writeSummaryRow(databaseURL: summaryDB, conversationID: convB, parentID: "", spawnerID: "", nestingDepth: 0, nonTopLevel: 0, battleID: "")

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let originA = PluginEventOrigin(
            pluginID: "antigravity",
            paneID: "%1",
            workspacePane: workspace,
            conversationID: convA,
            processID: fixture.processID,
            runtimeID: fixture.runtimeID
        )
        let invocation = AgentResumeInvocation(
            executable: "/usr/local/bin/agy",
            arguments: ["--no-server"],
            configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": fixture.root.path],
            version: "1.6.4"
        )
        let host = InvocationHost(invocation: invocation, origin: originA)
        let releaseStopA = LockIsolated(false)
        let sawSpoofedFlag = LockIsolated(false)

        actor GatedStopSidecar: PluginCore {
            static let pluginID = "antigravity"
            let releaseStopA: LockIsolated<Bool>
            let sawSpoofedFlag: LockIsolated<Bool>
            init(releaseStopA: LockIsolated<Bool>, sawSpoofedFlag: LockIsolated<Bool>) {
                self.releaseStopA = releaseStopA
                self.sawSpoofedFlag = sawSpoofedFlag
            }
            func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
            func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
                let payload = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
                let eventName = payload?["hookEventName"] as? String
                let id = payload?["conversationId"] as? String ?? "unknown"
                if eventName == "PreInvocation" {
                    if frame.context["CTRLX_HISTORICAL_WORKFLOW_ONLY"] != nil {
                        sawSpoofedFlag.setValue(true)
                    }
                    return PluginEvent(
                        pluginID: "antigravity",
                        sessionID: id,
                        state: .working,
                        tmuxPane: frame.tmuxPane,
                        workflow: .init(kind: .submitted, nativeTurnID: "step-0", transcriptPath: "/fixture/\(id)/transcript.jsonl", text: "Task B"),
                        workflowBridgeVersion: 1,
                        sourceSequence: payload?["sourceSequence"] as? UInt64
                    )
                }
                guard eventName == "Stop", releaseStopA.value else { return nil }
                var event = PluginEvent(
                    pluginID: "antigravity",
                    sessionID: id,
                    state: .doneWorking(summary: "A done"),
                    notification: .init(title: "Antigravity CLI", body: "A done", kind: .replyEnded),
                    tmuxPane: frame.tmuxPane,
                    workflow: .init(kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: "/fixture/\(id)/transcript.jsonl", text: "A done"),
                    workflowBridgeVersion: 1,
                    sourceSequence: payload?["sourceSequence"] as? UInt64
                )
                event.allQuestionsResolved = true
                return event
            }
            func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
            func refreshProjects() async { }
            func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
            func install(configRoot _: String?) async throws -> InstallResult { .alreadyInstalled }
            func uninstall(configRoot _: String?) async throws { }
            func installStatus(configRoot _: String?) async -> PluginInstallStatus { .installed(version: "test") }
            func applySettings(_: Data) async -> SettingsResult { .applied }
            func shutdown() async { }
        }

        let core = AntigravityPluginCore(sidecar: GatedStopSidecar(releaseStopA: releaseStopA, sawSpoofedFlag: sawSpoofedFlag))
        let settingsPayload = try JSONSerialization.data(withJSONObject: [
            "additional_config_folders": [fixture.root.path],
        ])
        try await core.initialize(
            .init(pluginRoot: fixture.root, stateDir: fixture.root, appVersion: "test", settings: settingsPayload, marketplaceSource: fixture.root),
            host: host
        )
        defer { Task { await core.shutdown() } }

        let runtimeComponents = fixture.runtimeID.split(separator: ":")
        let peer = try #require(PluginIngressPeer.capture(peerPID: fixture.pid, userID: getuid()) { pid in
            guard pid == fixture.pid else { return nil }
            return .init(
                processID: fixture.pid,
                parentProcessID: 1,
                userID: getuid(),
                startSeconds: UInt64(runtimeComponents[2]) ?? 1,
                startMicroseconds: UInt64(runtimeComponents[3]) ?? 0
            )
        })

        let stopA = try IngressFrame(
            pluginID: "antigravity",
            context: ["TMUX_PANE": "%1"],
            payload: JSONSerialization.data(withJSONObject: [
                "hookEventName": "Stop",
                "conversationId": convA,
                "artifactDirectoryPath": artifactA.path,
                "nativeTurnID": "step-0",
                "fullyIdle": true,
                "terminationReason": "NO_TOOL_CALL",
                "sourceSequence": 1,
            ])
        )
        let preInvocationB = try IngressFrame(
            pluginID: "antigravity",
            context: [
                "TMUX_PANE": "%1",
                "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:5510",
                "CTRLX_AGY_CSRF_TOKEN": "csrf-b-nosessionstart",
                "CTRLX_HISTORICAL_WORKFLOW_ONLY": "1",
            ],
            payload: JSONSerialization.data(withJSONObject: [
                "hookEventName": "PreInvocation",
                "conversationId": convB,
                "artifactDirectoryPath": artifactB.path,
                "nativeTurnID": "step-0",
                "sourceSequence": 2,
            ])
        )

        let emitted = LockIsolated<[PluginEvent]>([])
        try await withDependencies {
            $0[AntigravityLSEndpointDiscoveryClient.self] = .liveValue
        } operation: {
            try await PluginIngressPeer.$current.withValue(peer) {
                // 1. A's final Stop starts settling in pendingStops.
                #expect(await core.deferIngress(stopA) { event in
                    emitted.withValue { $0.append(event) }
                } == true)
                #expect(await core.pendingStops["%1"]?.conversationID == convA)

                // 2. Process switches to B (/new without SessionStart), and B's PreInvocation arrives.
                fixture.closeLock(lockA)
                _ = try fixture.lockPresence(convB)
                #expect(await core.deferIngress(preInvocationB) { _ in } == false)
                let handledB = try #require(await core.handleIngress(preInvocationB))
                #expect(handledB.sessionID == convB)
                #expect(handledB.state == .working)
                #expect(sawSpoofedFlag.value == false)
                #expect(await core.pendingStops["%1"] == nil)
                #expect(await core.supersededStops["%1"]?.map(\.conversationID) == [convA])

                // 3. Releasing A's Stop settles exactly once as workflow-only without touching B's endpoint.
                releaseStopA.setValue(true)
                for _ in 0..<50 where emitted.value.isEmpty {
                    try await Task.sleep(for: .milliseconds(20))
                }
                try await Task.sleep(for: .milliseconds(120))
                #expect(emitted.value.count == 1)
                let settledA = try #require(emitted.value.first)
                #expect(settledA.sessionID == convA)
                #expect(settledA.workflow?.kind == .stopCandidate)
                #expect(settledA.state == nil)
                #expect(settledA.notification == nil)
                #expect(settledA.allQuestionsResolved == nil)
                let endpointB = await core.resolvedLSEndpoint(paneID: "%1", processID: fixture.processID, runtimeID: fixture.runtimeID, conversationID: convB)
                #expect(endpointB == AntigravityLSEndpoint(address: "127.0.0.1:5510", csrfToken: "csrf-b-nosessionstart"))
            }
        }
    }

    @Test(
        "Real revoked vnode FD in the target process does not break presence or daemon discovery while preserving dual-lock, competing-lock, and session-switch guards",
        arguments: ["unique-lock", "dual-lock", "competing-lock"]
    )
    func revokedVnodeFDInSameProcessPreservesPresenceAndDaemonDiscovery(scenario: String) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-agy-revoked-vnode-\(UUID())")
            .resolvingSymlinksInPath()
        let daemonDir = root.appendingPathComponent("antigravity-cli/daemon")
        let presenceDir = root.appendingPathComponent("antigravity-cli/presence")
        try FileManager.default.createDirectory(at: daemonDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: presenceDir, withIntermediateDirectories: true)
        try #require(chmod(daemonDir.path, 0o700) == 0)
        defer { try? FileManager.default.removeItem(at: root) }

        let convA = UUID().uuidString.lowercased()
        let convB = UUID().uuidString.lowercased()
        let lockAPath = presenceDir.appendingPathComponent("\(convA).lock").path
        let lockBPath = presenceDir.appendingPathComponent("\(convB).lock").path

        let helperScript = """
        import ctypes, ctypes.util, fcntl, os, pty, socket, sys
        scenario, lock_a, lock_b = sys.argv[1], sys.argv[2], sys.argv[3]
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.bind(("127.0.0.1", 0))
        sock.listen(4)
        port = sock.getsockname()[1]

        fd_a = os.open(lock_a, os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(fd_a, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if scenario == "competing-lock":
            # Retain sticky FHASLOCK on fd_a after releasing so a competing holder owns the lock.
            fcntl.flock(fd_a, fcntl.LOCK_UN)
        fd_b = None
        if scenario == "dual-lock":
            fd_b = os.open(lock_b, os.O_RDWR | os.O_CREAT, 0o600)
            fcntl.flock(fd_b, fcntl.LOCK_EX | fcntl.LOCK_NB)

        master, slave = pty.openpty()
        slave_name = os.ttyname(slave)
        libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
        libc.revoke.argtypes = [ctypes.c_char_p]
        libc.revoke.restype = ctypes.c_int
        if libc.revoke(slave_name.encode()) != 0:
            raise OSError(ctypes.get_errno(), "revoke failed")

        sys.stdout.write(f"{port} {slave}\\n")
        sys.stdout.flush()
        sys.stdin.read()
        """

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", helperScript, scenario, lockAPath, lockBPath]
        let outPipe = Pipe()
        let inPipe = Pipe()
        child.standardOutput = outPipe
        child.standardInput = inPipe
        try child.run()
        defer {
            try? inPipe.fileHandleForWriting.close()
            if child.isRunning {
                child.terminate()
                child.waitUntilExit()
            }
        }

        var readyLine = Data()
        while let byte = try outPipe.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data([10]) {
            readyLine.append(byte)
        }
        let tokens = try #require(String(bytes: readyLine, encoding: .utf8))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ")
        try #require(tokens.count == 2)
        let port = try #require(UInt16(tokens[0]))
        let revokedFD = try #require(Int32(tokens[1]))

        var competingFD: Int32 = -1
        if scenario == "competing-lock" {
            competingFD = Darwin.open(lockAPath, O_RDWR | O_CLOEXEC)
            try #require(competingFD >= 0)
            try #require(flock(competingFD, LOCK_EX | LOCK_NB) == 0)
        }
        defer {
            if competingFD >= 0 {
                Darwin.close(competingFD)
            }
        }

        let childPID = child.processIdentifier
        let childPIDText = String(childPID)
        let childRuntimeID = try #require(AntigravityDaemonDiscovery.processRuntimeID(pid: childPID))

        // Confirm the kernel really reports ENOENT on BOTH native queries for the revoked FD.
        var pathInfo = vnode_fdinfowithpath()
        let pathInfoSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        errno = 0
        let pathRead = proc_pidfdinfo(childPID, revokedFD, PROC_PIDFDVNODEPATHINFO, &pathInfo, pathInfoSize)
        let pathErrno = errno
        #expect(pathRead == 0)
        #expect(pathErrno == ENOENT)

        var vnodeInfo = vnode_fdinfo()
        let vnodeInfoSize = Int32(MemoryLayout<vnode_fdinfo>.size)
        errno = 0
        let vnodeRead = proc_pidfdinfo(childPID, revokedFD, PROC_PIDFDVNODEINFO, &vnodeInfo, vnodeInfoSize)
        let vnodeErrno = errno
        #expect(vnodeRead == 0)
        #expect(vnodeErrno == ENOENT)

        let csrfToken = "revoked-csrf-\(UUID().uuidString)"
        let discoveryURL = daemonDir.appendingPathComponent("cli_\(port).json")
        let discoveryJSON: [String: Any] = [
            "pid": Int(childPID),
            "httpsPort": 0,
            "httpPort": Int(port),
            "lsVersion": "1.6.4",
            "csrfToken": csrfToken,
            "subclientType": "cli",
        ]
        try JSONSerialization.data(withJSONObject: discoveryJSON).write(to: discoveryURL)
        try #require(chmod(discoveryURL.path, 0o600) == 0)

        let expectedEndpoint = try #require(AntigravityLSEndpoint(address: "127.0.0.1:\(port)", csrfToken: csrfToken))
        let livePresence = AntigravityDaemonDiscovery.livePresenceOwnership(
            processID: childPIDText,
            runtimeID: childRuntimeID,
            configurationRoot: root.path
        )
        let launchPresence = AntigravityDaemonDiscovery.livePresenceOwnershipAtLaunch(
            processID: childPIDText,
            runtimeID: childRuntimeID,
            configurationRoot: root.path
        )
        let discovered = AntigravityDaemonDiscovery.discover(
            processID: childPIDText,
            runtimeID: childRuntimeID,
            conversationID: convA,
            configurationRoot: root.path
        )
        let verifiedAtLaunch = AntigravityDaemonDiscovery.verifyAtLaunch(
            processID: childPIDText,
            runtimeID: childRuntimeID,
            conversationID: convA,
            configurationRoot: root.path,
            endpoint: expectedEndpoint
        )

        if scenario == "unique-lock" {
            #expect(livePresence == .verified(convA))
            #expect(launchPresence == .verified(convA))
            #expect(discovered == .found(expectedEndpoint))
            #expect(verifiedAtLaunch == true)

            // Session-switch mismatch must still fail closed with the revoked FD present.
            let wrongConv = UUID().uuidString.lowercased()
            let wrongDiscovered = AntigravityDaemonDiscovery.discover(
                processID: childPIDText,
                runtimeID: childRuntimeID,
                conversationID: wrongConv,
                configurationRoot: root.path
            )
            if case .conversationMismatch = wrongDiscovered {
                // expected
            } else {
                Issue.record("Expected .conversationMismatch for switched conversation, got \(wrongDiscovered)")
            }
            #expect(
                AntigravityDaemonDiscovery.verifyAtLaunch(
                    processID: childPIDText,
                    runtimeID: childRuntimeID,
                    conversationID: wrongConv,
                    configurationRoot: root.path,
                    endpoint: expectedEndpoint
                ) == false
            )
        } else {
            #expect(livePresence == .unknown)
            #expect(launchPresence == .unknown)
            if case .conversationMismatch = discovered {
                // expected
            } else {
                Issue.record("Expected .conversationMismatch for \(scenario), got \(discovered)")
            }
            #expect(verifiedAtLaunch == false)
        }
    }

    @Test("Vnode path failure classifier enforces secondary VNODEINFO checks for ENOENT/EPERM and fails closed on writable files, EBADF, short reads, and ESRCH")
    func vnodePathInspectionFailureClassifierCoversAllBranches() {
        let writableRegular = AntigravityDaemonDiscovery.VnodeInfoProbeResult.vnode(
            openFlags: UInt32(FWRITE | FREAD),
            mode: UInt16(S_IFREG | 0o600)
        )
        let readonlyRegular = AntigravityDaemonDiscovery.VnodeInfoProbeResult.vnode(
            openFlags: UInt32(FREAD),
            mode: UInt16(S_IFREG | 0o600)
        )
        let writableDirectory = AntigravityDaemonDiscovery.VnodeInfoProbeResult.vnode(
            openFlags: UInt32(FWRITE),
            mode: UInt16(S_IFDIR | 0o700)
        )
        let writableCharDevice = AntigravityDaemonDiscovery.VnodeInfoProbeResult.vnode(
            openFlags: UInt32(FWRITE | FREAD),
            mode: UInt16(S_IFCHR | 0o620)
        )

        // Primary ENOENT / EPERM -> secondary ENOENT / EPERM skips with accurate permissionDenied flag.
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: ENOENT, vnodeInfoProbe: { _, _ in .error(ENOENT) }) == .skip(permissionDenied: false))
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: ENOENT, vnodeInfoProbe: { _, _ in .error(EPERM) }) == .skip(permissionDenied: true))
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: EPERM, vnodeInfoProbe: { _, _ in .error(EPERM) }) == .skip(permissionDenied: true))
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: EPERM, vnodeInfoProbe: { _, _ in .error(ENOENT) }) == .skip(permissionDenied: true))

        // Primary ENOENT / EPERM -> secondary proves non-writable or non-regular file -> skips.
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: ENOENT, vnodeInfoProbe: { _, _ in readonlyRegular }) == .skip(permissionDenied: false))
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: ENOENT, vnodeInfoProbe: { _, _ in writableDirectory }) == .skip(permissionDenied: false))
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: ENOENT, vnodeInfoProbe: { _, _ in writableCharDevice }) == .skip(permissionDenied: false))
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: EPERM, vnodeInfoProbe: { _, _ in readonlyRegular }) == .skip(permissionDenied: true))
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: EPERM, vnodeInfoProbe: { _, _ in writableDirectory }) == .skip(permissionDenied: true))

        // Primary ENOENT / EPERM -> secondary reveals live writable regular file -> fail closed (.retryable).
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: ENOENT, vnodeInfoProbe: { _, _ in writableRegular }) == .retryable)
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: EPERM, vnodeInfoProbe: { _, _ in writableRegular }) == .retryable)

        // Either stage ESRCH -> .failed immediately.
        var secondaryCalled = false
        #expect(
            AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: ESRCH) { _, _ in
                secondaryCalled = true
                return .error(ENOENT)
            } == .failed
        )
        #expect(secondaryCalled == false)
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: ENOENT, vnodeInfoProbe: { _, _ in .error(ESRCH) }) == .failed)
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: EPERM, vnodeInfoProbe: { _, _ in .error(ESRCH) }) == .failed)

        // Either stage EBADF, unknown errno (including 0), or unexpected short read -> .retryable.
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: EBADF) { _, _ in
            secondaryCalled = true
            return .error(ENOENT)
        } == .retryable)
        #expect(secondaryCalled == false)
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: EIO, vnodeInfoProbe: { _, _ in .error(ENOENT) }) == .retryable)
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: 0, vnodeInfoProbe: { _, _ in .error(ENOENT) }) == .retryable)
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: nil, vnodeInfoProbe: { _, _ in .error(ENOENT) }) == .retryable)
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: ENOENT, vnodeInfoProbe: { _, _ in .error(EBADF) }) == .retryable)
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: ENOENT, vnodeInfoProbe: { _, _ in .error(EIO) }) == .retryable)
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: EPERM, vnodeInfoProbe: { _, _ in .error(0) }) == .retryable)
        #expect(AntigravityDaemonDiscovery.vnodePathInspectionFailureAction(pid: 100, fd: 5, errorCode: EPERM, vnodeInfoProbe: { _, _ in .shortRead }) == .retryable)
    }

    @Test("scanVnodePresence fails closed when the whole scan is permission-denied or hits a path-restricted writable file, while allowing partial EPERM/ENOENT skips")
    func scanVnodePresenceEnforcesWholeScanPermissionAndWritableFileGuards() throws {
        let presenceDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctrlx-scan-vnode-\(UUID())")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: presenceDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: presenceDir) }

        let convA = UUID().uuidString.lowercased()
        let convB = UUID().uuidString.lowercased()
        let lockAPath = presenceDir.appendingPathComponent("\(convA).lock").path
        let lockBPath = presenceDir.appendingPathComponent("\(convB).lock").path
        let regularLogPath = presenceDir.deletingLastPathComponent().appendingPathComponent("cli.log").path

        func vnodeFD(_ fd: Int32) -> proc_fdinfo {
            proc_fdinfo(proc_fd: fd, proc_fdtype: UInt32(PROX_FDTYPE_VNODE))
        }

        let fds = [vnodeFD(10), vnodeFD(11), vnodeFD(12)]
        let writableRegularFlags = UInt32(FWRITE | FREAD | 0x4000)
        let regularMode = UInt16(S_IFREG | 0o600)

        // 1. Whole scan denied with EPERM -> .failed (never misreports .none / unlocked).
        let allDenied = AntigravityDaemonDiscovery.scanVnodePresence(
            pid: 100,
            descriptors: fds[...],
            presenceDirectory: presenceDir,
            vnodePathProbe: { _, _ in .error(EPERM) },
            vnodeInfoProbe: { _, _ in .error(EPERM) }
        )
        #expect(allDenied == .failed)

        // 2. Mix of EPERM + ENOENT revoked with zero readable path vnodes -> still .failed.
        let mixedDeniedNoReadable = AntigravityDaemonDiscovery.scanVnodePresence(
            pid: 100,
            descriptors: fds[...],
            presenceDirectory: presenceDir,
            vnodePathProbe: { _, fd in fd == 10 ? .error(ENOENT) : .error(EPERM) },
            vnodeInfoProbe: { _, fd in fd == 10 ? .error(ENOENT) : .error(EPERM) }
        )
        #expect(mixedDeniedNoReadable == .failed)

        // 3. Revoked-only vnodes (no EPERM) -> legitimately .snapshot(.none).
        let revokedOnly = AntigravityDaemonDiscovery.scanVnodePresence(
            pid: 100,
            descriptors: fds[...],
            presenceDirectory: presenceDir,
            vnodePathProbe: { _, _ in .error(ENOENT) },
            vnodeInfoProbe: { _, _ in .error(ENOENT) }
        )
        #expect(revokedOnly == .snapshot(.none))

        // 4. Readable lock alongside partial EPERM + revoked ENOENT -> .snapshot(.unique(lockA)).
        let lockWithPartialSkips = AntigravityDaemonDiscovery.scanVnodePresence(
            pid: 100,
            descriptors: fds[...],
            presenceDirectory: presenceDir,
            vnodePathProbe: { _, fd in
                switch fd {
                case 10: .error(ENOENT)
                case 11: .error(EPERM)
                default: .vnode(openFlags: writableRegularFlags, mode: regularMode, device: 1, inode: 42, path: lockAPath)
                }
            },
            vnodeInfoProbe: { _, fd in fd == 10 ? .error(ENOENT) : .error(EPERM) }
        )
        #expect(
            lockWithPartialSkips == .snapshot(.unique(.init(sessionID: convA, device: 1, inode: 42, hasFlockFlag: true)))
        )

        // 5. Readable non-lock vnode alongside partial EPERM -> .snapshot(.none).
        let readableNonLockWithEperm = AntigravityDaemonDiscovery.scanVnodePresence(
            pid: 100,
            descriptors: fds[...],
            presenceDirectory: presenceDir,
            vnodePathProbe: { _, fd in
                fd == 10
                    ? .vnode(openFlags: UInt32(FWRITE), mode: regularMode, device: 1, inode: 99, path: regularLogPath)
                    : .error(EPERM)
            },
            vnodeInfoProbe: { _, _ in .error(EPERM) }
        )
        #expect(readableNonLockWithEperm == .snapshot(.none))

        // 6. EPERM whose secondary VNODEINFO reveals a writable regular file -> .retryable (fail closed).
        let epermWritableRegular = AntigravityDaemonDiscovery.scanVnodePresence(
            pid: 100,
            descriptors: fds[...],
            presenceDirectory: presenceDir,
            vnodePathProbe: { _, fd in
                fd == 10
                    ? .vnode(openFlags: writableRegularFlags, mode: regularMode, device: 1, inode: 42, path: lockAPath)
                    : .error(EPERM)
            },
            vnodeInfoProbe: { _, _ in .vnode(openFlags: UInt32(FWRITE), mode: regularMode) }
        )
        #expect(epermWritableRegular == .retryable)

        // 7. Dual live locks alongside revoked FD still return .ambiguous.
        let dualLocksWithRevoked = AntigravityDaemonDiscovery.scanVnodePresence(
            pid: 100,
            descriptors: fds[...],
            presenceDirectory: presenceDir,
            vnodePathProbe: { _, fd in
                switch fd {
                case 10: .error(ENOENT)
                case 11: .vnode(openFlags: writableRegularFlags, mode: regularMode, device: 1, inode: 42, path: lockAPath)
                default: .vnode(openFlags: writableRegularFlags, mode: regularMode, device: 1, inode: 43, path: lockBPath)
                }
            },
            vnodeInfoProbe: { _, _ in .error(ENOENT) }
        )
        #expect(dualLocksWithRevoked == .snapshot(.ambiguous))

        // 8. Primary short read or EBADF fails closed as .retryable; ESRCH fails as .failed.
        #expect(
            AntigravityDaemonDiscovery.scanVnodePresence(
                pid: 100,
                descriptors: [vnodeFD(10)][...],
                presenceDirectory: presenceDir,
                vnodePathProbe: { _, _ in .shortRead }
            ) == .retryable
        )
        #expect(
            AntigravityDaemonDiscovery.scanVnodePresence(
                pid: 100,
                descriptors: [vnodeFD(10)][...],
                presenceDirectory: presenceDir,
                vnodePathProbe: { _, _ in .error(EBADF) }
            ) == .retryable
        )
        #expect(
            AntigravityDaemonDiscovery.scanVnodePresence(
                pid: 100,
                descriptors: [vnodeFD(10)][...],
                presenceDirectory: presenceDir,
                vnodePathProbe: { _, _ in .error(ESRCH) }
            ) == .failed
        )

        // 9. Missing/empty vip_path on a writable regular file fails closed (.retryable)
        //    and missing/empty vip_path never counts as a readable path to bypass all-EPERM denial.
        let missingPaths: [String?] = [nil, ""]
        for missingPath in missingPaths {
            let writableMissingWithEperm = AntigravityDaemonDiscovery.scanVnodePresence(
                pid: 100,
                descriptors: [vnodeFD(10), vnodeFD(11)][...],
                presenceDirectory: presenceDir,
                vnodePathProbe: { _, fd in
                    fd == 10
                        ? .error(EPERM)
                        : .vnode(openFlags: UInt32(FWRITE), mode: regularMode, device: 1, inode: 77, path: missingPath)
                },
                vnodeInfoProbe: { _, _ in .error(EPERM) }
            )
            #expect(writableMissingWithEperm == .retryable)

            let writableMissingWithValidLock = AntigravityDaemonDiscovery.scanVnodePresence(
                pid: 100,
                descriptors: [vnodeFD(10), vnodeFD(11)][...],
                presenceDirectory: presenceDir,
                vnodePathProbe: { _, fd in
                    fd == 10
                        ? .vnode(openFlags: writableRegularFlags, mode: regularMode, device: 1, inode: 42, path: lockAPath)
                        : .vnode(openFlags: UInt32(FWRITE), mode: regularMode, device: 1, inode: 77, path: missingPath)
                }
            )
            #expect(writableMissingWithValidLock == .retryable)

            let readonlyMissingWithEperm = AntigravityDaemonDiscovery.scanVnodePresence(
                pid: 100,
                descriptors: [vnodeFD(10), vnodeFD(11)][...],
                presenceDirectory: presenceDir,
                vnodePathProbe: { _, fd in
                    fd == 10
                        ? .error(EPERM)
                        : .vnode(openFlags: UInt32(FREAD), mode: regularMode, device: 1, inode: 78, path: missingPath)
                },
                vnodeInfoProbe: { _, _ in .error(EPERM) }
            )
            #expect(readonlyMissingWithEperm == .failed)

            let readonlyMissingWithValidLock = AntigravityDaemonDiscovery.scanVnodePresence(
                pid: 100,
                descriptors: [vnodeFD(10), vnodeFD(11)][...],
                presenceDirectory: presenceDir,
                vnodePathProbe: { _, fd in
                    fd == 10
                        ? .vnode(openFlags: writableRegularFlags, mode: regularMode, device: 1, inode: 42, path: lockAPath)
                        : .vnode(openFlags: UInt32(FREAD), mode: regularMode, device: 1, inode: 78, path: missingPath)
                }
            )
            #expect(
                readonlyMissingWithValidLock == .snapshot(.unique(.init(sessionID: convA, device: 1, inode: 42, hasFlockFlag: true)))
            )
        }
    }
}
