import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import OpenCodePluginCore

private struct OpenCodePickerCapture: Decodable {
    let ansi: String
    let width: Int
    let height: Int

    var screen: AgentModelTerminal.Screen {
        .init(ansi: ansi, width: width, height: height)
    }
}

private actor OpenCodePickerFixture {
    let first: AgentModelTerminal.Screen
    let exact: AgentModelTerminal.Screen
    var moved = false
    var entered = false

    init(first: AgentModelTerminal.Screen, exact: AgentModelTerminal.Screen) {
        self.first = first
        self.exact = exact
    }

    func screen() -> AgentModelTerminal.Screen {
        moved ? exact : first
    }

    func send(_ keys: [TmuxKey]) {
        for key in keys {
            switch key {
            case .down: moved = true
            case .enter:
                #expect(OpenCodePluginCore.selectedPickerOption(moved ? exact : first, title: "Select model", query: "Fixture One", choices: ["Fixture One", "Fixture One Plus"]) == "Fixture One")
                entered = true
            default: break
            }
        }
    }
}

struct OpenCodeModelPickerTests {
    private func capture() throws -> AgentModelTerminal.Screen {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let value = try JSONDecoder().decode(OpenCodePickerCapture.self, from: Data(contentsOf: root.appendingPathComponent("plugins/opencode/tests/fixtures/model-matches.json")))
        return value.screen
    }

    private func exact(_ original: AgentModelTerminal.Screen) -> AgentModelTerminal.Screen {
        let ansi = original.ansi.replacingOccurrences(of: "\u{1b}[38;5;232mFixture One Plus\u{1b}[0m", with: "\u{1b}[38;5;232mFixture One     \u{1b}[0m")
        let reordered = ansi.replacingOccurrences(of: "\u{1b}[38;5;255mFixture One\u{1b}[38;5;15m" + String(repeating: " ", count: 34), with: "\u{1b}[38;5;255mFixture One Plus\u{1b}[38;5;15m" + String(repeating: " ", count: 29))
        return .init(ansi: reordered, width: original.width, height: original.height)
    }

    @Test
    func queryAndUnselectedExactNameCannotProveTheHighlightedOption() throws {
        let screen = try capture()
        #expect(OpenCodePluginCore.selectedPickerOption(screen, title: "Select model", query: "Fixture One", choices: ["Fixture One", "Fixture One Plus"]) == "Fixture One Plus")
        #expect(OpenCodePluginCore.selectedPickerOption(exact(screen), title: "Select model", query: "Fixture One", choices: ["Fixture One", "Fixture One Plus"]) == "Fixture One")
        #expect(OpenCodePluginCore.selectedPickerOption(screen, title: "Select model", query: "Another search", choices: ["Fixture One", "Fixture One Plus"]) == nil)
        let plain = screen.ansi.replacingOccurrences(of: "\u{1b}\\[[0-9;:]*m", with: "", options: .regularExpression)
        #expect(OpenCodePluginCore.selectedPickerOption(.init(ansi: plain, width: screen.width, height: screen.height), title: "Select model", query: "Fixture One", choices: ["Fixture One", "Fixture One Plus"]) == nil)
    }

    @Test
    func favoriteDescriptionsDoNotBecomePartOfTheModelName() throws {
        let screen = try capture()
        let ansi = screen.ansi.replacingOccurrences(of: "Fixture One Plus\u{1b}[0m", with: "Fixture One Plus (Favorite)\u{1b}[0m")
        let favorite = AgentModelTerminal.Screen(ansi: ansi, width: screen.width, height: screen.height)
        #expect(OpenCodePluginCore.selectedPickerOption(favorite, title: "Select model", query: "Fixture One", choices: ["Fixture One", "Fixture One Plus"]) == "Fixture One Plus")
        #expect(OpenCodePluginCore.selectedPickerOption(favorite, title: "Select model", query: "Fixture One", choices: ["Fixture One", "Fixture One Plus", "Fixture One Plus (Favorite)"]) == nil)
    }

    @Test(arguments: [false, true])
    func EnterIsSentOnlyAfterTheExactOptionIsHighlighted(targetFirst: Bool) async throws {
        let original = try capture(), wanted = exact(original)
        let fixture = OpenCodePickerFixture(first: targetFirst ? wanted : original, exact: wanted)
        let terminal = AgentModelTerminal(read: { ["Select model"] }, submit: { _ in Issue.record("The picker is already open") }, send: { await fixture.send($0) }, readScreen: { await fixture.screen() })
        let core = OpenCodePluginCore(sidecar: EchoPluginCore())
        try await core.pick("Select model", value: "Fixture One", choices: ["Fixture One", "Fixture One Plus"], terminal: terminal)
        #expect(await fixture.entered)
        #expect(await fixture.moved == !targetFirst)
    }

    @Test
    func launchModelArgumentsApplyModelAndRejectUnsupportedEffort() throws {
        let core = OpenCodePluginCore(sidecar: EchoPluginCore())
        #expect(core.supportsLaunchModelSelection)
        let base = LaunchCommand(command: "opencode", args: ["--model", "old/model", "--port", "0"])
        let updated = try core.applyingLaunchModel(.init(model: "anthropic/claude-sonnet-4", effort: nil), to: base)
        #expect(updated.args == ["--port", "0", "--model", "anthropic/claude-sonnet-4"])
        let withDefaultEffort = try core.applyingLaunchModel(.init(model: "anthropic/claude-sonnet-4", effort: "default"), to: base)
        #expect(withDefaultEffort.args == ["--port", "0", "--model", "anthropic/claude-sonnet-4"])
        #expect(throws: AgentModelError.self) {
            try core.applyingLaunchModel(.init(model: "anthropic/claude-sonnet-4", effort: "high"), to: base)
        }
    }
}
