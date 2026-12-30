import CtrlxNetworking
import Foundation
import Vapor

struct RelayRoomsController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let rooms = routes.grouped("rooms")
        rooms.get(use: listRooms)
        rooms.post(use: createRoom)
        rooms.patch(":roomId", use: updateRoom)
        rooms.delete(":roomId", use: deleteRoom)
        rooms.post("members", "assign", use: assignMember)
        rooms.post("reorder", use: reorderRooms)
    }

    private func listRooms(_ req: Request) async throws -> Response {
        try await handle(req, operation: "rooms-list", limit: 240) { service, principal in
            let snapshot = try await service.listRooms(for: principal)
            return WorkspaceRoomsResponse(snapshot: snapshot)
        }
    }

    private func createRoom(_ req: Request) async throws -> Response {
        try await handle(req, operation: "rooms-write", limit: 120, notifyOnChange: true, successStatus: .created) { service, principal in
            let body = try decodeBody(CreateWorkspaceRoomRequest.self, from: req)
            return try await service.createRoom(body, for: principal)
        }
    }

    private func updateRoom(_ req: Request) async throws -> Response {
        try await handle(req, operation: "rooms-write", limit: 120, notifyOnChange: true) { service, principal in
            let roomID = try parseRoomID(req)
            let body = try decodeBody(UpdateWorkspaceRoomRequest.self, from: req)
            return try await service.updateRoom(id: roomID, body, for: principal)
        }
    }

    private func deleteRoom(_ req: Request) async throws -> Response {
        try await handle(req, operation: "rooms-write", limit: 120, notifyOnChange: true) { service, principal in
            let roomID = try parseRoomID(req)
            let expectedRevision = req.query[Int.self, at: "expectedRevision"]
            return try await service.deleteRoom(id: roomID, expectedRevision: expectedRevision, for: principal)
        }
    }

    private func assignMember(_ req: Request) async throws -> Response {
        try await handle(req, operation: "rooms-write", limit: 240, notifyOnChange: true) { service, principal in
            let body = try decodeBody(AssignWorkspaceRoomMemberRequest.self, from: req)
            return try await service.assignRoomMember(body, for: principal)
        }
    }

    private func reorderRooms(_ req: Request) async throws -> Response {
        try await handle(req, operation: "rooms-write", limit: 120, notifyOnChange: true) { service, principal in
            let body = try decodeBody(ReorderWorkspaceRoomsRequest.self, from: req)
            return try await service.reorderRooms(body, for: principal)
        }
    }

    private func handle(
        _ req: Request,
        operation: String,
        limit: Int,
        notifyOnChange: Bool = false,
        successStatus: HTTPResponseStatus = .ok,
        action: @escaping @Sendable (RelayAccessService, RelayPrincipal) async throws -> WorkspaceRoomsResponse
    ) async throws -> Response {
        guard let service = req.application.relayAccess else {
            return try encode(
                WorkspaceRoomsResponse(
                    error: WorkspaceRoomError(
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
            if
                let expectedAccount = req.headers.first(name: "X-CtrlX-Expected-Account")?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                !expectedAccount.isEmpty,
                expectedAccount != principal.accountID {
                throw WorkspaceRoomError(
                    code: .unauthorized,
                    message: "Relay credential belongs to a different account."
                )
            }
            let payload = try await action(service, principal)
            if notifyOnChange {
                await req.application.connectionHub.publishRoomsChanged(
                    revision: payload.snapshot.revision,
                    forAccount: principal.accountID
                )
            }
            return try encode(payload, status: successStatus)
        } catch let error as WorkspaceRoomError {
            return try encode(WorkspaceRoomsResponse(error: error), status: httpStatus(for: error.code))
        } catch let failure as RelayAccessFailure {
            let code: WorkspaceRoomErrorCode = switch failure.code {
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
                WorkspaceRoomsResponse(error: WorkspaceRoomError(code: code, message: failure.message)),
                status: status
            )
        } catch {
            return try encode(
                WorkspaceRoomsResponse(
                    error: WorkspaceRoomError(code: .unavailable, message: "Room storage is temporarily unavailable.")
                ),
                status: .serviceUnavailable
            )
        }
    }

    private func parseRoomID(_ req: Request) throws -> UUID {
        guard let raw = req.parameters.get("roomId"), let id = UUID(uuidString: raw) else {
            throw WorkspaceRoomError(code: .invalidInput, message: "Invalid room identifier.")
        }
        return id
    }

    private func decodeBody<T: Decodable>(_ type: T.Type, from req: Request) throws -> T {
        guard
            let buffer = req.body.data,
            buffer.readableBytes <= WorkspaceRoomWire.maxEncodedBytes,
            let bytes = buffer.getData(at: buffer.readerIndex, length: buffer.readableBytes) else {
            throw WorkspaceRoomError(code: .invalidInput, message: "Request body is missing or exceeds the size limit.")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(type, from: bytes)
        } catch {
            throw WorkspaceRoomError(code: .invalidInput, message: "Invalid room request payload.")
        }
    }

    private func encode(_ payload: WorkspaceRoomsResponse, status: HTTPResponseStatus) throws -> Response {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(payload)
        let response = Response(status: status, body: .init(data: data))
        response.headers.contentType = .json
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        return response
    }

    private func httpStatus(for code: WorkspaceRoomErrorCode) -> HTTPResponseStatus {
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
