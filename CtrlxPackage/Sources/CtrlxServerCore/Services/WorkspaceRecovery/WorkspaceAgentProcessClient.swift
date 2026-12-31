import CodexPluginCore
import CtrlxCore
import CtrlxPluginProtocol
import Darwin
import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
package struct WorkspaceAgentProcessClient: Sendable {
    /// When `true`, `liveValue.invocation` reads only `KERN_PROCARGS2`
    /// configuration roots without `mappedImage` VM scans or `--version` probes,
    /// while remaining 100% transparent to test mocks overriding `invocation`.
    @TaskLocal package static var configurationRootsOnly = false

    package var invocation: @Sendable (_ processID: String, _ runtimeID: String) async throws -> AgentResumeInvocation
    package var version: @Sendable (_ executable: String) async -> String?
    package var modelContext: @Sendable (_ processID: String, _ runtimeID: String, _ directory: String, _ discoveryCommand: String?) async throws -> AgentModelContext = { _, _, _, _ in
        throw AgentModelError("The Agent's model discovery environment is unavailable.")
    }

    package var environment: @Sendable (_ processID: String, _ runtimeID: String) async -> [String: String]? = { _, _ in nil }
    package var arguments: @Sendable (_ processID: String, _ runtimeID: String) async -> [String]? = { _, _ in nil }
}

extension WorkspaceAgentProcessClient: DependencyKey {
    package static let liveValue: Self = {
        let reader = WorkspaceAgentProcessReader()
        return Self(
            invocation: { try await reader.invocation(processID: $0, runtimeID: $1, configurationRootsOnly: WorkspaceAgentProcessClient.configurationRootsOnly) },
            version: { await reader.version($0) },
            modelContext: { try await reader.modelContext(processID: $0, runtimeID: $1, directory: $2, discoveryCommand: $3) },
            environment: { reader.environment(processID: $0, runtimeID: $1) },
            arguments: { reader.arguments(processID: $0, runtimeID: $1) }
        )
    }()
}

private actor WorkspaceAgentProcessReader {
    private struct VersionProbeKey: Hashable, Sendable {
        package let executable: String
        package let file: WorkspaceAgentExecutableFile?
    }

    private struct InFlightVersion {
        package let id: UUID
        package let task: Task<String?, Never>
    }

    @Dependency(ProcessRunner.self) private var processes
    private var versions: [String: (file: WorkspaceAgentExecutableFile?, value: String)] = [:]
    private var inFlightVersions: [VersionProbeKey: InFlightVersion] = [:]

    package func version(_ executable: String) async -> String? {
        let file = WorkspaceAgentExecutableFile(executable)
        if let known = versions[executable], known.file == file {
            return known.value
        }
        let key = VersionProbeKey(executable: executable, file: file)
        if let existing = inFlightVersions[key] {
            return await existing.task.value
        }
        let probeID = UUID()
        let runner = processes
        let task = Task<String?, Never> {
            do {
                let result = try await runner.run(executable: executable, arguments: ["--version"], environment: nil, timeout: 5)
                let text = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                let traexInstallation = lines.count == 2 && lines[0].hasPrefix("traecli ") && lines[1].hasPrefix("installation: ")
                return result.isSuccess && !text.isEmpty && text.count <= 100 && (lines.count == 1 || traexInstallation) ? lines[0] : nil
            } catch {
                return nil
            }
        }
        inFlightVersions[key] = InFlightVersion(id: probeID, task: task)
        let value = await task.value
        if inFlightVersions[key]?.id == probeID {
            inFlightVersions.removeValue(forKey: key)
        }
        if let value, WorkspaceAgentExecutableFile(executable) == file {
            versions[executable] = (file, value)
        } else if versions[executable]?.file == file {
            versions[executable] = nil
        }
        return value
    }

    package nonisolated func invocation(processID: String, runtimeID: String, configurationRootsOnly: Bool = false) async throws -> AgentResumeInvocation {
        let startup = try readStartup(processID: processID, runtimeID: runtimeID)
        if configurationRootsOnly {
            try verifyProcess(processID, runtimeID)
            return invocation(startup, version: nil, processVersion: nil)
        }
        if URL(fileURLWithPath: startup.executable).lastPathComponent == "opencode", startup.parsed.environment["OPENCODE_CONFIG_CONTENT"]?.isEmpty == false {
            throw WorkspaceRecoveryError("OpenCode inline configuration cannot be recorded safely. Use a configuration file before Fork or Resume.")
        }
        let file = WorkspaceAgentExecutableFile(startup.executable)
        let image = WorkspaceAgentExecutableFile.mappedImage(processID, executable: startup.executable)
        let cliVersion = await version(startup.executable)
        var processVersion = file != nil && file == image
            && WorkspaceAgentExecutableFile(startup.executable) == file
            && WorkspaceAgentExecutableFile.mappedImage(processID, executable: startup.executable) == image ? cliVersion : nil
        if
            processVersion == nil, cliVersion?.wholeMatch(of: /(?:agy\s+)?1\.[56]\.[0-9]+/) != nil,
            startup.parsed.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil {
            let root = startup.parsed.configurationRoots["ANTIGRAVITY_GEMINI_DIR"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
            processVersion = AntigravityProcessVersionReader.version(processID: processID, runtimeID: runtimeID, configurationRoot: root)
        }
        try verifyProcess(processID, runtimeID)
        return invocation(startup, version: cliVersion, processVersion: processVersion)
    }

    package nonisolated func modelContext(processID: String, runtimeID: String, directory: String, discoveryCommand: String?) async throws -> AgentModelContext {
        let startup = try readStartup(processID: processID, runtimeID: runtimeID)
        let executable = try discoveryExecutable(startup, directory: directory, command: discoveryCommand)
        let cliVersion = await version(executable)
        try Task.checkCancellation()
        try verifyProcess(processID, runtimeID)
        return AgentModelContext(invocation: invocation(startup, version: nil), environment: startup.parsed.environment, directory: directory, discoveryExecutable: executable, discoveryVersion: cliVersion)
    }

    package nonisolated func environment(processID: String, runtimeID: String) -> [String: String]? {
        guard let startup = try? readStartup(processID: processID, runtimeID: runtimeID) else {
            return nil
        }
        return startup.parsed.environment
    }

    package nonisolated func arguments(processID: String, runtimeID: String) -> [String]? {
        guard let startup = try? readStartup(processID: processID, runtimeID: runtimeID) else {
            return nil
        }
        return Array(startup.parsed.arguments.dropFirst())
    }

    private struct Startup {
        package let executable: String
        package var parsed: WorkspaceAgentProcessArguments.Parsed
    }

    nonisolated private func invocation(_ startup: Startup, version: String?, processVersion: String? = nil) -> AgentResumeInvocation {
        AgentResumeInvocation(
            executable: startup.executable,
            arguments: Array(startup.parsed.arguments.dropFirst()),
            configurationRoots: startup.parsed.configurationRoots,
            providerID: startup.parsed.providerID,
            version: version,
            processVersion: processVersion,
            hasGeminiAPIKey: startup.parsed.hasGeminiAPIKey
        )
    }

    nonisolated private func verifyProcess(_ processID: String, _ runtimeID: String) throws {
        guard AgentSessionIdentityClient.processRuntimeID(processID) == runtimeID else {
            throw WorkspaceRecoveryError("The Agent process changed while its startup configuration was being recorded.")
        }
    }

    nonisolated private func readStartup(processID: String, runtimeID: String) throws -> Startup {
        try verifyProcess(processID, runtimeID)
        guard let pid = Int32(processID) else { throw WorkspaceRecoveryError("Invalid Agent process identity.") }
        var path = [UInt8](repeating: 0, count: 4_096)
        let count = proc_pidpath(pid, &path, UInt32(path.count))
        let removed = count <= 0 && errno == ENOENT
        guard count > 0 || removed else { throw WorkspaceRecoveryError("The Agent executable could not be identified.") }
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var length = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 4, length <= 2 * 1_024 * 1_024 else {
            throw WorkspaceRecoveryError("The Agent startup configuration is unavailable.")
        }
        var bytes = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, UInt32(mib.count), &bytes, &length, nil, 0) == 0 else {
            throw WorkspaceRecoveryError("The Agent startup configuration could not be read.")
        }
        var parsed = try WorkspaceAgentProcessArguments.parse(Data(bytes.prefix(length)))
        if
            let binding = CodexNativeChatBinding.read(processID: pid, runtimeID: runtimeID),
            let index = parsed.arguments.firstIndex(of: "--remote"), index + 1 < parsed.arguments.count,
            parsed.arguments[index + 1] == "unix://" + (binding.tuiSocketPath ?? binding.socketPath) {
            parsed.arguments.removeSubrange(index...(index + 1))
        }
        let kernelPath = removed ? nil : String(bytes: path.prefix { $0 != 0 }, encoding: .utf8)
        var searchDirectories: [String] = []
        if !removed, !parsed.executable.hasPrefix("/") {
            if let cwd = Self.processWorkingDirectory(pid), cwd.hasPrefix("/") {
                searchDirectories.append(cwd)
            }
            if let pwd = parsed.environment["PWD"], pwd.hasPrefix("/"), !searchDirectories.contains(pwd) {
                searchDirectories.append(pwd)
            }
        }
        let executable = WorkspaceAgentProcessArguments.resolvedExecutable(
            kernelPath: kernelPath,
            parsedExecutable: parsed.executable,
            searchDirectories: searchDirectories
        )
        guard let executable, executable.hasPrefix("/") else { throw WorkspaceRecoveryError("The Agent executable could not be identified.") }
        try verifyProcess(processID, runtimeID)
        if let script = try WorkspaceAgentProcessArguments.scriptExecutable(kernelExecutable: executable, parsed: parsed, isExecutable: AgentResumeExecutableClient.isExecutableFile(atPath:)) {
            // Node's process.title changes kernel argv to `pi` and blank slots.
            // Invoke the CLI launcher, never `node --version` or `node --session`.
            parsed.arguments = [script] + parsed.arguments.dropFirst().filter { !$0.isEmpty }
            return Startup(executable: script, parsed: parsed)
        }
        return Startup(executable: executable, parsed: parsed)
    }

    private static func processWorkingDirectory(_ pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) == MemoryLayout.size(ofValue: info) else {
            return nil
        }
        return withUnsafeBytes(of: info.pvi_cdir.vip_path) {
            String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
        }
    }

    nonisolated private func discoveryExecutable(_ startup: Startup, directory: String, command: String?) throws -> String {
        if AgentResumeExecutableClient.isExecutableFile(atPath: startup.executable) {
            return startup.executable
        }
        guard let command else {
            throw AgentModelError("This session's model discovery CLI is unavailable. Use /model in this terminal.")
        }
        if let original = startup.parsed.arguments.first, original.hasPrefix("/"), URL(fileURLWithPath: original).lastPathComponent == command, AgentResumeExecutableClient.isExecutableFile(atPath: original) {
            return original
        }
        for component in (startup.parsed.environment["PATH"] ?? "").split(separator: ":", omittingEmptySubsequences: false) {
            let root = component.hasPrefix("/") ? URL(fileURLWithPath: String(component)) : URL(fileURLWithPath: directory).appendingPathComponent(String(component))
            let candidate = root.appendingPathComponent(command).path
            if AgentResumeExecutableClient.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        throw AgentModelError("No installed model discovery CLI was found in this session's PATH. Use /model in this terminal.")
    }
}

/// A pathname can name a new binary while the old executable vnode is still mapped.
private struct WorkspaceAgentExecutableFile: Hashable, Sendable {
    package let device: UInt32
    package let inode: UInt64
    package let size: Int64
    package let modified: Int64
    package let modifiedNanoseconds: Int64
    package let changed: Int64
    package let changedNanoseconds: Int64

    package init?(_ path: String) {
        var value = stat()
        guard stat(path, &value) == 0 else { return nil }
        self.device = UInt32(bitPattern: value.st_dev)
        self.inode = value.st_ino
        self.size = value.st_size
        self.modified = Int64(value.st_mtimespec.tv_sec)
        self.modifiedNanoseconds = Int64(value.st_mtimespec.tv_nsec)
        self.changed = Int64(value.st_ctimespec.tv_sec)
        self.changedNanoseconds = Int64(value.st_ctimespec.tv_nsec)
    }

    private init(_ value: vinfo_stat) {
        self.device = value.vst_dev
        self.inode = value.vst_ino
        self.size = value.vst_size
        self.modified = value.vst_mtime
        self.modifiedNanoseconds = value.vst_mtimensec
        self.changed = value.vst_ctime
        self.changedNanoseconds = value.vst_ctimensec
    }

    package static func mappedImage(_ processID: String, executable: String) -> Self? {
        guard let pid = Int32(processID) else { return nil }
        var path = [UInt8](repeating: 0, count: 4_096)
        guard
            proc_pidpath(pid, &path, UInt32(path.count)) > 0,
            String(bytes: path.prefix { $0 != 0 }, encoding: .utf8) == executable else { return nil }
        var address: UInt64 = 0
        for _ in 0..<128 {
            var region = proc_regionwithpathinfo()
            guard proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, Int32(MemoryLayout.size(ofValue: region))) == MemoryLayout.size(ofValue: region) else { return nil }
            let mappedPath = withUnsafeBytes(of: region.prp_vip.vip_path) {
                String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
            }
            if region.prp_prinfo.pri_protection & UInt32(VM_PROT_EXECUTE) != 0, mappedPath == executable {
                return Self(region.prp_vip.vip_vi.vi_stat)
            }
            let end = region.prp_prinfo.pri_address.addingReportingOverflow(region.prp_prinfo.pri_size)
            guard !end.overflow, end.partialValue > address else { return nil }
            address = end.partialValue
        }
        return nil
    }
}

package enum WorkspaceAgentProcessArguments {
    package struct Parsed: Equatable {
        package var executable = ""
        package var arguments: [String]
        package var configurationRoots: [String: String]
        package var providerID: String?
        package var environment: [String: String] = [:]
        package var hasGeminiAPIKey = false
    }

    private static func isCaseSensitiveVolume(atPath path: String) -> Bool {
        (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? true
    }

    /// An in-place updater (such as `agy`) can rename a running binary to
    /// `<name>.<digits>.old` without unlinking it, causing `proc_pidpath` to follow
    /// the vnode to the `.old` backup while `KERN_PROCARGS2` retains the original
    /// launch path. Prefer the non-backup launch path so Fork, Resume, and version
    /// checks target the active binary instead of relaunching `.old`.
    package static func resolvedExecutable(
        kernelPath: String?,
        parsedExecutable: String,
        searchDirectories: [String] = [],
        resolvePath: (String) -> String = { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
        symlinkDestination: (String) -> String? = { try? FileManager.default.destinationOfSymbolicLink(atPath: $0) },
        isCaseSensitiveDirectory: (String) -> Bool = isCaseSensitiveVolume(atPath:)
    ) -> String? {
        guard let kernelPath else { return parsedExecutable }
        let kernelURL = URL(fileURLWithPath: kernelPath)
        guard let baseName = AgentResumeExecutableClient.updaterBackupBaseName(for: kernelURL.lastPathComponent) else {
            return kernelPath
        }
        let kernelDirectory = resolvePath(kernelURL.deletingLastPathComponent().path)
        let backupName = kernelURL.lastPathComponent
        let caseSensitive = isCaseSensitiveDirectory(kernelDirectory)
        func matchesName(_ lhs: String, _ rhs: String) -> Bool {
            caseSensitive ? lhs == rhs : lhs.compare(rhs, options: .caseInsensitive) == .orderedSame
        }
        func normalizeParentKeepingLeaf(_ rawPath: String) -> String {
            let url = URL(fileURLWithPath: rawPath)
            let parent = resolvePath(url.deletingLastPathComponent().path)
            return URL(fileURLWithPath: parent).appendingPathComponent(url.lastPathComponent).path
        }
        func matchesInKernelDirectory(_ candidate: String, expectedName: String) -> Bool {
            let url = URL(fileURLWithPath: candidate)
            return matchesName(url.lastPathComponent, expectedName)
                && resolvePath(url.deletingLastPathComponent().path) == kernelDirectory
        }
        enum LinkMatch {
            case original
            case backup
            case other
        }
        func inspectLink(_ start: String) -> LinkMatch {
            var current = normalizeParentKeepingLeaf(start)
            var visited: Set<String> = []
            for _ in 0..<16 {
                if matchesInKernelDirectory(current, expectedName: baseName) {
                    return .original
                }
                let resolved = resolvePath(current)
                if resolved != current, matchesInKernelDirectory(resolved, expectedName: baseName) {
                    return .original
                }
                guard visited.insert(current).inserted, let destination = symlinkDestination(current) else {
                    return matchesInKernelDirectory(resolved, expectedName: backupName)
                        || matchesInKernelDirectory(current, expectedName: backupName) ? .backup : .other
                }
                let parent = resolvePath(URL(fileURLWithPath: current).deletingLastPathComponent().path)
                let nextRaw = destination.hasPrefix("/")
                    ? destination
                    : URL(fileURLWithPath: parent).appendingPathComponent(destination).path
                current = normalizeParentKeepingLeaf(nextRaw)
            }
            return matchesInKernelDirectory(current, expectedName: baseName) ? .original : .other
        }
        if parsedExecutable.hasPrefix("/") {
            return inspectLink(parsedExecutable) == .original ? parsedExecutable : kernelPath
        }
        let originalInKernelDirectory = URL(fileURLWithPath: kernelDirectory).appendingPathComponent(baseName).path
        for directory in searchDirectories where directory.hasPrefix("/") {
            let base = resolvePath(directory)
            let candidate = normalizeParentKeepingLeaf(URL(fileURLWithPath: base).appendingPathComponent(parsedExecutable).path)
            switch inspectLink(candidate) {
            case .original:
                return originalInKernelDirectory
            case .backup:
                return kernelPath
            case .other:
                continue
            }
        }
        if matchesName(URL(fileURLWithPath: parsedExecutable).lastPathComponent, baseName) {
            return originalInKernelDirectory
        }
        return kernelPath
    }

    package static func scriptExecutable(kernelExecutable: String, parsed: Parsed, isExecutable: (String) -> Bool) throws -> String? {
        guard ["node", "bun"].contains(URL(fileURLWithPath: kernelExecutable).lastPathComponent) else { return nil }
        guard
            let name = parsed.arguments.first, name.wholeMatch(of: /[a-zA-Z][a-zA-Z0-9_-]{0,63}/) != nil,
            name != "node", name != "bun" else {
            throw WorkspaceRecoveryError("The Agent CLI launcher could not be verified. Its JavaScript runtime cannot be used for Fork or Resume.")
        }
        if let original = parsed.environment["_"], original.hasPrefix("/"), URL(fileURLWithPath: original).lastPathComponent == name, isExecutable(original) {
            return original
        }
        guard
            let launcher = (parsed.environment["PATH"] ?? "").split(separator: ":").filter({ $0.hasPrefix("/") })
                .map({ URL(fileURLWithPath: String($0)).appendingPathComponent(name).path }).first(where: isExecutable) else {
            throw WorkspaceRecoveryError("The Agent CLI launcher could not be verified. Add its executable to this session's PATH before Fork or Resume.")
        }
        return launcher
    }

    package static func parse(_ data: Data) throws -> Parsed {
        guard data.count >= 4 else { throw WorkspaceRecoveryError("Invalid Agent process argument data.") }
        let argc = data.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard argc > 0, argc <= 8_192 else { throw WorkspaceRecoveryError("Invalid Agent process argument count.") }
        let bytes = Array(data)
        var offset = 4
        func string() throws -> String {
            guard
                offset < bytes.count, let end = bytes[offset...].firstIndex(of: 0),
                let value = String(bytes: bytes[offset..<end], encoding: .utf8) else {
                throw WorkspaceRecoveryError("Incomplete Agent process arguments.")
            }
            offset = end + 1
            return value
        }
        let executable = try string() // Kernel executable path survives removal of the running file.
        while offset < bytes.count, bytes[offset] == 0 {
            offset += 1
        }
        var arguments: [String] = []
        for _ in 0..<argc {
            try arguments.append(string())
        }
        var roots: [String: String] = [:]
        var providerID: String?
        var hasEnvironment = false
        var environment: [String: String] = [:]
        var adcLocations: Set<String> = []
        while offset < bytes.count {
            if bytes[offset] == 0 {
                offset += 1
                continue
            }
            let entry = try string()
            guard let equal = entry.firstIndex(of: "=") else { continue }
            hasEnvironment = true
            let name = String(entry[..<equal])
            let value = String(entry[entry.index(after: equal)...])
            environment[name] = value
            if name == "GOOGLE_APPLICATION_CREDENTIALS" {
                adcLocations.insert(value)
            }
            if name == AgentProviderEnvironment.markerKey {
                guard !value.isEmpty, value.utf8.count <= 128, providerID == nil || providerID == value else {
                    throw WorkspaceRecoveryError("The Agent Provider identity is not unambiguous.")
                }
                providerID = value
                continue
            }
            guard ["CODEX_HOME", "TRAE_HOME", "CLAUDE_CONFIG_DIR", "ANTIGRAVITY_APP_DATA_DIR", "ANTIGRAVITY_GEMINI_DIR", "OPENCODE_CONFIG_DIR", "OPENCODE_CONFIG", "OPENCODE_DB", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "PI_CODING_AGENT_DIR", "PI_CODING_AGENT_SESSION_DIR", "OMP_AGENT_DIR"].contains(name) else { continue }
            guard value.hasPrefix("/"), roots[name] == nil || roots[name] == value else {
                throw WorkspaceRecoveryError("The Agent configuration directory is not an unambiguous absolute path.")
            }
            roots[name] = value
        }
        // macOS may return only argv for protected processes. That is not
        // evidence that CODEX_HOME / CLAUDE_CONFIG_DIR was unset.
        guard hasEnvironment else { throw WorkspaceRecoveryError("The Agent process environment is unavailable; its configuration directory cannot be verified.") }
        let execBase = URL(fileURLWithPath: executable).lastPathComponent
        let isAntigravity = execBase == "agy"
            || AgentResumeExecutableClient.updaterBackupBaseName(for: execBase) == "agy"
            || arguments.first.map { URL(fileURLWithPath: $0).lastPathComponent == "agy" } == true
        if isAntigravity {
            // D08: Parse `--gemini_dir` and `--app_data_dir` from `agy` argv and
            // reconcile with environment variables, rejecting conflicts unambiguously.
            var argGeminiDir: String?
            var argAppDataDir: String?
            var argIndex = 1
            while argIndex < arguments.count {
                let arg = arguments[argIndex]
                if arg == "--" { break }
                if arg == "--gemini_dir" || arg == "--gemini-dir" {
                    guard argIndex + 1 < arguments.count else {
                        throw WorkspaceRecoveryError("The Antigravity --gemini_dir argument is incomplete.")
                    }
                    let val = arguments[argIndex + 1]
                    guard val.hasPrefix("/"), !val.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                        throw WorkspaceRecoveryError("The Agent configuration directory is not an unambiguous absolute path.")
                    }
                    if let existing = argGeminiDir, URL(fileURLWithPath: existing).standardizedFileURL != URL(fileURLWithPath: val).standardizedFileURL {
                        throw WorkspaceRecoveryError("The Agent configuration directory is not an unambiguous absolute path.")
                    }
                    argGeminiDir = val
                    argIndex += 2
                    continue
                }
                if arg.hasPrefix("--gemini_dir=") || arg.hasPrefix("--gemini-dir=") {
                    let val = String(arg.dropFirst("--gemini_dir=".count))
                    guard val.hasPrefix("/"), !val.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                        throw WorkspaceRecoveryError("The Agent configuration directory is not an unambiguous absolute path.")
                    }
                    if let existing = argGeminiDir, URL(fileURLWithPath: existing).standardizedFileURL != URL(fileURLWithPath: val).standardizedFileURL {
                        throw WorkspaceRecoveryError("The Agent configuration directory is not an unambiguous absolute path.")
                    }
                    argGeminiDir = val
                    argIndex += 1
                    continue
                }
                if arg == "--app_data_dir" || arg == "--app-data-dir" {
                    guard argIndex + 1 < arguments.count else {
                        throw WorkspaceRecoveryError("The Antigravity --app_data_dir argument is incomplete.")
                    }
                    argAppDataDir = arguments[argIndex + 1]
                    argIndex += 2
                    continue
                }
                if arg.hasPrefix("--app_data_dir=") || arg.hasPrefix("--app-data-dir=") {
                    argAppDataDir = String(arg.dropFirst("--app_data_dir=".count))
                    argIndex += 1
                    continue
                }
                argIndex += 1
            }
            if let argAppDataDir, !argAppDataDir.isEmpty {
                roots["ANTIGRAVITY_APP_DATA_DIR"] = argAppDataDir
            }
            if let argGeminiDir {
                if let envGeminiDir = roots["ANTIGRAVITY_GEMINI_DIR"],
                   URL(fileURLWithPath: envGeminiDir).standardizedFileURL != URL(fileURLWithPath: argGeminiDir).standardizedFileURL {
                    throw WorkspaceRecoveryError("The Agent configuration directory conflicts between --gemini_dir and ANTIGRAVITY_GEMINI_DIR.")
                }
                roots["ANTIGRAVITY_GEMINI_DIR"] = argGeminiDir
            }
        }
        if providerID == "adc", isAntigravity {
            guard adcLocations.count <= 1 else { throw WorkspaceRecoveryError("The native ADC credential file is ambiguous.") }
            if let location = adcLocations.first, !location.isEmpty {
                guard location.hasPrefix("/"), !location.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    throw WorkspaceRecoveryError("Use an absolute ADC credential file path before automatic Resume or Fork.")
                }
                roots["GOOGLE_APPLICATION_CREDENTIALS"] = location
            }
        }
        let hasGeminiAPIKey = environment["GEMINI_API_KEY"]?.isEmpty == false
        let isPi = execBase == "pi"
            || arguments.first.map { URL(fileURLWithPath: $0).lastPathComponent == "pi" } == true
        if isPi {
            try applyPiArgumentRoots(arguments: arguments, roots: &roots)
        }
        let isOmp = execBase == "omp"
            || arguments.first.map { URL(fileURLWithPath: $0).lastPathComponent == "omp" } == true
        if isOmp {
            try applyOmpArgumentRoots(arguments: arguments, environment: environment, roots: &roots)
        }
        return Parsed(
            executable: executable,
            arguments: arguments,
            configurationRoots: roots,
            providerID: providerID,
            environment: environment,
            hasGeminiAPIKey: hasGeminiAPIKey
        )
    }

    private static func validatedAbsoluteArgPath(_ value: String) throws -> String {
        guard value.hasPrefix("/"), !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw WorkspaceRecoveryError("The Agent configuration directory is not an unambiguous absolute path.")
        }
        return value
    }

    private static func recordConsistentPath(_ value: String, into current: inout String?) throws {
        let valid = try validatedAbsoluteArgPath(value)
        if let existing = current, URL(fileURLWithPath: existing).standardizedFileURL != URL(fileURLWithPath: valid).standardizedFileURL {
            throw WorkspaceRecoveryError("The Agent configuration directory is not an unambiguous absolute path.")
        }
        current = valid
    }

    private static func applyPiArgumentRoots(arguments: [String], roots: inout [String: String]) throws {
        var argAgentDir: String?
        var argSessionDir: String?
        var argIndex = 1
        while argIndex < arguments.count {
            let arg = arguments[argIndex]
            if arg == "--" { break }
            if arg == "--agent-dir" {
                guard argIndex + 1 < arguments.count else {
                    throw WorkspaceRecoveryError("The pi --agent-dir argument is incomplete.")
                }
                try recordConsistentPath(arguments[argIndex + 1], into: &argAgentDir)
                argIndex += 2
                continue
            }
            if arg.hasPrefix("--agent-dir=") {
                try recordConsistentPath(String(arg.dropFirst("--agent-dir=".count)), into: &argAgentDir)
                argIndex += 1
                continue
            }
            if arg == "--session-dir" {
                guard argIndex + 1 < arguments.count else {
                    throw WorkspaceRecoveryError("The pi --session-dir argument is incomplete.")
                }
                try recordConsistentPath(arguments[argIndex + 1], into: &argSessionDir)
                argIndex += 2
                continue
            }
            if arg.hasPrefix("--session-dir=") {
                try recordConsistentPath(String(arg.dropFirst("--session-dir=".count)), into: &argSessionDir)
                argIndex += 1
                continue
            }
            argIndex += 1
        }
        if let argAgentDir {
            if let envAgentDir = roots["PI_CODING_AGENT_DIR"],
               URL(fileURLWithPath: envAgentDir).standardizedFileURL != URL(fileURLWithPath: argAgentDir).standardizedFileURL {
                throw WorkspaceRecoveryError("The pi configuration directory conflicts between --agent-dir and PI_CODING_AGENT_DIR.")
            }
            roots["PI_CODING_AGENT_DIR"] = argAgentDir
        }
        if let argSessionDir {
            if let envSessionDir = roots["PI_CODING_AGENT_SESSION_DIR"],
               URL(fileURLWithPath: envSessionDir).standardizedFileURL != URL(fileURLWithPath: argSessionDir).standardizedFileURL {
                throw WorkspaceRecoveryError("The pi session directory conflicts between --session-dir and PI_CODING_AGENT_SESSION_DIR.")
            }
            roots["PI_CODING_AGENT_SESSION_DIR"] = argSessionDir
        }
    }

    private static func applyOmpArgumentRoots(
        arguments: [String],
        environment: [String: String],
        roots: inout [String: String]
    ) throws {
        var argProfile: String?
        var argAgentDir: String?
        var argSessionDir: String?
        var argIndex = 1
        while argIndex < arguments.count {
            let arg = arguments[argIndex]
            if arg == "--" { break }
            if arg == "--profile" {
                guard argIndex + 1 < arguments.count else {
                    throw WorkspaceRecoveryError("The omp --profile argument is incomplete.")
                }
                let val = arguments[argIndex + 1]
                guard val.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil, val != ".", val != ".." else {
                    throw WorkspaceRecoveryError("The omp --profile name is invalid.")
                }
                if let existing = argProfile, existing != val {
                    throw WorkspaceRecoveryError("The omp --profile argument is ambiguous.")
                }
                argProfile = val
                argIndex += 2
                continue
            }
            if arg.hasPrefix("--profile=") {
                let val = String(arg.dropFirst("--profile=".count))
                guard val.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil, val != ".", val != ".." else {
                    throw WorkspaceRecoveryError("The omp --profile name is invalid.")
                }
                if let existing = argProfile, existing != val {
                    throw WorkspaceRecoveryError("The omp --profile argument is ambiguous.")
                }
                argProfile = val
                argIndex += 1
                continue
            }
            if arg == "--agent-dir" {
                guard argIndex + 1 < arguments.count else {
                    throw WorkspaceRecoveryError("The omp --agent-dir argument is incomplete.")
                }
                try recordConsistentPath(arguments[argIndex + 1], into: &argAgentDir)
                argIndex += 2
                continue
            }
            if arg.hasPrefix("--agent-dir=") {
                try recordConsistentPath(String(arg.dropFirst("--agent-dir=".count)), into: &argAgentDir)
                argIndex += 1
                continue
            }
            if arg == "--session-dir" {
                guard argIndex + 1 < arguments.count else {
                    throw WorkspaceRecoveryError("The omp --session-dir argument is incomplete.")
                }
                try recordConsistentPath(arguments[argIndex + 1], into: &argSessionDir)
                argIndex += 2
                continue
            }
            if arg.hasPrefix("--session-dir=") {
                try recordConsistentPath(String(arg.dropFirst("--session-dir=".count)), into: &argSessionDir)
                argIndex += 1
                continue
            }
            argIndex += 1
        }
        if let argProfile {
            let homePath: String
            if let envHome = environment["HOME"], envHome.hasPrefix("/"), !envHome.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
                homePath = envHome
            } else {
                homePath = FileManager.default.homeDirectoryForCurrentUser.path
            }
            let profileAgentDir = URL(fileURLWithPath: homePath)
                .appendingPathComponent(".omp/profiles/\(argProfile)/agent")
                .standardizedFileURL
                .path
            if let existing = argAgentDir, URL(fileURLWithPath: existing).standardizedFileURL != URL(fileURLWithPath: profileAgentDir).standardizedFileURL {
                throw WorkspaceRecoveryError("The omp configuration directory conflicts between --profile and --agent-dir.")
            }
            argAgentDir = profileAgentDir
        }
        if let argAgentDir {
            if let envAgentDir = roots["OMP_AGENT_DIR"],
               URL(fileURLWithPath: envAgentDir).standardizedFileURL != URL(fileURLWithPath: argAgentDir).standardizedFileURL {
                throw WorkspaceRecoveryError("The omp configuration directory conflicts between argv and OMP_AGENT_DIR.")
            }
            roots["OMP_AGENT_DIR"] = argAgentDir
        }
        if let argSessionDir {
            roots["OMP_SESSION_DIR"] = argSessionDir
        }
    }
}
