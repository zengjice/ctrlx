import ConcurrencyExtras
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
        var seenOrigins: [PluginEventOrigin] = []

        init(invocation: AgentResumeInvocation?) {
            self.invocation = invocation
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
}
