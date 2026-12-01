import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AntigravityPluginCore: AgentModelProviding {
    public nonisolated var modelDiscoveryCommand: String? {
        "agy"
    }

    public nonisolated var modelComposer: AgentWorkflowComposer {
        workflowComposer
    }

    public nonisolated func modelRuntimeIssue(_ context: AgentModelContext) -> String? {
        context.discoveryVersion.map(supportsWorkflowCLI) == true ? nil : "Model controls require agy 1.5.x. Refresh after updating Antigravity CLI."
    }

    public func modelOptions(_ context: AgentModelContext) async throws -> [AgentModelOption] {
        @Dependency(ProcessRunner.self) var process
        var environment = context.environment
        environment["TMUX_PANE"] = ""
        let result = try await process.run(context.discoveryExecutable, ["models"], environment, 15)
        guard result.isSuccess, !result.outputTruncated else { throw AgentModelError("Antigravity could not list its models. Check its login in the terminal.") }
        return try Self.parseModels(result.stdoutString)
    }

    static func parseModels(_ text: String) throws -> [AgentModelOption] {
        var seen: Set<String> = []
        let models = text.components(separatedBy: .newlines).compactMap { line -> AgentModelOption? in
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard
                parts.count == 2, !parts[0].isEmpty, parts[0].utf8.count <= 256,
                !parts[0].contains(where: \.isWhitespace), !parts[0].hasPrefix("-"),
                !parts[0].unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                !parts[1].isEmpty, seen.insert(parts[0]).inserted else { return nil }
            return .init(id: parts[0], name: parts[1], efforts: [], defaultEffort: nil, screenNames: [parts[1]])
        }
        guard !models.isEmpty else { throw AgentModelError("Antigravity returned no recognized models.") }
        return models
    }

    public nonisolated func modelSelection(lines: [String], models: [AgentModelOption]) -> AgentModelSelection? {
        for line in lines.suffix(5).reversed() {
            let matches = models.filter { $0.name == line.trimmingCharacters(in: .whitespaces) }
            if matches.count == 1, let model = matches.first {
                return .init(model: model.id, effort: nil)
            }
        }
        return nil
    }

    public func selectModel(_ selection: AgentModelSelection, models: [AgentModelOption], terminal: AgentModelTerminal) async throws -> AgentModelSelection {
        guard
            selection.effort == nil, let model = models.first(where: { $0.id == selection.model }),
            !model.id.contains(where: \.isWhitespace), !model.id.hasPrefix("-"),
            !model.id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw AgentModelError("Choose an available Antigravity model.") }
        try await terminal.submit("/model \(model.id)")
        return try await terminal.wait { [self] lines in
            guard let actual = modelSelection(lines: lines, models: models), actual.model == model.id else { return nil as AgentModelSelection? }
            return actual
        }
    }
}
