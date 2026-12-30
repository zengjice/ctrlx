import CtrlxNetworking
import Foundation
import Vapor

struct RelayProjectsController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let projects = routes.grouped("projects")
        projects.get(use: listProjects)
        projects.post(use: createProject)
        projects.patch(":projectId", use: updateProject)
        projects.delete(":projectId", use: deleteProject)
        projects.post("members", "assign", use: assignMember)
        projects.post("reorder", use: reorderProjects)
    }

    private func listProjects(_ req: Request) async throws -> Response {
        try await handle(req, operation: "projects-list", limit: 240) { service, principal in
            let snapshot = try await service.listProjects(for: principal)
            return WorkspaceProjectsResponse(snapshot: snapshot)
        }
    }

    private func createProject(_ req: Request) async throws -> Response {
        try await handle(req, operation: "projects-write", limit: 120, notifyOnChange: true, successStatus: .created) { service, principal in
            let body = try decodeBody(CreateWorkspaceProjectRequest.self, from: req)
            return try await service.createProject(body, for: principal)
        }
    }

    private func updateProject(_ req: Request) async throws -> Response {
        try await handle(req, operation: "projects-write", limit: 120, notifyOnChange: true) { service, principal in
            let projectID = try parseProjectID(req)
            let body = try decodeBody(UpdateWorkspaceProjectRequest.self, from: req)
            return try await service.updateProject(id: projectID, body, for: principal)
        }
    }

    private func deleteProject(_ req: Request) async throws -> Response {
        try await handle(req, operation: "projects-write", limit: 120, notifyOnChange: true) { service, principal in
            let projectID = try parseProjectID(req)
            let expectedRevision = req.query[Int.self, at: "expectedRevision"]
            return try await service.deleteProject(id: projectID, expectedRevision: expectedRevision, for: principal)
        }
    }

    private func assignMember(_ req: Request) async throws -> Response {
        try await handle(req, operation: "projects-write", limit: 240, notifyOnChange: true) { service, principal in
            let body = try decodeBody(AssignWorkspaceProjectMemberRequest.self, from: req)
            return try await service.assignProjectMember(body, for: principal)
        }
    }

    private func reorderProjects(_ req: Request) async throws -> Response {
        try await handle(req, operation: "projects-write", limit: 120, notifyOnChange: true) { service, principal in
            let body = try decodeBody(ReorderWorkspaceProjectsRequest.self, from: req)
            return try await service.reorderProjects(body, for: principal)
        }
    }

    private func handle(
        _ req: Request,
        operation: String,
        limit: Int,
        notifyOnChange: Bool = false,
        successStatus: HTTPResponseStatus = .ok,
        action: @escaping @Sendable (RelayAccessService, RelayPrincipal) async throws -> WorkspaceProjectsResponse
    ) async throws -> Response {
        guard let service = req.application.relayAccess else {
            return try encode(
                WorkspaceProjectsResponse(
                    error: WorkspaceProjectError(
                        code: .unsupported,
                        message: "This Relay does not run in metered account mode."
                    )
                ),
                status: .notImplemented
            )
        }
        do {
            let principal = try await req.application.relayAccessLimits.authenticate(
                req,
                using: service,
                operation: operation,
                limit: limit
            )
            // #12-1: Reject cross-account writes/reads before mutating SQLite when a client
            // supplies the expected account header for its active UI session.
            if
                let expectedAccount = req.headers.first(name: "X-CtrlX-Expected-Account")?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                !expectedAccount.isEmpty,
                expectedAccount != principal.accountID {
                throw WorkspaceProjectError(
                    code: .unauthorized,
                    message: "Relay credential belongs to a different account."
                )
            }
            let payload = try await action(service, principal)
            if notifyOnChange {
                await req.application.connectionHub.publishProjectsChanged(
                    revision: payload.snapshot.revision,
                    forAccount: principal.accountID
                )
            }
            return try encode(payload, status: successStatus)
        } catch let error as WorkspaceProjectError {
            return try encode(WorkspaceProjectsResponse(error: error), status: httpStatus(for: error.code))
        } catch let failure as RelayAccessFailure {
            let code: WorkspaceProjectErrorCode = switch failure.code {
            case .authenticationRequired,
                 .accessDenied,
                 .accountDisabled:
                .unauthorized
            case .rateLimited,
                 .quotaExceeded,
                 .unavailable:
                .unavailable
            }
            let status: HTTPResponseStatus = switch failure.code {
            case .authenticationRequired:
                .unauthorized
            case .accessDenied,
                 .accountDisabled:
                .forbidden
            case .rateLimited:
                .tooManyRequests
            case .quotaExceeded:
                .paymentRequired
            case .unavailable:
                .serviceUnavailable
            }
            return try encode(
                WorkspaceProjectsResponse(error: WorkspaceProjectError(code: code, message: failure.message)),
                status: status
            )
        } catch {
            return try encode(
                WorkspaceProjectsResponse(
                    error: WorkspaceProjectError(code: .unavailable, message: "Project storage is temporarily unavailable.")
                ),
                status: .serviceUnavailable
            )
        }
    }

    private func parseProjectID(_ req: Request) throws -> UUID {
        guard let raw = req.parameters.get("projectId"), let id = UUID(uuidString: raw) else {
            throw WorkspaceProjectError(code: .invalidInput, message: "Invalid project identifier.")
        }
        return id
    }

    private func decodeBody<T: Decodable>(_ type: T.Type, from req: Request) throws -> T {
        guard
            let buffer = req.body.data,
            buffer.readableBytes <= WorkspaceProjectWire.maxEncodedBytes,
            let bytes = buffer.getData(at: buffer.readerIndex, length: buffer.readableBytes) else {
            throw WorkspaceProjectError(code: .invalidInput, message: "Request body is missing or exceeds the size limit.")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(type, from: bytes)
        } catch {
            throw WorkspaceProjectError(code: .invalidInput, message: "Invalid project request payload.")
        }
    }

    private func encode(_ payload: WorkspaceProjectsResponse, status: HTTPResponseStatus) throws -> Response {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(payload)
        let response = Response(status: status, body: .init(data: data))
        response.headers.contentType = .json
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        return response
    }

    private func httpStatus(for code: WorkspaceProjectErrorCode) -> HTTPResponseStatus {
        switch code {
        case .conflict:
            .conflict
        case .notFound:
            .notFound
        case .invalidInput,
             .limitExceeded:
            .badRequest
        case .unsupported:
            .notImplemented
        case .unauthorized:
            .forbidden
        case .offline,
             .unavailable:
            .serviceUnavailable
        }
    }
}
