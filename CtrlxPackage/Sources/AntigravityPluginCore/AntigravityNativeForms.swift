import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

enum AntigravityNativeFormPayload: Sendable, Equatable {
    case askUserQuestion([[PluginTmuxKey]])
    case permission(PermissionDecision, String?)
}

enum AntigravityNativeFormResponseState: Sendable, Equatable {
    case inFlight(String)
    case delivered(String, AntigravityNativeFormPayload)
    case uncertain(String)

    var requestID: String {
        switch self {
        case let .inFlight(id),
             let .delivered(id, _),
             let .uncertain(id): id
        }
    }
}

struct AntigravityNativeForm: Sendable {
    let baseRequestID: String
    var requestID: String
    let conversationID: String
    let sequence: UInt64
    let callID: String
    let nativeTool: String
    let permission: Bool
    let questions: AskUserQuestionRequest
    var permissionSignature: String?
    var permissionSuggestions: [PermissionSuggestionOption] = []
    var nativePermission: AntigravityNativePermissionContext?
    var nativeGeneration: Int?
    var provisionalSameSignature = false
    var expired = false
    var autoReview = false

    init(
        baseRequestID: String? = nil,
        requestID: String,
        conversationID: String,
        sequence: UInt64,
        callID: String,
        nativeTool: String,
        permission: Bool,
        questions: AskUserQuestionRequest,
        permissionSignature: String? = nil,
        permissionSuggestions: [PermissionSuggestionOption] = [],
        nativePermission: AntigravityNativePermissionContext? = nil,
        nativeGeneration: Int? = nil,
        provisionalSameSignature: Bool = false,
        expired: Bool = false,
        autoReview: Bool = false
    ) {
        self.baseRequestID = baseRequestID ?? requestID
        self.requestID = requestID
        self.conversationID = conversationID
        self.sequence = sequence
        self.callID = callID
        self.nativeTool = nativeTool
        self.permission = permission
        self.questions = questions
        self.permissionSignature = permissionSignature
        self.permissionSuggestions = permissionSuggestions
        self.nativePermission = nativePermission
        self.nativeGeneration = nativeGeneration
        self.provisionalSameSignature = provisionalSameSignature
        self.expired = expired
        self.autoReview = autoReview
    }
}

private struct PublishedNativePermission: Sendable {
    let base: PluginEvent
    let requestID: String
    let generation: Int
    let revision: Int
    let signature: String
    let provisionalSameSignature: Bool
    let provisionalFastPollUntil: ContinuousClock.Instant?
}

extension AntigravityPluginCore {
    func deferNativeForm(_ frame: IngressFrame, payload: [String: Any], event: String, pane: String, emit: @escaping @Sendable (PluginEvent) async -> Void) async -> Bool {
        let sequence = payload["sourceSequence"] as? UInt64 ?? 0
        if ["PreToolUse", "PostToolUse"].contains(event), sequence < (nativeFormSequences[pane] ?? 0) {
            return true
        }
        nativeFormSequences[pane] = max(sequence, nativeFormSequences[pane] ?? 0)
        if
            event == "PostToolUse", let form = nativeForms[pane], sequence >= form.sequence,
            (payload["toolCall"] as? [String: Any])?["id"] as? String == form.callID {
            formTasks.removeValue(forKey: pane)?.cancel()
            nativeForms.removeValue(forKey: pane)
            nativeFormResponses.removeValue(forKey: pane)
            let base = await sidecar.handleIngress(frame)
            var event = PluginEvent(pluginID: Self.pluginID, sessionID: form.conversationID, state: .working, tmuxPane: pane, projectPath: payload["cwd"] as? String, sourceSequence: sequence)
            event.resolvedQuestionIDs = base?.resolvedQuestionIDs
            await emit(event)
            return true
        }
        if ["SessionStart", "PreInvocation", "Stop"].contains(event), sequence >= (nativeForms[pane]?.sequence ?? 0) {
            formTasks.removeValue(forKey: pane)?.cancel()
            nativeForms.removeValue(forKey: pane)
            nativeFormResponses.removeValue(forKey: pane)
        }
        guard
            event == "PreToolUse", let host,
            let call = payload["toolCall"] as? [String: Any],
            let name = call["name"] as? String, ["ask_question", "run_command", "write_file", "edit_file"].contains(name),
            let callID = call["id"] as? String, !callID.isEmpty, let conversation = payload["conversationId"] as? String,
            let turn = payload["nativeTurnID"] as? String else { return false }
        let permission = name != "ask_question"
        let raw = (call["args"] as? [String: Any])?["questions"] as? [[String: Any]]
        guard let questions = permission ? AskUserQuestionRequest(questions: []) : raw.flatMap(Self.questions) else { return false }
        let baseRequestID = conversation + ":" + turn + ":" + callID
        if nativeForms[pane]?.baseRequestID == baseRequestID {
            return true
        }
        formTasks.removeValue(forKey: pane)?.cancel()
        let form = AntigravityNativeForm(baseRequestID: baseRequestID, requestID: baseRequestID, conversationID: conversation, sequence: payload["sourceSequence"] as? UInt64 ?? 0, callID: callID, nativeTool: name, permission: permission, questions: questions, nativePermission: permission ? .init(payload: payload, callID: callID, tool: name) : nil)
        nativeForms[pane] = form
        formTasks[pane] = Task { [weak self] in
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            var origin: PluginEventOrigin?
            var nextOriginCheck = ContinuousClock.now
            var cachedBase: PluginEvent?
            var published: PublishedNativePermission?
            var fastPolledRequestID: String?
            var fastPollUntil: ContinuousClock.Instant?
            var sawPromptCleared = false
            var sameSignatureWaited = 0
            var sawProvisionalClear = false
            while !Task.isCancelled {
                guard await self?.isCurrentNativeForm(baseRequestID: baseRequestID, pane: pane) == true else { return }
                let now = ContinuousClock.now
                if published != nil, let deliveredID = await self?.deliveredResponseRequestID(pane: pane), deliveredID != fastPolledRequestID {
                    fastPolledRequestID = deliveredID
                    fastPollUntil = now.advanced(by: .seconds(5))
                }
                let runOriginCheck = now >= nextOriginCheck
                var currentOrigin: PluginEventOrigin?
                if runOriginCheck {
                    let current = await host.eventOrigin(paneID: pane)
                    let panes = await host.agentPanesIfAvailable()
                    if
                        let current, current.pluginID != Self.pluginID || current.conversationID != conversation
                        || origin.map({ $0.runtimeID != current.runtimeID || !$0.workspacePane.isSamePane(as: current.workspacePane) }) == true {
                        await self?.retireNativeForm(baseRequestID: baseRequestID, pane: pane)
                        return
                    }
                    if let panes, !panes.contains(pane) {
                        await self?.retireNativeForm(baseRequestID: baseRequestID, pane: pane)
                        return
                    }
                    currentOrigin = current
                    origin = origin ?? current
                    nextOriginCheck = now.advanced(by: .seconds(1))
                }
                let inDeliveryFastPoll = fastPollUntil.map { now < $0 } ?? false
                let inProvisionalFastPoll = published?.provisionalSameSignature == true
                    && (sawProvisionalClear || (published?.provisionalFastPollUntil.map { now < $0 } ?? false))
                let awaitingFollowUp = sawPromptCleared || sameSignatureWaited > 0
                let checkNativeState = runOriginCheck || (published != nil && (inDeliveryFastPoll || inProvisionalFastPoll || awaitingFollowUp))
                var followUpPending = false
                if checkNativeState, let context = form.nativePermission {
                    @Dependency(AntigravityNativePermissionClient.self) var native
                    let state = await native.stepState(context, [])
                    switch state {
                    case .settled:
                        await self?.retireNativeForm(baseRequestID: baseRequestID, pane: pane)
                        return
                    case nil:
                        if await native.isSettled(context) {
                            await self?.retireNativeForm(baseRequestID: baseRequestID, pane: pane)
                            return
                        }
                    case let .pending(generation, _):
                        if let currentPublished = published {
                            if generation > currentPublished.generation {
                                await self?.markNativeFormExpired(pane: pane, requestID: currentPublished.requestID)
                            }
                            if await self?.isResponseInFlight(pane: pane) == false {
                                if generation == currentPublished.generation {
                                    await self?.bindNativeGenerationIfUnset(generation, baseRequestID: baseRequestID, pane: pane)
                                }
                                if generation > currentPublished.generation {
                                    followUpPending = true
                                    sawProvisionalClear = false
                                    if let lines = await host.terminalSnapshot(paneID: pane) {
                                        if Self.permissionDenyIndex(lines, tool: name) != nil {
                                            let visibleState = await native.stepState(context, lines)
                                            switch visibleState {
                                            case .settled:
                                                await self?.retireNativeForm(baseRequestID: baseRequestID, pane: pane)
                                                return
                                            case nil:
                                                break
                                            case let .pending(currentGen, visiblePrompt):
                                                guard currentGen > currentPublished.generation else { break }
                                                let signature = Self.permissionSignature(lines, tool: name)
                                                let provisional = visiblePrompt == .mismatched || (signature == currentPublished.signature && !sawPromptCleared)
                                                let ready = !provisional || sameSignatureWaited >= 3
                                                if ready {
                                                    let liveOrigin: PluginEventOrigin?
                                                    if let currentOrigin {
                                                        liveOrigin = currentOrigin
                                                    } else {
                                                        let refreshed = await host.eventOrigin(paneID: pane)
                                                        if
                                                            let refreshed, refreshed.pluginID != Self.pluginID || refreshed.conversationID != conversation
                                                            || origin.map({ $0.runtimeID != refreshed.runtimeID || !$0.workspacePane.isSamePane(as: refreshed.workspacePane) }) == true {
                                                            await self?.retireNativeForm(baseRequestID: baseRequestID, pane: pane)
                                                            return
                                                        }
                                                        origin = origin ?? refreshed
                                                        liveOrigin = refreshed
                                                    }
                                                    if
                                                        let liveOrigin,
                                                        let nextPublished = await self?.emitFollowUpNativePermission(
                                                            base: currentPublished.base,
                                                            form: form,
                                                            generation: currentGen,
                                                            revision: 0,
                                                            provisionalSameSignature: provisional,
                                                            pane: pane,
                                                            lines: lines,
                                                            origin: liveOrigin
                                                        ) {
                                                        published = nextPublished
                                                        sawPromptCleared = false
                                                        sameSignatureWaited = 0
                                                        fastPollUntil = nil
                                                        followUpPending = false
                                                    }
                                                } else {
                                                    sameSignatureWaited += 1
                                                }
                                            }
                                        } else {
                                            sawPromptCleared = true
                                            sameSignatureWaited = 0
                                        }
                                    }
                                } else if currentPublished.provisionalSameSignature, generation == currentPublished.generation {
                                    sawPromptCleared = false
                                    sameSignatureWaited = 0
                                    if await self?.hasNoResponseState(pane: pane) == false {
                                        published = .init(
                                            base: currentPublished.base,
                                            requestID: currentPublished.requestID,
                                            generation: currentPublished.generation,
                                            revision: currentPublished.revision,
                                            signature: currentPublished.signature,
                                            provisionalSameSignature: false,
                                            provisionalFastPollUntil: nil
                                        )
                                        await self?.confirmProvisionalNativeForm(baseRequestID: baseRequestID, pane: pane)
                                        sawProvisionalClear = false
                                    } else if let lines = await host.terminalSnapshot(paneID: pane) {
                                        if Self.permissionDenyIndex(lines, tool: name) != nil {
                                            let visibleState = await native.stepState(context, lines)
                                            switch visibleState {
                                            case .settled:
                                                await self?.retireNativeForm(baseRequestID: baseRequestID, pane: pane)
                                                return
                                            case nil:
                                                followUpPending = true
                                            case let .pending(currentGen, visiblePrompt):
                                                guard currentGen == generation else {
                                                    followUpPending = true
                                                    break
                                                }
                                                let signature = Self.permissionSignature(lines, tool: name)
                                                if signature != currentPublished.signature {
                                                    followUpPending = true
                                                    guard visiblePrompt != .mismatched else { break }
                                                    let liveOrigin: PluginEventOrigin?
                                                    if let currentOrigin {
                                                        liveOrigin = currentOrigin
                                                    } else {
                                                        let refreshed = await host.eventOrigin(paneID: pane)
                                                        if
                                                            let refreshed, refreshed.pluginID != Self.pluginID || refreshed.conversationID != conversation
                                                            || origin.map({ $0.runtimeID != refreshed.runtimeID || !$0.workspacePane.isSamePane(as: refreshed.workspacePane) }) == true {
                                                            await self?.retireNativeForm(baseRequestID: baseRequestID, pane: pane)
                                                            return
                                                        }
                                                        origin = origin ?? refreshed
                                                        liveOrigin = refreshed
                                                    }
                                                    if
                                                        let liveOrigin,
                                                        let nextPublished = await self?.emitFollowUpNativePermission(
                                                            base: currentPublished.base,
                                                            form: form,
                                                            generation: generation,
                                                            revision: currentPublished.revision + 1,
                                                            provisionalSameSignature: false,
                                                            pane: pane,
                                                            lines: lines,
                                                            origin: liveOrigin
                                                        ) {
                                                        published = nextPublished
                                                        sawProvisionalClear = false
                                                        fastPollUntil = nil
                                                        followUpPending = false
                                                    }
                                                } else if sawProvisionalClear, visiblePrompt != .mismatched {
                                                    published = .init(
                                                        base: currentPublished.base,
                                                        requestID: currentPublished.requestID,
                                                        generation: currentPublished.generation,
                                                        revision: currentPublished.revision,
                                                        signature: currentPublished.signature,
                                                        provisionalSameSignature: false,
                                                        provisionalFastPollUntil: nil
                                                    )
                                                    await self?.confirmProvisionalNativeForm(baseRequestID: baseRequestID, pane: pane)
                                                    sawProvisionalClear = false
                                                }
                                            }
                                        } else {
                                            sawProvisionalClear = true
                                            followUpPending = true
                                        }
                                    } else {
                                        // Preserve provisional tracking while terminal capture is unavailable (e.g. copy mode).
                                        followUpPending = true
                                    }
                                } else {
                                    sawPromptCleared = false
                                    sameSignatureWaited = 0
                                }
                            }
                        }
                    }
                }
                if published == nil, let lines = await host.terminalSnapshot(paneID: pane), permission ? Self.permissionDenyIndex(lines, tool: name) != nil : Self.questionPosition(lines, questions: questions) == 0 {
                    if !permission {
                        _ = await self?.emitNativeForm(frame, cachedBase: nil, form: form, pane: pane, lines: lines, emit: emit)
                        return
                    }
                    let outcome = await self?.emitNativeForm(frame, cachedBase: cachedBase, form: form, pane: pane, lines: lines, emit: emit)
                    if let base = outcome?.base {
                        cachedBase = base
                    }
                    published = outcome?.published
                    if published != nil, let deliveredID = await self?.deliveredResponseRequestID(pane: pane), deliveredID != fastPolledRequestID {
                        fastPolledRequestID = deliveredID
                        fastPollUntil = ContinuousClock.now.advanced(by: .seconds(5))
                    }
                }
                if !permission, ContinuousClock.now >= deadline {
                    // Preserve the question notification when inspection is unavailable.
                    await self?.emitNativeQuestionAlert(frame, baseRequestID: baseRequestID, pane: pane, emit: emit)
                    return
                }
                let sleepFast = if let currentPublished = published {
                    followUpPending
                        || (fastPollUntil.map { ContinuousClock.now < $0 } ?? false)
                        || (currentPublished.provisionalSameSignature
                            && (sawProvisionalClear || (currentPublished.provisionalFastPollUntil.map { ContinuousClock.now < $0 } ?? false)))
                } else {
                    cachedBase != nil || ContinuousClock.now < deadline
                }
                do {
                    try await Task.sleep(for: sleepFast ? .milliseconds(100) : .seconds(1))
                } catch { return }
            }
        }
        return true
    }

    private func isCurrentNativeForm(baseRequestID: String, pane: String) -> Bool {
        nativeForms[pane]?.baseRequestID == baseRequestID
    }

    private func isResponseInFlight(pane: String) -> Bool {
        if case .inFlight = nativeFormResponses[pane] {
            return true
        }
        return false
    }

    private func hasNoResponseState(pane: String) -> Bool {
        nativeFormResponses[pane] == nil
    }

    private func bindNativeGenerationIfUnset(_ generation: Int, baseRequestID: String, pane: String) {
        guard isCurrentNativeForm(baseRequestID: baseRequestID, pane: pane), nativeForms[pane]?.nativeGeneration == nil else { return }
        nativeForms[pane]?.nativeGeneration = generation
    }

    private func confirmProvisionalNativeForm(baseRequestID: String, pane: String) {
        guard isCurrentNativeForm(baseRequestID: baseRequestID, pane: pane) else { return }
        nativeForms[pane]?.provisionalSameSignature = false
    }

    private func markNativeFormExpired(pane: String, requestID: String) {
        guard nativeForms[pane]?.requestID == requestID else { return }
        nativeForms[pane]?.expired = true
    }

    private func isActiveNativeForm(pane: String, requestID: String) -> Bool {
        guard let form = nativeForms[pane] else { return false }
        return form.requestID == requestID && !form.expired
    }

    private func deliveredResponseRequestID(pane: String) -> String? {
        guard case let .delivered(requestID, _) = nativeFormResponses[pane] else { return nil }
        return requestID
    }

    private func retireNativeForm(baseRequestID: String, pane: String) {
        guard isCurrentNativeForm(baseRequestID: baseRequestID, pane: pane) else { return }
        nativeForms.removeValue(forKey: pane)
        nativeFormResponses.removeValue(forKey: pane)
        formTasks.removeValue(forKey: pane)
    }

    private func emitNativeQuestionAlert(_ frame: IngressFrame, baseRequestID: String, pane: String, emit: @Sendable (PluginEvent) async -> Void) async {
        guard !Task.isCancelled, nativeForms[pane]?.baseRequestID == baseRequestID else { return }
        let event = await sidecar.handleIngress(frame)
        guard !Task.isCancelled, nativeForms[pane]?.baseRequestID == baseRequestID else { return }
        nativeForms.removeValue(forKey: pane)
        formTasks.removeValue(forKey: pane)
        if let event {
            await emit(event)
        }
    }

    private func emitNativeForm(
        _ frame: IngressFrame,
        cachedBase: PluginEvent?,
        form: AntigravityNativeForm,
        pane: String,
        lines: [String],
        emit: @Sendable (PluginEvent) async -> Void
    ) async -> (base: PluginEvent, published: PublishedNativePermission?)? {
        let base: PluginEvent
        if let cachedBase {
            guard !Task.isCancelled, nativeForms[pane]?.baseRequestID == form.baseRequestID else { return nil }
            base = cachedBase
        } else {
            guard
                !Task.isCancelled, nativeForms[pane]?.baseRequestID == form.baseRequestID,
                let translated = await sidecar.handleIngress(frame),
                !Task.isCancelled, nativeForms[pane]?.baseRequestID == form.baseRequestID else { return nil }
            base = translated
        }
        if !form.permission {
            formTasks.removeValue(forKey: pane)
            await emit(.init(
                pluginID: Self.pluginID,
                sessionID: form.conversationID,
                state: .awaitingReplies(form.questions, requestID: form.requestID),
                notification: base.notification,
                tmuxPane: pane,
                projectPath: base.projectPath,
                workflowBridgeVersion: base.workflowBridgeVersion,
                sourceSequence: base.sourceSequence
            ))
            return (base: base, published: nil)
        }
        // Re-snapshot after sidecar translation so a prompt that advanced while suspended is never paired with stale menu text.
        let currentLines: [String]
        if cachedBase == nil {
            guard let refreshed = await host?.terminalSnapshot(paneID: pane) else {
                return (base: base, published: nil)
            }
            guard !Task.isCancelled, isCurrentNativeForm(baseRequestID: form.baseRequestID, pane: pane) else { return nil }
            currentLines = refreshed
        } else {
            currentLines = lines
        }
        guard
            Self.permissionDenyIndex(currentLines, tool: form.nativeTool) != nil,
            let signature = Self.permissionSignature(currentLines, tool: form.nativeTool) else {
            return (base: base, published: nil)
        }
        let suggestions = Self.permissionSuggestions(currentLines, tool: form.nativeTool)
        @Dependency(AntigravityNativePermissionClient.self) var native
        let boundGeneration: Int?
        let visiblePrompt: AntigravityNativePromptMatch
        let autoReview: Bool
        if let context = form.nativePermission {
            if let inspect = native.inspect {
                let inspected = await inspect(context, currentLines)
                switch inspected.stepState {
                case .settled:
                    retireNativeForm(baseRequestID: form.baseRequestID, pane: pane)
                    return (base: base, published: nil)
                case let .pending(generation, match):
                    boundGeneration = generation
                    visiblePrompt = match
                case nil:
                    boundGeneration = nil
                    visiblePrompt = .unverifiable
                }
                autoReview = inspected.isAutoReview
            } else {
                switch await native.stepState(context, currentLines) {
                case .settled:
                    retireNativeForm(baseRequestID: form.baseRequestID, pane: pane)
                    return (base: base, published: nil)
                case let .pending(generation, match):
                    boundGeneration = generation
                    visiblePrompt = match
                case nil:
                    boundGeneration = nil
                    visiblePrompt = .unverifiable
                }
                autoReview = await native.isAutoReview(context, currentLines)
            }
        } else {
            boundGeneration = nil
            visiblePrompt = .unverifiable
            autoReview = false
        }
        guard !Task.isCancelled, isCurrentNativeForm(baseRequestID: form.baseRequestID, pane: pane) else { return nil }
        guard
            let confirmedLines = await host?.terminalSnapshot(paneID: pane),
            Self.permissionSignature(confirmedLines, tool: form.nativeTool) == signature else {
            return (base: base, published: nil)
        }
        guard !Task.isCancelled, isCurrentNativeForm(baseRequestID: form.baseRequestID, pane: pane) else { return nil }
        let provisional = visiblePrompt == .mismatched
        nativeForms[pane]?.permissionSignature = signature
        nativeForms[pane]?.permissionSuggestions = suggestions
        nativeForms[pane]?.nativeGeneration = boundGeneration
        nativeForms[pane]?.provisionalSameSignature = provisional
        nativeForms[pane]?.expired = false
        nativeForms[pane]?.autoReview = autoReview
        await emit(.init(
            pluginID: Self.pluginID,
            sessionID: form.conversationID,
            state: .awaitingPermission(.init(title: form.nativeTool == "run_command" ? "Run command" : "Change file", description: Self.permissionDescription(currentLines, tool: form.nativeTool), isAutoApprovable: autoReview, suggestions: suggestions), requestID: form.requestID),
            notification: base.notification ?? .init(title: "Antigravity", body: "An action needs your permission.", kind: .approval),
            tmuxPane: pane,
            projectPath: base.projectPath,
            workflowBridgeVersion: base.workflowBridgeVersion,
            sourceSequence: base.sourceSequence
        ))
        guard isCurrentNativeForm(baseRequestID: form.baseRequestID, pane: pane) else { return nil }
        return (
            base: base,
            published: .init(
                base: base,
                requestID: form.requestID,
                generation: boundGeneration ?? 0,
                revision: 0,
                signature: signature,
                provisionalSameSignature: provisional,
                provisionalFastPollUntil: provisional ? ContinuousClock.now.advanced(by: .seconds(2)) : nil
            )
        )
    }

    private func emitFollowUpNativePermission(
        base: PluginEvent,
        form: AntigravityNativeForm,
        generation: Int,
        revision: Int,
        provisionalSameSignature: Bool,
        pane: String,
        lines: [String],
        origin: PluginEventOrigin
    ) async -> PublishedNativePermission? {
        guard
            !Task.isCancelled,
            let host,
            isCurrentNativeForm(baseRequestID: form.baseRequestID, pane: pane),
            revision == 0 ? !isResponseInFlight(pane: pane) : hasNoResponseState(pane: pane),
            let signature = Self.permissionSignature(lines, tool: form.nativeTool) else { return nil }
        var effectiveProvisional = provisionalSameSignature
        if let context = form.nativePermission {
            @Dependency(AntigravityNativePermissionClient.self) var native
            switch await native.stepState(context, lines) {
            case .settled:
                retireNativeForm(baseRequestID: form.baseRequestID, pane: pane)
                return nil
            case let .pending(currentGeneration, visiblePrompt):
                guard currentGeneration == generation else { return nil }
                if revision > 0, visiblePrompt == .mismatched {
                    return nil
                }
                if visiblePrompt == .mismatched {
                    effectiveProvisional = true
                }
            case nil:
                return nil
            }
        }
        guard
            !Task.isCancelled,
            isCurrentNativeForm(baseRequestID: form.baseRequestID, pane: pane),
            revision == 0 ? !isResponseInFlight(pane: pane) : hasNoResponseState(pane: pane) else { return nil }
        let nextRequestID = revision == 0 ? "\(form.baseRequestID):\(generation)" : "\(form.baseRequestID):\(generation):\(revision)"
        let suggestions = Self.permissionSuggestions(lines, tool: form.nativeTool)
        nativeForms[pane]?.requestID = nextRequestID
        nativeForms[pane]?.permissionSignature = signature
        nativeForms[pane]?.permissionSuggestions = suggestions
        nativeForms[pane]?.nativeGeneration = generation
        nativeForms[pane]?.provisionalSameSignature = effectiveProvisional
        nativeForms[pane]?.expired = false
        nativeForms[pane]?.autoReview = false
        nativeFormResponses.removeValue(forKey: pane)
        await host.emit(.init(
            pluginID: Self.pluginID,
            sessionID: form.conversationID,
            state: .awaitingPermission(.init(title: form.nativeTool == "run_command" ? "Run command" : "Change file", description: Self.permissionDescription(lines, tool: form.nativeTool), isAutoApprovable: false, suggestions: suggestions), requestID: nextRequestID),
            notification: .init(title: "Antigravity", body: "An action needs your permission.", kind: .approval),
            tmuxPane: pane,
            projectPath: base.projectPath,
            sourceSequence: nextObservedSequence()
        ), origin: origin)
        guard isCurrentNativeForm(baseRequestID: form.baseRequestID, pane: pane) else { return nil }
        return .init(
            base: base,
            requestID: nextRequestID,
            generation: generation,
            revision: revision,
            signature: signature,
            provisionalSameSignature: effectiveProvisional,
            provisionalFastPollUntil: effectiveProvisional ? ContinuousClock.now.advanced(by: .seconds(2)) : nil
        )
    }

    static func questions(_ raw: [[String: Any]]) -> AskUserQuestionRequest? {
        guard !raw.isEmpty, raw.count <= 8 else { return nil }
        var questions: [AskUserQuestionRequest.Question] = []
        for (index, value) in raw.enumerated() {
            guard
                let question = value["question"] as? String, !question.isEmpty, question.utf8.count <= 4_096,
                let options = value["options"] as? [String], options.count <= 20,
                options.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1_024 }) else { return nil }
            questions.append(.init(id: "q\(index)", question: question, header: "", options: options.enumerated().map {
                .init(id: "q\(index)-o\($0.offset)", label: $0.element, description: "")
            }, multiSelect: value["is_multi_select"] as? Bool ?? false))
        }
        return .init(questions: questions)
    }

    static func permissionDescription(_ lines: [String], tool: String) -> String {
        let endTitle = permissionTitle(tool: tool)
        guard let end = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == endTitle }) else { return "Review this action in the Antigravity terminal." }
        let start: Int = if tool == "run_command", let marker = lines[..<end].lastIndex(where: { $0.contains("Requesting permission for:") }) {
            marker + 1
        } else if let rule = lines[..<end].lastIndex(where: { !$0.isEmpty && $0.allSatisfy { $0 == "─" } }) {
            rule + 1
        } else {
            max(0, end - 8)
        }
        let text = lines[start..<end].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.prefix(2_000)) + "\n\nReview the full command or diff in the terminal if it is truncated."
    }

    static func permissionDenyIndex(_ lines: [String], tool: String) -> Int? {
        if tool == "run_command", isCommandPermission(lines) {
            return 3
        }
        if tool == "write_file", lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "Allow creation of this file?" }), lines.contains(where: { $0.contains("1. Yes, allow creation") }), lines.contains(where: { $0.contains("2. No, deny creation") }) {
            return 1
        }
        if tool == "edit_file", lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "Accept this file edit?" }), lines.contains(where: { $0.contains("1. Yes, accept this change") }), lines.contains(where: { $0.contains("2. No, reject this change") }) {
            return 1
        }
        return nil
    }

    private static func permissionTitle(tool: String) -> String {
        switch tool {
        case "run_command": "Run this command?"
        case "edit_file": "Accept this file edit?"
        default: "Allow creation of this file?"
        }
    }

    static func isCommandPermission(_ lines: [String]) -> Bool {
        lines.contains { $0.trimmingCharacters(in: .whitespaces) == "Run this command?" }
            && lines.contains { $0.contains("1. Yes, run command") }
            && lines.contains { $0.contains("4. No, cancel") }
    }

    static func permissionSignature(_ lines: [String], tool: String) -> String? {
        guard let denyIndex = permissionDenyIndex(lines, tool: tool) else { return nil }
        let title = permissionTitle(tool: tool)
        guard let end = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == title }) else { return nil }
        var start = lines[..<end].lastIndex(where: { $0.contains("Requesting permission for:") || (!$0.isEmpty && $0.allSatisfy { $0 == "─" }) }) ?? 0
        if tool == "run_command", let reason = lines[..<start].lastIndex(where: { $0.hasPrefix("Reason:") }) {
            start = reason
        }
        let footer = lines[(end + 1)...].firstIndex(where: { $0.contains("↑/↓ Navigate") }) ?? lines.endIndex
        return (start..<footer).map { index in
            let line = lines[index]
            guard index > end else { return line }
            let text = line.trimmingCharacters(in: .whitespaces)
            let option = text.hasPrefix("> ") ? String(text.dropFirst(2)) : text
            // Only numbered menu rows have selection decoration; payload whitespace is meaningful.
            return (1...(denyIndex + 1)).contains(where: { option.hasPrefix("\($0). ") }) ? option : line
        }.joined(separator: "\n")
    }

    static func permissionSuggestions(_ lines: [String], tool: String) -> [PermissionSuggestionOption] {
        guard tool == "run_command", isCommandPermission(lines) else { return [] }
        let values = lines.map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "> ", with: "") }
        var suggestions: [PermissionSuggestionOption] = []
        if let line = values.first(where: { $0.hasPrefix("2. Yes, and always allow in this conversation for commands that start with '") }), line.last == "'" {
            suggestions.append(.init(id: "native-choice-2", label: "Allow for this conversation", detail: String(line.dropFirst(3).prefix(2_000))))
        }
        if let line = values.first(where: { $0.hasPrefix("3. Yes, and always allow for commands that start with '") && $0.hasSuffix("' (Persist to settings.json)") }) {
            suggestions.append(.init(id: "native-choice-3", label: "Always allow (save rule)", detail: String(line.dropFirst(3).prefix(2_000))))
        }
        return suggestions
    }

    static func questionPosition(_ lines: [String], questions: AskUserQuestionRequest) -> Int? {
        guard
            lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "Question" }),
            lines.contains(where: { $0.contains("esc Skip") || ($0.contains("↑/↓ Navigate") && $0.contains("enter Select")) }) else { return nil }
        return questions.questions.indices.first { index in
            let prefix = "Question \(index + 1)/\(questions.questions.count): "
            guard let start = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(prefix) }) else { return false }
            var expected = (prefix + questions.questions[index].question).split(whereSeparator: \.isWhitespace).joined(separator: " ")[...]
            for line in lines[start...] {
                let segment = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard !segment.isEmpty, expected.hasPrefix(segment) else { return false }
                expected.removeFirst(segment.count)
                while expected.first?.isWhitespace == true {
                    expected.removeFirst()
                }
                if expected.isEmpty {
                    return true
                }
            }
            return false
        }
    }

    func deliverNativeForm(sessionID: String, requestID: String, _ response: AgentResponse) async -> Bool {
        guard nativeForms[sessionID]?.requestID == requestID else { return false }
        do {
            try await deliverVerifiedNativeForm(sessionID: sessionID, requestID: requestID, response)
        } catch {
            await host?.log(.init(level: .warn, message: error.localizedDescription))
        }
        return true
    }

    func deliverVerifiedNativeForm(sessionID: String, requestID: String, _ response: AgentResponse) async throws {
        guard let form = nativeForms[sessionID], form.requestID == requestID else {
            throw AgentWorkflowError("This Antigravity request is no longer active. Refresh or check Terminal.")
        }
        if form.permission {
            try await deliverVerifiedNativePermission(form, pane: sessionID, response: response)
            return
        }
        guard
            case let .askUserQuestion(answers) = response,
            answers.count == form.questions.questions.count,
            Set(answers.map(\.questionID)).count == answers.count else {
            throw AgentWorkflowError("Select a valid answer for each Antigravity question and try again.")
        }
        let validatedKeys: [[PluginTmuxKey]] = try form.questions.questions.map { question in
            guard let answer = answers.first(where: { $0.questionID == question.id }) else {
                throw AgentWorkflowError("Select a valid answer for each Antigravity question and try again.")
            }
            return try Self.validatedAnswerKeys(answer, question: question)
        }
        let payload = AntigravityNativeFormPayload.askUserQuestion(validatedKeys)
        if try checkExistingResponseState(sessionID: sessionID, requestID: requestID, payload: payload) {
            return
        }
        guard let host else {
            throw AgentWorkflowError("The Antigravity terminal is unavailable. Open Terminal to answer.")
        }
        for (index, question) in form.questions.questions.enumerated() {
            let keys = validatedKeys[index]
            let lines = await host.terminalSnapshot(paneID: sessionID)
            guard nativeForms[sessionID]?.requestID == requestID else {
                throw AgentWorkflowError("This Antigravity request is no longer active. Refresh or check Terminal.")
            }
            if index == 0, try checkExistingResponseState(sessionID: sessionID, requestID: requestID, payload: payload) {
                return
            }
            guard
                let lines,
                Self.questionPosition(lines, questions: form.questions) == index,
                !lines.contains(where: { $0.contains("[x]") }),
                let marker = Self.selectedMenuIndex(lines), marker <= question.options.count + 1 else {
                if index > 0 {
                    markNativeFormUncertain(pane: sessionID, requestID: requestID)
                    throw AgentWorkflowError("Antigravity received earlier answers, but a later question could not be delivered. Complete it in Terminal.")
                }
                throw AgentWorkflowError("Antigravity question changed. Complete the current question in its terminal.")
            }
            if index == 0 {
                nativeFormResponses[sessionID] = .inFlight(requestID)
            }
            let delivery = await host.sendNativeFormKeys(sessionID: sessionID, Self.paced(Array(repeating: .up, count: marker - 1) + keys))
            switch delivery {
            case .delivered:
                break
            case .notWritten:
                if index == 0 {
                    clearInFlightResponse(pane: sessionID, requestID: requestID)
                    throw AgentWorkflowError("Could not deliver your answers to the Antigravity terminal. Try submitting again.")
                }
                markNativeFormUncertain(pane: sessionID, requestID: requestID)
                throw AgentWorkflowError("Antigravity received earlier answers, but a later question could not be delivered. Complete it in Terminal.")
            case .uncertain:
                markNativeFormUncertain(pane: sessionID, requestID: requestID)
                throw AgentWorkflowError("Your answers may have been partially sent to the Antigravity terminal. Check Terminal before retrying.")
            }
            if index + 1 < form.questions.questions.count {
                let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                while ContinuousClock.now < deadline {
                    if let lines = await host.terminalSnapshot(paneID: sessionID), Self.questionPosition(lines, questions: form.questions) == index + 1 {
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
        }
        if nativeForms[sessionID]?.requestID == requestID {
            nativeFormResponses[sessionID] = .delivered(requestID, payload)
        }
    }

    private func checkExistingResponseState(
        sessionID: String,
        requestID: String,
        payload: AntigravityNativeFormPayload
    ) throws -> Bool {
        guard let existing = nativeFormResponses[sessionID], existing.requestID == requestID else { return false }
        switch existing {
        case let .delivered(_, deliveredPayload):
            guard deliveredPayload == payload else {
                throw AgentWorkflowError("This Antigravity request was already answered with a different response. Refresh or check Terminal.")
            }
            return true
        case .inFlight:
            throw AgentWorkflowError("A response for this Antigravity request is already being delivered.")
        case .uncertain:
            throw AgentWorkflowError("A previous response may have been partially sent to the Antigravity terminal. Check Terminal before retrying.")
        }
    }

    private func clearInFlightResponse(pane: String, requestID: String) {
        if nativeForms[pane]?.requestID == requestID, nativeFormResponses[pane] == .inFlight(requestID) {
            nativeFormResponses.removeValue(forKey: pane)
        }
    }

    private func markNativeFormUncertain(pane: String, requestID: String) {
        if nativeForms[pane]?.requestID == requestID {
            nativeFormResponses[pane] = .uncertain(requestID)
        }
    }

    public func autoApprovePermission(sessionID: String, requestID: String) async -> Bool {
        guard
            isActiveNativeForm(pane: sessionID, requestID: requestID),
            let form = nativeForms[sessionID],
            form.permission, form.nativeTool == "run_command", form.autoReview, (form.nativeGeneration ?? 0) == 0 else { return false }
        return await deliverAutomaticPermission(form, pane: sessionID)
    }

    private func deliverAutomaticPermission(_ form: AntigravityNativeForm, pane: String) async -> Bool {
        let requestID = form.requestID
        guard
            let host,
            let lines = await host.terminalSnapshot(paneID: pane), let denyIndex = Self.permissionDenyIndex(lines, tool: form.nativeTool),
            let signature = form.permissionSignature, signature == Self.permissionSignature(lines, tool: form.nativeTool),
            let cursor = Self.selectedMenuIndex(lines), cursor <= denyIndex + 1,
            isActiveNativeForm(pane: pane, requestID: requestID), nativeFormResponses[pane]?.requestID != requestID else { return false }
        @Dependency(AntigravityNativePermissionClient.self) var native
        guard
            cursor == 1, let context = form.nativePermission, await native.isAutoReview(context, lines),
            !Task.isCancelled, isActiveNativeForm(pane: pane, requestID: requestID), nativeFormResponses[pane]?.requestID != requestID else { return false }
        // A user may amend the native menu while its persisted cause is read.
        guard
            let current = await host.terminalSnapshot(paneID: pane),
            Self.permissionSignature(current, tool: form.nativeTool) == signature,
            Self.selectedMenuIndex(current) == cursor,
            isActiveNativeForm(pane: pane, requestID: requestID), nativeFormResponses[pane]?.requestID != requestID else { return false }
        nativeFormResponses[pane] = .inFlight(requestID)
        let delivered = await host.sendPermissionKeys(sessionID: pane, [.enter])
        if delivered {
            if nativeForms[pane]?.requestID == requestID {
                nativeFormResponses[pane] = .delivered(requestID, .permission(.allow, nil))
            }
        } else {
            clearInFlightResponse(pane: pane, requestID: requestID)
        }
        return delivered
    }

    private func deliverVerifiedNativePermission(_ form: AntigravityNativeForm, pane: String, response: AgentResponse) async throws {
        let requestID = form.requestID
        guard !form.expired else {
            throw AgentWorkflowError("This Antigravity request is no longer active. Refresh or check Terminal.")
        }
        guard case let .permission(decision, suggestionID) = response else {
            throw AgentWorkflowError("Invalid response for this Antigravity permission request.")
        }
        if case .denyWithFeedback = decision {
            throw AgentWorkflowError("Antigravity native approvals do not support custom deny feedback. Use Deny or review in Terminal.")
        }
        let canonicalSuggestion: String?
        switch decision {
        case .allow:
            if let suggestionID {
                guard
                    form.permissionSuggestions.contains(where: { $0.id == suggestionID }),
                    let choice = Int(suggestionID.dropFirst("native-choice-".count)), (2...3).contains(choice) else {
                    throw AgentWorkflowError("The selected Antigravity approval option is no longer available. Refresh or review in Terminal.")
                }
                canonicalSuggestion = suggestionID
            } else {
                canonicalSuggestion = nil
            }
        case .deny:
            canonicalSuggestion = nil
        case .denyWithFeedback:
            throw AgentWorkflowError("Antigravity native approvals do not support custom deny feedback. Use Deny or review in Terminal.")
        }
        let payload = AntigravityNativeFormPayload.permission(decision, canonicalSuggestion)
        if try checkExistingResponseState(sessionID: pane, requestID: requestID, payload: payload) {
            return
        }
        guard let host else {
            throw AgentWorkflowError("The Antigravity terminal is unavailable. Open Terminal to review this approval.")
        }
        guard
            let lines = await host.terminalSnapshot(paneID: pane),
            let denyIndex = Self.permissionDenyIndex(lines, tool: form.nativeTool),
            let signature = form.permissionSignature, signature == Self.permissionSignature(lines, tool: form.nativeTool),
            let cursor = Self.selectedMenuIndex(lines), cursor <= denyIndex + 1 else {
            throw AgentWorkflowError("The Antigravity permission prompt in the terminal changed or could not be verified. Open Terminal to review it.")
        }
        let target: Int
        switch decision {
        case .allow:
            if let suggestionID = canonicalSuggestion {
                guard
                    Self.permissionSuggestions(lines, tool: form.nativeTool).contains(where: { $0.id == suggestionID }),
                    let choice = Int(suggestionID.dropFirst("native-choice-".count)), (2...3).contains(choice) else {
                    throw AgentWorkflowError("The selected Antigravity approval option is no longer available. Refresh or review in Terminal.")
                }
                target = choice - 1
            } else {
                target = 0
            }
        case .deny: target = denyIndex
        case .denyWithFeedback:
            throw AgentWorkflowError("Antigravity native approvals do not support custom deny feedback. Use Deny or review in Terminal.")
        }
        if let context = form.nativePermission {
            @Dependency(AntigravityNativePermissionClient.self) var native
            switch await native.stepState(context, lines) {
            case .settled:
                markNativeFormExpired(pane: pane, requestID: requestID)
                throw AgentWorkflowError("This Antigravity request is no longer active. Refresh or check Terminal.")
            case let .pending(currentGeneration, visiblePrompt):
                if let expectedGeneration = form.nativeGeneration {
                    guard currentGeneration == expectedGeneration else {
                        markNativeFormExpired(pane: pane, requestID: requestID)
                        throw AgentWorkflowError("This Antigravity request is no longer active. Refresh or check Terminal.")
                    }
                } else if currentGeneration > 0 {
                    markNativeFormExpired(pane: pane, requestID: requestID)
                    throw AgentWorkflowError("This Antigravity request is no longer active. Refresh or check Terminal.")
                } else {
                    bindNativeGenerationIfUnset(currentGeneration, baseRequestID: form.baseRequestID, pane: pane)
                }
                if visiblePrompt == .mismatched {
                    throw AgentWorkflowError("The Antigravity permission prompt is still updating. Refresh or review in Terminal.")
                }
                if form.provisionalSameSignature, visiblePrompt != .matched {
                    throw AgentWorkflowError("The Antigravity permission prompt is still updating. Refresh or review in Terminal.")
                }
            case nil:
                if await native.isSettled(context) {
                    markNativeFormExpired(pane: pane, requestID: requestID)
                    throw AgentWorkflowError("This Antigravity request is no longer active. Refresh or check Terminal.")
                }
                if form.nativeGeneration != nil || form.provisionalSameSignature {
                    throw AgentWorkflowError("Could not verify the current Antigravity permission state. Try submitting again or review in Terminal.")
                }
            }
            guard
                let currentLines = await host.terminalSnapshot(paneID: pane),
                let currentDenyIndex = Self.permissionDenyIndex(currentLines, tool: form.nativeTool),
                Self.permissionSignature(currentLines, tool: form.nativeTool) == signature,
                Self.selectedMenuIndex(currentLines) == cursor,
                currentDenyIndex == denyIndex else {
                throw AgentWorkflowError("The Antigravity permission prompt in the terminal changed or could not be verified. Open Terminal to review it.")
            }
        }
        guard isActiveNativeForm(pane: pane, requestID: requestID) else {
            throw AgentWorkflowError("This Antigravity request is no longer active. Refresh or check Terminal.")
        }
        if try checkExistingResponseState(sessionID: pane, requestID: requestID, payload: payload) {
            return
        }
        nativeFormResponses[pane] = .inFlight(requestID)
        let delivery = await host.sendNativeFormKeys(sessionID: pane, Self.paced(Array(repeating: .up, count: cursor - 1) + Array(repeating: .down, count: target) + [.enter]))
        switch delivery {
        case .delivered:
            if nativeForms[pane]?.requestID == requestID {
                nativeFormResponses[pane] = .delivered(requestID, payload)
            }
        case .notWritten:
            clearInFlightResponse(pane: pane, requestID: requestID)
            throw AgentWorkflowError("Could not deliver your approval to the Antigravity terminal. Try submitting again.")
        case .uncertain:
            markNativeFormUncertain(pane: pane, requestID: requestID)
            throw AgentWorkflowError("Your approval may have been partially sent to the Antigravity terminal. Check Terminal before retrying.")
        }
    }

    static func selectedMenuIndex(_ lines: [String]) -> Int? {
        guard
            let line = lines.last(where: { $0.hasPrefix("> ") }),
            let index = line.dropFirst(2).split(separator: ".").first.flatMap({ Int($0) }), (1...21).contains(index) else { return nil }
        return index
    }

    private static func paced(_ keys: [PluginTmuxKey]) -> [PluginTmuxKey] {
        keys.enumerated().flatMap { $0.offset == 0 ? [$0.element] : [.delay(50), $0.element] }
    }

    static func answerKeys(_ answer: QuestionAnswer, question: AskUserQuestionRequest.Question) -> [PluginTmuxKey]? {
        try? validatedAnswerKeys(answer, question: question)
    }

    static func validatedAnswerKeys(_ answer: QuestionAnswer, question: AskUserQuestionRequest.Question) throws -> [PluginTmuxKey] {
        let selected = answer.selectedOptionIDs
        guard Set(selected).count == selected.count, selected.allSatisfy({ id in question.options.contains { $0.id == id } }) else {
            throw AgentWorkflowError("Select a valid answer for each Antigravity question and try again.")
        }
        let indices = question.options.indices.filter { selected.contains(question.options[$0].id) }
        let custom = answer.freeText.flatMap { $0.isEmpty ? nil : $0 }
        guard question.multiSelect || (custom == nil ? indices.count == 1 : indices.isEmpty) else {
            throw AgentWorkflowError("Select a valid answer for each Antigravity question and try again.")
        }
        if let custom {
            guard !custom.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw AgentWorkflowError("Antigravity custom answers must be a single line without control characters. Edit your answer and try again.")
            }
            guard custom.utf8.count <= 4_096 else {
                throw AgentWorkflowError("Antigravity custom answers must be 4,096 bytes or fewer. Shorten your answer and try again.")
            }
        }
        var keys: [PluginTmuxKey] = []
        var cursor = 0
        for index in indices {
            keys += Array(repeating: .down, count: index - cursor)
            if question.multiSelect {
                keys.append(.space)
            }
            cursor = index
        }
        if let custom {
            return keys + Array(repeating: .down, count: question.options.count - cursor) + [.enter, .text(custom), .enter]
        }
        return keys + [.enter]
    }
}
