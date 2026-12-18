import CtrlxNetworking
import Foundation

struct FeishuInbound: Codable, Sendable {
    var messageId: String
    var chatId: String
    var chatType: String
    var senderId: String
    var senderType: String?
    var createTime: Double
    var text: String
    var rawContentType: String
    var hasResources: Bool
    var replyToMessageId: String?
}

struct FeishuCredentials: Codable, Sendable {
    var appID: String
    var appSecret: String
}

struct FeishuBinding: Codable, Equatable, Sendable {
    var generation = UUID()
    var hostID: UUID
    var appID: String
    var ownerID: String
    var chatID: String
    var since: Date
}

struct FeishuRequest: Codable, Sendable {
    var sourceID: String
    var senderID: String
    var digest: String
    var received: Date
    var id = UUID()
    var creationID: UUID?
    var instance: AgentWorkflowInstance?
    var rejected = false
    var terminal = false
    var cardID: String?
    var deliveryUnknown = false
    var revision = 0
    var deliveredDigest: String?
    var textOnly = false
    var automaticDeliveryCancelled: Bool?
    var nextAttemptAt: Date?
    var deliveryFailures: Int?
    var timingStartedAt: Date?
    var lastProgressAt: Date?
    var observedCompletionAt: Date?
}

struct FeishuState: Codable, Sendable {
    var enabled = false
    var binding: FeishuBinding?
    var requests: [FeishuRequest] = []
}

struct FeishuCommand: Encodable, Sendable {
    var version = 1
    var type: String
    var generation: UUID
    var appID: String?
    var appSecret: String?
    var ownerID: String?
    var chatID: String?
    var replyTo: String?
    var cardID: String?
    var text: String?
    var deliveryID: UUID?
    var revision: Int?
    var final: Bool?
    var textOnly: Bool?
}

struct FeishuEvent: Decodable, Sendable {
    var version: Int
    var type: String
    var generation: UUID
    var inbound: FeishuInbound?
    var appID: String?
    var appSecret: String?
    var url: URL?
    var expiresIn: Double?
    var status: String?
    var deliveryID: UUID?
    var revision: Int?
    var cardID: String?
    var textOnly: Bool?
    var deliveryKind: FeishuDeliveryKind?
    var retryAfter: Double?
}

enum FeishuDeliveryKind: String, Codable, Sendable {
    case cardUpdate
    case cardCreate
    case textCreate
}

enum FeishuError: LocalizedError, Equatable {
    case unavailable
    case invalidState
    case transport
    case notWritten

    var errorDescription: String? {
        switch self {
        case .unavailable: "The Feishu runtime is unavailable. Rebuild CtrlX with scripts/build-feishu-channel.sh."
        case .invalidState: "The Feishu binding changed. Reconnect from Settings."
        case .transport,
             .notWritten: "The Feishu connection failed. Check the app permissions and reconnect."
        }
    }
}

actor FeishuStore {
    private let file: URL
    init(file: URL) {
        self.file = file
    }

    func load() throws -> FeishuState {
        guard FileManager.default.fileExists(atPath: file.path) else { return FeishuState() }
        return try JSONDecoder().decode(FeishuState.self, from: Data(contentsOf: file))
    }

    func save(_ state: FeishuState) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(state).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
