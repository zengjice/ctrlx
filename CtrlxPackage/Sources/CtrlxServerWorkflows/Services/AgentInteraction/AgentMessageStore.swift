import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// A delivery fact, not an Agent, task or workflow. Runtime evidence is immutable
/// after native acceptance; later messages resolve the Agent's current runtime.
package struct AgentMessage: Codable, Equatable, Identifiable, Sendable {
    package let id: UUID
    package let createdAt: Date
    package var instance: AgentWorkflowInstance
    package let text: String
    package let botRevision: Int?
    package var prompt: String
    package enum ChatDelivery: String, Codable, Sendable {
        case turn
        case followUp
    }

    package enum BotTrigger: String, Codable, Sendable {
        case manualRun
        case scheduled
    }

    package enum TerminalFailureKind: String, Codable, Equatable, Sendable {
        case failed
        case interrupted
    }

    package var botTrigger: BotTrigger?
    package var chatDelivery: ChatDelivery?
    /// Persisted on role main requests only; missing on legacy records means false.
    package var allowsFollowUp: Bool?
    /// Parent role main request for a `.followUp` delivery (never alters reply ownership).
    package var followUpTo: UUID?
    package var status: AgentWorkflowInvocationStatus = .pending
    /// Preserves `.failed` vs `.interrupted` even though both settle into `status == .failed`.
    package var terminalFailureKind: TerminalFailureKind?
    package var nativeEvent: PluginWorkflowEvent?
    package struct Attachment: Codable, Equatable, Sendable {
        package let metadata: AgentWorkflowAttachment
        package let path: String
    }

    package var attachments: [Attachment]?
    package var activity: [AgentTurnActivity]?
    /// Monotonic latch set whenever `.command`, `.file`, or `.tool` activity was observed
    /// in this turn, surviving 18-entry display truncation.
    package var executedSideEffectActivity: Bool?
    package var needsFailureActivity: Bool?
    package var activitySource: AgentActivitySnapshot.Source?
    package var answer: String?
    package var completedAt: Date?
    package var issue: String?
    package var recovery: RichChatMessage.Recovery?
    package var retryOf: UUID?
    /// Root request UUID across multi-hop automatic retries (always verified against `retryOf` chain on disk).
    package var retryRootID: UUID?
    package var delegations: [OrbieDelegation]?
    package var delegationParentID: UUID?
    package var delegationSummaryID: UUID?
    package var summaryOf: UUID?
    package var delegationNotified: Bool?
    /// A page derives these previews from receipts without copying child transcripts to disk.
    package var delegationReports: [OrbieDelegationReport] = []

    package var completionTurn: PluginWorkflowTurn? {
        guard let nativeEvent, nativeEvent.kind != .submitted else { return nil }
        return .init(nativeTurnID: nativeEvent.nativeTurnID, transcriptPath: nativeEvent.transcriptPath)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case createdAt
        case instance
        case text
        case botRevision
        case botTrigger
        case prompt
        case chatDelivery
        case allowsFollowUp
        case followUpTo
        case status
        case terminalFailureKind
        case nativeEvent
        case attachments
        case activity
        case executedSideEffectActivity
        case needsFailureActivity
        case answer
        case completedAt
        case issue
        case recovery
        case retryOf
        case retryRootID
        case delegations
        case delegationSummaryID
        case delegationParentID
        case summaryOf
        case delegationNotified
        case activitySource = "failureActivitySource"
    }

    package var agentID: AgentID {
        instance.agentID
    }

    package var authenticationFailed: Bool {
        AgentAuthenticationFailure.matches(pluginID: instance.pluginID, text: answer ?? issue ?? "")
    }

    package var hasExecutedSideEffectActivity: Bool {
        executedSideEffectActivity == true || (activity ?? []).contains(where: { $0.kind.hasSideEffectEvidence })
    }

    package var isInterruptedFailure: Bool {
        terminalFailureKind == .interrupted || nativeEvent?.kind == .interrupted
    }

    package var isPending: Bool {
        [.pending, .writing, .awaitingAcceptance, .running, .uncertain].contains(status)
    }

    package var awaitsReviewReceipt: Bool {
        status == .cancelled && summaryOf != nil && nativeEvent == nil && !instance.conversationID.isEmpty
    }

    /// Follow-ups have no independent reply monitor, so their draft stays alive
    /// until terminal status. Ordinary messages still withhold a receipt while
    /// creation or write is pending, in flight, or uncertain.
    package var hasChatReceipt: Bool {
        if chatDelivery == .followUp {
            return !isPending
        }
        return ![.pending, .writing, .uncertain].contains(status)
    }

    package var needsReplyRecovery: Bool {
        isPending || needsFailureActivity == true
    }

    package mutating func recordNativeFailure(_ event: PluginWorkflowEvent) {
        nativeEvent = event
        status = .failed
        terminalFailureKind = event.kind == .interrupted ? .interrupted : .failed
        issue = event.text
        completedAt = Date()
        needsFailureActivity = true
    }

    @discardableResult
    package mutating func mergeActivity(_ snapshot: AgentActivitySnapshot, finalizing: Bool = false, preferObservedOrder: Bool = true) -> Bool {
        let previous = activity
        let previousSource = activitySource
        let hadSideEffect = hasExecutedSideEffectActivity
        if
            hadSideEffect || snapshot.recordedExecutionActivity
            || snapshot.recordedKinds.contains(where: \.hasSideEffectEvidence)
            || snapshot.entries.contains(where: { $0.kind.hasSideEffectEvidence }) {
            executedSideEffectActivity = true
        }
        let source = if let previousSource, let observedSource = snapshot.source, previousSource != observedSource {
            AgentActivitySnapshot.Source.rotated
        } else {
            previousSource ?? snapshot.source
        }
        let rotated = source == .rotated
        activity?.removeAll { snapshot.evictedActivityIDs.contains($0.id) }
        mergeActivity(snapshot.entries, preferTimestamps: rotated, preferObservedOrder: rotated && preferObservedOrder)
        activitySource = finalizing ? nil : source
        return activity != previous || activitySource != previousSource || hasExecutedSideEffectActivity != hadSideEffect
    }

    @discardableResult
    package mutating func mergeActivity(_ observed: [AgentTurnActivity], preferTimestamps: Bool = false, preferObservedOrder: Bool = false) -> Bool {
        guard !observed.isEmpty else { return false }
        let hadSideEffect = hasExecutedSideEffectActivity
        if hadSideEffect || observed.contains(where: { $0.kind.hasSideEffectEvidence }) {
            executedSideEffectActivity = true
        }
        let saved = activity ?? []
        let merged = if preferObservedOrder {
            AgentTurnActivity.merging(saved, into: observed, preferTimestamps: preferTimestamps)
        } else {
            AgentTurnActivity.merging(observed, into: saved, preferTimestamps: preferTimestamps)
        }
        // Keep shared IDs available until the result is merged with saved activity.
        let recent = Array(merged.suffix(AgentTurnActivityLog.maximumEntries))
        guard recent != activity || hasExecutedSideEffectActivity != hadSideEffect else { return false }
        activity = recent
        return true
    }

    package static func promptID(in text: String) -> UUID? {
        guard text.hasSuffix("]"), let start = text.range(of: "[CtrlX message: ", options: .backwards) else { return nil }
        return UUID(uuidString: String(text[start.upperBound..<text.index(before: text.endIndex)]))
    }

    package init(id: UUID = UUID(), instance: AgentWorkflowInstance, text: String, instructions: String = "", botRevision: Int? = nil, now: Date = Date()) {
        self.id = id
        self.createdAt = now
        self.instance = instance
        self.text = text
        self.botRevision = botRevision
        self.prompt = [text, instructions, "[CtrlX message: \(id.uuidString)]"].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

extension AgentTurnActivity.Kind {
    /// Commands, file edits, tool calls, and tool-backed searches indicate executed
    /// work; turns recording any of these must not be automatically re-sent on transient failure.
    package var hasSideEffectEvidence: Bool {
        switch self {
        case .command,
             .file,
             .tool,
             .search: true
        case .update: false
        }
    }
}

extension AgentTurnActivity {
    package static func merging(_ observed: [Self], into saved: [Self], preferTimestamps: Bool = false) -> [Self] {
        guard !saved.isEmpty else { return observed }
        var merged = saved
        let savedIDs = Set(saved.map(\.id))
        var insertionIndex = merged.endIndex
        for (position, entry) in observed.enumerated().reversed() {
            if let index = merged.firstIndex(where: { $0.id == entry.id }) {
                if merged[index].timestamp == nil {
                    merged[index].timestamp = entry.timestamp
                }
                insertionIndex = index
            } else {
                let precedingID = observed[..<position].last { savedIDs.contains($0.id) }?.id
                let precedingIndex = precedingID.flatMap { id in merged.firstIndex { $0.id == id } }
                // Timestamps cannot move an entry ahead of a known predecessor.
                let lowerBound = min(precedingIndex.map { $0 + 1 } ?? 0, insertionIndex)
                let index = (lowerBound..<insertionIndex).first { index in
                    let existing = merged[index]
                    if
                        let time = entry.timestamp, let existingTime = existing.timestamp,
                        preferTimestamps || (entry.hasAlignedSequence != true && existingTime != time) {
                        return existingTime > time
                    }
                    return entry.sequence.map { (existing.sequence ?? (index + 1)) >= $0 } ?? false
                }
                insertionIndex = index ?? insertionIndex
                if preferTimestamps, let time = entry.timestamp {
                    // Walk equal-time entries from the end to preserve their recorded order.
                    while
                        insertionIndex > lowerBound,
                        merged[insertionIndex - 1].timestamp == time,
                        merged[insertionIndex - 1].id > entry.id {
                        insertionIndex -= 1
                    }
                }
                merged.insert(entry, at: insertionIndex)
            }
        }
        return merged
    }
}

package struct AgentMessagePage: Sendable {
    package var messages: [AgentMessage] = []
    package var olderPageEndID: UUID?
    package var newerPageEndID: UUID?
}

/// Separate files keep saving a new receipt independent of accumulated history.
package actor AgentMessageStore {
    package struct WriteRevokedError: LocalizedError, Sendable {
        package var errorDescription: String? {
            "Stopped waiting. Automatic retry cancelled."
        }
    }

    package nonisolated let directory: URL
    private var authorizations: [UUID: AgentWorkflowWriteAuthorization] = [:]
    private var revokedWriteIDs: Set<UUID> = []
    package private(set) var dispatchedWriteIDs: Set<UUID> = []
    private var active: [UUID: AgentMessage]?
    package private(set) var delegationOwners: [UUID: UUID] = [:]
    package private(set) var checkingRecovery: Set<UUID> = []
    package private(set) var trackedParents: Set<UUID> = []
    private var delegationMessageParents: [UUID: Set<UUID>] = [:]
    private var delegationParentAgents: [UUID: AgentID] = [:]
    private var resendingMessages: [UUID: AgentMessage] = [:]

    private struct ChatConversation: Hashable {
        package let agentID: AgentID
        package let pluginID: String
        package let conversationID: String

        package init(_ instance: AgentWorkflowInstance) {
            self.agentID = instance.agentID
            self.pluginID = instance.pluginID
            self.conversationID = instance.conversationID
        }
    }

    /// Agent Chat writes to this ledger without appending to the Orbie panel.
    /// A follow-up steers an existing turn and is not a new submission.
    private var latestChatTurn: [ChatConversation: Date] = [:]

    package func hasNewerChatTurn(than message: AgentMessage) -> Bool {
        guard let latest = latestChatTurn[ChatConversation(message.instance)] else { return false }
        return latest > message.createdAt
    }

    private func track(_ message: AgentMessage) {
        if [.failed, .succeeded].contains(message.status), message.recovery?.phase == .resending {
            resendingMessages[message.id] = message
        } else {
            resendingMessages.removeValue(forKey: message.id)
        }
        if message.chatDelivery == .turn, message.nativeEvent != nil, !message.instance.conversationID.isEmpty {
            let key = ChatConversation(message.instance)
            latestChatTurn[key] = max(latestChatTurn[key] ?? .distantPast, message.createdAt)
        }
        guard let links = message.delegations else { return }
        delegationParentAgents[message.id] = message.agentID
        for link in links {
            delegationOwners[link.requestID] = message.id
            delegationMessageParents[link.messageID, default: []].insert(message.id)
        }
        if message.delegationNotified == true {
            trackedParents.remove(message.id)
        } else {
            trackedParents.insert(message.id)
        }
    }

    private func bumpDelegationParents(for childID: UUID, retryOf: UUID? = nil, retryRootID: UUID? = nil) {
        var parents = delegationMessageParents[childID] ?? []
        if let retryOf {
            parents.formUnion(delegationMessageParents[retryOf] ?? [])
        }
        if let retryRootID {
            parents.formUnion(delegationMessageParents[retryRootID] ?? [])
        }
        for parentID in parents {
            if let agentID = delegationParentAgents[parentID] {
                chatRevisions[agentID] = UUID()
            }
        }
    }

    private var chatRevisions: [AgentID: UUID] = [:]

    package func chatRevision(for agent: AgentID) -> UUID? {
        chatRevisions[agent]
    }

    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]

    package init(directory: URL) {
        self.directory = directory
    }

    package func message(_ id: UUID) throws -> AgentMessage? {
        let file = directory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let message = try JSONDecoder().decode(AgentMessage.self, from: Data(contentsOf: file))
        guard message.id == id else { throw AgentWorkflowError("The message record has an invalid identity. Its data was preserved.") }
        return message
    }

    package func messageWithReports(_ id: UUID) throws -> AgentMessage? {
        guard var item = try message(id) else { return nil }
        item.delegationReports = try delegationReports(item)
        return item
    }

    package func interruptAutomaticResumes() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where file.pathExtension == "json" {
            guard
                let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), var saved = try message(id),
                saved.recovery?.phase == .restarting || saved.recovery?.phase == .resending else { continue }
            saved.recovery?.phase = .interrupted
            saved.recovery?.detail = "Recovery was interrupted by a Host restart. Check the latest reply or Agent terminal; this attempt will not be retried automatically."
            try save(saved)
        }
    }

    package func latestAnswer(_ ids: [UUID]) throws -> AgentMessage? {
        for id in ids.reversed() {
            if let saved = try message(id), saved.status == .succeeded, saved.answer != nil {
                return saved
            }
        }
        return nil
    }

    package func messages(_ ids: [UUID], limit: Int = 100) throws -> [AgentMessage] {
        try page(ids, limit: limit).messages
    }

    package func page(_ ids: [UUID], endingAt id: UUID? = nil, limit: Int = 100) throws -> AgentMessagePage {
        let end: Int
        if let id {
            guard let index = ids.firstIndex(of: id) else { throw AgentWorkflowError("This history page is no longer available. Return to the latest messages.") }
            end = index + 1
        } else {
            end = ids.count
        }
        let count = max(1, min(limit, 200))
        let start = max(0, end - count)
        return try AgentMessagePage(
            messages: ids[start..<end].compactMap { id in
                guard var item = try message(id) else { return nil }
                item.delegationReports = try delegationReports(item)
                return item
            },
            olderPageEndID: start > 0 ? ids[start - 1] : nil,
            newerPageEndID: end < ids.count ? ids[min(ids.count, end + count) - 1] : nil
        )
    }

    package func pending() throws -> [AgentMessage] {
        try recoverableReplies().filter(\.isPending)
    }

    package func resending() -> [AgentMessage] {
        Array(resendingMessages.values)
    }

    package func pendingOrResending() throws -> [AgentMessage] {
        var byID: [UUID: AgentMessage] = [:]
        for item in try pending() {
            byID[item.id] = item
        }
        for item in resendingMessages.values {
            byID[item.id] = item
        }
        return byID.values.sorted { $0.createdAt < $1.createdAt }
    }

    package func receiptCandidates(for event: PluginWorkflowEvent) throws -> [AgentMessage] {
        let pending = try pending()
        // A stopped review no longer occupies the pane. Its prompt ID only locates
        // the saved request; the caller still verifies the full submission and peer.
        guard
            event.kind == .submitted, let id = AgentMessage.promptID(in: event.text),
            !pending.contains(where: { $0.id == id }),
            let review = try message(id), review.awaitsReviewReceipt else { return pending }
        return pending + [review]
    }

    package func recoverableReplies() throws -> [AgentMessage] {
        if let active {
            return Array(active.values)
        }
        guard FileManager.default.fileExists(atPath: directory.path) else { active = [:]
            return []
        }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let messages = try files.filter { $0.pathExtension == "json" }.compactMap { file -> AgentMessage? in
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { return nil }
            let entry = try message(id)
            if let entry {
                track(entry)
            }
            return entry?.needsReplyRecovery == true ? entry : nil
        }
        active = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        return messages
    }

    package func followUpParent(for agentID: AgentID, following instance: AgentWorkflowInstance, ignoring ignoredID: UUID? = nil) throws -> AgentMessage? {
        let active = try pending().filter { $0.agentID == agentID && $0.id != ignoredID }
        guard !active.contains(where: { $0.chatDelivery == .followUp }) else { return nil }
        return active.first { saved in
            saved.chatDelivery == nil && saved.allowsFollowUp == true && saved.status == .running
                && saved.nativeEvent?.kind == .submitted && saved.issue == nil
                && saved.summaryOf == nil && !saved.instance.conversationID.isEmpty
                && saved.instance.matchesBinding(instance)
                && saved.instance.workingDirectory == instance.workingDirectory
        }
    }

    /// Only a verified, running Chat turn (or explicitly follow-up-enabled role turn
    /// when the caller supports parent binding) can coexist with a follow-up.
    /// Unconfirmed writes always block further input.
    package func blockingMessage(
        for agentID: AgentID,
        following instance: AgentWorkflowInstance? = nil,
        supportsRoleFollowUp: Bool = false,
        ignoring ignoredID: UUID? = nil
    ) throws -> AgentMessage? {
        let active = try pending().filter { $0.agentID == agentID && $0.id != ignoredID }
        if let followUp = active.first(where: { $0.chatDelivery == .followUp }) {
            return followUp
        }
        return active.first { saved in
            guard
                let instance, saved.status == .running,
                saved.nativeEvent?.kind == .submitted, saved.issue == nil, saved.instance.matchesBinding(instance),
                saved.instance.workingDirectory == instance.workingDirectory else { return true }
            if saved.chatDelivery == .turn {
                return false
            }
            if supportsRoleFollowUp, saved.chatDelivery == nil, saved.allowsFollowUp == true, saved.summaryOf == nil, !saved.instance.conversationID.isEmpty {
                return false
            }
            return true
        }
    }

    package func insert(_ message: AgentMessage) throws {
        guard !revokedWriteIDs.contains(message.id) else {
            throw WriteRevokedError()
        }
        guard try self.message(message.id) == nil else {
            throw AgentWorkflowError("This message already exists. It was not sent again.")
        }
        if message.chatDelivery == .followUp {
            if let expectedParent = message.followUpTo {
                guard try followUpParent(for: message.agentID, following: message.instance)?.id == expectedParent else {
                    throw AgentWorkflowError("The previous message finished or changed. Refresh before sending again.")
                }
            }
            guard try blockingMessage(for: message.agentID, following: message.instance, supportsRoleFollowUp: message.followUpTo != nil) == nil else {
                throw AgentWorkflowError("This Agent has an unfinished message. Review it in its terminal before sending again.")
            }
        } else {
            guard message.followUpTo == nil else {
                throw AgentWorkflowError("Only follow-up deliveries may reference a parent message.")
            }
            guard try blockingMessage(for: message.agentID, following: nil) == nil else {
                throw AgentWorkflowError("This Agent has an unfinished message. Review it in its terminal before sending again.")
            }
        }
        try save(message)
    }

    package func update(_ id: UUID, _ change: @Sendable (inout AgentMessage) throws -> Void) throws {
        guard var message = try message(id) else { throw AgentWorkflowError("The message was not found.") }
        try change(&message)
        try save(message)
    }

    package func clearInspectionIssue(for context: AgentReplyContext, instance: AgentWorkflowInstance) throws {
        guard
            var message = try message(context.id), message.status == .running,
            message.instance.matchesConversation(context.instance), message.instance.matchesConversation(instance),
            message.nativeEvent == context.candidate,
            AgentWorkflowInspectionUnavailable.isMessageWaitReason(message.issue) else { return }
        message.issue = nil
        try save(message)
    }

    package func updateActivity(_ activity: AgentActivitySnapshot, for context: AgentReplyContext) throws -> AgentMessage? {
        guard
            var message = try message(context.id), message.isPending,
            message.instance.matchesConversation(context.instance),
            message.nativeEvent?.nativeTurnID == context.candidate.nativeTurnID,
            message.nativeEvent?.transcriptPath == context.candidate.transcriptPath else { return nil }
        if message.mergeActivity(activity) {
            try save(message)
        }
        return message
    }

    package func saveRecoveredActivity(_ result: AgentActivitySnapshot, for context: AgentReplyContext, finalizing: Bool = true) throws {
        guard
            var message = try message(context.id), message.status == .failed,
            message.nativeEvent == context.candidate, message.needsFailureActivity == true,
            message.instance.matchesConversation(context.instance) else { return }
        let isComplete = finalizing && result.isComplete
        // A complete replay supplies the cross-file order for IDs in a partial save.
        let changed = message.mergeActivity(result, finalizing: isComplete, preferObservedOrder: isComplete)
        if isComplete {
            message.needsFailureActivity = nil
        }
        guard changed || isComplete else { return }
        try save(message)
    }

    package func importMessage(_ message: AgentMessage) throws {
        if try self.message(message.id) == nil {
            try save(message)
        }
    }

    package func copyAttachments(_ files: [AgentWorkflowAttachmentFile], messageID: UUID) throws -> [AgentMessage.Attachment] {
        try files.map { source in
            let parent = directory.appendingPathComponent("attachments/\(messageID.uuidString)/\(source.attachment.id.uuidString)")
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let file = parent.appendingPathComponent(source.url.lastPathComponent)
            if FileManager.default.fileExists(atPath: file.path) {
                guard FileManager.default.contentsEqual(atPath: file.path, andPath: source.url.path) else {
                    throw AgentWorkflowError("The migrated attachment differs from its source. Both copies were preserved.")
                }
            } else {
                try FileManager.default.copyItem(at: source.url, to: file)
            }
            return AgentMessage.Attachment(metadata: source.attachment, path: file.path)
        }
    }

    package func beginWriting(_ id: UUID) throws -> Bool {
        guard !revokedWriteIDs.contains(id), var message = try message(id), message.status == .pending else {
            return false
        }
        message.status = .writing
        try save(message)
        return true
    }

    package func authorize(_ id: UUID) throws -> AgentWorkflowWriteAuthorization {
        guard !revokedWriteIDs.contains(id) else {
            throw AgentWorkflowError("Stopped waiting. Automatic retry cancelled.")
        }
        guard let saved = try message(id), saved.status == .writing else {
            throw AgentWorkflowError("This message is no longer authorized to submit input.")
        }
        let permit = AgentWorkflowWriteAuthorization(expiresAt: Date().addingTimeInterval(30))
        if authorizations[id]?.revoke() == true, saved.retryOf != nil {
            dispatchedWriteIDs.insert(id)
        }
        authorizations[id] = permit
        return permit
    }

    package func changes() -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            observers[id] = continuation
            continuation.yield(())
            continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        }
    }

    private func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    /// Questions and approvals bypass this filter at the notification source.
    package func isDelegatedProgress(agentID: AgentID, runtimeID: String, conversationID: String) throws -> Bool {
        guard
            !trackedParents.isEmpty, !conversationID.isEmpty,
            let current = active?.values.first(where: {
                $0.isPending && $0.agentID == agentID && $0.instance.processRuntimeID == runtimeID &&
                    $0.instance.conversationID == conversationID && $0.nativeEvent != nil
            }) else { return false }
        if current.delegations != nil || current.summaryOf != nil {
            return true
        }
        for id in trackedParents {
            if
                try message(id)?.delegations?.contains(where: { link in
                    link.target == agentID && (link.messageID == current.id || (try? isRetryDescendant(current, of: link.messageID)) == true)
                }) == true {
                return true
            }
        }
        return false
    }

    /// Follows verified forward `recovery.retryMessageID` links with cycle protection
    /// and no artificial hop cap so Unlimited retry chains stay verifiable end-to-end.
    /// Each hop must match conversation, directory, text, and `summaryOf`.
    package func verifiedRetryChain(of original: AgentMessage) throws -> (latest: AgentMessage, hops: [AgentMessage], inProgress: Bool, failedLink: Bool) {
        var current = original
        var hops: [AgentMessage] = []
        var visited: Set<UUID> = [original.id]
        while let recovery = current.recovery {
            if [.restarting, .resending].contains(recovery.phase) {
                return (current, hops, true, false)
            }
            if let next = try verifiedRetry(of: current) {
                guard visited.insert(next.id).inserted else {
                    return (current, hops, false, true)
                }
                hops.append(next)
                current = next
                continue
            }
            // `.failed` / `.interrupted` with no persisted retry receipt is a clean terminal end.
            if [.failed, .interrupted].contains(recovery.phase), try message(recovery.retryMessageID) == nil {
                return (current, hops, false, false)
            }
            return (current, hops, false, true)
        }
        return (current, hops, false, false)
    }

    /// Walks backward along `retryOf` to the root request with cycle protection and
    /// per-hop identity validation. Returns `nil` for corrupted, cyclic, or cross-conversation chains.
    package func retryRoot(of message: AgentMessage) throws -> (root: AgentMessage, chain: [AgentMessage])? {
        var reversedChain: [AgentMessage] = [message]
        var visited: Set<UUID> = [message.id]
        var current = message
        while let parentID = current.retryOf {
            guard visited.insert(parentID).inserted else { return nil }
            guard let parent = try self.message(parentID) else { return nil }
            guard
                current.instance.matchesConversation(parent.instance),
                current.instance.workingDirectory == parent.instance.workingDirectory,
                current.text == parent.text,
                current.summaryOf == parent.summaryOf,
                current.delegationParentID == parent.delegationParentID else { return nil }
            reversedChain.append(parent)
            current = parent
        }
        let chain = Array(reversedChain.reversed())
        return (current, chain)
    }

    package func isRetryDescendant(_ message: AgentMessage, of ancestorID: UUID) throws -> Bool {
        if message.id == ancestorID {
            return true
        }
        guard let resolved = try retryRoot(of: message) else { return false }
        return resolved.chain.contains { $0.id == ancestorID }
    }

    /// Checks whether any follow-up (pending, succeeded, failed, or uncertain) was sent
    /// for any message in `chainIDs` or on the same Agent at/after `createdAtOrAfter`.
    package func hasFollowUp(for chainIDs: Set<UUID>, agentID: AgentID, createdAtOrAfter: Date) throws -> Bool {
        if let active {
            if
                active.values.contains(where: { saved in
                    saved.chatDelivery == .followUp && (
                        saved.followUpTo.map(chainIDs.contains) == true
                            || (saved.agentID == agentID && saved.createdAt >= createdAtOrAfter)
                    )
                }) {
                return true
            }
        }
        guard FileManager.default.fileExists(atPath: directory.path) else { return false }
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where file.pathExtension == "json" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), let saved = try message(id) else { continue }
            guard saved.chatDelivery == .followUp else { continue }
            if let parent = saved.followUpTo, chainIDs.contains(parent) {
                return true
            }
            if saved.agentID == agentID, saved.createdAt >= createdAtOrAfter {
                return true
            }
        }
        return false
    }

    /// Returns true if any non-chain message exists in the same Agent conversation newer than `message`.
    package func hasNewerMessage(after message: AgentMessage, excluding chainIDs: Set<UUID>) throws -> Bool {
        guard FileManager.default.fileExists(atPath: directory.path) else { return false }
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where file.pathExtension == "json" {
            guard
                let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                !chainIDs.contains(id),
                let saved = try self.message(id),
                saved.agentID == message.agentID,
                saved.instance.pluginID == message.instance.pluginID,
                saved.instance.conversationID.isEmpty || message.instance.conversationID.isEmpty || saved.instance.conversationID == message.instance.conversationID else { continue }
            if saved.createdAt > message.createdAt {
                return true
            }
        }
        return false
    }

    /// Independently verifies that a failed message on a non-Orbiter project Agent
    /// belongs to a real Orbie delegation (even after the parent Orbie request finished).
    /// Ordinary project Agent chat messages carry no verified parent delegation link and return `nil`.
    package func authorizesDelegatedProjectRetry(
        for failed: AgentMessage,
        orbie: OrbieRecord,
        allowingPendingRetryID: UUID? = nil
    ) throws -> (parentID: UUID, rootChildID: UUID)? {
        guard
            orbie.enabled,
            let parentID = failed.delegationParentID,
            orbie.messageIDs.contains(parentID),
            let parent = try message(parentID),
            let (root, chain) = try retryRoot(of: failed),
            root.delegationParentID == parentID,
            let link = parent.delegations?.first(where: { $0.messageID == root.id }),
            link.workflowDefinitionID == nil,
            link.botID == nil,
            link.target == failed.agentID,
            let targetRuntimeID = link.targetRuntimeID, !targetRuntimeID.isEmpty,
            targetRuntimeID == root.instance.processRuntimeID,
            !failed.instance.conversationID.isEmpty,
            link.targetConversationID == failed.instance.conversationID
            || (link.targetConversationID == "" && root.nativeEvent != nil && root.instance.conversationID == failed.instance.conversationID) else {
            return nil
        }
        var chainIDs = Set(chain.map(\.id))
        if let allowingPendingRetryID {
            chainIDs.insert(allowingPendingRetryID)
        }
        let latestInChain = try verifiedRetryChain(of: root).latest.id
        guard
            latestInChain == failed.id || (allowingPendingRetryID != nil && latestInChain == allowingPendingRetryID),
            try !hasNewerMessage(after: failed, excluding: chainIDs) else { return nil }
        return (parentID, root.id)
    }

    package func isWriteRevoked(_ id: UUID) -> Bool {
        revokedWriteIDs.contains(id)
    }

    @discardableResult
    package func revokeWriteAuthorization(for id: UUID) -> Bool {
        revokedWriteIDs.insert(id)
        let wasDispatched = authorizations.removeValue(forKey: id)?.revoke() ?? false
        if wasDispatched {
            if (try? message(id)?.retryOf) != nil {
                dispatchedWriteIDs.insert(id)
            }
            return true
        }
        return dispatchedWriteIDs.contains(id)
    }

    package func wasWriteDispatched(for id: UUID) -> Bool {
        if dispatchedWriteIDs.contains(id) {
            return true
        }
        return authorizations[id]?.wasDispatched == true
    }

    package func isCheckingRecovery(_ id: UUID) -> Bool {
        checkingRecovery.contains(id)
    }

    package func finishedRecoveryCheck(_ id: UUID) {
        if checkingRecovery.remove(id) != nil {
            let saved = try? message(id)
            if let agentID = saved?.agentID {
                chatRevisions[agentID] = UUID()
            }
            bumpDelegationParents(for: id, retryOf: saved?.retryOf, retryRootID: saved?.retryRootID)
            for observer in observers.values {
                observer.yield(())
            }
        }
    }

    private func save(_ message: AgentMessage) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(message.id.uuidString).appendingPathExtension("json")
        try JSONEncoder().encode(message).write(to: file, options: .atomic)
        track(message)
        // A native terminal event can still become an automatic resume or transient
        // retry. Hold observers until the completion callback persists any recovery state.
        if
            active?[message.id]?.isPending == true,
            message.nativeEvent != nil,
            message.chatDelivery != .followUp,
            message.authenticationFailed
            || (message.status == .failed && !message.isInterruptedFailure) {
            checkingRecovery.insert(message.id)
        }
        chatRevisions[message.instance.agentID] = UUID()
        bumpDelegationParents(for: message.id, retryOf: message.retryOf, retryRootID: message.retryRootID)
        if message.status != .writing {
            let wasDispatched = authorizations.removeValue(forKey: message.id)?.revoke() ?? false
            if message.retryOf != nil, [.cancelled, .uncertain].contains(message.status) {
                if wasDispatched {
                    dispatchedWriteIDs.insert(message.id)
                }
            } else {
                dispatchedWriteIDs.remove(message.id)
            }
        }
        if let recovery = message.recovery, [.completed, .failed, .interrupted].contains(recovery.phase) {
            dispatchedWriteIDs.remove(recovery.retryMessageID)
        }
        if active != nil {
            active?[message.id] = message.needsReplyRecovery ? message : nil
        }
        for observer in observers.values {
            observer.yield(())
        }
    }
}
