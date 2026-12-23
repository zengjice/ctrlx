import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AntigravityPluginCore: AgentModelProviding {
    static let effortOrder = ["low", "medium", "high", "xhigh", "max"]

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
        var args = AgentLaunchModelArguments.stripping(
            valueFlags: ["--model", "--effort"],
            from: command.args
        )
        for (flag, value) in Self.nativeModelArguments(for: selection) {
            args += [flag, value]
        }
        return LaunchCommand(
            command: command.command,
            args: args,
            env: command.env,
            unsetEnvironment: command.unsetEnvironment
        )
    }

    public nonisolated func modelRuntimeIssue(_ context: AgentModelContext) -> String? {
        context.discoveryVersion.map(supportsWorkflowCLI) == true ? nil : "Model controls require \(Self.supportedCLIVersions). Refresh after updating Antigravity CLI."
    }

    public func modelOptions(_ context: AgentModelContext) async throws -> [AgentModelOption] {
        @Dependency(ProcessRunner.self) var process
        var environment = context.environment
        environment["TMUX_PANE"] = ""
        var arguments = ["models"]
        if context.invocation.providerID == "gemini" {
            guard environment["GEMINI_API_KEY"]?.isEmpty == false else {
                throw AgentModelError("The active Agent's Gemini API key environment is unavailable. Use /model in its terminal.")
            }
            arguments = ["--settings", #"{"modelProvider":"gemini"}"#, "models"]
        } else if context.invocation.providerID == "adc" {
            environment["AGY_ADC_AUTH"] = "true"
            environment.removeValue(forKey: "GEMINI_API_KEY")
            arguments = ["--settings", #"{"modelProvider":""}"#, "models"]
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
