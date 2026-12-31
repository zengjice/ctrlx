import CodexPluginCore
import CryptoKit
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// Transport metadata is evidence only after the ingress peer passes the usual
/// process/conversation validation. The hook keeps this ID across socket retries.
public struct NativePermissionRequest: Sendable {
    public let receivedAt: Date
    public let id: String
    public let fingerprint: String
    public let bridgeProcessID: String
    public let bridgeRuntimeID: String
    public let toolID: String?
    public let toolFingerprint: String?

    package init?(_ frame: IngressFrame, peer: PluginIngressPeer?, receivedAt: Date = Date()) {
        guard
            frame.pluginID == "codex",
            frame.context["CTRLX_NATIVE_PERMISSION"] == "1",
            let id = frame.context["CTRLX_PERMISSION_REQUEST_ID"], let token = UUID(uuidString: id),
            let bridge = peer?.processes.first,
            let payload = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
            payload["hook_event_name"] as? String == "PermissionRequest",
            let canonical = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        self.receivedAt = receivedAt
        self.id = token.uuidString
        self.fingerprint = SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
        self.bridgeProcessID = String(bridge.processID)
        self.bridgeRuntimeID = bridge.runtimeID
        self.toolID = payload["tool_use_id"] as? String
        self.toolFingerprint = CodexPermissionFingerprint.tool(in: frame.payload)
    }
}
