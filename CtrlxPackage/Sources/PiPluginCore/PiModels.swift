import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension PiPluginCore: AgentModelProviding {
    public nonisolated var modelDiscoveryCommand: String? {
        "pi"
    }

    public nonisolated var modelComposer: AgentWorkflowComposer {
        workflowComposer
    }

    public nonisolated var supportsLaunchModelSelection: Bool {
        true
    }

    public nonisolated func applyingLaunchModel(_ selection: AgentModelSelection, to command: LaunchCommand) throws -> LaunchCommand {
        let parts = selection.model.split(separator: "/", maxSplits: 1)
        guard
            parts.count == 2,
            AgentProviderModels.isValidID(String(parts[0])), !parts[0].hasPrefix("-"),
            AgentProviderModels.isValidID(String(parts[1])), !parts[1].hasPrefix("-") else {
            throw AgentModelError("Choose a valid pi model ID (provider/model).")
        }
        if let effort = selection.effort {
            guard ["off", "minimal", "low", "medium", "high", "xhigh", "max"].contains(effort) else {
                throw AgentModelError("Choose a valid pi thinking effort level.")
            }
        }
        var args = AgentLaunchModelArguments.stripping(
            valueFlags: ["--provider", "--model", "--thinking"],
            from: command.args
        )
        args += ["--provider", String(parts[0]), "--model", String(parts[1])]
        if let effort = selection.effort {
            args += ["--thinking", effort]
        }
        return LaunchCommand(
            command: command.command,
            args: args,
            env: command.env,
            unsetEnvironment: command.unsetEnvironment
        )
    }

    public nonisolated func modelRuntimeIssue(_ context: AgentModelContext) -> String? {
        guard let version = context.discoveryVersion, supportsWorkflowCLI(version) else { return "Pi model controls require pi 1.7.x. Update pi, then refresh its models." }
        return nil
    }

    public func modelOptions(_ context: AgentModelContext) async throws -> [AgentModelOption] {
        @Dependency(ProcessRunner.self) var process
        var environment = context.environment
        // Metadata discovery must not publish a new conversation into the live pane.
        environment["TMUX_PANE"] = ""
        let request = Data("{\"id\":\"ctrlx-models\",\"type\":\"get_available_models\"}\n".utf8)
        let result = try await process.runWithInput(context.discoveryExecutable, ["--mode", "rpc", "--no-session", "--no-extensions", "--no-skills", "--no-prompt-templates"], environment, 15, request)
        guard result.isSuccess, result.stdout.count <= 2 * 1_024 * 1_024 else { throw AgentModelError("Pi could not list its available models. Check its provider login or models.json.") }
        return try Self.parseModels(result.stdoutString)
    }

    static func parseModels(_ text: String) throws -> [AgentModelOption] {
        struct Model: Decodable {
            let id: String
            let provider: String
            let reasoning: Bool
            let thinkingLevelMap: [String: JSONValue]?
        }
        struct Payload: Decodable { let models: [Model] }
        struct Response: Decodable {
            let type: String
            let id: String?
            let command: String?
            let success: Bool?
            let data: Payload?
        }
        guard
            let response = text.components(separatedBy: .newlines).compactMap({ try? JSONDecoder().decode(Response.self, from: Data($0.utf8)) })
                .first(where: { $0.type == "response" && $0.id == "ctrlx-models" && $0.command == "get_available_models" }),
            response.success == true, let available = response.data?.models else { throw AgentModelError("The pi model response was not recognized.") }
        var seen: Set<String> = []
        let models = available.compactMap { model -> AgentModelOption? in
            let id = model.provider + "/" + model.id
            guard id.utf8.count <= 256, !id.contains(where: \.isWhitespace), !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains), seen.insert(id).inserted else { return nil }
            let efforts = model.reasoning ? ["off", "minimal", "low", "medium", "high", "xhigh", "max"].filter {
                guard model.thinkingLevelMap?[$0] != .null else { return false }
                return !["xhigh", "max"].contains($0) || model.thinkingLevelMap?[$0] != nil
            } : []
            return .init(id: id, name: "\(model.id) (\(model.provider))", efforts: efforts, defaultEffort: nil, screenNames: [model.id])
        }
        guard !models.isEmpty else { throw AgentModelError("Pi has no available models. Log in to a provider in its terminal, then refresh.") }
        return models
    }

    public nonisolated func modelSelection(lines: [String], models: [AgentModelOption]) -> AgentModelSelection? {
        for line in lines.suffix(8).reversed() {
            guard line.contains("%/") || (line.contains("↑") && line.contains("↓")) else { continue }
            let matches = models.filter { model in
                let parts = model.id.split(separator: "/", maxSplits: 1).map(String.init)
                guard
                    parts.count == 2,
                    line.range(of: "(?:^|\\s)" + NSRegularExpression.escapedPattern(for: parts[1]) + "(?: • |$)", options: .regularExpression) != nil else { return false }
                let duplicates = models.filter { $0.id.split(separator: "/", maxSplits: 1).last.map(String.init) == parts[1] }.count
                return line.contains("(\(parts[0]))") || duplicates == 1
            }
            guard matches.count == 1, let model = matches.first else { continue }
            let effort = model.efforts.first { line.contains($0 == "off" ? "• thinking off" : "• \($0)") }
            guard model.efforts.isEmpty || effort != nil else { continue }
            return .init(model: model.id, effort: effort)
        }
        return nil
    }

    public nonisolated func isModelPicker(lines: [String], models: [AgentModelOption]) -> Bool {
        lines.contains { $0.trimmingCharacters(in: .whitespaces) == "Select model" }
    }

    public func selectModel(_ selection: AgentModelSelection, models: [AgentModelOption], terminal: AgentModelTerminal) async throws -> AgentModelSelection {
        guard
            let model = models.first(where: { $0.id == selection.model }),
            selection.effort == nil || model.efforts.contains(selection.effort ?? ""),
            !selection.model.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains), !selection.model.contains(where: \.isWhitespace) else { throw AgentModelError("Choose one of pi's available models and thinking levels.") }
        let suffix = selection.effort.map { ":\($0)" } ?? ""
        try await terminal.submit("/model \(selection.model)\(suffix)")
        return try await terminal.wait { [self] lines -> AgentModelSelection? in
            guard
                let actual = modelSelection(lines: lines, models: models), actual.model == selection.model,
                selection.effort == nil || actual.effort == selection.effort else { return nil }
            return actual
        }
    }
}
