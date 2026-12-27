import CtrlxCommon
import CtrlxNetworking
import SwiftUI

// MARK: - Approve Plan Response View

/// Response view for a plan-approval request. Displays the plan (markdown,
/// collapsible) and Approve / Reject actions, submitting a structured
/// `AgentResponse.approvePlan` (spec §7.1). The plan text is formatted Mac-side.
struct ExitPlanModeResponseView: View {
    let request: ApprovePlanRequest
    let isConnected: Bool
    let submit: ResponseSender
    let state: ResponseState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var maxPlanHeight: CGFloat = 300
    @State private var isPlanExpanded = true
    @State private var approveTrigger = 0
    @State private var rejectTrigger = 0

    var body: some View {
        if let response = state.response {
            responseFeedback(response)
        } else {
            planContent
        }
    }

    // MARK: - Response Feedback

    private func responseFeedback(_ response: ResponseType) -> some View {
        HStack {
            (
                response.feedbackColor == .green ? Symbols.checkmarkCircleFill.image :
                    response.feedbackColor == .red ? Symbols.xmarkCircleFill.image : Symbols.arrowUpCircleFill.image
            )
            .foregroundStyle(response.feedbackColor)
            Text(response.feedbackMessage)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .font(.subheadline)
        .padding(.vertical, 4)
    }

    // MARK: - Plan Content

    private var planContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack {
                Symbols.listBulletClipboard.image
                    .foregroundStyle(.blue)
                Text(request.title)
                    .font(.headline)
                Spacer()
            }

            // Plan section (collapsible)
            if !request.plan.isEmpty {
                planSection(request.plan)
            }

            // Action buttons
            actionButtons

            if state.isSending {
                HStack {
                    Spacer()
                    ProgressView()
                        .controlSize(.small)
                    Text("Sending...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Plan Section

    private func planSection(_ plan: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                CtrlxMotion.withAnimation(.snappy, reduceMotion: reduceMotion) {
                    isPlanExpanded.toggle()
                }
            } label: {
                HStack {
                    Text("Implementation Plan")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)

                    Spacer()

                    (isPlanExpanded ? Symbols.chevronUp.image : Symbols.chevronDown.image)
                        .foregroundStyle(.secondary)
                        .font(.caption)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.ctrlxPressable(pressedScale: 0.99))

            if isPlanExpanded {
                ScrollView {
                    Text(plan)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: maxPlanHeight)
                .padding(10)
                .ctrlxSurface(.card, cornerRadius: CtrlxCornerRadius.sm)
            }
        }
    }

    // MARK: - Action Buttons

    private var actionButtons: some View {
        HStack(spacing: 12) {
            // Reject button
            Button {
                Task {
                    await respond(.reject)
                }
            } label: {
                Label("Reject", symbol: .xmarkCircleFill)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.roundedRectangle(radius: 12))
            .tint(.red)
            .disabled(!isConnected || state.isSending)

            // Approve button
            Button {
                Task {
                    await respond(.approve)
                }
            } label: {
                Label("Approve", symbol: .checkmarkCircleFill)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.roundedRectangle(radius: 12))
            .tint(.green)
            .disabled(!isConnected || state.isSending)
        }
        .sensoryFeedback(.success, trigger: approveTrigger)
        .sensoryFeedback(.warning, trigger: rejectTrigger)
    }

    // MARK: - Actions

    private func respond(_ decision: PlanDecision) async {
        state.isSending = true
        defer { state.isSending = false }
        guard await submit(.approvePlan(decision: decision, editedPlan: nil)) else { return }
        if decision == .approve {
            approveTrigger &+= 1
        } else {
            rejectTrigger &+= 1
        }
        state.response = decision == .approve ? .accepted : .rejected
    }
}

// MARK: - Previews

#Preview("Approve Plan") {
    let request = ApprovePlanRequest(
        title: "Plan Approval",
        plan: """
        # Implementation Plan

        ## Steps
        1. Add login screen
        2. Implement OAuth flow
        """
    )
    let state = ResponseState(
        request: .approvePlan(request),
        pluginID: "claude-code",
        requestID: "test:plan"
    )

    return NavigationStack {
        List {
            Section("Plan Approval") {
                ExitPlanModeResponseView(
                    request: request,
                    isConnected: true,
                    submit: { _ in true },
                    state: state
                )
            }
        }
    }
}
