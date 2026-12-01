import CtrlxCommon
import CtrlxNetworking
import SwiftUI

@MainActor
struct MacOrbiterChatView: View {
    let service: OrbiterService
    let record: OrbiterRecord
    let conversations: [OrbieChatSidebar.Item]
    let select: (String) -> Void
    let manage: () -> Void
    var toggleSidebar: (() -> Void)? = nil
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.openWindow) private var openWindow
    @State private var issue: String?
    @State private var originalRequestID: UUID?
    @State private var showsModelPicker = false
    private var switchingModel: Bool {
        coordinator.agentModelSwitches.isSwitching(hostID: nil, instance: service.currentInstance(record))
    }

    private var draft: Binding<String> {
        .init(get: { service.drafts[record.id] ?? record.draft }, set: { service.drafts[record.id] = $0 })
    }

    private var canSend: Bool {
        !switchingModel && !service.isBusy && service.availability(record) == nil && !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if let toggleSidebar {
                    Button(action: toggleSidebar) { Label("Toggle conversations", symbol: .sidebarLeft) }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                OrbieChatPicker(items: conversations, selection: record.id, title: record.title, subtitle: service.panelStatus(record).title, select: select)
                    .frame(maxWidth: 320, alignment: .leading)
                Spacer()
                Button { perform { try await coordinator.openOrbiter(record.id, openWindow: openWindow) } } label: { Label("Open Orbiter Tab", symbol: .terminal) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Open Orbiter Tab")
                    .disabled(record.agentID.map { service.closedAgents.contains($0) } ?? true)
                Menu {
                    Button("Manage Orbiters…", action: manage)
                    Button("Original Replies") { originalRequestID = UUID() }
                    Button("Refresh") { Task { await service.refresh() } }
                    if coordinator.orbieSessionPlacementIssue != nil {
                        Button("Retry Grouping") { Task { await coordinator.refreshOrbieSessionPlacement() } }
                    }
                    if let older = service.historyPage.olderPageEndID {
                        Button("Earlier Messages") { Task { await service.loadHistory(endingAt: older) } }
                    }
                    if let newer = service.historyPage.newerPageEndID {
                        Button("Newer Messages") { Task { await service.loadHistory(endingAt: newer) } }
                    }
                    Button("Latest Messages") { Task { await service.loadHistory(endingAt: nil) } }
                } label: { Label("Conversation options", symbol: .ellipsis) }
                    .menuStyle(.borderlessButton).fixedSize().labelStyle(.iconOnly)
            }.padding(.horizontal, 20).padding(.vertical, 12)
            if let id = record.agentID, service.currentInstance(record) == nil, !service.restoringAgents.contains(id) {
                AgentRoleResumeButton(tabClosed: service.closedAgents.contains(id)) {
                    perform { try await service.restoreOriginalConversation(record.id) }
                }.disabled(service.isBusy).padding(6)
            }
            if let issue = issue ?? service.issue ?? coordinator.orbieSessionPlacementIssue {
                Text(issue).font(.caption).foregroundStyle(.red).textSelection(.enabled).padding(8)
            } else if let issue = service.availability(record), !service.history(record).contains(where: \.isPending) {
                Text(issue).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).padding(8)
            }
            if service.historyPage.newerPageEndID != nil {
                Button("Back to Latest Messages") { Task { await service.loadHistory(endingAt: nil) } }.font(.caption).padding(6)
            }
            OrbieConversationView(messages: service.history(record), title: record.title, orbiterID: record.id, onStop: { message in
                perform { try await service.stopWaiting(message) }
            }, onGiveToOrbie: { message in
                perform {
                    guard let orbie = coordinator.orbie, let answer = message.answer else { throw AgentWorkflowError("Orbie is unavailable.") }
                    try await orbie.stageReport("Summarize this Orbiter reply and identify unverified claims.\nOrbiter: \(record.title)\n\n" + OrbieAgentCatalog.bounded(answer, bytes: 6_000))
                    select("orbie")
                }
            }, onSelectOrbiter: select, originalRequestID: originalRequestID)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(spacing: 6) {
                HStack(alignment: .bottom, spacing: 10) {
                    OrbiePanelComposer(text: draft, focusID: record.id, send: send, dismiss: { }, accessibilityID: "orbiter-draft")
                        .overlay(alignment: .topLeading) {
                            if draft.wrappedValue.isEmpty {
                                Text("Message \(record.title)…").foregroundStyle(.tertiary).padding(.top, 4).allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                    OrbieSendButton(enabled: canSend, send: send).accessibilityIdentifier("orbiter-send")
                }
                HStack {
                    if let instance = service.currentInstance(record) {
                        AgentModelStatusBar(hostID: nil, paneID: instance.paneID, isVisible: true, compactPicker: $showsModelPicker, expectedInstance: instance)
                            .environment(coordinator.windowManager).environment(coordinator.settings).id(instance.id)
                    }
                    Spacer()
                    Text("⇧ Return for a new line").font(.caption2).foregroundStyle(.secondary)
                }
            }.orbieComposerSurface().frame(maxWidth: 824).padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 16)
        }
        .task(id: draft.wrappedValue) {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            await service.saveDrafts()
        }
        .onDisappear { Task { await service.saveDrafts() } }
    }

    private func send() {
        guard canSend else { return }
        perform { try await service.send(record.id) }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        issue = nil
        Task { do { try await operation() } catch { issue = error.localizedDescription } }
    }
}
