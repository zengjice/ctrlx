import CtrlxNetworking
import SwiftUI

enum AgentForkDestination: Sendable, Equatable {
    case currentDirectory
    case otherDirectory(String)
    case worktree
}

@MainActor
public struct AgentForkConfiguration: Identifiable {
    public let id = UUID()
    let sources: [AgentForkSource]
    let directorySource: RoomDirectorySource?
    let hostSupportsHandoff: Bool
    let hostSupportsSameAgentContextFork: Bool
    let hostSupportsForkModelCustomization: Bool
    let hostForkModelCustomizationPluginIDs: Set<String>
    let prepare: @MainActor (AgentForkSource) async throws -> AgentForkPreparation
    let prepareHandoffPreview: (@MainActor (AgentForkSource) async throws -> AgentForkPreparation)?
    let prepareSourceModelCatalog: (@MainActor (AgentForkSource) async throws -> AgentForkPreparation)?
    let fork: @MainActor (ForkAgentSession) async throws -> Void

    public init(
        sources: [AgentForkSource],
        directorySource: RoomDirectorySource? = nil,
        hostSupportsHandoff: Bool = false,
        hostSupportsSameAgentContextFork: Bool = false,
        hostSupportsForkModelCustomization: Bool = false,
        hostForkModelCustomizationPluginIDs: Set<String>? = nil,
        prepare: @escaping @MainActor (AgentForkSource) async throws -> AgentForkPreparation,
        prepareHandoffPreview: (@MainActor (AgentForkSource) async throws -> AgentForkPreparation)? = nil,
        prepareSourceModelCatalog: (@MainActor (AgentForkSource) async throws -> AgentForkPreparation)? = nil,
        fork: @escaping @MainActor (ForkAgentSession) async throws -> Void
    ) {
        self.sources = sources
        self.directorySource = directorySource
        self.hostSupportsHandoff = hostSupportsHandoff
        self.hostSupportsSameAgentContextFork = hostSupportsSameAgentContextFork
        self.hostSupportsForkModelCustomization = hostSupportsForkModelCustomization
        self.hostForkModelCustomizationPluginIDs = hostForkModelCustomizationPluginIDs
            ?? (hostSupportsForkModelCustomization ? ["codex", "claude-code"] : [])
        self.prepare = prepare
        self.prepareHandoffPreview = prepareHandoffPreview
        self.prepareSourceModelCatalog = prepareSourceModelCatalog
        self.fork = fork
    }

    public func supportsForkModelCustomization(for pluginID: String) -> Bool {
        hostForkModelCustomizationPluginIDs.contains(pluginID)
    }

    public static func orderedSources(
        panes: [PaneState],
        focusedPaneID: String?,
        hostSupportsHandoff: Bool = false
    ) -> [AgentForkSource] {
        panes.sorted {
            let leftRank = $0.paneId == focusedPaneID ? 0 : ($0.isActive ? 1 : 2)
            let rightRank = $1.paneId == focusedPaneID ? 0 : ($1.isActive ? 1 : 2)
            return leftRank == rightRank ? $0.paneIndex < $1.paneIndex : leftRank < rightRank
        }.compactMap(AgentForkSource.init(pane:)).filter {
            $0.supportsForkOrHandoff(hostSupportsHandoff: hostSupportsHandoff)
        }
    }

    func defaultTargetPluginID(for source: AgentForkSource, preparation: AgentForkPreparation?) -> String {
        if source.supportsFork {
            return source.pluginID
        }
        if let targets = preparation?.handoffTargets {
            if let same = targets.first(where: { $0.pluginID == source.pluginID && $0.unavailableReason == nil }) {
                return same.pluginID
            }
            if let firstAvailable = targets.first(where: { $0.unavailableReason == nil }) {
                return firstAvailable.pluginID
            }
            if let first = targets.first {
                return first.pluginID
            }
        }
        return source.pluginID
    }

    func worktreeRequest(
        source: AgentForkSource, preparation: AgentForkPreparation?,
        destination: AgentForkDestination, name: String, allowUncommittedChanges: Bool
    ) throws -> ForkAgentSession.Worktree? {
        guard sources.contains(source) else { throw AgentForkError("Choose a source Agent from this window.") }
        guard destination == .worktree else { return nil }
        guard let preparation, preparation.source == source, let plan = preparation.worktree else {
            throw AgentForkError("Check the selected source before creating a worktree.")
        }
        return try plan.request(name: name, allowUncommittedChanges: allowUncommittedChanges)
    }

    func forkRequest(
        source: AgentForkSource,
        preparation: AgentForkPreparation?,
        destination: AgentForkDestination = .currentDirectory,
        name: String,
        allowUncommittedChanges: Bool,
        targetProviderID: String?,
        targetPluginID: String? = nil,
        useContextFork: Bool = false,
        continuationPrompt: String? = nil,
        pinnedItemIDs: [String] = [],
        returnToHandoffID: UUID? = nil,
        modelPolicy: AgentForkModelPolicy? = nil,
        modelSelection: AgentModelSelection? = nil,
        customEffort: String? = nil
    ) throws -> ForkAgentSession {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if useContextFork {
            guard
                hostSupportsHandoff, hostSupportsSameAgentContextFork,
                source.supportsHandoff, targetPluginID == source.pluginID, returnToHandoffID == nil else {
                throw AgentForkError("Context Fork for this Agent is unavailable on this Host.")
            }
        }
        let pluginSupportsModelCustomization = supportsForkModelCustomization(for: source.pluginID)
        let hasModelCustomization = modelPolicy != nil || modelSelection != nil || customEffort != nil
        if hasModelCustomization {
            guard pluginSupportsModelCustomization else {
                throw AgentForkError("Update this Host to customize Model and Reasoning Effort when Forking.")
            }
        }
        if let returnToHandoffID {
            guard
                hostSupportsHandoff, sources.contains(source), preparation?.source == source,
                let target = preparation?.handoffReturnTargets?.first(where: { $0.id == returnToHandoffID }),
                target.source.pluginID == targetPluginID else {
                throw AgentForkError("Choose a previous conversation offered by this Host.")
            }
            if let issue = target.unavailableReason {
                throw AgentForkError(issue)
            }
            if let issue = preparation?.handoffUnavailableReason {
                throw AgentForkError(issue)
            }
            let instruction = continuationPrompt?.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            let request = ForkAgentSession(
                source: source,
                targetPluginID: target.source.pluginID,
                continuationPrompt: instruction?.isEmpty == false ? instruction : nil,
                pinnedItemIDs: pinnedItemIDs.isEmpty ? nil : pinnedItemIDs,
                returnToHandoffID: returnToHandoffID
            )
            try request.validateName()
            return request
        }

        let worktree = try worktreeRequest(
            source: source, preparation: preparation, destination: destination, name: name, allowUncommittedChanges: allowUncommittedChanges
        )
        let targetDirectory: String?
        switch destination {
        case .currentDirectory,
             .worktree:
            targetDirectory = nil
        case let .otherDirectory(directory):
            guard directorySource != nil else {
                throw AgentForkError("Forking into another directory is unavailable on this Host.")
            }
            guard RoomDirectoryPath.isValid(directory) else {
                throw AgentForkError("Choose or enter an absolute Host directory or ~/… without control characters.")
            }
            targetDirectory = directory == source.workingDirectory ? nil : directory
        }

        let resolvedTargetPluginID = targetPluginID ?? source.pluginID
        let isCrossAgentHandoff = useContextFork || resolvedTargetPluginID != source.pluginID || !source.supportsFork

        if isCrossAgentHandoff {
            guard hostSupportsHandoff else {
                throw AgentForkError("Update this Host to hand off conversations across Agents.")
            }
            guard let preparation, preparation.source == source else {
                throw AgentForkError("Check the selected source before handing off context.")
            }
            if let unavailable = preparation.handoffUnavailableReason {
                throw AgentForkError(unavailable)
            }
            guard
                let targets = preparation.handoffTargets,
                let targetOption = targets.first(where: { $0.pluginID == resolvedTargetPluginID }) else {
                throw AgentForkError("Cross-Agent handoff targets are unavailable on this Host.")
            }
            if let reason = targetOption.unavailableReason {
                throw AgentForkError(reason)
            }
            let normalizedLineEndings = continuationPrompt?
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedPrompt = (normalizedLineEndings?.isEmpty == false) ? normalizedLineEndings : nil
            let request = ForkAgentSession(
                source: source,
                windowName: name,
                worktree: worktree,
                workingDirectory: targetDirectory,
                targetProviderID: targetProviderID,
                inheritsSourceConfiguration: nil,
                targetPluginID: resolvedTargetPluginID,
                useContextFork: useContextFork ? true : nil,
                continuationPrompt: normalizedPrompt,
                pinnedItemIDs: pinnedItemIDs.isEmpty ? nil : pinnedItemIDs
            )
            try request.validateName()
            return request
        }

        let sourceSettings = preparation?.source == source ? preparation?.sourceSettings : nil
        let overridesModelAwayFromSource = modelPolicy == .targetDefault
            || modelPolicy == .custom
            || modelSelection != nil
            || customEffort != nil
        let inheritsSource = (sourceSettings.map { $0.providerID == targetProviderID } ?? false) && !overridesModelAwayFromSource
        let effectiveModelPolicy: AgentForkModelPolicy? = inheritsSource ? nil : (pluginSupportsModelCustomization ? modelPolicy : nil)
        let effectiveModelSelection: AgentModelSelection? = inheritsSource ? nil : (pluginSupportsModelCustomization ? modelSelection : nil)
        let effectiveCustomEffort: String? = inheritsSource ? nil : (pluginSupportsModelCustomization ? customEffort : nil)
        let request = ForkAgentSession(
            source: source,
            windowName: name,
            worktree: worktree,
            workingDirectory: targetDirectory,
            targetProviderID: inheritsSource ? nil : targetProviderID,
            inheritsSourceConfiguration: inheritsSource ? true : nil,
            modelPolicy: effectiveModelPolicy,
            modelSelection: effectiveModelSelection,
            customEffort: effectiveCustomEffort
        )
        try request.validateName()
        return request
    }
}

@MainActor
public struct AgentForkButton: View {
    let sources: [AgentForkSource]
    let unavailableReason: String?
    let sourceUnavailableReason: String?
    let open: @MainActor () -> Void

    public init(
        sources: [AgentForkSource], unavailableReason: String?, sourceUnavailableReason: String? = nil,
        open: @escaping @MainActor () -> Void
    ) {
        self.sources = sources
        self.unavailableReason = unavailableReason
        self.sourceUnavailableReason = sourceUnavailableReason
        self.open = open
    }

    private var disabledReason: String? {
        unavailableReason ?? (sources.isEmpty ? sourceUnavailableReason ?? "Fork requires a recognized Agent with native session support." : nil)
    }

    #if os(macOS)
        public var contextMenuItem: ContextMenuItem {
            .button(
                title: disabledReason.map { "Fork — \($0)" } ?? "Fork",
                symbol: .arrowTriangleBranch, isEnabled: disabledReason == nil, action: open
            )
        }
    #endif

    public var body: some View {
        Button(action: open) {
            Label("Fork", symbol: .arrowTriangleBranch)
        }
        .disabled(disabledReason != nil)
        .help(disabledReason ?? "Fork or hand off this Agent into a new window.")
        .accessibilityHint(disabledReason ?? "Fork or hand off this Agent into a new window.")
        .accessibilityIdentifier("agentFork.open")
    }
}

@MainActor
public struct AgentForkPanel: View {
    let configuration: AgentForkConfiguration
    @Environment(\.dismiss) private var dismiss
    @State private var sourceID: String
    @State private var preparation: AgentForkPreparation?
    @State private var targetPluginID: String
    @State private var useContextFork = false
    @State private var returnToHandoffID: UUID?
    @State private var forkName = ""
    @State private var destination = AgentForkDestination.currentDirectory
    @State private var draftDirectory = ""
    @State private var targetProviderID: String?
    @State private var lastSeededTargetProvider: String??
    @State private var hasEditedTargetProvider = false
    @State private var modelPolicy: AgentForkModelPolicy = .inheritSource
    @State private var selectedCustomModelID = ""
    @State private var manualModelID = ""
    @State private var lastSeededCustomModel: (selected: String, manual: String)?
    @State private var hasEditedCustomModel = false
    @State private var customEffort = ""
    @State private var lastSeededCustomEffort: String?
    @State private var hasEditedCustomEffort = false
    @State private var continuationPrompt = ""
    @State private var pinnedItemIDs: Set<String> = []
    @State private var showsContextPreview = false
    @State private var acceptsCleanWorktree = false
    @State private var showsDirectoryBrowser = false
    @State private var includeHidden: Bool
    @State private var isCreatingDirectory = false
    @State private var isLoading = false
    @State private var isLoadingHandoffPreview = false
    @State private var loadedHandoffPreviewSourceID: String?
    @State private var handoffPreviewError: String?
    @State private var isLoadingModelCatalog = false
    @State private var loadedModelCatalogSourceID: String?
    @State private var isLaunching = false
    @State private var errorMessage: String?
    @State private var staleReturnTargetMessage: String?
    @State private var request: ForkAgentSession?

    public init(configuration: AgentForkConfiguration) {
        self.configuration = configuration
        let first = configuration.sources.first
        self._sourceID = State(initialValue: first?.paneID ?? "")
        self._targetPluginID = State(initialValue: first?.pluginID ?? "")
        self._includeHidden = State(initialValue: FileOpeningPreferences.currentShowHiddenFilesByDefault())
    }

    private var source: AgentForkSource? {
        configuration.sources.first { $0.paneID == sourceID }
    }

    private var handoffTargets: [AgentHandoffTargetOption] {
        guard configuration.hostSupportsHandoff, let preparation, preparation.source == source else { return [] }
        return preparation.handoffTargets ?? []
    }

    private var selectedTargetOption: AgentHandoffTargetOption? {
        handoffTargets.first { $0.pluginID == targetPluginID }
    }

    private var isCrossAgentHandoff: Bool {
        guard let source, configuration.hostSupportsHandoff else { return false }
        return useContextFork || returnToHandoffID != nil || targetPluginID != source.pluginID || !source.supportsFork
    }

    private var isPortableSameAgentFork: Bool {
        guard let source else { return false }
        return isCrossAgentHandoff && targetPluginID == source.pluginID
    }

    private var targetDisplayName: String {
        selectedTargetOption?.displayName ?? Self.displayName(for: targetPluginID)
    }

    private var title: String {
        if returnToHandoffID != nil {
            return "Continue with \(targetDisplayName)"
        }
        if isPortableSameAgentFork {
            switch destination {
            case .currentDirectory: return "Context Fork in Current Directory"
            case .otherDirectory: return "Context Fork in Other Directory"
            case .worktree: return "Context Fork in New Worktree"
            }
        }
        if isCrossAgentHandoff {
            switch destination {
            case .currentDirectory: return "Hand Off to \(targetDisplayName)"
            case .otherDirectory: return "Hand Off to \(targetDisplayName) in Other Directory"
            case .worktree: return "Hand Off to \(targetDisplayName) in New Worktree"
            }
        }
        switch destination {
        case .currentDirectory:
            return "Fork in Current Directory"
        case .otherDirectory:
            return "Fork in Other Directory"
        case .worktree:
            return "Fork in New Worktree"
        }
    }

    private var submitTitle: String {
        if request != nil {
            return "Retry Same Request"
        }
        if returnToHandoffID != nil {
            return "Continue"
        }
        if isPortableSameAgentFork {
            return "Context Fork"
        }
        return isCrossAgentHandoff ? "Hand Off" : "Fork"
    }

    private var needsDeferredHandoffPreview: Bool {
        guard
            isCrossAgentHandoff,
            !isLoading,
            let source,
            let preparation,
            preparation.source == source,
            preparation.handoffPreview == nil,
            preparation.handoffUnavailableReason == nil,
            loadedHandoffPreviewSourceID != source.paneID,
            handoffPreviewError == nil,
            configuration.prepareHandoffPreview != nil
        else { return false }
        return true
    }

    private var handoffPreviewTaskID: String {
        needsDeferredHandoffPreview ? "\(sourceID):handoff" : ""
    }

    private var needsDeferredSourceModelCatalog: Bool {
        guard
            !isLoading,
            let source,
            let preparation,
            preparation.source == source,
            configuration.supportsForkModelCustomization(for: source.pluginID),
            preparation.sourceSettings?.modelOptions == nil,
            loadedModelCatalogSourceID != source.paneID,
            configuration.prepareSourceModelCatalog != nil
        else { return false }
        return true
    }

    private var deferredModelCatalogTaskID: String {
        needsDeferredSourceModelCatalog ? "\(sourceID):models" : ""
    }

    private var canLaunch: Bool {
        guard let source, preparation?.source == source, !isLoading, !isLaunching, !isCreatingDirectory else { return false }
        if isCrossAgentHandoff, isLoadingHandoffPreview || needsDeferredHandoffPreview || handoffPreviewError != nil {
            return false
        }
        do {
            _ = try makeRequest()
            return true
        } catch { return false }
    }

    public var body: some View {
        let previewTaskID = handoffPreviewTaskID
        let catalogTaskID = deferredModelCatalogTaskID
        Group {
            #if os(iOS)
                ScrollView {
                    fields.padding(24)
                }
                .scrollDismissesKeyboard(.interactively)
                .safeAreaInset(edge: .bottom) {
                    actions.padding().background(.bar)
                }
            #else
                ScrollView {
                    fields
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .safeAreaInset(edge: .bottom) {
                    actions.padding(.top, 12).background(.background)
                }
                .padding(24).frame(width: 560)
            #endif
        }
        .interactiveDismissDisabled(isLaunching)
        .accessibilityIdentifier("agentFork.panel")
        .task(id: sourceID) {
            request = nil
            acceptsCleanWorktree = false
            destination = .currentDirectory
            draftDirectory = ""
            showsDirectoryBrowser = false
            isCreatingDirectory = false
            seedTargetProvider(nil, markEdited: false)
            modelPolicy = .inheritSource
            resetCustomModelState()
            useContextFork = false
            returnToHandoffID = nil
            continuationPrompt = ""
            pinnedItemIDs = []
            showsContextPreview = false
            preparation = nil
            errorMessage = nil
            staleReturnTargetMessage = nil
            isLoadingHandoffPreview = false
            loadedHandoffPreviewSourceID = nil
            handoffPreviewError = nil
            isLoadingModelCatalog = false
            loadedModelCatalogSourceID = nil
            guard let source else { return }
            targetPluginID = source.pluginID
            isLoading = true
            defer {
                if sourceID == source.paneID {
                    isLoading = false
                }
            }
            do {
                let prepared = try await configuration.prepare(source)
                try Task.checkCancellation()
                guard prepared.source == source else { throw AgentForkError("The source Agent changed. Reopen Fork for the current Agent.") }
                preparation = prepared
                let defaultTarget = configuration.defaultTargetPluginID(for: source, preparation: prepared)
                targetPluginID = defaultTarget
                applyDefaultProvider(for: defaultTarget, source: source, preparation: prepared)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
        .task(id: previewTaskID) {
            guard
                !previewTaskID.isEmpty,
                needsDeferredHandoffPreview,
                let source,
                let loadPreview = configuration.prepareHandoffPreview
            else { return }
            isLoadingHandoffPreview = true
            defer {
                if sourceID == source.paneID {
                    isLoadingHandoffPreview = false
                }
            }
            do {
                let full = try await loadPreview(source)
                try Task.checkCancellation()
                guard full.source == source else {
                    throw AgentForkError("The source Agent changed. Reopen Fork for the current Agent.")
                }
                if sourceID == source.paneID {
                    let merged = Self.mergingDeferredHandoffPreview(full, into: preparation)
                    preparation = merged
                    loadedHandoffPreviewSourceID = source.paneID
                    handoffPreviewError = nil
                    if let selectedReturnID = returnToHandoffID {
                        let stillOffered = (merged.handoffReturnTargets ?? []).contains {
                            $0.id == selectedReturnID && $0.source.pluginID == targetPluginID
                        }
                        if !stillOffered {
                            returnToHandoffID = nil
                            request = nil
                            let staysInCrossAgent = useContextFork || targetPluginID != source.pluginID || !source.supportsFork
                            if !staysInCrossAgent || merged.handoffUnavailableReason == nil {
                                staleReturnTargetMessage = merged.handoffUnavailableReason
                                    ?? "The previous conversation can no longer be continued from this session. Start a new conversation instead."
                            }
                        }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, sourceID == source.paneID else { return }
                handoffPreviewError = error.localizedDescription
            }
        }
        .task(id: catalogTaskID) {
            guard
                !catalogTaskID.isEmpty,
                needsDeferredSourceModelCatalog,
                let source,
                let loadCatalog = configuration.prepareSourceModelCatalog
            else { return }
            isLoadingModelCatalog = true
            defer {
                if sourceID == source.paneID {
                    isLoadingModelCatalog = false
                }
            }
            do {
                let refreshed = try await loadCatalog(source)
                try Task.checkCancellation()
                guard refreshed.source == source, sourceID == source.paneID else { return }
                let merged = Self.mergingDeferredSourceModelCatalog(refreshed, into: preparation)
                preparation = merged
                loadedModelCatalogSourceID = source.paneID
                // R04: Once a submission is in-flight or a pending retry `request`
                // exists, NEVER auto-mutate Custom model controls (which would clear
                // `request` and break Host `requestID` deduplication). When still
                // editing before launch, only re-seed if the user has not edited
                // Custom model controls; preserve manual edits and explicit clears.
                if modelPolicy == .custom, !isLaunching, request == nil {
                    reseedUneditedCustomDefaults()
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, sourceID == source.paneID else { return }
                loadedModelCatalogSourceID = source.paneID
            }
        }
        .onChange(of: targetPluginID) { _, next in
            request = nil
            useContextFork = false
            returnToHandoffID = nil
            handoffPreviewError = nil
            // Only clear errors and reapply provider defaults after preparation for the
            // active source has loaded, so programmatic resets during `sourceID` switches
            // never wipe an immediate preparation error.
            if !isLoading, let source, let preparation, preparation.source == source {
                errorMessage = nil
                staleReturnTargetMessage = nil
                applyDefaultProvider(for: next, source: source, preparation: preparation)
            }
        }
        .onChange(of: forkName) {
            if request != nil {
                errorMessage = nil
            }
            staleReturnTargetMessage = nil
            request = nil
        }
        .onChange(of: acceptsCleanWorktree) { request = nil }
        .onChange(of: destination) {
            errorMessage = nil
            staleReturnTargetMessage = nil
            request = nil
        }
        .onChange(of: targetProviderID) { _, next in
            if let seeded = lastSeededTargetProvider, seeded == next {
                lastSeededTargetProvider = nil
            } else {
                hasEditedTargetProvider = true
                lastSeededTargetProvider = nil
            }
            request = nil
            if !isLoading, supportsModelCustomization {
                applyDefaultModelPolicy(for: next)
            }
        }
        .onChange(of: modelPolicy) { _, next in
            request = nil
            if next == .custom {
                reseedUneditedCustomDefaults()
            }
        }
        .onChange(of: selectedCustomModelID) { _, next in
            if
                let seeded = lastSeededCustomModel,
                seeded.selected == next,
                seeded.manual == manualModelID {
                reconcileCustomEffort()
                return
            }
            hasEditedCustomModel = true
            lastSeededCustomModel = nil
            request = nil
            reconcileCustomEffort()
        }
        .onChange(of: manualModelID) { _, next in
            if
                let seeded = lastSeededCustomModel,
                seeded.selected == selectedCustomModelID,
                seeded.manual == next {
                return
            }
            hasEditedCustomModel = true
            lastSeededCustomModel = nil
            request = nil
        }
        .onChange(of: customEffort) { _, next in
            if let seeded = lastSeededCustomEffort, seeded == next {
                lastSeededCustomEffort = nil
                return
            }
            hasEditedCustomEffort = true
            lastSeededCustomEffort = nil
            request = nil
        }
        .onChange(of: continuationPrompt) { request = nil }
        .onChange(of: pinnedItemIDs) { request = nil }
        .onChange(of: returnToHandoffID) {
            request = nil
            errorMessage = nil
            destination = .currentDirectory
            if returnToHandoffID != nil {
                staleReturnTargetMessage = nil
                useContextFork = false
            } else if modelPolicy == .custom, !isCrossAgentHandoff {
                reseedUneditedCustomDefaults()
            }
        }
        .onChange(of: useContextFork) { _, next in
            request = nil
            errorMessage = nil
            staleReturnTargetMessage = nil
            handoffPreviewError = nil
            if let source, let preparation, preparation.source == source {
                // Only apply same-Agent Context Fork <-> Native Fork provider transitions;
                // cross-Agent `targetPluginID` changes already initialize the new target's
                // default provider and reset `useContextFork = false` as a side effect.
                guard targetPluginID == source.pluginID, source.supportsFork else { return }
                let resolution = Self.resolvedTargetProviderOnContextForkToggle(
                    currentTargetProviderID: targetProviderID,
                    useContextFork: next,
                    targetPluginID: targetPluginID,
                    source: source,
                    preparation: preparation,
                    hasEditedTargetProvider: hasEditedTargetProvider
                )
                seedTargetProvider(resolution.providerID, markEdited: resolution.preservesUserEdit)
                if !next {
                    applyDefaultModelPolicy(for: resolution.providerID, preparation: preparation)
                }
            }
        }
    }

    /// Merges on-demand Handoff preview data into an existing preparation without
    /// replacing user-reviewed Worktree (`expectedHead`), Provider, or Source
    /// Settings snapshots (R03).
    static func mergingDeferredHandoffPreview(
        _ full: AgentForkPreparation,
        into existing: AgentForkPreparation?
    ) -> AgentForkPreparation {
        guard let existing, existing.source == full.source else {
            return full
        }
        return AgentForkPreparation(
            source: existing.source,
            worktree: existing.worktree,
            worktreeUnavailableReason: existing.worktreeUnavailableReason,
            providers: existing.providers,
            sourceSettings: existing.sourceSettings,
            handoffTargets: full.handoffTargets ?? existing.handoffTargets,
            handoffPreview: full.handoffPreview,
            handoffUnavailableReason: full.handoffUnavailableReason,
            handoffReturnTargets: full.handoffReturnTargets,
            providerModelOptions: existing.providerModelOptions
        )
    }

    /// Merges background-warmed model catalog options into an open Fork panel's
    /// preparation without replacing user-reviewed Worktree (`expectedHead`),
    /// Provider, Handoff preview, or already-edited form fields (R04).
    static func mergingDeferredSourceModelCatalog(
        _ refreshed: AgentForkPreparation,
        into existing: AgentForkPreparation?
    ) -> AgentForkPreparation {
        guard let existing, existing.source == refreshed.source else {
            return refreshed
        }
        let mergedSourceSettings: AgentForkPreparation.SourceSettings?
        if let prev = existing.sourceSettings, let next = refreshed.sourceSettings {
            let preferRefreshedSelection = (prev.modelSelection == nil)
                || (prev.modelSource == .startup && next.modelSource == .live && next.modelSelection != nil)
            let mergedSelection = preferRefreshedSelection ? (next.modelSelection ?? prev.modelSelection) : prev.modelSelection
            let mergedSource = preferRefreshedSelection ? (next.modelSource ?? prev.modelSource) : prev.modelSource
            let mergedOptions = next.modelOptions ?? prev.modelOptions
            let mergedName: String? = if preferRefreshedSelection {
                next.modelName
                    ?? mergedSelection.flatMap { sel in mergedOptions?.first { $0.id == sel.model }?.name }
                    ?? prev.modelName
            } else {
                prev.modelName
                    ?? prev.modelSelection.flatMap { sel in mergedOptions?.first { $0.id == sel.model }?.name }
                    ?? next.modelName
            }
            mergedSourceSettings = AgentForkPreparation.SourceSettings(
                providerID: prev.providerID ?? next.providerID,
                modelSelection: mergedSelection,
                modelName: mergedName,
                modelSource: mergedSource,
                modelOptions: mergedOptions
            )
        } else {
            mergedSourceSettings = existing.sourceSettings ?? refreshed.sourceSettings
        }
        return AgentForkPreparation(
            source: existing.source,
            worktree: existing.worktree,
            worktreeUnavailableReason: existing.worktreeUnavailableReason,
            providers: existing.providers,
            sourceSettings: mergedSourceSettings,
            handoffTargets: existing.handoffTargets,
            handoffPreview: existing.handoffPreview,
            handoffUnavailableReason: existing.handoffUnavailableReason,
            handoffReturnTargets: existing.handoffReturnTargets,
            providerModelOptions: existing.providerModelOptions
        )
    }

    public static func fallbackProviderDisplayName(for providerID: String, pluginID: String?) -> String {
        if pluginID == "antigravity", providerID == "adc" {
            return "Application Default Credentials (ADC)"
        }
        return providerID
    }

    public static func cliConfigurationOptionLabel(
        providers: [AgentProviderOption],
        sourceSettings: AgentForkPreparation.SourceSettings?,
        selectedProviderID: String?,
        isCrossAgentHandoff: Bool,
        handoffDefaultProviderID: String? = nil
    ) -> String? {
        let hasOfficialBuiltIn = providers.contains { $0.kind == .officialSubscription }
        guard hasOfficialBuiltIn else {
            return sourceSettings != nil && sourceSettings?.providerID == nil && !isCrossAgentHandoff
                ? "Source CLI configuration"
                : "Current CLI configuration"
        }
        if isCrossAgentHandoff {
            let hasValidDefault = handoffDefaultProviderID.map { id in
                providers.contains { $0.id == id }
            } ?? false
            return (selectedProviderID == nil || !hasValidDefault) ? "Auto" : nil
        }
        if let sourceSettings {
            return (sourceSettings.providerID == nil || selectedProviderID == nil) ? "Source CLI configuration" : nil
        }
        return "Current CLI configuration"
    }

    static func resolvedInitialHandoffProviderID(for option: AgentHandoffTargetOption?) -> String? {
        guard let option else { return nil }
        if let defaultID = option.defaultProviderID,
           option.providers.contains(where: { $0.id == defaultID }) {
            return defaultID
        }
        return nil
    }

    struct ContextForkProviderResolution: Equatable {
        let providerID: String?
        let preservesUserEdit: Bool
    }

    static func resolvedTargetProviderOnContextForkToggle(
        currentTargetProviderID: String?,
        useContextFork: Bool,
        targetPluginID: String,
        source: AgentForkSource,
        preparation: AgentForkPreparation,
        hasEditedTargetProvider: Bool = true
    ) -> ContextForkProviderResolution {
        if useContextFork || targetPluginID != source.pluginID || !source.supportsFork {
            let option = preparation.handoffTargets?.first { $0.pluginID == targetPluginID }
            if
                hasEditedTargetProvider,
                let current = currentTargetProviderID,
                option?.providers.contains(where: { $0.id == current }) == true {
                return .init(providerID: current, preservesUserEdit: true)
            }
            return .init(providerID: resolvedInitialHandoffProviderID(for: option), preservesUserEdit: false)
        }
        if
            hasEditedTargetProvider,
            let current = currentTargetProviderID,
            preparation.providers?.contains(where: { $0.id == current }) == true {
            return .init(providerID: current, preservesUserEdit: true)
        }
        return .init(providerID: preparation.sourceSettings?.providerID, preservesUserEdit: false)
    }

    private func seedTargetProvider(_ value: String?, markEdited: Bool? = nil) {
        if let markEdited {
            hasEditedTargetProvider = markEdited
        }
        if targetProviderID != value {
            lastSeededTargetProvider = .some(value)
            targetProviderID = value
        } else {
            lastSeededTargetProvider = nil
        }
    }

    private func applyDefaultProvider(for pluginID: String, source: AgentForkSource, preparation: AgentForkPreparation) {
        let isHandoff = configuration.hostSupportsHandoff && (useContextFork || pluginID != source.pluginID || !source.supportsFork)
        if isHandoff {
            let option = preparation.handoffTargets?.first { $0.pluginID == pluginID }
            seedTargetProvider(Self.resolvedInitialHandoffProviderID(for: option), markEdited: false)
        } else {
            let sourceProviderID = preparation.sourceSettings?.providerID
            seedTargetProvider(sourceProviderID, markEdited: false)
            applyDefaultModelPolicy(for: sourceProviderID, preparation: preparation)
        }
    }

    private static let manualModelSentinel = "__ctrlx_manual_model__"

    private var supportsModelCustomization: Bool {
        guard !isCrossAgentHandoff, let source else { return false }
        return configuration.supportsForkModelCustomization(for: source.pluginID)
    }

    static func resolvedModelOptions(
        for targetProviderID: String?,
        preparation: AgentForkPreparation
    ) -> (options: [AgentModelOption], compatibleWithSourceCatalog: Bool) {
        if
            let targetProviderID,
            let catalog = preparation.providerModelOptions?[targetProviderID],
            !catalog.isEmpty {
            return (catalog, targetProviderID == preparation.sourceSettings?.providerID)
        }
        let targetKind = targetProviderID.flatMap { id in preparation.providers?.first { $0.id == id }?.kind }
        let sourceProviderID = preparation.sourceSettings?.providerID
        let sourceKind = sourceProviderID.flatMap { id in preparation.providers?.first { $0.id == id }?.kind }
        let compatibleWithSourceCatalog: Bool = if targetKind == .customAPI {
            targetProviderID == sourceProviderID
        } else {
            sourceKind != .customAPI
        }
        if compatibleWithSourceCatalog {
            return (preparation.sourceSettings?.modelOptions ?? [], true)
        }
        return ([], false)
    }

    private var resolvedModelCatalog: (options: [AgentModelOption], compatibleWithSourceCatalog: Bool) {
        guard let source, let preparation, preparation.source == source else { return ([], false) }
        return Self.resolvedModelOptions(for: targetProviderID, preparation: preparation)
    }

    private var availableModelOptions: [AgentModelOption] {
        resolvedModelCatalog.options
    }

    private var resolvedCustomModelID: String {
        if selectedCustomModelID == Self.manualModelSentinel || availableModelOptions.isEmpty {
            return manualModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return selectedCustomModelID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var availableEffortOptions: [String] {
        if let option = availableModelOptions.first(where: { $0.id == resolvedCustomModelID }), !option.efforts.isEmpty {
            return option.efforts
        }
        if source?.pluginID == "claude-code" {
            return ["low", "medium", "high", "xhigh", "max"]
        }
        if source?.pluginID == "antigravity" {
            return ["none", "low", "medium", "high", "xhigh", "max"]
        }
        return ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
    }

    static func defaultModelPolicy(
        for providerID: String?,
        preparation: AgentForkPreparation?
    ) -> AgentForkModelPolicy {
        let sourceProviderID = preparation?.sourceSettings?.providerID
        let isSameAsSourceProvider = providerID == sourceProviderID
        if isSameAsSourceProvider {
            return .inheritSource
        }
        let providerOption = preparation?.providers?.first { $0.id == providerID }
        if providerOption?.kind == .customAPI || providerID == nil {
            return .targetDefault
        }
        return .inheritSource
    }

    private func resetCustomModelState() {
        let clearingModel = !selectedCustomModelID.isEmpty || !manualModelID.isEmpty
        selectedCustomModelID = ""
        manualModelID = ""
        lastSeededCustomModel = clearingModel ? (selected: "", manual: "") : nil
        hasEditedCustomModel = false
        let clearingEffort = !customEffort.isEmpty
        customEffort = ""
        lastSeededCustomEffort = clearingEffort ? "" : nil
        hasEditedCustomEffort = false
    }

    private func applyDefaultModelPolicy(for providerID: String?, preparation explicitPreparation: AgentForkPreparation? = nil) {
        let activePrep = explicitPreparation ?? preparation
        modelPolicy = Self.defaultModelPolicy(for: providerID, preparation: activePrep)
        resetCustomModelState()
    }

    private func reseedUneditedCustomDefaults() {
        if !hasEditedCustomModel {
            let previousSelected = selectedCustomModelID
            let previousManual = manualModelID
            let previousEffort = customEffort
            selectedCustomModelID = ""
            manualModelID = ""
            if !hasEditedCustomEffort {
                customEffort = ""
            }
            seedCustomModelDefaultsIfNeeded()
            let modelChanged = selectedCustomModelID != previousSelected || manualModelID != previousManual
            lastSeededCustomModel = modelChanged ? (selected: selectedCustomModelID, manual: manualModelID) : nil
            if !hasEditedCustomEffort {
                lastSeededCustomEffort = (customEffort != previousEffort) ? customEffort : nil
            }
        }
        reconcileCustomEffort()
    }

    private func seedCustomModelDefaultsIfNeeded() {
        let current = preparation?.sourceSettings?.modelSelection
        let resolved = resolvedModelCatalog
        if selectedCustomModelID.isEmpty && manualModelID.isEmpty {
            if let sourceModel = current?.model, !sourceModel.isEmpty, resolved.compatibleWithSourceCatalog {
                if resolved.options.contains(where: { $0.id == sourceModel }) {
                    selectedCustomModelID = sourceModel
                    manualModelID = ""
                } else {
                    // Always select `manualModelSentinel` when seeding `manualModelID`
                    // (including cold catalog with empty options) so the manual field
                    // stays visible and `resolvedCustomModelID` stays valid once the
                    // deferred catalog arrives (R04).
                    selectedCustomModelID = Self.manualModelSentinel
                    manualModelID = sourceModel
                }
            } else if let first = resolved.options.first {
                selectedCustomModelID = first.id
                manualModelID = ""
            } else {
                selectedCustomModelID = Self.manualModelSentinel
                manualModelID = ""
            }
            lastSeededCustomModel = (selected: selectedCustomModelID, manual: manualModelID)
        }
        if !hasEditedCustomEffort, customEffort.isEmpty, resolved.compatibleWithSourceCatalog, let sourceEffort = current?.effort, !sourceEffort.isEmpty {
            if availableEffortOptions.contains(sourceEffort) {
                lastSeededCustomEffort = sourceEffort
                customEffort = sourceEffort
            }
        }
    }

    private func reconcileCustomEffort() {
        if !customEffort.isEmpty, !availableEffortOptions.contains(customEffort) {
            lastSeededCustomEffort = ""
            customEffort = ""
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(title).font(.headline)
            if configuration.sources.count > 1 {
                Picker("Source Agent", selection: $sourceID) {
                    ForEach(configuration.sources) { source in
                        Text("\(Self.displayName(for: source.pluginID)) · pane \(source.paneID)").tag(source.paneID)
                    }
                }
                .disabled(isLaunching)
                .accessibilityIdentifier("agentFork.source")
            }
            targetAgentFields
            returnConversationFields
            if let source {
                if returnToHandoffID == nil {
                    destinationFields(source)
                }
                modeDescription
            }
            if isCrossAgentHandoff {
                handoffFields
            }
            if returnToHandoffID == nil {
                providerFields
                VStack(alignment: .leading, spacing: 8) {
                    #if os(iOS)
                        Text(destination == .worktree ? "Window / Worktree Name" : "Window Name")
                            .font(.subheadline.weight(.semibold))
                    #endif
                    TextField("Name", text: $forkName, prompt: destination == .worktree ? Text("Branch name (required)") : Text("Window name (required)"))
                        .disabled(isLaunching)
                        .autocorrectionDisabled()
                    #if os(iOS)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                    #endif
                        .accessibilityLabel("Fork Name")
                        .accessibilityIdentifier("agentFork.name")
                    Text(destination == .worktree ? "Used for the window, branch and worktree directory." : "Used for the new window.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if destination == .worktree {
                worktreeFields
            }
            if isLoading || isLaunching {
                ProgressView(isLaunching ? (isCrossAgentHandoff ? "Starting Handoff…" : "Creating Fork…") : "Checking source…")
                    .controlSize(.small)
            }
            if let message = errorMessage ?? staleReturnTargetMessage {
                Text(message).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private var targetAgentFields: some View {
        if let source, !handoffTargets.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Picker("Target Agent", selection: $targetPluginID) {
                        ForEach(handoffTargets) { option in
                            Text(targetOptionLabel(option, source: source)).tag(option.pluginID)
                        }
                    }
                    .pickerStyle(.menu)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .disabled(isLaunching)
                    .accessibilityIdentifier("agentFork.targetAgent")
                    if
                        configuration.hostSupportsSameAgentContextFork, source.supportsHandoff,
                        targetPluginID == source.pluginID, returnToHandoffID == nil {
                        Toggle("Use Context Fork", isOn: $useContextFork)
                            .font(.caption)
                            .fixedSize()
                        #if os(macOS)
                            .toggleStyle(.checkbox)
                        #else
                            .toggleStyle(.switch)
                        #endif
                            .disabled(isLaunching)
                            .accessibilityIdentifier("agentFork.contextFork")
                    }
                }
                if let reason = selectedTargetOption?.unavailableReason {
                    Label(reason, symbol: .exclamationmarkTriangle)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    @ViewBuilder
    private var returnConversationFields: some View {
        let targets = preparation?.handoffReturnTargets?.filter { $0.source.pluginID == targetPluginID } ?? []
        if !targets.isEmpty {
            Picker("Conversation", selection: $returnToHandoffID) {
                Text("New conversation").tag(UUID?.none)
                ForEach(targets) { target in
                    Text("Previous conversation · pane \(target.source.paneID)" + (target.unavailableReason == nil ? "" : " (Unavailable)"))
                        .tag(Optional(target.id))
                }
            }
            .pickerStyle(.menu)
            .disabled(isLaunching)
            .accessibilityIdentifier("agentFork.returnConversation")
            if let target = targets.first(where: { $0.id == returnToHandoffID }), let issue = target.unavailableReason {
                Text(issue).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func targetOptionLabel(_ option: AgentHandoffTargetOption, source: AgentForkSource) -> String {
        if option.unavailableReason != nil {
            return "\(option.displayName) (Unavailable)"
        }
        if option.isNativeFork {
            return "\(option.displayName) (\(useContextFork ? "Context Fork" : "Native Fork"))"
        }
        if option.pluginID == source.pluginID {
            return "\(option.displayName) (Context Handoff)"
        }
        return option.displayName
    }

    @ViewBuilder
    private var modeDescription: some View {
        if returnToHandoffID != nil {
            Text("Continues the previous Agent in its existing tab. Only new history is sent; pinned items are included explicitly. Its directory, model and Provider stay in place.")
                .font(.callout)
        } else if isPortableSameAgentFork {
            Label(
                "Portable context handoff (not native /fork). Exports verified context into a fresh \(targetDisplayName) conversation and delivers it automatically while the original keeps running.",
                symbol: .infoCircle
            )
            .font(.callout)
            .foregroundStyle(.secondary)
        } else if isCrossAgentHandoff {
            Text("Exports verified context into a fresh \(targetDisplayName) conversation and delivers it automatically. The original Agent keeps running; credentials and permissions are not copied.")
                .font(.callout)
        } else {
            Text("Opens a new conversation with the saved history. The original Agent keeps running; no prompt is sent automatically.")
                .font(.callout)
        }
    }

    @ViewBuilder
    private var handoffFields: some View {
        if let preparation, preparation.source == source {
            if isLoadingHandoffPreview {
                ProgressView("Loading context preview…")
                    .controlSize(.small)
                    .accessibilityIdentifier("agentFork.handoffLoading")
            } else if let previewError = handoffPreviewError {
                HStack(alignment: .top, spacing: 8) {
                    Symbols.exclamationmarkTriangle.image
                        .foregroundStyle(.orange)
                    Text(previewError)
                        .font(.callout)
                        .foregroundStyle(.primary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityIdentifier("agentFork.handoffUnavailable")
            } else if let unavailable = preparation.handoffUnavailableReason {
                HStack(alignment: .top, spacing: 8) {
                    Symbols.exclamationmarkTriangle.image
                        .foregroundStyle(.orange)
                    Text(unavailable)
                        .font(.callout)
                        .foregroundStyle(.primary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityIdentifier("agentFork.handoffUnavailable")
            } else if let preview = preparation.handoffPreview {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Symbols.infoCircle.image
                            .foregroundStyle(.secondary)
                        Text(returnToHandoffID == nil ? handoffSummaryText(preview) : "Source history: \(preview.totalItemCount) items. The Host checks the previous conversation and its available context before sending the delta.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("agentFork.handoffSummary")

                    ForEach(preview.warnings, id: \.self) { warning in
                        Text(warning)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if !preview.recentItems.isEmpty {
                        DisclosureGroup(
                            pinnedItemIDs.isEmpty
                                ? "Preview & Pin Context Items (\(preview.recentItems.count))"
                                : "Preview & Pin Context Items (\(pinnedItemIDs.count) pinned)",
                            isExpanded: $showsContextPreview
                        ) {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(preview.recentItems) { item in
                                    previewItemRow(item)
                                }
                            }
                            .padding(.top, 6)
                        }
                        .font(.callout)
                        .disabled(isLaunching)
                        .accessibilityIdentifier("agentFork.handoffPreview")
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Continuation Instruction")
                            .font(.subheadline.weight(.semibold))
                        TextField(
                            "Continuation Instruction",
                            text: $continuationPrompt,
                            prompt: Text("Optional instruction for \(targetDisplayName)…"),
                            axis: .vertical
                        )
                        .lineLimit(2...5)
                        .textFieldStyle(.roundedBorder)
                        .disabled(isLaunching)
                        .accessibilityIdentifier("agentFork.continuationPrompt")
                        Text("Sent with the handed-off context. Leave blank for the default continuation instruction.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let promptIssue = continuationPromptIssue {
                            Text(promptIssue)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
        }
    }

    private func previewItemRow(_ item: AgentHandoffPreviewItem) -> some View {
        let isPinned = pinnedItemIDs.contains(item.id)
        return Button {
            if isPinned {
                pinnedItemIDs.remove(item.id)
            } else {
                pinnedItemIDs.insert(item.id)
            }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                (isPinned ? Symbols.checkmarkCircleFill.image : Symbols.circle.image)
                    .foregroundStyle(isPinned ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("#\(item.sequence) · \(Self.itemKindLabel(item.kind))")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        if isPinned {
                            Text("Pinned")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        } else if item.defaultSelected {
                            Text("Included")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(item.summary)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var continuationPromptIssue: String? {
        let normalized = continuationPrompt
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if normalized.utf8.count > 16_384 {
            return "Continuation instruction must be 16,384 UTF-8 bytes or fewer."
        }
        if !normalized.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t" }) {
            return "Continuation instruction contains unsupported control characters."
        }
        return nil
    }

    private func handoffSummaryText(_ preview: AgentHandoffPreview) -> String {
        let bytes = ByteCountFormatter.string(fromByteCount: Int64(preview.estimatedBytes), countStyle: .file)
        let budget = ByteCountFormatter.string(fromByteCount: Int64(preview.targetMaximumInputBytes), countStyle: .file)
        return "Context: \(preview.includedItemCount)/\(preview.totalItemCount) items · \(bytes) / \(budget)"
    }

    @ViewBuilder
    private func destinationFields(_ source: AgentForkSource) -> some View {
        let directory: String = if case let .otherDirectory(path) = destination {
            path
        } else {
            source.workingDirectory
        }
        Text(directory).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        if let directorySource = configuration.directorySource {
            DisclosureGroup("Choose Other Directory", isExpanded: $showsDirectoryBrowser) {
                if showsDirectoryBrowser {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("Directory on Host", text: $draftDirectory, prompt: Text(source.workingDirectory))
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                        #if os(iOS)
                            .textInputAutocapitalization(.never)
                        #endif
                            .disabled(isCreatingDirectory)
                            .accessibilityIdentifier("agentFork.directory")
                        RoomDirectoryBrowser(
                            path: Binding(get: { draftDirectory.isEmpty ? directory : draftDirectory }, set: { draftDirectory = $0 }),
                            source: directorySource,
                            includeHidden: $includeHidden,
                            isCreatingDirectory: $isCreatingDirectory
                        )
                        Button("Use This Directory") {
                            let path = draftDirectory.isEmpty ? directory : draftDirectory
                            destination = path == source.workingDirectory || path == source.workingDirectory + "/" ? .currentDirectory : .otherDirectory(path)
                            showsDirectoryBrowser = false
                        }
                        .disabled(isCreatingDirectory || !RoomDirectoryPath.isValid(draftDirectory.isEmpty ? directory : draftDirectory))
                        .accessibilityIdentifier("agentFork.confirmDirectory")
                    }
                    .padding(.top, 8)
                }
            }
            .disabled(isLaunching || isCreatingDirectory)
            .accessibilityIdentifier("agentFork.chooseDirectory")
        }
        if case .otherDirectory = destination {
            Button("Use Source Directory") {
                destination = .currentDirectory
                draftDirectory = ""
            }
            .disabled(isLaunching || isCreatingDirectory)
        }
        Toggle("In New Worktree", isOn: Binding(
            get: { destination == .worktree },
            set: { enabled in
                destination = enabled ? .worktree : .currentDirectory
                if enabled {
                    showsDirectoryBrowser = false
                    draftDirectory = ""
                }
            }
        ))
        .disabled(isLaunching || isCreatingDirectory)
        .accessibilityIdentifier("agentFork.worktree")
    }

    @ViewBuilder
    private var providerFields: some View {
        if let preparation, preparation.source == source {
            if isCrossAgentHandoff {
                let providers = selectedTargetOption?.providers ?? []
                if !providers.isEmpty {
                    let cliOptionLabel = Self.cliConfigurationOptionLabel(
                        providers: providers,
                        sourceSettings: nil,
                        selectedProviderID: targetProviderID,
                        isCrossAgentHandoff: true,
                        handoffDefaultProviderID: selectedTargetOption?.defaultProviderID
                    )
                    Picker("Target Provider", selection: $targetProviderID) {
                        if let cliOptionLabel, cliOptionLabel == "Auto" {
                            Text(cliOptionLabel).tag(String?.none)
                        }
                        ForEach(providers) { provider in
                            Text(AgentLaunchProviderPicker.menuLabel(for: provider)).tag(Optional(provider.id))
                        }
                        if let targetProviderID, !providers.contains(where: { $0.id == targetProviderID }) {
                            Text(Self.fallbackProviderDisplayName(for: targetProviderID, pluginID: targetPluginID)).tag(Optional(targetProviderID))
                        }
                        if let cliOptionLabel, cliOptionLabel != "Auto" {
                            Text(cliOptionLabel).tag(String?.none)
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(isLaunching)
                    .accessibilityIdentifier("agentFork.provider")
                }
            } else {
                let settings = preparation.sourceSettings
                let providers = preparation.providers ?? []
                if !providers.isEmpty {
                    let cliOptionLabel = Self.cliConfigurationOptionLabel(
                        providers: providers,
                        sourceSettings: settings,
                        selectedProviderID: targetProviderID,
                        isCrossAgentHandoff: false
                    )
                    Picker("Target Provider", selection: $targetProviderID) {
                        ForEach(providers) { provider in
                            Text(AgentLaunchProviderPicker.menuLabel(for: provider)).tag(Optional(provider.id))
                        }
                        if let providerID = settings?.providerID, !providers.contains(where: { $0.id == providerID }) {
                            Text(Self.fallbackProviderDisplayName(for: providerID, pluginID: source?.pluginID)).tag(Optional(providerID))
                        }
                        if let cliOptionLabel {
                            Text(cliOptionLabel).tag(String?.none)
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(isLaunching)
                    .accessibilityIdentifier("agentFork.provider")
                }
                if supportsModelCustomization {
                    Picker("Model Policy", selection: $modelPolicy) {
                        Text("Inherit Source").tag(AgentForkModelPolicy.inheritSource)
                        Text("Target Account Default").tag(AgentForkModelPolicy.targetDefault)
                        Text("Custom").tag(AgentForkModelPolicy.custom)
                    }
                    .pickerStyle(.menu)
                    .disabled(isLaunching)
                    .accessibilityIdentifier("agentFork.modelPolicy")

                    switch modelPolicy {
                    case .inheritSource:
                        if let selection = settings?.modelSelection {
                            let originSuffix = switch settings?.modelSource {
                            case .live: " (Live)"
                            case .startup: " (Startup)"
                            case nil: ""
                            }
                            LabeledContent("Model", value: (settings?.modelName ?? selection.model) + originSuffix)
                            LabeledContent("Reasoning Effort", value: selection.effort ?? "Model default")
                        } else if isLoadingModelCatalog && settings?.providerID != targetProviderID {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("Reading source model…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else if settings?.providerID != targetProviderID {
                            Text("Source model could not be determined. Choose Target Account Default or Custom to continue.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            LabeledContent("Model", value: "Source settings")
                            LabeledContent("Reasoning Effort", value: "Source settings")
                        }
                    case .targetDefault:
                        Text("Uses the target account or Provider's default model and reasoning effort.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    case .custom:
                        if !availableModelOptions.isEmpty {
                            Picker("Model", selection: $selectedCustomModelID) {
                                ForEach(availableModelOptions) { option in
                                    Text(option.name).tag(option.id)
                                }
                                Text("Custom model ID…").tag(Self.manualModelSentinel)
                            }
                            .pickerStyle(.menu)
                            .disabled(isLaunching)
                            .accessibilityIdentifier("agentFork.customModelPicker")
                        } else if isLoadingModelCatalog {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("Loading model list…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if selectedCustomModelID == Self.manualModelSentinel || availableModelOptions.isEmpty {
                            TextField("Model ID (e.g. gpt-5.4)", text: $manualModelID)
                                .textFieldStyle(.roundedBorder)
                                .disabled(isLaunching)
                                .accessibilityIdentifier("agentFork.customModelField")
                        }
                        Picker("Reasoning Effort", selection: $customEffort) {
                            Text("Model default").tag("")
                            ForEach(availableEffortOptions, id: \.self) { effort in
                                Text(effort).tag(effort)
                            }
                        }
                        .pickerStyle(.menu)
                        .disabled(isLaunching)
                        .accessibilityIdentifier("agentFork.customEffortPicker")
                    }
                } else if let settings, settings.providerID == targetProviderID {
                    LabeledContent("Model", value: settings.modelName ?? settings.modelSelection?.model ?? "Source settings")
                    LabeledContent("Reasoning Effort", value: settings.modelSelection?.effort ?? "Source settings")
                }
            }
        }
    }

    private var actions: some View {
        HStack {
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }.disabled(isLaunching)
            Button(submitTitle) { Task { await start() } }
                .buttonStyle(.borderedProminent).disabled(!canLaunch).keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("agentFork.create")
        }
    }

    @ViewBuilder
    private var worktreeFields: some View {
        if let worktree = preparation?.worktree {
            WorktreeReview(
                plan: worktree,
                name: forkName,
                allowUncommittedChanges: $acceptsCleanWorktree,
                acknowledgementIdentifier: "agentFork.allowUncommittedChanges"
            )
            .disabled(isLaunching)
        } else if let reason = preparation?.worktreeUnavailableReason {
            Text("New worktree is unavailable: \(reason)\nYou can still continue in an existing directory.").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func makeRequest() throws -> ForkAgentSession {
        guard let source else { throw AgentForkError("Choose a source Agent.") }
        let orderedPinned = (preparation?.handoffPreview?.recentItems ?? [])
            .map(\.id)
            .filter { pinnedItemIDs.contains($0) }
        let requestedPolicy: AgentForkModelPolicy?
        let requestedSelection: AgentModelSelection?
        if supportsModelCustomization {
            let sourceSettings = preparation?.source == source ? preparation?.sourceSettings : nil
            let sameProviderInherit = sourceSettings?.providerID == targetProviderID && modelPolicy == .inheritSource
            if sameProviderInherit {
                requestedPolicy = nil
                requestedSelection = nil
            } else {
                requestedPolicy = modelPolicy
                if modelPolicy == .custom {
                    let trimmedModel = resolvedCustomModelID
                    let trimmedEffort = customEffort.trimmingCharacters(in: .whitespacesAndNewlines)
                    requestedSelection = AgentModelSelection(
                        model: trimmedModel,
                        effort: trimmedEffort.isEmpty ? nil : trimmedEffort
                    )
                } else {
                    requestedSelection = nil
                }
            }
        } else {
            requestedPolicy = nil
            requestedSelection = nil
        }
        return try configuration.forkRequest(
            source: source,
            preparation: preparation,
            destination: destination,
            name: forkName,
            allowUncommittedChanges: acceptsCleanWorktree,
            targetProviderID: targetProviderID,
            targetPluginID: isCrossAgentHandoff ? targetPluginID : nil,
            useContextFork: useContextFork,
            continuationPrompt: isCrossAgentHandoff ? continuationPrompt : nil,
            pinnedItemIDs: isCrossAgentHandoff ? orderedPinned : [],
            returnToHandoffID: returnToHandoffID,
            modelPolicy: requestedPolicy,
            modelSelection: requestedSelection
        )
    }

    private func start() async {
        guard canLaunch else { return }
        isLaunching = true
        errorMessage = nil
        staleReturnTargetMessage = nil
        defer { isLaunching = false }
        do {
            let next = try request ?? makeRequest()
            request = next
            try await configuration.fork(next)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static func displayName(for pluginID: String) -> String {
        switch pluginID {
        case "codex": "Codex"
        case "traex": "Traex"
        case "claude-code": "Claude Code"
        case "antigravity": "Antigravity"
        case "pi": "Pi"
        case "opencode": "OpenCode"
        default: pluginID
        }
    }

    private static func itemKindLabel(_ kind: AgentHandoffPreviewItem.Kind) -> String {
        switch kind {
        case .userMessage: "User"
        case .assistantMessage: "Assistant"
        case .commandExecution: "Command"
        case .fileChange: "Files"
        case .proposedPlan: "Plan"
        case .summary: "Summary"
        case .error: "Error"
        case .interrupted: "Interrupted"
        }
    }
}
