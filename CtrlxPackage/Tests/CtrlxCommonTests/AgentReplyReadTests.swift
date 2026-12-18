import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

@MainActor
struct AgentReplyReadTests {
    static func instance() -> AgentWorkflowInstance {
        .init(
            hostID: UUID(),
            pluginID: "codex",
            processID: 42,
            processRuntimeID: "runtime",
            workspacePane: .init(serverID: "100:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: "conversation",
            displayName: "Orbie",
            workingDirectory: "/tmp",
            capabilities: nil,
            readiness: .ready
        )
    }

    static func completion(_ id: String = "turn-a") -> PluginWorkflowTurn {
        .init(nativeTurnID: id, transcriptPath: "/tmp/conversation.jsonl")
    }

    static func pane(_ instance: AgentWorkflowInstance) -> PaneState {
        PaneState(
            paneId: instance.paneID,
            sessionName: "TeamRoom",
            agentSession: .init(paneId: instance.paneID, pluginID: instance.pluginID, state: .doneWorking(summary: "Finished"), processRuntimeID: instance.processRuntimeID, completionTurn: completion()),
            lastAgentActivityAt: Date(timeIntervalSince1970: 100.75),
            claudeSessionID: instance.conversationID,
            workspaceIdentity: instance.workspacePane
        )
    }

    @Test(arguments: ["current", "conversation", "runtime", "pane", "completion", "missing-completion", "approval", "question"])
    func readCannotClearAChangedAgentOrBlockingForm(scenario: String) {
        let instance = Self.instance()
        var pane = Self.pane(instance)
        let command = MarkHandled(expectedInstance: instance, expectedCompletion: pane.agentSession?.completionTurn)
        switch scenario {
        case "conversation": pane.claudeSessionID = "new"
        case "runtime": pane.agentSession?.processRuntimeID = "restarted"
        case "pane": pane.workspaceIdentity?.paneID = UUID()
        case "completion": pane.agentSession?.completionTurn = Self.completion("turn-b")
        case "missing-completion": pane.agentSession?.completionTurn = nil
        case "approval": pane.agentSession?.state = .awaitingPermission(.init(title: "Shell", description: "Allow this command?"), requestID: "approval")
        case "question": pane.agentSession?.recordQuestion("question")
        default: break
        }
        let store = RoomStore()
        store.handleStateUpdate(.init(pairId: "office", paneStates: [instance.paneID: pane]))
        store.handleStateUpdate(.init(pairId: "home", paneStates: [instance.paneID: Self.pane(instance)]))
        let succeeds = scenario == "current" || scenario == "question"
        #expect(store.markRoomHandled(paneId: instance.paneID, hostId: "office", completion: command) == succeeds)
        #expect(store.session(for: instance.paneID, hostId: "office")?.state == (succeeds ? .idle : pane.agentSession?.state))
        #expect(store.session(for: instance.paneID, hostId: "home")?.state == .doneWorking(summary: "Finished"))
        #expect(store.session(for: instance.paneID, hostId: "office")?.hasPendingQuestions == (scenario == "question"))
        if scenario == "current" {
            #expect(store.rooms(for: "office").first?.displayedState == .idle)
            #expect(Array(store.paneStates.values).pendingSessionCount == 1)
            #expect(!store.markRoomHandled(paneId: instance.paneID, hostId: "office", completion: command))
        }
    }

    @Test
    func legacyReadsAndCompletionIdentitySurviveWireEncoding() throws {
        let old = try JSONDecoder().decode(MarkHandled.self, from: Data("{}".utf8))
        let instance = Self.instance(), pane = Self.pane(instance)
        #expect(old.matches(pane))
        let command = MarkHandled(expectedInstance: instance, expectedCompletion: pane.agentSession?.completionTurn)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(MarkHandled.self, from: encoder.encode(command)).matches(pane))
    }

    @Test("Status updates replace the completion identity even when timestamps and summaries match", arguments: [false, true])
    func consecutiveCompletionStatus(missingTurn: Bool) {
        let instance = Self.instance(), pane = Self.pane(instance)
        let store = RoomStore()
        store.handleStateUpdate(.init(pairId: "office", paneStates: [instance.paneID: pane]))
        let oldRead = MarkHandled(expectedInstance: instance, expectedCompletion: Self.completion())
        let newTurn = missingTurn ? nil : Self.completion("turn-b")
        store.handleAgentStatus(.init(pairId: "office", sessionId: instance.paneID, pluginId: instance.pluginID, state: .doneWorking(summary: "Finished"), timestamp: Date(timeIntervalSince1970: 100.75), completionTurn: newTurn))
        #expect(!store.markRoomHandled(paneId: instance.paneID, hostId: "office", completion: oldRead))
        let latestRead = MarkHandled(expectedInstance: instance, expectedCompletion: newTurn)
        #expect(store.markRoomHandled(paneId: instance.paneID, hostId: "office", completion: latestRead) == !missingTurn)
    }
}

#if os(macOS)
    import AppKit
    import Observation
    import SwiftUI

    @MainActor @Suite(.serialized)
    struct AgentReplyReadUITests {
        @Observable
        @MainActor
        final class Reading {
            let instance = AgentReplyReadTests.instance()
            var pane: PaneState
            var phase = ScenePhase.active
            var latest = true
            var connected = true
            var pending = false
            var failure = false
            var oldSource = false
            var visible = true
            var reads = 0
            var replyTurn = AgentReplyReadTests.completion()

            init() {
                self.pane = AgentReplyReadTests.pane(instance)
            }

            var message: RichChatMessage {
                var source = instance
                if oldSource {
                    source.conversationID = "old"
                }
                return .init(
                    id: UUID(),
                    text: "Question",
                    answer: pending || failure ? nil : "Finished",
                    pending: pending,
                    issue: failure ? "The Agent failed" : nil,
                    source: .init(source),
                    completionTurn: replyTurn
                )
            }
        }

        @Test("An older displayed reply cannot acknowledge a newer completion in the same second")
        func waitsForDisplayedCompletionIdentity() async throws {
            _ = NSApplication.shared
            let state = Reading()
            state.pane.agentSession?.completionTurn = AgentReplyReadTests.completion("turn-b")
            let view = NSHostingView(rootView: ReadView(state: state))
            view.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.orderBack(nil)
            defer { window.contentView = nil
                window.close()
            }
            try await Task.sleep(for: .milliseconds(80))
            #expect(state.reads == 0)
            #expect(state.pane.agentSession?.state == .doneWorking(summary: "Finished"))
            state.replyTurn = AgentReplyReadTests.completion("turn-b")
            let deadline = ContinuousClock.now + .seconds(2)
            while state.reads == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(state.reads == 1)
            #expect(state.pane.agentSession?.state == .idle)
        }

        @Test(arguments: ["current", "failure", "history", "offline", "background", "pending", "pending-failure", "old-source", "hidden", "working", "older-reply"])
        func onlyVisibleLatestRepliesAreRead(scenario: String) async throws {
            _ = NSApplication.shared
            let state = Reading()
            switch scenario {
            case "failure": state.failure = true
            case "history": state.latest = false
            case "offline": state.connected = false
            case "background": state.phase = .background
            case "pending": state.pending = true
            case "pending-failure": state.pending = true
                state.failure = true
            case "old-source": state.oldSource = true
            case "hidden": state.visible = false
            case "working": state.pane.agentSession?.state = .working
            case "older-reply": state.replyTurn = AgentReplyReadTests.completion("old-turn")
            default: break
            }
            let view = NSHostingView(rootView: ReadView(state: state))
            view.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.orderBack(nil)
            defer { window.contentView = nil
                window.close()
            }
            try await Task.sleep(for: .milliseconds(80))
            #expect(state.reads == (["current", "failure"].contains(scenario) ? 1 : 0))
            state.latest = true
            state.connected = true
            state.phase = .active
            state.pending = false
            state.oldSource = false
            state.visible = true
            state.replyTurn = AgentReplyReadTests.completion()
            if scenario == "working" {
                state.pane.agentSession?.state = .doneWorking(summary: "Finished")
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while state.reads == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(state.reads == 1 && state.pane.agentSession?.state == .idle)
        }

        private struct ReadView: View {
            let state: Reading
            var body: some View {
                Group {
                    if state.visible {
                        Text("Finished").onAgentReplyRead(
                            instance: state.instance,
                            pane: state.pane,
                            message: state.message,
                            isLatestPage: state.latest,
                            isConnected: state.connected
                        ) { command in
                            guard command.matches(state.pane) else { return }
                            state.pane.agentSession?.markHandled()
                            state.reads += 1
                        }
                    }
                }.environment(\.scenePhase, state.phase)
            }
        }
    }
#endif
