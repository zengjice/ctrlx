@testable import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentRuntimeCatalogTests {
    private func observation() -> AgentWorkflowObservation {
        .init(
            pluginID: "codex", processID: 101, processRuntimeID: "501:101:100:0",
            workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "", displayName: "Developer", workingDirectory: "/fixture",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
    }

    @Test
    func confirmedConversationIsSeededWithoutTrustingOldReadiness() async throws {
        let observed = observation()
        let catalog = AgentRuntimeCatalog(hostID: UUID(), scan: { _ in [observed] })
        let original = try #require(await catalog.snapshot(refresh: true).first)
        var confirmed = original
        confirmed.conversationID = "accepted-conversation"
        await catalog.seedConfirmedConversations([confirmed])
        let seeded = try #require(await catalog.snapshot().first)
        #expect(seeded.conversationID == confirmed.conversationID)
        #expect(seeded.id == original.id && seeded.matchesProcess(original))
        #expect(seeded.readiness == .unavailable)
        await #expect(throws: AgentWorkflowCatalogChanged.self) { try await catalog.snapshot(refresh: true) }
        #expect(try await catalog.snapshot() == [seeded], "A stale scan must not erase the confirmed identity")
    }

    @Test(arguments: ["conversation", "process", "runtime", "pane", "server", "plugin"])
    func seedingCannotReplaceAnotherConfirmedIdentity(change: String) async throws {
        var observed = observation()
        if change == "conversation" {
            observed.conversationID = "newer-conversation"
        }
        let initial = observed
        let catalog = AgentRuntimeCatalog(hostID: UUID(), scan: { _ in [initial] })
        let original = try #require(await catalog.snapshot(refresh: true).first)
        var stale = AgentWorkflowObservation(original)
        stale.conversationID = "old-conversation"
        switch change {
        case "process": stale.processID += 1
        case "runtime": stale.processRuntimeID = "another-runtime"
        case "pane": stale.workspacePane.paneID = UUID()
        case "server": stale.workspacePane.serverID = "another-server"
        case "plugin": stale.pluginID = "claude-code"
        default: break
        }
        await catalog.seedConfirmedConversations([stale.instance(hostID: original.hostID, id: original.id)])
        #expect(try await catalog.snapshot() == [original])
    }

    @Test("Round 4 #1: forceFresh waits for stale in-flight scan and starts a fresh scan while default refresh coalesces")
    func forceFreshWaitsForStaleScanAndStartsFreshScanWhileDefaultCoalesces() async throws {
        actor ScanGate {
            var directory = "/work/old"
            var scanCount = 0
            var firstScanSuspended = false
            var coalescedJoined = false
            var freshWaiting = false
            private var resumeFirstScan: CheckedContinuation<Void, Never>?
            private var waitFirstSuspended: CheckedContinuation<Void, Never>?
            private var waitCoalescedJoined: CheckedContinuation<Bool, Never>?
            private var waitFreshWaiting: CheckedContinuation<Bool, Never>?

            func setDirectory(_ path: String) {
                directory = path
            }

            func nextDirectory() async -> (count: Int, directory: String) {
                scanCount += 1
                let count = scanCount
                let captured = directory
                if count == 1 {
                    firstScanSuspended = true
                    waitFirstSuspended?.resume()
                    waitFirstSuspended = nil
                    await withCheckedContinuation { cont in
                        resumeFirstScan = cont
                    }
                }
                return (count, captured)
            }

            func waitUntilFirstSuspended() async {
                if firstScanSuspended { return }
                await withCheckedContinuation { cont in
                    waitFirstSuspended = cont
                }
            }

            func markCoalescedJoined() {
                coalescedJoined = true
                waitCoalescedJoined?.resume(returning: true)
                waitCoalescedJoined = nil
            }

            func timeoutCoalescedJoined() {
                waitCoalescedJoined?.resume(returning: false)
                waitCoalescedJoined = nil
            }

            func waitUntilCoalescedJoined(timeout: Duration = .seconds(5)) async -> Bool {
                if coalescedJoined { return true }
                let timer = Task {
                    try? await Task.sleep(for: timeout)
                    self.timeoutCoalescedJoined()
                }
                defer { timer.cancel() }
                return await withCheckedContinuation { cont in
                    if coalescedJoined {
                        cont.resume(returning: true)
                    } else {
                        waitCoalescedJoined = cont
                    }
                }
            }

            func markFreshWaiting() {
                freshWaiting = true
                waitFreshWaiting?.resume(returning: true)
                waitFreshWaiting = nil
            }

            func timeoutFreshWaiting() {
                waitFreshWaiting?.resume(returning: false)
                waitFreshWaiting = nil
            }

            func waitUntilFreshWaiting(timeout: Duration = .seconds(5)) async -> Bool {
                if freshWaiting { return true }
                let timer = Task {
                    try? await Task.sleep(for: timeout)
                    self.timeoutFreshWaiting()
                }
                defer { timer.cancel() }
                return await withCheckedContinuation { cont in
                    if freshWaiting {
                        cont.resume(returning: true)
                    } else {
                        waitFreshWaiting = cont
                    }
                }
            }

            func releaseFirstScan() {
                resumeFirstScan?.resume()
                resumeFirstScan = nil
            }
        }

        let gate = ScanGate()
        let baseObs = observation()
        let catalog = AgentRuntimeCatalog(hostID: UUID()) { _ in
            let (_, captured) = await gate.nextDirectory()
            var obs = baseObs
            obs.workingDirectory = captured
            return [obs]
        }
        await catalog.setOnCoalescingInFlightRefresh {
            Task { await gate.markCoalescedJoined() }
        }
        await catalog.setOnWaitingForStaleRefresh {
            Task { await gate.markFreshWaiting() }
        }

        // Start background scan 1 that captures "/work/old" and suspends mid-scan.
        let backgroundScan = Task { try await catalog.snapshot(refresh: true) }
        await gate.waitUntilFirstSuspended()

        // Peer switches directory while scan 1 is in flight.
        await gate.setDirectory("/work/new")

        // Preserved path: default refresh coalesces onto scan 1 and observes "/work/old".
        let coalescedScan = Task { try await catalog.snapshot(refresh: true) }
        // Force-fresh caller MUST NOT reuse scan 1; it waits for scan 1 to settle and runs scan 2.
        let freshScan = Task { try await catalog.snapshot(refresh: true, forceFresh: true) }

        let didCoalesce = await gate.waitUntilCoalescedJoined()
        let didWaitForStaleScan = await gate.waitUntilFreshWaiting()
        await gate.releaseFirstScan()
        await catalog.setOnCoalescingInFlightRefresh(nil)
        await catalog.setOnWaitingForStaleRefresh(nil)
        #expect(didCoalesce, "Expected default refresh to coalesce onto the in-flight scan before releasing scan 1")
        #expect(didWaitForStaleScan, "Expected forceFresh to wait on the in-flight stale scan before starting scan 2")

        let bgResult = try await backgroundScan.value
        let coalescedResult = try await coalescedScan.value
        let freshResult = try await freshScan.value

        #expect(bgResult.first?.workingDirectory == "/work/old")
        #expect(coalescedResult.first?.workingDirectory == "/work/old")
        #expect(freshResult.first?.workingDirectory == "/work/new")
        #expect(await gate.scanCount == 2)
    }
}
