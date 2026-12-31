import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxServerRuntime
import CtrlxCommon
import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentModelStatusBar: View {
    let hostID: String?
    let paneID: String
    let isVisible: Bool
    var compactPicker: Binding<Bool>?
    var expectedInstance: AgentWorkflowInstance?
    var modelRequest: (@MainActor (AgentModelControls) async throws -> AgentModelSnapshot)?
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(MirrorWindowManager.self) private var windowManager
    @Environment(AppSettings.self) private var settings
    @State private var snapshot: AgentModelSnapshot?
    @State private var error: String?
    @State private var changeError: String?
    @State private var refreshing = false
    @State private var confirmed = false
    @State private var awaitingStartupConfirmation = false
    @State private var showsCustomization = false
    @State private var refreshGeneration = 0
    @State private var reads = AgentModelReadRequests()
    @State private var shortcutWrite: Task<Void, Never>?
    @State private var pendingShortcuts: (id: UUID, key: AgentModelPreferences.Key, hidden: AgentModelShortcuts)?
    @State private var shortcutError: String?

    private var changing: Bool {
        displayKey.map { coordinator.agentModelSwitches.isSwitching($0) } ?? false
    }

    private var hasUnconfirmedTargetConversation: Bool {
        guard let expected = displayKey?.conversationID else { return false }
        return snapshot?.conversationID != expected
    }

    static func matchesExpectedInstance(_ pane: PaneState, expected: AgentWorkflowInstance) -> Bool {
        guard
            let identity = pane.workspaceIdentity,
            let pluginID = pane.agentSession?.pluginID,
            identity.isSamePane(as: expected.workspacePane),
            pluginID == expected.pluginID,
            pane.agentSession?.processRuntimeID == expected.processRuntimeID else {
            return false
        }
        let durable = pane.claudeSessionID ?? ""
        let control = pane.verifiedControlConversationID
        if expected.conversationID.isEmpty {
            return durable.isEmpty
        }
        if let control, !durable.isEmpty, control != durable {
            return false
        }
        return durable == expected.conversationID || control == expected.conversationID
    }

    private var displayKey: AgentModelDisplayCache.Key? {
        if modelRequest != nil, let expectedInstance {
            return .init(hostID: hostID ?? "local", pane: expectedInstance.workspacePane, pluginID: expectedInstance.pluginID, runtimeID: expectedInstance.processRuntimeID, conversationID: expectedInstance.conversationID)
        }
        guard let pane, let identity = pane.workspaceIdentity, let pluginID = pane.agentSession?.pluginID else { return nil }
        if let expectedInstance, !Self.matchesExpectedInstance(pane, expected: expectedInstance) {
            return nil
        }
        return .init(
            hostID: hostID ?? "local",
            pane: identity,
            pluginID: pluginID,
            runtimeID: pane.agentSession?.processRuntimeID,
            conversationID: pane.effectiveControlConversationID
        )
    }

    private var pane: PaneState? {
        if let hostID {
            return coordinator.remoteRoomStore?.paneState(for: paneID, hostId: hostID)
        }
        return windowManager.paneStates[paneID]
    }

    private var preferenceKey: AgentModelPreferences.Key? {
        guard let identity = pane?.workspaceIdentity else { return nil }
        return .init(hostID: hostID ?? "local", windowID: identity.windowID)
    }

    private var hidden: AgentModelPreferences.Hidden {
        if let pendingShortcuts, pendingShortcuts.key == preferenceKey {
            return pendingShortcuts.hidden
        }
        return shortcutPreferences.hidden
    }

    private var shortcutPreferences: AgentModelShortcutPreferences {
        guard let key = preferenceKey else { return .init(hidden: .init()) }
        if let hostID, let shared = coordinator.remoteRoomStore?.agentModelShortcutsByHost[hostID] {
            return shared[key.windowID] ?? .init(hidden: .init())
        }
        return coordinator.agentModelPreferences.preferences(for: key)
    }

    private var unavailableReason: String? {
        if changing {
            return "Waiting for the Agent to confirm the change…"
        }
        if let error {
            return error
        }
        if !confirmed {
            return "Refreshing the current model selection…"
        }
        if pane?.agentSession?.needsHumanResponse == true {
            return "Answer the Agent's question or permission request first."
        }
        if pane?.agentSession?.state.isActiveWorking == true, snapshot?.allowsSwitchWhileWorking != true {
            return "Wait for the Agent to finish before switching models."
        }
        if let reason = snapshot?.unavailableReason {
            return reason
        }
        if snapshot != nil, snapshot?.conversationID == nil {
            return "The active conversation could not be verified. Refresh before switching models."
        }
        return nil
    }

    var body: some View {
        if pane?.agentSession != nil || modelRequest != nil, compactPicker == nil || displayKey != nil {
            content
        } else if compactPicker == nil {
            Color.clear.frame(minWidth: 0, maxWidth: .infinity, maxHeight: 28)
        }
    }

    private var content: some View {
        Group {
            if let compactPicker {
                compactControls(compactPicker)
            } else {
                inlineControls
            }
        }
        .alert("Model Change Failed", isPresented: Binding(
            get: { changeError != nil }, set: {
                if !$0 {
                    changeError = nil
                }
            }
        )) {
            Button("OK", role: .cancel) { changeError = nil }
        } message: {
            Text(changeError ?? "")
        }
        .task(id: isVisible && !changing ? displayKey : nil) {
            guard isVisible, !changing, let key = displayKey else { return }
            let cache = coordinator.agentModelDisplayCache
            let cached = cache.entry(for: key)
            if let cached {
                snapshot = cached.snapshot
                error = nil
                confirmed = true
                awaitingStartupConfirmation = false
                do {
                    try await Task.sleep(for: cache.refreshDelay(for: key))
                } catch {
                    return
                }
            } else if let transition = cache.startupTransitionEntry(for: key) {
                // Keep visual model buttons across the nil -> UUID startup bind
                // with `conversationID = nil`, `confirmed = false`, and
                // `awaitingStartupConfirmation = true` so inline controls stay
                // disabled until the immediate live read confirms the conversation (R09).
                snapshot = AgentModelSnapshot(
                    runtimeID: transition.snapshot.runtimeID,
                    models: transition.snapshot.models,
                    selection: transition.snapshot.selection,
                    unavailableReason: nil,
                    catalogWarning: transition.snapshot.catalogWarning,
                    conversationID: nil,
                    controlTransport: transition.snapshot.controlTransport,
                    allowsSwitchWhileWorking: false
                )
                error = nil
                confirmed = false
                awaitingStartupConfirmation = true
            } else {
                snapshot = nil
                error = nil
                confirmed = false
                awaitingStartupConfirmation = false
                do {
                    try await Task.sleep(for: cache.refreshDelay(for: key))
                } catch {
                    return
                }
            }
            while !Task.isCancelled {
                if !changing {
                    await refresh()
                }
                do {
                    try await Task.sleep(for: .seconds(error == nil ? 3 : 15))
                } catch {
                    break
                }
            }
        }
    }

    private var inlineControls: some View {
        HStack(spacing: 4) {
            if hostID == nil, let badge = coordinator.resolvePaneAccountIdentity(paneID: paneID).badge {
                HStack(spacing: 4) {
                    if badge.isVault {
                        Symbols.lockFill.image.font(.caption2).foregroundStyle(.green)
                    } else if badge.isLegacyAPI {
                        Symbols.exclamationmarkTriangle.image.font(.caption2).foregroundStyle(.orange)
                    }
                    Text(badge.label)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.quaternary.opacity(0.6), in: Capsule())
                .fixedSize()
                .help(badge.detail)
                .accessibilityLabel("Account or Provider: \(badge.label)")
                .accessibilityIdentifier("agent-account-badge")
            }
            if let snapshot, !snapshot.models.isEmpty {
                // Cached readiness can lag behind a cleared draft or a completed
                // turn. Let the Host validate the click against the live terminal,
                // while disabling unverified startup preview buttons until confirmed (R09).
                AgentModelChoices(snapshot: snapshot, hidden: hidden, unavailableReason: changing ? "Switching model and effort…" : nil, change: change, hide: { model, effort in hide(model: model, effort: effort) })
                    .disabled(refreshing || awaitingStartupConfirmation || hasUnconfirmedTargetConversation)
            } else {
                Text(error ?? snapshot?.unavailableReason ?? (snapshot == nil ? "Reading models…" : "Model shortcuts unavailable"))
                    .font(.caption).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(error ?? "Identify the Agent in the selected pane to show its models.")
            }
            if changing {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini)
                    Text("Switching…").font(.caption)
                }
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Switching model and effort")
                .accessibilityIdentifier("model-shortcuts-switching")
            } else if refreshing || awaitingStartupConfirmation {
                ProgressView().controlSize(.mini).help("Refreshing models")
            } else if let warning = error ?? snapshot?.catalogWarning, snapshot?.models.isEmpty == false {
                Symbols.exclamationmarkTriangle.image
                    .foregroundStyle(.secondary).help(warning)
                    .accessibilityLabel(warning)
                    .accessibilityIdentifier("model-shortcuts-warning")
            }
            Button { showsCustomization = true } label: {
                Symbols.ellipsisCircle.image
            }
            .buttonStyle(.ctrlxPressable(pressedScale: 0.92, showsHoverHighlight: true, cornerRadius: 4))
            .fixedSize()
            .help(unavailableReason ?? "Customize model shortcuts for this tab · selected pane")
            .accessibilityLabel("Customize Model Shortcuts")
            .accessibilityIdentifier("model-shortcuts-customize")
            .popover(isPresented: $showsCustomization, arrowEdge: .top) {
                AgentModelCustomization(
                    snapshot: snapshot,
                    hidden: Binding(get: { hidden }, set: saveShortcuts),
                    unavailableReason: unavailableReason,
                    refreshing: refreshing || changing,
                    refresh: { Task { await refresh(force: true) } },
                    done: { showsCustomization = false },
                    defaults: shortcutPreferences.defaults ?? .init()
                )
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity)
        .frame(height: 32)
        .padding(.horizontal, 8)
        .alert("Model Shortcuts Not Saved", isPresented: Binding(
            get: { shortcutError != nil }, set: {
                if !$0 {
                    shortcutError = nil
                }
            }
        )) {
            Button("OK", role: .cancel) { shortcutError = nil }
        } message: {
            Text(shortcutError ?? "")
        }
    }

    private func compactControls(_ presented: Binding<Bool>) -> some View {
        let model = snapshot?.models.first { $0.id == snapshot?.selection?.model }
        let title = [model?.name ?? snapshot?.selection?.model, snapshot?.selection?.effort?.capitalized]
            .compactMap { $0 }.joined(separator: " · ")
        return Button { presented.wrappedValue.toggle() } label: {
            HStack(spacing: 5) {
                Text(changing ? "Switching model…" : title.isEmpty ? "Model & Effort" : title).lineLimit(1)
                Symbols.chevronDown.image.font(.caption2)
            }
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Model and reasoning effort")
        .accessibilityValue(title)
        .accessibilityIdentifier("orbie-model-picker")
        .popover(isPresented: presented, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 10) {
                if let reason = unavailableReason ?? snapshot?.catalogWarning {
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                }
                if let snapshot, !snapshot.models.isEmpty {
                    Picker("Model", selection: Binding(get: { snapshot.selection?.model }, set: { id in
                        guard let next = snapshot.models.first(where: { $0.id == id }) else { return }
                        let effort = snapshot.selection?.effort.flatMap { next.efforts.contains($0) ? $0 : nil } ?? next.defaultEffort
                        change(.init(model: next.id, effort: effort))
                    })) {
                        if snapshot.selection == nil {
                            Text("Choose a model").tag(String?.none).disabled(true)
                        }
                        ForEach(snapshot.models) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .accessibilityIdentifier("orbie-model-choice")
                    .disabled(refreshing || changing || unavailableReason != nil)
                    if let model, !model.efforts.isEmpty {
                        Picker("Reasoning effort", selection: Binding(get: { snapshot.selection?.effort }, set: { effort in
                            change(.init(model: model.id, effort: effort))
                        })) {
                            if snapshot.selection?.effort == nil {
                                Text("Choose effort").tag(String?.none).disabled(true)
                            }
                            ForEach(model.efforts, id: \.self) { Text($0.capitalized).tag(Optional($0)) }
                        }
                        .disabled(refreshing || changing || unavailableReason != nil)
                    }
                }
                Button("Refresh Models") { Task { await refresh(force: true) } }
                    .disabled(refreshing || changing)
            }
            .padding(14)
            .frame(width: 300, alignment: .leading)
        }
    }

    private func hide(model: String? = nil, effort: String? = nil) {
        setHidden(model: model, effort: effort, visible: false)
    }

    private func setHidden(model: String? = nil, effort: String? = nil, visible: Bool) {
        var value = hidden
        if let model {
            if visible {
                value.models.remove(model)
            } else {
                value.models.insert(model)
            }
        }
        if let effort {
            if visible {
                value.efforts.remove(effort)
            } else {
                value.efforts.insert(effort)
            }
        }
        saveShortcuts(value)
    }

    private func saveShortcuts(_ hidden: AgentModelShortcuts) {
        guard let key = preferenceKey, let identity = pane?.workspaceIdentity else { return }
        let connection = hostID.flatMap { coordinator.viewerConnectionManager?.connection(for: $0) }
        if
            let hostID,
            connection?.isHostConnected == true,
            coordinator.remoteRoomStore?.hasReceivedState(for: hostID) == true,
            connection?.relayClient.hostSupportsSharedAgentModelShortcuts == false {
            coordinator.agentModelPreferences.update(hidden, for: key)
            return
        }
        let scope = hostID.flatMap { coordinator.remoteRoomStore?.workspaceCatalogsByHost[$0]?.scope }
        let id = UUID()
        pendingShortcuts = (id, key, hidden)
        let previous = shortcutWrite
        let request = SetAgentModelShortcuts(pane: identity, hidden: hidden)
        // Keep rapid checkbox edits ordered even if the popover or tab closes.
        shortcutWrite = Task {
            await previous?.value
            defer {
                if pendingShortcuts?.id == id {
                    pendingShortcuts = nil
                }
            }
            do {
                if let hostID {
                    guard let connection, let scope, connection.relayClient.workspaceInputState.catalog?.scope == scope else { throw ModelControlError("The Host is disconnected or the workspace changed. Reconnect and try again.") }
                    let response = try await connection.sendCommand(request, paneId: paneID).get()
                    guard response.success, let value = response.agentModelShortcutPreferences else {
                        throw ModelControlError(response.error ?? "The Host did not save the model shortcuts.")
                    }
                    coordinator.remoteRoomStore?.acceptAgentModelShortcuts(value, pane: identity, hostID: hostID, scope: scope)
                } else {
                    _ = try await coordinator.handleSetAgentModelShortcuts(request, paneID: paneID)
                }
            } catch {
                if pendingShortcuts?.id == id, key == preferenceKey {
                    shortcutError = error.localizedDescription
                }
            }
        }
    }

    private func refresh(force: Bool = false) async {
        guard !refreshing, !changing, let key = displayKey else { return }
        let identity = key.pane
        if force {
            refreshGeneration += 1
        }
        let generation = refreshGeneration
        let showsProgress = force || snapshot == nil
        if showsProgress {
            refreshing = true
        }
        defer {
            if showsProgress {
                refreshing = false
            }
        }
        do {
            let value = try await reads.read(paneID: paneID, identity: identity, refresh: force, expectedConversationID: key.conversationID) {
                try await request(.init(workspacePane: identity, refresh: force))
            }
            try Task.checkCancellation()
            guard key == displayKey, generation == refreshGeneration, !changing else { return }
            guard key.runtimeID == nil || key.runtimeID == value.runtimeID else {
                throw ModelControlError("The Agent process changed. Refresh its model controls.")
            }
            let conversationConfirmed = key.conversationID == nil || value.conversationID == key.conversationID
            if conversationConfirmed {
                if snapshot != value {
                    snapshot = value
                }
                if error != nil {
                    error = nil
                }
                if !confirmed {
                    confirmed = true
                }
                if awaitingStartupConfirmation {
                    awaitingStartupConfirmation = false
                }
                coordinator.agentModelDisplayCache.store(value, for: key)
            } else {
                // R09: Never adopt a mismatched non-nil conversation's snapshot
                // (e.g. session B when targeting A). Keep inline switching disabled
                // and uncached until live discovery matches the target conversation ID.
                if value.conversationID == nil, snapshot != value {
                    snapshot = value
                }
                if error != nil {
                    error = nil
                }
                confirmed = false
                awaitingStartupConfirmation = true
            }
            var identities: [WorkspacePaneIdentity]
            if let hostID {
                identities = coordinator.remoteRoomStore?.paneStates.compactMap { key, pane in
                    key.pairId == hostID ? pane.workspaceIdentity : nil
                } ?? []
            } else {
                identities = windowManager.paneStates.values.compactMap(\.workspaceIdentity)
            }
            if modelRequest != nil, let expectedInstance {
                identities.append(expectedInstance.workspacePane)
            }
            coordinator.agentModelPreferences.prune(hostID: hostID ?? "local", identities: identities)
            coordinator.agentModelDisplayCache.prune(hostID: hostID ?? "local", identities: identities)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, key == displayKey, generation == refreshGeneration, !changing else { return }
            confirmed = false
            let matchesTarget = key.conversationID == nil || snapshot?.conversationID == key.conversationID
            if awaitingStartupConfirmation || !matchesTarget {
                awaitingStartupConfirmation = false
                if !matchesTarget {
                    snapshot = nil
                }
            }
            self.error = error.localizedDescription
        }
    }

    private func change(_ selection: AgentModelSelection) {
        guard !changing, !refreshing else { return }
        guard let key = displayKey, let snapshot else {
            changeError = "The terminal changed. Reopen this tab's model controls."
            return
        }
        guard let expectedConversationID = snapshot.conversationID,
              key.conversationID == nil || expectedConversationID == key.conversationID else {
            changeError = "The active conversation could not be verified. Refresh model controls before trying again."
            return
        }
        let identity = key.pane
        let switches = coordinator.agentModelSwitches
        guard switches.begin(key) else { return }
        refreshGeneration += 1
        error = nil
        changeError = nil
        Task {
            defer {
                switches.end(key)
            }
            do {
                // Also wait for this client's response when connected to an older Host.
                try await reads.waitForRead(paneID: paneID, identity: identity)
                guard key == displayKey else { throw ModelControlError("The active conversation changed.") }
                let value = try await request(.init(
                    workspacePane: identity,
                    runtimeID: snapshot.runtimeID,
                    selection: selection,
                    expectedSelection: snapshot.selection,
                    expectedConversationID: expectedConversationID
                ))
                guard key == displayKey else { return }
                self.snapshot = value
                confirmed = true
                coordinator.agentModelDisplayCache.store(value, for: key)
            } catch {
                guard key == displayKey else { return }
                confirmed = false
                self.error = error.localizedDescription
                changeError = error.localizedDescription
            }
        }
    }

    private func request(_ spec: AgentModelControls) async throws -> AgentModelSnapshot {
        if let modelRequest {
            return try await modelRequest(spec)
        }
        if let hostID {
            let start = ContinuousClock.now
            guard let connection = coordinator.viewerConnectionManager?.connection(for: hostID) else {
                throw ModelControlError("The Host is disconnected.")
            }
            let response = try await connection.sendCommand(spec, paneId: paneID, timeout: AgentModelControls.commandTimeout).get()
            coordinator.recordAgentModelDiagnostic(paneID: paneID, phase: "viewer-response", since: start, failure: response.error)
            guard response.success, let value = response.agentModels else { throw ModelControlError(response.error ?? "Model controls are unavailable on this Host.") }
            return value
        }
        return try await coordinator.handleAgentModels(
            spec,
            paneID: paneID,
            expectedConversationID: spec.expectedConversationID ?? expectedInstance?.conversationID,
            requireActivePane: expectedInstance == nil
        )
    }

    private struct ModelControlError: LocalizedError {
        let message: String
        init(_ message: String) {
            self.message = message
        }

        var errorDescription: String? {
            message
        }
    }
}

@MainActor
struct AgentModelChoices: View {
    let snapshot: AgentModelSnapshot
    let hidden: AgentModelPreferences.Hidden
    let unavailableReason: String?
    let change: (AgentModelSelection) -> Void
    let hide: (String?, String?) -> Void
    @Environment(AppSettings.self) private var settings

    private var displayedEfforts: [String] {
        if let model = snapshot.models.first(where: { $0.id == snapshot.selection?.model }) {
            return model.efforts
        }
        var seen: Set<String> = []
        return snapshot.models.flatMap(\.efforts).filter { seen.insert($0).inserted }
    }

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                ForEach(snapshot.models.filter { hidden.shows(model: $0, selection: snapshot.selection) }) { model in
                    choice(model.name, selected: model.id == snapshot.selection?.model) {
                        let effort = snapshot.selection?.effort.flatMap { model.efforts.contains($0) ? $0 : nil } ?? model.defaultEffort
                        change(.init(model: model.id, effort: effort))
                    }
                    .accessibilityIdentifier("model-shortcut-model-\(model.id)")
                    .contextMenu {
                        Button("Hide \(model.name) in This Tab") { hide(model.id, nil) }
                            .disabled(model.id == snapshot.selection?.model)
                    }
                }
                if !displayedEfforts.isEmpty {
                    Divider().frame(height: 16).padding(.horizontal, 4)
                    ForEach(displayedEfforts.filter { hidden.shows(effort: $0, selection: snapshot.selection) }, id: \.self) { effort in
                        choice(effort, selected: effort == snapshot.selection?.effort) {
                            if let model = snapshot.selection?.model {
                                change(.init(model: model, effort: effort))
                            }
                        }
                        .disabled(snapshot.selection == nil)
                        .accessibilityIdentifier("model-shortcut-effort-\(effort)")
                        .contextMenu {
                            Button("Hide \(effort) in This Tab") { hide(nil, effort) }
                                .disabled(effort == snapshot.selection?.effort)
                        }
                    }
                }
            }
            .padding(.horizontal, 4)
        }
        .scrollIndicators(.hidden)
        .frame(height: 32)
    }

    private func choice(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if selected {
                    Symbols.checkmark.image
                }
                Text(title).lineLimit(1)
            }
            .font(.callout.weight(selected ? .semibold : .regular))
            .frame(minWidth: 16, minHeight: 24)
            .foregroundStyle(selected ? settings.theme.workspaceAccentColor : settings.theme.workspaceSecondaryTextColor)
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .tint(selected ? settings.theme.workspaceAccentColor : settings.theme.workspaceSecondaryTextColor)
        .disabled(unavailableReason != nil || selected)
        .help(unavailableReason ?? "Switch the selected pane to \(title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
