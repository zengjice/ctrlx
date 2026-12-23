import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityModelTests {
    private let catalog = """
    gemini-4-neon-high\tGemini 4 Neon (High)
    gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)
    gemini-4-neon-medium\tGemini 4 Neon (Medium)
    gemini-4-neon-low\tGemini 4 Neon (Low)
    gemini-4-carbon-medium\tGemini 4 Carbon (Medium)
    gemini-4-carbon-high\tGemini 4 Carbon (High)
    gemini-4-carbon-low\tGemini 4 Carbon (Low)
    gemini-pro-orchestrator-neon\tOrchestrator (Neon)
    """

    @Test("Native variants become separate model and effort choices with stable model identities")
    func groups() throws {
        let models = try AntigravityPluginCore.parseModels(catalog)
        #expect(models.map(\.name) == ["Gemini 4 Neon", "Gemini 4 Carbon", "Orchestrator (Neon)"])
        #expect(models[0].id == "gemini-4-neon-low")
        #expect(models[0].efforts == ["low", "medium", "high", "xhigh"])
        #expect(models[0].defaultEffort == "high")
        #expect(models[1].efforts == ["low", "medium", "high"])
        #expect(models[1].defaultEffort == "medium")
        #expect(models[2].efforts.isEmpty && models[2].defaultEffort == nil)
        let reversed = try AntigravityPluginCore.parseModels(catalog.components(separatedBy: "\n").reversed().joined(separator: "\n"))
        #expect(Set(reversed.map(\.id)) == Set(models.map(\.id)))
    }

    @Test("Only documented effort suffixes shared by both ID and label are grouped")
    func unknownVariants() throws {
        let models = try AntigravityPluginCore.parseModels("other-id\tOther (High)\ncustom-turbo\tCustom (Turbo)\n")
        #expect(models.map(\.name) == ["Other (High)", "Custom (Turbo)"])
        #expect(models.allSatisfy { $0.efforts.isEmpty })
        #expect(throws: AgentModelError.self) {
            try AntigravityPluginCore.parseModels("same-high\tFirst (High)\nsame-low\tSecond (Low)\n")
        }
    }

    @Test("Native idle and working status lines identify the current model and effort", arguments: [
        "? for shortcuts                          Gemini 4 Neon · xhigh",
        "auto · Gemini 4 Neon · xhigh",
        "esc to cancel                   auto · Gemini 4 Neon · xhigh",
        "Gemini 4 Neon (XHigh)",
    ])
    func status(line: String) throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        #expect(core.modelSelection(lines: ["body", line, ""], models: models) == .init(model: "gemini-4-neon-low", effort: "xhigh"))
        #expect(core.modelSelection(lines: ["auto · Orchestrator (Neon)"], models: models) == .init(model: "gemini-pro-orchestrator-neon", effort: nil))
    }

    @Test("Body text, unsupported effort and native pickers cannot confirm a selection")
    func unconfirmed() throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        for lines in [
            ["Switch to Gemini 4 Neon (High)"],
            ["auto · Gemini 4 Neon · max"],
            ["auto · Gemini 4 Neon · high", "Unknown footer"],
            ["Switch Model", "Keyboard: ↑/↓ Navigate", "auto · Gemini 4 Neon · high"],
        ] {
            #expect(core.modelSelection(lines: lines, models: models) == nil)
        }
        #expect(core.modelSwitchIssue(lines: ["esc to cancel           auto · Gemini 4 Neon · high"], models: models) != nil)
        #expect(core.modelSwitchIssue(lines: ["? for shortcuts           Gemini 4 Neon · high"], models: models) == nil)
    }

    @Test("Changing model or effort submits a real catalog ID and verifies both fields", arguments: ["low", "medium", "high", "xhigh"])
    func change(effort: String) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        let commands = Commands()
        let terminal = AgentModelTerminal(read: { ["auto · Gemini 4 Neon · \(effort)"] }, submit: { await commands.append($0) }, send: { _ in Issue.record("No picker keystrokes are needed") })
        let target = AgentModelSelection(model: "gemini-4-neon-low", effort: effort)
        #expect(try await core.selectModel(target, models: models, terminal: terminal) == target)
        #expect(await commands.values == ["/model gemini-4-neon-\(effort)"])
    }

    @Test("Reloaded workflow variant IDs retain their native effort", arguments: [
        ("gemini-4-neon-high", "gemini-4-neon-low", "high"),
        ("gemini-4-neon-low", "gemini-4-neon-low", "low"),
        ("gemini-4-carbon-high", "gemini-4-carbon-low", "high"),
        ("gemini-4-carbon-medium", "gemini-4-carbon-low", "medium"),
    ])
    func legacyWorkflow(value: (String, String, String)) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        let node = AgentWorkflowNode(name: "Existing step", agentInstanceID: UUID(), modelSelection: .init(model: value.0, effort: nil))
        let loaded = try JSONDecoder().decode(AgentWorkflowNode.self, from: JSONEncoder().encode(node))
        let selection = try #require(loaded.modelSelection)
        #expect(selection.effort == nil)
        let commands = Commands()
        let name = value.0.contains("neon") ? "Gemini 4 Neon" : "Gemini 4 Carbon"
        let terminal = AgentModelTerminal(read: { await commands.footer(model: name) }, submit: { await commands.append($0) }, send: { _ in Issue.record("No picker keys expected") })
        #expect(try await core.selectModel(selection, models: models, terminal: terminal) == .init(model: value.1, effort: value.2))
        #expect(await commands.values == ["/model \(value.0)"])
        #expect(loaded.modelSelection == node.modelSelection)
    }

    @Test("An explicit effort overrides a legacy variant and fixed-effort models stay unchanged")
    func legacyExplicitEffort() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        let commands = Commands()
        let terminal = AgentModelTerminal(read: { ["auto · Gemini 4 Neon · xhigh"] }, submit: { await commands.append($0) }, send: { _ in })
        #expect(try await core.selectModel(.init(model: "gemini-4-neon-high", effort: "xhigh"), models: models, terminal: terminal) == .init(model: "gemini-4-neon-low", effort: "xhigh"))
        #expect(await commands.values == ["/model gemini-4-neon-xhigh"])
        let plain = AgentModelTerminal(read: { ["auto · Orchestrator (Neon)"] }, submit: { await commands.append($0) }, send: { _ in })
        let fixed = AgentModelSelection(model: "gemini-pro-orchestrator-neon", effort: nil)
        #expect(try await core.selectModel(fixed, models: models, terminal: plain) == fixed)
    }

    @Test("Unknown native variants are rejected without sending input", arguments: ["gemini-4-neon-max", "gemini-4-neon-higher", "other-high"])
    func unknownLegacyID(id: String) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        let terminal = AgentModelTerminal(read: { [] }, submit: { _ in Issue.record("Unknown ID must not submit") }, send: { _ in Issue.record("Unknown ID must not send keys") })
        await #expect(throws: AgentModelError.self) {
            try await core.selectModel(.init(model: id, effort: nil), models: models, terminal: terminal)
        }
    }

    @Test("Unsupported effort is rejected before sending input")
    func invalidEffort() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        let terminal = AgentModelTerminal(read: { [] }, submit: { _ in Issue.record("Invalid effort must not submit") }, send: { _ in Issue.record("Invalid effort must not send keys") })
        await #expect(throws: AgentModelError.self) {
            try await core.selectModel(.init(model: "gemini-4-carbon-low", effort: "xhigh"), models: models, terminal: terminal)
        }
    }

    @Test("A stale effort on the right model does not confirm the change")
    func waitsForEffort() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let models = try AntigravityPluginCore.parseModels(catalog)
        let commands = Commands()
        let terminal = AgentModelTerminal(read: { await commands.confirmation() }, submit: { await commands.append($0) }, send: { _ in })
        let target = AgentModelSelection(model: "gemini-4-neon-low", effort: "xhigh")
        #expect(try await core.selectModel(target, models: models, terminal: terminal) == target)
        #expect(await commands.reads == 2)
    }

    @Test("Launch model arguments resolve grouped variants and preserve runtime flags")
    func launchModelArguments() throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        #expect(core.supportsLaunchModelSelection)
        let base = LaunchCommand(
            command: "agy",
            args: ["--no-server", "--settings", "/tmp/settings.json", "--model", "gemini-4-carbon-low", "--effort", "low"]
        )
        let grouped = try core.applyingLaunchModel(.init(model: "gemini-4-neon-low", effort: "xhigh"), to: base)
        #expect(grouped.args == ["--no-server", "--settings", "/tmp/settings.json", "--model", "gemini-4-neon-xhigh"])
        #expect(!grouped.args.contains("--effort"))

        let standalone = try core.applyingLaunchModel(.init(model: "gemini-pro-orchestrator-neon", effort: nil), to: base)
        #expect(standalone.args == ["--no-server", "--settings", "/tmp/settings.json", "--model", "gemini-pro-orchestrator-neon"])
    }

    private actor Commands {
        var values: [String] = []
        var reads = 0
        func append(_ value: String) {
            values.append(value)
        }

        func confirmation() -> [String] {
            reads += 1
            return ["auto · Gemini 4 Neon · " + (reads == 1 ? "high" : "xhigh")]
        }

        func footer(model: String) -> [String] {
            let effort = values.last?.split(separator: "-").last.map(String.init) ?? "unknown"
            return ["auto · \(model) · \(effort)"]
        }
    }
}
