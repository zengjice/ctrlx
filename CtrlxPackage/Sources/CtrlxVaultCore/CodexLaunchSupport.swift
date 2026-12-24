import CtrlxVaultProtocol
import Darwin
import Dispatch
import Foundation

/// Shared Codex raw passthrough argument inspection and TOML escaping used by
/// both Host (`CodexPluginCore`) and offline CLI (`ctrlx agent run`) so model,
/// reasoning-effort, provider, and flag overrides never duplicate (`R53`, `R58`, `R60`).
public enum CodexPassthroughArguments {
    public static func hasFlag(_ flag: String, in arguments: [String]) -> Bool {
        for arg in arguments {
            if arg == "--" { break }
            if arg == flag { return true }
        }
        return false
    }

    public static func hasModelOverride(in arguments: [String]) -> Bool {
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" { break }
            if arg == "--model"
                || arg == "-m"
                || arg.hasPrefix("--model=")
                || arg.hasPrefix("-m=")
                || (arg.hasPrefix("-m") && arg.count > 2) {
                return true
            }
            if arg == "-c" || arg == "--config", idx + 1 < arguments.count {
                if matchesConfigKey(arguments[idx + 1], key: "model") {
                    return true
                }
                idx += 2
                continue
            }
            if let assignment = inlineConfigAssignment(from: arg), matchesConfigKey(assignment, key: "model") {
                return true
            }
            idx += 1
        }
        return false
    }

    public static func hasConfigOverride(_ key: String, in arguments: [String]) -> Bool {
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" { break }
            if arg == "-c" || arg == "--config", idx + 1 < arguments.count {
                if matchesConfigKey(arguments[idx + 1], key: key) {
                    return true
                }
                idx += 2
                continue
            }
            if let assignment = inlineConfigAssignment(from: arg), matchesConfigKey(assignment, key: key) {
                return true
            }
            idx += 1
        }
        return false
    }

    private static func inlineConfigAssignment(from arg: String) -> String? {
        if arg.hasPrefix("--config=") {
            return String(arg.dropFirst("--config=".count))
        }
        if arg.hasPrefix("-c=") {
            return String(arg.dropFirst("-c=".count))
        }
        if arg.hasPrefix("-c"), arg.count > 2 {
            return String(arg.dropFirst(2))
        }
        return nil
    }

    private static func matchesConfigKey(_ assignment: String, key: String) -> Bool {
        let trimmed = assignment.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix(key) else { return false }
        let remainder = trimmed.dropFirst(key.count).drop(while: { $0 == " " || $0 == "\t" })
        return remainder.first == "="
    }

    public static func tomlString(_ value: String) -> String {
        var escaped = ""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: escaped += "\\\""
            case 0x5C: escaped += "\\\\"
            case 0x0A: escaped += "\\n"
            case 0x0D: escaped += "\\r"
            case 0x09: escaped += "\\t"
            case 0x00..<0x20,
                 0x7F: escaped += String(format: "\\u%04X", scalar.value)
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        return "\"\(escaped)\""
    }
}

/// Pure-Foundation Codex custom-provider model catalog builder shared between
/// Host (`CodexProviderModelCatalog`) and offline CLI (`ctrlx agent run`) so
/// both emit byte-for-byte identical `model-catalogs/<providerID>.json` (`R60`).
public enum CodexProviderModelCatalogBuilder {
    public static let maximumBundledCatalogBytes = 4 * 1_024 * 1_024
    public static let commandTimeout: TimeInterval = 30

    public enum CatalogError: Error, LocalizedError, Equatable {
        case commandFailed(String)
        case bundledCatalogTooLarge
        case invalidBundledCatalog
        case missingInstructions
        case writeFailed(String)

        public var errorDescription: String? {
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

    private static let supportedReasoningLevels: [[String: String]] = [
        ["effort": "none", "description": "No reasoning"],
        ["effort": "minimal", "description": "Minimal reasoning"],
        ["effort": "low", "description": "Fast responses with lighter reasoning"],
        ["effort": "medium", "description": "Balances speed and reasoning depth for everyday tasks"],
        ["effort": "high", "description": "Greater reasoning depth for complex problems"],
        ["effort": "xhigh", "description": "Extra high reasoning depth for complex problems"],
        ["effort": "max", "description": "Maximum reasoning depth for the hardest problems"],
        ["effort": "ultra", "description": "Maximum reasoning with automatic task delegation"],
    ]

    public static func orderedModelIDs(defaultModel: String?, models: [String]?) -> [String] {
        var ordered: [String] = []
        var seen = Set<String>()
        if let defaultModel {
            let trimmed = defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                ordered.append(trimmed)
            }
        }
        if let models {
            for raw in models {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                    ordered.append(trimmed)
                }
            }
        }
        return ordered
    }

    public static func buildCatalogData(
        fromBundledCatalog stdout: Data,
        providerName: String,
        modelIDs: [String],
        defaultReasoningEffort: String?
    ) throws -> Data {
        guard
            let object = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any],
            let models = object["models"] as? [[String: Any]],
            let template = models.first
        else {
            throw CatalogError.invalidBundledCatalog
        }
        guard let instructions = instructionTemplate(from: template) else {
            throw CatalogError.missingInstructions
        }
        let defaultEffort = (defaultReasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? "medium"

        let customModels = modelIDs.enumerated().map { index, id in
            customModel(
                from: template,
                providerName: providerName,
                id: id,
                priority: index,
                defaultReasoningEffort: defaultEffort,
                instructions: instructions
            )
        }
        return try JSONSerialization.data(
            withJSONObject: ["models": customModels],
            options: [.sortedKeys]
        )
    }

    public static func writeCatalog(
        fromBundledCatalog stdout: Data,
        providerID: String,
        providerName: String,
        modelIDs: [String],
        defaultReasoningEffort: String?,
        stateDirectory: URL
    ) throws -> URL {
        let catalog = try buildCatalogData(
            fromBundledCatalog: stdout,
            providerName: providerName,
            modelIDs: modelIDs,
            defaultReasoningEffort: defaultReasoningEffort
        )
        let directory = stateDirectory.appendingPathComponent("model-catalogs", isDirectory: true)
        let catalogURL = directory.appendingPathComponent("\(providerID).json", isDirectory: false)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try catalog.write(to: catalogURL, options: .atomic)
        } catch {
            throw CatalogError.writeFailed(error.localizedDescription)
        }
        return catalogURL
    }

    /// Exports Codex's bundled model catalog with a single shared deadline
    /// covering BOTH child exit and stdout/stderr pipe draining (`R61`) so a
    /// wrapper script whose descendant inherits pipe write ends can never stall
    /// launch past `timeout`.
    public static func exportBundledCatalog(
        command: String,
        environment: [String: String]? = nil,
        timeout: TimeInterval = commandTimeout,
        maxBytes: Int = maximumBundledCatalogBytes
    ) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [command, "debug", "models", "--bundled"]
        if let environment {
            process.environment = environment
        }
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            throw CatalogError.commandFailed(error.localizedDescription)
        }

        // Release parent's copies of write ends immediately after spawn.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading
        let outFD = outHandle.fileDescriptor
        let errFD = errHandle.fileDescriptor
        for fd in [outFD, errFD] {
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }
        }

        let boundedTimeout = max(0.05, timeout)
        let deadlineNS = DispatchTime.now().uptimeNanoseconds &+ UInt64(boundedTimeout * 1_000_000_000)
        let maxStderrBytes = 64 * 1_024

        var stdoutData = Data()
        var stderrData = Data()
        var outOpen = true
        var errOpen = true
        var truncated = false
        var timedOut = false
        var scratch = [UInt8](repeating: 0, count: 16_384)

        func closeOut() {
            if outOpen {
                outOpen = false
                try? outHandle.close()
            }
        }
        func closeErr() {
            if errOpen {
                errOpen = false
                try? errHandle.close()
            }
        }
        defer {
            closeOut()
            closeErr()
        }

        while outOpen || errOpen || process.isRunning {
            let nowNS = DispatchTime.now().uptimeNanoseconds
            if nowNS >= deadlineNS {
                timedOut = true
                break
            }
            let remainingMS = max(1, Int((deadlineNS - nowNS) / 1_000_000))

            var pollFDs: [pollfd] = []
            if outOpen {
                pollFDs.append(pollfd(fd: outFD, events: Int16(POLLIN | POLLHUP), revents: 0))
            }
            if errOpen {
                pollFDs.append(pollfd(fd: errFD, events: Int16(POLLIN | POLLHUP), revents: 0))
            }

            if !pollFDs.isEmpty {
                let sliceMS = Int32(min(remainingMS, 50))
                let ready = Darwin.poll(&pollFDs, nfds_t(pollFDs.count), sliceMS)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if ready == 0 {
                    continue
                }
                for pfd in pollFDs where pfd.revents != 0 {
                    if pfd.fd == outFD {
                        while true {
                            let n = Darwin.read(outFD, &scratch, scratch.count)
                            if n > 0 {
                                if stdoutData.count + n > maxBytes {
                                    truncated = true
                                    closeOut()
                                    break
                                }
                                stdoutData.append(contentsOf: scratch[0..<n])
                            } else if n == 0 {
                                closeOut()
                                break
                            } else if errno == EINTR {
                                continue
                            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                                break
                            } else {
                                closeOut()
                                break
                            }
                        }
                        if truncated { break }
                    } else if pfd.fd == errFD {
                        while true {
                            let n = Darwin.read(errFD, &scratch, scratch.count)
                            if n > 0 {
                                if stderrData.count < maxStderrBytes {
                                    let take = min(n, maxStderrBytes - stderrData.count)
                                    stderrData.append(contentsOf: scratch[0..<take])
                                }
                            } else if n == 0 {
                                closeErr()
                                break
                            } else if errno == EINTR {
                                continue
                            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                                break
                            } else {
                                closeErr()
                                break
                            }
                        }
                    }
                }
                if truncated { break }
            } else {
                usleep(useconds_t(min(remainingMS, 10) * 1_000))
            }
        }

        closeOut()
        closeErr()

        if timedOut || truncated {
            if process.isRunning {
                process.terminate()
                let reapDeadline = DispatchTime.now().uptimeNanoseconds &+ 200_000_000
                while process.isRunning, DispatchTime.now().uptimeNanoseconds < reapDeadline {
                    usleep(10_000)
                }
                if process.isRunning {
                    _ = kill(process.processIdentifier, SIGKILL)
                    process.waitUntilExit()
                }
            }
            if timedOut {
                throw CatalogError.commandFailed("timed out after \(Int(ceil(boundedTimeout)))s")
            }
            throw CatalogError.bundledCatalogTooLarge
        }

        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            // swiftlint:disable:next optional_data_string_conversion - Preserve readable process output when some bytes are invalid UTF-8.
            let diagnostic = String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw CatalogError.commandFailed(diagnostic.isEmpty ? "exit code \(process.terminationStatus)" : diagnostic)
        }
        return stdoutData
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
        providerName: String,
        id: String,
        priority: Int,
        defaultReasoningEffort: String,
        instructions: String
    ) -> [String: Any] {
        var model = template
        model["slug"] = id
        model["display_name"] = id
        model["description"] = "Configured for \(providerName)"
        model["default_reasoning_level"] = defaultReasoningEffort
        model["supported_reasoning_levels"] = supportedReasoningLevels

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
