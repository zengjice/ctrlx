import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxNetworking
import Foundation
import Observation
import SwiftUI

/// A mounted native terminal's existing input queue. No independent transport or
/// task chain: toolbar input joins the exact queue used by that pane's keyboard.
@MainActor
@Observable
final class TerminalQuickActionEndpoint {
    let id = UUID()
    let hostID: String? // nil is the local host; never share identity with a remote pane.
    let paneID: String
    var isReady = false
    private(set) var inputRevision: UInt64 = 0
    @ObservationIgnored private(set) var isMounted = true
    private let isVisible: @MainActor () -> Bool
    let terminalText: @MainActor () -> String?
    private let admitInput: @MainActor () -> Bool
    private let enqueue: @MainActor ([TmuxKey]) -> Void

    init(
        hostID: String?,
        paneID: String,
        isVisible: @escaping @MainActor () -> Bool,
        terminalText: @escaping @MainActor () -> String? = { nil },
        admitInput: @escaping @MainActor () -> Bool = { true },
        enqueue: @escaping @MainActor ([TmuxKey]) -> Void
    ) {
        self.hostID = hostID
        self.paneID = paneID
        self.isVisible = isVisible
        self.terminalText = terminalText
        self.admitInput = admitInput
        self.enqueue = enqueue
    }

    var isAvailable: Bool {
        isMounted && isVisible()
    }

    func recordInput() {
        inputRevision &+= 1
    }

    func invalidate() {
        // Synchronous guard, without publishing SwiftUI state during dismantle.
        isMounted = false
    }

    func send(_ keys: [TmuxKey]) -> Bool {
        guard admitInput() else { return false }
        recordInput() // Consume the captured action before dispatch; reject double clicks.
        enqueue(keys)
        return true
    }
}

/// Scene-local selection driven by native first-responder events, not tmux's
/// active pane or MainView's left-hand tab. Opening a popover retains this target.
@MainActor
@Observable
final class TerminalQuickActionRouter {
    private(set) var voiceInputRequest = 0

    struct VoiceInputHold: Equatable {
        enum State { case pressed, released, cancelled }
        let id = UUID()
        let token: Token
        var state = State.pressed
    }

    private(set) var voiceInputHold: VoiceInputHold?

    func beginVoiceInputHold() -> UUID? {
        guard
            let token, matches(token), active?.isReady == true,
            voiceInputHold?.state != .pressed else { return nil }
        let hold = VoiceInputHold(token: token)
        voiceInputHold = hold
        return hold.id
    }

    func endVoiceInputHold(_ id: UUID, cancelled: Bool = false) {
        guard voiceInputHold?.id == id, voiceInputHold?.state == .pressed else { return }
        voiceInputHold?.state = cancelled ? .cancelled : .released
    }

    func toggleVoiceInput() {
        guard active?.isAvailable == true else { return }
        voiceInputRequest &+= 1
    }

    struct FocusRequest: Equatable {
        let id = UUID()
        let hostID: String?
        let paneID: String
    }

    private(set) var requestedFocus: FocusRequest?

    func requestFocus(hostID: String?, paneID: String) {
        requestedFocus = FocusRequest(hostID: hostID, paneID: paneID)
    }

    func applyRequestedFocus(to view: InteractiveTerminalView, hostID: String?, paneID: String, autoFocus: Bool) {
        guard let request = requestedFocus else { view.autoFocusEnabled = autoFocus
            return
        }
        let matches = request.hostID == hostID && request.paneID == paneID
        view.autoFocusEnabled = matches
        guard matches else { return }
        Task { @MainActor [weak self, weak view] in
            // Notifications select a pane before activating its native window.
            // Set its responder now so activation cannot retain a sibling terminal.
            guard
                self?.requestedFocus == request, let view, view.window != nil,
                !view.isEffectivelyHidden, !view.isEditorActive else { return }
            view.focusTerminal()
        }
    }

    struct Token: Equatable, Sendable {
        let endpointID: UUID
        let focusRevision: UInt64
        let inputRevision: UInt64
    }

    private(set) var active: TerminalQuickActionEndpoint?
    private var focusRevision: UInt64 = 0

    var token: Token? {
        guard let active else { return nil }
        return Token(
            endpointID: active.id,
            focusRevision: focusRevision,
            inputRevision: active.inputRevision
        )
    }

    func containsFocus(hostID: String?, paneIDs: [String]) -> Bool {
        guard let active, active.isMounted else { return false }
        return active.hostID == hostID && paneIDs.contains(active.paneID)
    }

    func focus(_ endpoint: TerminalQuickActionEndpoint) {
        guard endpoint.isMounted else { return }
        requestedFocus = nil
        guard active !== endpoint else { return }
        voiceInputHold = nil
        focusRevision &+= 1
        active = endpoint
    }

    func retire(_ endpoint: TerminalQuickActionEndpoint) {
        guard active === endpoint else { return }
        voiceInputHold = nil
        active = nil
    }

    func matches(_ captured: Token?) -> Bool {
        guard let captured, captured == token, let active else { return false }
        return active.isAvailable
    }

    @discardableResult
    func send(_ keys: [TmuxKey], to captured: Token) -> Bool {
        guard matches(captured), let active, active.isReady, !keys.isEmpty else { return false }
        return active.send(keys)
    }
}

extension EnvironmentValues {
    @Entry var terminalQuickActions: TerminalQuickActionRouter? = nil
}
