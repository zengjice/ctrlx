import Foundation
import Testing
@testable import CodexPluginCore

struct CodexPermissionFingerprintTests {
    @Test("Native request and result match without a tool ID or the request-only justification")
    func nativeShell() throws {
        let permission = Data(#"{"hook_event_name":"PermissionRequest","session_id":"s","turn_id":"t","cwd":"/fixture","tool_name":"Bash","tool_input":{"command":"echo ok","description":"Native justification"}}"#.utf8)
        let completed = Data(#"{"hook_event_name":"PostToolUse","tool_name":"Bash","cwd":"/fixture","turn_id":"t","session_id":"s","tool_input":{"command":"echo ok"}}"#.utf8)
        let expected = try #require(CodexPermissionFingerprint.tool(in: permission))
        #expect(CodexPermissionFingerprint.tool(in: completed) == expected)
        for change in ["echo other", "/another", "another-turn"] {
            let raw = String(decoding: completed, as: UTF8.self)
                .replacingOccurrences(
                    of: change == "echo other" ? "echo ok" : change == "/another" ? "/fixture" : #""turn_id":"t""#,
                    with: change == "another-turn" ? #""turn_id":"another-turn""# : change
                )
            #expect(CodexPermissionFingerprint.tool(in: Data(raw.utf8)) != expected)
        }
    }
}
