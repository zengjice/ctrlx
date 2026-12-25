import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import os

/// Caller-scoped lease tying automatic folder-trust eligibility to an earlier
/// deadline or active launch operation (e.g. Handoff 20s, Workflow provision 45s).
final public class AgentPromptFolderTrustLease: Sendable {
    public typealias Verify = @Sendable () async throws -> Void

    private let revoked = OSAllocatedUnfairLock(initialState: false)
    public let deadline: ContinuousClock.Instant?
    public let verify: Verify?
    let writeAuthorization: AgentWorkflowWriteAuthorization?

    public init(deadline: ContinuousClock.Instant? = nil, verify: Verify? = nil) {
        self.deadline = deadline
        self.verify = verify
        self.writeAuthorization = nil
    }

    init(
        deadline: ContinuousClock.Instant? = nil,
        verify: Verify? = nil,
        writeAuthorization: AgentWorkflowWriteAuthorization?
    ) {
        self.deadline = deadline
        self.verify = verify
        self.writeAuthorization = writeAuthorization
    }

    public var isValid: Bool {
        guard !revoked.withLock({ $0 }) else { return false }
        if let deadline, ContinuousClock.now >= deadline {
            return false
        }
        if let writeAuthorization, !writeAuthorization.isUnused {
            return false
        }
        return true
    }

    public func validate() async throws {
        guard isValid else { throw AgentPromptTrustRevokedError() }
        if let verify {
            do {
                try await verify()
            } catch {
                revoke()
                throw AgentPromptTrustRevokedError()
            }
        }
        guard isValid else { throw AgentPromptTrustRevokedError() }
    }

    public func revoke() {
        revoked.withLock { $0 = true }
        writeAuthorization?.revoke()
    }
}

/// Sentinel thrown by a folder-trust pre-write check when trust eligibility is
/// revoked without necessarily cancelling unrelated startup prompt actions.
struct AgentPromptTrustRevokedError: Error { }

/// Shared startup readiness settle tracker scoped strictly to Codex's bare
/// initial startup splash skeleton (`>_ OpenAI Codex` with blank body before
/// `Folder access`). Non-splash `.ready` screens (other plugins, real
/// conversation output, scrolled sessions) and `.draft`/`.awaitingHuman`
/// settle immediately.
struct AgentStartupComposerSettleTracker: Sendable {
    static let defaultDelay: Duration = .milliseconds(1_500)

    enum PromptGuardAction: Equatable, Sendable {
        /// Startup is over (non-splash ready, draft, awaitingHuman, or settled
        /// splash); stop monitoring / revoke `.trustFolder`.
        case endStartup
        /// Bare startup splash skeleton is still settling; skip prompt input
        /// this poll without revoking `.trustFolder`.
        case waitSettlingSplash
        /// No composer available (startup modal/loading); inspect startup prompts.
        case checkPrompts
    }

    struct ProcessIdentity: Equatable, Sendable {
        let processID: Int32
        let processRuntimeID: String
    }

    enum ReadinessWaitState: Equatable, Sendable {
        /// Confirmed ready for the pinned process (non-splash `.ready`, or splash
        /// settled continuously for the same process).
        case settled
        /// Bare startup splash skeleton is still settling for the pinned process;
        /// keep waiting and keep any folder-trust lease valid.
        case settlingSplash
        /// Not ready yet; reset continuous settle timer while keeping any pinned
        /// process identity intact.
        case notReady
        /// A different Agent process replaced the pinned startup process on this
        /// pane; stop automatic delivery/provisioning/retry and revoke trust.
        case processChanged
    }

    let delay: Duration
    private var pinnedProcess: ProcessIdentity?
    private var splashObservedAt: ContinuousClock.Instant?

    init(delay: Duration = Self.defaultDelay) {
        self.delay = delay
    }

    var isSettlingSplash: Bool {
        splashObservedAt != nil
    }

    static func stopsPromptMonitorImmediately(_ inspection: AgentWorkflowComposerInspection.Result) -> Bool {
        switch inspection.readiness {
        case .draft,
             .awaitingHuman:
            true
        case .ready:
            !inspection.isStartupSplashSkeleton
        case .busy,
             .unavailable:
            false
        }
    }

    /// Resets the continuous splash-settle timer (e.g. after a startup modal
    /// appears or is handled) while preserving any already-pinned process identity.
    mutating func reset() {
        splashObservedAt = nil
    }

    mutating func observeForPromptGuard(
        _ inspection: AgentWorkflowComposerInspection.Result?,
        now: ContinuousClock.Instant = .now
    ) -> PromptGuardAction {
        guard let inspection else {
            if let since = splashObservedAt, now >= since.advanced(by: delay) {
                return .endStartup
            }
            return .checkPrompts
        }
        switch inspection.readiness {
        case .draft,
             .awaitingHuman:
            return .endStartup
        case .ready:
            guard inspection.isStartupSplashSkeleton else {
                return .endStartup
            }
            let since = splashObservedAt ?? now
            splashObservedAt = since
            return now >= since.advanced(by: delay) ? .endStartup : .waitSettlingSplash
        case .busy,
             .unavailable:
            if let since = splashObservedAt, now >= since.advanced(by: delay) {
                return .endStartup
            }
            return .checkPrompts
        }
    }

    @discardableResult
    mutating func recordObservedProcess(
        processID: Int32,
        processRuntimeID: String
    ) -> ReadinessWaitState {
        let observed = ProcessIdentity(processID: processID, processRuntimeID: processRuntimeID)
        if let pinnedProcess {
            if pinnedProcess != observed {
                splashObservedAt = nil
                return .processChanged
            }
            return isSettlingSplash ? .settlingSplash : .notReady
        }
        pinnedProcess = observed
        return .notReady
    }

    mutating func observeForReadinessWait(
        processID: Int32,
        processRuntimeID: String,
        readiness: AgentWorkflowReadiness,
        isStartupSplashSkeleton: Bool,
        canPinProcess: Bool = true,
        now: ContinuousClock.Instant = .now
    ) -> ReadinessWaitState {
        let observed = ProcessIdentity(processID: processID, processRuntimeID: processRuntimeID)
        if let pinnedProcess, pinnedProcess != observed {
            splashObservedAt = nil
            return .processChanged
        }
        if pinnedProcess == nil, canPinProcess {
            pinnedProcess = observed
        }
        guard readiness == .ready else {
            splashObservedAt = nil
            return .notReady
        }
        if pinnedProcess == nil {
            pinnedProcess = observed
        }
        guard isStartupSplashSkeleton else {
            splashObservedAt = nil
            return .settled
        }
        let since = splashObservedAt ?? now
        splashObservedAt = since
        return now >= since.advanced(by: delay) ? .settled : .settlingSplash
    }
}

/// Shared per-recovery prompt guard bringing automatic Exit & Resume into parity
/// with `AgentPromptMonitor`: pins the first recognized resumed process, stops
/// once a composer becomes available, and permanently revokes `.trustFolder` on
/// any screen/process/directory/copy-mode/authorization mismatch.
@MainActor
final class AgentResumePromptGuard {
    static let defaultReadyComposerSettleDelay: Duration = AgentStartupComposerSettleTracker.defaultDelay

    private var pinnedProcess: (processID: String, runtimeID: String)?
    private var settleTracker: AgentStartupComposerSettleTracker
    private var revoked: Set<AgentPromptAction> = []
    private var ended = false
    private let onRevoke: (@MainActor @Sendable (AgentPromptAction) async -> Void)?

    init(
        readyComposerSettleDelay: Duration = AgentResumePromptGuard.defaultReadyComposerSettleDelay,
        onRevoke: (@MainActor @Sendable (AgentPromptAction) async -> Void)? = nil
    ) {
        self.settleTracker = AgentStartupComposerSettleTracker(delay: readyComposerSettleDelay)
        self.onRevoke = onRevoke
    }

    private func revoke(_ action: AgentPromptAction) async {
        guard revoked.insert(action).inserted else { return }
        await onRevoke?(action)
    }

    func handleIfPresent(
        original: AgentWorkflowInstance,
        provider: any AgentPromptProviding,
        pending: Set<AgentPromptAction>,
        folderTrustMode: AgentFolderTrustLaunchMode? = nil,
        authorizeFolder: AgentPromptAction.AuthorizeFolder? = nil,
        verifyFolder: AgentPromptAction.AuthorizeFolder? = nil,
        authorizeHookReview: AgentPromptAction.AuthorizeHookReview? = nil,
        authorize: @escaping @MainActor @Sendable (AgentPromptAction) async throws -> AgentWorkflowWriteAuthorization? = { _ in nil },
        gate: AgentWorkflowInputGate,
        claim: AgentWorkflowInputGate.Claim,
        validate: @escaping @MainActor @Sendable () async throws -> Void,
        capture: @escaping @MainActor @Sendable () async throws -> AgentPromptAction.Snapshot?,
        send: @escaping @MainActor @Sendable (AgentPromptAction, AgentPromptAction.Snapshot, AgentWorkflowInputGate.Claim, AgentWorkflowWriteAuthorization?) async throws -> Void
    ) async throws -> AgentPromptAction? {
        let active = pending.subtracting(revoked)
        guard !ended, !active.isEmpty else { return nil }
        guard let initial = try await capture() else { return nil }
        guard initial.matches(original, resuming: true) else {
            if pinnedProcess != nil {
                await revoke(.trustFolder)
            }
            return nil
        }
        let observed = (initial.binding.processID, initial.binding.runtimeID)
        if let pinnedProcess {
            guard pinnedProcess == observed else {
                ended = true
                await revoke(.trustFolder)
                return nil
            }
        } else {
            pinnedProcess = observed
        }
        // Non-splash ready screens (other plugins, real conversation output),
        // drafts, and awaiting-human states end immediately; only Codex's bare
        // pre-trust startup splash skeleton settles briefly before Folder access.
        let inspection = AgentPromptAction.composerInspection(initial.terminal, provider: provider)
        switch settleTracker.observeForPromptGuard(inspection) {
        case .endStartup:
            ended = true
            await revoke(.trustFolder)
            return nil
        case .waitSettlingSplash:
            return nil
        case .checkPrompts:
            break
        }
        let handled = try await AgentPromptAction.handleIfPresent(
            original: original,
            provider: provider,
            pending: active,
            resuming: true,
            folderTrustMode: folderTrustMode,
            initial: initial,
            authorizeFolder: authorizeFolder,
            verifyFolder: verifyFolder,
            authorizeHookReview: authorizeHookReview,
            authorize: authorize,
            onRevoke: { [weak self] action in
                await self?.revoke(action)
            },
            gate: gate,
            claim: claim,
            validate: validate,
            capture: capture,
            send: send
        )
        if handled != nil {
            settleTracker.reset()
        }
        return handled
    }
}

/// Menus may precede conversation discovery. Their keys never submit a message.
extension AgentPromptAction {
    struct HookReviewAuthorization: Sendable {
        let checkWrite: CheckWrite
        let markAttempted: @MainActor @Sendable () -> Void
    }

    typealias AuthorizeFolder = @Sendable (AgentProcessBinding) async throws -> Bool
    typealias AuthorizeHookReview = @MainActor @Sendable (AgentProcessBinding) async throws -> HookReviewAuthorization?
    typealias AuthorizeWrite = @Sendable () async throws -> AgentWorkflowWriteAuthorization
    typealias CheckWrite = @MainActor @Sendable () throws -> Void
    @TaskLocal static var hookReviewCheck: CheckWrite?

    struct Snapshot: Sendable {
        let binding: AgentProcessBinding
        let directory: String
        let terminal: AgentWorkflowTerminalCapture

        func matches(_ original: AgentWorkflowInstance, resuming: Bool) -> Bool {
            let screen = terminal
            return binding.paneID == original.paneID && binding.workspacePane.isSamePane(as: original.workspacePane)
                && binding.pluginID == original.pluginID && !binding.runtimeID.isEmpty
                && (resuming ? binding.runtimeID != original.processRuntimeID : binding.matches(original))
                && AgentFolderTrustPath.matches(directory, original.workingDirectory) && !screen.inCopyMode
                && (20...4_096).contains(screen.width) && (1...512).contains(screen.height)
                // Allow `cursorX == screen.width` for VT100 deferred-wrap right-margin
                // status rows (e.g. agy 1.6.x model footer); composer checks still require `< width`.
                && (0...screen.width).contains(screen.cursorX) && (0..<screen.height).contains(screen.cursorY)
        }
    }

    @MainActor
    static func composerInspection(_ terminal: AgentWorkflowTerminalCapture, provider: any AgentPromptProviding) -> AgentWorkflowComposerInspection.Result? {
        guard let workflow = provider as? any AgentWorkflowProviding else { return nil }
        return AgentWorkflowComposerInspection.inspect(terminal, composer: workflow.workflowComposer)
    }

    @MainActor
    static func composerReadiness(_ terminal: AgentWorkflowTerminalCapture, provider: any AgentPromptProviding) -> AgentWorkflowReadiness? {
        composerInspection(terminal, provider: provider)?.readiness
    }

    @MainActor
    static func isComposerAvailable(_ terminal: AgentWorkflowTerminalCapture, provider: any AgentPromptProviding) -> Bool {
        guard let state = composerReadiness(terminal, provider: provider) else { return false }
        return [.ready, .draft, .awaitingHuman].contains(state)
    }

    @MainActor
    static func handleIfPresent(
        original: AgentWorkflowInstance, provider: any AgentPromptProviding, pending: Set<Self>, resuming: Bool = true,
        folderTrustMode: AgentFolderTrustLaunchMode? = nil,
        initial: Snapshot? = nil,
        authorizeFolder: AuthorizeFolder? = nil,
        verifyFolder: AuthorizeFolder? = nil,
        authorizeHookReview: AuthorizeHookReview? = nil,
        authorize: @escaping @MainActor @Sendable (Self) async throws -> AgentWorkflowWriteAuthorization? = { _ in nil },
        onRevoke: (@MainActor @Sendable (Self) async -> Void)? = nil,
        gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim,
        validate: @escaping @MainActor @Sendable () async throws -> Void,
        capture: @escaping @MainActor @Sendable () async throws -> Snapshot?,
        send: @escaping @MainActor @Sendable (Self, Snapshot, AgentWorkflowInputGate.Claim, AgentWorkflowWriteAuthorization?) async throws -> Void
    ) async throws -> Self? {
        try Task.checkCancellation()
        try gate.validate(claim)
        guard claim.paneID == original.paneID else { throw AgentRestartError("The recovery terminal changed.") }
        let captured: Snapshot?
        if let initial {
            captured = initial
        } else {
            captured = try await capture()
        }
        guard let first = captured, first.matches(original, resuming: resuming) else { return nil }
        guard !isComposerAvailable(first.terminal, provider: provider) else { return nil }
        let lines = first.terminal.plainLines
        guard lines.count >= first.terminal.height else { return nil }
        let visible = Array(lines.prefix(first.terminal.height))
        guard let action = provider.promptAction(in: visible, directory: first.directory), pending.contains(action) else { return nil }
        if action == .skipFeedback {
            guard first.terminal.bracketedPaste != false else { return nil }
            if let workflow = provider as? any AgentWorkflowProviding {
                guard first.terminal.cursorX != workflow.workflowComposer.prompt.count || !first.terminal.cursorVisible else { return nil }
            }
        } else if action == .skipHookReview {
            guard authorizeHookReview != nil, first.terminal.bracketedPaste != false, !first.terminal.cursorVisible else { return nil }
        } else {
            guard !first.terminal.cursorVisible else { return nil }
        }
        let matchesFirst: @MainActor (Snapshot?) -> Bool = { candidate in
            guard
                let candidate, candidate.matches(original, resuming: resuming),
                candidate.binding.processID == first.binding.processID,
                candidate.binding.runtimeID == first.binding.runtimeID,
                candidate.terminal == first.terminal,
                !isComposerAvailable(candidate.terminal, provider: provider) else { return false }
            return true
        }
        if action == .trustFolder {
            guard
                pending.contains(.trustFolder), authorizeFolder != nil,
                let recognizer = provider as? any AgentStartupFolderTrustProviding,
                recognizer.isStartupFolderTrust(visible, directory: first.directory) else { return nil }
            let mode = folderTrustMode ?? (resuming || !original.conversationID.isEmpty ? .resume(conversationID: original.conversationID) : .fresh)
            // Once the full folder-trust menu is recognized, any failure during invocation inspection,
            // input-gate queueing/claim validation, authorization, re-capture, or send permanently revokes trust.
            do {
                @Dependency(WorkspaceAgentProcessClient.self) var processes
                let invocation = try await processes.invocation(first.binding.processID, first.binding.runtimeID)
                guard recognizer.isFolderTrustLaunch(invocation, mode: mode, directory: first.directory) else {
                    await onRevoke?(.trustFolder)
                    return nil
                }
                return try await gate.workflow(claim) { @MainActor in
                    try await validate()
                    let authorization = try await authorize(action)
                    try await validate()
                    // Slow readiness checks finish before folder authorization and final screen comparison.
                    guard let current = try await capture(), matchesFirst(current) else {
                        await onRevoke?(.trustFolder)
                        return nil
                    }
                    guard try await authorizeFolder?(current.binding) == true else {
                        await onRevoke?(.trustFolder)
                        return nil
                    }
                    try await validate()
                    if let verifyFolder {
                        guard try await verifyFolder(current.binding) else {
                            await onRevoke?(.trustFolder)
                            return nil
                        }
                    }
                    // Capture the final screen AFTER all async authorization/validation checks so no
                    // async suspension remains between final visible-text verification and dispatch.
                    // Directory ownership/ACL/inode safety is re-verified synchronously at dispatch inside `gate.perform`.
                    guard let final = try await capture(), matchesFirst(final) else {
                        await onRevoke?(.trustFolder)
                        return nil
                    }
                    try Task.checkCancellation()
                    try gate.validate(claim)
                    try await send(action, final, claim, authorization)
                    return action
                }
            } catch {
                await onRevoke?(.trustFolder)
                throw error
            }
        }
        return try await gate.workflow(claim) { @MainActor in
            try await validate()
            let authorization = try await authorize(action)
            try await validate()
            var hookAuth: HookReviewAuthorization?
            if action == .skipHookReview {
                guard let verified = try await authorizeHookReview?(first.binding) else { return nil }
                hookAuth = verified
            }
            // Slow readiness and native binding checks finish before the final menu comparison.
            guard let current = try await capture(), matchesFirst(current) else { return nil }
            try Task.checkCancellation()
            try gate.validate(claim)
            if let hookAuth {
                try hookAuth.checkWrite()
                hookAuth.markAttempted()
                try await Self.$hookReviewCheck.withValue(hookAuth.checkWrite) {
                    try await send(action, current, claim, authorization)
                }
            } else {
                try await send(action, current, claim, authorization)
            }
            return action
        }
    }

    @MainActor
    func send(
        _ snapshot: Snapshot, tmuxService: TmuxService, gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim,
        authorization: AgentWorkflowWriteAuthorization? = nil,
        checkingWorkflowAgent: AgentID? = nil,
        checkWrite: @escaping CheckWrite = { }
    ) async throws {
        let commands = try commands(paneID: snapshot.binding.paneID, capture: snapshot.terminal)
        let extraCheck = Self.hookReviewCheck
        try checkWrite()
        try extraCheck?()
        let result = try await tmuxService.runWorkspaceCommand(commands, target: snapshot.binding.paneID, identity: snapshot.binding.workspacePane) { launch in
            @Dependency(AgentSessionIdentityClient.self) var identities
            try Task.checkCancellation()
            try gate.perform(claim, checkingWorkflowAgent: checkingWorkflowAgent) {
                guard identities.runtimeID(snapshot.binding.processID) == snapshot.binding.runtimeID else {
                    throw AgentRestartError("The Agent process changed before handling its startup prompt.")
                }
                try checkWrite()
                try extraCheck?()
                if let authorization {
                    try authorization.perform(launch)
                } else {
                    try launch()
                }
            }
        }
        guard ![WorkspaceTerminalInputGuard.rejection, AgentWorkflowTmuxSubmission.rejection].contains(result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw AgentRestartError("The terminal changed before handling its prompt.")
        }
    }

    func commands(paneID: String, capture: AgentWorkflowTerminalCapture) throws -> [[String]] {
        let key: String
        switch self {
        case .skipFeedback:
            return try AgentWorkflowTmuxSubmission.guardedCommands(
                [["send-keys", "-t", paneID, "-l", "0"]], paneID: paneID, capture: capture
            )
        case .skipUpdate:
            key = "Escape"
        case .skipHookReview:
            guard capture.bracketedPaste != false else {
                throw AgentRestartError("Cannot safely verify the foreground Agent's input mode.")
            }
            key = "Escape"
        case .trustFolder:
            key = "Enter"
        }
        let command = capture.foregroundCommand
        guard
            !command.isEmpty, command.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
            }) else { throw AgentRestartError("The foreground Agent command could not be verified.") }
        var conditions = [
            "#{==:#{pane_current_command},\(command)}", "#{==:#{pane_in_mode},0}", "#{==:#{cursor_flag},0}",
            "#{==:#{cursor_x},\(capture.cursorX)}", "#{==:#{cursor_y},\(capture.cursorY)}",
            "#{==:#{pane_width},\(capture.width)}", "#{==:#{pane_height},\(capture.height)}",
        ]
        if self == .skipHookReview {
            conditions.insert(capture.bracketedPaste == nil ? "#{==:#{bracket_paste_flag},}" : "#{bracket_paste_flag}", at: 0)
        }
        if self == .trustFolder {
            conditions.append("#{==:#{alternate_on},1}")
        }
        let condition = conditions.dropFirst().reduce(conditions[0]) { "#{&&:\($0),\($1)}" }
        return [WorkspaceTerminalInputGuard.arguments(target: paneID, condition: condition, commands: [["send-keys", "-t", paneID, key]])]
    }
}
