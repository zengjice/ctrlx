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
        if let liveSession = context.liveSession,
           let liveModels = try await liveAvailableModels(for: liveSession, context: context) {
            return liveModels
        }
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
        let liveSettingsOverride: EffectiveModelSettings? = context.liveSession != nil
            ? Self.effectiveModelSettings(from: context.invocation.arguments)
            : nil
        if case .unreplayable = liveSettingsOverride {
            throw AgentModelError("Antigravity could not verify models for this custom --settings configuration. Use /model in the terminal.")
        }
        if isCustomAPIProvider {
            if case let .inline(modelProvider, _, replayJSON) = liveSettingsOverride {
                // R03: Live custom API sessions must replay their verified launch
                // model settings (`customModelsConfig` / `modelProvider`) instead of
                // rebuilding from mutated plugin Settings after launch.
                if modelProvider != nil {
                    arguments += ["--settings", replayJSON, "models"]
                } else {
                    var mergedPayload: [String: Any] = ["modelProvider": "gemini"]
                    if let rawData = replayJSON.data(using: .utf8),
                       let parsed = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
                       let custom = parsed["customModelsConfig"] {
                        mergedPayload["customModelsConfig"] = custom
                    }
                    let encoded = (try? Self.encodeInlineSettings(mergedPayload)) ?? #"{"modelProvider":"gemini"}"#
                    arguments += ["--settings", encoded, "models"]
                }
            } else {
                let profile = settings.providers.first(where: { $0.id == providerID })
                var settingsPayload: [String: Any] = ["modelProvider": "gemini"]
                if let profile, profile.customModelsEnabled == true, !profile.modelIDs.isEmpty {
                    settingsPayload["customModelsConfig"] = Self.customModelsConfigObject(modelIDs: profile.modelIDs)
                }
                let encoded = (try? Self.encodeInlineSettings(settingsPayload)) ?? #"{"modelProvider":"gemini"}"#
                arguments += ["--settings", encoded, "models"]
            }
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
            } else {
                // R03: Preserve the effective last `--settings` model override on
                // untagged external `agy` sessions when falling back to CLI discovery;
                // fail closed on unreplayable file paths or malformed values instead
                // of publishing the wrong disk provider's catalog.
                switch liveSettingsOverride ?? Self.effectiveModelSettings(from: context.invocation.arguments) {
                case .none:
                    break
                case let .inline(_, _, replayJSON):
                    arguments += ["--settings", replayJSON]
                case .unreplayable:
                    throw AgentModelError("Antigravity could not verify models for this custom --settings configuration. Use /model in the terminal.")
                }
            }
            arguments.append("models")
        }
        let result: ProcessResult
        do {
            result = try await process.runWithExactEnvironment(context.discoveryExecutable, arguments, environment, 15, 2 * 1_024 * 1_024, nil)
        } catch ProcessRunnerError.timeout {
            throw AgentModelError("Antigravity timed out while listing models. Retry shortly or check network connectivity in the terminal.")
        }
        if result.outputTruncated {
            throw AgentModelError("Antigravity returned too much model output. Use /model in the terminal.")
        }
        guard result.isSuccess else {
            if Self.isSubprocessTimeoutFailure(stderr: result.stderrString, stdout: result.stdoutString) {
                throw AgentModelError("Antigravity timed out while listing models. Retry shortly or check network connectivity in the terminal.")
            }
            throw AgentModelError("Antigravity could not list its models. Check its login in the terminal.")
        }
        return try Self.parseModels(result.stdoutString)
    }

    private func liveAvailableModels(
        for liveSession: AgentModelContext.LiveSession,
        context: AgentModelContext
    ) async throws -> [AgentModelOption]? {
        @Dependency(AntigravityLSEndpointDiscoveryClient.self) var discovery
        @Dependency(AntigravityLSModelClient.self) var lsModels

        var candidates: [AntigravityLSEndpoint] = []
        if
            let conversationID = liveSession.conversationID,
            let hookEndpoint = resolvedLSEndpoint(
                paneID: liveSession.paneID,
                processID: liveSession.processID,
                runtimeID: liveSession.runtimeID,
                conversationID: conversationID
            ) {
            candidates.append(hookEndpoint)
        }
        if let root = Self.verifiedConfigurationRoot(from: context.invocation) {
            switch await discovery.discoverProcess(liveSession.processID, liveSession.runtimeID, root) {
            case let .found(discovered):
                if !candidates.contains(discovered) {
                    candidates.append(discovered)
                }
            case let .processMismatch(reason):
                throw AgentModelError(reason)
            case .unavailable:
                break
            }
        }
        guard !candidates.isEmpty else { return nil }

        for endpoint in candidates {
            try Task.checkCancellation()
            guard discovery.isProcessAlive(liveSession.processID, liveSession.runtimeID) else {
                throw AgentModelError("The Agent process changed while reading its models.")
            }
            do {
                let data = try await lsModels.availableModels(endpoint, 3.5)
                try Task.checkCancellation()
                guard discovery.isProcessAlive(liveSession.processID, liveSession.runtimeID) else {
                    throw AgentModelError("The Agent process changed while reading its models.")
                }
                let parsed = try Self.parseLiveAvailableModels(data)
                if !parsed.isEmpty {
                    return parsed
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard discovery.isProcessAlive(liveSession.processID, liveSession.runtimeID) else {
                    throw AgentModelError("The Agent process changed while reading its models.")
                }
                continue
            }
        }
        return nil
    }

    private static func isSubprocessTimeoutFailure(stderr: String, stdout: String) -> Bool {
        stderr.localizedCaseInsensitiveContains("timed out")
            || stdout.localizedCaseInsensitiveContains("timed out")
    }

    /// Canonical model-affecting settings extracted from the final `--settings`
    /// argument on an `agy` invocation (native `agy` applies last-wins semantics).
    /// Shared by `AgentModelCatalogScopeKey` (R02) and CLI fallback replay (R03).
    public enum EffectiveModelSettings: Equatable, Sendable {
        case none
        case inline(modelProvider: String?, canonicalCustomModelsJSON: String?, replayJSON: String)
        case unreplayable(rawValue: String)
    }

    public nonisolated static func effectiveModelSettings(from arguments: [String]) -> EffectiveModelSettings {
        var lastRawSettings: String?
        var idx = 0
        while idx < arguments.count {
            let value = arguments[idx]
            if value == "--" { break }
            if value == "--settings" {
                guard idx + 1 < arguments.count else {
                    return .unreplayable(rawValue: "--settings")
                }
                lastRawSettings = arguments[idx + 1]
                idx += 2
            } else if value.hasPrefix("--settings=") {
                lastRawSettings = String(value.dropFirst("--settings=".count))
                idx += 1
            } else {
                idx += 1
            }
        }
        guard let lastRawSettings else { return .none }
        guard
            let data = lastRawSettings.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .unreplayable(rawValue: lastRawSettings)
        }
        // R02: Treat inline JSON containing keys outside the verified Antigravity
        // UI/model schema as unreplayable so unknown endpoint/auth overrides never
        // collide with bare cache scopes or get dropped on CLI fallback.
        let knownInlineKeys: Set<String> = [
            "altScreenMode",
            "modelProvider",
            "agentViewOnStart",
            "showFeedbackSurvey",
            "customModelsConfig",
        ]
        guard Set(object.keys).isSubset(of: knownInlineKeys) else {
            return .unreplayable(rawValue: lastRawSettings)
        }

        var modelProvider: String?
        if let rawProvider = object["modelProvider"] {
            guard
                let provider = rawProvider as? String,
                !provider.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return .unreplayable(rawValue: lastRawSettings)
            }
            modelProvider = provider
        }

        var canonicalCustomJSON: String?
        var validatedCustomObject: Any?
        if let rawCustom = object["customModelsConfig"] {
            guard
                isValidCustomModelsConfig(rawCustom),
                let canonicalData = try? JSONSerialization.data(withJSONObject: rawCustom, options: [.sortedKeys]),
                let canonicalText = String(data: canonicalData, encoding: .utf8) else {
                return .unreplayable(rawValue: lastRawSettings)
            }
            canonicalCustomJSON = canonicalText
            validatedCustomObject = rawCustom
        }

        if modelProvider == nil, validatedCustomObject == nil {
            return .none
        }

        var replayPayload: [String: Any] = [:]
        if let modelProvider {
            replayPayload["modelProvider"] = modelProvider
        }
        if let validatedCustomObject {
            replayPayload["customModelsConfig"] = validatedCustomObject
        }
        guard let replayJSON = try? encodeInlineSettings(replayPayload) else {
            return .unreplayable(rawValue: lastRawSettings)
        }
        return .inline(
            modelProvider: modelProvider,
            canonicalCustomModelsJSON: canonicalCustomJSON,
            replayJSON: replayJSON
        )
    }

    static func parseLiveAvailableModels(_ data: Data) throws -> [AgentModelOption] {
        struct ModelMetadata: Decodable {
            let displayName: String?
            let maxTokens: Int?
        }
        struct SortGroup: Decodable {
            let modelIds: [String]?
        }
        struct SortSection: Decodable {
            let groups: [SortGroup]?
        }
        struct Payload: Decodable {
            let models: [String: ModelMetadata]?
            let agentModelSorts: [SortSection]?
        }
        struct Envelope: Decodable {
            let response: Payload?
            let models: [String: ModelMetadata]?
            let agentModelSorts: [SortSection]?
        }

        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            throw AgentModelError("Antigravity returned an unrecognized model list.")
        }
        let modelsMap = envelope.response?.models ?? envelope.models ?? [:]
        let sorts = envelope.response?.agentModelSorts ?? envelope.agentModelSorts ?? []

        // Strictly follow `agentModelSorts` ordering so internal/image/tab-only
        // models present in `models` are never exposed in user model controls.
        var ordered: [(id: String, name: String, maxTokens: Int?)] = []
        var seen: Set<String> = []
        for section in sorts {
            for group in section.groups ?? [] {
                for id in group.modelIds ?? [] where seen.insert(id).inserted {
                    guard let meta = modelsMap[id], let name = meta.displayName, !name.isEmpty else {
                        continue
                    }
                    ordered.append((id: id, name: name, maxTokens: meta.maxTokens))
                }
            }
        }
        return try groupModelEntries(ordered)
    }

    static func parseModels(_ text: String) throws -> [AgentModelOption] {
        let raw = text.components(separatedBy: .newlines).compactMap { line -> (id: String, name: String, maxTokens: Int?)? in
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            return (id: parts[0], name: parts[1], maxTokens: nil)
        }
        return try groupModelEntries(raw)
    }

    private static func groupModelEntries(_ raw: [(id: String, name: String, maxTokens: Int?)]) throws -> [AgentModelOption] {
        struct Entry {
            let id, name, family, label: String
            let effort: String?
            let maxTokens: Int?
        }
        var seen: Set<String> = []
        let entries = raw.compactMap { item -> Entry? in
            guard
                !item.id.isEmpty, item.id.utf8.count <= 256,
                !item.id.contains(where: \.isWhitespace), !item.id.hasPrefix("-"),
                !item.id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                !item.name.isEmpty, !item.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                seen.insert(item.id).inserted else { return nil }
            if let start = item.name.range(of: " (", options: .backwards), item.name.hasSuffix(")") {
                let effort = String(item.name[start.upperBound...].dropLast()).lowercased()
                let family = String(item.id.dropLast(effort.count + 1))
                let label = String(item.name[..<start.lowerBound])
                if effortOrder.contains(effort), item.id.hasSuffix("-" + effort), !family.isEmpty, !label.isEmpty {
                    return Entry(id: item.id, name: item.name, family: family, label: label, effort: effort, maxTokens: item.maxTokens)
                }
            }
            return Entry(id: item.id, name: item.name, family: item.id, label: item.name, effort: nil, maxTokens: item.maxTokens)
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
            let contextWindow = group.compactMap(\.maxTokens).filter { $0 > 0 }.min()
            models.append(.init(
                id: canonical.id,
                name: entry.label,
                efforts: efforts,
                defaultEffort: entry.effort,
                screenNames: group.map(\.name),
                contextWindowTokens: contextWindow
            ))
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
