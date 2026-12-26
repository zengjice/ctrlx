import SwiftUI

@MainActor
struct AgentWorkflowContinueSheet: View {
    let prompt: AgentWorkflowContinuePrompt
    let canSubmit: Bool
    let submitting: Bool
    let cancel: () -> Void
    let confirm: (_ roundLimit: Int?, _ authorizationExpiresAt: Date?) -> Void
    @State private var roundLimitText: String
    @State private var expiresAt: Date
    @FocusState private var roundLimitFieldFocused: Bool
    @Environment(\.agentWorkflowNow) private var now

    init(
        prompt: AgentWorkflowContinuePrompt,
        canSubmit: Bool,
        submitting: Bool = false,
        cancel: @escaping () -> Void,
        confirm: @escaping (_ roundLimit: Int?, _ authorizationExpiresAt: Date?) -> Void
    ) {
        self.prompt = prompt
        self.canSubmit = canSubmit
        self.submitting = submitting
        self.cancel = cancel
        self.confirm = confirm
        self._roundLimitText = State(initialValue: String(prompt.defaultRoundLimit))
        self._expiresAt = State(initialValue: Date().addingTimeInterval(86_400))
    }

    private var validation: AgentWorkflowRoundLimitValidation {
        AgentWorkflowRoundLimitInput.validate(roundLimitText, minimum: prompt.minimumRoundLimit)
    }

    private var parsedRoundLimit: Int? {
        validation.value
    }

    private var isSubmitDisabled: Bool {
        !canSubmit
            || submitting
            || (prompt.showsRoundLimitEditor && parsedRoundLimit == nil)
            || (prompt.requiresAuthorizationRenewal && expiresAt <= now())
    }

    private var showsNotices: Bool {
        prompt.authorizationUpdatedNotice != nil
            || prompt.authorizationExpiredNotice != nil
            || prompt.errorMessage != nil
    }

    private var navigationTitle: String {
        #if os(iOS)
            if prompt.requiresRoundLimitIncrease, prompt.requiresAuthorizationRenewal {
                "Continue workflow"
            } else if prompt.requiresRoundLimitIncrease {
                "Maximum rounds"
            } else if prompt.requiresAuthorizationRenewal {
                "Renew authorization"
            } else {
                "Continue workflow"
            }
        #else
            if prompt.requiresRoundLimitIncrease, prompt.requiresAuthorizationRenewal {
                "Continue workflow"
            } else if prompt.requiresRoundLimitIncrease {
                "Increase maximum rounds"
            } else if prompt.requiresAuthorizationRenewal {
                "Renew workflow authorization"
            } else {
                "Continue workflow"
            }
        #endif
    }

    private var confirmButtonTitle: String {
        #if os(iOS)
            prompt.requiresAuthorizationRenewal ? "Authorize" : "Continue"
        #else
            prompt.requiresAuthorizationRenewal ? "Authorize & continue" : "Continue"
        #endif
    }

    private var stepperValue: Binding<Int> {
        Binding(
            get: {
                if let parsed = parsedRoundLimit {
                    return parsed
                }
                return prompt.minimumRoundLimit
            },
            set: { next in
                let clamped = min(max(next, prompt.minimumRoundLimit), AgentWorkflowRoundLimitInput.maximumAllowed)
                roundLimitText = String(clamped)
            }
        )
    }

    private func submit() {
        guard !isSubmitDisabled else { return }
        roundLimitFieldFocused = false
        let requestedLimit: Int? = if prompt.showsRoundLimitEditor, let value = parsedRoundLimit {
            value == prompt.currentRoundLimit && !prompt.requiresRoundLimitIncrease ? nil : value
        } else {
            nil
        }
        let requestedExpiry: Date? = prompt.requiresAuthorizationRenewal ? expiresAt : nil
        confirm(requestedLimit, requestedExpiry)
    }

    private var roundLimitInputControls: some View {
        HStack(spacing: 8) {
            TextField("", text: $roundLimitText, prompt: Text("\(prompt.minimumRoundLimit)"))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(minWidth: 64, maxWidth: 96)
                .disabled(submitting)
                .focused($roundLimitFieldFocused)
            #if os(iOS)
                .keyboardType(.numberPad)
            #endif
                .onSubmit(submit)
                .accessibilityLabel("Maximum rounds")
                .accessibilityIdentifier("workflow-continue-round-limit-field")
            Stepper("", value: stepperValue, in: prompt.minimumRoundLimit...AgentWorkflowRoundLimitInput.maximumAllowed)
                .labelsHidden()
                .disabled(submitting)
                .accessibilityLabel("Adjust maximum rounds")
                .accessibilityIdentifier("workflow-continue-round-limit-stepper")
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if showsNotices {
                    Section {
                        if let notice = prompt.authorizationUpdatedNotice {
                            Text(notice)
                                .font(.callout)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("workflow-continue-auth-updated-notice")
                        }
                        if let notice = prompt.authorizationExpiredNotice {
                            Text(notice)
                                .font(.callout)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("workflow-continue-auth-expired-notice")
                        }
                        if let error = prompt.errorMessage {
                            Text(error)
                                .font(.callout)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("workflow-continue-error")
                        }
                    }
                }
                if prompt.showsRoundLimitEditor {
                    Section {
                        Text(
                            prompt.requiresRoundLimitIncrease
                                ? "Round \(prompt.currentRound) of \(prompt.currentRoundLimit) completed. Increase the maximum rounds to continue."
                                : "Current round: \(prompt.currentRound) of \(prompt.currentRoundLimit)."
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 10) {
                                Text("Maximum rounds")
                                    .fixedSize(horizontal: true, vertical: false)
                                Spacer(minLength: 4)
                                roundLimitInputControls
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Maximum rounds")
                                roundLimitInputControls
                            }
                        }
                        if prompt.requiresRoundLimitIncrease {
                            HStack(spacing: 8) {
                                ForEach(AgentWorkflowRoundLimitInput.quickIncrementDeltas, id: \.self) { delta in
                                    let target = AgentWorkflowRoundLimitInput.incremented(prompt.baseRoundLimitForIncrements, by: delta)
                                    let selected = target != nil && parsedRoundLimit == target
                                    Button("+\(delta)") {
                                        if let target {
                                            roundLimitText = String(target)
                                        }
                                    }
                                    .modifier(QuickIncrementButtonStyle(selected: selected))
                                    .disabled(submitting || target == nil)
                                    .accessibilityLabel("Add \(delta) \(delta == 1 ? "round" : "rounds")")
                                    .accessibilityIdentifier("workflow-continue-round-limit-plus-\(delta)")
                                }
                                Spacer(minLength: 0)
                                Text("Min \(prompt.minimumRoundLimit)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let validationError = validation.errorMessage(requiresIncrease: prompt.requiresRoundLimitIncrease) {
                            Text(validationError)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("workflow-continue-round-limit-error")
                        }
                    }
                }
                if prompt.requiresAuthorizationRenewal {
                    Section {
                        Text("Authorize this workflow to continue sending tasks until the selected time. Completed results and the current round are kept.")
                            .fixedSize(horizontal: false, vertical: true)
                        ViewThatFits(in: .horizontal) {
                            DatePicker("Authorization expires", selection: $expiresAt, in: now()..., displayedComponents: [.date, .hourAndMinute])
                                .disabled(submitting)
                                .accessibilityIdentifier("workflow-continue-expiration-picker")
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Authorization expires")
                                DatePicker("", selection: $expiresAt, in: now()..., displayedComponents: [.date, .hourAndMinute])
                                    .labelsHidden()
                                    .disabled(submitting)
                                    .accessibilityLabel("Authorization expires")
                                    .accessibilityIdentifier("workflow-continue-expiration-picker")
                            }
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            #if os(macOS)
                .formStyle(.grouped)
            #endif
                .navigationTitle(navigationTitle)
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: cancel)
                            .disabled(submitting)
                            .accessibilityIdentifier("workflow-cancel-renewal")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(confirmButtonTitle, action: submit)
                            .disabled(isSubmitDisabled)
                            .accessibilityIdentifier("workflow-confirm-renewal")
                    }
                    #if os(iOS)
                        ToolbarItemGroup(placement: .keyboard) {
                            Spacer()
                            Button("Done") { roundLimitFieldFocused = false }
                                .accessibilityIdentifier("workflow-continue-keyboard-done")
                        }
                    #endif
                }
                .onAppear {
                    if prompt.requiresAuthorizationRenewal, expiresAt <= now() {
                        expiresAt = now().addingTimeInterval(86_400)
                    }
                }
                .onChange(of: prompt.id) { _, _ in
                    roundLimitText = String(prompt.defaultRoundLimit)
                    expiresAt = now().addingTimeInterval(86_400)
                }
                .onChange(of: prompt.requiresAuthorizationRenewal) { _, requiresRenewal in
                    if requiresRenewal {
                        expiresAt = max(expiresAt, now().addingTimeInterval(86_400))
                    }
                }
        }
        .interactiveDismissDisabled(submitting)
        #if os(macOS)
            .frame(
                minWidth: 360,
                idealWidth: 440,
                minHeight: (prompt.showsRoundLimitEditor && prompt.requiresAuthorizationRenewal) ? 340 : 220
            )
        #endif
    }
}

private struct QuickIncrementButtonStyle: ViewModifier {
    let selected: Bool

    func body(content: Content) -> some View {
        if selected {
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}
