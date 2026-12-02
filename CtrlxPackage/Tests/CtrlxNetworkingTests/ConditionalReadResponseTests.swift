import Foundation
import Testing
@testable import CtrlxNetworking

struct ConditionalReadResponseTests {
    @Test
    func unchangedReadsRetainFreshnessAndRebindOnlyTheRequestID() throws {
        var dashboard = DashboardSnapshot(hostID: UUID(), generatedAt: Date(timeIntervalSince1970: 100), timeZoneIdentifier: "UTC")
        let original = CommandResponseMessage(commandId: UUID(), success: true, dashboard: dashboard)
        let cached = try #require(ConditionalReadResponse(original))
        let request = CommandMessage(paneId: "", command: .readDashboard(.init()), knownResponseID: cached.contentID)
        dashboard.generatedAt = Date(timeIntervalSince1970: 200)
        let fresh = CommandResponseMessage(commandId: request.id, success: true, dashboard: dashboard)
        let reduced = fresh.omittingUnchangedRead(for: request)
        #expect(reduced.dashboard == nil)
        #expect(reduced.unchangedResponseID == cached.contentID)
        let restored = try reduced.restoringRead(from: cached, requestedID: request.knownResponseID)
        #expect(restored.commandId == request.id)
        #expect(restored.dashboard == dashboard)
        #expect(throws: RelayTransportError.self) { try reduced.restoringRead(from: nil, requestedID: request.knownResponseID) }
        #expect(throws: RelayTransportError.self) { try reduced.restoringRead(from: cached, requestedID: "stale") }
        dashboard.workingAgentCount = 3
        #expect(CommandResponseMessage(commandId: request.id, success: true, dashboard: dashboard).omittingUnchangedRead(for: request).dashboard != nil)
        #expect(original.omittingUnchangedRead(for: .init(paneId: "", command: .readDashboard(.init()))).dashboard != nil)
        #expect(CommandResponseMessage.failure(for: request.id, error: "denied").omittingUnchangedRead(for: request).error == "denied")
    }

    @Test
    func onlyDisposableReadsHonorRelativeLifetimes() {
        let read = CommandMessage(paneId: "", command: .readDashboard(.init()), readLifetimeMilliseconds: 0)
        #expect(read.readDeadline.map { $0 <= ContinuousClock.now } == true)
        let mutation = CommandMessage(paneId: "", command: .manageOrbieChat(.init(.reset)), readLifetimeMilliseconds: 0)
        #expect(mutation.readDeadline == nil)
        #expect(CommandMessage(paneId: "", command: read.command).readDeadline == nil)
    }

    @Test
    func readIdentityIncludesTargetCursorAndAuthorizationScope() throws {
        let host = UUID()
        let one = CommandMessage(paneId: "a", command: .manageAgentWorkflows(.init(.runs(offset: 0), expectedHostID: host)))
        let same = CommandMessage(paneId: "a", command: one.command)
        let otherPane = CommandMessage(paneId: "b", command: one.command)
        let otherHost = CommandMessage(paneId: "a", command: .manageAgentWorkflows(.init(.runs(offset: 0), expectedHostID: UUID())))
        let nextPage = CommandMessage(paneId: "a", command: .manageAgentWorkflows(.init(.runs(offset: 40), expectedHostID: host)))
        #expect(one.conditionalReadKey != nil)
        #expect(one.conditionalReadKey == same.conditionalReadKey)
        #expect(one.conditionalReadKey != otherPane.conditionalReadKey)
        #expect(one.conditionalReadKey != otherHost.conditionalReadKey)
        #expect(one.conditionalReadKey != nextPage.conditionalReadKey)
        #expect(CommandMessage(paneId: "a", command: .manageOrbieChat(.init(.reset))).conditionalReadKey == nil)
        let chat = CommandResponseMessage(commandId: UUID(), success: true, orbieChat: .init(hostID: host))
        let content = try #require(ConditionalReadResponse(chat))
        let request = CommandMessage(paneId: "a", command: .manageOrbieChat(.init(.snapshot(conversationID: "c", endingAt: nil))), knownResponseID: content.contentID)
        #expect(chat.omittingUnchangedRead(for: request).orbieChat == nil)
    }
}
