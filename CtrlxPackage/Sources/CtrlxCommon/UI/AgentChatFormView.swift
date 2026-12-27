import CtrlxNetworking
import SwiftUI

/// The native plugin still owns option IDs, approval scope and response input.
/// Rendering a form never approves it or turns its text into terminal keys.
@MainActor
public struct AgentChatFormView: View {
    let form: AgentChatForm
    let enabled: Bool
    let submit: (AgentResponse) -> Void
    @State private var selections: [String: Set<String>] = [:]
    @State private var freeText: [String: String] = [:]
    @State private var feedback = ""
    @State private var suggestion: String?
    @State private var editsPlan = false
    @State private var editedPlan = ""

    public init(form: AgentChatForm, enabled: Bool, submit: @escaping (AgentResponse) -> Void) {
        self.form = form
        self.enabled = enabled
        self.submit = submit
    }

    private var requiresNativeApproval: Bool {
        if case let .permission(request) = form.request {
            request.requiresNativeApproval == true
        } else {
            false
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch form.request {
            case let .askUserQuestion(request):
                ForEach(request.questions) { question in
                    Text(question.question).font(.headline).textSelection(.enabled)
                    ForEach(question.options) { option in
                        Toggle(isOn: Binding(get: { selections[question.id]?.contains(option.id) == true }, set: { chosen in
                            var selected = question.multiSelect ? selections[question.id] ?? [] : []
                            if chosen {
                                selected.insert(option.id)
                                if !question.multiSelect {
                                    freeText[question.id] = nil
                                }
                            } else {
                                selected.remove(option.id)
                            }
                            selections[question.id] = selected
                        })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.label)
                                if !option.description.isEmpty {
                                    Text(option.description).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            #if os(iOS)
                                .frame(minHeight: 36)
                            #endif
                        }
                        .toggleStyle(.button)
                    }
                    if question.allowsFreeText {
                        TextField("Other answer", text: Binding(get: { freeText[question.id] ?? "" }, set: { value in
                            freeText[question.id] = value
                            if !question.multiSelect, !value.isEmpty {
                                selections[question.id] = []
                            }
                        }), axis: .vertical)
                            .textFieldStyle(.roundedBorder).lineLimit(1...4)
                    }
                }
                Button("Submit Answers") {
                    submit(.askUserQuestion(answers: request.questions.map {
                        .init(questionID: $0.id, selectedOptionIDs: (selections[$0.id] ?? []).sorted(), freeText: freeText[$0.id]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty)
                    }))
                }
                .buttonStyle(.borderedProminent)
                .disabled(!request.questions.allSatisfy { !(selections[$0.id] ?? []).isEmpty || !(freeText[$0.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            case let .permission(request):
                Text(request.title).font(.headline)
                ScrollView { Text(request.description).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 180)
                if !request.suggestions.isEmpty {
                    Picker("Approval scope", selection: $suggestion) {
                        Text("This request only").tag(String?.none)
                        ForEach(request.suggestions) { Text($0.label).tag(Optional($0.id)) }
                    }
                    if let detail = request.suggestions.first(where: { $0.id == suggestion })?.detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if request.allowsCustomInstructions {
                    TextField("Optional feedback when denying", text: $feedback, axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(1...4)
                }
                HStack(spacing: 10) {
                    Button("Deny", role: .destructive) {
                        let text = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
                        submit(.permission(decision: request.allowsCustomInstructions && !text.isEmpty ? .denyWithFeedback(text) : .deny, appliedSuggestionID: nil))
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    Button("Allow") { submit(.permission(decision: .allow, appliedSuggestionID: suggestion)) }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                }
            case let .approvePlan(request):
                Text(request.title).font(.headline)
                if request.allowsEdit {
                    Toggle("Edit plan", isOn: $editsPlan)
                        .onChange(of: editsPlan) {
                            if editsPlan && editedPlan.isEmpty {
                                editedPlan = request.plan
                            }
                        }
                }
                if editsPlan {
                    TextEditor(text: $editedPlan).frame(minHeight: 100, maxHeight: 220)
                } else {
                    ScrollView { Text(request.plan).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 220)
                }
                HStack(spacing: 10) {
                    Button("Reject Plan", role: .destructive) { submit(.approvePlan(decision: .reject, editedPlan: nil)) }
                        .buttonStyle(.bordered)
                        .tint(.red)
                    Button("Approve Plan") { submit(.approvePlan(decision: .approve, editedPlan: editsPlan ? editedPlan : nil)) }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                }
            case .prompt,
                 .replyAfterStop:
                Text("Continue in the message composer.").foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ctrlxSurface(.card, cornerRadius: CtrlxCornerRadius.md)
        .disabled(!enabled || requiresNativeApproval)
        .id(form.requestID)
        .accessibilityIdentifier("agent-chat-response-form")
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
