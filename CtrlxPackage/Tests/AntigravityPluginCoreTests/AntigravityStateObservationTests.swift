import ConcurrencyExtras
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

private actor StateObservationHost: PluginHost {
    let conversation = UUID().uuidString
    let pane = WorkspacePaneIdentity(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID())
    var changedRuntime = false
    var origins = 0
    var events: [PluginEvent] = []
    let replaceDuringSnapshot: Bool
    let lines: [String]

    init(replaceDuringSnapshot: Bool, lines: [String] = ["Working on the private fixture"]) {
        self.replaceDuringSnapshot = replaceDuringSnapshot
        self.lines = lines
    }

    func eventOrigin(paneID: String) -> PluginEventOrigin? {
        origins += 1
        return .init(pluginID: "antigravity", paneID: paneID, workspacePane: pane, conversationID: conversation, processID: "123", runtimeID: changedRuntime ? "new" : "old")
    }

    func processInvocation(matching _: PluginEventOrigin) -> AgentResumeInvocation? {
        .init(executable: "/fixture/agy", arguments: ["--conversation", conversation])
    }

    func terminalSnapshot(paneID _: String) -> [String]? {
        if replaceDuringSnapshot {
            changedRuntime = true
        }
        return lines
    }

    func agentPanesIfAvailable() -> [String]? {
        ["%1"]
    }

    func emit(_ event: PluginEvent) {
        events.append(event)
    }

    func setProjects(_: [AgentProject]) { }
    func sendText(sessionID _: String, _: String) { }
    func sendKeys(sessionID _: String, _: [PluginTmuxKey]) { }
    func log(_: LogLine) { }
}

private extension AntigravityPluginCore {
    func startObservationFixture(_ host: any PluginHost) {
        self.host = host
        startNativeStateObservation()
    }

    func setObservationPermission(_ visible: Bool) {
        nativeForms["%1"] = visible ? .init(requestID: "request", conversationID: "conversation", sequence: 1, callID: "call", nativeTool: "run_command", permission: true, questions: .init(questions: [])) : nil
    }
}

struct AntigravityStateObservationTests {
    @Test(.timeLimit(.minutes(1)))
    func clearingAFormRestoresTheUnchangedNativeWorkingRevision() async throws {
        try await withDependencies {
            $0[AntigravityNativeStateClient.self].workingRevision = { _, _ in "4:fixture-time" }
        } operation: {
            let core = AntigravityPluginCore(sidecar: MockSidecarForObservation())
            let host = StateObservationHost(replaceDuringSnapshot: false)
            await core.startObservationFixture(host)
            for _ in 0..<100 {
                if await !host.events.isEmpty {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await host.events.count == 1)
            await core.setObservationPermission(true)
            try await Task.sleep(for: .milliseconds(600))
            #expect(await host.events.count == 1)
            await core.setObservationPermission(false)
            for _ in 0..<100 {
                if await host.events.count == 2 {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await host.events.count == 2)
            #expect(await host.events.last?.state == .working)
            await core.shutdown()
        }
    }

    @Test(arguments: ["idle", "working", "replaced", "changed", "unavailable", "form"])
    func idleReconciliationRequiresTheSameProcessAndNativeRevision(kind: String) async throws {
        let reads = LockIsolated(0)
        try await withDependencies {
            $0[AntigravityNativeStateClient.self].workingRevision = { _, _ in kind == "working" ? "4:working" : nil }
            $0[AntigravityNativeStateClient.self].idleRevision = { _, _ in
                let count = reads.withValue { $0 += 1
                    return $0
                }
                if kind == "unavailable" {
                    return nil
                }
                return kind == "changed" && count > 1 ? "4:new" : "4:idle"
            }
        } operation: {
            let core = AntigravityPluginCore(sidecar: MockSidecarForObservation())
            let host = StateObservationHost(replaceDuringSnapshot: kind == "replaced", lines: kind == "form" ? ["Requesting permission for:"] : [">", "? for shortcuts"])
            await core.startObservationFixture(host)
            for _ in 0..<100 {
                let events = await host.events, origins = await host.origins
                if !events.isEmpty || origins >= 2 || reads.value >= 2 {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            await core.shutdown()
            let events = await host.events
            if kind == "idle" || kind == "working" {
                #expect(events.count == 1)
                let event = try #require(events.first)
                #expect(event.state == (kind == "working" ? .working : .idle))
                #expect(event.workflow == nil)
                #expect(event.nativeStateRevision == 4)
            } else {
                #expect(events.isEmpty)
            }
        }
    }

    @Test("Resume with missing SessionStart still reports a verified active turn")
    func lostStartHook() async throws {
        try await withDependencies {
            $0[AntigravityNativeStateClient.self].workingRevision = { _, _ in "4:fixture-time" }
        } operation: {
            let core = AntigravityPluginCore(sidecar: MockSidecarForObservation())
            let host = StateObservationHost(replaceDuringSnapshot: false)
            await core.startObservationFixture(host)
            for _ in 0..<100 {
                if await !host.events.isEmpty {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            await core.shutdown()
            let events = await host.events
            #expect(events.count == 1)
            #expect(events.first?.state == .working)
            #expect(events.first?.nativeStateRevision == 4)
            #expect(events.first?.workflow == nil)
        }
    }

    @Test("A replaced process during observation cannot receive the old process state")
    func replacementDuringRead() async throws {
        try await withDependencies {
            $0[AntigravityNativeStateClient.self].workingRevision = { _, _ in "4:fixture-time" }
        } operation: {
            let core = AntigravityPluginCore(sidecar: MockSidecarForObservation())
            let host = StateObservationHost(replaceDuringSnapshot: true)
            await core.startObservationFixture(host)
            for _ in 0..<100 {
                if await host.origins >= 2 {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            await core.shutdown()
            #expect(await host.origins >= 2)
            #expect(await host.events.isEmpty)
        }
    }
}

private actor MockSidecarForObservation: PluginCore {
    func initialize(_: PluginEnv, host _: any PluginHost) { }
    func handleIngress(_: IngressFrame) -> PluginEvent? {
        nil
    }

    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
    func refreshProjects() { }
    func commandForLaunch(projectPath _: String) -> LaunchCommand? {
        nil
    }

    func install(configRoot _: String?) -> InstallResult {
        .alreadyInstalled
    }

    func uninstall(configRoot _: String?) { }
    func installStatus(configRoot _: String?) -> PluginInstallStatus {
        .notInstalled
    }

    func applySettings(_: Data) -> SettingsResult {
        .applied
    }

    func shutdown() { }
}
