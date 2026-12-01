import AntigravityPluginCore
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerFeature

struct AntigravityIntegrationTests {
    @Test
    func nativeFlatInputSurvivesMetadataFilteringAndLocatesOriginalDelivery() async throws {
        let line = Data(#"{"step_index":12,"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","created_at":"2026-12-01T09:27:26Z","content":"<USER_REQUEST>\nExact task\n</USER_REQUEST>\n<ADDITIONAL_METADATA>private</ADDITIONAL_METADATA>"}"#.utf8)
        var record = AgentWorkflowTranscriptRecord(turnMetadataOnly: true, retainSubmissionText: true)
        try record.append(line[...])
        var parser = AntigravityWorkflowTranscript(nativeTurnID: "step-12")
        #expect(try parser.submittedTurnID(in: record.finish()) == "step-12")
        #expect(try parser.submittedInput(in: record.finish()) == "Exact task")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try (line + Data([10])).write(to: file)
        let reader = try AgentWorkflowTranscriptFile(path: file.path, parser: parser)
        let proof = try #require(await reader.findSubmission(prompt: "Exact task", notBefore: Date(timeIntervalSince1970: 0), path: file.path))
        #expect(proof.turn.nativeTurnID == "step-12")
        #expect(proof.nativeStart?.timestamp == AgentTurnActivity.parseTimestamp("2026-12-01T09:27:26Z"))
    }

    @Test @MainActor
    func registryReservesBundledAntigravityIdentity() throws {
        let registry = PluginRegistry()
        let manifest = try #require(registry.manifests["antigravity"])
        #expect(manifest.processNames == ["agy"])
        #expect(manifest.displayName == "Antigravity CLI")
    }
}
