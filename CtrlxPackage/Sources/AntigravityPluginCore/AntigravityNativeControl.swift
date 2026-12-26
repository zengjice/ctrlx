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
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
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
        guard timeout >= 0.5 else {
            return .notSent(reason: "The session rename timed out before sending.", fallbackEligible: false)
        }
        guard
            let updateURL = endpoint.url(method: "UpdateConversation"),
            let getURL = endpoint.url(method: "GetConversation") else {
            return .notSent(reason: "Invalid Antigravity loopback address.", fallbackEligible: true)
        }
        let totalTimeout = timeout
        let readbackTimeout = min(2.5, totalTimeout * 0.35)
        let rpcTimeout = max(0.5, totalTimeout - readbackTimeout)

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

        return await executeRename(
            request: request,
            beforeWrite: beforeWrite,
            makeTask: { request, completion in
                let dataTask = session.dataTask(with: request, completionHandler: completion)
                return PreparedHTTPWriteTask(
                    resume: { dataTask.resume() },
                    cancel: { dataTask.cancel() }
                )
            },
            confirmReadback: {
                await confirmTitle(
                    session: session,
                    getURL: getURL,
                    endpoint: endpoint,
                    conversationID: conversationID,
                    expectedTitle: title,
                    timeout: max(0.25, AgentControlLiveCheck.remainingSeconds(fallbackTimeout: readbackTimeout))
                )
            },
            title: title
        )
    })

    /// Prepared, suspended HTTP write handle whose `resume` is invoked
    /// synchronously inside `beforeWrite` so authorization cannot be revoked
    /// between passing the gate and starting network transmission.
    public struct PreparedHTTPWriteTask: Sendable {
        public let resume: @Sendable () -> Void
        public let cancel: @Sendable () -> Void

        public init(resume: @escaping @Sendable () -> Void, cancel: @escaping @Sendable () -> Void) {
            self.resume = resume
            self.cancel = cancel
        }
    }

    public static func executeRename(
        request: URLRequest,
        beforeWrite: @escaping AgentControlBeforeWrite,
        makeTask: @escaping @Sendable (URLRequest, @escaping @Sendable (Data?, URLResponse?, Error?) -> Void) -> PreparedHTTPWriteTask,
        confirmReadback: @escaping @Sendable () async -> Bool,
        title: String
    ) async -> AgentControlWriteOutcome<String> {
        let launched = OSAllocatedUnfairLock(initialState: false)
        let deadlineTimer = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        defer { deadlineTimer.withLock { $0?.cancel()
            $0 = nil
        } }
        do {
            let (_, response) = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
                let gate = OSAllocatedUnfairLock<CheckedContinuation<(Data, URLResponse), Error>?>(initialState: continuation)
                let resumeOnce: @Sendable (Result<(Data, URLResponse), Error>) -> Void = { result in
                    deadlineTimer.withLock { $0?.cancel()
                        $0 = nil
                    }
                    let pending = gate.withLock { current -> CheckedContinuation<(Data, URLResponse), Error>? in
                        let taken = current
                        current = nil
                        return taken
                    }
                    guard let pending else { return }
                    switch result {
                    case let .success(value):
                        pending.resume(returning: value)
                    case let .failure(error):
                        pending.resume(throwing: error)
                    }
                }
                let prepared = makeTask(request) { data, response, error in
                    if let error {
                        resumeOnce(.failure(error))
                    } else if let data, let response {
                        resumeOnce(.success((data, response)))
                    } else {
                        resumeOnce(.failure(URLError(.badServerResponse)))
                    }
                }
                Task { @MainActor in
                    do {
                        try await AgentControlLiveCheck.verifyBeforeWrite?()
                        let remaining = AgentControlLiveCheck.remainingSeconds(fallbackTimeout: request.timeoutInterval)
                        if AgentControlLiveCheck.deadline != nil, remaining < 0.5 {
                            throw AgentControlDeferredError("The session rename timed out before sending.")
                        }
                        try beforeWrite {
                            prepared.resume()
                            launched.withLock { $0 = true }
                        }
                        if AgentControlLiveCheck.deadline != nil {
                            let rpcBudget = max(0.25, remaining - min(2.0, remaining * 0.35))
                            let timer = Task {
                                try? await Task.sleep(for: .seconds(rpcBudget))
                                guard !Task.isCancelled else { return }
                                prepared.cancel()
                            }
                            let shouldCancel = gate.withLock { $0 == nil }
                            if shouldCancel {
                                timer.cancel()
                            } else {
                                deadlineTimer.withLock { $0 = timer }
                            }
                        }
                    } catch {
                        if !launched.withLock({ $0 }) {
                            prepared.cancel()
                        }
                        resumeOnce(.failure(error))
                    }
                }
            }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                if (400...499).contains(http.statusCode) {
                    return .rejected(reason: "Antigravity rejected the session rename (HTTP \(http.statusCode)).")
                }
                if await confirmReadback() {
                    return .applied(title)
                }
                return .uncertain(reason: "Antigravity returned HTTP \(http.statusCode) while renaming the session.")
            }
            if await confirmReadback() {
                return .applied(title)
            }
            return .uncertain(reason: "Antigravity did not confirm the updated conversation title.")
        } catch let deferred as AgentControlDeferredError where !launched.withLock({ $0 }) {
            return .deferred(reason: deferred.message, canRetry: true)
        } catch {
            if launched.withLock({ $0 }) {
                if await confirmReadback() {
                    return .applied(title)
                }
                return .uncertain(reason: "Antigravity did not confirm the session rename before timing out.")
            }
            return .notSent(reason: error.localizedDescription, fallbackEligible: false)
        }
    }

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

private struct AntigravityLaunchVerificationError: Error, LocalizedError {
    let message: String

    var errorDescription: String? {
        message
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
        let endpoint: AntigravityLSEndpoint
        let discoveredRoot: String?
        if
            let hookEndpoint = resolvedLSEndpoint(
                paneID: context.paneID,
                processID: context.processID,
                runtimeID: context.runtimeID,
                conversationID: conversationID
            ) {
            endpoint = hookEndpoint
            discoveredRoot = nil
        } else {
            guard let host else {
                return .notSent(reason: "Antigravity ConversationService endpoint is unavailable for this process instance.", fallbackEligible: true)
            }
            let origin = PluginEventOrigin(
                pluginID: Self.pluginID,
                paneID: context.paneID,
                workspacePane: context.workspacePane,
                conversationID: conversationID,
                processID: context.processID,
                runtimeID: context.runtimeID
            )
            guard
                let invocation = await host.processInvocation(matching: origin),
                let root = Self.verifiedConfigurationRoot(from: invocation) else {
                return .notSent(reason: "Antigravity ConversationService endpoint is unavailable for this process instance.", fallbackEligible: true)
            }
            @Dependency(AntigravityLSEndpointDiscoveryClient.self) var discovery
            switch await discovery.discover(context.processID, context.runtimeID, conversationID, root) {
            case let .found(discovered):
                endpoint = discovered
                discoveredRoot = root
            case let .conversationMismatch(reason):
                return .notSent(reason: reason, fallbackEligible: false)
            case let .unavailable(reason):
                return .notSent(reason: reason, fallbackEligible: true)
            }
        }
        let timeoutSeconds: TimeInterval = {
            guard let duration = context.timeout else { return 7.0 }
            let components = duration.components
            return max(0, Double(components.seconds) + Double(components.attoseconds) / 1E18)
        }()
        guard timeoutSeconds >= 0.5 else {
            return .notSent(reason: "The session rename timed out before sending.", fallbackEligible: false)
        }
        @Dependency(AntigravityConversationClient.self) var client
        let guardedBeforeWrite: AgentControlBeforeWrite
        if let discoveredRoot {
            @Dependency(AntigravityLSEndpointDiscoveryClient.self) var discovery
            let verifyAtLaunch = discovery.verifyAtLaunch
            let processID = context.processID
            let runtimeID = context.runtimeID
            guardedBeforeWrite = { launch in
                try beforeWrite {
                    guard verifyAtLaunch(processID, runtimeID, conversationID, discoveredRoot, endpoint) else {
                        throw AntigravityLaunchVerificationError(message: "The active Antigravity conversation or process changed before syncing.")
                    }
                    try launch()
                }
            }
        } else {
            guardedBeforeWrite = beforeWrite
        }
        return await client.rename(endpoint, conversationID, title, timeoutSeconds, guardedBeforeWrite)
    }
}
