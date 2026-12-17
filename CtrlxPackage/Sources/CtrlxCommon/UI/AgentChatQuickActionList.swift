import SwiftUI

/// A long picker needs its own scroll view rather than a toolbar context menu.
@MainActor
struct AgentChatQuickActionList: View {
    enum Kind: Sendable {
        case commands
        case phrases
    }

    let kind: Kind
    let pluginID: String
    let phrases: [QuickPhrase]
    let loadError: String?
    var isEnabled = true
    let chooseCommand: (AgentQuickCommand) -> Void
    let choosePhrase: (QuickPhrase) -> Void
    let close: () -> Void

    var body: some View {
        NavigationStack {
            List {
                switch kind {
                case .commands:
                    ForEach(AgentCommandSection.sections(for: AgentQuickCommand.commands(for: pluginID))) { section in
                        Section(section.id == .sessionActions ? "Session Actions" : "Native Commands") {
                            ForEach(section.commands) { command in
                                Button { chooseCommand(command) } label: {
                                    Text(command.text)
                                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                                        .contentShape(.rect)
                                }
                                .disabled(!isEnabled)
                                .foregroundStyle(section.id == .sessionActions ? Color.red : .primary)
                                .accessibilityHint("Insert into Terminal, then run it there.")
                                .accessibilityIdentifier("agent-chat-command-\(command.id)")
                            }
                        }
                    }
                case .phrases:
                    if let loadError {
                        Text(loadError).foregroundStyle(.secondary)
                    }
                    if phrases.isEmpty {
                        Text("No saved phrases").foregroundStyle(.secondary)
                    }
                    ForEach(phrases) { phrase in
                        Button { choosePhrase(phrase) } label: {
                            Text(phrase.text)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                                .contentShape(.rect)
                        }
                        .disabled(!isEnabled)
                        .accessibilityHint("Insert into the chat draft.")
                        .accessibilityIdentifier("agent-chat-phrase-\(phrase.id)")
                    }
                }
            }
            .buttonStyle(.plain)
            .navigationTitle(kind == .commands ? "Agent Commands" : "Quick Phrases")
            .accessibilityIdentifier(kind == .commands ? "agent-chat-command-list" : "agent-chat-phrase-list")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: close)
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationContentInteraction(.scrolls)
        #endif
    }
}
