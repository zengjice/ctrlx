#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import CryptoKit
    import CtrlxCore
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Darwin
    import Dependencies
    import Foundation

    /// Host-side CLI handler for Host File Tabs (`.browseFiles`) and Resource Tabs
    /// (`.resourceTab`). All filesystem I/O runs through `HostFileBrowser` off the
    /// keyboard receive loop and adheres to `FileBrowserLimits`.
    @MainActor
    package enum FilesCLIService {
        package nonisolated static let methods: [String] = [
            "files.tabs",
            "files.open",
            "files.close",
            "files.list",
            "files.info",
            "files.repo_info",
            "files.read",
            "files.download",
            "files.save_markdown",
            "files.upload",
            "files.search",
            "resources.list",
            "resources.agents",
            "resources.open",
            "resources.send_path",
            "resources.authorize",
            "resources.revoke",
            "resources.return_control",
            "resources.close_room",
        ]

        package static func handle(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            coordinator: AppCoordinator
        ) async -> JSONRPCResponse {
            do {
                let result = try await perform(request, peer: peer, coordinator: coordinator)
                return .init(id: request.id, result: result)
            } catch let error as CLICallerAuthorizationError {
                return .init(id: request.id, error: .init(code: error.code, message: error.message))
            } catch let error as APIError {
                let code = switch error {
                case .notFound: "not_found"
                case .invalidParams: "invalid_params"
                }
                return .init(id: request.id, error: .init(code: code, message: error.localizedDescription))
            } catch {
                return .init(id: request.id, error: .init(code: "files_failed", message: error.localizedDescription))
            }
        }

        private static func perform(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            coordinator: AppCoordinator
        ) async throws -> [String: JSONValue] {
            let authorizer = coordinator.makeCLICallerAuthorizer()
            let p = request.params

            switch request.method {
            case "files.tabs":
                let room = p["room"]?.stringValue
                let tabs = coordinator.hostFileTabs.tabs.filter { tab in
                    guard let room, !room.isEmpty else { return true }
                    return tab.sessionName == room || tab.resourceSessionID == UUID(uuidString: room)
                }
                return try ["tabs": JSONValue(encoding: tabs)]

            case "files.open":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                if let roomRaw = p["room"]?.stringValue, let roomID = UUID(uuidString: roomRaw) {
                    let reply = try await coordinator.handleResourceTab(.init(
                        sessionID: roomID,
                        operation: .open(kind: .files, location: p["path"]?.stringValue)
                    ))
                    return try encodeJSONObject(reply)
                }
                let pane = try await AppCoordinator.resolvePaneTarget(p["pane_id"]?.stringValue, tmux: coordinator.tmuxService)
                let openNew = p["new"]?.boolValue == true
                let response = try await coordinator.hostFileTabs.handle(
                    .open(sessionName: pane.info.sessionName, new: openNew, initialDirectory: p["path"]?.stringValue),
                    paneID: pane.info.paneId,
                    expectedWorkspacePane: pane.identity
                )
                return try encodeJSONObject(response)

            case "files.close":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                guard let idRaw = p["id"]?.stringValue, let id = UUID(uuidString: idRaw) else {
                    throw APIError.invalidParams("id must be a file tab UUID.")
                }
                let response = try await coordinator.hostFileTabs.handle(.close(id: id), paneID: "", expectedWorkspacePane: nil)
                return try encodeJSONObject(response)

            case "files.list":
                let roomFilter = p["room"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let explicitPane = p["pane_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                if roomFilter?.isEmpty == false, explicitPane?.isEmpty == false {
                    throw APIError.invalidParams("Choose either room or pane_id, not both.")
                }
                var path = p["path"]?.stringValue
                if let roomFilter, !roomFilter.isEmpty, path == nil {
                    path = try resolveRoomDirectory(roomFilter, coordinator: coordinator)
                }
                let source = try await fileBrowserSource(params: roomFilter?.isEmpty == false ? [:] : p, coordinator: coordinator)
                let offset = p["offset"]?.intValue ?? 0
                let hidden = p["include_hidden"]?.boolValue == true
                let response = try await source.request(.list(path: path, offset: offset, includeHidden: hidden))
                return try encodeJSONObject(response)

            case "files.info":
                guard let path = p["path"]?.stringValue, !path.isEmpty else {
                    throw APIError.invalidParams("path is required.")
                }
                let source = try await fileBrowserSource(params: p, coordinator: coordinator)
                let response = try await source.request(.info(path: path))
                return try encodeJSONObject(response)

            case "files.repo_info":
                guard let path = p["path"]?.stringValue, !path.isEmpty else {
                    throw APIError.invalidParams("path is required.")
                }
                if let paneID = p["pane_id"]?.stringValue, !paneID.isEmpty {
                    let source = try await fileBrowserSource(params: p, coordinator: coordinator)
                    guard
                        let paneState = coordinator.windowManager.paneStates[paneID],
                        let context = RepositoryFileContext(pane: paneState) else {
                        throw FileBrowserError.message("The source Agent's workspace changed. Open a link from the current session.")
                    }
                    let response = try await source.request(.repositoryInfo(path: path, context: context))
                    return try encodeJSONObject(response)
                }
                guard let projectDir = p["project_directory"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !projectDir.isEmpty else {
                    throw APIError.invalidParams("Specify --pane or --project-dir for `files repo-info`.")
                }
                @Dependency(FileBrowserClient.self) var fileClient
                let entry = try await fileClient.repositoryFile(path, projectDir)
                return try encodeJSONObject(FileBrowserResponse.info(entry))

            case "files.read":
                guard let path = p["path"]?.stringValue, !path.isEmpty else {
                    throw APIError.invalidParams("path is required.")
                }
                let source = try await fileBrowserSource(params: p, coordinator: coordinator)
                let info = try await source.request(.info(path: path))
                guard case let .info(entry) = info else {
                    throw APIError.notFound("File metadata unavailable.")
                }
                let offset = p["offset"]?.intValue ?? 0
                let revision = p["revision"]?.stringValue ?? entry.revision
                let response = try await source.request(.read(path: entry.path, offset: offset, revision: revision))
                guard case let .chunk(chunk) = response else {
                    throw APIError.notFound("Failed to read file chunk.")
                }
                return [
                    "path": .string(chunk.path),
                    "revision": .string(chunk.revision),
                    "offset": .int(chunk.offset),
                    "size": .int(entry.size),
                    "text": String(data: chunk.data, encoding: .utf8).map(JSONValue.string) ?? .null,
                    "data_base64": .string(chunk.data.base64EncodedString()),
                ]

            case "files.download":
                guard let path = p["path"]?.stringValue, !path.isEmpty else {
                    throw APIError.invalidParams("path is required.")
                }
                let source = try await fileBrowserSource(params: p, coordinator: coordinator)
                let infoResp = try await source.request(.info(path: path))
                guard case let .info(entry) = infoResp else {
                    throw APIError.notFound("File metadata unavailable.")
                }
                let offset = p["offset"]?.intValue ?? 0
                let revision = p["revision"]?.stringValue ?? entry.revision
                let response = try await source.request(.download(path: entry.path, offset: offset, revision: revision))
                guard case let .chunk(chunk) = response else {
                    throw APIError.notFound("Failed to download file chunk.")
                }
                return [
                    "path": .string(chunk.path),
                    "revision": .string(chunk.revision),
                    "offset": .int(chunk.offset),
                    "size": .int(entry.size),
                    "data_base64": .string(chunk.data.base64EncodedString()),
                ]

            case "files.save_markdown":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                guard
                    let path = p["path"]?.stringValue, !path.isEmpty,
                    let revision = p["revision"]?.stringValue, !revision.isEmpty else {
                    throw APIError.invalidParams("path and revision are required.")
                }
                let data: Data
                if let file = p["local_file"]?.stringValue {
                    @Dependency(CLIFileReader.self) var reader
                    data = try await reader.read(file, FileBrowserLimits.maximumTextBytes)
                } else if let text = p["text"]?.stringValue {
                    data = Data(text.utf8)
                } else {
                    throw APIError.invalidParams("Either text or local_file is required.")
                }
                let source = try await fileBrowserSource(params: p, coordinator: coordinator)
                let response = try await source.request(.saveMarkdown(path: path, revision: revision, data: data))
                return try encodeJSONObject(response)

            case "files.upload":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let source = try await fileBrowserSource(params: p, coordinator: coordinator)
                let response = try await streamUpload(
                    params: p,
                    inspectDestination: { targetPath in
                        try await lookupDestination {
                            try await source.request(.info(path: targetPath))
                        }
                    },
                    sendUpload: { operation in
                        try await source.request(.upload(operation))
                    }
                )
                return try encodeJSONObject(response)

            case "files.search":
                guard
                    let path = p["path"]?.stringValue, !path.isEmpty,
                    let query = p["query"]?.stringValue, !query.isEmpty else {
                    throw APIError.invalidParams("path and query are required.")
                }
                let modeRaw = p["mode"]?.stringValue ?? "name"
                guard let mode = FileBrowserSearchMode(rawValue: modeRaw) else {
                    throw APIError.invalidParams("mode must be 'name' or 'content'.")
                }
                let hidden = p["include_hidden"]?.boolValue == true
                let source = try await fileBrowserSource(params: p, coordinator: coordinator)
                let response = try await source.request(.search(path: path, query: query, mode: mode, includeHidden: hidden))
                return try encodeJSONObject(response)

            case "resources.list":
                let room = p["room"]?.stringValue
                return [
                    "resource_tabs": HostDiagnosticsCLI.resourceTabs(
                        files: coordinator.hostFileTabs.tabs,
                        browsers: coordinator.agentBrowser.sharedBrowserTabs,
                        simulators: coordinator.agentSimulator.sharedSimulatorTabs,
                        room: room
                    ),
                ]

            case "resources.agents":
                let roomID = try requireUUID(p, "room_id")
                let reply = try await coordinator.handleResourceTab(.init(sessionID: roomID, operation: .agents))
                return try encodeJSONObject(reply)

            case "resources.open":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let roomID = try requireUUID(p, "room_id")
                guard let kindRaw = p["kind"]?.stringValue, let kind = ResourceTabKind(rawValue: kindRaw) else {
                    throw APIError.invalidParams("kind must be files, browser, or simulator.")
                }
                let reply = try await coordinator.handleResourceTab(
                    .init(sessionID: roomID, operation: .open(kind: kind, location: p["location"]?.stringValue))
                )
                return try encodeJSONObject(reply)

            case "resources.send_path":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let roomID = try requireUUID(p, "room_id")
                let tabID = try requireUUID(p, "tab_id")
                guard
                    let path = p["path"]?.stringValue, !path.isEmpty,
                    let agentID = p["agent_id"]?.stringValue, !agentID.isEmpty else {
                    throw APIError.invalidParams("path and agent_id are required.")
                }
                let reply = try await coordinator.handleResourceTab(
                    .init(sessionID: roomID, operation: .sendPath(tabID: tabID, path: path, agentID: agentID))
                )
                return try encodeJSONObject(reply)

            case "resources.authorize":
                let roomID = try requireUUID(p, "room_id")
                let tabID = try requireUUID(p, "tab_id")
                guard
                    let kindRaw = p["kind"]?.stringValue, let kind = ResourceTabKind(rawValue: kindRaw),
                    let agentID = p["agent_id"]?.stringValue, !agentID.isEmpty else {
                    throw APIError.invalidParams("kind (files|browser|simulator) and agent_id are required.")
                }
                try await authorizer.authorize(
                    .operatorHumanConfirmed(
                        title: "Authorize Agent Resource Access?",
                        message: "Allow Agent '\(agentID)' to control \(kind.rawValue) tab \(tabID.uuidString) in room \(roomID.uuidString)?"
                    ),
                    peer: peer
                )
                let reply = try await coordinator.handleResourceTab(
                    .init(sessionID: roomID, operation: .authorize(kind: kind, tabID: tabID, agentID: agentID))
                )
                return try encodeJSONObject(reply)

            case "resources.revoke":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let roomID = try requireUUID(p, "room_id")
                let tabID = try requireUUID(p, "tab_id")
                guard let kindRaw = p["kind"]?.stringValue, let kind = ResourceTabKind(rawValue: kindRaw) else {
                    throw APIError.invalidParams("kind must be files, browser, or simulator.")
                }
                let reply = try await coordinator.handleResourceTab(
                    .init(sessionID: roomID, operation: .revoke(kind: kind, tabID: tabID))
                )
                return try encodeJSONObject(reply)

            case "resources.return_control":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let roomID = try requireUUID(p, "room_id")
                let tabID = try requireUUID(p, "tab_id")
                guard let kindRaw = p["kind"]?.stringValue, let kind = ResourceTabKind(rawValue: kindRaw) else {
                    throw APIError.invalidParams("kind must be files, browser, or simulator.")
                }
                let reply = try await coordinator.handleResourceTab(
                    .init(sessionID: roomID, operation: .returnControl(kind: kind, tabID: tabID))
                )
                return try encodeJSONObject(reply)

            case "resources.close_room":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let roomID = try requireUUID(p, "room_id")
                let reply = try await coordinator.handleResourceTab(.init(sessionID: roomID, operation: .closeSession))
                return try encodeJSONObject(reply)

            default:
                throw APIError.invalidParams("Unsupported files/resources method: \(request.method)")
            }
        }

        private static func resolveRoomDirectory(
            _ room: String,
            coordinator: AppCoordinator
        ) throws -> String {
            if let uuid = UUID(uuidString: room) {
                if let res = coordinator.resourceRooms.availableSessions.first(where: { $0.id == uuid }), !res.directory.isEmpty {
                    return res.directory
                }
                if let pane = coordinator.tmuxService.panes.first(where: { $0.workspaceIdentity?.sessionID == uuid }), !pane.currentPath.isEmpty {
                    return pane.currentPath
                }
            }
            if let pane = coordinator.tmuxService.panes.first(where: { $0.sessionName == room }), !pane.currentPath.isEmpty {
                return pane.currentPath
            }
            if let res = coordinator.resourceRooms.availableSessions.first(where: { $0.name == room }), !res.directory.isEmpty {
                return res.directory
            }
            throw APIError.notFound("Room '\(room)' not found or has no directory.")
        }

        private static func fileBrowserSource(
            params p: [String: JSONValue],
            coordinator: AppCoordinator
        ) async throws -> FileBrowserSource {
            if let paneID = p["pane_id"]?.stringValue, !paneID.isEmpty {
                let target = try await AppCoordinator.resolvePaneTarget(paneID, tmux: coordinator.tmuxService)
                return FileBrowserSource.local(
                    paneID: target.info.paneId,
                    tmux: coordinator.tmuxService,
                    windows: coordinator.windowManager,
                    expectedWorkspacePane: target.identity
                )
            }
            return FileBrowserSource.local(
                paneID: "",
                tmux: coordinator.tmuxService,
                windows: coordinator.windowManager,
                expectedWorkspacePane: nil
            )
        }

        private static func requireUUID(_ p: [String: JSONValue], _ key: String) throws -> UUID {
            guard let raw = p[key]?.stringValue, let id = UUID(uuidString: raw) else {
                throw APIError.invalidParams("\(key) must be a valid UUID.")
            }
            return id
        }

        private static func encodeJSONObject(_ value: some Encodable) throws -> [String: JSONValue] {
            guard case let .object(dict) = try JSONValue(encoding: value) else {
                return try ["value": JSONValue(encoding: value)]
            }
            return dict
        }

        /// Streaming local-file reader used by `files.upload` and `workflow.attachment.upload`
        /// so uploads obey `FileBrowserLimits.maximumUploadBytes` (1 GiB) in bounded memory
        /// and abort if the underlying file is mutated in place mid-transfer (R68).
        package struct UploadStream: Sendable {
            package let size: Int
            package let readChunk: @Sendable (_ maxBytes: Int) async throws -> Data?
            package let verifyUnchanged: @Sendable () throws -> Void
            package let close: @Sendable () -> Void

            package init(
                size: Int,
                readChunk: @escaping @Sendable (_ maxBytes: Int) async throws -> Data?,
                verifyUnchanged: @escaping @Sendable () throws -> Void = { },
                close: @escaping @Sendable () -> Void
            ) {
                self.size = size
                self.readChunk = readChunk
                self.verifyUnchanged = verifyUnchanged
                self.close = close
            }
        }

        package nonisolated static func openRegularUploadStream(
            path: String,
            maximumBytes: Int = FileBrowserLimits.maximumUploadBytes
        ) throws -> UploadStream {
            guard path.hasPrefix("/") else {
                throw FileBrowserError.message("Use an absolute local file path.")
            }
            let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            var initial = stat()
            guard fstat(fd, &initial) == 0, initial.st_mode & S_IFMT == S_IFREG else {
                Darwin.close(fd)
                throw FileBrowserError.message("Choose a regular local file to upload.")
            }
            let size = Int(initial.st_size)
            guard size >= 0, size <= maximumBytes else {
                Darwin.close(fd)
                throw FileBrowserError.message("File exceeds the upload limit (\(maximumBytes) bytes).")
            }
            let original = initial
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            let verify: @Sendable () throws -> Void = {
                var current = stat()
                guard
                    fstat(handle.fileDescriptor, &current) == 0,
                    current.st_size == original.st_size,
                    current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
                    current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec,
                    current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
                    current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec else {
                    throw FileBrowserError.message("The source file changed during upload.")
                }
            }
            return UploadStream(
                size: size,
                readChunk: { maxBytes in
                    try await Task.detached {
                        try verify()
                        guard let chunk = try handle.read(upToCount: maxBytes), !chunk.isEmpty else {
                            return nil
                        }
                        try verify()
                        return chunk
                    }.value
                },
                verifyUnchanged: verify,
                close: {
                    try? handle.close()
                }
            )
        }

        package enum DestinationLookup: Sendable {
            case existing(FileBrowserEntry)
            case notFound
        }

        /// Distinguishes genuine missing paths (`ENOENT`) from permission/network/protocol
        /// errors so `files.upload` never treats an unreadable or unreachable destination as
        /// a missing new filename (R46).
        package nonisolated static func isNotFoundError(_ error: any Error) -> Bool {
            if let bridgeError = error as? CLIRemoteHostBridge.BridgeError {
                guard bridgeError.code == "remote_command_failed" else {
                    return false
                }
                return bridgeError.message.localizedCaseInsensitiveContains("No such file or directory")
            }
            let nsError = error as NSError
            if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOENT) {
                return true
            }
            if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileReadNoSuchFileError {
                return true
            }
            return error.localizedDescription.localizedCaseInsensitiveContains("No such file or directory")
        }

        package static func lookupDestination(_ fetch: () async throws -> FileBrowserResponse) async throws -> DestinationLookup {
            do {
                guard case let .info(entry) = try await fetch() else {
                    throw FileBrowserError.message("Unexpected file metadata response.")
                }
                return .existing(entry)
            } catch {
                if isNotFoundError(error) {
                    return .notFound
                }
                throw error
            }
        }

        /// Handles streaming local `files.upload.stream` so healthy large uploads report
        /// progress (resetting the CLI idle deadline) and client disconnect cancels the
        /// in-flight upload cleanly (R52).
        package static func handleStreamingUpload(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            writer: APISocketStreamWriter,
            coordinator: AppCoordinator
        ) async {
            let authorizer = coordinator.makeCLICallerAuthorizer()
            do {
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let source = try await fileBrowserSource(params: request.params, coordinator: coordinator)
                await runStreamingUpload(
                    request: request,
                    writer: writer,
                    inspectDestination: { targetPath in
                        try await lookupDestination {
                            try await source.request(.info(path: targetPath))
                        }
                    },
                    sendUpload: { operation in
                        try await source.request(.upload(operation))
                    }
                )
            } catch {
                await sendUploadFailureHandshake(id: request.id, error: error, writer: writer)
            }
        }

        final private class StreamSequence {
            private var value: UInt64 = 0
            package func next() -> UInt64 {
                value += 1
                return value
            }
        }

        package static func runStreamingUpload(
            request: JSONRPCRequest,
            writer: APISocketStreamWriter,
            inspectDestination: @escaping @MainActor (String) async throws -> DestinationLookup,
            sendUpload: @escaping @MainActor (FileBrowserUploadOperation) async throws -> FileBrowserResponse,
            openStream: @escaping @MainActor (String, Int) throws -> UploadStream = openRegularUploadStream
        ) async {
            let okHandshake = await writer.sendHandshake(.init(
                id: request.id,
                result: ["streaming": .bool(true)],
                stream: true
            ))
            guard okHandshake else {
                await writer.finish(id: request.id, reason: "client_disconnected")
                await writer.waitUntilDrained()
                return
            }
            let sequence = StreamSequence()
            let uploadTask = Task { @MainActor in
                try await streamUpload(
                    params: request.params,
                    inspectDestination: inspectDestination,
                    sendUpload: sendUpload,
                    openStream: openStream,
                    onProgress: { offset, total in
                        guard await writer.isPeerConnected() else {
                            return false
                        }
                        return await writer.sendEvent(.init(
                            id: request.id,
                            event: "upload.progress",
                            seq: sequence.next(),
                            data: ["offset": .int(offset), "total": .int(total)]
                        ))
                    },
                    beforeFinish: {
                        await writer.isPeerConnected()
                    }
                )
            }
            // Watch the peer socket continuously so a disconnect during a slow
            // chunk append cancels the upload before `.finish` can run (R52).
            let disconnectWatcher = Task {
                await writer.waitUntilClosed()
                uploadTask.cancel()
            }
            do {
                let finished = try await uploadTask.value
                let payload = try encodeJSONObject(finished)
                _ = await writer.sendEvent(.init(
                    id: request.id,
                    event: "upload.complete",
                    seq: sequence.next(),
                    data: payload
                ))
                await writer.finish(id: request.id, reason: "completed")
            } catch is CancellationError {
                await writer.finish(id: request.id, reason: "client_disconnected")
            } catch {
                let (code, message) = errorPayload(for: error)
                _ = await writer.sendEvent(.init(
                    id: request.id,
                    event: "upload.error",
                    seq: sequence.next(),
                    data: ["code": .string(code), "message": .string(message)]
                ))
                await writer.finish(id: request.id, reason: "upload_failed")
            }
            disconnectWatcher.cancel()
            await disconnectWatcher.value
        }

        package static func sendUploadFailureHandshake(id: String, error: any Error, writer: APISocketStreamWriter) async {
            let (code, message) = errorPayload(for: error)
            _ = await writer.sendHandshake(.init(id: id, error: .init(code: code, message: message)))
            await writer.finish(id: id, reason: "upload_failed")
        }

        private static func errorPayload(for error: any Error) -> (String, String) {
            if let authError = error as? CLICallerAuthorizationError {
                return (authError.code, authError.message)
            }
            if let bridgeError = error as? CLIRemoteHostBridge.BridgeError {
                return (bridgeError.code, bridgeError.message)
            }
            if let apiError = error as? APIError {
                let code = switch apiError {
                case .notFound: "not_found"
                case .invalidParams: "invalid_params"
                }
                return (code, apiError.localizedDescription)
            }
            return ("files_failed", error.localizedDescription)
        }

        /// Resolves destination `(directory, name)` on the target Host (distinguishing an
        /// existing directory from a new target file path, preserving trailing-slash directory
        /// intent, and refusing overwrites, R46), then streams chunks with incremental SHA-256
        /// up to `FileBrowserLimits.maximumUploadBytes` and cancels the in-flight upload in an
        /// uncancelled cleanup task on any error or client disconnect (R47, R52).
        package static func streamUpload(
            params p: [String: JSONValue],
            inspectDestination: (String) async throws -> DestinationLookup,
            sendUpload: @escaping @MainActor (FileBrowserUploadOperation) async throws -> FileBrowserResponse,
            openStream: (String, Int) throws -> UploadStream = openRegularUploadStream,
            onProgress: (@MainActor (_ offset: Int, _ total: Int) async -> Bool)? = nil,
            beforeFinish: (@MainActor () async -> Bool)? = nil
        ) async throws -> FileBrowserResponse {
            guard let localFile = p["local_file"]?.stringValue, localFile.hasPrefix("/") else {
                throw APIError.invalidParams("Absolute local_file is required.")
            }
            let explicitName = p["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let directory: String
            let name: String
            if let legacyDir = p["directory"]?.stringValue, !legacyDir.isEmpty {
                directory = legacyDir
                name = (explicitName?.isEmpty == false ? explicitName! : URL(fileURLWithPath: localFile).lastPathComponent)
            } else if let to = p["to"]?.stringValue, !to.isEmpty {
                let requiresDirectory = to.hasSuffix("/") || p["to_is_directory"]?.boolValue == true
                switch try await inspectDestination(to) {
                case let .existing(entry):
                    if entry.kind == .directory {
                        directory = to
                        name = (explicitName?.isEmpty == false ? explicitName! : URL(fileURLWithPath: localFile).lastPathComponent)
                    } else if requiresDirectory {
                        throw FileBrowserError.message("Upload destination '\(to)' is not a directory.")
                    } else {
                        throw FileBrowserError.message("A file already exists at \(to). It was not replaced.")
                    }
                case .notFound:
                    if requiresDirectory || (explicitName?.isEmpty == false) {
                        throw FileBrowserError.message("Upload destination directory does not exist: \(to)")
                    }
                    let nsPath = to as NSString
                    let parent = nsPath.deletingLastPathComponent
                    let fileName = nsPath.lastPathComponent
                    guard !parent.isEmpty, !fileName.isEmpty, fileName != ".", fileName != ".." else {
                        throw APIError.invalidParams("Invalid upload destination path '\(to)'.")
                    }
                    directory = parent
                    name = fileName
                }
            } else {
                throw APIError.invalidParams("to (or directory) is required.")
            }

            let stream = try openStream(localFile, FileBrowserLimits.maximumUploadBytes)
            defer { stream.close() }

            try Task.checkCancellation()
            if let beforeFinish, !(await beforeFinish()) {
                throw CancellationError()
            }
            let uploadID = UUID()
            var hasher = SHA256()
            var offset = 0
            do {
                _ = try await sendUpload(.begin(id: uploadID, directory: directory, name: name, size: stream.size))
                if let onProgress, !(await onProgress(0, stream.size)) {
                    throw CancellationError()
                }
                while offset < stream.size {
                    try Task.checkCancellation()
                    let remaining = stream.size - offset
                    let toRead = min(FileBrowserLimits.chunkBytes, remaining)
                    guard let chunk = try await stream.readChunk(toRead), !chunk.isEmpty else {
                        throw FileBrowserError.message("Local file shrank while uploading.")
                    }
                    hasher.update(data: chunk)
                    _ = try await sendUpload(.append(id: uploadID, offset: offset, data: chunk))
                    offset += chunk.count
                    if let onProgress, !(await onProgress(offset, stream.size)) {
                        throw CancellationError()
                    }
                }
                try Task.checkCancellation()
                try stream.verifyUnchanged()
                if let beforeFinish, !(await beforeFinish()) {
                    throw CancellationError()
                }
                let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                return try await sendUpload(.finish(id: uploadID, sha256: digest))
            } catch {
                // Run cancel in a fresh uncancelled Task so Task cancellation or
                // client disconnect during `.begin`, `.append`, or before `.finish`
                // still tears down any Host staging slot created for `uploadID` (R52).
                await Task { @MainActor in
                    _ = try? await sendUpload(.cancel(id: uploadID))
                }.value
                throw error
            }
        }
    }
#endif
