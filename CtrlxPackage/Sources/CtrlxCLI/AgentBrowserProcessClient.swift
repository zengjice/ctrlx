import CtrlxSimulatorProtocol
import Darwin
import Dependencies
import DependenciesMacros
import Foundation

/// Kernel identity, not argv[0], a tmux pane, or an inherited environment token.
struct AgentBrowserProcess: Equatable, Sendable {
    let pid: Int32
    let parentPID: Int32
    let uid: uid_t
    /// Absolute path, or an exact kernel executable name after its file is removed.
    let executable: String
    let startSeconds: UInt64
    let startMicros: UInt64

    var runtimeKey: String {
        "\(pid)-\(startSeconds)-\(startMicros)"
    }

    var agentName: String? {
        agentName(extraProcessNames: [:], disabledProcessNames: [])
    }

    func agentName(extraProcessNames: [String: String], disabledProcessNames: Set<String>) -> String? {
        let path = URL(fileURLWithPath: executable)
        let basename = path.lastPathComponent
        if disabledProcessNames.contains(basename) {
            return nil
        }
        if let custom = extraProcessNames[basename] {
            return custom
        }
        switch basename {
        case "codex": return "Codex"
        case "traex",
             "traecli": return "Traex"
        case "claude": return "Claude Code"
        case "agy": return "Antigravity"
        case "opencode": return "OpenCode"
        case "omp": return "Oh My Pi"
        case "pi": return "Pi"
        default:
            // Claude's native installer resolves its launcher to claude/versions/<version>.
            guard !disabledProcessNames.contains("claude") else { return nil }
            let directory = path.deletingLastPathComponent()
            guard
                directory.lastPathComponent == "versions",
                directory.deletingLastPathComponent().lastPathComponent == "claude",
                basename.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else { return nil }
            return "Claude Code"
        }
    }

    func isSameRuntime(as other: Self) -> Bool {
        pid == other.pid && uid == other.uid && AgentExecutableIdentity.matches(executable, other.executable)
            && startSeconds == other.startSeconds && startMicros == other.startMicros
    }
}

struct AgentBrowserProcessCatalog: Equatable, Sendable {
    let enabled: [String: String]
    let disabled: Set<String>

    static let empty = Self(enabled: [:], disabled: [])

    private struct RegistrySnapshot: Decodable {
        struct Entry: Decodable {
            let id: String
            let enabled: Bool
        }

        let plugins: [Entry]
    }

    private struct ManifestSnapshot: Decodable {
        let id: String
        let display_name: String?
        let process_names: [String]?
    }

    private static let bundledProcessNamesByID: [String: [String]] = [
        "codex": ["codex"],
        "traex": ["traex", "traecli"],
        "claude-code": ["claude"],
        "antigravity": ["agy"],
        "opencode": ["opencode"],
        "pi": ["pi"],
        "omp": ["omp"],
    ]

    /// Loads installed sidecar plugin manifests (`plugin.json` `process_names`)
    /// and honors enabled/disabled entries from `~/.ctrlx/registry.json`.
    static func load(ctrlxRoot: URL? = nil, extraPluginDirectories: [URL] = []) -> Self {
        let root: URL
        if let ctrlxRoot {
            root = ctrlxRoot
        } else if let stateRoot = ProcessInfo.processInfo.environment["CTRLX_STATE_ROOT"], !stateRoot.isEmpty {
            root = URL(fileURLWithPath: stateRoot).deletingLastPathComponent()
        } else {
            root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ctrlx", isDirectory: true)
        }

        var enabledByID: [String: Bool] = [:]
        let registryURL = root.appendingPathComponent("registry.json")
        if
            let data = try? Data(contentsOf: registryURL),
            let registry = try? JSONDecoder().decode(RegistrySnapshot.self, from: data) {
            for entry in registry.plugins {
                enabledByID[entry.id] = entry.enabled
            }
        }

        var enabled: [String: String] = [:]
        var disabled = Set<String>()

        for (pluginID, names) in bundledProcessNamesByID where enabledByID[pluginID] == false {
            disabled.formUnion(names)
        }

        var pluginDirs = [root.appendingPathComponent("plugins", isDirectory: true)]
        pluginDirs.append(contentsOf: extraPluginDirectories)

        let fm = FileManager.default
        for dir in pluginDirs {
            guard let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for child in children {
                let manifestURL = child.appendingPathComponent("plugin.json")
                guard
                    let data = try? Data(contentsOf: manifestURL),
                    let manifest = try? JSONDecoder().decode(ManifestSnapshot.self, from: data),
                    let names = manifest.process_names, !names.isEmpty else { continue }
                if enabledByID[manifest.id] == false {
                    disabled.formUnion(names)
                    for name in names {
                        enabled.removeValue(forKey: name)
                    }
                } else {
                    let displayName = manifest.display_name?.isEmpty == false ? manifest.display_name! : manifest.id
                    for name in names where !name.isEmpty {
                        enabled[name] = displayName
                        disabled.remove(name)
                    }
                }
            }
        }

        return Self(enabled: enabled, disabled: disabled)
    }
}

@DependencyClient
struct AgentBrowserProcessClient: Sendable {
    var inspect: @Sendable (Int32) throws -> AgentBrowserProcess
    var nativeTUIParent: @Sendable (AgentBrowserProcess) throws -> AgentBrowserProcess? = { _ in nil }
    var processCatalog: (@Sendable () -> AgentBrowserProcessCatalog)?

    /// The nearest supported native or enabled sidecar agent owns the call. A nested agent must
    /// never borrow its parent's group, even if it inherited CTRLX_BROWSER_CONTEXT.
    func callingAgent(from firstPID: Int32, uid: uid_t) throws -> AgentBrowserProcess {
        let catalog = processCatalog?() ?? AgentBrowserProcessCatalog.load()
        var pid = firstPID
        var visited = Set<Int32>()
        for _ in 0..<64 {
            guard pid > 1, visited.insert(pid).inserted else { break }
            let process = try inspect(pid)
            guard process.pid == pid, process.uid == uid else { break }
            if let agentName = process.agentName(extraProcessNames: catalog.enabled, disabledProcessNames: catalog.disabled) {
                try validate(process)
                if agentName == "Codex", let parent = try nativeTUIParent(process) {
                    try validate(parent)
                    return parent
                }
                return process
            }
            pid = process.parentPID
        }
        throw AgentBrowserTransport.Failure(
            "Cannot identify a calling agent process. Run this browser action from a local enabled coding agent tool; no tab was selected or changed."
        )
    }

    func validate(_ process: AgentBrowserProcess) throws {
        guard try process.isSameRuntime(as: inspect(process.pid)) else {
            throw AgentBrowserTransport.Failure("Calling agent exited or changed identity. No browser action was sent.")
        }
    }
}

extension AgentBrowserProcessClient: DependencyKey {
    private static func inspectKernel(_ pid: Int32) throws -> AgentBrowserProcess {
        func info() throws -> proc_bsdinfo {
            var value = proc_bsdinfo()
            guard
                proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &value, Int32(MemoryLayout.size(ofValue: value)))
                == MemoryLayout.size(ofValue: value) else {
                throw AgentBrowserTransport.Failure("Cannot inspect browser caller process \(pid); refusing to guess its identity.")
            }
            return value
        }
        let before = try info()
        // PROC_PIDPATHINFO_MAXSIZE is a C expression macro, not imported by Swift.
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = proc_pidpath(pid, &path, UInt32(path.count))
        let pathError = count > 0 ? 0 : errno
        let kernelName = withUnsafeBytes(of: before.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let after = try info()
        guard
            before.pbi_start_tvsec == after.pbi_start_tvsec,
            before.pbi_start_tvusec == after.pbi_start_tvusec,
            before.pbi_uid == after.pbi_uid, before.pbi_ppid == after.pbi_ppid,
            before.pbi_status != SZOMB, after.pbi_status != SZOMB,
            withUnsafeBytes(of: after.pbi_name, { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }) == kernelName else {
            throw AgentBrowserTransport.Failure("Browser caller changed while resolving its identity.")
        }
        let executablePath = count > 0 ? String(bytes: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8) : nil
        guard let executable = AgentExecutableIdentity.resolve(path: executablePath, errorCode: pathError, kernelName: kernelName) else {
            throw AgentBrowserTransport.Failure("Cannot read browser caller executable \(pid) (errno \(pathError)).")
        }
        return AgentBrowserProcess(
            pid: pid, parentPID: Int32(after.pbi_ppid), uid: after.pbi_uid,
            executable: executable,
            startSeconds: after.pbi_start_tvsec, startMicros: after.pbi_start_tvusec
        )
    }

    static let liveValue = Self(inspect: inspectKernel, nativeTUIParent: { process in
        guard
            process.agentName == "Codex", process.parentPID > 1,
            let parent = try? Self.inspectKernel(process.parentPID), parent.agentName == "Codex" else { return nil }
        let parentRuntime = "\(parent.uid):\(parent.pid):\(parent.startSeconds):\(parent.startMicros)"
        let childRuntime = "\(process.uid):\(process.pid):\(process.startSeconds):\(process.startMicros)"
        guard
            let record = AgentNativeProcessRecord.read(directory: "/tmp/ctrlx-native-chat-\(getuid())", processID: parent.pid, runtimeID: parentRuntime),
            record.serverPID == process.pid, record.serverRuntimeID == childRuntime else { return nil }
        return parent
    })
}
