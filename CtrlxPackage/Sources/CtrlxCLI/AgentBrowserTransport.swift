import Darwin
import Dependencies
import DependenciesMacros
import Foundation

/// Local-only protocol, independent of Relay and the existing WKWebView browser.
/// Same-UID software is trusted: this prevents accidental cross-instance routing,
/// not attacks by another process with access to this user's files/environment.
enum AgentBrowserTransport {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) {
            self.description = description
        }
    }

    static let stateDirectory: URL = {
        // Allows the existing isolated CtrlX E2E host to be exercised by real
        // CLI/agent processes without touching production grants/profile.
        if let root = ProcessInfo.processInfo.environment["CTRLX_BROWSER_TEST_STATE_ROOT"] {
            return URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("agent-browser", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ctrlx/agent-browser", isDirectory: true)
    }()

    static func privatePath(_ path: String, type: mode_t) throws {
        var info = stat()
        guard
            lstat(path, &info) == 0, info.st_uid == getuid(),
            info.st_mode & S_IFMT == type, info.st_mode & 0o077 == 0 else {
            throw Failure("Browser control path is missing, not private, or a symlink: \(path)")
        }
    }

    static func request(_ object: [String: Any], socketPath: String, upstream: Bool = false, timeoutSeconds: Int = 15) throws -> Any {
        try privatePath((socketPath as NSString).deletingLastPathComponent, type: S_IFDIR)
        if upstream {
            // Upstream creates its socket with the process umask. The enclosing
            // directory is private 0700; still reject symlinks/wrong UID/type,
            // and verify the connected peer's UID below.
            var info = stat()
            guard lstat(socketPath, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFSOCK else {
                throw Failure("Invalid managed engine socket.")
            }
        } else {
            try privatePath(socketPath, type: S_IFSOCK)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure("Cannot create browser socket.") }
        defer { close(fd) }
        var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard socketPath.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw Failure("Browser socket path too long.")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: Array(socketPath.utf8) + [0])
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw Failure("Agent Browser disconnected. No action was sent. When CtrlX is available, run 'ctrlx browser action tabs' to reconnect.") }
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { throw Failure("Unexpected browser socket owner.") }
        var bytes = try JSONSerialization.data(withJSONObject: object)
        bytes.append(10)
        guard bytes.count <= 65_536 else { throw Failure("Browser request exceeds 64 KB.") }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0 && errno == EINTR {
                    continue
                }
                guard count > 0 else { throw Failure("Browser write failed; not retried.") }
                offset += count
            }
        }
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while !response.contains(10) {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR {
                continue
            }
            guard count > 0 else { throw Failure("Browser response timed out or disconnected; action outcome unknown. Not retried.") }
            response.append(contentsOf: buffer.prefix(count))
            guard response.count <= 9 * 1_024 * 1_024 else { throw Failure("Browser response too large.") }
        }
        guard let json = try JSONSerialization.jsonObject(with: response) as? [String: Any] else {
            throw Failure("Invalid browser response.")
        }
        if upstream {
            // Private managed-daemon protocol only; never surface arbitrary
            // upstream errors containing page URLs or provider credentials.
            guard json["success"] as? Bool == true else {
                throw Failure("Managed page operation failed; inspect the page. Not retried.")
            }
            return json["data"] ?? [:]
        }
        guard json["ok"] as? Bool == true else { throw Failure(json["error"] as? String ?? "Browser operation failed.") }
        return json["result"] ?? [:]
    }

    static func readPrivateJSON(_ url: URL) throws -> [String: Any] {
        try privatePath(url.deletingLastPathComponent().path, type: S_IFDIR)
        try privatePath(url.path, type: S_IFREG)
        let data = try Data(contentsOf: url)
        guard data.count <= 65_536, let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure("Invalid browser context file.")
        }
        return result
    }

    static func writePrivateJSON(_ value: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: value)
        try data.write(to: url, options: .atomic)
        guard chmod(url.path, 0o600) == 0 else { throw Failure("Cannot protect browser context.") }
    }

    /// Serialize context creation and registration across all tools of
    /// one live agent. PID reuse gets a different directory and random secret.
    static func withRunContext<T>(
        for process: AgentBrowserProcess,
        root: URL = stateDirectory,
        operation: (URL, inout [String: Any]) throws -> T
    ) throws -> T {
        let runs = root.appendingPathComponent("runs", isDirectory: true)
        let directory = runs.appendingPathComponent(process.runtimeKey, isDirectory: true)
        let parent = root.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        for path in [root, runs, directory] {
            // Foundation can apply attributes after mkdir, exposing a transient
            // non-private directory to another first caller. Set mode atomically.
            guard mkdir(path.path, 0o700) == 0 || errno == EEXIST else {
                throw Failure("Cannot create private browser identity directory.")
            }
            try privatePath(path.path, type: S_IFDIR)
        }
        let lockPath = directory.appendingPathComponent("lock").path
        let lock = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Failure("Cannot lock browser context.") }
        defer { close(lock) }
        try privatePath(lockPath, type: S_IFREG)
        let deadline = Date().addingTimeInterval(15)
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else {
                throw Failure("Browser identity is busy. No page action was sent; retry after the current registration finishes.")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        defer { flock(lock, LOCK_UN) }
        let contextURL = directory.appendingPathComponent("context.json")
        var context: [String: Any]
        if FileManager.default.fileExists(atPath: contextURL.path) {
            context = try readPrivateJSON(contextURL)
            guard
                (context["pid"] as? NSNumber)?.int32Value == process.pid,
                (context["startSeconds"] as? NSNumber)?.uint64Value == process.startSeconds,
                (context["startMicros"] as? NSNumber)?.uint64Value == process.startMicros,
                let run = context["run"] as? String, UUID(uuidString: run) != nil,
                let secret = context["secret"] as? String, secret.count == 64 else {
                throw Failure("Saved browser identity does not match the calling agent. Refusing to reuse it.")
            }
        } else {
            context = newContext(for: process)
            try writePrivateJSON(context, to: contextURL)
        }
        return try operation(contextURL, &context)
    }

    private static func newContext(for process: AgentBrowserProcess) -> [String: Any] {
        let run = UUID().uuidString
        let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).lastPathComponent
        let label = ProcessInfo.processInfo.environment["CTRLX_BROWSER_LABEL"] ?? "\(folder) / \(process.agentName ?? "Agent")"
        return [
            "run": run,
            "secret": (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: ""),
            "label": String(label.prefix(150)) + " · " + run.prefix(6),
            "pid": process.pid, "startSeconds": process.startSeconds, "startMicros": process.startMicros,
        ]
    }

    static func registeredContext(for operation: String? = nil, root: URL = stateDirectory) throws -> (URL, [String: Any]) {
        @Dependency(AgentBrowserProcessClient.self) var processes
        let owner = try processes.callingAgent(from: getppid(), uid: getuid())
        let context = try withRunContext(for: owner, root: root) { contextURL, context in
            try processes.validate(owner)
            if context["socket"] == nil || operation == "tabs" || operation == "open" {
                @Dependency(AgentBrowserHostClient.self) var host
                try host.prepare(root)
                try processes.validate(owner)
                let endpoint = root.appendingPathComponent("endpoint.json")
                guard FileManager.default.fileExists(atPath: endpoint.path) else {
                    throw Failure("Open the source session in the current CtrlX app on this Mac first. Its embedded browser is not ready; no separate browser was launched.")
                }
                let discovery = try readPrivateJSON(endpoint)
                guard discovery["mode"] as? String == "embedded" else {
                    throw Failure("An older standalone Agent Browser is running. Quit it and open the updated CtrlX app before retrying.")
                }
                guard
                    let socket = discovery["socket"] as? String,
                    let epoch = discovery["epoch"] as? String, !epoch.isEmpty else {
                    throw Failure("Agent Browser endpoint unavailable.")
                }
                var next = context
                if let previousSocket = context["socket"] as? String {
                    guard let previousEpoch = context["epoch"] as? String else { throw Failure("Saved browser registration is incomplete.") }
                    if previousEpoch == epoch {
                        guard previousSocket == socket else { throw Failure("Browser endpoint changed without a new runtime. No action was sent.") }
                        return (contextURL.deletingLastPathComponent(), context)
                    }
                    // A new runtime gets a new grant, not authority over any old
                    // or human-owned page. Same-runtime refusals never reach here.
                    next = newContext(for: owner)
                    next["engine"] = context["engine"]
                }
                try processes.validate(owner)
                var registration = next
                registration["command"] = "register"
                guard
                    let result = try request(registration, socketPath: socket) as? [String: Any],
                    result["epoch"] as? String == epoch else {
                    throw Failure("Invalid instance registration response.")
                }
                try processes.validate(owner)
                next["socket"] = socket
                next["epoch"] = epoch
                context = next
                try writePrivateJSON(context, to: contextURL)
            }
            return (contextURL.deletingLastPathComponent(), context)
        }
        try processes.validate(owner)
        return context
    }

    static func perform(_ arguments: [String: Any]) throws -> Any {
        let (_, context) = try registeredContext(for: arguments["command"] as? String)
        return try perform(arguments, context: context)
    }

    static func perform(_ arguments: [String: Any], context: [String: Any]) throws -> Any {
        guard let socket = context["socket"] as? String else { throw Failure("Missing browser endpoint.") }
        // Identity cannot be overridden by a CLI command or target flag.
        var request = arguments
        for key in ["run", "secret", "epoch"] {
            request[key] = context[key]
        }
        return try self.request(request, socketPath: socket)
    }
}

enum AgentBrowserSocketContext {
    @TaskLocal static var socketPath: String?
}

@DependencyClient
struct AgentBrowserHostClient: Sendable {
    var prepare: @Sendable (URL) throws -> Void
}

extension AgentBrowserHostClient: DependencyKey {
    static let liveValue = Self(prepare: { state in
        let response = try SocketClient.send(
            JSONRPCRequest(
                id: UUID().uuidString,
                method: "browser.start",
                params: ["state": .string(state.resolvingSymlinksInPath().path)]
            ),
            socketPath: AgentBrowserSocketContext.socketPath,
            timeoutSeconds: 15, responseLimit: 4_096
        )
        guard response.ok else {
            throw AgentBrowserTransport.Failure(response.error?.message ?? "Browser host could not start. No page action was sent.")
        }
    })
}
