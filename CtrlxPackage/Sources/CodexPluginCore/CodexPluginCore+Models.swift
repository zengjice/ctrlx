import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension CodexPluginCore: AgentModelProviding {
    public nonisolated var modelDiscoveryCommand: String? {
        distribution.command
    }

    public nonisolated var modelComposer: AgentWorkflowComposer {
        workflowComposer
    }

    public nonisolated var supportsLaunchModelSelection: Bool {
        true
    }

    public nonisolated func applyingLaunchModel(_ selection: AgentModelSelection, to command: LaunchCommand) throws -> LaunchCommand {
        guard AgentProviderModels.isValidID(selection.model), !selection.model.hasPrefix("-") else {
            throw AgentModelError("Choose a valid \(distribution.displayName) model ID.")
        }
        if let effort = selection.effort {
            guard Self.safeModelArgument(effort), !effort.hasPrefix("-") else {
                throw AgentModelError("Choose a valid \(distribution.displayName) reasoning effort.")
            }
        }
        var args = AgentLaunchModelArguments.stripping(
            valueFlags: ["--model", "-m"],
            configFlags: ["-c", "--config"],
            configKeys: ["model", "model_reasoning_effort"],
            from: command.args
        )
        args += ["-c", "model=\(Self.tomlString(selection.model))"]
        if let effort = selection.effort {
            args += ["-c", "model_reasoning_effort=\(Self.tomlString(effort))"]
        }
        return LaunchCommand(
            command: command.command,
            args: args,
            env: command.env,
            unsetEnvironment: command.unsetEnvironment
        )
    }

    public nonisolated func modelRuntimeIssue(_ context: AgentModelContext) -> String? {
        guard let version = context.discoveryVersion, !version.isEmpty else {
            return "The model discovery CLI version could not be read. Use /model in this terminal."
        }
        guard version.hasPrefix(distribution.versionPrefix), version != distribution.versionPrefix else {
            return "Unrecognized \(distribution.displayName) CLI version (\(version)). Use /model in this terminal."
        }
        return nil
    }

    public func validateModelDiscoveryPrerequisites(_ context: AgentModelContext) async throws {
        if let issue = modelRuntimeIssue(context) {
            throw AgentModelError(issue)
        }
        let source = context.invocation.arguments
        var index = 0
        while index < source.count {
            let value = source[index]
            if ["-c", "--config"].contains(value), index + 1 < source.count {
                index += 2
            } else if ["-p", "--profile"].contains(value) || value.hasPrefix("--profile=") {
                throw AgentModelError("Model discovery for a \(distribution.displayName) --profile launch is not available yet. Use /model in this terminal.")
            } else {
                index += 1
            }
        }
    }

    public func modelOptions(_ context: AgentModelContext) async throws -> [AgentModelOption] {
        try await validateModelDiscoveryPrerequisites(context)
        @Dependency(ProcessRunner.self) var runner
        var args = ["-C", context.directory, context.discoveryExecutable, "debug", "models"]
        // Copy configuration selectors, never the original prompt/resume action.
        let source = context.invocation.arguments
        var index = 0
        while index < source.count {
            let value = source[index]
            if ["-c", "--config"].contains(value), index + 1 < source.count {
                args += [value, source[index + 1]]
                index += 2
            } else if value.hasPrefix("--config=") {
                args.append(value)
                index += 1
            } else {
                index += 1
            }
        }
        let result: ProcessResult
        do {
            result = try await runner.runWithExactEnvironment("/usr/bin/env", args, context.environment, 15, 8 * 1_024 * 1_024, nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AgentModelError("\(distribution.displayName) model discovery failed (\(context.discoveryVersion ?? "unknown version")). Use /model in this terminal.")
        }
        guard result.isSuccess, !result.outputTruncated else {
            throw AgentModelError("\(distribution.displayName) model discovery failed (\(context.discoveryVersion ?? "unknown version")). Use /model in this terminal.")
        }
        do {
            return try CodexModelCatalog.parse(result.stdout)
        } catch {
            throw AgentModelError("\(distribution.displayName) returned an incompatible model catalog (\(context.discoveryVersion ?? "unknown version")). Use /model in this terminal.")
        }
    }

    public nonisolated func modelSelection(lines: [String], models: [AgentModelOption]) -> AgentModelSelection? {
        for line in lines.reversed() {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.contains(" · ") else { continue }
            var matches: [AgentModelSelection] = []
            for model in models {
                guard let name = [model.name, model.id].first(where: { text.hasPrefix($0 + " ") }) else { continue }
                let value = text.dropFirst(name.count + 1).split(separator: " ").first.map(String.init)
                if value == "default" {
                    matches.append(.init(model: model.id, effort: model.defaultEffort))
                    continue
                }
                guard let value, model.efforts.contains(value) else { continue }
                matches.append(.init(model: model.id, effort: value))
            }
            if matches.count == 1 {
                return matches[0]
            }
            if !matches.isEmpty {
                return nil
            }
        }
        return nil
    }

    public nonisolated func modelSwitchIssue(lines: [String], models: [AgentModelOption]) -> String? {
        guard distribution == .codex else {
            return "Traex uses an interactive /model picker; inline model commands are not supported. Choose the model and effort in its terminal."
        }
        guard modelSelection(lines: lines, models: models)?.effort != nil else {
            return "Codex's status line does not expose its model and effort. Restore them or use /model in this terminal."
        }
        return nil
    }

    public nonisolated func isModelPicker(lines: [String], models _: [AgentModelOption]) -> Bool {
        CodexModelMenu(lines: lines) != nil
    }

    public func selectModel(_ selection: AgentModelSelection, models: [AgentModelOption], terminal: AgentModelTerminal) async throws -> AgentModelSelection {
        guard
            let model = models.first(where: { $0.id == selection.model }),
            let effort = selection.effort ?? model.defaultEffort,
            model.efforts.contains(effort), AgentProviderModels.isValidID(model.id), Self.safeModelArgument(effort) else {
            throw AgentModelError("This model or effort is no longer available.")
        }
        let before = try await terminal.read()
        if let issue = modelSwitchIssue(lines: before, models: models) {
            throw AgentModelError(issue)
        }
        let expected = AgentModelSelection(model: model.id, effort: effort)
        let command = "/model \(model.id) --reasoning=\(effort)"
        if try await switchModel(expected, command: command, models: models, before: before, terminal: terminal) {
            return expected
        }

        // The metadata CLI can know a new model before this TUI's in-memory
        // catalog does. Only a fresh, explicit rejection permits one retry.
        try await terminal.submit("/model")
        @Dependency(\.continuousClock) var clock
        var refreshed = false
        for _ in 0..<50 {
            try Task.checkCancellation()
            if let menu = try CodexModelMenu(lines: await terminal.read()), menu.contains(model) {
                refreshed = true
                break
            }
            try await clock.sleep(for: .milliseconds(100))
        }
        guard refreshed else {
            throw AgentModelError("Codex did not show the requested model after refreshing. Use /model in this terminal; no model change was retried.")
        }
        try await terminal.send([.escape])
        let ready = try await terminal.wait { [self] lines -> [String]? in
            guard !isModelPicker(lines: lines, models: models), modelSelection(lines: lines, models: models) != nil else { return nil }
            return lines
        }
        guard try await switchModel(expected, command: command, models: models, before: ready, terminal: terminal) else {
            throw AgentModelError("Codex still reports this model as unavailable. Use /model in this terminal.")
        }
        return expected
    }

    public func readNativeModels(
        _ context: AgentSessionControlContext,
        forceRefresh: Bool
    ) async throws -> AgentNativeModelState? {
        // Strictly gate native app-server control to Codex; Traex stays isolated.
        guard distribution == .codex else { return nil }
        guard
            case let .verified(conversationID) = context.identityState,
            let processID = Int32(context.processID) else {
            return nil
        }
        @Dependency(CodexNativeChatClient.self) var nativeChat
        guard let binding = await nativeChat.binding(processID, context.runtimeID) else {
            return nil
        }
        guard binding.controlCapabilities?.supportsNativeModelRead == true else {
            return nil
        }
        let timeout = Self.timeoutSeconds(context.timeout, defaultSeconds: 10)
        return try await CodexNativeChatClient.$forceModelRefresh.withValue(forceRefresh) {
            try await nativeChat.readModels(processID, context.runtimeID, conversationID, timeout)
        }
    }

    public func selectModelNative(
        _ selection: AgentModelSelection,
        expectedSelection: AgentModelSelection?,
        context: AgentSessionControlContext,
        beforeWrite: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<AgentModelSelection> {
        guard distribution == .codex else {
            return .unsupported(reason: "Traex uses an interactive /model picker; inline model commands are not supported. Choose the model and effort in its terminal.")
        }
        guard case let .verified(conversationID) = context.identityState else {
            return .notSent(reason: "The active Codex conversation could not be verified.", fallbackEligible: false)
        }
        guard let processID = Int32(context.processID) else {
            return .notSent(reason: "The Codex process identity could not be verified.", fallbackEligible: false)
        }
        guard AgentProviderModels.isValidID(selection.model), selection.effort.map(Self.safeModelArgument) ?? true else {
            return .rejected(reason: "This model or effort is no longer available.")
        }
        @Dependency(CodexNativeChatClient.self) var nativeChat
        guard let binding = await nativeChat.binding(processID, context.runtimeID) else {
            return .notSent(reason: "Codex native control channel is unavailable.", fallbackEligible: true)
        }
        guard binding.controlCapabilities?.supportsWorkingModelSwitch == true else {
            return .unsupported(reason: "This Codex CLI does not support native thread settings updates.")
        }
        struct Payload: Encodable {
            let model: String
            let effort: String?
            let expectedModel: String?
            let expectedEffort: String?
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-model-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            let data = try JSONEncoder().encode(Payload(
                model: selection.model,
                effort: selection.effort,
                expectedModel: expectedSelection?.model,
                expectedEffort: expectedSelection?.effort
            ))
            try data.write(to: file, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            return .notSent(reason: "Could not prepare the model update payload.", fallbackEligible: false)
        }
        let timeout = Self.timeoutSeconds(context.timeout, defaultSeconds: 10)
        return await nativeChat.setModel(processID, context.runtimeID, conversationID, file, timeout, beforeWrite)
    }

    private func switchModel(_ expected: AgentModelSelection, command: String, models: [AgentModelOption], before: [String], terminal: AgentModelTerminal) async throws -> Bool {
        let previousErrors = CodexModelMenu.unavailableCount(modelID: expected.model, lines: before)
        try await terminal.submit(command)
        return try await terminal.wait { [self] lines in
            if modelSelection(lines: lines, models: models) == expected {
                return true
            }
            // If scrolling leaves the count unchanged, attribution is ambiguous:
            // let the normal confirmation timeout fail instead of replaying input.
            return CodexModelMenu.unavailableCount(modelID: expected.model, lines: lines) > previousErrors ? false : nil
        }
    }

    private nonisolated static func safeModelArgument(_ value: String) -> Bool {
        AgentProviderModels.isValidID(value) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 47, 58, 95].contains($0)
        }
    }

    nonisolated static func timeoutSeconds(_ duration: Duration?, defaultSeconds: TimeInterval) -> TimeInterval {
        guard let duration else { return defaultSeconds }
        let components = duration.components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1E18
        return max(0, seconds)
    }
}

enum CodexModelCatalog {
    private struct Catalog: Decodable {
        let models: [Model]
        struct Model: Decodable {
            let slug: String
            let display_name: String?
            let visibility: String
            let default_reasoning_level: String?
            let supported_reasoning_levels: [Effort]
            let context_window: Int?
            let effective_context_window_percent: Int?
        }

        struct Effort: Decodable { let effort: String }
    }

    static func parse(_ data: Data) throws -> [AgentModelOption] {
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        let models = catalog.models.filter { $0.visibility == "list" }.map {
            AgentModelOption(id: $0.slug, name: $0.display_name ?? $0.slug, efforts: $0.supported_reasoning_levels.map(\.effort), defaultEffort: $0.default_reasoning_level, contextWindowTokens: effectiveWindow($0.context_window, percent: $0.effective_context_window_percent))
        }
        guard !models.isEmpty, models.count <= 100, Set(models.map(\.id)).count == models.count else {
            throw AgentModelError("Codex returned an empty or ambiguous model catalog.")
        }
        return models
    }

    private static func effectiveWindow(_ window: Int?, percent: Int?) -> Int? {
        guard let window, window > 0 else { return nil }
        let percent = percent ?? 100
        guard (1...100).contains(percent) else { return nil }
        return window / 100 * percent + window % 100 * percent / 100
    }
}
