import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityNativeModelTests {
    @Test("Native agy changes models and efforts without submitting a task", .enabled(if: ProcessInfo.processInfo.environment["CTRLX_AGY_MODEL_PROBE"] != nil))
    func switches() async throws {
        try await withDependencies {
            $0[ProcessRunner.self] = .liveValue
            $0.continuousClock = ContinuousClock()
        } operation: { try await runNative() }
    }

    private func runNative() async throws {
        struct Fixture: Decodable { let root, socket, executable, tmux: String }
        let path = try #require(ProcessInfo.processInfo.environment["CTRLX_AGY_MODEL_PROBE"])
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let root = URL(fileURLWithPath: fixture.root).resolvingSymlinksInPath()
        let socket = URL(fileURLWithPath: fixture.socket).resolvingSymlinksInPath()
        try #require(root.lastPathComponent.hasPrefix("cx-agy-model-"))
        try #require(socket.deletingLastPathComponent() == root && socket.lastPathComponent == "tmux.sock")
        try #require(String(contentsOf: root.appendingPathComponent(".ctrlx-model-fixture"), encoding: .utf8) == "fixture-only")
        let runner = ProcessRunner.liveValue
        let before = try await runner.run(fixture.tmux, ["-S", socket.path, "display-message", "-p", "-t", "probe:0", "#{pane_current_path}"], nil, 5)
        let directory = URL(fileURLWithPath: before.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)).resolvingSymlinksInPath()
        try #require(directory == root)
        let provider = AntigravityPluginCore(sidecar: EchoPluginCore())
        let environment = ["HOME": root.path, "ANTIGRAVITY_GEMINI_DIR": root.appendingPathComponent(".gemini").path, "GEMINI_API_KEY": "fixture-only", "HTTPS_PROXY": "http://127.0.0.1:9"]
        let version = try await runner.runWithExactEnvironment(fixture.executable, ["--version"], environment, 5, 1_024, nil)
        try #require(version.isSuccess)
        let context = AgentModelContext(invocation: .init(executable: fixture.executable, arguments: [], version: version.stdoutString), environment: environment, directory: root.path)
        #expect(provider.modelRuntimeIssue(context) == nil)
        let models = try await provider.modelOptions(context)
        let terminal = AgentModelTerminal(read: {
            let capture = try await runner.run(fixture.tmux, ["-S", socket.path, "capture-pane", "-p", "-t", "probe:0"], nil, 5)
            return capture.stdoutString.components(separatedBy: "\n")
        }, submit: { command in
            let bytes = try AgentModelTerminal.commandBytes(command)
            let sent = try await runner.run(fixture.tmux, ["-S", socket.path, "send-keys", "-t", "probe:0", "-H"] + bytes.map { String(format: "%02x", $0) }, nil, 5)
            #expect(sent.isSuccess)
        }, send: { _ in Issue.record("No picker keys expected") })
        let adjustable = try #require(models.first { $0.efforts.count >= 2 })
        let firstEffort = try #require(adjustable.efforts.first)
        try #require(adjustable.id.hasSuffix("-" + firstEffort))
        let prefix = String(adjustable.id.dropLast(firstEffort.count))
        for effort in adjustable.efforts.reversed() {
            let legacy = AgentModelSelection(model: prefix + effort, effort: nil)
            #expect(try await provider.selectModel(legacy, models: models, terminal: terminal) == .init(model: adjustable.id, effort: effort))
        }
        for effort in adjustable.efforts {
            let target = AgentModelSelection(model: adjustable.id, effort: effort)
            #expect(try await provider.selectModel(target, models: models, terminal: terminal) == target)
        }
        let other = try #require(models.first { $0.id != adjustable.id })
        let target = AgentModelSelection(model: other.id, effort: other.defaultEffort ?? other.efforts.first)
        #expect(try await provider.selectModel(target, models: models, terminal: terminal) == target)
    }
}
