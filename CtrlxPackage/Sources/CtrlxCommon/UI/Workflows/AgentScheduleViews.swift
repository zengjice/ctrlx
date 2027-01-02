import CtrlxCore
import CtrlxNetworking
import SwiftUI

package enum AgentScheduleDateFormatting {
    package static func format(_ date: Date, timeZoneID: String) -> String {
        let tz = TimeZone(identifier: timeZoneID) ?? .current
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = tz
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    package static func formatWithSeconds(_ date: Date, timeZoneID: String) -> String {
        let tz = TimeZone(identifier: timeZoneID) ?? .current
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = tz
        formatter.dateStyle = .short
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }

    package static func outcomePresentation(_ outcome: AgentScheduleRunOutcome) -> (symbol: Symbols, color: Color, title: String) {
        switch outcome {
        case .succeeded: (.checkmarkCircleFill, .green, outcome.title)
        case .failed: (.xmarkCircleFill, .red, outcome.title)
        case .skipped: (.minusCircleFill, .orange, outcome.title)
        case .missed: (.exclamationmarkTriangle, .orange, outcome.title)
        case .uncertain: (.questionmarkCircle, .orange, outcome.title)
        }
    }
}

// MARK: - Schedule Detail View

@MainActor
package struct AgentScheduleDetailView: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let scheduleID: UUID
    let openAgent: (AgentWorkflowInstance) -> Void
    let navigation: AgentWorkflowNavigation
    var onDeleted: () -> Void = { }

    @State private var schedule: AgentSchedule?
    @State private var hostTimeZoneID: String = TimeZone.current.identifier
    @State private var loading = false
    @State private var mutating = false
    @State private var error: String?
    @State private var navigationNotice: String?
    @State private var editingSchedule: AgentSchedule?
    @State private var confirmingDelete = false

    package var body: some View {
        Group {
            if let schedule {
                detailList(schedule)
            } else if loading {
                ProgressView("Loading timer…")
            } else {
                ContentUnavailableView(
                    "Timer Unavailable",
                    symbol: .clockCircle,
                    description: error ?? "This timer could not be loaded."
                )
            }
        }
        .navigationTitle(schedule?.name ?? "Timer")
        .toolbar {
            if let schedule {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        runNow(schedule)
                    } label: {
                        Label("Run Now", symbol: .playFill)
                    }
                    .disabled(mutating || !endpoint.isReady || !schedule.enabled || schedule.needsReconfirmation || schedule.inFlightFire != nil)
                    .help("Run now")
                    .accessibilityIdentifier("schedule-detail-run-now")

                    Button {
                        editingSchedule = schedule
                    } label: {
                        Label("Edit", symbol: .pencil)
                    }
                    .disabled(mutating || !endpoint.isReady)
                    .help("Edit timer")
                    .accessibilityIdentifier("schedule-detail-edit")
                }
            }
        }
        .task(id: "\(endpoint.id):\(hostID.uuidString):\(scheduleID.uuidString):\(endpoint.isReady)") {
            guard endpoint.isReady else { return }
            await reload()
        }
        .refreshable {
            await reload()
        }
        .sheet(item: $editingSchedule) { baseline in
            AgentScheduleEditorView(
                endpoint: endpoint,
                hostID: hostID,
                hostTimeZoneID: hostTimeZoneID,
                existing: baseline,
                onSaved: { saved in
                    self.schedule = saved
                    self.hostTimeZoneID = saved.timeZoneID
                    self.error = nil
                }
            )
        }
        .confirmationDialog("Delete this timer?", isPresented: $confirmingDelete) {
            Button("Delete Timer", role: .destructive) {
                if let schedule {
                    delete(schedule)
                }
            }
            .accessibilityIdentifier("schedule-detail-confirm-delete")
        } message: {
            Text("Scheduled future runs will stop immediately. Existing Agent tabs and Workflow runs stay intact.")
        }
        .accessibilityIdentifier("agent-schedule-detail")
    }

    @ViewBuilder
    private func detailList(_ schedule: AgentSchedule) -> some View {
        List {
            if let error {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Text(error)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Dismiss") { self.error = nil }
                            .font(.caption)
                            .buttonStyle(.borderless)
                    }
                }
            }

            if let navigationNotice {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Symbols.infoCircle.image
                            .foregroundStyle(.orange)
                        Text(navigationNotice)
                            .font(.callout)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Dismiss") { self.navigationNotice = nil }
                            .font(.caption)
                            .buttonStyle(.borderless)
                    }
                }
            }

            if schedule.needsReconfirmation {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Paused — Re-confirmation Required", symbol: .exclamationmarkTriangle)
                            .font(.headline)
                            .foregroundStyle(.orange)
                        if let reason = schedule.pausedReason {
                            Text(reason)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Button {
                            setEnabled(schedule, enabled: true, reconfirm: true)
                        } label: {
                            Label("Re-confirm Target & Enable", symbol: .checkmarkCircle)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(mutating || !endpoint.isReady)
                        .accessibilityIdentifier("schedule-detail-reconfirm")
                    }
                    .padding(.vertical, 4)
                }
            }

            Section("Status & Schedule") {
                LabeledContent("Status") {
                    statusBadge(schedule)
                }
                LabeledContent("Trigger", value: schedule.trigger.summaryText)
                LabeledContent("Host Time Zone", value: schedule.timeZoneID)
                if let next = schedule.nextRunAt {
                    LabeledContent("Next Run", value: AgentScheduleDateFormatting.format(next, timeZoneID: schedule.timeZoneID))
                } else {
                    LabeledContent("Next Run", value: "None")
                }
                LabeledContent("When Busy", value: schedule.busyPolicy.summaryText)
                if let inFlight = schedule.inFlightFire {
                    switch inFlight.phase {
                    case .deferredWaiting:
                        if let deadline = inFlight.deferDeadline {
                            LabeledContent("Deferred Retry Until", value: AgentScheduleDateFormatting.formatWithSeconds(deadline, timeZoneID: schedule.timeZoneID))
                        }
                        if let reason = inFlight.lastDeferReason {
                            Text(reason)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    case .dispatched:
                        LabeledContent("Current Execution", value: "Dispatched — awaiting confirmation")
                    }
                }
                LabeledContent("Notifications") {
                    Text(notificationSummary(schedule))
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Revision", value: "r\(schedule.revision)")
            }

            Section("Target") {
                switch schedule.action {
                case let .sendAgentMessage(msg):
                    LabeledContent("Action", value: "Send Agent Message")
                    LabeledContent("Agent", value: msg.displayName ?? msg.agentID.rawValue)
                    LabeledContent("Plugin", value: msg.expectedPluginID)
                    LabeledContent("Folder", value: msg.expectedWorkingDirectory)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Message")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(msg.text)
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                    Button {
                        openTargetAgent(agentID: msg.agentID)
                    } label: {
                        Label("Open Agent Tab", symbol: .terminal)
                    }
                    .disabled(!endpoint.isConnected)
                    .accessibilityIdentifier("schedule-open-target-agent")

                case let .startWorkflow(wf):
                    LabeledContent("Action", value: "Start Workflow")
                    LabeledContent("Workflow", value: wf.definitionName ?? wf.definitionID.uuidString)
                    LabeledContent("Pinned Revision", value: "r\(wf.expectedRevision)")
                    LabeledContent("Room", value: wf.roomName ?? wf.roomID.uuidString)
                    if !wf.initialInputText.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Initial Input")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(wf.initialInputText)
                                .font(.callout)
                                .textSelection(.enabled)
                        }
                    }
                    if let activeRunID = schedule.activeRunID {
                        Button {
                            openWorkflowRun(runID: activeRunID)
                        } label: {
                            Label("Open Active Workflow Run", symbol: .flowchart)
                        }
                        .disabled(!endpoint.isConnected)
                        .accessibilityIdentifier("schedule-open-active-run")
                    }
                }
            }

            Section("Controls") {
                Button {
                    setEnabled(schedule, enabled: !schedule.enabled, reconfirm: false)
                } label: {
                    Label(
                        schedule.enabled ? "Disable Timer" : "Enable Timer",
                        symbol: schedule.enabled ? .pauseCircleFill : .playFill
                    )
                }
                .disabled(mutating || !endpoint.isReady || (!schedule.enabled && schedule.needsReconfirmation))
                .accessibilityIdentifier("schedule-detail-toggle-enabled")

                Button {
                    runNow(schedule)
                } label: {
                    Label("Run Now", symbol: .bolt)
                }
                .disabled(mutating || !endpoint.isReady || !schedule.enabled || schedule.needsReconfirmation || schedule.inFlightFire != nil)

                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Label("Delete Timer", symbol: .trash)
                }
                .disabled(mutating || !endpoint.isReady)
                .accessibilityIdentifier("schedule-detail-delete")
            }

            Section("Recent Runs (\(schedule.recentRuns.count) / \(AgentScheduleWire.maximumHistoryCount))") {
                if schedule.recentRuns.isEmpty {
                    Text("No executions recorded yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(schedule.recentRuns) { record in
                        runRecordRow(record, timeZoneID: schedule.timeZoneID)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func runRecordRow(_ record: AgentScheduleRunRecord, timeZoneID: String) -> some View {
        let style = AgentScheduleDateFormatting.outcomePresentation(record.outcome)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                style.symbol.image
                    .foregroundStyle(style.color)
                Text(style.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(style.color)
                Text(record.triggerKind == .manual ? "Manual" : "Scheduled")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
                Spacer()
                Text(AgentScheduleDateFormatting.formatWithSeconds(record.finishedAt, timeZoneID: timeZoneID))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let detail = record.detail, !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                if let runID = record.workflowRunID {
                    Button {
                        openWorkflowRun(runID: runID)
                    } label: {
                        Label("Open Workflow Run", symbol: .flowchart)
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .disabled(!endpoint.isConnected)
                    .accessibilityIdentifier("schedule-history-open-run-\(record.fireID)")
                }
                if let agentID = record.targetAgentID {
                    Button {
                        openTargetAgent(agentID: agentID)
                    } label: {
                        Label("Open Agent", symbol: .terminal)
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .disabled(!endpoint.isConnected)
                    .accessibilityIdentifier("schedule-history-open-agent-\(record.fireID)")
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func statusBadge(_ schedule: AgentSchedule) -> some View {
        if schedule.needsReconfirmation {
            Label("Paused (Re-confirm)", symbol: .exclamationmarkTriangle)
                .foregroundStyle(.orange)
        } else if schedule.inFlightFire?.phase == .deferredWaiting {
            Label("Deferred Retry", symbol: .hourglass)
                .foregroundStyle(.orange)
        } else if schedule.inFlightFire?.phase == .dispatched {
            Label("Running", symbol: .boltFill)
                .foregroundStyle(.blue)
        } else if schedule.enabled {
            Label("Enabled", symbol: .checkmarkCircleFill)
                .foregroundStyle(.green)
        } else {
            Label("Disabled", symbol: .pauseCircleFill)
                .foregroundStyle(.secondary)
        }
    }

    private func notificationSummary(_ schedule: AgentSchedule) -> String {
        switch (schedule.notifyOnFailure, schedule.notifyOnCompletion) {
        case (true, true): "Failures & completions"
        case (true, false): "Failures, skips & missed"
        case (false, true): "Completions only"
        case (false, false): "Off"
        }
    }

    private func reload() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let response = try await endpoint.requestSchedule(.show(id: scheduleID), hostID: hostID)
            hostTimeZoneID = response.hostTimeZoneID
            schedule = response.schedule
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func setEnabled(_ current: AgentSchedule, enabled: Bool, reconfirm: Bool) {
        guard !mutating else { return }
        mutating = true
        Task {
            defer { mutating = false }
            do {
                let response = try await endpoint.requestSchedule(
                    .setEnabled(id: current.id, expectedRevision: current.revision, enabled: enabled, reconfirm: reconfirm),
                    hostID: hostID
                )
                hostTimeZoneID = response.hostTimeZoneID
                schedule = response.schedule
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func runNow(_ current: AgentSchedule) {
        guard !mutating else { return }
        mutating = true
        Task {
            defer { mutating = false }
            do {
                let response = try await endpoint.requestSchedule(
                    .runNow(id: current.id, expectedRevision: current.revision),
                    hostID: hostID
                )
                hostTimeZoneID = response.hostTimeZoneID
                schedule = response.schedule
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func delete(_ current: AgentSchedule) {
        guard !mutating else { return }
        mutating = true
        Task {
            defer { mutating = false }
            do {
                _ = try await endpoint.requestSchedule(
                    .delete(id: current.id, expectedRevision: current.revision),
                    hostID: hostID
                )
                onDeleted()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func openWorkflowRun(runID: UUID) {
        navigationNotice = nil
        Task {
            do {
                let response = try await endpoint.request(.run(runID), hostID: hostID)
                guard response.run != nil else {
                    navigationNotice = "This workflow run is no longer available on \(endpoint.name)."
                    return
                }
                navigation.requestNavigation(
                    to: [.host(endpoint.id), .run(route: endpoint.id, hostID: hostID, id: runID)],
                    source: .userSelection
                )
            } catch {
                navigationNotice = "Workflow run is unavailable: \(error.localizedDescription)"
            }
        }
    }

    private func openTargetAgent(agentID: AgentID) {
        navigationNotice = nil
        Task {
            do {
                // R17: Consume all catalog pages rather than only offset 0.
                let instances = try await endpoint.instances(hostID: hostID)
                guard let instance = instances.first(where: { $0.agentID == agentID }) else {
                    navigationNotice = "The target Agent is currently offline or closed on \(endpoint.name)."
                    return
                }
                openAgent(instance)
            } catch {
                navigationNotice = "Could not open target Agent: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Schedule Editor View (Create / Edit)

@MainActor
package struct AgentScheduleEditorView: View {
    private enum ActionKind: String, CaseIterable, Identifiable {
        case message = "Agent Message"
        case workflow = "Workflow"
        var id: String { rawValue }
    }

    private enum TriggerKind: String, CaseIterable, Identifiable {
        case once = "Once"
        case interval = "Interval"
        case daily = "Daily"
        case weekly = "Weekly"
        case cron = "Cron"
        var id: String { rawValue }
    }

    private enum BusyChoice: String, CaseIterable, Identifiable {
        case skip = "Skip"
        case deferRetry = "Defer & Retry"
        var id: String { rawValue }
    }

    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let onSaved: (AgentSchedule) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(WorkspaceRoomStore.self) private var roomStore: WorkspaceRoomStore?

    // F7-b: Pin the full edit baseline in @State so outer detail reloads on reconnect
    // can never silently overwrite expectedRevision or trigger anchor mid-edit.
    @State private var baselineSchedule: AgentSchedule?
    @State private var baselineTimeZoneID: String
    @State private var baselineIntervalAnchor: Date?
    @State private var baselineIntervalMinutes: Int?

    @State private var name: String
    @State private var enabled: Bool
    @State private var actionKind: ActionKind
    @State private var selectedAgentID: String
    @State private var messageText: String
    @State private var selectedWorkflowID: UUID?
    @State private var selectedRoomID: String
    @State private var workflowInputText: String
    @State private var presetCommit: Bool
    @State private var presetAcceptance: Bool
    @State private var presetPublish: Bool
    @State private var presetRequiresArtifacts: Bool
    @State private var presetMaxRoundsText: String
    @State private var roleBindings: [UUID: AgentWorkflowTarget]
    @State private var roleLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]
    @State private var authDurationSeconds: Int

    @State private var triggerKind: TriggerKind
    @State private var onceDate: Date
    @State private var intervalMinutes: Int
    @State private var dailyHour: Int
    @State private var dailyMinute: Int
    @State private var weeklyDays: Set<AgentScheduleWeekday>
    @State private var cronExpression: String

    @State private var busyChoice: BusyChoice
    @State private var maxDelayMinutes: Int
    @State private var notifyOnFailure: Bool
    @State private var notifyOnCompletion: Bool

    @State private var availableAgents: [AgentWorkflowInstance] = []
    @State private var targetsRequestID = UUID()
    @State private var loadedHostRooms: [WorkspaceRoom]?
    @State private var hostRoomsRequestID = UUID()
    @State private var loadedRoomCatalog: [AgentWorkflowInstance]?
    @State private var roomCatalogError: String?
    @State private var roomCatalogRequestID = UUID()
    @State private var availableWorkflows: [AgentWorkflowDefinitionSummary] = []
    @State private var fetchedCustomDefinition: AgentWorkflowDefinition?
    @State private var customDefinitionRequestID = UUID()
    @State private var launchCatalog: AgentWorkflowLaunchCatalog?
    @State private var loadingCatalog = false
    @State private var saving = false
    @State private var error: String?

    package init(
        endpoint: AgentWorkflowEndpoint,
        hostID: UUID,
        hostTimeZoneID: String,
        existing: AgentSchedule? = nil,
        onSaved: @escaping (AgentSchedule) -> Void
    ) {
        self.endpoint = endpoint
        self.hostID = hostID
        self.onSaved = onSaved

        _baselineSchedule = State(initialValue: existing)
        _baselineTimeZoneID = State(initialValue: hostTimeZoneID)
        _name = State(initialValue: existing?.name ?? "")
        _enabled = State(initialValue: existing?.enabled ?? true)

        switch existing?.action {
        case let .sendAgentMessage(msg):
            _actionKind = State(initialValue: .message)
            _selectedAgentID = State(initialValue: msg.agentID.rawValue)
            _messageText = State(initialValue: msg.text)
            _selectedWorkflowID = State(initialValue: nil)
            _selectedRoomID = State(initialValue: "")
            _workflowInputText = State(initialValue: "")
            _presetCommit = State(initialValue: false)
            _presetAcceptance = State(initialValue: false)
            _presetPublish = State(initialValue: false)
            _presetRequiresArtifacts = State(initialValue: true)
            _presetMaxRoundsText = State(initialValue: "")
            _roleBindings = State(initialValue: [:])
            _roleLaunchSpecs = State(initialValue: [:])
            _authDurationSeconds = State(initialValue: AgentScheduleWire.defaultAuthorizationDurationSeconds)
        case let .startWorkflow(wf):
            _actionKind = State(initialValue: .workflow)
            _selectedAgentID = State(initialValue: "")
            _messageText = State(initialValue: "")
            _selectedWorkflowID = State(initialValue: wf.definitionID)
            _selectedRoomID = State(initialValue: wf.roomID.uuidString)
            _workflowInputText = State(initialValue: wf.initialInputText)
            _presetCommit = State(initialValue: wf.presetOptions?.commit == true)
            _presetAcceptance = State(initialValue: wf.presetOptions?.acceptance == true)
            _presetPublish = State(initialValue: wf.presetOptions?.publish == true)
            _presetRequiresArtifacts = State(initialValue: wf.presetOptions?.requiresArtifacts ?? true)
            _presetMaxRoundsText = State(initialValue: wf.presetOptions?.maximumRounds.map(String.init) ?? "")
            _roleBindings = State(initialValue: wf.roleBindings)
            _roleLaunchSpecs = State(initialValue: wf.roleLaunchSpecs)
            _authDurationSeconds = State(initialValue: wf.authorizationDurationSeconds)
        case nil:
            _actionKind = State(initialValue: .message)
            _selectedAgentID = State(initialValue: "")
            _messageText = State(initialValue: "")
            _selectedWorkflowID = State(initialValue: nil)
            _selectedRoomID = State(initialValue: "")
            _workflowInputText = State(initialValue: "")
            _presetCommit = State(initialValue: false)
            _presetAcceptance = State(initialValue: false)
            _presetPublish = State(initialValue: false)
            _presetRequiresArtifacts = State(initialValue: true)
            _presetMaxRoundsText = State(initialValue: "")
            _roleBindings = State(initialValue: [:])
            _roleLaunchSpecs = State(initialValue: [:])
            _authDurationSeconds = State(initialValue: AgentScheduleWire.defaultAuthorizationDurationSeconds)
        }

        switch existing?.trigger {
        case let .once(at):
            _baselineIntervalAnchor = State(initialValue: nil)
            _baselineIntervalMinutes = State(initialValue: nil)
            _triggerKind = State(initialValue: .once)
            _onceDate = State(initialValue: at)
            _intervalMinutes = State(initialValue: 15)
            _dailyHour = State(initialValue: 9)
            _dailyMinute = State(initialValue: 0)
            _weeklyDays = State(initialValue: [.monday])
            _cronExpression = State(initialValue: "0 9 * * 1-5")
        case let .interval(minutes, anchor):
            _baselineIntervalAnchor = State(initialValue: anchor)
            _baselineIntervalMinutes = State(initialValue: minutes)
            _triggerKind = State(initialValue: .interval)
            _onceDate = State(initialValue: Date().addingTimeInterval(300))
            _intervalMinutes = State(initialValue: minutes)
            _dailyHour = State(initialValue: 9)
            _dailyMinute = State(initialValue: 0)
            _weeklyDays = State(initialValue: [.monday])
            _cronExpression = State(initialValue: "0 9 * * 1-5")
        case let .daily(hour, minute):
            _baselineIntervalAnchor = State(initialValue: nil)
            _baselineIntervalMinutes = State(initialValue: nil)
            _triggerKind = State(initialValue: .daily)
            _onceDate = State(initialValue: Date().addingTimeInterval(300))
            _intervalMinutes = State(initialValue: 15)
            _dailyHour = State(initialValue: hour)
            _dailyMinute = State(initialValue: minute)
            _weeklyDays = State(initialValue: [.monday])
            _cronExpression = State(initialValue: "0 9 * * 1-5")
        case let .weekly(weekdays, hour, minute):
            _baselineIntervalAnchor = State(initialValue: nil)
            _baselineIntervalMinutes = State(initialValue: nil)
            _triggerKind = State(initialValue: .weekly)
            _onceDate = State(initialValue: Date().addingTimeInterval(300))
            _intervalMinutes = State(initialValue: 15)
            _dailyHour = State(initialValue: hour)
            _dailyMinute = State(initialValue: minute)
            _weeklyDays = State(initialValue: Set(weekdays))
            _cronExpression = State(initialValue: "0 9 * * 1-5")
        case let .cron(expression):
            _baselineIntervalAnchor = State(initialValue: nil)
            _baselineIntervalMinutes = State(initialValue: nil)
            _triggerKind = State(initialValue: .cron)
            _onceDate = State(initialValue: Date().addingTimeInterval(300))
            _intervalMinutes = State(initialValue: 15)
            _dailyHour = State(initialValue: 9)
            _dailyMinute = State(initialValue: 0)
            _weeklyDays = State(initialValue: [.monday])
            _cronExpression = State(initialValue: expression)
        case nil:
            _baselineIntervalAnchor = State(initialValue: nil)
            _baselineIntervalMinutes = State(initialValue: nil)
            _triggerKind = State(initialValue: .once)
            _onceDate = State(initialValue: Date().addingTimeInterval(300))
            _intervalMinutes = State(initialValue: 15)
            _dailyHour = State(initialValue: 9)
            _dailyMinute = State(initialValue: 0)
            _weeklyDays = State(initialValue: [.monday, .friday])
            _cronExpression = State(initialValue: "0 9 * * 1-5")
        }

        switch existing?.busyPolicy ?? .skip {
        case .skip:
            _busyChoice = State(initialValue: .skip)
            _maxDelayMinutes = State(initialValue: 5)
        case let .deferRetry(minutes):
            _busyChoice = State(initialValue: .deferRetry)
            _maxDelayMinutes = State(initialValue: minutes)
        }
        _notifyOnFailure = State(initialValue: existing?.notifyOnFailure ?? true)
        _notifyOnCompletion = State(initialValue: existing?.notifyOnCompletion ?? false)
    }

    package static func resolvedHostCalendar(timeZoneID: String) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: timeZoneID) ?? .current
        return cal
    }

    /// Pure interval trigger builder preserving original anchor on unedited saves (R15).
    package static func resolvedIntervalTrigger(
        minutes: Int,
        preservedAnchor: Date?,
        initialMinutes: Int?,
        now: Date = Date()
    ) -> AgentScheduleTrigger {
        let anchor = (preservedAnchor != nil && initialMinutes == minutes) ? preservedAnchor! : now
        return .interval(minutes: minutes, anchor: anchor)
    }

    /// Pure preset options builder preserving `maximumRounds` alongside toggles (R15).
    package static func resolvedPresetOptions(
        definitionID: UUID,
        commit: Bool,
        acceptance: Bool,
        publish: Bool,
        requiresArtifacts: Bool,
        maxRoundsText: String
    ) -> Result<AgentWorkflowPresetOptions?, AgentScheduleError> {
        guard let scenario = AgentWorkflowScenario.builtIn(id: definitionID) else {
            return .success(nil)
        }
        let trimmedRounds = maxRoundsText.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxRounds: Int?
        if trimmedRounds.isEmpty {
            maxRounds = nil
        } else {
            guard let parsed = Int(trimmedRounds), (1...AgentWorkflowLoop.maximumAllowedRounds).contains(parsed) else {
                return .failure(AgentScheduleError("Max rounds must be between 1 and \(AgentWorkflowLoop.maximumAllowedRounds)."))
            }
            maxRounds = parsed
        }
        let opts: AgentWorkflowPresetOptions
        if scenario.group == .development {
            opts = AgentWorkflowPresetOptions(
                commit: commit ? true : nil,
                acceptance: acceptance ? true : nil,
                maximumRounds: maxRounds
            )
        } else if scenario == .release {
            opts = AgentWorkflowPresetOptions(
                publish: publish ? true : nil,
                requiresArtifacts: publish ? requiresArtifacts : nil,
                maximumRounds: maxRounds
            )
        } else {
            opts = AgentWorkflowPresetOptions(maximumRounds: maxRounds)
        }
        return .success(opts.isEmpty ? nil : opts)
    }

    /// Resolves active workflow roles for built-in presets (including dynamic QA when Acceptance is enabled) or custom definitions (R9).
    package static func activeWorkflowRoles(
        definitionID: UUID,
        hostID: UUID,
        presetOptions: AgentWorkflowPresetOptions?,
        customDefinition: AgentWorkflowDefinition?
    ) -> (definition: AgentWorkflowDefinition, roles: [AgentWorkflowParticipant])? {
        let def: AgentWorkflowDefinition?
        if let scenario = AgentWorkflowScenario.builtIn(id: definitionID) {
            def = try? scenario.builtInDefinition(hostID: hostID, options: presetOptions)
        } else if let customDefinition, customDefinition.id == definitionID {
            def = customDefinition
        } else {
            def = nil
        }
        guard let def else { return nil }
        let roles = def.agents.filter { def.agentInstanceIDs.contains($0.id) }
        return (def, roles)
    }

    private var hostTimeZone: TimeZone {
        TimeZone(identifier: baselineTimeZoneID) ?? .current
    }

    private var hostCalendar: Calendar {
        Self.resolvedHostCalendar(timeZoneID: baselineTimeZoneID)
    }

    private var currentPresetOptionsResult: Result<AgentWorkflowPresetOptions?, AgentScheduleError> {
        guard let selectedWorkflowID else { return .success(nil) }
        return Self.resolvedPresetOptions(
            definitionID: selectedWorkflowID,
            commit: presetCommit,
            acceptance: presetAcceptance,
            publish: presetPublish,
            requiresArtifacts: presetRequiresArtifacts,
            maxRoundsText: presetMaxRoundsText
        )
    }

    private var activeWorkflowResolution: (definition: AgentWorkflowDefinition, roles: [AgentWorkflowParticipant])? {
        guard let selectedWorkflowID else { return nil }
        let opts: AgentWorkflowPresetOptions? = switch currentPresetOptionsResult {
        case let .success(v): v
        case .failure: nil
        }
        return Self.activeWorkflowRoles(
            definitionID: selectedWorkflowID,
            hostID: hostID,
            presetOptions: opts,
            customDefinition: fetchedCustomDefinition
        )
    }

    /// Applies an explicit Folder Mode change on a single role (R9-b).
    /// Clears stale `workingDirectory` ONLY when the user transitions INTO `.followBoundRole`,
    /// preserving any valid pre-existing explicit directory saved on other roles.
    package static func launchSpec(
        _ spec: AgentWorkflowAgentLaunchSpec,
        changingDestinationTo newDest: AgentWorkflowAgentLaunchSpec.Destination,
        fallbackDirectory: String?
    ) -> AgentWorkflowAgentLaunchSpec {
        var updated = spec
        let previousDestination = spec.destination
        updated.destination = newDest
        if newDest == .followBoundRole, previousDestination != .followBoundRole {
            updated.workingDirectory = nil
        } else if newDest == .newRoom, (updated.workingDirectory ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = fallbackDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            updated.workingDirectory = trimmed.isEmpty ? nil : trimmed
        }
        return updated
    }

    /// Guards async scoped fetches (Room catalog & custom Workflow definition) so late responses from
    /// an earlier selection never overwrite the currently selected Room or Workflow (R9-a P3).
    package static func shouldApplyScopedFetch<ID: Equatable>(
        requestID: UUID,
        latestRequestID: UUID,
        requestedID: ID,
        currentID: ID?
    ) -> Bool {
        requestID == latestRequestID && currentID == requestedID
    }

    /// Resolves Workflow role bindings/launch specs on save without auto-pruning stale v1 bindings during routine
    /// metadata/trigger edits (R6), and without stripping valid pre-existing explicit directories on untouched roles (R9-b).
    package static func resolvedWorkflowRoleOverridesForSave(
        existing: AgentScheduleWorkflowAction?,
        selectedDefinitionID: UUID,
        selectedRoomID: UUID,
        presetOptions: AgentWorkflowPresetOptions?,
        editedBindings: [UUID: AgentWorkflowTarget],
        editedLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec],
        activeRoleIDs: Set<UUID>
    ) -> (roleBindings: [UUID: AgentWorkflowTarget], roleLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec], isUnchangedStructure: Bool) {
        if let existing,
           existing.definitionID == selectedDefinitionID,
           existing.roomID == selectedRoomID,
           existing.presetOptions == presetOptions,
           editedBindings == existing.roleBindings,
           editedLaunchSpecs == existing.roleLaunchSpecs {
            return (existing.roleBindings, existing.roleLaunchSpecs, true)
        }
        let prunedBindings = activeRoleIDs.isEmpty
            ? editedBindings
            : editedBindings.filter { activeRoleIDs.contains($0.key) }
        let prunedLaunchSpecs = activeRoleIDs.isEmpty
            ? editedLaunchSpecs
            : editedLaunchSpecs.filter { activeRoleIDs.contains($0.key) }
        return (prunedBindings, prunedLaunchSpecs, false)
    }

    /// Filters Workflow role candidates strictly to members of the selected Room (R9-a).
    /// Never merges unrelated Host Agents outside the selected Room.
    package static func roomScopedWorkflowCandidates(
        roomID: UUID?,
        supportsRoomWorkflows: Bool,
        roomCatalogInstances: [AgentWorkflowInstance]?,
        localAgents: [AgentWorkflowInstance],
        room: WorkspaceRoom?
    ) -> [AgentWorkflowInstance] {
        guard let roomID else { return [] }
        let pool: [AgentWorkflowInstance]
        if supportsRoomWorkflows {
            if let roomCatalogInstances {
                pool = roomCatalogInstances
            } else if let room, room.id == roomID {
                pool = localAgents.filter { room.contains(agentID: $0.agentID) }
            } else {
                return []
            }
        } else if let room, room.id == roomID {
            pool = localAgents.filter { room.contains(agentID: $0.agentID) }
        } else {
            return []
        }
        var seen: Set<AgentID> = []
        var result: [AgentWorkflowInstance] = []
        for agent in pool where !agent.conversationID.isEmpty {
            if seen.insert(agent.agentID).inserted {
                result.append(agent)
            }
        }
        return result
    }

    package static func editorLoadTaskID(endpointID: String, hostID: UUID, isReady: Bool) -> String {
        "\(endpointID):\(hostID.uuidString):\(isReady)"
    }

    package static func hostRoomsTaskID(
        endpointID: String,
        hostID: UUID,
        isReady: Bool,
        roomStore: WorkspaceRoomStore?
    ) -> String {
        let localSyncToken: String
        if endpointID == "local", let roomStore {
            let roomIDs = roomStore.rooms.map(\.id.uuidString).joined(separator: ",")
            localSyncToken = "\(roomStore.source.scopeKey):\(roomStore.snapshot.revision):\(roomStore.isAuthoritativeOnline):\(roomStore.isReadOnlyCache):\(roomIDs)"
        } else {
            localSyncToken = "remote"
        }
        return "\(endpointID):\(hostID.uuidString):\(isReady):\(localSyncToken)"
    }

    package static func resolvedAvailableRooms(
        endpointID: String,
        loadedHostRooms: [WorkspaceRoom]?,
        localEnvironmentRooms: [WorkspaceRoom]?
    ) -> [WorkspaceRoom] {
        if let loadedHostRooms {
            return loadedHostRooms
        }
        // Only the local Host's own environment WorkspaceRoomStore shares authority with the editor;
        // remote Hosts must never fall back to the Viewer's Room store (F7-a).
        return endpointID == "local" ? (localEnvironmentRooms ?? []) : []
    }

    package static let standardAuthorizationDurationSeconds: [Int] = [900, 3_600, 14_400, 86_400]

    package static func authorizationDurationOptions(selected: Int, baseline: Int?) -> [Int] {
        var options = Set(standardAuthorizationDurationSeconds)
        if selected > 0 {
            options.insert(selected)
        }
        if let baseline, baseline > 0 {
            options.insert(baseline)
        }
        return options.sorted()
    }

    package static func formatAuthorizationDuration(_ seconds: Int) -> String {
        if seconds <= 0 {
            return "\(seconds) seconds"
        }
        if seconds > 86_400, seconds.isMultiple(of: 86_400) {
            return "\(seconds / 86_400) days"
        }
        if seconds.isMultiple(of: 3_600) {
            let hours = seconds / 3_600
            return hours == 1 ? "1 hour" : "\(hours) hours"
        }
        if seconds.isMultiple(of: 60) {
            let totalMinutes = seconds / 60
            let hours = totalMinutes / 60
            let minutes = totalMinutes % 60
            if hours == 0 {
                return minutes == 1 ? "1 minute" : "\(minutes) minutes"
            }
            let hourText = hours == 1 ? "1 hour" : "\(hours) hours"
            let minuteText = minutes == 1 ? "1 minute" : "\(minutes) minutes"
            return "\(hourText) \(minuteText)"
        }
        let hours = seconds / 3_600
        let minutes = (seconds % 3_600) / 60
        let remainingSeconds = seconds % 60
        var parts: [String] = []
        if hours > 0 {
            parts.append(hours == 1 ? "1 hour" : "\(hours) hours")
        }
        if minutes > 0 {
            parts.append(minutes == 1 ? "1 minute" : "\(minutes) minutes")
        }
        if remainingSeconds > 0 {
            parts.append(remainingSeconds == 1 ? "1 second" : "\(remainingSeconds) seconds")
        }
        return parts.joined(separator: " ")
    }

    package static func preservedUnavailableAgentTitle(
        selectedAgentID: String,
        availableAgents: [AgentWorkflowInstance],
        existingAction: AgentScheduleMessageAction?
    ) -> String? {
        let trimmed = selectedAgentID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !availableAgents.contains(where: { $0.agentID.rawValue == trimmed }) else {
            return nil
        }
        if let existingAction,
           existingAction.agentID.rawValue == trimmed,
           let name = existingAction.displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return "\(name) (offline)"
        }
        return "\(trimmed) (offline)"
    }

    package static func preservedUnavailableWorkflowTitle(
        selectedWorkflowID: UUID?,
        availableWorkflows: [AgentWorkflowDefinitionSummary],
        existingAction: AgentScheduleWorkflowAction?
    ) -> String? {
        guard let selectedWorkflowID,
              !availableWorkflows.contains(where: { $0.id == selectedWorkflowID }) else {
            return nil
        }
        if let existingAction,
           existingAction.definitionID == selectedWorkflowID,
           let name = existingAction.definitionName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return "\(name) (unavailable)"
        }
        return "\(selectedWorkflowID.uuidString) (unavailable)"
    }

    package static func enginePickerOptions(availableEngines: [String], selectedPluginID: String) -> [String] {
        let trimmed = selectedPluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, !availableEngines.contains(selectedPluginID) {
            return [selectedPluginID] + availableEngines
        }
        return availableEngines
    }

    package static func preservedUnavailableRoomTitle(
        selectedRoomID: String,
        availableRooms: [WorkspaceRoom],
        existingAction: AgentScheduleWorkflowAction?
    ) -> String? {
        let trimmed = selectedRoomID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !availableRooms.contains(where: { $0.id.uuidString.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return nil
        }
        if let existingAction,
           existingAction.roomID.uuidString.caseInsensitiveCompare(trimmed) == .orderedSame,
           let name = existingAction.roomName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return "\(name) (unavailable)"
        }
        return trimmed
    }

    private var availableRooms: [WorkspaceRoom] {
        Self.resolvedAvailableRooms(
            endpointID: endpoint.id,
            loadedHostRooms: loadedHostRooms,
            localEnvironmentRooms: roomStore?.rooms
        )
    }

    private var selectedRoomUUID: UUID? {
        UUID(uuidString: selectedRoomID.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var selectedWorkspaceRoom: WorkspaceRoom? {
        guard let roomID = selectedRoomUUID else { return nil }
        return availableRooms.first(where: { $0.id == roomID })
    }

    private var workflowCandidateAgents: [AgentWorkflowInstance] {
        Self.roomScopedWorkflowCandidates(
            roomID: selectedRoomUUID,
            supportsRoomWorkflows: endpoint.supportsRoomWorkflows,
            roomCatalogInstances: loadedRoomCatalog,
            localAgents: availableAgents,
            room: selectedWorkspaceRoom
        )
    }

    private var existingMessageAction: AgentScheduleMessageAction? {
        guard case let .sendAgentMessage(msg) = baselineSchedule?.action else { return nil }
        return msg
    }

    private var existingWorkflowAction: AgentScheduleWorkflowAction? {
        guard case let .startWorkflow(wf) = baselineSchedule?.action else { return nil }
        return wf
    }

    private var isUnchangedWorkflowStructure: Bool {
        guard actionKind == .workflow,
              let existingWF = existingWorkflowAction,
              let definitionID = selectedWorkflowID,
              let roomID = selectedRoomUUID,
              case let .success(opts) = currentPresetOptionsResult else {
            return false
        }
        return Self.resolvedWorkflowRoleOverridesForSave(
            existing: existingWF,
            selectedDefinitionID: definitionID,
            selectedRoomID: roomID,
            presetOptions: opts,
            editedBindings: roleBindings,
            editedLaunchSpecs: roleLaunchSpecs,
            activeRoleIDs: Set(activeWorkflowResolution?.roles.map(\.id) ?? [])
        ).isUnchangedStructure
    }

    private var availableEngineIDs: [String] {
        let catalogEngines = launchCatalog?.engines.filter { $0.unavailableReason == nil }.map(\.id) ?? []
        if !catalogEngines.isEmpty {
            return catalogEngines
        }
        return ["codex", "claude-code", "antigravity", "opencode", "pi"]
    }

    private var builtTrigger: Result<AgentScheduleTrigger, AgentScheduleError> {
        let now = Date()
        let trigger: AgentScheduleTrigger
        switch triggerKind {
        case .once:
            if enabled && onceDate <= now {
                return .failure(AgentScheduleError("One-shot schedule time must be in the future."))
            }
            trigger = .once(at: onceDate)
        case .interval:
            trigger = Self.resolvedIntervalTrigger(
                minutes: intervalMinutes,
                preservedAnchor: baselineIntervalAnchor,
                initialMinutes: baselineIntervalMinutes,
                now: now
            )
        case .daily:
            trigger = .daily(hour: dailyHour, minute: dailyMinute)
        case .weekly:
            trigger = .weekly(weekdays: Array(weeklyDays).sorted(), hour: dailyHour, minute: dailyMinute)
        case .cron:
            trigger = .cron(expression: cronExpression).normalized()
        }
        do {
            try trigger.validate(referenceDate: now, in: hostTimeZone)
            return .success(trigger)
        } catch let err as AgentScheduleError {
            return .failure(err)
        } catch {
            return .failure(AgentScheduleError(error.localizedDescription))
        }
    }

    private var previewDates: [Date] {
        guard case let .success(trigger) = builtTrigger else { return [] }
        return trigger.previewNextFireDates(count: 3, after: Date(), in: hostTimeZone)
    }

    private var validationError: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter a schedule name."
        }
        if case let .failure(err) = builtTrigger {
            return err.localizedDescription
        }
        if busyChoice == .deferRetry, !(AgentScheduleWire.minimumDeferRetryMinutes...AgentScheduleWire.maximumDeferRetryMinutes).contains(maxDelayMinutes) {
            return "Defer window must be between 1 and 1440 minutes."
        }
        switch actionKind {
        case .message:
            if selectedAgentID.isEmpty || AgentID(rawValue: selectedAgentID) == nil {
                return "Select a target Agent."
            }
            do {
                try AgentScheduleWire.validatePlainText(messageText, fieldName: "Message text", allowEmpty: false)
            } catch {
                return error.localizedDescription
            }
        case .workflow:
            if selectedWorkflowID == nil {
                return "Select a workflow configuration."
            }
            if UUID(uuidString: selectedRoomID.trimmingCharacters(in: .whitespacesAndNewlines)) == nil {
                return "Select a Room."
            }
            if case let .failure(err) = currentPresetOptionsResult {
                return err.localizedDescription
            }
            do {
                try AgentScheduleWire.validatePlainText(workflowInputText, fieldName: "Workflow initial input", allowEmpty: true)
            } catch {
                return error.localizedDescription
            }
            // R6: Routine metadata/trigger/input edits on an existing Workflow schedule whose target structure
            // has NOT been edited preserve the saved pinned revision/bindings without forcing v2 re-binding.
            if !isUnchangedWorkflowStructure {
                if let roomCatalogError, selectedWorkspaceRoom == nil {
                    return "Could not load Room members: \(roomCatalogError)"
                }
                guard let resolution = activeWorkflowResolution else {
                    return "Loading workflow roles…"
                }
                let allowedRoomAgentIDs = Set(workflowCandidateAgents.map(\.agentID))
                for role in resolution.roles {
                    if let spec = roleLaunchSpecs[role.id] {
                        do {
                            try spec.validate(fallbackWorkingDirectory: resolution.definition.workingDirectory)
                        } catch {
                            return "Role '\(role.name)': \(error.localizedDescription)"
                        }
                    } else if let target = roleBindings[role.id] {
                        // R9-a: Bound role target must belong to the selected Room!
                        let inRoom = allowedRoomAgentIDs.contains(target.agentID)
                            || (selectedWorkspaceRoom?.contains(agentID: target.agentID) == true)
                        if !inRoom {
                            return "Role '\(role.name)' target Agent is not a member of the selected Room."
                        }
                    } else if resolution.definition.agentTargets?[role.id] != nil
                        || resolution.definition.agentLaunchSpecs?[role.id] != nil {
                        continue
                    } else {
                        return "Assign an Agent or Auto-create for role '\(role.name)'."
                    }
                }
            }
        }
        return nil
    }

    package var body: some View {
        NavigationStack {
            Form {
                if let error {
                    Section {
                        Text(error)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("schedule-editor-error")
                    }
                }

                Section("General") {
                    TextField("Name", text: $name)
                        .accessibilityIdentifier("schedule-editor-name")
                    Toggle("Enabled", isOn: $enabled)
                        .accessibilityIdentifier("schedule-editor-enabled")
                }

                Section("Schedule (\(baselineTimeZoneID))") {
                    Picker("Frequency", selection: $triggerKind) {
                        ForEach(TriggerKind.allCases) { kind in
                            Text(kind.rawValue).tag(kind)
                        }
                    }
                    .accessibilityIdentifier("schedule-editor-trigger-kind")

                    switch triggerKind {
                    case .once:
                        DatePicker("Fire At", selection: $onceDate)
                            .environment(\.timeZone, hostTimeZone)
                            .environment(\.calendar, hostCalendar)
                            .accessibilityIdentifier("schedule-editor-once-date")
                    case .interval:
                        Stepper("Every \(intervalMinutes) minute\(intervalMinutes == 1 ? "" : "s")", value: $intervalMinutes, in: 1...10_080)
                            .accessibilityIdentifier("schedule-editor-interval")
                    case .daily:
                        timePickers
                    case .weekly:
                        weekdayToggles
                        timePickers
                    case .cron:
                        TextField("5-field numeric cron (e.g. 0 9 * * 1-5)", text: $cronExpression)
                            .font(.body.monospaced())
                            .accessibilityIdentifier("schedule-editor-cron")
                        Text("Format: minute hour day-of-month month day-of-week (0/7 = Sun).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if case let .failure(err) = builtTrigger {
                        Label(err.localizedDescription, symbol: .exclamationmarkTriangle)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("schedule-editor-trigger-error")
                    } else if !previewDates.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Upcoming fires (\(baselineTimeZoneID))")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            ForEach(Array(previewDates.enumerated()), id: \.offset) { _, date in
                                Text(AgentScheduleDateFormatting.format(date, timeZoneID: baselineTimeZoneID))
                                    .font(.caption.monospacedDigit())
                            }
                        }
                        .accessibilityIdentifier("schedule-editor-preview")
                    }
                }

                Section("Action") {
                    Picker("Type", selection: $actionKind) {
                        ForEach(ActionKind.allCases) { kind in
                            Text(kind.rawValue).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("schedule-editor-action-kind")

                    switch actionKind {
                    case .message:
                        let preservedAgentTitle = Self.preservedUnavailableAgentTitle(
                            selectedAgentID: selectedAgentID,
                            availableAgents: availableAgents,
                            existingAction: existingMessageAction
                        )
                        if loadingCatalog {
                            ProgressView("Loading Agents…")
                        } else if availableAgents.isEmpty && preservedAgentTitle == nil {
                            Text("No live Agents found on \(endpoint.name).")
                                .foregroundStyle(.secondary)
                        } else {
                            Picker("Target Agent", selection: $selectedAgentID) {
                                if !availableAgents.isEmpty {
                                    Text("Select an Agent").tag("")
                                }
                                if let preservedAgentTitle {
                                    Text(preservedAgentTitle).tag(selectedAgentID)
                                }
                                ForEach(availableAgents, id: \.agentID.rawValue) { agent in
                                    Text("\(agent.displayName) · \(agent.pluginID)")
                                        .tag(agent.agentID.rawValue)
                                }
                            }
                            .accessibilityIdentifier("schedule-editor-agent-picker")
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Plain-text message (\(messageText.utf8.count) / \(AgentScheduleWire.maximumMessageTextBytes) bytes)")
                                .font(.caption)
                                .foregroundStyle(messageText.utf8.count > AgentScheduleWire.maximumMessageTextBytes ? .red : .secondary)
                            TextEditor(text: $messageText)
                                .frame(minHeight: 88)
                                .accessibilityIdentifier("schedule-editor-message-text")
                        }

                    case .workflow:
                        if loadingCatalog {
                            ProgressView("Loading workflows…")
                        } else {
                            let preservedWorkflowTitle = Self.preservedUnavailableWorkflowTitle(
                                selectedWorkflowID: selectedWorkflowID,
                                availableWorkflows: availableWorkflows,
                                existingAction: existingWorkflowAction
                            )
                            Picker("Workflow", selection: $selectedWorkflowID) {
                                Text("Select a workflow").tag(UUID?.none)
                                if let preservedWorkflowTitle, let selectedWorkflowID {
                                    Text(preservedWorkflowTitle).tag(UUID?.some(selectedWorkflowID))
                                }
                                ForEach(availableWorkflows) { wf in
                                    Text(wf.name).tag(UUID?.some(wf.id))
                                }
                            }
                            .accessibilityIdentifier("schedule-editor-workflow-picker")
                        }
                        if !availableRooms.isEmpty {
                            let preservedTitle = Self.preservedUnavailableRoomTitle(
                                selectedRoomID: selectedRoomID,
                                availableRooms: availableRooms,
                                existingAction: existingWorkflowAction
                            )
                            Picker("Room", selection: $selectedRoomID) {
                                Text("Select a Room").tag("")
                                if let preservedTitle {
                                    Text(preservedTitle).tag(selectedRoomID)
                                }
                                ForEach(availableRooms) { room in
                                    Text(room.name).tag(room.id.uuidString)
                                }
                            }
                            .accessibilityIdentifier("schedule-editor-room-picker")
                        } else {
                            TextField("Room UUID", text: $selectedRoomID)
                                .font(.body.monospaced())
                                .accessibilityIdentifier("schedule-editor-room-id")
                        }
                        if let selectedWorkflowID, let scenario = AgentWorkflowScenario.builtIn(id: selectedWorkflowID) {
                            if scenario.group == .development {
                                Toggle("Include Commit step", isOn: $presetCommit)
                                Toggle("Include Acceptance Testing", isOn: $presetAcceptance)
                            } else if scenario == .release {
                                Toggle("Include Publish step", isOn: $presetPublish)
                                if presetPublish {
                                    Toggle("Require artifacts", isOn: $presetRequiresArtifacts)
                                }
                            }
                            if activeWorkflowResolution?.definition.loop != nil || !presetMaxRoundsText.isEmpty {
                                TextField("Max rounds (optional)", text: $presetMaxRoundsText)
                                    .accessibilityIdentifier("schedule-editor-max-rounds")
                            }
                        }
                        if let resolution = activeWorkflowResolution, !resolution.roles.isEmpty {
                            if let roomCatalogError {
                                Label("Could not load Room members: \(roomCatalogError)", symbol: .exclamationmarkTriangle)
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                            workflowRoleAssignments(resolution.roles, defaultDirectory: resolution.definition.workingDirectory)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Initial task input (plain text only)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextEditor(text: $workflowInputText)
                                .frame(minHeight: 72)
                                .accessibilityIdentifier("schedule-editor-workflow-input")
                        }
                        Picker("Authorization Window", selection: $authDurationSeconds) {
                            ForEach(
                                Self.authorizationDurationOptions(
                                    selected: authDurationSeconds,
                                    baseline: existingWorkflowAction?.authorizationDurationSeconds
                                ),
                                id: \.self
                            ) { seconds in
                                Text(Self.formatAuthorizationDuration(seconds)).tag(seconds)
                            }
                        }
                        .accessibilityIdentifier("schedule-editor-auth-window")
                    }
                }

                Section("Busy Policy & Notifications") {
                    Picker("When Target Is Busy", selection: $busyChoice) {
                        ForEach(BusyChoice.allCases) { choice in
                            Text(choice.rawValue).tag(choice)
                        }
                    }
                    .accessibilityIdentifier("schedule-editor-busy-policy")

                    if busyChoice == .deferRetry {
                        Stepper("Max defer window: \(maxDelayMinutes) min", value: $maxDelayMinutes, in: 1...1_440)
                            .accessibilityIdentifier("schedule-editor-defer-minutes")
                    }

                    Toggle("Notify on failure, skip, or missed", isOn: $notifyOnFailure)
                    Toggle("Notify on completion", isOn: $notifyOnCompletion)
                }
            }
            .navigationTitle(baselineSchedule == nil ? "New Timer" : "Edit Timer")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("schedule-editor-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") {
                        save()
                    }
                    .disabled(saving || validationError != nil || !endpoint.isReady)
                    .accessibilityIdentifier("schedule-editor-save")
                }
            }
            .task(id: Self.editorLoadTaskID(endpointID: endpoint.id, hostID: hostID, isReady: endpoint.isReady)) {
                guard !Task.isCancelled, endpoint.isReady else { return }
                await loadTargets()
            }
            .task(id: Self.hostRoomsTaskID(endpointID: endpoint.id, hostID: hostID, isReady: endpoint.isReady, roomStore: roomStore)) {
                guard !Task.isCancelled, endpoint.isReady else { return }
                guard await loadHostRooms(), !Task.isCancelled else { return }
                if selectedRoomID.isEmpty, let firstRoom = availableRooms.first {
                    selectedRoomID = firstRoom.id.uuidString
                }
                await loadRoomAgents()
            }
            .task(id: selectedWorkflowID) {
                await loadSelectedCustomDefinition()
            }
            .task(id: selectedRoomID) {
                await loadRoomAgents()
            }
        }
        #if os(macOS)
            .frame(minWidth: 460, minHeight: 560)
        #endif
    }

    @ViewBuilder
    private func workflowRoleAssignments(_ roles: [AgentWorkflowParticipant], defaultDirectory: String?) -> some View {
        ForEach(roles, id: \.id) { role in
            let currentSelection: String = {
                if roleLaunchSpecs[role.id] != nil {
                    return "__auto_create__"
                }
                if let target = roleBindings[role.id] {
                    return target.agentID.rawValue
                }
                return ""
            }()
            VStack(alignment: .leading, spacing: 6) {
                Picker("Role: \(role.name)", selection: Binding(
                    get: { currentSelection },
                    set: { choice in
                        if choice == "__auto_create__" {
                            roleBindings.removeValue(forKey: role.id)
                            let defaultPlugin = availableEngineIDs.first ?? "codex"
                            let existingSpec = roleLaunchSpecs[role.id]
                            let fallbackDir = existingSpec?.workingDirectory
                                ?? defaultDirectory
                                ?? endpoint.hostHomeDirectory
                                ?? ""
                            roleLaunchSpecs[role.id] = AgentWorkflowAgentLaunchSpec(
                                pluginID: existingSpec?.pluginID ?? defaultPlugin,
                                destination: existingSpec?.destination ?? .newRoom,
                                workingDirectory: fallbackDir.isEmpty ? nil : fallbackDir
                            )
                        } else if let agentID = AgentID(rawValue: choice),
                                  let matched = workflowCandidateAgents.first(where: { $0.agentID == agentID }) {
                            roleLaunchSpecs.removeValue(forKey: role.id)
                            roleBindings[role.id] = matched.target
                        } else {
                            roleBindings.removeValue(forKey: role.id)
                            roleLaunchSpecs.removeValue(forKey: role.id)
                        }
                    }
                )) {
                    Text("Select Agent or Auto-create").tag("")
                    Text("Auto-create new Agent").tag("__auto_create__")
                    if let target = roleBindings[role.id],
                       !workflowCandidateAgents.contains(where: { $0.agentID == target.agentID }) {
                        Text("\(target.agentID.rawValue) (offline)").tag(target.agentID.rawValue)
                    }
                    ForEach(workflowCandidateAgents, id: \.agentID.rawValue) { agent in
                        Text("\(agent.displayName) · \(agent.pluginID)")
                            .tag(agent.agentID.rawValue)
                    }
                }
                .accessibilityIdentifier("schedule-editor-role-\(role.id.uuidString)")

                if let spec = roleLaunchSpecs[role.id] {
                    Picker("Engine (\(role.name))", selection: Binding(
                        get: { spec.pluginID },
                        set: { newPlugin in
                            var updated = spec
                            updated.pluginID = newPlugin
                            roleLaunchSpecs[role.id] = updated
                        }
                    )) {
                        ForEach(
                            Self.enginePickerOptions(availableEngines: availableEngineIDs, selectedPluginID: spec.pluginID),
                            id: \.self
                        ) { engineID in
                            Text(engineID).tag(engineID)
                        }
                    }
                    .accessibilityIdentifier("schedule-editor-role-engine-\(role.id.uuidString)")
                    Picker("Folder Mode (\(role.name))", selection: Binding(
                        get: { spec.destination },
                        set: { newDest in
                            // R9-b: Clear stale explicit `workingDirectory` ONLY when transitioning INTO `.followBoundRole`.
                            roleLaunchSpecs[role.id] = Self.launchSpec(
                                spec,
                                changingDestinationTo: newDest,
                                fallbackDirectory: defaultDirectory ?? endpoint.hostHomeDirectory
                            )
                        }
                    )) {
                        Text("New folder session").tag(AgentWorkflowAgentLaunchSpec.Destination.newRoom)
                        Text("Follow bound role folder").tag(AgentWorkflowAgentLaunchSpec.Destination.followBoundRole)
                        if spec.destination == .existingRoom {
                            Text("Specific existing folder").tag(AgentWorkflowAgentLaunchSpec.Destination.existingRoom)
                        }
                    }
                    if spec.destination == .newRoom {
                        TextField("Working folder path", text: Binding(
                            get: { spec.workingDirectory ?? "" },
                            set: { newDir in
                                var updated = spec
                                let trimmed = newDir.trimmingCharacters(in: .whitespacesAndNewlines)
                                updated.workingDirectory = trimmed.isEmpty ? nil : trimmed
                                roleLaunchSpecs[role.id] = updated
                            }
                        ))
                        .font(.body.monospaced())
                        .accessibilityIdentifier("schedule-editor-role-dir-\(role.id.uuidString)")
                    }
                }
            }
        }
    }

    private var timePickers: some View {
        HStack {
            Picker("Hour", selection: $dailyHour) {
                ForEach(0..<24, id: \.self) { h in
                    Text(String(format: "%02d", h)).tag(h)
                }
            }
            Picker("Minute", selection: $dailyMinute) {
                ForEach(0..<60, id: \.self) { m in
                    Text(String(format: "%02d", m)).tag(m)
                }
            }
        }
    }

    private var weekdayToggles: some View {
        HStack(spacing: 6) {
            ForEach(AgentScheduleWeekday.allCases, id: \.self) { day in
                let selected = weeklyDays.contains(day)
                Button(day.shortTitle) {
                    if selected {
                        weeklyDays.remove(day)
                    } else {
                        weeklyDays.insert(day)
                    }
                }
                .buttonStyle(.bordered)
                .tint(selected ? .accentColor : .secondary)
                .font(.caption)
            }
        }
    }

    private func loadTargets() async {
        guard !Task.isCancelled, endpoint.isReady else { return }
        let requestID = UUID()
        targetsRequestID = requestID
        loadingCatalog = true
        error = nil
        defer {
            if targetsRequestID == requestID {
                loadingCatalog = false
            }
        }
        do {
            // R17: Consume all catalog pages via `endpoint.instances(hostID:)`.
            async let instancesTask = endpoint.instances(hostID: hostID)
            async let configsTask = endpoint.configurations(hostID: hostID)
            let instances = try await instancesTask
            let configs = try await configsTask
            guard !Task.isCancelled, targetsRequestID == requestID else { return }
            availableAgents = instances.filter { !$0.conversationID.isEmpty }
            availableWorkflows = configs.items
            if let launchResp = try? await endpoint.request(.launchCatalog(pluginID: nil, providerID: nil, refresh: false), hostID: hostID) {
                guard !Task.isCancelled, targetsRequestID == requestID else { return }
                launchCatalog = launchResp.launchCatalog
            }
            guard !Task.isCancelled, targetsRequestID == requestID else { return }
            if selectedAgentID.isEmpty, let first = availableAgents.first {
                selectedAgentID = first.agentID.rawValue
            }
            if selectedWorkflowID == nil, let first = availableWorkflows.first {
                selectedWorkflowID = first.id
            }
            if selectedRoomID.isEmpty, let firstRoom = availableRooms.first {
                selectedRoomID = firstRoom.id.uuidString
            }
            await loadSelectedCustomDefinition()
            guard !Task.isCancelled, targetsRequestID == requestID else { return }
            await loadRoomAgents()
        } catch {
            guard !Task.isCancelled, targetsRequestID == requestID else { return }
            self.error = error.localizedDescription
        }
    }

    @discardableResult
    private func loadHostRooms() async -> Bool {
        guard !Task.isCancelled, endpoint.isReady else { return false }
        let requestID = UUID()
        hostRoomsRequestID = requestID
        do {
            let response = try await endpoint.requestSchedule(.rooms, hostID: hostID)
            guard !Task.isCancelled, hostRoomsRequestID == requestID else { return false }
            loadedHostRooms = response.rooms
            return true
        } catch let scheduleError as AgentScheduleError where scheduleError.code == "room_unavailable" {
            guard !Task.isCancelled, hostRoomsRequestID == requestID else { return false }
            loadedHostRooms = []
            return true
        } catch {
            guard !Task.isCancelled, hostRoomsRequestID == requestID else { return false }
            loadedHostRooms = nil
            return false
        }
    }

    private func loadSelectedCustomDefinition() async {
        guard !Task.isCancelled, endpoint.isReady else { return }
        let requestID = UUID()
        customDefinitionRequestID = requestID
        guard let workflowID = selectedWorkflowID else {
            fetchedCustomDefinition = nil
            return
        }
        if AgentWorkflowScenario.builtIn(id: workflowID) != nil {
            fetchedCustomDefinition = nil
            return
        }
        if let resp = try? await endpoint.request(.definition(workflowID), hostID: hostID) {
            guard !Task.isCancelled,
                  Self.shouldApplyScopedFetch(
                      requestID: requestID,
                      latestRequestID: customDefinitionRequestID,
                      requestedID: workflowID,
                      currentID: selectedWorkflowID
                  ) else { return }
            fetchedCustomDefinition = resp.definition
        }
    }

    private func loadRoomAgents() async {
        guard !Task.isCancelled, endpoint.isReady else { return }
        let requestID = UUID()
        roomCatalogRequestID = requestID
        loadedRoomCatalog = nil
        roomCatalogError = nil
        guard let roomID = selectedRoomUUID else {
            return
        }
        guard endpoint.supportsRoomWorkflows else {
            return
        }
        do {
            let resp = try await endpoint.request(.roomCatalog(roomID: roomID), hostID: hostID)
            guard !Task.isCancelled,
                  Self.shouldApplyScopedFetch(
                      requestID: requestID,
                      latestRequestID: roomCatalogRequestID,
                      requestedID: roomID,
                      currentID: selectedRoomUUID
                  ) else { return }
            loadedRoomCatalog = resp.roomCatalog?.instances ?? []
        } catch {
            guard !Task.isCancelled,
                  Self.shouldApplyScopedFetch(
                      requestID: requestID,
                      latestRequestID: roomCatalogRequestID,
                      requestedID: roomID,
                      currentID: selectedRoomUUID
                  ) else { return }
            roomCatalogError = error.localizedDescription
        }
    }

    private func save() {
        guard !saving else { return }
        guard case let .success(trigger) = builtTrigger else {
            if case let .failure(err) = builtTrigger {
                error = err.localizedDescription
            }
            return
        }
        let actionDraft: AgentScheduleActionDraft
        switch actionKind {
        case .message:
            guard let agentID = AgentID(rawValue: selectedAgentID) else {
                error = "Select a valid target Agent."
                return
            }
            actionDraft = .sendAgentMessage(agentID: agentID, text: messageText)
        case .workflow:
            guard let definitionID = selectedWorkflowID, let roomID = selectedRoomUUID else {
                error = "Select a workflow configuration and Room."
                return
            }
            let presetOptions: AgentWorkflowPresetOptions?
            switch currentPresetOptionsResult {
            case let .success(opts):
                presetOptions = opts
            case let .failure(err):
                error = err.localizedDescription
                return
            }
            let existingWF = existingWorkflowAction
            let activeRoleIDs = Set(activeWorkflowResolution?.roles.map(\.id) ?? [])
            // R6 & R9-b: Preserve saved v1 role bindings verbatim when only metadata/trigger changed,
            // and strip stale workingDirectory from `.followBoundRole` specs when structure changed.
            let resolvedOverrides = Self.resolvedWorkflowRoleOverridesForSave(
                existing: existingWF,
                selectedDefinitionID: definitionID,
                selectedRoomID: roomID,
                presetOptions: presetOptions,
                editedBindings: roleBindings,
                editedLaunchSpecs: roleLaunchSpecs,
                activeRoleIDs: activeRoleIDs
            )
            actionDraft = .startWorkflow(
                definitionID: definitionID,
                roomID: roomID,
                initialInputText: workflowInputText,
                presetOptions: presetOptions,
                roleBindings: resolvedOverrides.roleBindings,
                roleLaunchSpecs: resolvedOverrides.roleLaunchSpecs,
                authorizationDurationSeconds: authDurationSeconds,
                notifyOnAgentCompletion: existingWF?.notifyOnAgentCompletion,
                allowDirectoryMismatch: existingWF?.allowDirectoryMismatch,
                confirmedDirectoryFingerprint: existingWF?.confirmedDirectoryFingerprint
            )
        }

        let busyPolicy: AgentScheduleBusyPolicy = busyChoice == .skip ? .skip : .deferRetry(maxDelayMinutes: maxDelayMinutes)
        let draft = AgentScheduleDraft(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            enabled: enabled,
            trigger: trigger,
            action: actionDraft,
            busyPolicy: busyPolicy,
            notifyOnCompletion: notifyOnCompletion,
            notifyOnFailure: notifyOnFailure
        )

        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                let response: AgentScheduleResponse
                if let baselineSchedule {
                    response = try await endpoint.requestSchedule(
                        .update(id: baselineSchedule.id, expectedRevision: baselineSchedule.revision, draft: draft),
                        hostID: hostID
                    )
                } else {
                    response = try await endpoint.requestSchedule(.create(draft: draft), hostID: hostID)
                }
                if let saved = response.schedule {
                    onSaved(saved)
                    dismiss()
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
