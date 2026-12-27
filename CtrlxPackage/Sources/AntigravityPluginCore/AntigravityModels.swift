import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
#if os(macOS)
    import CtrlxVaultCore
    import CtrlxVaultProtocol
#endif

extension AntigravityPluginCore: AgentModelProviding {
    public static let effortOrder = ["low", "medium", "high", "xhigh", "max"]

    /// Extracts an explicit startup `--model` / `--effort` from `agy` argv when
    /// live terminal model readout is unavailable (used by Fork `inherit_source`).
    public static func extractStartupModelSelection(from arguments: [String]) -> AgentModelSelection? {
        var model: String?
        var effort: String?
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" { break }
            if arg == "--model", idx + 1 < arguments.count {
                model = arguments[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--model=") {
                model = String(arg.dropFirst("--model=".count))
                idx += 1
                continue
            }
            if arg == "--effort", idx + 1 < arguments.count {
                effort = arguments[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--effort=") {
                effort = String(arg.dropFirst("--effort=".count))
                idx += 1
                continue
            }
            idx += 1
        }
        guard let model, AgentProviderModels.isValidID(model), !model.hasPrefix("-") else {
            return nil
        }
        let validEffort: String? = effort.flatMap { raw in
            let lower = raw.lowercased()
            return (effortOrder.contains(lower) || lower == "none") ? lower : nil
        }
        return AgentModelSelection(model: model, effort: validEffort)
    }

    /// Resolves a grouped `AgentModelSelection` (whose `model` may be the family's
    /// canonical `-low` variant ID) into non-conflicting `agy` CLI flags.
    static func nativeModelArguments(for selection: AgentModelSelection) -> [(String, String)] {
        guard let effort = selection.effort else {
            return [("--model", selection.model)]
        }
        if let suffix = effortOrder.first(where: { selection.model.hasSuffix("-" + $0) && selection.model.count > $0.count + 1 }) {
            let base = String(selection.model.dropLast(suffix.count))
            return [("--model", base + effort)]
        }
        return [("--model", selection.model), ("--effort", effort)]
    }

    public nonisolated var modelDiscoveryCommand: String? {
        "agy"
    }

    public nonisolated var modelComposer: AgentWorkflowComposer {
        workflowComposer
    }

    public nonisolated var supportsLaunchModelSelection: Bool {
        true
    }

    public nonisolated func applyingLaunchModel(_ selection: AgentModelSelection, to command: LaunchCommand) throws -> LaunchCommand {
        guard AgentProviderModels.isValidID(selection.model), !selection.model.hasPrefix("-") else {
            throw AgentModelError("Choose a valid Antigravity model ID.")
        }
        if let effort = selection.effort {
            guard AgentProviderModels.isValidID(effort), !effort.hasPrefix("-") else {
                throw AgentModelError("Choose a valid Antigravity effort level.")
            }
        }
        let modelFlags = Self.nativeModelArguments(for: selection).flatMap { [$0.0, $0.1] }
        #if os(macOS)
            // D03: When wrapped in `CtrlXVault proxy ... -- agy <args>`, apply
            // `--model` and `--effort` to the inner `agy` command, never to CtrlXVault.
            if VaultLaunchSpec.unwrapProxyInvocation(command: command.command, arguments: command.args) != nil,
               let separator = command.args.firstIndex(of: "--"),
               separator + 1 < command.args.count {
                let outerPrefix = Array(command.args[...(separator + 1)])
                let innerArgs = Array(command.args[(separator + 2)...])
                let updatedInner = AgentLaunchModelArguments.stripping(
                    valueFlags: ["--model", "--effort"],
                    from: innerArgs
                ) + modelFlags
                return LaunchCommand(
                    command: command.command,
                    args: outerPrefix + updatedInner,
                    env: command.env,
                    unsetEnvironment: command.unsetEnvironment
                )
            }
        #endif
        var args = AgentLaunchModelArguments.stripping(
            valueFlags: ["--model", "--effort"],
            from: command.args
        )
        args += modelFlags
        return LaunchCommand(
            command: command.command,
            args: args,
            env: command.env,
            unsetEnvironment: command.unsetEnvironment
        )
    }

    public nonisolated func modelRuntimeIssue(_ context: AgentModelContext) -> String? {
        guard let version = context.discoveryVersion else {
            return "Model controls require \(Self.supportedCLIVersions). Refresh after updating Antigravity CLI."
        }
        let supported = Self.supportsVerifiedRuntimeVersionCached(
            version,
            executable: context.discoveryExecutable,
            environment: context.environment
        )
        return supported ? nil : "Model controls require \(Self.supportedCLIVersions). Refresh after updating Antigravity CLI."
    }

    public func resolveModelRuntimeIssue(_ context: AgentModelContext) async -> String? {
        guard let version = context.discoveryVersion else {
            return "Model controls require \(Self.supportedCLIVersions). Refresh after updating Antigravity CLI."
        }
        let supported = await Self.supportsVerifiedRuntimeVersionAsync(
            version,
            executable: context.discoveryExecutable,
            environment: context.environment
        )
        return supported ? nil : "Model controls require \(Self.supportedCLIVersions). Refresh after updating Antigravity CLI."
    }

    private func isCustomAPIProviderID(_ providerID: String?) -> Bool {
        guard let providerID, !providerID.isEmpty else { return false }
        return providerID == AntigravitySettings.legacyGeminiProviderID
            || (providerID != AntigravitySettings.adcProviderID
                && providerID != AntigravitySettings.legacyCLIProviderID
                && providerID != AntigravitySettings.builtInProviderID
                && !providerID.hasPrefix("\(AntigravitySettings.builtInProviderID):"))
    }

    public func validateModelDiscoveryPrerequisites(_ context: AgentModelContext) async throws {
        var environment = context.environment
        environment["TMUX_PANE"] = ""
        let defaultRoot = defaultConfigRootPath()
        let rootOverride: String? = context.invocation.configurationRoots["ANTIGRAVITY_GEMINI_DIR"].flatMap { raw in
            let std = URL(fileURLWithPath: raw).standardizedFileURL.path
            return std == defaultRoot ? nil : std
        }
        #if os(macOS)
            if let rootOverride, isManagedConfigRoot(rootOverride) {
                environment["ANTIGRAVITY_GEMINI_DIR"] = rootOverride
                let verify = accountProbe.verifyManagedIsolation
                let executable = context.discoveryExecutable
                let probeEnv = environment
                try await Task.detached(priority: .userInitiated) {
                    try verify(executable, probeEnv)
                }.value
            }
        #endif
        let providerID = context.invocation.providerID
        if isCustomAPIProviderID(providerID) {
            let profile = settings.providers.first(where: { $0.id == providerID })
            let envKey = profile?.environmentKey ?? "GEMINI_API_KEY"
            guard environment[envKey]?.isEmpty == false || environment["GEMINI_API_KEY"]?.isEmpty == false else {
                throw AgentModelError("The active Agent's Gemini API key environment is unavailable. Use /model in its terminal.")
            }
        }
    }

    public func modelOptions(_ context: AgentModelContext) async throws -> [AgentModelOption] {
        if context.discoveryVersion != nil, let issue = await resolveModelRuntimeIssue(context) {
            throw AgentModelError(issue)
        }
        try await validateModelDiscoveryPrerequisites(context)
        @Dependency(ProcessRunner.self) var process
        var environment = context.environment
        environment["TMUX_PANE"] = ""
        let defaultRoot = defaultConfigRootPath()
        let rootOverride: String? = context.invocation.configurationRoots["ANTIGRAVITY_GEMINI_DIR"].flatMap { raw in
            let std = URL(fileURLWithPath: raw).standardizedFileURL.path
            return std == defaultRoot ? nil : std
        }
        var arguments: [String] = []
        if let rootOverride {
            #if os(macOS)
                if isManagedConfigRoot(rootOverride) {
                    environment["ANTIGRAVITY_GEMINI_DIR"] = rootOverride
                    environment["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "1"
                    environment.removeValue(forKey: "AGY_UNIFIED_LOGIN")
                }
            #endif
            arguments += ["--gemini_dir", rootOverride]
        } else {
            environment.removeValue(forKey: "ANTIGRAVITY_GEMINI_DIR")
            environment.removeValue(forKey: "AGY_CLI_FORCE_FILE_TOKEN_STORAGE")
        }
        let providerID = context.invocation.providerID
        let isCustomAPIProvider = isCustomAPIProviderID(providerID)
        if isCustomAPIProvider {
            let profile = settings.providers.first(where: { $0.id == providerID })
            var settingsPayload: [String: Any] = ["modelProvider": "gemini"]
            if let profile, profile.customModelsEnabled == true, !profile.modelIDs.isEmpty {
                settingsPayload["customModelsConfig"] = Self.customModelsConfigObject(modelIDs: profile.modelIDs)
            }
            let encoded = (try? Self.encodeInlineSettings(settingsPayload)) ?? #"{"modelProvider":"gemini"}"#
            arguments += ["--settings", encoded, "models"]
        } else if providerID == AntigravitySettings.adcProviderID {
            environment["AGY_ADC_AUTH"] = "true"
            environment.removeValue(forKey: "GEMINI_API_KEY")
            arguments += ["--settings", #"{"modelProvider":""}"#, "models"]
        } else {
            if let providerID, !providerID.isEmpty {
                #if os(macOS)
                    let isExplicitOfficial = ManagedSubscriptionProviderID.isOfficialSubscription(providerID, pluginID: Self.pluginID)
                #else
                    let isExplicitOfficial = providerID == AntigravitySettings.builtInProviderID
                        || providerID.hasPrefix("\(AntigravitySettings.builtInProviderID):")
                #endif
                if isExplicitOfficial {
                    #if os(macOS)
                        for key in ManagedAccountPlugin.antigravity.unsetAPIEnvironmentKeys {
                            environment.removeValue(forKey: key)
                        }
                    #endif
                    // R16: Explicit official Google subscription queries must
                    // override any persisted `"modelProvider":"gemini"` on disk,
                    // while implicit native queries (`providerID == nil`) stay untouched.
                    arguments += ["--settings", #"{"modelProvider":""}"#]
                }
            }
            arguments.append("models")
        }
        let result = try await process.runWithExactEnvironment(context.discoveryExecutable, arguments, environment, 15, 2 * 1_024 * 1_024, nil)
        guard result.isSuccess, !result.outputTruncated else { throw AgentModelError("Antigravity could not list its models. Check its login in the terminal.") }
        return try Self.parseModels(result.stdoutString)
    }

    static func parseModels(_ text: String) throws -> [AgentModelOption] {
        struct Entry {
            let id, name, family, label: String
            let effort: String?
        }
        var seen: Set<String> = []
        let entries = text.components(separatedBy: .newlines).compactMap { line -> Entry? in
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard
                parts.count == 2, !parts[0].isEmpty, parts[0].utf8.count <= 256,
                !parts[0].contains(where: \.isWhitespace), !parts[0].hasPrefix("-"),
                !parts[0].unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                !parts[1].isEmpty, !parts[1].unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                seen.insert(parts[0]).inserted else { return nil }
            if let start = parts[1].range(of: " (", options: .backwards), parts[1].hasSuffix(")") {
                let effort = String(parts[1][start.upperBound...].dropLast()).lowercased()
                let family = String(parts[0].dropLast(effort.count + 1))
                let label = String(parts[1][..<start.lowerBound])
                if effortOrder.contains(effort), parts[0].hasSuffix("-" + effort), !family.isEmpty, !label.isEmpty {
                    return Entry(id: parts[0], name: parts[1], family: family, label: label, effort: effort)
                }
            }
            return Entry(id: parts[0], name: parts[1], family: parts[0], label: parts[1], effort: nil)
        }
        let groups = Dictionary(grouping: entries, by: \.family)
        var emitted: Set<String> = []
        var models: [AgentModelOption] = []
        for entry in entries where emitted.insert(entry.family).inserted {
            guard let group = groups[entry.family] else { continue }
            guard Set(group.map(\.label)).count == 1 else { throw AgentModelError("Antigravity returned an ambiguous model family.") }
            let efforts = effortOrder.filter { level in group.contains { $0.effort == level } }
            guard efforts.isEmpty || group.allSatisfy({ $0.effort != nil }) else { throw AgentModelError("Antigravity returned an ambiguous model family.") }
            // Keep an actual catalog ID as the family identity, independent of
            // the native list's preferred-variant ordering.
            let canonical = group.first { $0.effort == efforts.first } ?? entry
            models.append(.init(id: canonical.id, name: entry.label, efforts: efforts, defaultEffort: entry.effort, screenNames: group.map(\.name)))
        }
        guard !models.isEmpty else { throw AgentModelError("Antigravity returned no recognized models.") }
        return models
    }

    public nonisolated func isModelPicker(lines: [String], models: [AgentModelOption]) -> Bool {
        lines.contains { ["Switch Model", "Set Effort"].contains($0.trimmingCharacters(in: .whitespaces)) }
            && lines.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("Keyboard:") }
    }

    public nonisolated func modelSwitchIssue(lines: [String], models: [AgentModelOption]) -> String? {
        if isModelPicker(lines: lines, models: models) {
            return "Close the Agent's model or effort picker before switching models."
        }
        return lines.suffix(4).contains { $0.localizedCaseInsensitiveContains("esc to cancel") }
            ? "Wait for the Agent to finish before switching models." : nil
    }

    public nonisolated func modelSelection(lines: [String], models: [AgentModelOption]) -> AgentModelSelection? {
        guard !isModelPicker(lines: lines, models: models), let line = lines.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?.trimmingCharacters(in: .whitespaces) else { return nil }
        let parts = line.components(separatedBy: " · ").map { $0.trimmingCharacters(in: .whitespaces) }
        func matches(_ part: String, name: String) -> Bool {
            if part == name {
                return true
            }
            guard part.hasSuffix("  " + name) else { return false }
            let hint = part.dropLast(name.count).trimmingCharacters(in: .whitespaces)
            return ["? for shortcuts", "esc to cancel", "esc to interrupt", "esc to stop"].contains(hint)
        }
        let matches = models.compactMap { model -> AgentModelSelection? in
            if model.efforts.isEmpty {
                return parts.last.map { matches($0, name: model.name) } == true ? .init(model: model.id, effort: nil) : nil
            }
            for effort in model.efforts {
                if
                    (parts.count >= 2 && parts.last == effort && matches(parts[parts.count - 2], name: model.name))
                    || line == model.name + " (" + (effort == "xhigh" ? "XHigh" : effort.capitalized) + ")" {
                    return .init(model: model.id, effort: effort)
                }
            }
            return nil
        }
        return matches.count == 1 ? matches.first : nil
    }

    private static func nativeEffort(for id: String, in model: AgentModelOption) -> String? {
        guard let first = model.efforts.first, model.id.hasSuffix("-" + first) else { return nil }
        let prefix = String(model.id.dropLast(first.count))
        return model.efforts.first { prefix + $0 == id }
    }

    public func selectModel(_ selection: AgentModelSelection, models: [AgentModelOption], terminal: AgentModelTerminal) async throws -> AgentModelSelection {
        guard
            let model = models.first(where: { $0.id == selection.model || Self.nativeEffort(for: selection.model, in: $0) != nil }),
            !model.id.isEmpty, !model.id.contains(where: \.isWhitespace), !model.id.hasPrefix("-"),
            !model.id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw AgentModelError("Choose an available Antigravity model.") }
        // Old workflow selections store a native variant ID with no separate
        // effort. Preserve that variant rather than the family's preferred one.
        let effort = selection.effort ?? Self.nativeEffort(for: selection.model, in: model)
        let nativeID: String
        if let first = model.efforts.first {
            guard let effort, model.efforts.contains(effort), model.id.hasSuffix("-" + first) else { throw AgentModelError("Choose an available Antigravity effort.") }
            nativeID = String(model.id.dropLast(first.count)) + effort
        } else {
            guard selection.effort == nil else { throw AgentModelError("This Antigravity model has no adjustable effort.") }
            nativeID = model.id
        }
        try await terminal.submit("/model \(nativeID)")
        return try await terminal.wait { [self] lines in
            guard let actual = modelSelection(lines: lines, models: models), actual.model == model.id, actual.effort == effort else { return nil as AgentModelSelection? }
            return actual
        }
    }
}
