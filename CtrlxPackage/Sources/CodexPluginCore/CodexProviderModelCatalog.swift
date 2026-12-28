import CtrlxCommon
import Dependencies
import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif
#if os(macOS)
    import CtrlxVaultCore
#endif

/// Builds the per-Provider model catalog that makes Codex's native `/model`
/// command aware of a custom Provider's model and reasoning levels.
enum CodexProviderModelCatalog {
    static let maximumBundledCatalogBytes = 4 * 1_024 * 1_024
    static let commandTimeout: TimeInterval = 30

    private struct FileVnodeStamp: Hashable {
        let resolvedPath: String
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        static func readFile(_ path: String) -> Self? {
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            var info = stat()
            guard stat(resolved, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            return fromStat(resolvedPath: resolved, info: info)
        }

        /// Opens `path` once, validates via `fstat(fd)` + full byte comparison
        /// against `expectedData` on the SAME open file descriptor, and re-checks
        /// that `path` still resolves to that exact inode. Guarantees concurrent
        /// Host/CLI atomic overwrites can never poison the cache with another
        /// Provider configuration's vnode stamp (R09).
        static func readVerifiedFile(_ path: String, matching expectedData: Data) -> Self? {
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            let fd = open(resolved, O_RDONLY)
            guard fd >= 0 else { return nil }
            defer { close(fd) }

            var info = stat()
            guard fstat(fd, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG,
                  Int64(expectedData.count) == Int64(info.st_size) else {
                return nil
            }
            var actual = Data()
            actual.reserveCapacity(expectedData.count)
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n < 0 {
                    if errno == EINTR { continue }
                    return nil
                }
                if n == 0 { break }
                actual.append(buffer, count: n)
                if actual.count > expectedData.count {
                    return nil
                }
            }
            guard actual == expectedData else { return nil }
            let fdStamp = fromStat(resolvedPath: resolved, info: info)
            guard readFile(resolved) == fdStamp else { return nil }
            return fdStamp
        }

        private static func fromStat(resolvedPath: String, info: stat) -> Self {
            Self(
                resolvedPath: resolvedPath,
                device: UInt64(info.st_dev),
                inode: UInt64(info.st_ino),
                size: Int64(info.st_size),
                modifiedSeconds: info.st_mtimespec.tv_sec,
                modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                changedSeconds: info.st_ctimespec.tv_sec,
                changedNanoseconds: info.st_ctimespec.tv_nsec
            )
        }

        static func readExecutable(_ command: String, pathEnv: String) -> Self? {
            guard !command.isEmpty else { return nil }
            let fm = FileManager.default
            if command.contains("/") {
                guard command.hasPrefix("/"), fm.isExecutableFile(atPath: command) else { return nil }
                return readFile(command)
            }
            for entry in pathEnv.split(separator: ":", omittingEmptySubsequences: false) {
                guard entry.hasPrefix("/") else { return nil }
                let candidate = URL(fileURLWithPath: String(entry), isDirectory: true)
                    .appendingPathComponent(command).path
                if fm.isExecutableFile(atPath: candidate) {
                    return readFile(candidate)
                }
            }
            return nil
        }
    }

    private struct CacheKey: Hashable {
        let commandStamp: FileVnodeStamp
        let stateDirectoryPath: String
        let providerID: String
        let providerName: String
        let modelIDs: [String]
        let defaultReasoningEffort: String?
    }

    private struct CacheEntry {
        let catalogURL: URL
        let outputStamp: FileVnodeStamp
    }

    private final class CacheStore: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [CacheKey: CacheEntry] = [:]

        func lookup(_ key: CacheKey) -> URL? {
            lock.withLock {
                guard let entry = entries[key] else { return nil }
                guard FileVnodeStamp.readFile(entry.catalogURL.path) == entry.outputStamp else {
                    entries.removeValue(forKey: key)
                    return nil
                }
                return entry.catalogURL
            }
        }

        func store(_ key: CacheKey, catalogURL: URL, outputStamp: FileVnodeStamp) {
            lock.withLock {
                if entries.count >= 32 {
                    entries.removeAll(keepingCapacity: true)
                }
                entries[key] = CacheEntry(catalogURL: catalogURL, outputStamp: outputStamp)
            }
        }

        func reset() {
            lock.withLock { entries.removeAll() }
        }
    }

    private static let cache = CacheStore()

    static func resetCacheForTesting() {
        cache.reset()
    }

    static func write(
        provider: CodexProviderProfile,
        command: String,
        stateDirectory: URL,
        processRunner: ProcessRunner,
        afterWriteForTesting: (@Sendable (URL) throws -> Void)? = nil
    ) async throws -> URL {
        // R09: Resolve bare `command` against the exact effective PATH that
        // `ProcessRunner.runBounded` injects (LoginShellPath, not GUI launchd PATH).
        @Dependency(LoginShellPath.self) var loginShellPath
        let effectivePath = ProcessRunner.effectivePath(
            resolved: loginShellPath.resolve(),
            inherited: ProcessInfo.processInfo.environment["PATH"]
        )
        let beforeCommandStamp = FileVnodeStamp.readExecutable(command, pathEnv: effectivePath)
        let cacheKey: CacheKey? = beforeCommandStamp.map { stamp in
            CacheKey(
                commandStamp: stamp,
                stateDirectoryPath: stateDirectory.standardizedFileURL.path,
                providerID: provider.id,
                providerName: provider.name,
                modelIDs: provider.modelIDs,
                defaultReasoningEffort: provider.reasoningEffort?.rawValue
            )
        }
        if let cacheKey, let cachedURL = cache.lookup(cacheKey) {
            return cachedURL
        }

        let result = try await processRunner.runBounded(
            "/usr/bin/env",
            [command, "debug", "models", "--bundled"],
            nil,
            commandTimeout,
            maximumBundledCatalogBytes
        )
        guard result.isSuccess else {
            let diagnostic = result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            throw CodexProviderModelCatalogError.commandFailed(
                diagnostic.isEmpty ? "exit code \(result.exitCode)" : diagnostic
            )
        }
        guard !result.outputTruncated else {
            throw CodexProviderModelCatalogError.bundledCatalogTooLarge
        }
        let catalogURL: URL
        let expectedCatalogData: Data
        #if os(macOS)
            do {
                expectedCatalogData = try CodexProviderModelCatalogBuilder.buildCatalogData(
                    fromBundledCatalog: result.stdout,
                    providerName: provider.name,
                    modelIDs: provider.modelIDs,
                    defaultReasoningEffort: provider.reasoningEffort?.rawValue
                )
                let directory = stateDirectory.appendingPathComponent("model-catalogs", isDirectory: true)
                let targetURL = directory.appendingPathComponent("\(provider.id).json", isDirectory: false)
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try expectedCatalogData.write(to: targetURL, options: .atomic)
                } catch {
                    throw CodexProviderModelCatalogBuilder.CatalogError.writeFailed(error.localizedDescription)
                }
                catalogURL = targetURL
            } catch let error as CodexProviderModelCatalogBuilder.CatalogError {
                switch error {
                case let .commandFailed(diagnostic): throw CodexProviderModelCatalogError.commandFailed(diagnostic)
                case .bundledCatalogTooLarge: throw CodexProviderModelCatalogError.bundledCatalogTooLarge
                case .invalidBundledCatalog: throw CodexProviderModelCatalogError.invalidBundledCatalog
                case .missingInstructions: throw CodexProviderModelCatalogError.missingInstructions
                case let .writeFailed(diagnostic): throw CodexProviderModelCatalogError.writeFailed(diagnostic)
                }
            }
        #else
            guard
                let object = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any],
                let models = object["models"] as? [[String: Any]],
                let template = models.first
            else {
                throw CodexProviderModelCatalogError.invalidBundledCatalog
            }
            guard let instructions = instructionTemplate(from: template) else {
                throw CodexProviderModelCatalogError.missingInstructions
            }

            let customModels = provider.modelIDs.enumerated().map { index, id in
                customModel(from: template, provider: provider, id: id, priority: index, instructions: instructions)
            }
            expectedCatalogData = try JSONSerialization.data(
                withJSONObject: ["models": customModels],
                options: [.sortedKeys]
            )
            let directory = stateDirectory.appendingPathComponent("model-catalogs", isDirectory: true)
            let targetURL = directory.appendingPathComponent("\(provider.id).json", isDirectory: false)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try expectedCatalogData.write(to: targetURL, options: .atomic)
            } catch {
                throw CodexProviderModelCatalogError.writeFailed(error.localizedDescription)
            }
            catalogURL = targetURL
        #endif
        if let afterWriteForTesting {
            try afterWriteForTesting(catalogURL)
        }
        // R09: Unconditionally verify the on-disk catalog matches the exact bytes
        // written for this Provider before returning `catalogURL` to launch. If a
        // concurrent Host/CLI write replaced `<providerID>.json`, fail closed
        // instead of passing another Provider configuration's catalog to Codex.
        guard let outputStamp = FileVnodeStamp.readVerifiedFile(catalogURL.path, matching: expectedCatalogData) else {
            throw CodexProviderModelCatalogError.writeFailed(
                "The generated model catalog changed concurrently before launch. Retry the launch."
            )
        }
        if let cacheKey,
           FileVnodeStamp.readExecutable(command, pathEnv: effectivePath) == cacheKey.commandStamp {
            cache.store(cacheKey, catalogURL: catalogURL, outputStamp: outputStamp)
        }
        return catalogURL
    }

    private static func instructionTemplate(from model: [String: Any]) -> String? {
        let messages = model["model_messages"] as? [String: Any]
        let template = messages?["instructions_template"] as? String
        let legacy = model["base_instructions"] as? String
        guard let instructions = template ?? legacy, !instructions.isEmpty else { return nil }
        return instructions
    }

    private static func customModel(
        from template: [String: Any],
        provider: CodexProviderProfile,
        id: String,
        priority: Int,
        instructions: String
    ) -> [String: Any] {
        var model = template
        model["slug"] = id
        model["display_name"] = id
        model["description"] = "Configured for \(provider.name)"
        model["default_reasoning_level"] = (provider.reasoningEffort ?? .medium).rawValue
        model["supported_reasoning_levels"] = CodexReasoningEffort.allCases.map {
            ["effort": $0.rawValue, "description": $0.catalogDescription]
        }

        // The bundled prompt is preserved, but capability flags and service
        // tiers must describe the configured Responses endpoint rather than the
        // bundled model that supplied the instruction template.
        model["shell_type"] = "unified_exec"
        model["visibility"] = "list"
        model["supported_in_api"] = true
        model["priority"] = priority
        model["additional_speed_tiers"] = [String]()
        model["service_tiers"] = [[String: Any]]()
        model["include_skills_usage_instructions"] = false
        model["include_plugin_usage_instructions"] = false
        model["include_apps_usage_instructions"] = false
        model["supports_reasoning_summary_parameter"] = true
        model["default_reasoning_summary"] = "auto"
        model["support_verbosity"] = false
        model["web_search_tool_type"] = "text"
        model["truncation_policy"] = ["mode": "bytes", "limit": 10_000]
        model["supports_image_detail_original"] = false
        model["context_window"] = 272_000
        model["max_context_window"] = 272_000
        model["effective_context_window_percent"] = 95
        model["experimental_supported_tools"] = [String]()
        model["input_modalities"] = ["text", "image"]
        model["supports_search_tool"] = false
        model["supports_experimental_context"] = false
        model["use_responses_lite"] = false
        model["supports_reasoning_effort_updates"] = false
        model["node_repl_auto_review_required"] = false
        model["node_repl_disabled"] = false
        model["model_messages"] = ["instructions_template": instructions]

        for key in [
            "base_instructions",
            "upgrade",
            "availability_nux",
            "default_service_tier",
            "available_access_programs",
            "default_verbosity",
            "apply_patch_tool_type",
            "auto_compact_token_limit",
            "comp_hash",
            "guardian",
            "auto_review_model_override",
            "model_specialty",
            "tool_mode",
            "multi_agent_version",
            "multi_agent_reasoning_effort",
        ] {
            model.removeValue(forKey: key)
        }
        return model
    }
}

private extension CodexReasoningEffort {
    var catalogDescription: String {
        switch self {
        case .none: "No reasoning"
        case .minimal: "Minimal reasoning"
        case .low: "Fast responses with lighter reasoning"
        case .medium: "Balances speed and reasoning depth for everyday tasks"
        case .high: "Greater reasoning depth for complex problems"
        case .xhigh: "Extra high reasoning depth for complex problems"
        case .max: "Maximum reasoning depth for the hardest problems"
        case .ultra: "Maximum reasoning with automatic task delegation"
        }
    }
}

private enum CodexProviderModelCatalogError: LocalizedError {
    case commandFailed(String)
    case bundledCatalogTooLarge
    case invalidBundledCatalog
    case missingInstructions
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case let .commandFailed(diagnostic):
            "Codex could not export its bundled model catalog: \(diagnostic)"
        case .bundledCatalogTooLarge:
            "Codex returned an unexpectedly large bundled model catalog."
        case .invalidBundledCatalog:
            "Codex returned an invalid bundled model catalog."
        case .missingInstructions:
            "The bundled model catalog has no instruction template."
        case let .writeFailed(diagnostic):
            "The custom model catalog could not be written: \(diagnostic)"
        }
    }
}
