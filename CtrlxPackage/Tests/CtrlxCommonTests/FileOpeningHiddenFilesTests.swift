#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import Dependencies
    import Foundation
    import SwiftUI
    import Testing
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @Suite(.serialized)
    @MainActor
    struct FileOpeningHiddenFilesTests {
        private func subtree(_ root: NSObject) -> [NSObject] {
            var queue: [NSObject] = [root]
            var seen: [ObjectIdentifier: Bool] = [:]
            var result: [NSObject] = []
            while !queue.isEmpty {
                let current = queue.removeFirst()
                let id = ObjectIdentifier(current)
                guard seen[id] == nil else { continue }
                seen[id] = true
                result.append(current)
                if let view = current as? NSView {
                    queue.append(contentsOf: view.subviews)
                }
                let selector = NSSelectorFromString("accessibilityChildren")
                if current.responds(to: selector), let children = current.perform(selector)?.takeUnretainedValue() as? [NSObject] {
                    queue.append(contentsOf: children)
                }
            }
            return result
        }

        private func nodes(_ root: NSView) -> [NSObject] {
            subtree(root)
        }

        private func attribute(_ name: String, _ object: NSObject) -> Any? {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue()
        }

        private func press(_ object: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard object.responds(to: selector), let method = object.method(for: selector) else { return false }
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
        }

        private func wait(_ description: String, timeout: Duration = .seconds(5), condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            Issue.record("Timed out waiting for: \(description)")
        }

        private func matchingNodes(id: String, label: String? = nil, in root: NSView) -> [NSObject] {
            nodes(root).filter {
                attribute("accessibilityIdentifier", $0) as? String == id
                    || (label != nil && attribute("accessibilityLabel", $0) as? String == label)
                    || (label != nil && attribute("accessibilityTitle", $0) as? String == label)
            }
        }

        private func findNode(id: String, label: String? = nil, in root: NSView) -> NSObject? {
            matchingNodes(id: id, label: label, in: root).first
        }

        private func toggleDisclosure(_ node: NSObject) -> Bool {
            if press(node) {
                return true
            }
            let current = (attribute("accessibilityValue", node) as? NSNumber)?.boolValue ?? false
            let setSelector = NSSelectorFromString("setAccessibilityValue:")
            if node.responds(to: setSelector) {
                _ = node.perform(setSelector, with: NSNumber(value: !current))
                let updated = (attribute("accessibilityValue", node) as? NSNumber)?.boolValue ?? current
                if updated != current {
                    return true
                }
            }
            return false
        }

        private func pressToggle(_ node: NSObject) -> Bool {
            if let switchControl = node as? NSSwitch {
                switchControl.performClick(nil)
                return true
            }
            let before = (attribute("accessibilityValue", node) as? NSNumber)?.boolValue
            if press(node) {
                return true
            }
            let after = (attribute("accessibilityValue", node) as? NSNumber)?.boolValue
            return before != nil && after != nil && before != after
        }

        private func pressInteractive(_ node: NSObject, role: String, attempted: inout Set<ObjectIdentifier>) -> Bool {
            guard attempted.insert(ObjectIdentifier(node)).inserted else { return false }
            if role == NSAccessibility.Role.disclosureTriangle.rawValue {
                return toggleDisclosure(node)
            }
            if role == NSAccessibility.Role.checkBox.rawValue || role == "AXSwitch" {
                return pressToggle(node)
            }
            if role == NSAccessibility.Role.button.rawValue {
                return press(node)
            }
            return false
        }

        /// Presses a matching node directly or, when SwiftUI attaches the identifier
        /// to an outer container (`DisclosureGroup` / grouped `Form` row), presses its
        /// interactive child (`AXDisclosureTriangle`, `AXCheckBox`, `AXSwitch`, or `AXButton`).
        private func pressControl(id: String, label: String? = nil, in root: NSView) -> Bool {
            let matches = matchingNodes(id: id, label: label, in: root)
            var attempted: Set<ObjectIdentifier> = []
            for match in matches {
                let role = attribute("accessibilityRole", match) as? String ?? ""
                if pressInteractive(match, role: role, attempted: &attempted) {
                    return true
                }
            }
            for match in matches {
                for descendant in subtree(match) where descendant !== match {
                    let role = attribute("accessibilityRole", descendant) as? String ?? ""
                    if pressInteractive(descendant, role: role, attempted: &attempted) {
                        return true
                    }
                }
            }
            // In macOS grouped Form, DisclosureGroup's AXDisclosureTriangle can sit as a
            // sibling of the identified label container inside its immediate AX parent.
            for match in matches {
                if let parent = attribute("accessibilityParent", match) as? NSObject {
                    for sibling in subtree(parent) where sibling !== match && sibling !== parent {
                        let role = attribute("accessibilityRole", sibling) as? String ?? ""
                        if
                            role == NSAccessibility.Role.disclosureTriangle.rawValue,
                            pressInteractive(sibling, role: role, attempted: &attempted) {
                            return true
                        }
                    }
                }
            }
            for match in matches where attempted.insert(ObjectIdentifier(match)).inserted && press(match) {
                return true
            }
            return false
        }

        private func isEnabled(_ object: NSObject) -> Bool {
            let selector = NSSelectorFromString("isAccessibilityEnabled")
            guard object.responds(to: selector), let method = object.method(for: selector) else { return false }
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
        }

        private func pressDisclosure(id: String, label: String? = nil, in root: NSView) -> Bool {
            let matches = matchingNodes(id: id, label: label, in: root)
            for match in matches where attribute("accessibilityRole", match) as? String == NSAccessibility.Role.disclosureTriangle.rawValue {
                if toggleDisclosure(match) {
                    return true
                }
            }
            for match in matches where attribute("accessibilityRole", match) as? String == NSAccessibility.Role.button.rawValue {
                if press(match) {
                    return true
                }
            }
            return pressControl(id: id, label: label, in: root)
        }

        private func isDisclosureExpanded(id: String, label: String? = nil, in root: NSView) -> Bool? {
            let matches = matchingNodes(id: id, label: label, in: root)
            for match in matches {
                let role = attribute("accessibilityRole", match) as? String
                if role == NSAccessibility.Role.disclosureTriangle.rawValue {
                    return (attribute("accessibilityValue", match) as? NSNumber)?.boolValue
                }
                if role == NSAccessibility.Role.button.rawValue, let value = attribute("accessibilityValue", match) as? String {
                    if value == "expanded" {
                        return true
                    }
                    if value == "collapsed" {
                        return false
                    }
                }
            }
            return nil
        }

        private func checkboxValue(id: String, label: String? = nil, in root: NSView) -> Bool? {
            for match in matchingNodes(id: id, label: label, in: root) {
                let role = attribute("accessibilityRole", match) as? String ?? ""
                if role == NSAccessibility.Role.checkBox.rawValue || role == "AXSwitch" {
                    return (attribute("accessibilityValue", match) as? NSNumber)?.boolValue
                }
            }
            return nil
        }

        private func describeNodes(matching id: String, label: String? = nil, in root: NSView) -> String {
            matchingNodes(id: id, label: label, in: root).map { node in
                let role = attribute("accessibilityRole", node) as? String ?? "?"
                let nid = attribute("accessibilityIdentifier", node) as? String ?? ""
                let title = attribute("accessibilityTitle", node) as? String ?? ""
                let lbl = attribute("accessibilityLabel", node) as? String ?? ""
                let val = attribute("accessibilityValue", node).map { "\($0)" } ?? ""
                let parentChildren = (attribute("accessibilityParent", node) as? NSObject).map { parent in
                    (attribute("accessibilityChildren", parent) as? [NSObject] ?? []).map {
                        "\(attribute("accessibilityRole", $0) as? String ?? "?"):\(attribute("accessibilityIdentifier", $0) as? String ?? ""):\(attribute("accessibilityTitle", $0) as? String ?? "")"
                    }.joined(separator: ",")
                } ?? ""
                return "[role=\(role) id=\(nid) title=\(title) label=\(lbl) val=\(val) siblings=(\(parentChildren))]"
            }.joined(separator: " | ")
        }

        @Test("FileOpeningPreferences and FileBrowserTab default to showing hidden files, honor Mac opt-out, and preserve snapshots")
        func fileBrowserTabDefaultAndSnapshotPreservation() {
            let preferences = PreferencesService.inMemory()
            withDependencies { $0[PreferencesService.self] = preferences } operation: {
                #expect(FileOpeningPreferences.showHiddenFilesByDefault(in: preferences))
                let defaultTab = FileBrowserTab(path: "/repo")
                #expect(defaultTab.includeHidden)

                let hostTab = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/repo"))
                #expect(hostTab.includeHidden)

                // Restoring a snapshot with includeHidden == false must not be overwritten by the true default.
                let hiddenFalseSnapshot = FileBrowserTab.Snapshot(
                    id: UUID(),
                    path: "/repo",
                    includeHidden: false,
                    expanded: [],
                    selectedFile: nil
                )
                #expect(!FileBrowserTab(snapshot: hiddenFalseSnapshot).includeHidden)

                // Turning the Mac setting off affects only newly created tabs, leaving existing tabs intact.
                preferences.setBool(value: false, forKey: FileOpeningPreferences.showHiddenFilesByDefaultKey)
                #expect(!FileOpeningPreferences.showHiddenFilesByDefault(in: preferences))
                #expect(defaultTab.includeHidden)

                let optedOutTab = FileBrowserTab(path: "/repo")
                #expect(!optedOutTab.includeHidden)
                let optedOutHostTab = FileBrowserTab(hostTab: .init(sessionName: "work", sourcePaneID: "%1", initialDirectory: "/repo"))
                #expect(!optedOutHostTab.includeHidden)

                // Restoring a snapshot with includeHidden == true preserves true even when default is false.
                let hiddenTrueSnapshot = FileBrowserTab.Snapshot(
                    id: UUID(),
                    path: "/repo",
                    includeHidden: true,
                    expanded: [],
                    selectedFile: nil
                )
                #expect(FileBrowserTab(snapshot: hiddenTrueSnapshot).includeHidden)
            }
        }

        @Test("NewAgentTabPanel directory browser honors Mac default, opt-out, and preserves temporary toggle across collapse/re-expand")
        func newAgentDirectoryBrowserDefaultOptOutAndCollapsePersistence() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            func runCase(settingValue: Bool?) async throws {
                let preferences = PreferencesService.inMemory()
                if let settingValue {
                    preferences.setBool(value: settingValue, forKey: FileOpeningPreferences.showHiddenFilesByDefaultKey)
                }
                let expectedInitial = settingValue ?? true
                var requests: [ListRoomDirectories] = []
                let source = RoomDirectorySource(id: "host-local") { request in
                    requests.append(request)
                    return RoomDirectoryListing(
                        directory: "/repo",
                        parentDirectory: "/",
                        isExactDirectory: true,
                        entries: [.init(name: ".git", path: "/repo/.git")],
                        isTruncated: false
                    )
                }
                let config = NewAgentTabConfiguration(
                    id: .init(hostID: nil, sessionName: "work"),
                    initialDirectory: "/repo",
                    agents: [.init(id: "codex", name: "Codex")],
                    directorySource: source,
                    unavailableReason: nil,
                    allowsDirectorySelection: true,
                    start: { _ in }
                )

                try await withDependencies { $0[PreferencesService.self] = preferences } operation: {
                    let window = NSWindow(
                        contentRect: .init(x: -10_000, y: -10_000, width: 520, height: 640),
                        styleMask: [.titled],
                        backing: .buffered,
                        defer: false
                    )
                    window.isReleasedWhenClosed = false
                    window.contentView = NSHostingView(
                        rootView: NewAgentTabPanel(configuration: config)
                            .transaction { $0.disablesAnimations = true }
                    )
                    window.orderBack(nil)
                    defer {
                        window.contentView = nil
                        window.close()
                    }
                    let root = try #require(window.contentView)

                    try await wait("Choose Directory disclosure rendered") {
                        findNode(id: "new-agent-choose-directory-codex", label: "Choose Directory…", in: root) != nil
                    }
                    #expect(pressControl(id: "new-agent-choose-directory-codex", label: "Choose Directory…", in: root))

                    try await wait("initial directory listing loaded") { !requests.isEmpty }
                    #expect(requests.last?.includeHidden == expectedInitial)

                    // Flip temporary toggle inside the browser, collapse disclosure, re-expand, and verify choice survives.
                    try await wait("hidden toggle rendered") {
                        findNode(id: "directory-browser-show-hidden", label: "Show hidden folders", in: root) != nil
                    }
                    #expect(
                        pressControl(id: "directory-browser-show-hidden", label: "Show hidden folders", in: root),
                        "show-hidden nodes: \(describeNodes(matching: "directory-browser-show-hidden", label: "Show hidden folders", in: root))"
                    )
                    try await wait("toggled directory listing loaded") {
                        requests.last?.includeHidden == !expectedInitial
                    }
                    let countAfterToggle = requests.count

                    // Collapse disclosure, then re-expand and trigger Refresh to verify the temporary choice survives.
                    #expect(pressControl(id: "new-agent-choose-directory-codex", label: "Choose Directory…", in: root))
                    try await wait("browser collapsed") {
                        isDisclosureExpanded(id: "new-agent-choose-directory-codex", label: "Choose Directory…", in: root) == false
                    }
                    #expect(pressControl(id: "new-agent-choose-directory-codex", label: "Choose Directory…", in: root))
                    try await wait("browser re-expanded with preserved toggle state") {
                        isDisclosureExpanded(id: "new-agent-choose-directory-codex", label: "Choose Directory…", in: root) == true
                            && checkboxValue(id: "directory-browser-show-hidden", label: "Show hidden folders", in: root) == !expectedInitial
                    }
                    if requests.count == countAfterToggle {
                        #expect(pressControl(id: "refresh-session-directories", label: "Refresh", in: root))
                    }
                    try await wait("re-expanded listing preserves temporary hidden toggle") {
                        requests.count > countAfterToggle
                    }
                    #expect(requests.last?.includeHidden == !expectedInitial)
                }
            }

            try await runCase(settingValue: nil)
            try await runCase(settingValue: false)
        }

        @Test("OrbiterBotManager Choose Directory respects default, does not mutate target while browsing, and commits only on confirmation")
        func orbiterBotManagerChooseDirectorySafetyAndPersistence() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let preferences = PreferencesService.inMemory()
            let hostID = UUID()
            var listRequests: [ListRoomDirectories] = []
            var savedBots: [OrbiterBot] = []

            let directorySource = RoomDirectorySource(id: "local") { request in
                listRequests.append(request)
                if request.path.hasPrefix("~/Projects") {
                    return RoomDirectoryListing(
                        directory: "/Users/alice/Projects",
                        parentDirectory: "/Users/alice",
                        isExactDirectory: true,
                        entries: [.init(name: ".worktrees", path: "/Users/alice/Projects/.worktrees")],
                        isTruncated: false
                    )
                }
                return RoomDirectoryListing(
                    directory: "/Users/alice",
                    parentDirectory: "/",
                    isExactDirectory: true,
                    entries: [.init(name: "Projects", path: "~/Projects")],
                    isTruncated: false
                )
            }

            let endpoint = OrbieChatEndpoint(
                id: "local",
                name: "This Mac",
                isLocal: true,
                connected: { true },
                supported: { true }
            ) { command in
                var response = OrbieChatResponse(hostID: hostID)
                switch command.operation {
                case .orbiterDirectory:
                    response.directory = OrbiterDirectory(
                        bots: [],
                        history: [],
                        vocabularyID: nil,
                        timeZoneID: "UTC",
                        engine: "codex",
                        providerID: nil,
                        nextOffset: nil,
                        availableEngines: [.init(id: "codex", name: "Codex", providers: [])]
                    )
                case let .saveBot(bot):
                    savedBots.append(bot)
                    response.createdConversationID = bot.conversationID
                default:
                    break
                }
                return response
            }

            try await withDependencies { $0[PreferencesService.self] = preferences } operation: {
                let window = NSWindow(
                    contentRect: .init(x: -10_000, y: -10_000, width: 540, height: 1_200),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(
                    rootView: OrbiterBotManager(
                        route: .init(.create),
                        hostID: hostID,
                        endpoint: endpoint,
                        directorySource: directorySource,
                        select: { _ in }
                    )
                    .transaction { $0.disablesAnimations = true }
                )
                window.orderBack(nil)
                defer {
                    window.contentView = nil
                    window.close()
                }
                let root = try #require(window.contentView)

                // Expand Advanced execution, then expand Choose Directory…
                try await wait("Advanced execution disclosure rendered") {
                    findNode(id: "orbiter-bot-advanced-execution", in: root) != nil
                }
                #expect(
                    pressDisclosure(id: "orbiter-bot-advanced-execution", in: root),
                    "advanced disclosure: \(describeNodes(matching: "orbiter-bot-advanced-execution", in: root))"
                )

                try await wait("Orbiter Choose Directory disclosure rendered") {
                    findNode(id: "orbiter-bot-choose-directory-toggle", label: "Choose Directory…", in: root) != nil
                }
                #expect(pressDisclosure(id: "orbiter-bot-choose-directory-toggle", label: "Choose Directory…", in: root))

                // 1. Default listing requests includeHidden == true.
                try await wait("initial orbiter directory listing loaded") { !listRequests.isEmpty }
                #expect(listRequests.last?.includeHidden == true)

                // 2. Navigating to a folder while browsing MUST NOT auto-change the Orbiter's target working directory.
                try await wait("Projects folder entry rendered") {
                    findNode(id: "session-directory-~/Projects", in: root) != nil
                }
                #expect(pressControl(id: "session-directory-~/Projects", in: root))
                try await wait("child listing rendered") {
                    listRequests.contains { $0.path == "~/Projects/" }
                }
                let workingDirField = try #require(nodes(root).first {
                    attribute("accessibilityIdentifier", $0) as? String == "orbiter-bot-working-directory"
                })
                #expect((attribute("accessibilityValue", workingDirField) as? String ?? "").isEmpty)

                // 3. Toggle hidden off, collapse & re-expand -> temporary toggle is preserved.
                try await wait("orbiter hidden toggle rendered") {
                    findNode(id: "directory-browser-show-hidden", label: "Show hidden folders", in: root) != nil
                }
                #expect(
                    pressControl(id: "directory-browser-show-hidden", label: "Show hidden folders", in: root),
                    "show-hidden nodes: \(describeNodes(matching: "directory-browser-show-hidden", label: "Show hidden folders", in: root))"
                )
                try await wait("orbiter hidden toggle flipped to false") {
                    listRequests.last?.includeHidden == false
                }
                let countBeforeCollapse = listRequests.count
                #expect(pressDisclosure(id: "orbiter-bot-choose-directory-toggle", label: "Choose Directory…", in: root))
                try await wait("orbiter browser collapsed") {
                    isDisclosureExpanded(id: "orbiter-bot-choose-directory-toggle", label: "Choose Directory…", in: root) == false
                }
                #expect(pressDisclosure(id: "orbiter-bot-choose-directory-toggle", label: "Choose Directory…", in: root))
                try await wait("orbiter browser re-expanded with preserved toggle state") {
                    isDisclosureExpanded(id: "orbiter-bot-choose-directory-toggle", label: "Choose Directory…", in: root) == true
                        && checkboxValue(id: "directory-browser-show-hidden", label: "Show hidden folders", in: root) == false
                }
                if listRequests.count == countBeforeCollapse {
                    #expect(pressControl(id: "refresh-session-directories", label: "Refresh", in: root))
                }
                try await wait("orbiter browser re-expanded listing preserves includeHidden == false") {
                    listRequests.count > countBeforeCollapse
                }
                #expect(listRequests.last?.includeHidden == false)

                // 4. Confirming "Use This Directory" explicitly writes the chosen directory into bot.directory.
                try await wait("Use This Directory button rendered") {
                    findNode(id: "orbiter-bot-confirm-directory", label: "Use This Directory", in: root) != nil
                }
                #expect(pressControl(id: "orbiter-bot-confirm-directory", label: "Use This Directory", in: root))
                try await wait("working directory updated after explicit confirmation") {
                    (attribute("accessibilityValue", workingDirField) as? String) == "~/Projects/"
                }
            }
        }

        @Test("AgentForkPanel honors Mac showHiddenFilesByDefault opt-out and preserves temporary hidden toggle across collapse/re-expand")
        func agentForkDirectoryBrowserOptOutAndCollapsePersistence() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let preferences = PreferencesService.inMemory()
            preferences.setBool(value: false, forKey: FileOpeningPreferences.showHiddenFilesByDefaultKey)
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%9", sessionName: "fixture", currentPath: "/repo",
                agentSession: .init(paneId: "%9", pluginID: "codex"), claudeSessionID: UUID().uuidString
            )))
            let preparation = AgentForkPreparation(
                source: source,
                worktree: nil,
                handoffTargets: [.init(pluginID: "codex", displayName: "Codex", isNativeFork: true)]
            )
            var requests: [ListRoomDirectories] = []
            let directorySource = RoomDirectorySource(id: "host") { request in
                requests.append(request)
                return RoomDirectoryListing(
                    directory: "/repo",
                    parentDirectory: "/",
                    isExactDirectory: true,
                    entries: [.init(name: ".worktrees", path: "/repo/.worktrees")]
                )
            }
            var prepared = false
            let configuration = AgentForkConfiguration(
                sources: [source],
                directorySource: directorySource,
                hostSupportsHandoff: true,
                hostSupportsSameAgentContextFork: true,
                prepare: { _ in
                    prepared = true
                    return preparation
                },
                fork: { _ in }
            )

            try await withDependencies { $0[PreferencesService.self] = preferences } operation: {
                let window = NSWindow(
                    contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 1_200),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(
                    rootView: AgentForkPanel(configuration: configuration)
                        .environment(\.scenePhase, .active)
                        .transaction { $0.disablesAnimations = true }
                )
                window.orderBack(nil)
                defer {
                    window.contentView = nil
                    window.close()
                }
                let root = try #require(window.contentView)

                // Wait for AgentForkPanel's initial `.task(id: sourceID)` preparation to complete
                // (that task resets `showsDirectoryBrowser = false` when it starts).
                try await wait("AgentForkPanel preparation loaded") { prepared }
                try await Task.sleep(for: .milliseconds(50))
                try await wait("AgentFork Choose Other Directory disclosure rendered") {
                    findNode(id: "agentFork.chooseDirectory", label: "Choose Other Directory", in: root) != nil
                }
                #expect(pressDisclosure(id: "agentFork.chooseDirectory", label: "Choose Other Directory", in: root))
                try await wait("initial fork listing loaded with Mac opt-out false") { !requests.isEmpty }
                #expect(requests.last?.includeHidden == false)

                try await wait("fork hidden toggle rendered") {
                    findNode(id: "directory-browser-show-hidden", label: "Show hidden folders", in: root) != nil
                }
                #expect(
                    pressControl(id: "directory-browser-show-hidden", label: "Show hidden folders", in: root),
                    "show-hidden nodes: \(describeNodes(matching: "directory-browser-show-hidden", label: "Show hidden folders", in: root))"
                )
                try await wait("fork hidden toggle flipped to true") { requests.last?.includeHidden == true }
                let countAfterToggle = requests.count

                // Collapse and re-expand -> temporary toggle true survives across collapse/re-expand.
                #expect(pressDisclosure(id: "agentFork.chooseDirectory", label: "Choose Other Directory", in: root))
                try await wait("fork browser collapsed") {
                    isDisclosureExpanded(id: "agentFork.chooseDirectory", label: "Choose Other Directory", in: root) == false
                }
                #expect(pressDisclosure(id: "agentFork.chooseDirectory", label: "Choose Other Directory", in: root))
                try await wait("fork browser re-expanded with preserved toggle state") {
                    isDisclosureExpanded(id: "agentFork.chooseDirectory", label: "Choose Other Directory", in: root) == true
                        && checkboxValue(id: "directory-browser-show-hidden", label: "Show hidden folders", in: root) == true
                }
                if requests.count == countAfterToggle {
                    #expect(pressControl(id: "refresh-session-directories", label: "Refresh", in: root))
                }
                try await wait("fork browser re-expanded preserving true") { requests.count > countAfterToggle }
                #expect(requests.last?.includeHidden == true)
            }
        }
    }
#endif
