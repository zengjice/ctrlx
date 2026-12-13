import CryptoKit
import Foundation

/// Codex PermissionRequest has no tool_use_id. Correlate a unique tool result
/// within its native turn without retaining command text in recovery storage.
public enum CodexPermissionFingerprint {
    public static func tool(in payload: Data) -> String? {
        guard
            let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
            let session = object["session_id"] as? String,
            let turn = object["turn_id"] as? String, !turn.isEmpty,
            let name = object["tool_name"] as? String,
            let rawInput = object["tool_input"] else { return nil }
        let input: Any
        if name == "Bash", let arguments = rawInput as? [String: Any], let command = arguments["command"] as? String {
            // PermissionRequest adds a human justification not present in PostToolUse.
            input = ["command": command]
        } else {
            input = rawInput
        }
        guard let data = try? JSONSerialization.data(withJSONObject: ["session": session, "turn": turn, "cwd": object["cwd"] as? String ?? "", "name": name, "input": input], options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
