import CtrlxServerCore
import CryptoKit
import CtrlxCore
import CtrlxNetworking
import Foundation

/// Stored on the originating Orbie message. Child messages remain the only
/// authority for delivery, native acceptance and answers.
package struct OrbieDelegation: Codable, Equatable, Sendable {
    package let requestID: UUID
    package let messageID: UUID
    package let fingerprint: Data
    package let notify: Bool
    package let summarize: Bool
    package var workflowDefinitionID: UUID?
    package var workflowReport: OrbieWorkflowReport?
    package var launchToken: UUID?
    package var botID: String?
    package var target: AgentID?
    package var targetRuntimeID: String?
    package var targetConversationID: String?
    package var issue: String?
    package var alerted = false
}

package struct OrbieDelegationReport: Equatable, Sendable {
    package let messageID: UUID
    package let destination: String?
    package let text: String
    package let finished: Bool
    package let attention: Bool
    package var waitingOn: AgentWorkflowInstance?
    package var workflowID: UUID?

    package func displayText(waitingForUser: [AgentWorkflowInstance]) -> String {
        guard let waitingOn, waitingForUser.contains(where: { $0.matchesBinding(waitingOn) }) else { return text }
        return OrbieAgentCatalog.bounded(waitingOn.displayName, bytes: 160) + " · Answer the question or review the approval in the Agent tab."
    }
}

extension AgentMessage {
    package func acceptsDelegation(from caller: AgentWorkflowInstance) -> Bool {
        instance.matchesBinding(caller) && instance.workingDirectory == caller.workingDirectory
            && status == .running && nativeEvent?.kind == .submitted && summaryOf == nil
    }
}

extension AgentMessageStore {
    package func checkParent(_ id: UUID, caller: AgentWorkflowInstance) throws -> AgentMessage {
        guard
            let saved = try message(id), saved.acceptsDelegation(from: caller) else {
            throw AgentWorkflowError("Delegate only from the current accepted Orbie request.")
        }
        return saved
    }

    package func reserveDelegation(parentID: UUID, caller: AgentWorkflowInstance, request: OrbieDelegation) throws -> OrbieDelegation {
        let parent = try checkParent(parentID, caller: caller)
        if let link = parent.delegations?.first(where: { $0.requestID == request.requestID }) {
            guard link.fingerprint == request.fingerprint else { throw AgentWorkflowError("This delegation ID was used with different arguments.") }
            return link
        }
        guard delegationOwners[request.requestID] == nil, (parent.delegations?.count ?? 0) < 12 else {
            throw AgentWorkflowError("Use a unique request ID and at most 12 delegations per message.")
        }
        try update(parentID) {
            $0.delegations = ($0.delegations ?? []) + [request]
        }
        return request
    }

    package func changeLink(parentID: UUID, messageID: UUID, _ change: @Sendable (inout OrbieDelegation) throws -> Void) throws {
        try update(parentID) { parent in
            guard var links = parent.delegations, let i = links.firstIndex(where: { $0.messageID == messageID }) else {
                throw AgentWorkflowError("This delegation is no longer available.")
            }
            try change(&links[i])
            parent.delegations = links
        }
    }

    /// A project tab has no Orbiter history. Verify both sides of the saved
    /// handoff, even after the tab closes or starts a different conversation.
    /// Also resolves verified multi-hop retries of the original delegated child.
    package func delegatedMessage(_ id: UUID, target: String, parents: [UUID]) throws -> AgentMessage {
        guard
            let child = try message(id), let parentID = child.delegationParentID, parents.contains(parentID),
            target == "\(child.agentID.hostID)/\(child.agentID.paneID)",
            let (root, _) = try retryRoot(of: child),
            root.delegationParentID == parentID,
            let link = try message(parentID)?.delegations?.first(where: { $0.messageID == root.id }),
            link.target == child.agentID, link.targetRuntimeID == root.instance.processRuntimeID,
            link.targetConversationID == child.instance.conversationID ||
            (link.targetConversationID == "" && root.nativeEvent != nil && !child.instance.conversationID.isEmpty) else {
            throw AgentWorkflowError("This message does not belong to the selected Agent and Orbie request.")
        }
        return child
    }

    /// Pin the first observed process, even if it is still starting. A later
    /// refresh of the same pane may point at a different native conversation.
    package func bindDelegation(parentID: UUID, messageID: UUID, caller: AgentWorkflowInstance, target: AgentWorkflowInstance) throws {
        let parent = try checkParent(parentID, caller: caller)
        guard
            target.agentID != caller.agentID,
            let link = parent.delegations?.first(where: { $0.messageID == messageID }) else {
            throw AgentWorkflowError("The delegated target is no longer available.")
        }
        if let original = link.target {
            guard
                original == target.agentID, link.targetRuntimeID == target.processRuntimeID,
                link.targetConversationID == target.conversationID else {
                throw AgentWorkflowError("The original target changed. Check its conversation before proceeding.")
            }
            if link.issue == nil {
                return
            }
        }
        try changeLink(parentID: parentID, messageID: messageID) {
            $0.target = target.agentID
            $0.targetRuntimeID = target.processRuntimeID
            $0.targetConversationID = target.conversationID
            $0.issue = nil
        }
    }

    /// A restart can interrupt recovery after the retry receipt is durable.
    /// Never substitute a later message from the same Agent.
    package func verifiedRetry(of original: AgentMessage) throws -> AgentMessage? {
        guard
            let recovery = original.recovery, let retry = try message(recovery.retryMessageID),
            retry.retryOf == original.id, retry.instance.matchesConversation(original.instance),
            retry.instance.workingDirectory == original.instance.workingDirectory,
            retry.text == original.text, retry.summaryOf == original.summaryOf else { return nil }
        return retry
    }

    package func pendingDelegations(in parentIDs: [UUID]) throws -> [(parentID: UUID, report: OrbieDelegationReport)] {
        // On a cold start the shared recovery scan populates trackedParents.
        _ = try recoverableReplies()
        var pending: [(UUID, OrbieDelegationReport)] = []
        for id in parentIDs.reversed() where trackedParents.contains(id) {
            guard let parent = try message(id) else { continue }
            for report in try delegationReports(parent) where !report.finished {
                pending.append((id, report))
            }
        }
        return pending
    }

    package func delegationReports(_ parent: AgentMessage) throws -> [OrbieDelegationReport] {
        try (parent.delegations ?? []).map { link in
            if link.workflowDefinitionID != nil {
                let report = link.workflowReport
                return .init(messageID: link.messageID, destination: nil, text: report?.text ?? "Workflow \(link.requestID) · Waiting for the run ledger", finished: report?.finished ?? false, attention: report?.attention ?? false, workflowID: report?.confirmed == true ? link.requestID : nil)
            }
            let destination = link.botID ?? link.target.map { "\($0.hostID.uuidString)/\($0.paneID.uuidString)" }
            func report(_ text: String, finished: Bool = false, attention: Bool = false) -> OrbieDelegationReport {
                .init(messageID: link.messageID, destination: destination, text: text, finished: finished, attention: attention)
            }
            guard var child = try message(link.messageID), child.agentID == link.target, child.retryOf == nil else {
                if let issue = link.issue {
                    return report("Not confirmed · " + issue, finished: true, attention: true)
                }
                return parent.isPending ? report("Preparing delegation…") : report("No delivery receipt. Check the Agent before retrying.", finished: true, attention: true)
            }
            let title = OrbieAgentCatalog.bounded(child.instance.displayName, bytes: 160) + " · \(link.messageID.uuidString.prefix(8)) · "
            if child.recovery != nil {
                let chain = try verifiedRetryChain(of: child)
                if chain.inProgress {
                    return report(title + "Recovering the original conversation…")
                }
                if chain.failedLink {
                    // Preserve a verified failure detail when automatic retry stopped without submitting another retry.
                    if chain.latest.status == .failed, chain.latest.recovery?.phase == .failed {
                        child = chain.latest
                    } else {
                        return report(title + "Retry could not be verified. Check the original conversation.", finished: true, attention: true)
                    }
                } else {
                    child = chain.latest
                }
            }
            if checkingRecovery.contains(child.id) {
                return report(title + "Checking recovery…")
            }
            switch child.status {
            case .succeeded:
                // A reply verified from the transcript after a lost Stop keeps its submission receipt.
                guard
                    let event = child.nativeEvent, !event.hasPendingWork,
                    event.kind == .stopCandidate || event.kind == .submitted,
                    let answer = child.answer else {
                    return report(title + "No verified reply.", finished: true, attention: true)
                }
                if child.authenticationFailed {
                    return report(title + "Sign-in required. Check the Agent tab.", finished: true, attention: true)
                }
                let excerpt = OrbieAgentCatalog.replyExcerpt(answer)
                let note = excerpt == answer ? "Reply received · verify the outcome" : "Partial reply · open the Agent tab for the full conclusion"
                return report(title + note + "\n" + excerpt, finished: true)
            case .failed,
                 .cancelled:
                let fallback = child.status == .cancelled ? "Stopped waiting. The Agent may still be working." : "Delivery failed."
                return report(title + OrbieAgentCatalog.bounded(child.issue ?? fallback, bytes: 1_024), finished: true, attention: true)
            case .uncertain: return report(title + "Delivery uncertain. Check the original tab before retrying.", attention: true)
            case .running:
                if let issue = child.issue {
                    return report(title + OrbieAgentCatalog.bounded(issue, bytes: 1_024), attention: true)
                }
                var pending = report(title + "Accepted · waiting for a reply")
                pending.waitingOn = child.instance
                return pending
            case .pending,
                 .writing,
                 .awaitingAcceptance: return report(title + "Waiting for native acceptance")
            }
        }
    }
}

extension OrbieManagementService {
    package func delegate(_ p: [String: JSONValue], caller: AgentWorkflowInstance) async throws -> [String: JSONValue] {
        let existing = p["id"] != nil
        let common: Set = ["parentMessageID", "requestID", "directory", "text", "notify", "summarize"]
        try OrbieAPIParameters.only(p, common.union(existing ? ["id", "runtimeID", "conversationID", "sourceMessageID"] : ["title", "pluginID", "providerID", "model", "effort"]))
        let parentID = try OrbieAPIParameters.uuid(p, "parentMessageID")
        let requestID = try OrbieAPIParameters.uuid(p, "requestID")
        let directory = try OrbieAPIParameters.string(p, "directory")
        let text = try OrbieAPIParameters.string(p, "text")
        guard
            directory.hasPrefix("/"), RoomDirectoryPath.isValid(directory), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            text.utf8.count <= 32_000, p["providerID"] == nil || p["providerID"]?.stringValue != nil,
            ["notify", "summarize"].allSatisfy({ p[$0] == nil || p[$0]?.boolValue != nil }) else {
            throw AgentWorkflowError("Supply an absolute project directory and a nonblank brief up to 32 KB.")
        }
        if !existing {
            _ = try parseRawLaunchModelSelection(p)
        }
        guard dispatching.insert(requestID).inserted else { throw AgentWorkflowError("This request is being processed. Retry with the same ID.") }
        defer { dispatching.remove(requestID) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let digest = try Data(SHA256.hash(data: encoder.encode(p)))
        let store = interaction.store
        if !existing {
            let parent = try await store.checkParent(parentID, caller: caller)
            let hasExistingLink = parent.delegations?.contains(where: { $0.requestID == requestID }) == true
            if !hasExistingLink {
                try validateNonOrbieLaunchDirectory(directory)
            }
        }
        let link = try await store.reserveDelegation(parentID: parentID, caller: caller, request: .init(
            requestID: requestID, messageID: UUID(), fingerprint: digest, notify: p["notify"]?.boolValue ?? false, summarize: p["summarize"]?.boolValue ?? true, botID: p["id"]?.stringValue?.hasPrefix("bot/") == true ? p["id"]?.stringValue : nil
        ))
        func response(_ saved: AgentMessage) throws -> [String: JSONValue] {
            try [
                "requestID": .string(requestID.uuidString),
                "messageID": .string(saved.id.uuidString),
                "id": .string(link.botID ?? "\(saved.agentID.hostID.uuidString)/\(saved.agentID.paneID.uuidString)"),
                "message": OrbieAPIParameters.encode(OrbieMessageSummary(saved)),
            ]
        }
        if let saved = try await store.message(link.messageID) {
            guard saved.agentID == link.target, saved.text == text, saved.instance.workingDirectory == directory, saved.retryOf == nil else {
                throw AgentWorkflowError("The stored delivery does not match the original request.")
            }
            return try response(saved)
        }
        do {
            let id: String
            var preparedBot: AgentWorkflowInstance?
            if existing {
                id = try OrbieAPIParameters.string(p, "id")
                await orbiters.refresh()
                if id.hasPrefix("bot/") {
                    guard
                        let bot = orbiters.record(forChatID: id)?.bot, bot.directory == directory,
                        bot.kind != .vocabulary else {
                        throw AgentWorkflowError("Refresh the Bot and its workspace. Use vocabulary collect for the preset.")
                    }
                    if p["conversationID"] == nil, p["runtimeID"] == nil {
                        guard p["sourceMessageID"] == nil else { throw AgentWorkflowError("Provide the verified conversation and runtime to continue a specific message.") }
                        preparedBot = try await orbiters.prepareBot(id, revision: bot.revision)
                    }
                }
            } else {
                let draft = try OrbiterDraft(id: requestID, title: OrbieAPIParameters.string(p, "title"), goal: text, directory: directory)
                try draft.validate()
                if link.launchToken == nil {
                    try validateNonOrbieLaunchDirectory(directory)
                }
                let pluginID = try OrbieAPIParameters.string(p, "pluginID")
                let providerID = p["providerID"]?.stringValue
                let modelSelection: AgentModelSelection? = if link.launchToken == nil {
                    try await resolvedLaunchModelSelection(p, pluginID: pluginID, providerID: providerID, workingDirectory: directory)
                } else {
                    try parseRawLaunchModelSelection(p)
                }
                // The parent owns a one-off launch token. Never register a Bot or
                // repeat a launch whose reply may have been lost.
                let token = link.launchToken ?? UUID()
                let pane: WorkspacePaneIdentity
                do {
                    pane = try await orbiters.projectPane(
                        token: token, resume: link.launchToken != nil, draft: draft, pluginID: pluginID, providerID: providerID, modelSelection: modelSelection
                    ) {
                        try await store.changeLink(parentID: parentID, messageID: link.messageID) { $0.launchToken = token }
                    }
                } catch let error as OrbieSessionPlacement.NotStarted {
                    try await store.changeLink(parentID: parentID, messageID: link.messageID) { $0.launchToken = nil }
                    throw error
                }
                id = "\(caller.hostID)/\(pane.paneID)"
                let deadline = ContinuousClock.now.advanced(by: .seconds(30))
                while ContinuousClock.now < deadline {
                    await orbiters.refresh()
                    if let current = orbiters.instances.first(where: { $0.agentID.paneID == pane.paneID && $0.hostID == caller.hostID }) {
                        guard current.pluginID == pluginID else { throw AgentWorkflowError("The new Agent's engine changed.") }
                        try await store.bindDelegation(parentID: parentID, messageID: link.messageID, caller: caller, target: current)
                        if ![.unavailable, .busy].contains(current.readiness) || current.capabilityIssue != nil {
                            break
                        }
                    }
                    try await Task.sleep(for: .milliseconds(500))
                }
            }
            let record = orbiters.record(forChatID: id)
            let current: AgentWorkflowInstance?
            if let record {
                guard record.id == id else { throw AgentWorkflowError("Refresh the target after restoration.") }
                current = orbiters.currentInstance(record)
            } else {
                current = orbiters.instances.first { $0.hostID == caller.hostID && id == "\($0.hostID)/\($0.agentID.paneID)" }
            }
            guard
                let current,
                current.agentID != caller.agentID, current.workingDirectory == directory else {
                throw AgentWorkflowError("The target is not ready or its directory changed. Check the original request.")
            }
            if existing {
                if let preparedBot {
                    guard preparedBot.matchesBinding(current) else { throw AgentWorkflowError("The Bot changed before dispatch.") }
                } else {
                    try expected(p, current)
                }
                if p["sourceMessageID"] != nil {
                    let sourceID = try OrbieAPIParameters.uuid(p, "sourceMessageID")
                    guard
                        record?.messageIDs.contains(sourceID) == true, let source = try await store.message(sourceID),
                        source.instance.matchesConversation(current), source.instance.workingDirectory == directory else {
                        throw AgentWorkflowError("The source conversation or project changed. Restore it or clarify the target.")
                    }
                }
            } else if record != nil || current.pluginID != p["pluginID"]?.stringValue {
                throw AgentWorkflowError("The new Agent changed. Nothing was sent.")
            }
            try await store.bindDelegation(parentID: parentID, messageID: link.messageID, caller: caller, target: current)
            if existing, let record {
                if orbiters.hasUnconfirmedLocalAttempt(for: record.id) || orbiters.hasLocalAttachments(for: record.id) || !orbiters.effectiveLocalDraft(for: record.id).isEmpty {
                    throw AgentWorkflowError("The Orbiter has an unsent draft. Review it in the Orbiter panel before delegating.")
                }
                if let issue = orbiters.availability(record) {
                    throw AgentWorkflowError(issue)
                }
            }
            _ = try await store.checkParent(parentID, caller: caller)
            let interaction = interaction
            let validate: @Sendable () async throws -> Void = {
                let source = try await interaction.inspectBinding(caller)
                guard source.workingDirectory == caller.workingDirectory else { throw AgentWorkflowError("The originating Orbie directory changed.") }
                _ = try await store.checkParent(parentID, caller: caller)
            }
            if let record {
                try await orbiters.send(record.id, text: text, messageID: link.messageID, expected: current, consumesDraft: false, delegationParent: parentID, botRevision: record.bot?.revision, validate: validate)
            } else {
                try await orbiters.sendToProjectAgent(current, text: text, messageID: link.messageID, parentID: parentID, newlyCreated: !existing, validate: validate)
            }
            guard let saved = try await store.message(link.messageID) else { throw AgentWorkflowError("Check the original delivery before retrying.") }
            return try response(saved)
        } catch {
            let issue = OrbieAgentCatalog.bounded(error.localizedDescription, bytes: 1_024)
            try await store.changeLink(parentID: parentID, messageID: link.messageID) { $0.issue = issue }
            throw error
        }
    }
}
