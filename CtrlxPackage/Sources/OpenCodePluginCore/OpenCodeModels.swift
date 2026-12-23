import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension OpenCodePluginCore: AgentModelProviding {
    public nonisolated var modelDiscoveryCommand: String? {
        "opencode"
    }

    public nonisolated var modelComposer: AgentWorkflowComposer {
        workflowComposer
    }

    public nonisolated var supportsLaunchModelSelection: Bool {
        true
    }

    public nonisolated func applyingLaunchModel(_ selection: AgentModelSelection, to command: LaunchCommand) throws -> LaunchCommand {
        let parts = selection.model.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, AgentProviderModels.isValidID(selection.model), !selection.model.hasPrefix("-") else {
            throw AgentModelError("Choose a valid OpenCode model ID (provider/model).")
        }
        if let effort = selection.effort, effort != "default" {
            throw AgentModelError("OpenCode launch does not support specifying a non-default variant; omit effort or switch variants after launch.")
        }
        var args = AgentLaunchModelArguments.stripping(
            valueFlags: ["--model", "-m"],
            from: command.args
        )
        args += ["--model", selection.model]
        return LaunchCommand(
            command: command.command,
            args: args,
            env: command.env,
            unsetEnvironment: command.unsetEnvironment
        )
    }

    public nonisolated func modelRuntimeIssue(_ context: AgentModelContext) -> String? {
        guard context.discoveryVersion.map(supportsWorkflowCLI) == true else { return "Model controls require OpenCode 1.18.x." }
        return context.invocation.arguments.contains("--mini") ? "Use full-screen OpenCode for model controls." : nil
    }

    public func modelOptions(_ context: AgentModelContext) async throws -> [AgentModelOption] {
        if let issue = modelRuntimeIssue(context) {
            throw AgentModelError(issue)
        }
        @Dependency(ProcessRunner.self) var process
        var environment = context.environment
        environment["TMUX_PANE"] = ""
        let result = try await process.runWithExactEnvironment("/usr/bin/env", ["-C", context.directory, context.discoveryExecutable, "models", "--pure", "--verbose"], environment, 20, 8 * 1_024 * 1_024, nil)
        guard result.isSuccess, !result.outputTruncated else { throw AgentModelError("OpenCode could not list its models. Check its provider configuration.") }
        return try Self.parseModels(result.stdoutString)
    }

    static func parseModels(_ text: String) throws -> [AgentModelOption] {
        struct Model: Decodable { let id: String
            let name: String
            let variants: [String: JSONValue]?
        }
        let lines = text.components(separatedBy: .newlines)
        var cursor = 0
        var models: [AgentModelOption] = []
        var seen: Set<String> = []
        while cursor < lines.count {
            let id = lines[cursor]
            cursor += 1
            if id.isEmpty {
                continue
            }
            let parts = id.split(separator: "/", maxSplits: 1)
            guard parts.count == 2, id.utf8.count <= 512, !id.hasPrefix("-"), !id.contains(where: \.isWhitespace), !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw AgentModelError("OpenCode returned an unrecognized model catalog.")
            }
            let start = cursor
            while cursor < lines.count, lines[cursor] != "}" {
                cursor += 1
            }
            guard cursor < lines.count else { throw AgentModelError("The OpenCode model catalog is incomplete.") }
            let body = Data(lines[start...cursor].joined(separator: "\n").utf8)
            cursor += 1
            let model = try JSONDecoder().decode(Model.self, from: body)
            guard
                model.id == parts[1], !model.name.isEmpty, model.name.utf8.count <= 256,
                !model.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains), seen.insert(id).inserted else { throw AgentModelError("OpenCode returned an ambiguous model identity.") }
            let variants = (model.variants ?? [:]).keys.sorted()
            guard variants.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 64 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) else {
                throw AgentModelError("OpenCode returned an invalid model variant.")
            }
            let efforts = variants.isEmpty ? [] : ["default"] + variants.filter { $0 != "default" }
            models.append(.init(id: id, name: model.name, efforts: efforts, defaultEffort: efforts.first, screenNames: [model.name]))
        }
        guard !models.isEmpty else { throw AgentModelError("OpenCode returned no configured models.") }
        return models
    }

    public nonisolated func isModelPicker(lines: [String], models: [AgentModelOption]) -> Bool {
        lines.contains { $0.trimmingCharacters(in: .whitespaces).contains("Select model") || $0.trimmingCharacters(in: .whitespaces).contains("Select variant") }
    }

    public nonisolated func modelSelection(lines: [String], models: [AgentModelOption]) -> AgentModelSelection? {
        guard !isModelPicker(lines: lines, models: models) else { return nil }
        for line in lines.suffix(16).reversed() {
            guard line.trimmingCharacters(in: .whitespaces).hasPrefix("┃  ") else { continue }
            let parts = line.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 2 else { continue }
            let matches = models.filter { parts[1] == $0.name || parts[1].hasPrefix($0.name + " ") }
            guard matches.count == 1, let model = matches.first else { continue }
            let effort = parts.count > 2 && model.efforts.contains(parts[2]) ? parts[2] : model.defaultEffort
            return .init(model: model.id, effort: effort)
        }
        return nil
    }

    public func selectModel(_ selection: AgentModelSelection, models: [AgentModelOption], terminal: AgentModelTerminal) async throws -> AgentModelSelection {
        guard
            let model = models.first(where: { $0.id == selection.model }),
            selection.effort == nil || model.efforts.contains(selection.effort ?? ""),
            models.filter({ $0.name == model.name }).count == 1 else {
            throw AgentModelError("Choose a model with a unique display name and an available variant, or switch it in the OpenCode terminal.")
        }
        guard try await terminal.readScreen() != nil else { throw AgentModelError("OpenCode needs a styled terminal snapshot to verify its selected model.") }
        // The exact highlighted option identifies this model. Shorter model
        // names must not make its subsequently confirmed footer ambiguous.
        let confirmationModels = models.filter { $0.name.count >= model.name.count }
        try await terminal.submit("/models")
        try await pick("Select model", value: model.name, choices: Set(models.map(\.name)), terminal: terminal)
        let lines = try await terminal.wait { [self] lines -> [String]? in
            if lines.contains(where: { $0.contains("Select variant") }) {
                return lines
            }
            return modelSelection(lines: lines, models: confirmationModels)?.model == model.id ? lines : nil
        }
        let effort = selection.effort ?? model.defaultEffort
        if lines.contains(where: { $0.contains("Select variant") }) {
            try await pick("Select variant", value: effort == "default" || effort == nil ? "Default" : effort ?? "Default", choices: Set(model.efforts.map { $0 == "default" ? "Default" : $0 }), terminal: terminal)
        } else if let effort, modelSelection(lines: lines, models: confirmationModels)?.effort != effort {
            try await terminal.submit("/variants")
            try await pick("Select variant", value: effort == "default" ? "Default" : effort, choices: Set(model.efforts.map { $0 == "default" ? "Default" : $0 }), terminal: terminal)
        }
        return try await terminal.wait { [self] lines in
            guard
                let actual = modelSelection(lines: lines, models: confirmationModels), actual.model == model.id,
                effort == nil || actual.effort == effort else { return nil as AgentModelSelection? }
            return actual
        }
    }
}
