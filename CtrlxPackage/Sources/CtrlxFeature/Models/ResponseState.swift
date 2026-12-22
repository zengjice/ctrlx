import CtrlxCommon
import CtrlxNetworking
import Foundation

/// Manages the state of a response to an `AgentResponseRequest` (permission,
/// prompt, plan, …). Shared between the terminal detail views. Responses are
/// persisted to `RoomStore` (keyed by `requestID`) so they survive navigation.
@MainActor
@Observable
final public class ResponseState {
    /// The open request this state is responding to.
    public private(set) var request: AgentResponseRequest

    /// Plugin that emitted the request (carried back on submission).
    public private(set) var pluginID: String

    /// Stable request id correlating the submission to the request.
    public let requestID: String

    /// SwiftUI identity for the rendered form. Blocking forms retain their
    /// request identity, while each synthesized reply lifecycle gets a fresh
    /// identity so UIKit cannot restore a previous turn's TextField buffer.
    public let viewIdentity: String

    /// Whether a response is currently being submitted.
    public var isSending = false

    /// Whether the stop hook summary section is expanded (used by StopResponseView).
    public var isSummaryExpanded = false

    /// Unsubmitted composer text, or free-text answers extracted from a blocking
    /// form. Recovery stores only text, never approvals or request continuations.
    public let recoveryDraftID = UUID()
    @ObservationIgnored var onReplyDraftChange: ((String) -> Void)?
    public var replyDraft = "" {
        didSet { onReplyDraftChange?(replyDraft) }
    }

    /// Reference to the session store for persistence
    private weak var roomStore: RoomStore?

    /// Flag to prevent didSet from persisting during initialization
    private var isInitialized = false

    /// The user's response feedback, if they've responded.
    /// Setting this persists the response to `RoomStore` (iOS only).
    public var response: ResponseType? {
        didSet {
            guard isInitialized else { return }
            #if os(iOS)
                roomStore?.setResponse(response, forRequestID: requestID)
            #endif
        }
    }

    public init(
        request: AgentResponseRequest,
        pluginID: String,
        requestID: String,
        roomStore: RoomStore? = nil
    ) {
        self.request = request
        self.pluginID = pluginID
        self.requestID = requestID
        if case .replyAfterStop = request {
            self.viewIdentity = "\(requestID):\(UUID().uuidString)"
        } else {
            self.viewIdentity = requestID
        }
        self.roomStore = roomStore
        // Restore any existing response from the store.
        // isInitialized is false, so didSet won't trigger @Observable mutations.
        #if os(iOS)
            self.response = roomStore?.response(forRequestID: requestID)
        #endif
        self.isInitialized = true
    }

    /// Updates a reused reply-after-stop box in place when the latest summary
    /// or owning plugin changes without replacing `ResponseState` or its
    /// `viewIdentity`, keeping typed draft text and focus intact across ordinary
    /// `doneWorking → idle` reads.
    func updateReplyAfterStop(_ reply: ReplyAfterStopRequest, pluginID: String) {
        let updated = AgentResponseRequest.replyAfterStop(reply)
        if request != updated {
            if case let .replyAfterStop(previous) = request, previous.summary != reply.summary {
                isSummaryExpanded = false
            }
            request = updated
        }
        if self.pluginID != pluginID {
            self.pluginID = pluginID
        }
    }
}
