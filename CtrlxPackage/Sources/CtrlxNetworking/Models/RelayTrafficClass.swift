import Foundation

/// Fixed, content-free categories. Classification affects scheduling, never billing.
public enum RelayTrafficClass: String, CaseIterable, Sendable {
    case interactive
    case terminal
    case state
    case egress
    case preview
    case audio
    case file
    case background

    public var priority: Int {
        switch self {
        case .interactive: 0
        case .terminal,
             .audio: 1
        case .state,
             .egress: 2
        case .preview,
             .file,
             .background: 3
        }
    }
}

public extension WebSocketMessage {
    /// Bytes before binary data is represented as JSON. Nonbinary state/commands
    /// have no meaningful raw-byte measure and are reported by JSON size instead.
    var rawContentBytes: Int? {
        switch self {
        case let .terminalStream(frame):
            switch frame.updateType {
            case let .dataChunk(chunk): Self.base64Bytes(chunk.dataBase64)
            case let .initialState(state),
                 let .resetState(state): Self.base64Bytes(state.contentBase64)
            default: nil
            }
        case let .browserAudio(audio): audio.packets.reduce(0) { $0 + $1.count }
        case let .egressTunnel(tunnel): tunnel.dataBytes
        case let .commandResponse(response):
            if let jpeg = response.browser?.frame?.jpeg {
                jpeg.count
            } else if let jpeg = response.simulator?.frame.jpeg {
                jpeg.count
            } else if case let .chunk(chunk) = response.fileBrowser {
                chunk.data.count
            } else {
                nil
            }
        case let .command(command):
            if case let .browseFiles(request) = command.command, case let .upload(.append(_, _, data)) = request.operation {
                data.count
            } else {
                nil
            }
        default: nil
        }
    }

    private static func base64Bytes(_ string: String) -> Int {
        string.utf8.count / 4 * 3 - string.suffix(2).filter { $0 == "=" }.count
    }

    var trafficClass: RelayTrafficClass {
        switch self {
        case .terminalStream: .terminal
        case .browserAudio: .audio
        case .egressTunnel: .egress
        case .sessionState,
             .agentSessionStatus,
             .pluginPresentations: .state
        case let .commandResponse(response):
            if response.browser?.frame != nil || response.simulator != nil {
                .preview
            } else if response.fileBrowser != nil {
                .file
            } else if case .thumbnail = response.roomNotes {
                .background
            } else if case .page = response.archivedAgents {
                .background
            } else if case .searchResults = response.archivedAgents {
                .background
            } else if response.dashboard != nil || response.orbieChat != nil || response.agentChat != nil || response.agentWorkflow != nil || response.agentSchedule != nil {
                .background
            } else {
                .interactive
            }
        case let .command(command):
            switch command.command {
            case .browseSimulator: .preview
            case let .browseBrowser(request): request.operation == .frame || request.operation == .extensions(.frame) ? .preview : .interactive
            case .browseFiles: .file
            case .readDashboard: .background
            case let .manageRoomNotes(request):
                switch request.operation {
                case .thumbnail,
                     .importChunk,
                     .importLegacy: .background
                default: .interactive
                }
            case let .manageOrbieChat(request): request.operation.isMutation ? .interactive : .background
            case let .manageAgentChat(request): request.operation.isMutation ? .interactive : .background
            case let .manageAgentWorkflows(request):
                switch request.operation {
                case .uploadAttachment: .background
                default: request.operation.isMutation ? .interactive : .background
                }
            case let .manageAgentSchedules(request):
                request.operation.isMutation ? .interactive : .background
            case let .manageArchivedAgents(request): request.operation.isMutation ? .interactive : .background
            case let .manageWorkspaceRooms(request): request.operation.isMutation ? .interactive : .background
            default: .interactive
            }
        default: .interactive
        }
    }

    /// Scheduling priority within `RelayPeerTransport`:
    /// 0 = interactive (keyboard, answers, non-file commands)
    /// 1 = terminal stream & audio
    /// 2 = session state & lightweight UI metadata (Files listings/info/tabs, Workflow UI reads/responses)
    /// 3 = bulk transfers (file/attachment chunks, upload appends, previews, background)
    var transportSchedulingPriority: Int {
        switch self {
        case let .commandResponse(response):
            if let fileBrowser = response.fileBrowser {
                if case .chunk = fileBrowser {
                    return RelayTrafficClass.file.priority
                }
                return RelayTrafficClass.state.priority
            }
            if let workflow = response.agentWorkflow {
                if workflow.attachmentChunk != nil {
                    return RelayTrafficClass.background.priority
                }
                return RelayTrafficClass.state.priority
            }
            if response.agentSchedule != nil {
                return RelayTrafficClass.state.priority
            }
            return trafficClass.priority
        case let .command(command):
            if case let .browseFiles(spec) = command.command {
                switch spec.operation {
                case .download,
                     .upload(.append):
                    return RelayTrafficClass.file.priority
                default:
                    return RelayTrafficClass.state.priority
                }
            }
            if case let .manageAgentWorkflows(spec) = command.command {
                switch spec.operation {
                case .attachmentChunk,
                     .uploadAttachment:
                    return RelayTrafficClass.background.priority
                default:
                    return spec.operation.isMutation
                        ? RelayTrafficClass.interactive.priority
                        : RelayTrafficClass.state.priority
                }
            }
            if case let .manageAgentSchedules(spec) = command.command {
                return spec.operation.isMutation
                    ? RelayTrafficClass.interactive.priority
                    : RelayTrafficClass.state.priority
            }
            return trafficClass.priority
        default:
            return trafficClass.priority
        }
    }

    /// Input and side effects keep their original order, even across priorities.
    var transportOrderingKey: String {
        switch self {
        case let .terminalStream(frame): "terminal:" + frame.paneId
        case let .command(command):
            switch command.command {
            case let .browseFiles(request):
                switch request.operation {
                case let .upload(operation):
                    switch operation {
                    case let .begin(id, _, _, _),
                         let .append(id, _, _),
                         let .finish(id, _),
                         let .cancel(id): "upload:" + id.uuidString
                    }
                default: "file:" + command.id.uuidString
                }
            case let .manageRoomNotes(request):
                request.operation.isMutation
                    ? "notes:" + request.roomID.uuidString
                    : "read:" + command.id.uuidString
            case let .manageArchivedAgents(request):
                switch request.operation {
                case .list,
                     .search:
                    "read:" + command.id.uuidString
                case let .setPinned(roomID, _, _),
                     let .setNote(roomID, _, _),
                     let .delete(roomID, _),
                     let .resume(roomID, _, _),
                     let .fork(roomID, _, _):
                    "archived-agents:" + roomID.uuidString
                }
            case let .browseBrowser(request):
                request.operation == .frame || request.operation == .extensions(.frame)
                    ? "preview:" + command.id.uuidString : "browser:" + (request.tabID?.uuidString ?? request.sessionName)
            case .browseSimulator,
                 .readDashboard,
                 .listSessionDirectories: "read:" + command.id.uuidString
            case let .manageAgentWorkflows(request):
                switch request.operation {
                case let .uploadAttachment(upload):
                    "workflow-upload:" + upload.id.uuidString
                default:
                    request.operation.isMutation
                        ? "commands"
                        : "read:" + command.id.uuidString
                }
            case let .manageAgentSchedules(request):
                request.operation.isMutation
                    ? "schedules"
                    : "read:" + command.id.uuidString
            case let .manageWorkspaceRooms(request):
                request.operation.isMutation
                    ? "rooms"
                    : "read:" + command.id.uuidString
            case let .controlSimulator(request): "simulator:" + request.tabID.uuidString
            default: command.conditionalReadKey == nil ? "commands" : "read:" + command.id.uuidString
            }
        case .sessionState,
             .agentSessionStatus,
             .pluginPresentations: "state"
        case .browserAudio: "audio"
        case let .egressTunnel(tunnel):
            if let streamID = tunnel.streamID {
                "egress:\(streamID)"
            } else {
                "egress:control"
            }
        case let .commandResponse(response): "response:" + response.commandId.uuidString
        default: "events"
        }
    }
}
