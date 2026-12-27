import CtrlxCommon
import CtrlxNetworking
import SwiftUI

/// Response view for the "agent stopped" case. Shows the agent's last message as
/// a collapsible summary above a reply field. Submits `AgentResponse.replyAfterStop`
/// (an empty reply means "send nothing, just interrupt" — spec §7.1).
struct StopResponseView: View {
    let request: ReplyAfterStopRequest
    let isConnected: Bool
    let submit: ResponseSender
    let state: ResponseState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isTextFieldFocused: Bool
    @State private var sendFeedbackTrigger = 0

    /// Max height for the expanded, scrollable summary. Caps how much of the
    /// screen a long message can take so the reply field and the terminal below
    /// stay visible — the message scrolls within this height instead of being
    /// cropped or pushing everything else off-screen (issue #707). Scales with
    /// Dynamic Type so larger text sizes still show a few lines before scrolling.
    @ScaledMetric(relativeTo: .subheadline) private var expandedSummaryMaxHeight: CGFloat = 240

    private var placeholder: String {
        request.placeholder ?? "Reply to the agent..."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let message = request.summary {
                summarySection(message: message)
            }
            replyField
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if state.isSending {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button("Send") {
                        sendFeedbackTrigger &+= 1
                        sendReply()
                    }
                    .sensoryFeedback(.impact(weight: .light), trigger: sendFeedbackTrigger)
                    .disabled(!isConnected)
                }
            }
        }
    }

    private var replyField: some View {
        @Bindable var state = state
        return TextField(placeholder, text: $state.replyDraft, axis: .vertical)
            .textFieldStyle(.plain)
            .lineLimit(3...6)
            .voiceInputAccessory(text: $state.replyDraft, isDisabled: state.isSending || !isConnected)
            .padding(12)
            .ctrlxSurface(.card, cornerRadius: CtrlxCornerRadius.md)
            .focused($isTextFieldFocused)
            .disabled(state.isSending || !isConnected)
            .accessibilityLabel(placeholder)
    }

    private func summarySection(message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Symbols.sparkles.image
                    .font(.caption)
                    .foregroundStyle(.purple)

                Text("Summary")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)

                Spacer()

                (state.isSummaryExpanded ? Symbols.chevronUp.image : Symbols.chevronDown.image)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            // Note: Using onTapGesture instead of Button because .buttonStyle(.plain)
            // doesn't respond to XCUITest runner's synthetic touch events in E2E tests.
            .onTapGesture {
                CtrlxMotion.withAnimation(.snappy, reduceMotion: reduceMotion) {
                    state.isSummaryExpanded.toggle()
                }
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(state.isSummaryExpanded ? "Collapse summary" : "Expand summary")

            summaryText(message)
        }
    }

    /// The summary body. Collapsed, it previews the first two lines; expanded, it
    /// scrolls within a capped height so a long message stays fully readable
    /// rather than getting cropped (issue #707). Font is bumped from `.caption`
    /// to `.subheadline` for legibility in both states.
    @ViewBuilder
    private func summaryText(_ message: String) -> some View {
        if state.isSummaryExpanded {
            ScrollView {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("summary-text")
            }
            .frame(maxHeight: expandedSummaryMaxHeight)
        } else {
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("summary-text")
        }
    }

    private func sendReply() {
        let trimmed = state.replyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        state.isSending = true
        Task {
            _ = await submit(.replyAfterStop(text: trimmed))
            state.isSending = false
        }
    }
}

// MARK: - Preview

#Preview("Stop with summary") {
    let request = ReplyAfterStopRequest(
        title: "Claude is waiting",
        summary: "I've completed the refactoring of the authentication module."
    )
    let state = ResponseState(
        request: .replyAfterStop(request),
        pluginID: "claude-code",
        requestID: "test:stop"
    )

    return NavigationStack {
        List {
            Section("Response") {
                StopResponseView(
                    request: request,
                    isConnected: true,
                    submit: { _ in true },
                    state: state
                )
            }
        }
    }
}

// A long summary, pre-expanded, to exercise the capped scrollable region
// (issue #707) — the text should scroll within the frame rather than run off.
#Preview("Stop with long summary (expanded)") {
    let request = ReplyAfterStopRequest(
        title: "Claude is waiting",
        summary: String(
            repeating: "I've completed the refactoring of the authentication module: updated the "
                + "JWT validation logic, added refresh-token support, and migrated the session "
                + "store to async/await. All existing tests were updated and pass. ",
            count: 4
        )
    )
    let state = ResponseState(
        request: .replyAfterStop(request),
        pluginID: "claude-code",
        requestID: "test:stop-long"
    )
    state.isSummaryExpanded = true

    return NavigationStack {
        List {
            Section("Response") {
                StopResponseView(
                    request: request,
                    isConnected: true,
                    submit: { _ in true },
                    state: state
                )
            }
        }
    }
}
