import CtrlxServerCore
import CtrlxNetworking
import Foundation

package struct FeishuInbound: Codable, Sendable {
    package var messageId: String
    package var chatId: String
    package var chatType: String
    package var senderId: String
    package var senderType: String?
    package var createTime: Double
    package var text: String
    package var rawContentType: String
    package var hasResources: Bool
    package var replyToMessageId: String?
}

package struct FeishuCredentials: Codable, Sendable {
    package var appID: String
    package var appSecret: String
}

package struct FeishuBinding: Codable, Equatable, Sendable {
    package var generation = UUID()
    package var hostID: UUID
    package var appID: String
    package var ownerID: String
    package var chatID: String
    package var since: Date
}

package struct FeishuRequest: Codable, Sendable {
    package var sourceID: String
    package var senderID: String
    package var digest: String
    package var received: Date
    package var id = UUID()
    package var creationID: UUID?
    package var instance: AgentWorkflowInstance?
    package var rejected = false
    package var terminal = false
    package var cardID: String?
    package var deliveryUnknown = false
    package var revision = 0
    package var deliveredDigest: String?
    package var textOnly = false
    package var automaticDeliveryCancelled: Bool?
    package var nextAttemptAt: Date?
    package var deliveryFailures: Int?
    package var timingStartedAt: Date?
    package var lastProgressAt: Date?
    package var observedCompletionAt: Date?
}

package struct FeishuState: Codable, Sendable {
    package var enabled = false
    package var binding: FeishuBinding?
    package var requests: [FeishuRequest] = []
}

package struct FeishuCommand: Encodable, Sendable {
    package var version = 1
    package var type: String
    package var generation: UUID
    package var appID: String?
    package var appSecret: String?
    package var ownerID: String?
    package var chatID: String?
    package var replyTo: String?
    package var cardID: String?
    package var text: String?
    package var deliveryID: UUID?
    package var revision: Int?
    package var final: Bool?
    package var textOnly: Bool?
}

package struct FeishuEvent: Decodable, Sendable {
    package var version: Int
    package var type: String
    package var generation: UUID
    package var inbound: FeishuInbound?
    package var appID: String?
    package var appSecret: String?
    package var url: URL?
    package var expiresIn: Double?
    package var status: String?
    package var deliveryID: UUID?
    package var revision: Int?
    package var cardID: String?
    package var textOnly: Bool?
    package var deliveryKind: FeishuDeliveryKind?
    package var retryAfter: Double?
}

package enum FeishuDeliveryKind: String, Codable, Sendable {
    case cardUpdate
    case cardCreate
    case textCreate
}

package enum FeishuError: LocalizedError, Equatable {
    case unavailable
    case invalidState
    case transport
    case notWritten

    package var errorDescription: String? {
        switch self {
        case .unavailable: "The Feishu runtime is unavailable. Rebuild CtrlX with scripts/build-feishu-channel.sh."
        case .invalidState: "The Feishu binding changed. Reconnect from Settings."
        case .transport,
             .notWritten: "The Feishu connection failed. Check the app permissions and reconnect."
        }
    }
}

package actor FeishuStore {
    private let file: URL
    package init(file: URL) {
        self.file = file
    }

    package func load() throws -> FeishuState {
        guard FileManager.default.fileExists(atPath: file.path) else { return FeishuState() }
        return try JSONDecoder().decode(FeishuState.self, from: Data(contentsOf: file))
    }

    package func save(_ state: FeishuState) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(state).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
