import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import OpenCodePluginCore

struct OpenCodeNativeModelPickerTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CTRLX_OPENCODE_MODEL_SOCKET"] != nil))
    func nativePickerConfirmsExactNamesInEitherOrderAndKeepsVariants() async throws {
        try await withDependencies { $0.continuousClock = ContinuousClock() } operation: {
            try await verifyNativePicker()
        }
    }

    private func verifyNativePicker() async throws {
        let env = ProcessInfo.processInfo.environment
        let socket = try #require(env["CTRLX_OPENCODE_MODEL_SOCKET"])
        let executable = try #require(env["CTRLX_OPENCODE_MODEL_TMUX"])
        let process = ProcessRunner.liveValue
        @Sendable
        func tmux(_ args: [String]) async throws -> String {
            let result = try await process.run(executable, ["-S", socket] + args, nil, 10)
            #expect(result.isSuccess)
            return result.stdoutString
        }
        let terminal = AgentModelTerminal(read: {
            try await tmux(["capture-pane", "-p"]).components(separatedBy: "\n")
        }, submit: { command in
            _ = try await tmux(["set-buffer", "--", command])
            _ = try await tmux(["paste-buffer", "-p", "-r", "-d"])
            _ = try await tmux(["send-keys", "Enter"])
        }, send: { keys in
            for key in keys {
                if case let .text(text) = key {
                    _ = try await tmux(["send-keys", "-l", "--", text])
                } else {
                    _ = try await tmux(["send-keys", key.tmuxKeyName])
                }
            }
        }, readScreen: {
            let dimensions = try await tmux(["display-message", "-p", "#{pane_width} #{pane_height}"]).split(separator: " ")
            let width = try #require(dimensions.first.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
            let height = try #require(dimensions.last.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
            return try await .init(ansi: tmux(["capture-pane", "-p", "-e"]), width: width, height: height)
        })
        let models = [
            AgentModelOption(id: "fixture/test", name: "Fixture One", efforts: ["default", "high", "low"], defaultEffort: "default"),
            AgentModelOption(id: "fixture/test-plus", name: "Fixture One Plus", efforts: [], defaultEffort: nil),
            AgentModelOption(id: "fixture/other", name: "Fixture Two", efforts: [], defaultEffort: nil),
        ]
        let core = OpenCodePluginCore(sidecar: EchoPluginCore())
        let requested: [(String, String?)] = [("fixture/test", "high"), ("fixture/test-plus", nil), ("fixture/other", nil), ("fixture/test", "low")]
        for (model, effort) in requested {
            let result = try await core.selectModel(.init(model: model, effort: effort), models: models, terminal: terminal)
            #expect(result.model == model)
            #expect(result.effort == effort)
        }
    }
}
