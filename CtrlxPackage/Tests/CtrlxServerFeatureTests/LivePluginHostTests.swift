#if os(macOS)
    import CtrlxCommon
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Dependencies
    import Foundation
    import Testing
    @testable import CtrlxServerFeature

    @MainActor
    @Suite("Live plugin process snapshots")
    struct LivePluginHostTests {
        @Test(
            "Live host preserves unavailable, confirmed empty, and live snapshots",
            arguments: ["tmux-failure", "ps-failure", "cancelled", "empty", "live"]
        )
        func snapshotAvailability(scenario: String) async {
            await withDependencies {
                $0[ProcessRunner.self].run = { @Sendable executable, arguments, _, _ in
                    if scenario == "cancelled" {
                        throw CancellationError()
                    }
                    if arguments.contains("list-panes") {
                        let separator = String(PaneInfo.fieldSeparator)
                        return ProcessResult(
                            exitCode: scenario == "tmux-failure" ? 1 : 0,
                            stdout: Data("%1\(separator)100\(separator)/tmp/project\n".utf8),
                            stderr: Data()
                        )
                    }
                    if executable == "/bin/ps" {
                        let rows = scenario == "live" ? "100 1 zsh\n101 100 codex\n" : "100 1 zsh\n"
                        return ProcessResult(
                            exitCode: scenario == "ps-failure" ? 1 : 0,
                            stdout: Data(rows.utf8),
                            stderr: Data()
                        )
                    }
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                let host: any PluginHost = LivePluginHost(
                    pluginID: "codex",
                    dispatcher: PluginEventDispatcher(),
                    logSink: PluginLogSink(logFileURL: FileManager.default.temporaryDirectory
                        .appendingPathComponent("ctrlx-host-test-\(UUID().uuidString).log")),
                    onAgentPanes: { pluginID in
                        #expect(pluginID == "codex")
                        let detected = await tmux.detectAgentPanesIfAvailable(
                            processNamesByPlugin: [pluginID: ["codex"]]
                        )
                        return detected.map { Array($0.keys) }
                    }
                )
                let snapshot = await host.agentPanesIfAvailable()
                switch scenario {
                case "live": #expect(snapshot == ["%1"])
                case "empty": #expect(snapshot == [])
                default: #expect(snapshot == nil)
                }
                // Existing sidecar listing keeps its array-shaped contract.
                #expect(await host.agentPanes() == (snapshot ?? []))
            }
        }

        private actor States {
            var count = 0
            func received() {
                count += 1
            }
        }

        @Test(arguments: ["current", "different-pane", "different-conversation", "different-plugin", "missing-peer"])
        func nativeObservationIsBoundToItsOrigin(change: String) async throws {
            let states = States()
            let origin = PluginEventOrigin(pluginID: "antigravity", paneID: "%1", workspacePane: .init(serverID: "s", sessionID: UUID(), windowID: UUID(), paneID: UUID()), conversationID: "conversation", processID: "101", runtimeID: "501:101:100:0")
            let peer = try #require(PluginIngressPeer.capture(peerPID: 101, userID: 501) { pid in
                .init(processID: pid, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            })
            let host = LivePluginHost(pluginID: "antigravity", dispatcher: PluginEventDispatcher(onState: { _, _, _, _, _, _ in await states.received() }), logSink: PluginLogSink(logFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-host-test-\(UUID()).log")), captureObservedPeer: { _ in change == "missing-peer" ? nil : peer })
            await host.emit(.init(pluginID: change == "different-plugin" ? "codex" : "antigravity", sessionID: change == "different-conversation" ? "new" : "conversation", state: .working, tmuxPane: change == "different-pane" ? "%2" : "%1"), origin: origin)
            #expect(await states.count == (change == "current" ? 1 : 0))
        }

        @Test("An unwired live host cannot provide lifecycle evidence")
        func unwiredHost() async {
            let host: any PluginHost = LivePluginHost(
                pluginID: "codex", dispatcher: PluginEventDispatcher(),
                logSink: PluginLogSink(logFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("ctrlx-host-test-\(UUID().uuidString).log"))
            )
            #expect(await host.agentPanesIfAvailable() == nil)
            #expect(await host.agentPanes() == [])
        }
    }
#endif
