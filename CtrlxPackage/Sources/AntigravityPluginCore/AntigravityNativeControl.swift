import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation
import os

/// Memory-only loopback endpoint for Antigravity's ConversationService.
/// Never persisted to disk, logged, or serialized to Viewers.
public struct AntigravityLSEndpoint: Sendable, Equatable {
    public let address: String
    public let csrfToken: String

    public init?(address: String, csrfToken: String) {
        let trimmedAddr = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = csrfToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAddr.isEmpty, !trimmedToken.isEmpty else { return nil }
        guard Self.isLoopbackAddress(trimmedAddr) else { return nil }
        self.address = trimmedAddr
        self.csrfToken = trimmedToken
    }

    static func isLoopbackAddress(_ address: String) -> Bool {
        guard
            let components = URLComponents(string: "http://\(address)"),
            let host = components.host?.lowercased(),
            let port = components.port, (1...65_535).contains(port),
            components.path.isEmpty, components.query == nil, components.fragment == nil else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    func url(method: String) -> URL? {
        URL(string: "http://\(address)/product.v1.ConversationService/\(method)")
    }
}

private struct AntigravityConversationEnvelope: Decodable {
    struct Annotations: Decodable {
        let title: String?
    }

    struct Conversation: Decodable {
        let id: String?
        let annotations: Annotations?
    }

    let id: String?
    let annotations: Annotations?
    let conversation: Conversation?

    var resolvedTitle: String? {
        annotations?.title ?? conversation?.annotations?.title
    }
}

@DependencyClient
public struct AntigravityConversationClient: Sendable {
    public var rename: @Sendable (
        _ endpoint: AntigravityLSEndpoint,
        _ conversationID: String,
        _ title: String,
        _ timeout: TimeInterval,
        _ beforeWrite: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<String> = { _, _, _, _, _ in
        .unsupported(reason: "Antigravity ConversationService client is not configured.")
    }
}

extension AntigravityConversationClient: DependencyKey {
    public static let liveValue = Self(rename: { endpoint, conversationID, title, timeout, beforeWrite in
        guard
            let updateURL = endpoint.url(method: "UpdateConversation"),
            let getURL = endpoint.url(method: "GetConversation") else {
            return .notSent(reason: "Invalid Antigravity loopback address.", fallbackEligible: true)
        }
        let totalTimeout = max(2.0, timeout)
        let readbackTimeout = min(2.5, totalTimeout * 0.35)
        let rpcTimeout = max(1.0, totalTimeout - readbackTimeout)

        let body: Data
        do {
            body = try JSONSerialization.data(withJSONObject: [
                "conversationId": conversationID,
                "annotations": ["title": title],
            ])
        } catch {
            return .notSent(reason: "Could not encode Antigravity rename payload.", fallbackEligible: false)
        }

        var request = URLRequest(url: updateURL, timeoutInterval: rpcTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(endpoint.csrfToken, forHTTPHeaderField: "x-antigravity-csrf-token")
        request.httpBody = body

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = rpcTimeout
        config.timeoutIntervalForResource = totalTimeout
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let launched = OSAllocatedUnfairLock(initialState: false)
        var task: URLSessionDataTask?
        do {
            try await MainActor.run {
                try beforeWrite {
                    launched.withLock { $0 = true }
                }
            }
        } catch {
            return .notSent(reason: error.localizedDescription, fallbackEligible: false)
        }

        do {
            let (_, response) = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
                let dataTask = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, let response {
                        continuation.resume(returning: (data, response))
                    } else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                    }
                }
                task = dataTask
                dataTask.resume()
            }
            _ = task
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                if (400...499).contains(http.statusCode) {
                    return .rejected(reason: "Antigravity rejected the session rename (HTTP \(http.statusCode)).")
                }
                if await confirmTitle(session: session, getURL: getURL, endpoint: endpoint, conversationID: conversationID, expectedTitle: title, timeout: readbackTimeout) {
                    return .applied(title)
                }
                return .uncertain(reason: "Antigravity returned HTTP \(http.statusCode) while renaming the session.")
            }
            if await confirmTitle(session: session, getURL: getURL, endpoint: endpoint, conversationID: conversationID, expectedTitle: title, timeout: readbackTimeout) {
                return .applied(title)
            }
            return .uncertain(reason: "Antigravity did not confirm the updated conversation title.")
        } catch {
            if launched.withLock({ $0 }) {
                if await confirmTitle(session: session, getURL: getURL, endpoint: endpoint, conversationID: conversationID, expectedTitle: title, timeout: readbackTimeout) {
                    return .applied(title)
                }
                return .uncertain(reason: "Antigravity did not confirm the session rename before timing out.")
            }
            return .notSent(reason: error.localizedDescription, fallbackEligible: false)
        }
    })

    public static let testValue = Self(rename: { _, _, _, _, _ in
        .unsupported(reason: "Antigravity ConversationService client is not configured.")
    })

    private static func confirmTitle(
        session: URLSession,
        getURL: URL,
        endpoint: AntigravityLSEndpoint,
        conversationID: String,
        expectedTitle: String,
        timeout: TimeInterval
    ) async -> Bool {
        guard let body = try? JSONSerialization.data(withJSONObject: ["conversationId": conversationID]) else {
            return false
        }
        var request = URLRequest(url: getURL, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(endpoint.csrfToken, forHTTPHeaderField: "x-antigravity-csrf-token")
        request.httpBody = body
        guard
            let (data, response) = try? await session.data(for: request),
            let http = response as? HTTPURLResponse,
            (200...299).contains(http.statusCode),
            let envelope = try? JSONDecoder().decode(AntigravityConversationEnvelope.self, from: data) else {
            return false
        }
        return envelope.resolvedTitle == expectedTitle
    }
}

public extension AntigravityPluginCore {
    func renameSessionNative(
        _ title: String,
        context: AgentSessionControlContext,
        beforeWrite: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<String> {
        guard case let .verified(conversationID) = context.identityState, UUID(uuidString: conversationID) != nil else {
            return .notSent(reason: "The active Antigravity conversation could not be verified.", fallbackEligible: false)
        }
        guard let registered = lsEndpointsByPane[context.paneID], registered.conversationID == conversationID else {
            return .notSent(reason: "Antigravity ConversationService endpoint is unavailable for this pane.", fallbackEligible: true)
        }
        let timeoutSeconds: TimeInterval = {
            guard let duration = context.timeout else { return 7.0 }
            let components = duration.components
            return max(2.0, Double(components.seconds) + Double(components.attoseconds) / 1E18)
        }()
        @Dependency(AntigravityConversationClient.self) var client
        return await client.rename(registered.endpoint, conversationID, title, timeoutSeconds, beforeWrite)
    }
}
