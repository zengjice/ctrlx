import ConcurrencyExtras
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

struct TerminalFitNoopTests {
    @Test("Fit verifies live geometry again after another Viewer resizes the same window")
    func liveDimensions() async throws {
        struct State {
            var width = 80
            var height = 24
            var resizes = 0
            var reads = 0
        }
        let state = LockIsolated(State())
        try await withDependencies {
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("#{window_id}\t#{window_layout}") {
                    let value = state.withValue { value in value.reads += 1
                        return value
                    }
                    return .init(exitCode: 0, stdout: Data("@1\t\(value.width)x\(value.height),0,0,1\n".utf8), stderr: Data())
                }
                guard arguments.contains("list-panes") else { throw CancellationError() }
                if arguments.contains("resize-window") {
                    let width = try #require(arguments.firstIndex(of: "-x"))
                    let height = try #require(arguments.firstIndex(of: "-y"))
                    state.withValue {
                        $0.width = Int(arguments[width + 1]) ?? 0
                        $0.height = Int(arguments[height + 1]) ?? 0
                        $0.resizes += 1
                    }
                }
                let value = state.value
                return .init(exitCode: 0, stdout: Data("1:1\t%1\t\(value.width)\t\(value.height)\n".utf8), stderr: Data())
            }
        } operation: {
            let tmux = await TmuxService(tmuxPath: "/must/not/run")
            let executor = TmuxCommandExecutor(tmuxService: tmux)
            let request = CommandMessage(paneId: "@1", command: .resizeTmuxPane(.init(width: 80, height: 24, userInitiated: true)))
            let first = await executor.executeTerminal(request)
            #expect(first.response.success && !first.layoutChanged)
            state.withValue { $0.width = 120 }
            let afterOtherViewer = await executor.executeTerminal(request)
            #expect(afterOtherViewer.response.success && afterOtherViewer.layoutChanged)
            let repeated = await executor.executeTerminal(request)
            #expect(repeated.response.success && !repeated.layoutChanged)
            let taller = await executor.executeTerminal(.init(paneId: "@1", command: .resizeTmuxPane(.init(width: 80, height: 30, userInitiated: true))))
            #expect(taller.response.success && taller.layoutChanged)
            #expect(state.value.resizes == 2)
            #expect(state.value.reads == 4)
        }
    }
}
