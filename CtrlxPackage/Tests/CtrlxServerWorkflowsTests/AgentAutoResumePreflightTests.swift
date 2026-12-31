import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentAutoResumePreflightTests {
    @Test("Preflight keeps drafts and dialogs and preserves the specific input issue", arguments: ["ready", "draft", "question", "busy", "unavailable", "identity", "capability", "human-input"])
    func rejectsOnlyBeforeExit(mode: String) async throws {
        let f = try await AgentInteractionTestSupport()
        _ = try f.create(UUID(), pluginID: "codex", title: "Orbie", directory: f.root.path)
        let original = try #require(try await f.catalog.snapshot(refresh: true).first)
        let claim = f.gate.claim(paneID: original.paneID)
        var validations = 0
        do {
            try await AgentMessageAutoResume.validateBeforeRestart(original, timeout: .zero, validate: {
                validations += 1
                try f.gate.validate(claim)
            }, inspect: {
                var live = original
                switch mode {
                case "draft": live.readiness = .draft
                case "question": live.readiness = .awaitingHuman
                case "busy": live.readiness = .busy
                case "unavailable":
                    live.readiness = .unavailable
                    live.inputIssue = "The cursor is not at the start of the Agent input."
                case "identity": live.conversationID = "replacement"
                case "capability": live.capabilityIssue = "The current CLI cannot be verified."
                case "human-input": try await f.gate.human(paneID: original.paneID) { }
                default: break
                }
                return live
            })
            #expect(mode == "ready")
            #expect(validations == 2)
        } catch let failure as AgentMessageAutoResume.PreflightFailure {
            #expect(mode != "ready")
            let expected = switch mode {
            case "draft": "unsent terminal input"
            case "question": "answer or approval"
            case "busy": "still working"
            case "unavailable": "cursor is not at the start"
            case "identity": "process or conversation changed"
            case "capability": "CLI cannot be verified"
            default: "Terminal input changed"
            }
            #expect(failure.reason.contains(expected))
        }
        #expect(f.writes.isEmpty)
        try await f.cleanup()
    }

    @Test("Preflight retries a transient inspection failure before accepting the empty composer")
    func inspectionRace() async throws {
        let f = try await AgentInteractionTestSupport()
        _ = try f.create(UUID(), pluginID: "codex", title: "Orbie", directory: f.root.path)
        let original = try #require(try await f.catalog.snapshot(refresh: true).first)
        var inspections = 0
        try await AgentMessageAutoResume.validateBeforeRestart(original, timeout: .seconds(2), validate: { }, inspect: {
            inspections += 1
            if inspections == 1 {
                throw AgentWorkflowInspectionUnavailable()
            }
            return original
        })
        #expect(inspections == 2)
        try await f.cleanup()
    }
}
