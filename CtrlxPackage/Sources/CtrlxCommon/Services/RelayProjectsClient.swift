import CtrlxNetworking
import Dependencies
import DependenciesMacros
import Foundation

/// Authentication context identifying which Relay server and stored credential
/// (`account`, `host`, or `viewer`) should sign `/api/projects` requests.
public struct RelayProjectsAuthContext: Codable, Equatable, Hashable, Sendable {
    public let server: String
    public let pairID: String?
    public let role: String?
    public let expectedAccountID: String?

    public init(
        server: String,
        pairID: String? = nil,
        role: String? = nil,
        expectedAccountID: String? = nil
    ) {
        self.server = server
        self.pairID = pairID
        self.role = role
        self.expectedAccountID = expectedAccountID
    }

    public func withExpectedAccountID(_ accountID: String?) -> RelayProjectsAuthContext {
        RelayProjectsAuthContext(
            server: server,
            pairID: pairID,
            role: role,
            expectedAccountID: accountID
        )
    }
}

@DependencyClient
public struct RelayProjectsClient: Sendable {
    public var list: @Sendable (_ auth: RelayProjectsAuthContext) async throws -> WorkspaceProjectsSnapshot
    public var create: @Sendable (_ request: CreateWorkspaceProjectRequest, _ auth: RelayProjectsAuthContext) async throws -> WorkspaceProjectsResponse
    public var update: @Sendable (_ id: UUID, _ request: UpdateWorkspaceProjectRequest, _ auth: RelayProjectsAuthContext) async throws -> WorkspaceProjectsResponse
    public var delete: @Sendable (_ id: UUID, _ expectedRevision: Int?, _ auth: RelayProjectsAuthContext) async throws -> WorkspaceProjectsResponse
    public var assignMember: @Sendable (_ request: AssignWorkspaceProjectMemberRequest, _ auth: RelayProjectsAuthContext) async throws -> WorkspaceProjectsResponse
    public var reorder: @Sendable (_ request: ReorderWorkspaceProjectsRequest, _ auth: RelayProjectsAuthContext) async throws -> WorkspaceProjectsResponse
}

extension RelayProjectsClient: DependencyKey {
    public static var liveValue: RelayProjectsClient {
        @Dependency(RelayCredentials.self) var credentials
        return RelayProjectsClient(
            list: { auth in
                let response = try await send(
                    method: "GET",
                    path: "/api/projects",
                    queryItems: nil,
                    body: Optional<Data>.none,
                    auth: auth,
                    credentials: credentials
                )
                return response.snapshot
            },
            create: { request, auth in
                try await send(
                    method: "POST",
                    path: "/api/projects",
                    queryItems: nil,
                    body: encodeJSON(request),
                    auth: auth,
                    credentials: credentials
                )
            },
            update: { id, request, auth in
                try await send(
                    method: "PATCH",
                    path: "/api/projects/\(id.uuidString)",
                    queryItems: nil,
                    body: encodeJSON(request),
                    auth: auth,
                    credentials: credentials
                )
            },
            delete: { id, expectedRevision, auth in
                let query = expectedRevision.map { [URLQueryItem(name: "expectedRevision", value: String($0))] }
                return try await send(
                    method: "DELETE",
                    path: "/api/projects/\(id.uuidString)",
                    queryItems: query,
                    body: Optional<Data>.none,
                    auth: auth,
                    credentials: credentials
                )
            },
            assignMember: { request, auth in
                try await send(
                    method: "POST",
                    path: "/api/projects/members/assign",
                    queryItems: nil,
                    body: encodeJSON(request),
                    auth: auth,
                    credentials: credentials
                )
            },
            reorder: { request, auth in
                try await send(
                    method: "POST",
                    path: "/api/projects/reorder",
                    queryItems: nil,
                    body: encodeJSON(request),
                    auth: auth,
                    credentials: credentials
                )
            }
        )
    }

    private static func encodeJSON(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    public static let expectedAccountHeaderName = "X-CtrlX-Expected-Account"

    private static func send(
        method: String,
        path: String,
        queryItems: [URLQueryItem]?,
        body: Data?,
        auth: RelayProjectsAuthContext,
        credentials: RelayCredentials
    ) async throws -> WorkspaceProjectsResponse {
        _ = try RelayCredentials.storageKey(server: auth.server, pairID: auth.pairID, role: auth.role)
        guard var components = URLComponents(string: auth.server.httpURL) else {
            throw WorkspaceProjectError(code: .invalidInput, message: "Invalid Relay server URL.")
        }
        while components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        components.path += path
        components.queryItems = queryItems
        guard let url = components.url else {
            throw WorkspaceProjectError(code: .invalidInput, message: "Invalid Relay server URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            try await credentials.authorize(&request, server: auth.server, pairID: auth.pairID, role: auth.role)
        } catch let failure as RelayAccessFailure {
            throw WorkspaceProjectError(code: .unauthorized, message: failure.message)
        }
        guard request.value(forHTTPHeaderField: "Authorization") != nil else {
            throw WorkspaceProjectError(code: .unauthorized, message: "Relay account or pairing credential is missing.")
        }
        if
            let expectedAccountID = auth.expectedAccountID?.trimmingCharacters(in: .whitespacesAndNewlines),
            !expectedAccountID.isEmpty {
            request.setValue(expectedAccountID, forHTTPHeaderField: expectedAccountHeaderName)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw WorkspaceProjectError(code: .offline, message: "Could not reach the Relay server. Check your connection and try again.")
        }
        guard let http = response as? HTTPURLResponse else {
            throw WorkspaceProjectError(code: .unavailable, message: "Unexpected Relay server response.")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if http.statusCode == 404 || http.statusCode == 501 {
            if let decoded = try? decoder.decode(WorkspaceProjectsResponse.self, from: data), let error = decoded.error {
                throw error
            }
            throw WorkspaceProjectError(code: .unsupported, message: "This Relay does not support hosted account Projects.")
        }
        if let decoded = try? decoder.decode(WorkspaceProjectsResponse.self, from: data) {
            if (200...299).contains(http.statusCode), decoded.error == nil {
                return decoded
            }
            if let error = decoded.error {
                throw error
            }
        }
        let code: WorkspaceProjectErrorCode = switch http.statusCode {
        case 401, 403: .unauthorized
        case 404: .notFound
        case 409: .conflict
        case 400, 422: .invalidInput
        default: .unavailable
        }
        throw WorkspaceProjectError(code: code, message: "Relay Projects request failed (HTTP \(http.statusCode)).")
    }
}
