import CtrlxNetworking
import CtrlxPluginProtocol
import CtrlxServerCore
#if os(macOS)
    import CtrlxVaultProtocol
#endif
import Dependencies
import Foundation
import Logging

/// Host-side orchestrator for cross-Agent context handoff and portable context forks.
/// Owns source verification, export, durable snapshot/record persistence, target launch,
/// readiness polling, native-receipt delivery, manual retry, and authenticated `handoff.read`.
@MainActor
final package class AgentHandoffService {
    package static let supportedPluginOrder = ["codex", "claude-code", "antigravity"]
    package static let maxPreviewItems = 24
    package static let maxPreviewSummaryChars = 140

    package struct TargetPluginInfo: Sendable {
        package let pluginID: String
        package let displayName: String
        package let core: (any PluginCore)?
        package let providers: [AgentProviderOption]
        package let defaultProviderID: String?

        package init(
            pluginID: String,
            displayName: String,
            core: (any PluginCore)?,
            providers: [AgentProviderOption],
            defaultProviderID: String?
        ) {
            self.pluginID = pluginID
            self.displayName = displayName
            self.core = core
            self.providers = providers
            self.defaultProviderID = defaultProviderID
        }
    }

    package struct SourceInspection: Sendable {
        package let identity: AgentSessionIdentity
        package let exporter: any AgentContextExporting
        package let invocation: AgentResumeInvocation?
        package let displayName: String
        package let unavailableReason: String?

        package init(
            identity: AgentSessionIdentity,
            exporter: any AgentContextExporting,
            invocation: AgentResumeInvocation?,
            displayName: String,
            unavailableReason: String?
        ) {
            self.identity = identity
            self.exporter = exporter
            self.invocation = invocation
            self.displayName = displayName
            self.unavailableReason = unavailableReason
        }
    }

    package typealias PreparationResult = AgentHandoffPreparationResult

    package struct TargetDiscovery: Sendable {
        package let instance: AgentWorkflowInstance?
        package let issue: String?
        package let isStartupSplashSkeleton: Bool

        package init(instance: AgentWorkflowInstance?, issue: String?, isStartupSplashSkeleton: Bool = false) {
            self.instance = instance
            self.issue = issue
            self.isStartupSplashSkeleton = isStartupSplashSkeleton
        }
    }

    package struct LaunchedTarget: Sendable {
        package let paneID: String
        package let workspacePane: WorkspacePaneIdentity?

        package init(paneID: String, workspacePane: WorkspacePaneIdentity?) {
            self.paneID = paneID
            self.workspacePane = workspacePane
        }
    }

    package let store: AgentHandoffStore
    private let inspectSource: @MainActor (AgentForkSource, WorkspacePaneIdentity?, String?) async throws -> SourceInspection
    private let targetPlugins: @MainActor () async -> [TargetPluginInfo]
    private let launchTarget: @MainActor (AgentForkSource, String, RoomLaunchPreparation, String, String?) async throws -> LaunchedTarget
    private let launchTargetWithLease: (@MainActor (AgentForkSource, String, RoomLaunchPreparation, String, String?, AgentPromptFolderTrustLease?) async throws -> LaunchedTarget)?
    private let launchTargetWithTitleOrigin: (@MainActor (AgentForkSource, String, TmuxWindowTitleOrigin, RoomLaunchPreparation, String, String?, AgentPromptFolderTrustLease?) async throws -> LaunchedTarget)?
    private let paneExists: @MainActor (String, WorkspacePaneIdentity?) async -> Bool
    private let discoverTarget: @MainActor (String, WorkspacePaneIdentity?, String) async throws -> TargetDiscovery
    private let sendMessage: @Sendable (AgentMessage, @escaping @Sendable () async throws -> Void) async throws -> AgentMessage?
    private let readContext: @MainActor (AgentWorkflowInstance, Bool) async throws -> AgentContextUsage?
    private let lookupMessage: @Sendable (UUID) async throws -> AgentMessage?
    private let authorizeReader: @MainActor (AgentHandoffRecord, PluginIngressPeer) async -> Bool
    private let isMessagingReady: @MainActor () -> Bool
    private let readinessTimeout: Duration
    private let readinessPollInterval: Duration
    private let readyComposerSettleDelay: Duration
    private let now: @Sendable () -> Date
    private let logger = Logger(label: "com.jicezeng.ctrlx.agent-handoff")

    private var inFlightExecutions: [UUID: (token: UUID, request: ForkAgentSession, task: Task<String, Error>)] = [:]
    private var deliveryTasks: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    private var folderTrustLeases: [UUID: AgentPromptFolderTrustLease] = [:]
    private var retryInFlight: Set<UUID> = []
    private var stopped = false

    package init(
        store: AgentHandoffStore,
        inspectSource: @escaping @MainActor (AgentForkSource, WorkspacePaneIdentity?, String?) async throws -> SourceInspection,
        targetPlugins: @escaping @MainActor () async -> [TargetPluginInfo],
        launchTarget: @escaping @MainActor (AgentForkSource, String, RoomLaunchPreparation, String, String?) async throws -> LaunchedTarget,
        launchTargetWithLease: (@MainActor (AgentForkSource, String, RoomLaunchPreparation, String, String?, AgentPromptFolderTrustLease?) async throws -> LaunchedTarget)? = nil,
        launchTargetWithTitleOrigin: (@MainActor (AgentForkSource, String, TmuxWindowTitleOrigin, RoomLaunchPreparation, String, String?, AgentPromptFolderTrustLease?) async throws -> LaunchedTarget)? = nil,
        paneExists: @escaping @MainActor (String, WorkspacePaneIdentity?) async -> Bool,
        discoverTarget: @escaping @MainActor (String, WorkspacePaneIdentity?, String) async throws -> TargetDiscovery,
        sendMessage: @escaping @Sendable (AgentMessage, @escaping @Sendable () async throws -> Void) async throws -> AgentMessage?,
        lookupMessage: @escaping @Sendable (UUID) async throws -> AgentMessage?,
        authorizeReader: @escaping @MainActor (AgentHandoffRecord, PluginIngressPeer) async -> Bool,
        isMessagingReady: @escaping @MainActor () -> Bool = { true },
        readContext: @escaping @MainActor (AgentWorkflowInstance, Bool) async throws -> AgentContextUsage? = { _, _ in nil },
        readinessTimeout: Duration = .seconds(20),
        readinessPollInterval: Duration = .milliseconds(300),
        readyComposerSettleDelay: Duration = AgentStartupComposerSettleTracker.defaultDelay,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.inspectSource = inspectSource
        self.targetPlugins = targetPlugins
        self.launchTarget = launchTarget
        self.launchTargetWithLease = launchTargetWithLease
        self.launchTargetWithTitleOrigin = launchTargetWithTitleOrigin
        self.paneExists = paneExists
        self.discoverTarget = discoverTarget
        self.readContext = readContext
        self.sendMessage = sendMessage
        self.lookupMessage = lookupMessage
        self.authorizeReader = authorizeReader
        self.isMessagingReady = isMessagingReady
        self.readinessTimeout = readinessTimeout
        self.readinessPollInterval = readinessPollInterval
        self.readyComposerSettleDelay = readyComposerSettleDelay
        self.now = now
    }

    package func start() async throws {
        _ = try await store.reconcileOnStartup()
        _ = try await store.pruneExpiredSnapshots()
    }

    package func shutdown() async {
        stopped = true
        for lease in folderTrustLeases.values {
            lease.revoke()
        }
        folderTrustLeases.removeAll()
        let tasks = deliveryTasks.values.map(\.task)
        deliveryTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
        for task in tasks {
            await task.value
        }
    }

    package func waitForDelivery(_ handoffID: UUID) async {
        await deliveryTasks[handoffID]?.task.value
    }

    private struct DeliveryPreparation: Sendable {
        package let build: AgentHandoffBuildResult
        package let knownKeys: Set<String>
        package let budget: AgentHandoffBudget
        package let targetEvidence: String?
    }

    /// Only a newly launched target can lack its first transcript. The caller
    /// verifies its native identity before and after this read, including on retry.
    package static func targetHistory(
        pluginID: String, allowsUnrecordedConversation: Bool,
        export: () async throws -> AgentHandoffExport
    ) async throws -> AgentHandoffExport? {
        do { return try await export() }
        catch let error as AgentHandoffExportError where pluginID == "claude-code" && allowsUnrecordedConversation && error.reason == .historyMissing {
            return nil
        }
    }

    private func performReturn(
        _ request: ForkAgentSession, returnID: UUID, inspection: SourceInspection,
        exported: AgentHandoffExport, mergedItems: [AgentHandoffItem],
        parentSnapshotID: UUID?, parentHandoffID: UUID?, maximumInputBytes: Int
    ) async throws -> String {
        let ancestors = try await store.ancestors(pluginID: inspection.identity.source.pluginID, conversationID: inspection.identity.source.sessionID)
        guard
            let previous = ancestors.first(where: { $0.id == returnID }),
            previous.source.pluginID == request.targetPluginID,
            previous.source.workspaceIdentity != nil else {
            throw AgentForkError("Choose a previous conversation from this handoff chain.")
        }
        let target = try await inspectSource(previous.source, previous.source.workspaceIdentity, nil)
        if let issue = target.unavailableReason {
            throw AgentForkError(issue)
        }
        let snapshot = AgentContextSnapshot(
            id: UUID(), createdAt: now(), sourcePluginID: exported.pluginID,
            sourceConversationID: exported.conversationID, sourceWorkingDirectory: inspection.identity.source.workingDirectory,
            parentSnapshotID: parentSnapshotID, evidence: exported.evidence,
            omittedAtSource: exported.omittedAtSource, items: mergedItems,
            nativeFrontier: exported.nativeFrontier
        )
        var record = AgentHandoffRecord(
            id: UUID(), requestID: request.requestID, snapshotID: snapshot.id, parentHandoffID: parentHandoffID,
            source: inspection.identity.source, targetPluginID: previous.source.pluginID,
            targetProviderID: nil, requestedWorkingDirectory: nil,
            targetWorkingDirectory: previous.source.workingDirectory, worktree: nil, windowName: previous.source.windowID,
            continuationPrompt: normalizedContinuationPrompt(request.continuationPrompt),
            pinnedItemIDs: normalizedPinnedItemIDs(request.pinnedItemIDs), renderedPrompt: "", renderedSHA256: "",
            returnToHandoffID: returnID, returningTo: previous.source,
            targetMaximumInputBytes: maximumInputBytes,
            targetPaneID: previous.source.paneID, targetWorkspacePane: previous.source.workspaceIdentity,
            stage: .launchingTarget, createdAt: now(), updatedAt: now()
        )
        // Persist only after the target branch and minimum instruction budget are verified.
        try await store.saveSnapshot(snapshot)
        guard
            let instance = try await discoverTarget(previous.source.paneID, previous.source.workspaceIdentity, previous.source.pluginID).instance,
            instance.conversationID == previous.source.sessionID, instance.readiness == .ready else {
            throw AgentForkError("The previous Agent is not ready to continue.")
        }
        let prepared = try await prepareDelivery(record, instance: instance)
        record.renderedPrompt = prepared.build.renderedPrompt
        record.renderedSHA256 = prepared.build.renderedSHA256
        try await store.insertRecord(record)
        scheduleDelivery(handoffID: record.id)
        return previous.source.paneID
    }

    private func prepareDelivery(_ record: AgentHandoffRecord, instance: AgentWorkflowInstance) async throws -> DeliveryPreparation {
        guard let snapshot = try await store.snapshot(id: record.snapshotID) else {
            throw AgentForkError("The saved handoff history is unavailable.")
        }
        var items = snapshot.items
        var knownKeys: Set<String> = []
        var targetEvidence: String?
        var estimatedUsed = 0
        var nativeUsage: AgentContextUsage?
        if let target = record.returningTo {
            guard
                instance.conversationID == target.sessionID,
                instance.pluginID == target.pluginID,
                target.workspaceIdentity?.isSamePane(as: instance.workspacePane) == true,
                let previousID = record.returnToHandoffID,
                let previous = try await store.record(id: previousID),
                let baseline = try await store.snapshot(id: previous.snapshotID) else {
                throw AgentForkError("The previous Agent conversation is no longer available.")
            }
            let inspected = try await inspectSource(target, target.workspaceIdentity, instance.processRuntimeID)
            guard inspected.identity.processID == String(instance.processID) else {
                throw AgentForkError("The previous Agent process changed.")
            }
            let exported = try await exportAndVerify(inspection: inspected, source: target, expectedWorkspacePane: target.workspaceIdentity, requiresAvailability: false)
            nativeUsage = exported.contextUsage
            targetEvidence = exported.evidence.contentSHA256
            estimatedUsed = exported.items.reduce(0) { total, item in
                let bytes = item.text.utf8.count
                return total > Int.max - bytes ? Int.max : total + bytes
            }
            var previouslyKnown: Set<String> = []
            if
                let parent = try await store.verifiedParent(forPluginID: target.pluginID, conversationID: target.sessionID),
                AgentHandoffBuilder.mergeChainResult(currentItems: exported.items, preCompactionUserDigests: exported.preCompactionUserDigests, verifiedParent: parent.verified).didMergeParent,
                let received = try await store.record(id: parent.parentHandoffID) {
                previouslyKnown = Set(received.knownItemKeys ?? [])
            }
            let delta = try AgentHandoffDelta.select(
                items: items,
                baseline: baseline.items,
                targetItems: exported.items,
                targetPluginID: target.pluginID,
                targetConversationID: target.sessionID,
                inheritedConversationIDs: exported.inheritedConversationIDs,
                baselineFrontier: baseline.nativeFrontier,
                previouslyKnownKeys: previouslyKnown,
                pinnedItemIDs: Set(record.pinnedItemIDs)
            )
            items = delta.items
            knownKeys = delta.knownKeys
        }
        let observed = try await readContext(instance, record.returningTo == nil)
        let sameModel = observed?.model == nil || nativeUsage?.model == nil || observed?.model == nativeUsage?.model
        let window = [observed?.windowTokens, sameModel ? nativeUsage?.windowTokens : nil].compactMap { $0 }.min()
        let usage = AgentContextUsage(
            model: observed?.model ?? nativeUsage?.model,
            windowTokens: window,
            usedTokens: observed?.usedTokens ?? (sameModel ? nativeUsage?.usedTokens : nil),
            usedTokensEstimated: observed?.usedTokensEstimated ?? (nativeUsage?.usedTokensEstimated == true || nativeUsage?.usedTokens == nil)
        )
        let inputLimit = min(instance.capabilities?.maximumInputBytes ?? 0, record.targetMaximumInputBytes ?? Int.max)
        let budget = AgentHandoffBudget(usage: usage, estimatedUsedBytes: estimatedUsed, maximumInputBytes: inputLimit)
        let build = try AgentHandoffBuilder.build(.init(
            handoffID: record.id, sourcePluginID: record.source.pluginID, targetPluginID: record.targetPluginID,
            sourceWorkingDirectory: record.source.workingDirectory, targetWorkingDirectory: record.targetWorkingDirectory,
            isNewWorktree: record.worktree != nil, isIncrementalContinuation: record.returningTo != nil,
            items: items, pinnedItemIDs: Set(record.pinnedItemIDs), continuationPrompt: record.continuationPrompt,
            byteBudget: budget.byteLimit, targetMaximumInputBytes: instance.capabilities?.maximumInputBytes,
            priorOmittedCount: snapshot.omittedAtSource
        ))
        return .init(build: build, knownKeys: knownKeys, budget: budget, targetEvidence: targetEvidence)
    }

    private func validateDelivery(_ record: AgentHandoffRecord, instance: AgentWorkflowInstance, expected: DeliveryPreparation) async throws {
        let current = try await prepareDelivery(record, instance: instance)
        guard
            current.build.renderedSHA256 == expected.build.renderedSHA256,
            current.budget == expected.budget, current.targetEvidence == expected.targetEvidence else {
            throw AgentForkError("The target history, model or context budget changed while waiting to send. Refresh and retry delivery.")
        }
    }

    // MARK: - Preparation

    package func prepare(
        _ source: AgentForkSource,
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        includePreview: Bool = true
    ) async -> PreparationResult? {
        guard source.supportsHandoff else { return nil }
        let pluginInfos = await targetPlugins()
        let targets = buildTargetOptions(source: source, pluginInfos: pluginInfos)

        guard isMessagingReady() else {
            return PreparationResult(
                targets: targets,
                preview: nil,
                unavailableReason: "Agent messaging is still starting on this Host. Try again shortly."
            )
        }

        // Native Fork opens with `includePreview == false` so large transcripts
        // (tens to hundreds of MB) are not read, hashed, and JSON-parsed until
        // the user actually selects Cross-Agent Handoff or Context Fork.
        if !includePreview, source.supportsFork {
            var result = PreparationResult(targets: targets, preview: nil, unavailableReason: nil)
            if
                let ancestors = try? await store.ancestors(pluginID: source.pluginID, conversationID: source.sessionID),
                !ancestors.isEmpty {
                for record in ancestors {
                    let issue: String?
                    do {
                        issue = try await inspectSource(record.source, record.source.workspaceIdentity, nil).unavailableReason
                    } catch {
                        issue = error.localizedDescription
                    }
                    result.returnTargets.append(.init(id: record.id, source: record.source, unavailableReason: issue))
                }
            }
            return result
        }

        let targetCap = pluginInfos
            .compactMap { ($0.core as? any AgentWorkflowProviding)?.workflowCapabilities.maximumInputBytes }
            .min() ?? 256 * 1_024

        do {
            let inspection = try await inspectSource(source, expectedWorkspacePane, nil)
            if let reason = inspection.unavailableReason {
                return PreparationResult(targets: targets, preview: nil, unavailableReason: reason)
            }
            let exported = try await exportAndVerify(inspection: inspection, source: source, expectedWorkspacePane: expectedWorkspacePane)
            let parent = try await store.verifiedParent(
                forPluginID: inspection.identity.source.pluginID,
                conversationID: inspection.identity.source.sessionID
            )
            let merged = AgentHandoffBuilder.mergeChainResult(
                currentItems: exported.items,
                preCompactionUserDigests: exported.preCompactionUserDigests,
                verifiedParent: parent?.verified
            )
            let mergedItems = merged.items
            let previewBuild = try AgentHandoffBuilder.build(AgentHandoffBuildInput(
                sourcePluginID: inspection.identity.source.pluginID,
                targetPluginID: targets.first(where: { !$0.isNativeFork && $0.unavailableReason == nil })?.pluginID ?? source.pluginID,
                sourceWorkingDirectory: inspection.identity.source.workingDirectory,
                targetWorkingDirectory: inspection.identity.source.workingDirectory,
                isPortableSameAgentFork: !source.supportsFork,
                items: mergedItems,
                continuationPrompt: AgentHandoffBuilder.defaultContinuationPrompt,
                targetMaximumInputBytes: targetCap,
                priorOmittedCount: exported.omittedAtSource
            ))

            let selectedIDs = Set(previewBuild.selectedItems.map(\.id))
            var warnings = ["The final budget is checked against the target Agent’s live model and context before delivery. Unknown capacities use a conservative estimate."]
            if exported.evidence.byteCount > 256 * 1_024 * 1_024 {
                warnings.append("This conversation has a large native history. Key context will be selected within the target Agent’s budget; exported history remains available via ctrlx context read.")
            }
            if exported.omittedAtSource > 0 {
                let recordNoun = exported.omittedAtSource == 1 ? "record was" : "records were"
                warnings.append("\(exported.omittedAtSource) oversized transcript \(recordNoun) skipped at export.")
            }
            if previewBuild.omittedCount > 0 {
                let itemNoun = previewBuild.omittedCount == 1 ? "item" : "items"
                warnings.append("\(previewBuild.omittedCount) older \(itemNoun) will stay available on demand via ctrlx context read.")
            }
            let recentItems = mergedItems.suffix(Self.maxPreviewItems).map { item in
                AgentHandoffPreviewItem(
                    id: item.id,
                    sequence: item.sequence,
                    kind: Self.previewKind(item.kind),
                    summary: Self.summarize(item.text),
                    timestamp: item.timestamp,
                    defaultSelected: selectedIDs.contains(item.id)
                )
            }
            let preview = AgentHandoffPreview(
                sourcePluginID: inspection.identity.source.pluginID,
                sourceDisplayName: inspection.displayName,
                totalItemCount: mergedItems.count,
                includedItemCount: previewBuild.selectedItems.count,
                omittedItemCount: previewBuild.omittedCount,
                estimatedBytes: previewBuild.renderedByteCount,
                targetMaximumInputBytes: previewBuild.effectiveByteBudget,
                truncated: previewBuild.omittedCount > 0,
                warnings: warnings,
                recentItems: recentItems
            )
            var result = PreparationResult(targets: targets, preview: preview, unavailableReason: nil)
            if merged.didMergeParent {
                for record in try await store.ancestors(pluginID: source.pluginID, conversationID: source.sessionID) {
                    let issue: String?
                    do {
                        issue = try await inspectSource(record.source, record.source.workspaceIdentity, nil).unavailableReason
                    } catch {
                        issue = error.localizedDescription
                    }
                    result.returnTargets.append(.init(id: record.id, source: record.source, unavailableReason: issue))
                }
            }
            return result
        } catch is CancellationError {
            return PreparationResult(targets: targets, preview: nil, unavailableReason: "Handoff preparation was cancelled.")
        } catch {
            return PreparationResult(targets: targets, preview: nil, unavailableReason: error.localizedDescription)
        }
    }

    // MARK: - Execution

    package func execute(_ request: ForkAgentSession, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws -> String {
        guard !stopped else { throw AgentForkError("Host is shutting down.") }
        try request.validateName()
        guard let targetPluginID = request.targetPluginID, AgentForkSource.handoffSupportedPluginIDs.contains(targetPluginID) else {
            throw AgentForkError("Choose a supported target Agent for context handoff.")
        }
        guard isMessagingReady() else {
            throw AgentForkError("Agent messaging is still starting on this Host. Try again shortly.")
        }

        let normalizedContinuation = normalizedContinuationPrompt(request.continuationPrompt)
        let normalizedPinned = normalizedPinnedItemIDs(request.pinnedItemIDs)

        // Synchronously deduplicate concurrent same-requestID callers BEFORE any `await`
        // so cold disk loads in `store.record(forRequestID:)` cannot race into duplicate launches.
        if let existingTask = inFlightExecutions[request.requestID] {
            guard existingTask.request == request else {
                throw AgentForkError("A handoff retry must use the same source, target and options.")
            }
            return try await existingTask.task.value
        }

        let executionToken = UUID()
        let task = Task { @MainActor [self] in
            if let saved = try await self.store.record(forRequestID: request.requestID) {
                guard
                    saved.matchesRetry(
                        request: request,
                        resolvedTargetPluginID: targetPluginID,
                        normalizedContinuation: normalizedContinuation,
                        normalizedPinnedIDs: normalizedPinned
                    ) else {
                    throw AgentForkError("A handoff retry must use the same source, target and options.")
                }
                if let paneID = saved.targetPaneID, saved.stage != .failed {
                    return paneID
                }
                throw AgentForkError(saved.errorMessage ?? "This handoff request already failed. Start a new handoff.")
            }
            return try await self.performExecute(
                request: request,
                targetPluginID: targetPluginID,
                normalizedContinuation: normalizedContinuation,
                normalizedPinned: normalizedPinned,
                expectedWorkspacePane: expectedWorkspacePane
            )
        }
        inFlightExecutions[request.requestID] = (executionToken, request, task)
        defer {
            if inFlightExecutions[request.requestID]?.token == executionToken {
                inFlightExecutions.removeValue(forKey: request.requestID)
            }
        }
        return try await task.value
    }

    private func performExecute(
        request: ForkAgentSession,
        targetPluginID: String,
        normalizedContinuation: String,
        normalizedPinned: [String],
        expectedWorkspacePane: WorkspacePaneIdentity?
    ) async throws -> String {
        let pluginInfos = await targetPlugins()
        guard
            let targetInfo = pluginInfos.first(where: { $0.pluginID == targetPluginID }),
            let targetCore = targetInfo.core,
            let targetWorkflow = targetCore as? any AgentWorkflowProviding else {
            throw AgentForkError("Target Agent '\(targetPluginID)' is unavailable on this Host. Enable it in Settings → Agents.")
        }

        // 1. Verify source identity, idle gate, and export history BEFORE touching tmux or worktrees.
        let inspection = try await inspectSource(request.source, expectedWorkspacePane, nil)
        if let unavailable = inspection.unavailableReason {
            throw AgentForkError(unavailable)
        }
        let exported = try await exportAndVerify(
            inspection: inspection,
            source: request.source,
            expectedWorkspacePane: expectedWorkspacePane
        )
        let parent = try await store.verifiedParent(
            forPluginID: inspection.identity.source.pluginID,
            conversationID: inspection.identity.source.sessionID
        )
        let merged = AgentHandoffBuilder.mergeChainResult(
            currentItems: exported.items,
            preCompactionUserDigests: exported.preCompactionUserDigests,
            verifiedParent: parent?.verified
        )
        let mergedItems = merged.items
        let verifiedParentSnapshotID = merged.didMergeParent ? parent?.parentSnapshotID : nil
        let verifiedParentHandoffID = merged.didMergeParent ? parent?.parentHandoffID : nil

        if let returnID = request.returnToHandoffID {
            guard merged.didMergeParent else {
                throw AgentForkError("The source no longer contains its verified handoff. Create a new conversation instead.")
            }
            return try await performReturn(request, returnID: returnID, inspection: inspection, exported: exported, mergedItems: mergedItems, parentSnapshotID: verifiedParentSnapshotID, parentHandoffID: verifiedParentHandoffID, maximumInputBytes: targetWorkflow.workflowCapabilities.maximumInputBytes)
        }

        // 2. Resolve destination directory and validate handoff budget BEFORE creating worktree/tab.
        @Dependency(RoomDirectoryClient.self) var directories
        let resolvedSourceDir: String
        let baseDirectory: String
        if let requestedDir = request.workingDirectory {
            baseDirectory = try await directories.resolve(requestedDir)
            resolvedSourceDir = (try? await directories.resolve(inspection.identity.source.workingDirectory))
                ?? inspection.identity.source.workingDirectory
        } else {
            let resolved = try await directories.resolve(inspection.identity.source.workingDirectory)
            resolvedSourceDir = resolved
            baseDirectory = resolved
        }

        let handoffID = UUID()
        let isPortableSameAgent = targetPluginID == inspection.identity.source.pluginID
        let targetMaxInputBytes = targetWorkflow.workflowCapabilities.maximumInputBytes

        // Dry-run budget check before creating any git worktree or tmux window.
        let predictedDirectory = request.worktree.map {
            (baseDirectory as NSString).appendingPathComponent(".worktrees/\($0.name)")
        } ?? baseDirectory
        _ = try AgentHandoffBuilder.build(AgentHandoffBuildInput(
            handoffID: handoffID,
            sourcePluginID: inspection.identity.source.pluginID,
            targetPluginID: targetPluginID,
            sourceWorkingDirectory: resolvedSourceDir,
            targetWorkingDirectory: predictedDirectory,
            isNewWorktree: request.worktree != nil,
            isPortableSameAgentFork: isPortableSameAgent,
            items: mergedItems,
            pinnedItemIDs: Set(normalizedPinned),
            continuationPrompt: normalizedContinuation,
            targetMaximumInputBytes: targetMaxInputBytes,
            priorOmittedCount: exported.omittedAtSource
        ))

        // 3. Prepare target launch (verifies auto-run, provider, and creates optional worktree).
        let prepared = try await RoomLaunchPreparation.prepare(
            path: baseDirectory,
            pluginID: targetPluginID,
            requireAgentLaunch: true,
            core: targetCore,
            worktree: request.worktree,
            providerID: request.targetProviderID
        )
        guard let resolvedTargetDir = prepared.workingDirectory else {
            throw AgentForkError("The target working folder could not be resolved.")
        }

        // 4. Final render + durable persistence BEFORE launching target window.
        // Wrap post-worktree failures with `prepared.failureDescription` so the user
        // always learns the kept worktree path if anything fails after step 3.
        let windowName = request.windowName
            ?? request.worktree?.name
            ?? "\(targetInfo.displayName) \(isPortableSameAgent ? "fork" : "handoff")"
        let titleOrigin: TmuxWindowTitleOrigin = (request.windowName?.isEmpty == false || request.worktree != nil)
            ? .explicitManual
            : .automaticFollowing
        do {
            let built = try AgentHandoffBuilder.build(AgentHandoffBuildInput(
                handoffID: handoffID,
                sourcePluginID: inspection.identity.source.pluginID,
                targetPluginID: targetPluginID,
                sourceWorkingDirectory: resolvedSourceDir,
                targetWorkingDirectory: resolvedTargetDir,
                isNewWorktree: request.worktree != nil,
                isPortableSameAgentFork: isPortableSameAgent,
                items: mergedItems,
                pinnedItemIDs: Set(normalizedPinned),
                continuationPrompt: normalizedContinuation,
                targetMaximumInputBytes: targetMaxInputBytes,
                priorOmittedCount: exported.omittedAtSource
            ))

            let createdAt = now()
            let snapshot = AgentContextSnapshot(
                id: UUID(),
                createdAt: createdAt,
                sourcePluginID: inspection.identity.source.pluginID,
                sourceConversationID: inspection.identity.source.sessionID,
                sourceWorkingDirectory: inspection.identity.source.workingDirectory,
                parentSnapshotID: verifiedParentSnapshotID,
                evidence: exported.evidence,
                omittedAtSource: exported.omittedAtSource,
                items: mergedItems,
                nativeFrontier: exported.nativeFrontier
            )
            var record = AgentHandoffRecord(
                id: handoffID,
                requestID: request.requestID,
                snapshotID: snapshot.id,
                parentHandoffID: verifiedParentHandoffID,
                source: inspection.identity.source,
                targetPluginID: targetPluginID,
                targetProviderID: request.targetProviderID,
                requestedWorkingDirectory: request.workingDirectory,
                targetWorkingDirectory: resolvedTargetDir,
                worktree: request.worktree,
                windowName: windowName,
                continuationPrompt: normalizedContinuation,
                pinnedItemIDs: normalizedPinned,
                renderedPrompt: built.renderedPrompt,
                renderedSHA256: built.renderedSHA256,
                stage: .prepared,
                createdAt: createdAt,
                updatedAt: createdAt
            )
            record.targetMaximumInputBytes = targetMaxInputBytes
            try await store.saveSnapshot(snapshot)
            try await store.insertRecord(record)
        } catch {
            #if os(macOS)
                if let wrapped = error as? WorktreeVaultLaunchError {
                    throw WorktreeVaultLaunchError(vaultError: wrapped.vaultError, descriptionText: prepared.failureDescription(wrapped))
                }
                if let vaultError = error as? VaultError {
                    throw prepared.worktreeAwareError(vaultError)
                }
            #endif
            throw AgentForkError(prepared.failureDescription(error))
        }

        // 6. Launch target Agent tab; bind targetPaneID & kick off async delivery.
        let launched: LaunchedTarget
        do {
            _ = try await store.updateRecord(handoffID) {
                $0.stage = .launchingTarget
            }
            let trustLease = AgentPromptFolderTrustLease(deadline: ContinuousClock.now.advanced(by: readinessTimeout))
            folderTrustLeases[handoffID] = trustLease
            if let launchTargetWithTitleOrigin {
                launched = try await launchTargetWithTitleOrigin(
                    inspection.identity.source,
                    windowName,
                    titleOrigin,
                    prepared,
                    targetPluginID,
                    request.targetProviderID,
                    trustLease
                )
            } else if let launchTargetWithLease {
                launched = try await launchTargetWithLease(
                    inspection.identity.source,
                    windowName,
                    prepared,
                    targetPluginID,
                    request.targetProviderID,
                    trustLease
                )
            } else {
                launched = try await launchTarget(
                    inspection.identity.source,
                    windowName,
                    prepared,
                    targetPluginID,
                    request.targetProviderID
                )
            }
        } catch {
            folderTrustLeases.removeValue(forKey: handoffID)?.revoke()
            let message = prepared.failureDescription(error)
            _ = try? await store.updateRecord(handoffID) {
                $0.stage = .failed
                $0.errorMessage = message
            }
            #if os(macOS)
                if let wrapped = error as? WorktreeVaultLaunchError {
                    throw WorktreeVaultLaunchError(vaultError: wrapped.vaultError, descriptionText: message)
                }
                if let vaultError = error as? VaultError {
                    throw WorktreeVaultLaunchError(vaultError: vaultError, descriptionText: message)
                }
            #endif
            throw AgentForkError(message)
        }

        do {
            _ = try await store.updateRecord(handoffID) {
                $0.targetPaneID = launched.paneID
                $0.targetWorkspacePane = launched.workspacePane
                $0.stage = .launchingTarget
                $0.errorMessage = nil
            }
        } catch {
            folderTrustLeases.removeValue(forKey: handoffID)?.revoke()
            throw error
        }

        scheduleDelivery(handoffID: handoffID)
        return launched.paneID
    }

    // MARK: - Delivery & Manual Retry

    package func retryDelivery(_ request: RetryAgentHandoffDelivery, expectedWorkspacePane: WorkspacePaneIdentity? = nil) async throws -> String {
        guard !stopped else { throw AgentForkError("Host is shutting down.") }
        // Reserve retry ownership synchronously BEFORE any `await` so concurrent
        // retry clicks from Host and Viewers cannot race across `paneExists`.
        guard deliveryTasks[request.handoffID] == nil, retryInFlight.insert(request.handoffID).inserted else {
            throw AgentForkError("Handoff delivery is already in progress.")
        }
        defer { retryInFlight.remove(request.handoffID) }

        guard let record = try await store.record(id: request.handoffID) else {
            throw AgentForkError("This handoff record was not found.")
        }
        guard let paneID = record.targetPaneID, paneID == request.paneID else {
            throw AgentForkError("This handoff does not match the selected terminal tab.")
        }
        if let expectedWorkspacePane, let targetWorkspace = record.targetWorkspacePane, !expectedWorkspacePane.isSamePane(as: targetWorkspace) {
            throw AgentForkError("The target terminal tab changed. Refresh before retrying handoff delivery.")
        }
        switch record.stage {
        case .accepted:
            return paneID
        case .uncertain:
            throw AgentForkError("Handoff delivery could not be confirmed automatically. Check the target Agent terminal first.")
        case .launchingTarget,
             .targetReady,
             .submitting:
            throw AgentForkError("Handoff delivery is already in progress.")
        case .prepared,
             .failed:
            throw AgentForkError(record.errorMessage ?? "This handoff cannot be retried.")
        case .awaitingDelivery:
            break
        }
        guard await paneExists(paneID, record.targetWorkspacePane) else {
            _ = try? await store.updateRecord(record.id) {
                guard $0.stage == .awaitingDelivery else { return }
                $0.stage = .failed
                $0.errorMessage = "The target tab is no longer open."
            }
            throw AgentForkError("The target tab is no longer open.")
        }
        guard !stopped else { throw AgentForkError("Host is shutting down.") }
        guard deliveryTasks[record.id] == nil else {
            throw AgentForkError("Handoff delivery is already in progress.")
        }
        _ = try await store.updateRecord(record.id) {
            guard $0.stage == .awaitingDelivery else {
                throw AgentForkError("Handoff delivery state changed before retry.")
            }
            $0.stage = .launchingTarget
            $0.errorMessage = nil
        }
        scheduleDelivery(handoffID: record.id)
        return paneID
    }

    private func scheduleDelivery(handoffID: UUID) {
        deliveryTasks[handoffID]?.task.cancel()
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.deliver(handoffID: handoffID)
            if self.deliveryTasks[handoffID]?.token == token {
                self.deliveryTasks.removeValue(forKey: handoffID)
            }
        }
        deliveryTasks[handoffID] = (token, task)
    }

    private func deliver(handoffID: UUID) async {
        defer {
            folderTrustLeases.removeValue(forKey: handoffID)?.revoke()
        }
        do {
            guard let record = try await store.record(id: handoffID), let paneID = record.targetPaneID else { return }
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: readinessTimeout)
            var startupReadiness = AgentStartupComposerSettleTracker(delay: readyComposerSettleDelay)
            var readyInstance: AgentWorkflowInstance?
            var lastIssue: String?

            while !Task.isCancelled && !stopped {
                guard await paneExists(paneID, record.targetWorkspacePane) else {
                    folderTrustLeases.removeValue(forKey: handoffID)?.revoke()
                    _ = try? await store.updateRecord(handoffID) {
                        $0.stage = .failed
                        $0.errorMessage = "The target tab was closed before handoff context could be delivered."
                    }
                    return
                }
                do {
                    let discovery = try await discoverTarget(paneID, record.targetWorkspacePane, record.targetPluginID)
                    if let issue = discovery.issue, !issue.isEmpty {
                        lastIssue = issue
                    }
                    if let instance = discovery.instance {
                        let observedReadiness: AgentWorkflowReadiness = (instance.capabilityIssue == nil && instance.readiness == .ready) ? .ready : .unavailable
                        let state = startupReadiness.observeForReadinessWait(
                            processID: instance.processID,
                            processRuntimeID: instance.processRuntimeID,
                            readiness: observedReadiness,
                            isStartupSplashSkeleton: discovery.isStartupSplashSkeleton,
                            canPinProcess: instance.capabilityIssue == nil,
                            now: clock.now
                        )
                        switch state {
                        case .processChanged:
                            folderTrustLeases.removeValue(forKey: handoffID)?.revoke()
                            _ = try? await store.updateRecord(handoffID) {
                                $0.stage = .awaitingDelivery
                                $0.errorMessage = "The target Agent process changed before handoff context could be delivered. Check its tab, then click Retry Delivery."
                            }
                            return
                        case .settled:
                            readyInstance = instance
                        case .settlingSplash:
                            lastIssue = "Waiting for the target Agent startup prompt to settle."
                        case .notReady:
                            if let issue = instance.capabilityIssue ?? instance.inputIssue {
                                lastIssue = issue
                            }
                        }
                        if readyInstance != nil {
                            break
                        }
                    } else {
                        startupReadiness.reset()
                    }
                } catch is CancellationError {
                    return
                } catch let carrier as any AgentWorkflowObservedProcessesCarrying {
                    if
                        let observed = carrier.observedByPane[paneID],
                        startupReadiness.recordObservedProcess(
                            processID: observed.processID,
                            processRuntimeID: observed.processRuntimeID
                        ) == .processChanged {
                        folderTrustLeases.removeValue(forKey: handoffID)?.revoke()
                        _ = try? await store.updateRecord(handoffID) {
                            $0.stage = .awaitingDelivery
                            $0.errorMessage = "The target Agent process changed before handoff context could be delivered. Check its tab, then click Retry Delivery."
                        }
                        return
                    }
                    startupReadiness.reset()
                    lastIssue = carrier.localizedDescription
                } catch {
                    startupReadiness.reset()
                    lastIssue = error.localizedDescription
                }

                if clock.now >= deadline {
                    break
                }
                try await Task.sleep(for: readinessPollInterval)
            }

            folderTrustLeases.removeValue(forKey: handoffID)?.revoke()
            guard !Task.isCancelled, !stopped else { return }

            guard let instance = readyInstance else {
                let timeoutMessage = lastIssue ?? "The target Agent is not ready for input yet. Finish startup, login or any trust prompt in its terminal, then click Retry Delivery."
                _ = try? await store.updateRecord(handoffID) {
                    $0.stage = .awaitingDelivery
                    $0.errorMessage = timeoutMessage
                }
                return
            }

            if let target = record.returningTo {
                guard
                    instance.pluginID == target.pluginID, instance.conversationID == target.sessionID,
                    target.workspaceIdentity?.isSamePane(as: instance.workspacePane) == true else {
                    throw AgentForkError("The previous Agent conversation changed. No incremental context was sent.")
                }
            }
            let prepared = try await prepareDelivery(record, instance: instance)
            // Bind target process identity BEFORE writing so immediate `ctrlx context read`
            // tool calls from the target Agent are already authorized.
            let message = AgentMessage(instance: instance, text: prepared.build.renderedPrompt, now: now())
            _ = try await store.updateRecord(handoffID) {
                $0.targetWorkspacePane = instance.workspacePane
                $0.targetAgentID = instance.agentID
                $0.targetProcessID = instance.processID
                $0.targetProcessRuntimeID = instance.processRuntimeID
                if !instance.conversationID.isEmpty {
                    $0.targetConversationID = instance.conversationID
                }
                $0.renderedPrompt = prepared.build.renderedPrompt
                $0.renderedSHA256 = prepared.build.renderedSHA256
                $0.knownItemKeys = Array(prepared.knownKeys.union(prepared.build.selectedItems.map(\.deduplicationKey))).sorted()
                $0.contextBudget = prepared.budget
                $0.messageID = message.id
                $0.stage = .submitting
                $0.errorMessage = nil
            }

            let outcome: AgentMessage?
            do {
                outcome = try await sendMessage(message) { [weak self] in
                    guard let self else { throw CancellationError() }
                    try await self.validateDelivery(record, instance: instance, expected: prepared)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, !stopped else { return }
                // Only treat as retryable `.awaitingDelivery` if we can prove the message
                // was never written to tmux (not inserted into AgentMessageStore or failed
                // pre-write with no native receipt). Any ambiguous post-write error MUST
                // settle as `.uncertain` (`canRetry = false`), never regressing `.accepted`.
                let saved = try? await lookupMessage(message.id)
                if let saved {
                    if saved.nativeEvent != nil || saved.status == .running || saved.status == .succeeded || saved.status == .failed {
                        try await applyMessageOutcome(saved, toHandoffID: handoffID)
                    } else {
                        let reason = saved.issue ?? error.localizedDescription
                        _ = try? await store.updateRecord(handoffID) {
                            guard $0.stage == .submitting else { return }
                            $0.stage = .uncertain
                            $0.errorMessage = reason
                        }
                    }
                } else if error is AgentWorkflowError || error is AgentWorkflowInputNotWritten || error is AgentForkError {
                    let reason = error.localizedDescription
                    _ = try? await store.updateRecord(handoffID) {
                        guard $0.stage == .submitting else { return }
                        $0.stage = .awaitingDelivery
                        $0.errorMessage = reason
                    }
                } else {
                    let reason = error.localizedDescription
                    _ = try? await store.updateRecord(handoffID) {
                        guard $0.stage == .submitting else { return }
                        $0.stage = .uncertain
                        $0.errorMessage = reason
                    }
                }
                return
            }

            if let outcome {
                if Task.isCancelled || stopped, outcome.nativeEvent == nil {
                    return
                }
                try await applyMessageOutcome(outcome, toHandoffID: handoffID)
            }
        } catch is CancellationError {
            // Shutdown or replacement task will reconcile state.
        } catch {
            logger.error("Handoff delivery error for \(handoffID): \(error)")
            _ = try? await store.updateRecord(handoffID) {
                if $0.stage == .launchingTarget || $0.stage == .targetReady {
                    $0.stage = .awaitingDelivery
                    $0.errorMessage = error.localizedDescription
                } else if $0.stage == .submitting {
                    $0.stage = .uncertain
                    $0.errorMessage = error.localizedDescription
                }
            }
        }
    }

    /// Synchronizes all `.submitting` and `.uncertain` handoffs against `AgentMessageStore` updates
    /// so late or post-restart native receipts cleanly promote `.uncertain` → `.accepted`.
    package func reconcileMessageStates() async {
        do {
            let pending = try await store.reconcilableMessageRecords()
            for record in pending {
                guard let messageID = record.messageID else { continue }
                guard let message = try await lookupMessage(messageID) else { continue }
                try await applyMessageOutcome(message, toHandoffID: record.id)
            }
        } catch {
            logger.error("Could not reconcile handoff message states: \(error)")
        }
    }

    private func applyMessageOutcome(_ message: AgentMessage, toHandoffID handoffID: UUID) async throws {
        // Native event presence proves the Agent accepted the handoff prompt into
        // its native conversation, even if the subsequent reply later fails.
        if let native = message.nativeEvent {
            _ = try await store.updateRecord(handoffID) {
                guard $0.stage == .submitting || $0.stage == .uncertain else { return }
                $0.stage = .accepted
                if !message.instance.conversationID.isEmpty {
                    $0.targetConversationID = message.instance.conversationID
                }
                if !native.nativeTurnID.isEmpty {
                    $0.targetDeliveryTurnID = native.nativeTurnID
                }
                $0.errorMessage = nil
            }
            return
        }

        switch message.status {
        case .running,
             .succeeded:
            _ = try await store.updateRecord(handoffID) {
                guard $0.stage == .submitting || $0.stage == .uncertain else { return }
                $0.stage = .accepted
                if !message.instance.conversationID.isEmpty {
                    $0.targetConversationID = message.instance.conversationID
                }
                $0.errorMessage = nil
            }
        case .failed:
            // Failed with `nativeEvent == nil` means `AgentWorkflowInputNotWritten` — safe to retry.
            _ = try await store.updateRecord(handoffID) {
                guard $0.stage == .submitting else { return }
                $0.stage = .awaitingDelivery
                $0.errorMessage = message.issue ?? "The target Agent input was not ready. Retry delivery once the prompt is idle."
            }
        case .uncertain,
             .cancelled:
            _ = try await store.updateRecord(handoffID) {
                guard $0.stage == .submitting else { return }
                $0.stage = .uncertain
                $0.errorMessage = message.issue ?? "The target Agent did not confirm the handoff message. Check its terminal before sending again."
            }
        case .pending,
             .writing,
             .awaitingAcceptance:
            break
        }
    }

    // MARK: - Authenticated Cold-Read (`handoff.read`)

    package static let allowedReadParamKeys: Set = [
        "handoffId",
        "itemId",
        "afterSequence",
        "offset",
        "limit",
        "maxChars",
    ]

    package func handleContextRead(_ request: JSONRPCRequest, peer: PluginIngressPeer?) async -> JSONRPCResponse {
        guard request.method == "handoff.read" else {
            return .methodNotFound(id: request.id, request.method)
        }
        guard Set(request.params.keys).isSubset(of: Self.allowedReadParamKeys) else {
            return .invalidParams(id: request.id, "Unsupported parameter in handoff.read. Target overrides are not allowed.")
        }
        guard let rawHandoffID = request.params["handoffId"]?.stringValue, let handoffID = UUID(uuidString: rawHandoffID) else {
            return .invalidParams(id: request.id, "Expected a valid handoffId UUID.")
        }

        let itemID: String?
        if let rawItem = request.params["itemId"] {
            guard
                let value = rawItem.stringValue, !value.isEmpty, value.utf8.count <= 256,
                !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return .invalidParams(id: request.id, "itemId must be a valid non-empty string.")
            }
            itemID = value
        } else {
            itemID = nil
        }

        let afterSequence: Int?
        if let rawAfter = request.params["afterSequence"] {
            guard let value = rawAfter.intValue, value >= 0 else {
                return .invalidParams(id: request.id, "afterSequence must be a non-negative integer.")
            }
            afterSequence = value
        } else {
            afterSequence = nil
        }

        let offset: Int?
        if let rawOffset = request.params["offset"] {
            guard let value = rawOffset.intValue, value >= 0 else {
                return .invalidParams(id: request.id, "offset must be a non-negative integer.")
            }
            offset = value
        } else {
            offset = nil
        }

        let limit: Int?
        if let rawLimit = request.params["limit"] {
            guard let value = rawLimit.intValue, value >= 1, value <= AgentHandoffStore.maxColdReadLimit else {
                return .invalidParams(id: request.id, "limit must be between 1 and \(AgentHandoffStore.maxColdReadLimit).")
            }
            limit = value
        } else {
            limit = nil
        }

        let maxChars: Int?
        if let rawMaxChars = request.params["maxChars"] {
            guard let value = rawMaxChars.intValue, value >= AgentHandoffStore.minColdReadMaxChars, value <= AgentHandoffStore.maxColdReadMaxChars else {
                return .invalidParams(id: request.id, "maxChars must be between \(AgentHandoffStore.minColdReadMaxChars) and \(AgentHandoffStore.maxColdReadMaxChars).")
            }
            maxChars = value
        } else {
            maxChars = nil
        }

        if itemID != nil, afterSequence != nil || limit != nil {
            return .invalidParams(id: request.id, "itemId cannot be combined with afterSequence or limit.")
        }

        guard let peer else {
            return denied(request.id, "Cannot verify the handoff context command's caller.")
        }

        do {
            guard let record = try await store.record(id: handoffID), record.isEligibleForColdRead else {
                return denied(request.id, "This caller is not authorized to read the requested handoff context.")
            }
            guard await authorizeReader(record, peer) else {
                return denied(request.id, "This caller is not authorized to read the requested handoff context.")
            }
            let payload = try await store.readContext(
                handoffID: handoffID,
                itemID: itemID,
                afterSequence: afterSequence,
                offset: offset,
                limit: limit,
                maxChars: maxChars
            )
            return JSONRPCResponse(id: request.id, result: payload)
        } catch let error as AgentHandoffReadError {
            return .notFound(id: request.id, error.localizedDescription)
        } catch {
            return .internalError(id: request.id, "Could not read handoff context: \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    private func exportAndVerify(
        inspection: SourceInspection,
        source: AgentForkSource,
        expectedWorkspacePane: WorkspacePaneIdentity?,
        requiresAvailability: Bool = true
    ) async throws -> AgentHandoffExport {
        let exported = try await inspection.exporter.exportHandoffHistory(
            sessionID: inspection.identity.source.sessionID,
            projectPath: inspection.identity.source.workingDirectory,
            invocation: inspection.invocation
        )
        // Re-verify source identity and idle state after reading transcript to defeat TOCTOU races.
        let postInspection = try await inspectSource(source, expectedWorkspacePane, inspection.identity.runtimeID)
        guard postInspection.identity.processID == inspection.identity.processID else {
            throw AgentForkError("The source Agent changed while exporting context. Reopen Fork and try again.")
        }
        if requiresAvailability, let reason = postInspection.unavailableReason {
            throw AgentForkError(reason)
        }
        return exported
    }

    private func buildTargetOptions(
        source: AgentForkSource,
        pluginInfos: [TargetPluginInfo]
    ) -> [AgentHandoffTargetOption] {
        let ordered = Self.supportedPluginOrder.compactMap { id in
            pluginInfos.first(where: { $0.pluginID == id })
        }
        return ordered.map { info in
            let isNativeFork = info.pluginID == source.pluginID && source.supportsFork
            let unavailableReason: String?
            if info.core == nil {
                unavailableReason = "Enable \(info.displayName) in Settings → Agents."
            } else if !isNativeFork, !(info.core is any AgentWorkflowProviding) {
                unavailableReason = "\(info.displayName) does not support automated handoff delivery."
            } else {
                unavailableReason = nil
            }
            return AgentHandoffTargetOption(
                pluginID: info.pluginID,
                displayName: info.displayName,
                isNativeFork: isNativeFork,
                providers: info.providers,
                defaultProviderID: info.defaultProviderID,
                unavailableReason: unavailableReason
            )
        }
    }

    private func normalizedContinuationPrompt(_ raw: String?) -> String {
        let cleaned = raw.map {
            AgentHandoffBuilder.sanitizeForTerminal($0).trimmingCharacters(in: .whitespacesAndNewlines)
        } ?? ""
        return cleaned.isEmpty ? AgentHandoffBuilder.defaultContinuationPrompt : cleaned
    }

    private func normalizedPinnedItemIDs(_ raw: [String]?) -> [String] {
        guard let raw else { return [] }
        var seen = Set<String>()
        return raw.filter { seen.insert($0).inserted }
    }

    private func denied(_ id: String, _ message: String) -> JSONRPCResponse {
        .init(id: id, error: .init(code: "handoff_denied", message: message))
    }

    private static func previewKind(_ kind: AgentHandoffItem.Kind) -> AgentHandoffPreviewItem.Kind {
        switch kind {
        case .userMessage: .userMessage
        case .assistantMessage: .assistantMessage
        case .commandExecution: .commandExecution
        case .fileChange: .fileChange
        case .proposedPlan: .proposedPlan
        case .summary: .summary
        case .error: .error
        case .interrupted: .interrupted
        }
    }

    private static func summarize(_ text: String) -> String {
        let singleLine = text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > maxPreviewSummaryChars else { return singleLine }
        return String(singleLine.prefix(maxPreviewSummaryChars - 1)) + "…"
    }
}
