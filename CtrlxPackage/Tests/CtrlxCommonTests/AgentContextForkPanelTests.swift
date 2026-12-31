#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import SwiftUI
    import Testing
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor
    @Suite(.serialized)
    struct AgentContextForkPanelTests {
        @Test("Context Fork is opt-in beside the Agent picker and submits through the shared panel", arguments: [false, true])
        func contextForkControl(supported: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%1", sessionName: "fixture", currentPath: "/repo",
                agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: UUID().uuidString
            )))
            let preparation = AgentForkPreparation(
                source: source, worktree: nil,
                handoffTargets: [.init(pluginID: "codex", displayName: "Codex", isNativeFork: true)],
                handoffPreview: .init(sourcePluginID: "codex", sourceDisplayName: "Codex", totalItemCount: 1, includedItemCount: 1, omittedItemCount: 0, estimatedBytes: 128, targetMaximumInputBytes: 65_536, truncated: false)
            )
            var submitted: ForkAgentSession?
            let configuration = AgentForkConfiguration(
                sources: [source], hostSupportsHandoff: true, hostSupportsSameAgentContextFork: supported,
                prepare: { _ in preparation }, fork: { submitted = $0 }
            )
            let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            try await wait("native mode") { values(host).contains("Codex (Native Fork)") }
            let toggle = nodes(host).first { attribute("accessibilityLabel", $0) as? String == "Use Context Fork" }
            #expect((toggle != nil) == supported)
            guard supported else { return }
            let control = try #require(toggle)
            #expect((attribute("accessibilityValue", control) as? NSNumber)?.boolValue == false)
            let picker = try #require(nodes(host).first { attribute("accessibilityValue", $0) as? String == "Codex (Native Fork)" })
            let pickerFrame = try #require(picker as? NSAccessibilityElementProtocol).accessibilityFrame()
            let toggleFrame = try #require(control as? NSAccessibilityElementProtocol).accessibilityFrame()
            #expect(toggleFrame.minX >= pickerFrame.maxX)
            #expect(abs(toggleFrame.midY - pickerFrame.midY) < 12)
            #expect(action("accessibilityPerformPress", on: control))
            try await wait("context fields") { values(host).contains("Codex (Context Fork)") && values(host).contains("Continuation Instruction") }
            // Switching back restores the native path; enabling again retains an explicit intent.
            #expect(action("accessibilityPerformPress", on: control))
            try await wait("native mode") { values(host).contains("Codex (Native Fork)") }
            #expect(action("accessibilityPerformPress", on: control))
            try await wait("context mode") { values(host).contains("Codex (Context Fork)") }
            let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
            name.stringValue = "context-copy"
            name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
            try await wait("enabled submit") {
                nodes(host).contains { attribute("accessibilityLabel", $0) as? String == "Context Fork" && action("isAccessibilityEnabled", on: $0) }
            }
            let create = try #require(nodes(host).first { attribute("accessibilityLabel", $0) as? String == "Context Fork" })
            #expect(action("accessibilityPerformPress", on: create))
            try await wait("submitted") { submitted != nil }
            #expect(submitted?.useContextFork == true && submitted?.targetPluginID == "codex")
        }

        @Test("D04: AgentForkPanel gates Model Policy controls behind hostSupportsForkModelCustomization", arguments: [false, true])
        func modelPolicyControlVisibility(supported: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%2", sessionName: "fixture", currentPath: "/repo",
                agentSession: .init(paneId: "%2", pluginID: "codex"), claudeSessionID: UUID().uuidString
            )))
            let preparation = AgentForkPreparation(
                source: source,
                worktree: nil,
                providers: [
                    .init(id: "openai", name: "OpenAI", kind: .officialSubscription),
                    .init(id: "openai:c1", name: "OpenAI · Work", kind: .officialSubscription),
                ],
                sourceSettings: .init(
                    providerID: "openai",
                    modelSelection: .init(model: "gpt-5.4", effort: "high"),
                    modelName: "GPT-5.4",
                    modelSource: .startup,
                    modelOptions: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["low", "high"], defaultEffort: "high")]
                )
            )
            let configuration = AgentForkConfiguration(
                sources: [source],
                hostSupportsForkModelCustomization: supported,
                prepare: { _ in preparation },
                fork: { _ in }
            )
            let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            try await wait("loaded") {
                values(host).contains(where: { $0.contains("GPT-5.4") })
            }
            let allValues = values(host)
            let hasStartupLabel = allValues.contains(where: { $0.contains("GPT-5.4 (Startup)") })
            #expect(hasStartupLabel == supported)
        }

        @Test("R10: AgentForkPanel displays target custom API Provider model catalog instead of source model catalog")
        func customProviderUsesTargetModelCatalog() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%3", sessionName: "fixture", currentPath: "/repo",
                agentSession: .init(paneId: "%3", pluginID: "codex"), claudeSessionID: UUID().uuidString
            )))
            let preparation = AgentForkPreparation(
                source: source,
                worktree: nil,
                providers: [
                    .init(id: "openai", name: "OpenAI", kind: .officialSubscription),
                    .init(id: "deepseek", name: "DeepSeek", kind: .customAPI),
                ],
                sourceSettings: .init(
                    providerID: "deepseek",
                    modelSelection: nil,
                    modelName: nil,
                    modelSource: nil,
                    modelOptions: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["low", "high"], defaultEffort: "high")]
                ),
                providerModelOptions: [
                    "deepseek": [
                        .init(id: "deepseek-chat", name: "DeepSeek Chat", efforts: ["low", "medium"], defaultEffort: "medium"),
                        .init(id: "deepseek-reasoner", name: "DeepSeek Reasoner", efforts: ["high"], defaultEffort: "high"),
                    ],
                ]
            )
            var submitted: ForkAgentSession?
            let configuration = AgentForkConfiguration(
                sources: [source],
                hostSupportsForkModelCustomization: true,
                prepare: { _ in preparation },
                fork: { submitted = $0 }
            )
            let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            try await wait("loaded") {
                values(host).contains("DeepSeek") && values(host).contains("Inherit Source")
            }
            @MainActor
            final class MenuItemSelector: NSObject {
                var targetTitle: String
                var selected = false
                init(_ targetTitle: String) {
                    self.targetTitle = targetTitle
                }

                @objc
                func opened(_ notification: Notification) {
                    guard let menu = notification.object as? NSMenu else { return }
                    if let index = menu.items.firstIndex(where: { $0.title == targetTitle }) {
                        selected = true
                        menu.performActionForItem(at: index)
                    }
                    menu.cancelTrackingWithoutAnimation()
                }
            }
            let selector = MenuItemSelector("Custom")
            NotificationCenter.default.addObserver(
                selector,
                selector: #selector(MenuItemSelector.opened(_:)),
                name: NSMenu.didBeginTrackingNotification,
                object: nil
            )
            defer { NotificationCenter.default.removeObserver(selector) }
            let candidate = nodes(host).first {
                attribute("accessibilityValue", $0) as? String == "Inherit Source"
                    && ($0.responds(to: NSSelectorFromString("accessibilityPerformPress"))
                        || $0.responds(to: NSSelectorFromString("accessibilityPerformShowMenu")))
            }
            let policyControl = try #require(candidate)
            _ = action("accessibilityPerformPress", on: policyControl)
            if !selector.selected {
                _ = action("accessibilityPerformShowMenu", on: policyControl)
            }
            try await Task.sleep(for: .milliseconds(50))
            #expect(selector.selected)

            // Verify DeepSeek's target catalog replaces sourceSettings.modelOptions (GPT-5.4) and submits cleanly.
            try await wait("target custom catalog rendered") {
                values(host).contains("DeepSeek Chat")
            }
            #expect(values(host).contains("DeepSeek Chat"))
            #expect(!values(host).contains("GPT-5.4"))

            let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
            name.stringValue = "deepseek-fork"
            name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
            try await wait("enabled fork") {
                nodes(host).contains {
                    (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork")
                        && action("isAccessibilityEnabled", on: $0)
                }
            }
            let create = try #require(nodes(host).first {
                attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                    || attribute("accessibilityLabel", $0) as? String == "Fork"
            })
            #expect(action("accessibilityPerformPress", on: create))
            try await wait("submitted") { submitted != nil }
            #expect(submitted?.targetProviderID == "deepseek")
            #expect(submitted?.modelPolicy == .custom)
            #expect(submitted?.modelSelection?.model == "deepseek-chat")
            #expect(submitted?.modelSelection?.effort == nil)
        }

        @Test("R10: resolvedModelOptions isolates incompatible provider catalogs across official and custom API targets")
        func resolvedModelOptionsAcrossProviderKinds() throws {
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%4", sessionName: "fixture", currentPath: "/repo",
                agentSession: .init(paneId: "%4", pluginID: "codex"), claudeSessionID: UUID().uuidString
            )))
            let officialModels = [AgentModelOption(id: "gpt-5.4", name: "GPT-5.4", efforts: ["low", "high"], defaultEffort: "high")]
            let deepseekModels = [AgentModelOption(id: "deepseek-chat", name: "DeepSeek Chat", efforts: ["low", "medium"], defaultEffort: "medium")]
            let providers: [AgentProviderOption] = [
                .init(id: "openai", name: "OpenAI", kind: .officialSubscription),
                .init(id: "openai:c2", name: "OpenAI · Work", kind: .officialSubscription),
                .init(id: "deepseek", name: "DeepSeek", kind: .customAPI),
                .init(id: "bare-proxy", name: "Bare Proxy", kind: .customAPI),
            ]
            let fromOfficial = AgentForkPreparation(
                source: source,
                worktree: nil,
                providers: providers,
                sourceSettings: .init(providerID: "openai", modelSelection: .init(model: "gpt-5.4", effort: "high"), modelOptions: officialModels),
                providerModelOptions: ["deepseek": deepseekModels]
            )
            // Official -> Official reuses live official catalog.
            let officialToOfficial = AgentForkPanel.resolvedModelOptions(for: "openai:c2", preparation: fromOfficial)
            #expect(officialToOfficial.options.map(\.id) == ["gpt-5.4"])
            #expect(officialToOfficial.compatibleWithSourceCatalog)
            // Official -> Custom API with configured catalog uses target catalog.
            let officialToDeepseek = AgentForkPanel.resolvedModelOptions(for: "deepseek", preparation: fromOfficial)
            #expect(officialToDeepseek.options.map(\.id) == ["deepseek-chat"])
            #expect(!officialToDeepseek.compatibleWithSourceCatalog)
            // Official -> Custom API without configured catalog avoids leaking OpenAI models.
            let officialToBareProxy = AgentForkPanel.resolvedModelOptions(for: "bare-proxy", preparation: fromOfficial)
            #expect(officialToBareProxy.options.isEmpty)
            #expect(!officialToBareProxy.compatibleWithSourceCatalog)

            // Custom API -> Official avoids leaking custom API models into official picker.
            let fromCustom = AgentForkPreparation(
                source: source,
                worktree: nil,
                providers: providers,
                sourceSettings: .init(providerID: "deepseek", modelSelection: .init(model: "deepseek-chat", effort: "medium"), modelOptions: deepseekModels),
                providerModelOptions: ["deepseek": deepseekModels]
            )
            let customToOfficial = AgentForkPanel.resolvedModelOptions(for: "openai:c2", preparation: fromCustom)
            #expect(customToOfficial.options.isEmpty)
            #expect(!customToOfficial.compatibleWithSourceCatalog)

            // R03 + R16: defaultModelPolicy keeps Inherit Source when staying on source Provider
            // (including custom API sessions!), and defaults to Target Account Default when switching
            // to a different custom API Provider or explicit Current CLI configuration (nil).
            #expect(AgentForkPanel.defaultModelPolicy(for: "deepseek", preparation: fromCustom) == .inheritSource)
            #expect(AgentForkPanel.defaultModelPolicy(for: "bare-proxy", preparation: fromCustom) == .targetDefault)
            #expect(AgentForkPanel.defaultModelPolicy(for: nil, preparation: fromCustom) == .targetDefault)
            #expect(AgentForkPanel.defaultModelPolicy(for: "openai:c2", preparation: fromCustom) == .inheritSource)
            #expect(AgentForkPanel.defaultModelPolicy(for: "openai", preparation: fromOfficial) == .inheritSource)
            #expect(AgentForkPanel.defaultModelPolicy(for: "openai:c2", preparation: fromOfficial) == .inheritSource)
            #expect(AgentForkPanel.defaultModelPolicy(for: "deepseek", preparation: fromOfficial) == .targetDefault)
            #expect(AgentForkPanel.defaultModelPolicy(for: nil, preparation: fromOfficial) == .targetDefault)
        }

        @Test("R16: Unchanged menu Fork from a custom API Provider preserves source inheritance")
        func unchangedCustomAPIProviderPreservesSourceInheritance() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%5", sessionName: "fixture", currentPath: "/repo",
                agentSession: .init(paneId: "%5", pluginID: "codex"), claudeSessionID: UUID().uuidString
            )))
            let preparation = AgentForkPreparation(
                source: source,
                worktree: nil,
                providers: [
                    .init(id: "openai", name: "OpenAI", kind: .officialSubscription),
                    .init(id: "deepseek", name: "DeepSeek", kind: .customAPI),
                ],
                sourceSettings: .init(
                    providerID: "deepseek",
                    modelSelection: .init(model: "deepseek-reasoner", effort: "high"),
                    modelName: "DeepSeek Reasoner",
                    modelSource: .live
                )
            )
            var submitted: ForkAgentSession?
            let configuration = AgentForkConfiguration(
                sources: [source],
                hostSupportsForkModelCustomization: true,
                prepare: { _ in preparation },
                fork: { submitted = $0 }
            )
            let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            try await wait("loaded unchanged custom API") {
                values(host).contains("DeepSeek") && values(host).contains("Inherit Source")
            }
            let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
            name.stringValue = "keep-deepseek"
            name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
            try await wait("enabled fork") {
                nodes(host).contains {
                    (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork")
                        && action("isAccessibilityEnabled", on: $0)
                }
            }
            let create = try #require(nodes(host).first {
                attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                    || attribute("accessibilityLabel", $0) as? String == "Fork"
            })
            #expect(action("accessibilityPerformPress", on: create))
            try await wait("submitted") { submitted != nil }
            #expect(submitted?.inheritsSourceConfiguration == true)
            #expect(submitted?.targetProviderID == nil)
            #expect(submitted?.modelPolicy == nil)
            #expect(submitted?.modelSelection == nil)
        }

        @Test("Fork sheet directory browser loads once without ViewThatFits oscillation across window heights", arguments: [Double(850), Double(1_000)])
        func forkSheetDirectoryBrowserLoadsWithoutOscillation(windowHeight: Double) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%6", sessionName: "fixture", currentPath: "/repo",
                agentSession: .init(paneId: "%6", pluginID: "codex"), claudeSessionID: UUID().uuidString
            )))
            let preparation = AgentForkPreparation(
                source: source,
                worktree: nil,
                providers: [
                    .init(id: "openai", name: "OpenAI", kind: .officialSubscription),
                    .init(id: "openai:c2", name: "OpenAI · Work", kind: .officialSubscription),
                ],
                sourceSettings: .init(
                    providerID: "openai",
                    modelSelection: .init(model: "gpt-5.4", effort: "high"),
                    modelName: "GPT-5.4",
                    modelSource: .live
                ),
                handoffTargets: [
                    .init(pluginID: "codex", displayName: "Codex", isNativeFork: true),
                    .init(pluginID: "claude-code", displayName: "Claude Code", isNativeFork: false),
                ]
            )
            var listRequests: [ListRoomDirectories] = []
            let directorySource = RoomDirectorySource(id: "host") { request in
                listRequests.append(request)
                try await Task.sleep(for: .milliseconds(5))
                if request.path.hasPrefix("/repo/child-0") {
                    return RoomDirectoryListing(
                        directory: "/repo/child-0",
                        parentDirectory: "/repo",
                        isExactDirectory: true,
                        entries: [.init(name: "nested-leaf", path: "/repo/child-0/nested-leaf")]
                    )
                }
                let entries = (0..<10).map { RoomDirectoryEntry(name: "child-\($0)", path: "/repo/child-\($0)") }
                return RoomDirectoryListing(directory: "/repo", parentDirectory: "/", isExactDirectory: true, entries: entries)
            }
            let configuration = AgentForkConfiguration(
                sources: [source],
                directorySource: directorySource,
                hostSupportsHandoff: true,
                hostSupportsSameAgentContextFork: true,
                hostSupportsForkModelCustomization: true,
                prepare: { _ in preparation },
                fork: { _ in }
            )

            struct SheetContainer: View {
                let configuration: AgentForkConfiguration
                let windowHeight: CGFloat
                @State private var presented = true
                var body: some View {
                    Color.clear
                        .frame(width: 960, height: windowHeight)
                        .sheet(isPresented: $presented) {
                            AgentForkPanel(configuration: configuration)
                                .environment(\.scenePhase, .active)
                        }
                }
            }

            let host = NSHostingView(rootView: SheetContainer(configuration: configuration, windowHeight: windowHeight))
            let window = NSWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 960, height: windowHeight),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer {
                if let sheet = window.attachedSheet {
                    window.endSheet(sheet)
                }
                window.close()
            }

            try await wait("attached sheet loaded") {
                guard let sheetView = window.attachedSheet?.contentView else { return false }
                return values(sheetView).contains("Inherit Source")
            }
            let sheetView = try #require(window.attachedSheet?.contentView)
            // Let the sheet settle at its collapsed natural height before expanding the browser.
            try await Task.sleep(for: .milliseconds(250))

            let disclosure = try #require(nodes(sheetView).first {
                (attribute("accessibilityIdentifier", $0) as? String == "agentFork.chooseDirectory"
                    || attribute("accessibilityLabel", $0) as? String == "Choose Other Folder")
                    && ($0.responds(to: NSSelectorFromString("accessibilityPerformPress")))
            })
            let expandStarted = ContinuousClock.now
            #expect(action("accessibilityPerformPress", on: disclosure))

            try await wait("directory listing rendered") {
                values(sheetView).contains("Folders in /repo") && values(sheetView).contains("child-0")
            }
            let firstLoadElapsed = expandStarted.duration(to: .now)
            #expect(firstLoadElapsed < .milliseconds(500))
            #expect(listRequests.count == 1)

            // Wait past the old 330ms oscillation period to confirm the sheet stays settled.
            try await Task.sleep(for: .milliseconds(600))
            #expect(listRequests.count == 1)
            #expect(!values(sheetView).contains("Loading folders…"))
            #expect(values(sheetView).contains("Folders in /repo"))

            // Clicking a child folder must navigate immediately with exactly one additional list call.
            let childButton = try #require(nodes(sheetView).first {
                attribute("accessibilityIdentifier", $0) as? String == "session-directory-/repo/child-0"
                    && $0.responds(to: NSSelectorFromString("accessibilityPerformPress"))
            })
            let navStarted = ContinuousClock.now
            #expect(action("accessibilityPerformPress", on: childButton))
            try await wait("child folder listing rendered") {
                values(sheetView).contains("Folders in /repo/child-0") && values(sheetView).contains("nested-leaf")
            }
            let navElapsed = navStarted.duration(to: .now)
            #expect(navElapsed < .milliseconds(500))
            try await Task.sleep(for: .milliseconds(400))
            #expect(listRequests.count == 2)
            #expect(listRequests.last == ListRoomDirectories(path: "/repo/child-0/", includeHidden: true))
        }

        @Test("Deferred Handoff preview loads on demand only when switching to Context Fork")
        func deferredHandoffPreviewLoadsOnDemand() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%9", sessionName: "fixture", currentPath: "/repo",
                agentSession: .init(paneId: "%9", pluginID: "codex"), claudeSessionID: UUID().uuidString
            )))
            let lightPrep = AgentForkPreparation(
                source: source,
                worktree: nil,
                handoffTargets: [.init(pluginID: "codex", displayName: "Codex", isNativeFork: true)],
                handoffPreview: nil
            )
            let fullPrep = AgentForkPreparation(
                source: source,
                worktree: nil,
                handoffTargets: [.init(pluginID: "codex", displayName: "Codex", isNativeFork: true)],
                handoffPreview: .init(
                    sourcePluginID: "codex",
                    sourceDisplayName: "Codex",
                    totalItemCount: 4,
                    includedItemCount: 4,
                    omittedItemCount: 0,
                    estimatedBytes: 256,
                    targetMaximumInputBytes: 65_536,
                    truncated: false
                )
            )
            var prepareCalls = 0
            var previewCalls = 0
            let configuration = AgentForkConfiguration(
                sources: [source],
                hostSupportsHandoff: true,
                hostSupportsSameAgentContextFork: true,
                prepare: { _ in
                    prepareCalls += 1
                    return lightPrep
                },
                prepareHandoffPreview: { _ in
                    previewCalls += 1
                    return fullPrep
                },
                fork: { _ in }
            )
            let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            try await wait("native mode ready without preview") { values(host).contains("Codex (Native Fork)") }
            #expect(prepareCalls == 1)
            #expect(previewCalls == 0)

            let toggle = try #require(nodes(host).first { attribute("accessibilityLabel", $0) as? String == "Use Context Fork" })
            #expect(action("accessibilityPerformPress", on: toggle))
            try await wait("deferred preview loaded") { previewCalls == 1 && values(host).contains("Continuation Instruction") }
            #expect(previewCalls == 1)
        }

        @Test("R03: Deferred Handoff preview merges Handoff fields without overwriting confirmed Worktree HEAD")
        func deferredPreviewPreservesConfirmedWorktreeBaseline() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%10", sessionName: "fixture", currentPath: "/repo",
                agentSession: .init(paneId: "%10", pluginID: "codex"), claudeSessionID: UUID().uuidString
            )))
            let lightPrep = AgentForkPreparation(
                source: source,
                worktree: .init(repositoryRoot: "/repo", primaryRoot: "/repo", head: "head-A", relativeDirectory: "", hasUncommittedChanges: true),
                handoffTargets: [.init(pluginID: "codex", displayName: "Codex", isNativeFork: true)],
                handoffPreview: nil
            )
            let fullPrepWithMovedHead = AgentForkPreparation(
                source: source,
                worktree: .init(repositoryRoot: "/repo", primaryRoot: "/repo", head: "head-B", relativeDirectory: "", hasUncommittedChanges: true),
                handoffTargets: [.init(pluginID: "codex", displayName: "Codex", isNativeFork: true)],
                handoffPreview: .init(
                    sourcePluginID: "codex", sourceDisplayName: "Codex",
                    totalItemCount: 2, includedItemCount: 2, omittedItemCount: 0,
                    estimatedBytes: 128, targetMaximumInputBytes: 65_536, truncated: false
                )
            )
            // Pure helper check first.
            let merged = AgentForkPanel.mergingDeferredHandoffPreview(fullPrepWithMovedHead, into: lightPrep)
            #expect(merged.worktree?.head == "head-A")
            #expect(merged.handoffPreview?.totalItemCount == 2)

            // End-to-end panel check: confirm dirty worktree at HEAD A, load deferred preview returning HEAD B,
            // switch back to Native Fork and submit -> expectedHead must remain HEAD A.
            var submitted: ForkAgentSession?
            var previewCalls = 0
            let configuration = AgentForkConfiguration(
                sources: [source],
                hostSupportsHandoff: true,
                hostSupportsSameAgentContextFork: true,
                prepare: { _ in lightPrep },
                prepareHandoffPreview: { _ in
                    previewCalls += 1
                    return fullPrepWithMovedHead
                },
                fork: { submitted = $0 }
            )
            let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            try await wait("native loaded") { values(host).contains("Codex (Native Fork)") }
            let wtToggle = try #require(nodes(host).first {
                attribute("accessibilityLabel", $0) as? String == "In New Worktree"
                    || attribute("accessibilityIdentifier", $0) as? String == "agentFork.worktree"
            })
            #expect(action("accessibilityPerformPress", on: wtToggle))
            try await wait("dirty ack shown") {
                nodes(host).contains {
                    attribute("accessibilityLabel", $0) as? String == "I understand the source has changes that will not be copied"
                }
            }
            let ack = try #require(nodes(host).first {
                attribute("accessibilityLabel", $0) as? String == "I understand the source has changes that will not be copied"
            })
            #expect(action("accessibilityPerformPress", on: ack))
            try await wait("dirty ack checked") {
                (attribute("accessibilityValue", ack) as? NSNumber)?.intValue == 1
            }

            let ctxToggle = try #require(nodes(host).first { attribute("accessibilityLabel", $0) as? String == "Use Context Fork" })
            #expect(action("accessibilityPerformPress", on: ctxToggle))
            try await wait("deferred preview merged") { previewCalls == 1 && values(host).contains("Continuation Instruction") }

            // Toggle back to Native Fork, enter branch name, submit, and confirm HEAD A is preserved.
            let ctxToggleOff = try #require(nodes(host).first { attribute("accessibilityLabel", $0) as? String == "Use Context Fork" })
            #expect(action("accessibilityPerformPress", on: ctxToggleOff))
            try await wait("back to native") { values(host).contains("Codex (Native Fork)") }
            let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
            name.stringValue = "wt-head-a"
            name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
            try await wait("submit enabled") {
                nodes(host).contains {
                    (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork")
                        && action("isAccessibilityEnabled", on: $0)
                }
            }
            let create = try #require(nodes(host).first {
                attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                    || attribute("accessibilityLabel", $0) as? String == "Fork"
            })
            #expect(action("accessibilityPerformPress", on: create))
            try await wait("submitted") { submitted != nil }
            #expect(submitted?.worktree?.expectedHead == "head-A")
            #expect(submitted?.worktree?.allowUncommittedChanges == true)
        }

        @Test("R04: Deferred preview dropping a selected return target clears returnToHandoffID and restores actionable controls", arguments: [nil, "Wait for the source Agent to finish its current turn."] as [String?])
        func deferredPreviewDroppingReturnTargetRestoresForm(unavailableReason: String?) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%11", sessionName: "fixture", currentPath: "/repo",
                agentSession: .init(paneId: "%11", pluginID: "codex"), claudeSessionID: UUID().uuidString
            )))
            let priorSource = try #require(AgentForkSource(pane: .init(
                paneId: "%2", sessionName: "fixture", currentPath: "/repo",
                agentSession: .init(paneId: "%2", pluginID: "codex"), claudeSessionID: UUID().uuidString
            )))
            let returnID = UUID()
            let lightPrep = AgentForkPreparation(
                source: source,
                worktree: nil,
                handoffTargets: [.init(pluginID: "codex", displayName: "Codex", isNativeFork: true)],
                handoffPreview: nil,
                handoffReturnTargets: [.init(id: returnID, source: priorSource, unavailableReason: nil)]
            )
            let fullPrepWithoutReturn = AgentForkPreparation(
                source: source,
                worktree: nil,
                handoffTargets: [.init(pluginID: "codex", displayName: "Codex", isNativeFork: true)],
                handoffPreview: unavailableReason == nil ? .init(
                    sourcePluginID: "codex", sourceDisplayName: "Codex",
                    totalItemCount: 2, includedItemCount: 2, omittedItemCount: 0,
                    estimatedBytes: 128, targetMaximumInputBytes: 65_536, truncated: false
                ) : nil,
                handoffUnavailableReason: unavailableReason,
                handoffReturnTargets: []
            )
            var previewCalls = 0
            var submitted: ForkAgentSession?
            let configuration = AgentForkConfiguration(
                sources: [source],
                hostSupportsHandoff: true,
                hostSupportsSameAgentContextFork: true,
                prepare: { _ in lightPrep },
                prepareHandoffPreview: { _ in
                    previewCalls += 1
                    return fullPrepWithoutReturn
                },
                fork: { submitted = $0 }
            )
            let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }

            try await wait("return picker shown") {
                values(host).contains("New conversation")
            }

            final class ReturnMenuSelector: NSObject {
                let targetTitle: String
                var selected = false
                init(_ targetTitle: String) {
                    self.targetTitle = targetTitle
                }

                @objc
                func opened(_ notification: Notification) {
                    guard
                        let menu = notification.object as? NSMenu,
                        let item = menu.items.first(where: { $0.title.contains(targetTitle) }) else { return }
                    let idx = menu.index(of: item)
                    if idx >= 0 {
                        menu.performActionForItem(at: idx)
                        selected = true
                    }
                    menu.cancelTrackingWithoutAnimation()
                }
            }
            let selector = ReturnMenuSelector("Previous conversation · pane %2")
            NotificationCenter.default.addObserver(
                selector,
                selector: #selector(ReturnMenuSelector.opened(_:)),
                name: NSMenu.didBeginTrackingNotification,
                object: nil
            )
            defer { NotificationCenter.default.removeObserver(selector) }
            let pickerControl = try #require(nodes(host).first {
                attribute("accessibilityValue", $0) as? String == "New conversation"
                    && ($0.responds(to: NSSelectorFromString("accessibilityPerformPress"))
                        || $0.responds(to: NSSelectorFromString("accessibilityPerformShowMenu")))
            })
            _ = action("accessibilityPerformPress", on: pickerControl)
            if !selector.selected {
                _ = action("accessibilityPerformShowMenu", on: pickerControl)
            }
            try await Task.sleep(for: .milliseconds(50))
            #expect(selector.selected)

            try await wait("return target cleared and form restored") {
                previewCalls == 1
                    && nodes(host).contains { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" }
            }
            let expectedReasonFragment = unavailableReason ?? "previous conversation can no longer be continued"
            try await wait("stale return reason shown") {
                values(host).contains { $0.contains(expectedReasonFragment) }
            }
            #expect(values(host).contains { $0.contains(expectedReasonFragment) })

            // Verify the restored Native Fork form can actually submit.
            let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
            name.stringValue = "recovered-fork"
            name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
            try await wait("recovered submit enabled") {
                nodes(host).contains {
                    (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork")
                        && action("isAccessibilityEnabled", on: $0)
                }
            }
            let create = try #require(nodes(host).first {
                attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                    || attribute("accessibilityLabel", $0) as? String == "Fork"
            })
            #expect(action("accessibilityPerformPress", on: create))
            try await wait("submitted") { submitted != nil }
            #expect(submitted?.returnToHandoffID == nil)
            #expect(submitted?.windowName == "recovered-fork")
        }

        @Test("R04: Deferred cold model catalog populates open Fork panel Custom picker without overwriting confirmed Worktree HEAD or user drafts")
        func deferredModelCatalogPopulatesOpenPanelPreservingWorktreeBaseline() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let source = try #require(AgentForkSource(pane: .init(
                paneId: "%12", sessionName: "fixture", currentPath: "/repo",
                agentSession: .init(paneId: "%12", pluginID: "codex"), claudeSessionID: UUID().uuidString
            )))
            let catalogModels: [AgentModelOption] = [
                .init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["low", "high"], defaultEffort: "high"),
                .init(id: "o3", name: "o3", efforts: ["medium"], defaultEffort: "medium"),
            ]
            let coldPrep = AgentForkPreparation(
                source: source,
                worktree: .init(repositoryRoot: "/repo", primaryRoot: "/repo", head: "head-A", relativeDirectory: "", hasUncommittedChanges: true),
                providers: [.init(id: "openai:a", name: "Account A", kind: .officialSubscription)],
                sourceSettings: .init(
                    providerID: "openai:a",
                    modelSelection: .init(model: "gpt-5.3", effort: "low"),
                    modelName: nil,
                    modelSource: .startup,
                    modelOptions: nil
                )
            )
            let deferredCatalogPrep = AgentForkPreparation(
                source: source,
                worktree: .init(repositoryRoot: "/repo", primaryRoot: "/repo", head: "head-B", relativeDirectory: "", hasUncommittedChanges: false),
                providers: [.init(id: "openai:b", name: "Account B", kind: .officialSubscription)],
                sourceSettings: .init(
                    providerID: "openai:a",
                    modelSelection: .init(model: "gpt-5.4", effort: "high"),
                    modelName: "GPT-5.4",
                    modelSource: .live,
                    modelOptions: catalogModels
                )
            )

            // 1. Pure helper preserves Worktree HEAD A and providers while filling modelOptions and upgrading `.startup` -> `.live`.
            let merged = AgentForkPanel.mergingDeferredSourceModelCatalog(deferredCatalogPrep, into: coldPrep)
            #expect(merged.worktree?.head == "head-A")
            #expect(merged.worktree?.hasUncommittedChanges == true)
            #expect(merged.providers?.map(\.id) == ["openai:a"])
            #expect(merged.sourceSettings?.modelOptions?.map(\.id) == ["gpt-5.4", "o3"])
            #expect(merged.sourceSettings?.modelSelection == .init(model: "gpt-5.4", effort: "high"))
            #expect(merged.sourceSettings?.modelSource == .live)
            #expect(merged.sourceSettings?.modelName == "GPT-5.4")

            // 2. End-to-end panel: panel opens immediately on coldPrep; deferred catalog loads once in background
            //    and updates Custom picker without overwriting confirmed Worktree HEAD A.
            let catalogRelease = AsyncStream<Void>.makeStream()
            var prepareCalls = 0
            var catalogCalls = 0
            var submitted: ForkAgentSession?
            let configuration = AgentForkConfiguration(
                sources: [source],
                hostSupportsForkModelCustomization: true,
                hostForkModelCustomizationPluginIDs: ["codex"],
                prepare: { _ in
                    prepareCalls += 1
                    return coldPrep
                },
                prepareSourceModelCatalog: { _ in
                    catalogCalls += 1
                    for await _ in catalogRelease.stream {
                        break
                    }
                    return deferredCatalogPrep
                },
                fork: { submitted = $0 }
            )
            let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
            host.sizingOptions = []
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer {
                catalogRelease.continuation.finish()
                window.close()
            }

            // Panel becomes interactive before deferred catalog returns, and starts deferred catalog once.
            try await wait("panel ready while catalog pending") {
                prepareCalls == 1 && catalogCalls == 1 && nodes(host).contains {
                    attribute("accessibilityLabel", $0) as? String == "In New Worktree"
                        || attribute("accessibilityIdentifier", $0) as? String == "agentFork.worktree"
                }
            }
            let wtToggle = try #require(nodes(host).first {
                attribute("accessibilityLabel", $0) as? String == "In New Worktree"
                    || attribute("accessibilityIdentifier", $0) as? String == "agentFork.worktree"
            })
            #expect(action("accessibilityPerformPress", on: wtToggle))
            try await wait("dirty ack shown") {
                nodes(host).contains {
                    attribute("accessibilityLabel", $0) as? String == "I understand the source has changes that will not be copied"
                        || attribute("accessibilityIdentifier", $0) as? String == "agentFork.allowUncommittedChanges"
                }
            }
            let ack = try #require(nodes(host).first {
                attribute("accessibilityLabel", $0) as? String == "I understand the source has changes that will not be copied"
                    || attribute("accessibilityIdentifier", $0) as? String == "agentFork.allowUncommittedChanges"
            })
            #expect(action("accessibilityPerformPress", on: ack))

            // Release deferred catalog -> panel updates live model label to GPT-5.4 (Live) and preserves HEAD A on submit.
            catalogRelease.continuation.yield(())
            catalogRelease.continuation.finish()
            try await wait("deferred live model shown") {
                values(host).contains { $0.contains("GPT-5.4 (Live)") }
            }
            #expect(catalogCalls == 1)

            let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
            name.stringValue = "wt-r04"
            name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
            try await wait("submit enabled") {
                nodes(host).contains {
                    (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork")
                        && action("isAccessibilityEnabled", on: $0)
                }
            }
            let create = try #require(nodes(host).first {
                attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                    || attribute("accessibilityLabel", $0) as? String == "Fork"
            })
            #expect(action("accessibilityPerformPress", on: create))
            try await wait("submitted") { submitted != nil }
            #expect(submitted?.worktree?.expectedHead == "head-A")
            #expect(submitted?.worktree?.allowUncommittedChanges == true)
        }

        @Test("R04 (Round 2): Deferred model catalog preserves submitted retry requestID and manual Custom model edits/clears")
        func deferredModelCatalogPreservesRetryRequestIDAndManualEdits() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            @MainActor
            final class MenuItemSelector: NSObject {
                let targetTitle: String
                var selected = false
                init(_ targetTitle: String) {
                    self.targetTitle = targetTitle
                }

                @objc
                func opened(_ notification: Notification) {
                    guard let menu = notification.object as? NSMenu else { return }
                    if let index = menu.items.firstIndex(where: { $0.title == targetTitle }) {
                        selected = true
                        menu.performActionForItem(at: index)
                    }
                    menu.cancelTrackingWithoutAnimation()
                }
            }

            @MainActor
            func selectPolicyCustom(in host: NSView) async throws {
                let selector = MenuItemSelector("Custom")
                NotificationCenter.default.addObserver(
                    selector,
                    selector: #selector(MenuItemSelector.opened(_:)),
                    name: NSMenu.didBeginTrackingNotification,
                    object: nil
                )
                defer { NotificationCenter.default.removeObserver(selector) }
                let control = try #require(nodes(host).first {
                    attribute("accessibilityValue", $0) as? String == "Inherit Source"
                        && ($0.responds(to: NSSelectorFromString("accessibilityPerformPress"))
                            || $0.responds(to: NSSelectorFromString("accessibilityPerformShowMenu")))
                })
                _ = action("accessibilityPerformPress", on: control)
                if !selector.selected {
                    _ = action("accessibilityPerformShowMenu", on: control)
                }
                try await Task.sleep(for: .milliseconds(50))
                #expect(selector.selected)
            }

            let catalogModels: [AgentModelOption] = [
                .init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["low", "high"], defaultEffort: "high"),
                .init(id: "o3", name: "o3", efforts: ["medium"], defaultEffort: "medium"),
            ]

            // Case 1 (#1 R04 P1): Submit with pre-seeded cold startup model -> first reply times out/fails ->
            // deferred catalog arrives while `request != nil` -> Retry MUST send the exact same `requestID`.
            do {
                let source = try #require(AgentForkSource(pane: .init(
                    paneId: "%13", sessionName: "fixture", currentPath: "/repo",
                    agentSession: .init(paneId: "%13", pluginID: "codex"), claudeSessionID: UUID().uuidString
                )))
                let coldPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: [.init(id: "openai:a", name: "Account A", kind: .officialSubscription)],
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.4", effort: nil),
                        modelName: nil,
                        modelSource: .startup,
                        modelOptions: nil
                    )
                )
                let deferredPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: [.init(id: "openai:a", name: "Account A", kind: .officialSubscription)],
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.4", effort: "high"),
                        modelName: "GPT-5.4",
                        modelSource: .live,
                        modelOptions: catalogModels
                    )
                )
                let catalogRelease = AsyncStream<Void>.makeStream()
                var catalogCalls = 0
                var submittedRequests: [ForkAgentSession] = []
                let configuration = AgentForkConfiguration(
                    sources: [source],
                    hostSupportsForkModelCustomization: true,
                    hostForkModelCustomizationPluginIDs: ["codex"],
                    prepare: { _ in coldPrep },
                    prepareSourceModelCatalog: { _ in
                        catalogCalls += 1
                        for await _ in catalogRelease.stream {
                            break
                        }
                        return deferredPrep
                    },
                    fork: { req in
                        submittedRequests.append(req)
                        if submittedRequests.count == 1 {
                            throw AgentForkError("Connection timed out before reply.")
                        }
                    }
                )
                let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer {
                    catalogRelease.continuation.finish()
                    window.close()
                }

                try await wait("loaded") { catalogCalls == 1 && values(host).contains("Inherit Source") }
                try await selectPolicyCustom(in: host)
                try await wait("manual seeded") {
                    nodes(host).contains { ($0 as? NSTextField)?.stringValue == "gpt-5.4" }
                }

                let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
                name.stringValue = "retry-r04"
                name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
                try await wait("submit enabled") {
                    nodes(host).contains {
                        (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                            || attribute("accessibilityLabel", $0) as? String == "Fork")
                            && action("isAccessibilityEnabled", on: $0)
                    }
                }
                let create = try #require(nodes(host).first {
                    attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork"
                })
                #expect(action("accessibilityPerformPress", on: create))
                try await wait("first attempt failed with retry button") {
                    submittedRequests.count == 1 && values(host).contains("Retry Same Request")
                }

                // Release deferred catalog AFTER first submission failed (while `request != nil`).
                catalogRelease.continuation.yield(())
                catalogRelease.continuation.finish()
                try await Task.sleep(for: .milliseconds(120))
                // Button must STILL say "Retry Same Request" (not cleared back to "Fork")!
                #expect(values(host).contains("Retry Same Request"))

                let retry = try #require(nodes(host).first {
                    attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Retry Same Request"
                })
                #expect(action("accessibilityPerformPress", on: retry))
                try await wait("second attempt submitted") { submittedRequests.count == 2 }
                #expect(submittedRequests[0].requestID == submittedRequests[1].requestID)
                #expect(submittedRequests[1].modelSelection?.model == "gpt-5.4")
            }

            // Case 2 (#3 R04 P2): User edits pre-seeded cold model A -> B before deferred catalog arrives ->
            // manual TextField stays visible and submission uses B; AND explicit clear stays empty (not refilled).
            do {
                let source = try #require(AgentForkSource(pane: .init(
                    paneId: "%14", sessionName: "fixture", currentPath: "/repo",
                    agentSession: .init(paneId: "%14", pluginID: "codex"), claudeSessionID: UUID().uuidString
                )))
                let coldPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: [.init(id: "openai:a", name: "Account A", kind: .officialSubscription)],
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "model-A", effort: nil),
                        modelName: nil,
                        modelSource: .startup,
                        modelOptions: nil
                    )
                )
                let deferredPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: [.init(id: "openai:a", name: "Account A", kind: .officialSubscription)],
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.4", effort: "high"),
                        modelName: "GPT-5.4",
                        modelSource: .live,
                        modelOptions: catalogModels
                    )
                )
                let catalogRelease = AsyncStream<Void>.makeStream()
                var catalogCalls = 0
                var submitted: ForkAgentSession?
                let configuration = AgentForkConfiguration(
                    sources: [source],
                    hostSupportsForkModelCustomization: true,
                    hostForkModelCustomizationPluginIDs: ["codex"],
                    prepare: { _ in coldPrep },
                    prepareSourceModelCatalog: { _ in
                        catalogCalls += 1
                        for await _ in catalogRelease.stream {
                            break
                        }
                        return deferredPrep
                    },
                    fork: { submitted = $0 }
                )
                let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer {
                    catalogRelease.continuation.finish()
                    window.close()
                }

                try await wait("loaded") { catalogCalls == 1 && values(host).contains("Inherit Source") }
                try await selectPolicyCustom(in: host)
                try await wait("manual field seeded with model-A") {
                    nodes(host).contains { ($0 as? NSTextField)?.stringValue == "model-A" }
                }
                let manualField = try #require(nodes(host).first { ($0 as? NSTextField)?.stringValue == "model-A" } as? NSTextField)
                manualField.stringValue = "model-B"
                manualField.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: manualField))
                try await Task.sleep(for: .milliseconds(50))

                // Release deferred catalog -> manual TextField MUST remain visible with "model-B" and submit "model-B"!
                catalogRelease.continuation.yield(())
                catalogRelease.continuation.finish()
                try await wait("custom picker populated alongside manual field") {
                    values(host).contains("Custom model ID…")
                }
                #expect(nodes(host).contains { ($0 as? NSTextField)?.stringValue == "model-B" })

                let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
                name.stringValue = "manual-b-fork"
                name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
                try await wait("submit enabled") {
                    nodes(host).contains {
                        (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                            || attribute("accessibilityLabel", $0) as? String == "Fork")
                            && action("isAccessibilityEnabled", on: $0)
                    }
                }
                let create = try #require(nodes(host).first {
                    attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork"
                })
                #expect(action("accessibilityPerformPress", on: create))
                try await wait("submitted") { submitted != nil }
                #expect(submitted?.modelSelection?.model == "model-B")
            }

            // Case 3 (#3 R04 P2): Explicit user clear of manual model field MUST NOT be refilled when deferred catalog arrives.
            do {
                let source = try #require(AgentForkSource(pane: .init(
                    paneId: "%15", sessionName: "fixture", currentPath: "/repo",
                    agentSession: .init(paneId: "%15", pluginID: "codex"), claudeSessionID: UUID().uuidString
                )))
                let coldPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: [.init(id: "openai:a", name: "Account A", kind: .officialSubscription)],
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "model-A", effort: nil),
                        modelName: nil,
                        modelSource: .startup,
                        modelOptions: nil
                    )
                )
                let deferredPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: [.init(id: "openai:a", name: "Account A", kind: .officialSubscription)],
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.4", effort: "high"),
                        modelName: "GPT-5.4",
                        modelSource: .live,
                        modelOptions: catalogModels
                    )
                )
                let catalogRelease = AsyncStream<Void>.makeStream()
                var catalogCalls = 0
                let configuration = AgentForkConfiguration(
                    sources: [source],
                    hostSupportsForkModelCustomization: true,
                    hostForkModelCustomizationPluginIDs: ["codex"],
                    prepare: { _ in coldPrep },
                    prepareSourceModelCatalog: { _ in
                        catalogCalls += 1
                        for await _ in catalogRelease.stream {
                            break
                        }
                        return deferredPrep
                    },
                    fork: { _ in }
                )
                let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer {
                    catalogRelease.continuation.finish()
                    window.close()
                }

                try await wait("loaded") { catalogCalls == 1 && values(host).contains("Inherit Source") }
                try await selectPolicyCustom(in: host)
                try await wait("manual field seeded with model-A") {
                    nodes(host).contains { ($0 as? NSTextField)?.stringValue == "model-A" }
                }
                let manualField = try #require(nodes(host).first { ($0 as? NSTextField)?.stringValue == "model-A" } as? NSTextField)
                manualField.stringValue = ""
                manualField.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: manualField))
                let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
                name.stringValue = "cleared-fork"
                name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
                try await Task.sleep(for: .milliseconds(50))

                catalogRelease.continuation.yield(())
                catalogRelease.continuation.finish()
                try await wait("custom picker populated") {
                    values(host).contains("Custom model ID…")
                }
                // Cleared manual model must NOT be refilled with gpt-5.4; submit remains disabled.
                #expect(!nodes(host).contains { ($0 as? NSTextField)?.stringValue == "gpt-5.4" })
                let create = try #require(nodes(host).first {
                    attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork"
                })
                #expect(!action("isAccessibilityEnabled", on: create))
            }
        }

        @Test("R04 (Round 3): Deferred model catalog preserves explicit Model default effort while still seeding unedited effort and surviving provider resets")
        func deferredModelCatalogPreservesExplicitModelDefaultEffort() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            @MainActor
            final class MenuItemSelector: NSObject {
                let targetTitle: String
                var selected = false
                var ended = false
                init(_ targetTitle: String) {
                    self.targetTitle = targetTitle
                }

                @objc
                func opened(_ notification: Notification) {
                    guard let menu = notification.object as? NSMenu else { return }
                    let matchIndex = menu.items.firstIndex(where: { $0.title == targetTitle })
                    if matchIndex != nil {
                        selected = true
                    }
                    // Defer action + dismissal to the next MainActor turn so AppKit
                    // finishes entering menu tracking and cleanly posts didEndTracking
                    // before subsequent Pickers open in the same window.
                    Task { @MainActor in
                        if let matchIndex {
                            menu.performActionForItem(at: matchIndex)
                        }
                        menu.cancelTrackingWithoutAnimation()
                    }
                }

                @objc
                func closed(_ notification: Notification) {
                    ended = true
                }
            }

            @MainActor
            func selectMenuItem(identifier: String, matching currentValue: String, targetTitle: String, in host: NSView) async throws {
                host.layoutSubtreeIfNeeded()
                host.window?.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
                let selector = MenuItemSelector(targetTitle)
                NotificationCenter.default.addObserver(
                    selector,
                    selector: #selector(MenuItemSelector.opened(_:)),
                    name: NSMenu.didBeginTrackingNotification,
                    object: nil
                )
                NotificationCenter.default.addObserver(
                    selector,
                    selector: #selector(MenuItemSelector.closed(_:)),
                    name: NSMenu.didEndTrackingNotification,
                    object: nil
                )
                defer { NotificationCenter.default.removeObserver(selector) }
                let allNodes = nodes(host)
                var candidates: [NSObject] = []
                var seenIDs = Set<ObjectIdentifier>()
                for node in allNodes where attribute("accessibilityIdentifier", node) as? String == identifier {
                    if seenIDs.insert(ObjectIdentifier(node)).inserted {
                        candidates.append(node)
                    }
                }
                for node in allNodes where attribute("accessibilityValue", node) as? String == currentValue {
                    if seenIDs.insert(ObjectIdentifier(node)).inserted {
                        candidates.append(node)
                    }
                }
                #expect(!candidates.isEmpty)
                for control in candidates {
                    _ = action("accessibilityPerformPress", on: control)
                    for _ in 0..<20 where !selector.selected {
                        try await Task.sleep(for: .milliseconds(15))
                    }
                    if selector.selected {
                        break
                    }
                    _ = action("accessibilityPerformShowMenu", on: control)
                    for _ in 0..<10 where !selector.selected {
                        try await Task.sleep(for: .milliseconds(15))
                    }
                    if selector.selected {
                        break
                    }
                }
                if selector.selected {
                    for _ in 0..<20 where !selector.ended {
                        try await Task.sleep(for: .milliseconds(15))
                    }
                }
                #expect(selector.selected)
            }

            let catalogModels: [AgentModelOption] = [
                .init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["low", "high"], defaultEffort: "high"),
                .init(id: "o3", name: "o3", efforts: ["medium"], defaultEffort: "medium"),
            ]

            // Case 1 (#1 R04 P2): Cold catalog seeds Custom effort = "high", user explicitly switches
            // Reasoning Effort to "Model default" (""), then deferred catalog arrives -> model updates
            // to "gpt-5.4" while submitted `modelSelection.effort` MUST remain `nil`.
            do {
                let source = try #require(AgentForkSource(pane: .init(
                    paneId: "%16", sessionName: "fixture", currentPath: "/repo",
                    agentSession: .init(paneId: "%16", pluginID: "codex"), claudeSessionID: UUID().uuidString
                )))
                let coldPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: [.init(id: "openai:a", name: "Account A", kind: .officialSubscription)],
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.3", effort: "high"),
                        modelName: nil,
                        modelSource: .startup,
                        modelOptions: nil
                    )
                )
                let deferredPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: [.init(id: "openai:a", name: "Account A", kind: .officialSubscription)],
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.4", effort: "high"),
                        modelName: "GPT-5.4",
                        modelSource: .live,
                        modelOptions: catalogModels
                    )
                )
                let catalogRelease = AsyncStream<Void>.makeStream()
                var catalogCalls = 0
                var submitted: ForkAgentSession?
                let configuration = AgentForkConfiguration(
                    sources: [source],
                    hostSupportsForkModelCustomization: true,
                    hostForkModelCustomizationPluginIDs: ["codex"],
                    prepare: { _ in coldPrep },
                    prepareSourceModelCatalog: { _ in
                        catalogCalls += 1
                        for await _ in catalogRelease.stream {
                            break
                        }
                        return deferredPrep
                    },
                    fork: { submitted = $0 }
                )
                let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer {
                    catalogRelease.continuation.finish()
                    window.close()
                }

                try await wait("loaded") { catalogCalls == 1 && values(host).contains("Inherit Source") }
                try await selectMenuItem(identifier: "agentFork.modelPolicy", matching: "Inherit Source", targetTitle: "Custom", in: host)
                try await wait("effort picker seeded to high") {
                    nodes(host).contains {
                        attribute("accessibilityIdentifier", $0) as? String == "agentFork.customEffortPicker"
                            && attribute("accessibilityValue", $0) as? String == "high"
                    }
                }

                // User explicitly changes Reasoning Effort from "high" to "Model default".
                try await selectMenuItem(identifier: "agentFork.customEffortPicker", matching: "high", targetTitle: "Model default", in: host)
                try await wait("effort changed to Model default") {
                    nodes(host).contains {
                        attribute("accessibilityIdentifier", $0) as? String == "agentFork.customEffortPicker"
                            && attribute("accessibilityValue", $0) as? String == "Model default"
                    }
                }

                // Deferred catalog arrives -> model upgrades to GPT-5.4, effort stays Model default.
                catalogRelease.continuation.yield(())
                catalogRelease.continuation.finish()
                try await wait("catalog loaded with GPT-5.4") { values(host).contains("GPT-5.4") }

                let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
                name.stringValue = "explicit-default-effort"
                name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
                try await wait("submit enabled") {
                    nodes(host).contains {
                        (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                            || attribute("accessibilityLabel", $0) as? String == "Fork")
                            && action("isAccessibilityEnabled", on: $0)
                    }
                }
                let create = try #require(nodes(host).first {
                    attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork"
                })
                #expect(action("accessibilityPerformPress", on: create))
                try await wait("submitted") { submitted != nil }
                #expect(submitted?.modelSelection == .init(model: "gpt-5.4", effort: nil))
            }

            // Case 2 (Preserved path + provider switch reset): Unedited effort auto-seeds to "high"
            // when deferred catalog arrives, even after a prior programmatic provider reset cleared effort.
            do {
                let source = try #require(AgentForkSource(pane: .init(
                    paneId: "%17", sessionName: "fixture", currentPath: "/repo",
                    agentSession: .init(paneId: "%17", pluginID: "codex"), claudeSessionID: UUID().uuidString
                )))
                let providers: [AgentProviderOption] = [
                    .init(id: "openai:a", name: "Account A", kind: .officialSubscription),
                    .init(id: "openai:b", name: "Account B", kind: .officialSubscription),
                ]
                let coldPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: providers,
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.3", effort: "low"),
                        modelName: nil,
                        modelSource: .startup,
                        modelOptions: nil
                    )
                )
                let deferredPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: providers,
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.4", effort: "high"),
                        modelName: "GPT-5.4",
                        modelSource: .live,
                        modelOptions: catalogModels
                    )
                )
                let catalogRelease = AsyncStream<Void>.makeStream()
                var catalogCalls = 0
                var submitted: ForkAgentSession?
                let configuration = AgentForkConfiguration(
                    sources: [source],
                    hostSupportsForkModelCustomization: true,
                    hostForkModelCustomizationPluginIDs: ["codex"],
                    prepare: { _ in coldPrep },
                    prepareSourceModelCatalog: { _ in
                        catalogCalls += 1
                        for await _ in catalogRelease.stream {
                            break
                        }
                        return deferredPrep
                    },
                    fork: { submitted = $0 }
                )
                let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer {
                    catalogRelease.continuation.finish()
                    window.close()
                }

                try await wait("loaded") { catalogCalls == 1 && values(host).contains("Inherit Source") }
                // Seed effort ("low"), then switch provider A -> B (programmatic reset) -> A without manual effort edit.
                try await selectMenuItem(identifier: "agentFork.modelPolicy", matching: "Inherit Source", targetTitle: "Custom", in: host)
                try await wait("effort picker seeded to low") {
                    nodes(host).contains {
                        attribute("accessibilityIdentifier", $0) as? String == "agentFork.customEffortPicker"
                            && attribute("accessibilityValue", $0) as? String == "low"
                    }
                }
                try await selectMenuItem(identifier: "agentFork.provider", matching: "Account A", targetTitle: "Account B", in: host)
                try await wait("switched to Account B") {
                    nodes(host).contains {
                        attribute("accessibilityIdentifier", $0) as? String == "agentFork.provider"
                            && attribute("accessibilityValue", $0) as? String == "Account B"
                    }
                }
                try await selectMenuItem(identifier: "agentFork.provider", matching: "Account B", targetTitle: "Account A", in: host)
                try await wait("switched back to Account A") {
                    nodes(host).contains {
                        attribute("accessibilityIdentifier", $0) as? String == "agentFork.provider"
                            && attribute("accessibilityValue", $0) as? String == "Account A"
                    }
                }
                // Let deferred catalog arrive before re-entering Custom -> unedited effort MUST still auto-seed to "high".
                catalogRelease.continuation.yield(())
                catalogRelease.continuation.finish()
                try await wait("live model shown") { values(host).contains { $0.contains("GPT-5.4 (Live)") } }
                try await selectMenuItem(identifier: "agentFork.modelPolicy", matching: "Inherit Source", targetTitle: "Custom", in: host)
                try await wait("effort auto-seeded to high") {
                    nodes(host).contains {
                        attribute("accessibilityIdentifier", $0) as? String == "agentFork.customEffortPicker"
                            && attribute("accessibilityValue", $0) as? String == "high"
                    }
                }

                let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
                name.stringValue = "unedited-auto-effort"
                name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
                try await wait("submit enabled") {
                    nodes(host).contains {
                        (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                            || attribute("accessibilityLabel", $0) as? String == "Fork")
                            && action("isAccessibilityEnabled", on: $0)
                    }
                }
                let create = try #require(nodes(host).first {
                    attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork"
                })
                #expect(action("accessibilityPerformPress", on: create))
                try await wait("submitted") { submitted != nil }
                #expect(submitted?.modelSelection == .init(model: "gpt-5.4", effort: "high"))
            }

            // Case 3 (#1 R04 Round 4): User enters Custom on cold startup `gpt-5.3/low` and edits NOTHING;
            // deferred live catalog upgrades to `gpt-5.4/high` (supporting both `low` and `high`) ->
            // unedited effort MUST upgrade from `low` to `high` in place.
            do {
                let source = try #require(AgentForkSource(pane: .init(
                    paneId: "%18", sessionName: "fixture", currentPath: "/repo",
                    agentSession: .init(paneId: "%18", pluginID: "codex"), claudeSessionID: UUID().uuidString
                )))
                let providers: [AgentProviderOption] = [
                    .init(id: "openai:a", name: "Account A", kind: .officialSubscription),
                ]
                let coldPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: providers,
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.3", effort: "low"),
                        modelName: nil,
                        modelSource: .startup,
                        modelOptions: nil
                    )
                )
                let deferredPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: providers,
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.4", effort: "high"),
                        modelName: "GPT-5.4",
                        modelSource: .live,
                        modelOptions: catalogModels
                    )
                )
                let catalogRelease = AsyncStream<Void>.makeStream()
                var catalogCalls = 0
                var submitted: ForkAgentSession?
                let configuration = AgentForkConfiguration(
                    sources: [source],
                    hostSupportsForkModelCustomization: true,
                    hostForkModelCustomizationPluginIDs: ["codex"],
                    prepare: { _ in coldPrep },
                    prepareSourceModelCatalog: { _ in
                        catalogCalls += 1
                        for await _ in catalogRelease.stream {
                            break
                        }
                        return deferredPrep
                    },
                    fork: { submitted = $0 }
                )
                let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer {
                    catalogRelease.continuation.finish()
                    window.close()
                }

                try await wait("loaded") { catalogCalls == 1 && values(host).contains("Inherit Source") }
                try await selectMenuItem(identifier: "agentFork.modelPolicy", matching: "Inherit Source", targetTitle: "Custom", in: host)
                try await wait("cold effort seeded to low") {
                    nodes(host).contains {
                        attribute("accessibilityIdentifier", $0) as? String == "agentFork.customEffortPicker"
                            && attribute("accessibilityValue", $0) as? String == "low"
                    }
                }

                // Release deferred catalog while user stays on Custom without editing anything.
                catalogRelease.continuation.yield(())
                catalogRelease.continuation.finish()
                try await wait("effort upgraded in place to high") {
                    values(host).contains("GPT-5.4") && nodes(host).contains {
                        attribute("accessibilityIdentifier", $0) as? String == "agentFork.customEffortPicker"
                            && attribute("accessibilityValue", $0) as? String == "high"
                    }
                }

                let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
                name.stringValue = "inplace-live-effort-upgrade"
                name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
                try await wait("submit enabled") {
                    nodes(host).contains {
                        (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                            || attribute("accessibilityLabel", $0) as? String == "Fork")
                            && action("isAccessibilityEnabled", on: $0)
                    }
                }
                let create = try #require(nodes(host).first {
                    attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork"
                })
                #expect(action("accessibilityPerformPress", on: create))
                try await wait("submitted") { submitted != nil }
                #expect(submitted?.modelSelection == .init(model: "gpt-5.4", effort: "high"))
            }

            // Case 4 (#1 R04 Round 4 sibling): Cold startup `gpt-5.3/low` -> user enters Custom without edits ->
            // deferred live catalog returns `gpt-5.4/nil` -> unedited effort clears to `Model default` (`nil`).
            do {
                let source = try #require(AgentForkSource(pane: .init(
                    paneId: "%19", sessionName: "fixture", currentPath: "/repo",
                    agentSession: .init(paneId: "%19", pluginID: "codex"), claudeSessionID: UUID().uuidString
                )))
                let providers: [AgentProviderOption] = [
                    .init(id: "openai:a", name: "Account A", kind: .officialSubscription),
                ]
                let coldPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: providers,
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.3", effort: "low"),
                        modelName: nil,
                        modelSource: .startup,
                        modelOptions: nil
                    )
                )
                let deferredPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: providers,
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.4", effort: nil),
                        modelName: "GPT-5.4",
                        modelSource: .live,
                        modelOptions: catalogModels
                    )
                )
                let catalogRelease = AsyncStream<Void>.makeStream()
                var catalogCalls = 0
                var submitted: ForkAgentSession?
                let configuration = AgentForkConfiguration(
                    sources: [source],
                    hostSupportsForkModelCustomization: true,
                    hostForkModelCustomizationPluginIDs: ["codex"],
                    prepare: { _ in coldPrep },
                    prepareSourceModelCatalog: { _ in
                        catalogCalls += 1
                        for await _ in catalogRelease.stream {
                            break
                        }
                        return deferredPrep
                    },
                    fork: { submitted = $0 }
                )
                let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer {
                    catalogRelease.continuation.finish()
                    window.close()
                }

                try await wait("loaded") { catalogCalls == 1 && values(host).contains("Inherit Source") }
                try await selectMenuItem(identifier: "agentFork.modelPolicy", matching: "Inherit Source", targetTitle: "Custom", in: host)
                try await wait("cold effort seeded to low") {
                    nodes(host).contains {
                        attribute("accessibilityIdentifier", $0) as? String == "agentFork.customEffortPicker"
                            && attribute("accessibilityValue", $0) as? String == "low"
                    }
                }

                catalogRelease.continuation.yield(())
                catalogRelease.continuation.finish()
                try await wait("effort cleared in place to Model default") {
                    values(host).contains("GPT-5.4") && nodes(host).contains {
                        attribute("accessibilityIdentifier", $0) as? String == "agentFork.customEffortPicker"
                            && attribute("accessibilityValue", $0) as? String == "Model default"
                    }
                }

                let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
                name.stringValue = "inplace-live-effort-clear"
                name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
                try await wait("submit enabled") {
                    nodes(host).contains {
                        (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                            || attribute("accessibilityLabel", $0) as? String == "Fork")
                            && action("isAccessibilityEnabled", on: $0)
                    }
                }
                let create = try #require(nodes(host).first {
                    attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork"
                })
                #expect(action("accessibilityPerformPress", on: create))
                try await wait("submitted") { submitted != nil }
                #expect(submitted?.modelSelection == .init(model: "gpt-5.4", effort: nil))
            }

            // Case 5 (#1 R04 Round 5): Cold startup `gpt-5.3/nil` -> user enters Custom (unedited) ->
            // switches back to `Inherit Source` -> deferred live catalog `gpt-5.4/high` arrives ->
            // re-enters Custom -> MUST upgrade both model and effort to `gpt-5.4/high` (never `gpt-5.3/high`).
            do {
                let source = try #require(AgentForkSource(pane: .init(
                    paneId: "%20", sessionName: "fixture", currentPath: "/repo",
                    agentSession: .init(paneId: "%20", pluginID: "codex"), claudeSessionID: UUID().uuidString
                )))
                let providers: [AgentProviderOption] = [
                    .init(id: "openai:a", name: "Account A", kind: .officialSubscription),
                ]
                let coldPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: providers,
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.3", effort: nil),
                        modelName: nil,
                        modelSource: .startup,
                        modelOptions: nil
                    )
                )
                let deferredPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: providers,
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.4", effort: "high"),
                        modelName: "GPT-5.4",
                        modelSource: .live,
                        modelOptions: catalogModels
                    )
                )
                let catalogRelease = AsyncStream<Void>.makeStream()
                var catalogCalls = 0
                var submitted: ForkAgentSession?
                let configuration = AgentForkConfiguration(
                    sources: [source],
                    hostSupportsForkModelCustomization: true,
                    hostForkModelCustomizationPluginIDs: ["codex"],
                    prepare: { _ in coldPrep },
                    prepareSourceModelCatalog: { _ in
                        catalogCalls += 1
                        for await _ in catalogRelease.stream {
                            break
                        }
                        return deferredPrep
                    },
                    fork: { submitted = $0 }
                )
                let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer {
                    catalogRelease.continuation.finish()
                    window.close()
                }

                try await wait("loaded") { catalogCalls == 1 && values(host).contains("Inherit Source") }
                try await selectMenuItem(identifier: "agentFork.modelPolicy", matching: "Inherit Source", targetTitle: "Custom", in: host)
                try await wait("cold model seeded") {
                    nodes(host).contains { ($0 as? NSTextField)?.stringValue == "gpt-5.3" }
                }
                // Switch back to Inherit Source BEFORE deferred catalog arrives.
                try await selectMenuItem(identifier: "agentFork.modelPolicy", matching: "Custom", targetTitle: "Inherit Source", in: host)
                try await wait("returned to Inherit Source") {
                    nodes(host).contains {
                        attribute("accessibilityIdentifier", $0) as? String == "agentFork.modelPolicy"
                            && attribute("accessibilityValue", $0) as? String == "Inherit Source"
                    }
                }

                // Deferred live catalog arrives while policy is Inherit Source.
                catalogRelease.continuation.yield(())
                catalogRelease.continuation.finish()
                try await wait("live model shown on Inherit Source") { values(host).contains { $0.contains("GPT-5.4 (Live)") } }

                // Re-enter Custom -> unedited cold draft MUST refresh to `gpt-5.4/high`.
                try await selectMenuItem(identifier: "agentFork.modelPolicy", matching: "Inherit Source", targetTitle: "Custom", in: host)
                try await wait("re-entered Custom with live GPT-5.4 and high") {
                    values(host).contains("GPT-5.4") && nodes(host).contains {
                        attribute("accessibilityIdentifier", $0) as? String == "agentFork.customEffortPicker"
                            && attribute("accessibilityValue", $0) as? String == "high"
                    }
                }

                let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
                name.stringValue = "reenter-custom-after-inherit"
                name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
                try await wait("submit enabled") {
                    nodes(host).contains {
                        (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                            || attribute("accessibilityLabel", $0) as? String == "Fork")
                            && action("isAccessibilityEnabled", on: $0)
                    }
                }
                let create = try #require(nodes(host).first {
                    attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork"
                })
                #expect(action("accessibilityPerformPress", on: create))
                try await wait("submitted") { submitted != nil }
                #expect(submitted?.modelSelection == .init(model: "gpt-5.4", effort: "high"))
            }

            // Case 6 (#1 R04 Round 5 sibling): Cold startup `gpt-5.3/low` -> Custom -> Target Account Default ->
            // deferred live catalog `gpt-5.4/high` arrives -> re-enter Custom -> submits `gpt-5.4/high` (never `gpt-5.3/low`).
            do {
                let source = try #require(AgentForkSource(pane: .init(
                    paneId: "%21", sessionName: "fixture", currentPath: "/repo",
                    agentSession: .init(paneId: "%21", pluginID: "codex"), claudeSessionID: UUID().uuidString
                )))
                let providers: [AgentProviderOption] = [
                    .init(id: "openai:a", name: "Account A", kind: .officialSubscription),
                ]
                let coldPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: providers,
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.3", effort: "low"),
                        modelName: nil,
                        modelSource: .startup,
                        modelOptions: nil
                    )
                )
                let deferredPrep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: providers,
                    sourceSettings: .init(
                        providerID: "openai:a",
                        modelSelection: .init(model: "gpt-5.4", effort: "high"),
                        modelName: "GPT-5.4",
                        modelSource: .live,
                        modelOptions: catalogModels
                    )
                )
                let catalogRelease = AsyncStream<Void>.makeStream()
                var catalogCalls = 0
                var submitted: ForkAgentSession?
                let configuration = AgentForkConfiguration(
                    sources: [source],
                    hostSupportsForkModelCustomization: true,
                    hostForkModelCustomizationPluginIDs: ["codex"],
                    prepare: { _ in coldPrep },
                    prepareSourceModelCatalog: { _ in
                        catalogCalls += 1
                        for await _ in catalogRelease.stream {
                            break
                        }
                        return deferredPrep
                    },
                    fork: { submitted = $0 }
                )
                let host = NSHostingView(rootView: AgentForkPanel(configuration: configuration).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer {
                    catalogRelease.continuation.finish()
                    window.close()
                }

                try await wait("loaded") { catalogCalls == 1 && values(host).contains("Inherit Source") }
                try await selectMenuItem(identifier: "agentFork.modelPolicy", matching: "Inherit Source", targetTitle: "Custom", in: host)
                try await wait("cold effort seeded to low") {
                    nodes(host).contains {
                        attribute("accessibilityIdentifier", $0) as? String == "agentFork.customEffortPicker"
                            && attribute("accessibilityValue", $0) as? String == "low"
                    }
                }
                try await selectMenuItem(identifier: "agentFork.modelPolicy", matching: "Custom", targetTitle: "Target Account Default", in: host)
                try await wait("switched to Target Account Default") {
                    nodes(host).contains {
                        attribute("accessibilityIdentifier", $0) as? String == "agentFork.modelPolicy"
                            && attribute("accessibilityValue", $0) as? String == "Target Account Default"
                    }
                }

                catalogRelease.continuation.yield(())
                catalogRelease.continuation.finish()
                try await Task.sleep(for: .milliseconds(80))

                try await selectMenuItem(identifier: "agentFork.modelPolicy", matching: "Target Account Default", targetTitle: "Custom", in: host)
                try await wait("re-entered Custom with live GPT-5.4 and high") {
                    values(host).contains("GPT-5.4") && nodes(host).contains {
                        attribute("accessibilityIdentifier", $0) as? String == "agentFork.customEffortPicker"
                            && attribute("accessibilityValue", $0) as? String == "high"
                    }
                }

                let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
                name.stringValue = "reenter-custom-after-target-default"
                name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
                try await wait("submit enabled") {
                    nodes(host).contains {
                        (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                            || attribute("accessibilityLabel", $0) as? String == "Fork")
                            && action("isAccessibilityEnabled", on: $0)
                    }
                }
                let create = try #require(nodes(host).first {
                    attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork"
                })
                #expect(action("accessibilityPerformPress", on: create))
                try await wait("submitted") { submitted != nil }
                #expect(submitted?.modelSelection == .init(model: "gpt-5.4", effort: "high"))
            }
        }

        @Test("AC-2/AC-3/AC-4: Fork Target Provider hides redundant CLI config for official agents, preserves ADC/manual sources, and uses Auto for Handoff without global default")
        func forkTargetProviderHidesRedundantCLIConfigAndUsesAutoForHandoff() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            @MainActor
            final class MenuInspector: NSObject {
                var capturedTitles: [String] = []
                @objc
                func opened(_ notification: Notification) {
                    guard let menu = notification.object as? NSMenu else { return }
                    capturedTitles = menu.items.map(\.title)
                    Task { @MainActor in
                        menu.cancelTrackingWithoutAnimation()
                    }
                }
            }

            @MainActor
            func inspectMenuTitles(identifier: String, in host: NSView) async throws -> [String] {
                host.layoutSubtreeIfNeeded()
                host.window?.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
                let inspector = MenuInspector()
                NotificationCenter.default.addObserver(
                    inspector,
                    selector: #selector(MenuInspector.opened(_:)),
                    name: NSMenu.didBeginTrackingNotification,
                    object: nil
                )
                defer { NotificationCenter.default.removeObserver(inspector) }
                let control = try #require(nodes(host).first {
                    attribute("accessibilityIdentifier", $0) as? String == identifier
                })
                _ = action("accessibilityPerformPress", on: control)
                for _ in 0..<20 where inspector.capturedTitles.isEmpty {
                    try await Task.sleep(for: .milliseconds(15))
                }
                return inspector.capturedTitles
            }

            let agyProviders: [AgentProviderOption] = [
                .init(id: "google", name: "Google (official login)", kind: .officialSubscription, subtitle: "50% left (quota)"),
                .init(id: "google:g1", name: "Google · Gravtice", kind: .officialSubscription),
                .init(id: "gw", name: "Gemini API", kind: .customAPI, storageBadge: "Vault · Touch ID"),
            ]

            // 1. Native Fork on Antigravity official login: NO "Current CLI configuration", NO "ADC".
            do {
                let source = try #require(AgentForkSource(pane: .init(
                    paneId: "%30", sessionName: "fixture", currentPath: "/repo",
                    agentSession: .init(paneId: "%30", pluginID: "antigravity"), claudeSessionID: UUID().uuidString
                )))
                let prep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: agyProviders,
                    sourceSettings: .init(providerID: "google", modelSelection: nil)
                )
                let config = AgentForkConfiguration(sources: [source], prepare: { _ in prep }, fork: { _ in })
                let host = NSHostingView(rootView: AgentForkPanel(configuration: config).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer { window.close() }

                try await wait("agy provider loaded") { values(host).contains { $0.contains("Google (official login)") } }
                let titles = try await inspectMenuTitles(identifier: "agentFork.provider", in: host)
                #expect(!titles.isEmpty)
                #expect(!titles.contains("Current CLI configuration"))
                #expect(!titles.contains("Source CLI configuration"))
                #expect(!titles.contains { $0.contains("Application Default Credentials") })
            }

            // 2. Native Fork on active ADC source: shows fallback "Application Default Credentials (ADC)" and hides "Current CLI configuration".
            do {
                let source = try #require(AgentForkSource(pane: .init(
                    paneId: "%31", sessionName: "fixture", currentPath: "/repo",
                    agentSession: .init(paneId: "%31", pluginID: "antigravity"), claudeSessionID: UUID().uuidString
                )))
                let prep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: agyProviders,
                    sourceSettings: .init(providerID: "adc", modelSelection: nil)
                )
                var submitted: ForkAgentSession?
                let config = AgentForkConfiguration(sources: [source], prepare: { _ in prep }, fork: { submitted = $0 })
                let host = NSHostingView(rootView: AgentForkPanel(configuration: config).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer { window.close() }

                try await wait("adc fallback selected") { values(host).contains("Application Default Credentials (ADC)") }
                let titles = try await inspectMenuTitles(identifier: "agentFork.provider", in: host)
                #expect(titles.contains("Application Default Credentials (ADC)"))
                #expect(!titles.contains("Current CLI configuration"))

                let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
                name.stringValue = "adc-inherit"
                name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
                try await wait("case2 submit enabled") {
                    nodes(host).contains {
                        (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                            || attribute("accessibilityLabel", $0) as? String == "Fork")
                            && action("isAccessibilityEnabled", on: $0)
                    }
                }
                let create = try #require(nodes(host).first {
                    (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork")
                        && action("isAccessibilityEnabled", on: $0)
                })
                #expect(action("accessibilityPerformPress", on: create))
                try await wait("submitted") { submitted != nil }
                #expect(submitted?.inheritsSourceConfiguration == true)
                #expect(submitted?.targetProviderID == nil)
            }

            // 3. R01: Context Fork from an auto-seeded non-nil source provider (`openai`) with nil target
            //    global default switches to "Auto" (`targetProviderID == nil` so --here bindings win),
            //    toggling back restores source `openai`, while an explicit user edit (`openai:c1`) is preserved (D07).
            do {
                @MainActor
                final class MenuPicker: NSObject {
                    let targetTitle: String
                    var selected = false
                    init(_ targetTitle: String) {
                        self.targetTitle = targetTitle
                    }

                    @objc
                    func opened(_ notification: Notification) {
                        guard let menu = notification.object as? NSMenu else { return }
                        let index = menu.items.firstIndex(where: { $0.title == targetTitle })
                        Task { @MainActor in
                            if let index {
                                self.selected = true
                                menu.performActionForItem(at: index)
                            }
                            menu.cancelTrackingWithoutAnimation()
                        }
                    }
                }

                let source = try #require(AgentForkSource(pane: .init(
                    paneId: "%32", sessionName: "fixture", currentPath: "/repo",
                    agentSession: .init(paneId: "%32", pluginID: "codex"), claudeSessionID: UUID().uuidString
                )))
                let prep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: [
                        .init(id: "openai", name: "OpenAI (official login)", kind: .officialSubscription),
                        .init(id: "openai:c1", name: "OpenAI · Work", kind: .officialSubscription),
                    ],
                    sourceSettings: .init(providerID: "openai", modelSelection: nil),
                    handoffTargets: [
                        .init(
                            pluginID: "codex",
                            displayName: "Codex",
                            isNativeFork: true,
                            providers: [
                                .init(id: "openai", name: "OpenAI (official login)", kind: .officialSubscription),
                                .init(id: "openai:c1", name: "OpenAI · Work", kind: .officialSubscription),
                            ],
                            defaultProviderID: nil
                        ),
                        .init(
                            pluginID: "claude-code",
                            displayName: "Claude Code",
                            isNativeFork: false,
                            providers: [
                                .init(id: "anthropic", name: "Anthropic (official login)", kind: .officialSubscription),
                                .init(id: "anthropic:k1", name: "Anthropic · Team", kind: .officialSubscription),
                            ],
                            defaultProviderID: "anthropic"
                        ),
                    ],
                    handoffPreview: .init(
                        sourcePluginID: "codex", sourceDisplayName: "Codex",
                        totalItemCount: 1, includedItemCount: 1, omittedItemCount: 0,
                        estimatedBytes: 64, targetMaximumInputBytes: 65_536, truncated: false
                    )
                )
                var submissions: [ForkAgentSession] = []
                let config = AgentForkConfiguration(
                    sources: [source],
                    hostSupportsHandoff: true,
                    hostSupportsSameAgentContextFork: true,
                    prepare: { _ in prep },
                    fork: { submissions.append($0) }
                )
                let host = NSHostingView(rootView: AgentForkPanel(configuration: config).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer { window.close() }

                // 3a. Initial Native Fork pre-seeds source `openai`, then ticking Use Context Fork switches to "Auto".
                try await wait("source openai pre-seeded") {
                    values(host).contains("OpenAI (official login)")
                        && nodes(host).contains { attribute("accessibilityLabel", $0) as? String == "Use Context Fork" }
                }
                let toggle = try #require(nodes(host).first { attribute("accessibilityLabel", $0) as? String == "Use Context Fork" })
                #expect(action("accessibilityPerformPress", on: toggle))

                try await wait("handoff Auto shown") { values(host).contains("Auto") }
                let titles = try await inspectMenuTitles(identifier: "agentFork.provider", in: host)
                #expect(titles.contains("Auto"))
                #expect(!titles.contains("Current CLI configuration"))

                let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
                name.stringValue = "handoff-auto-binding"
                name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
                try await wait("case3 submit enabled") {
                    nodes(host).contains {
                        (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                            || attribute("accessibilityLabel", $0) as? String == "Context Fork")
                            && action("isAccessibilityEnabled", on: $0)
                    }
                }
                let create = try #require(nodes(host).first {
                    (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Context Fork")
                        && action("isAccessibilityEnabled", on: $0)
                })
                #expect(action("accessibilityPerformPress", on: create))
                try await wait("submitted auto") { submissions.count == 1 }
                #expect(submissions[0].useContextFork == true)
                #expect(submissions[0].targetPluginID == "codex")
                #expect(submissions[0].targetProviderID == nil)

                // 3b. Unchecking Use Context Fork without editing Provider restores auto-seeded source `openai`.
                let toggleBack = try #require(nodes(host).first { attribute("accessibilityLabel", $0) as? String == "Use Context Fork" })
                #expect(action("accessibilityPerformPress", on: toggleBack))
                try await wait("restored source openai") { values(host).contains("OpenAI (official login)") }

                // 3c. D07 preserved path: manually selecting "OpenAI · Work" before toggling Context Fork preserves it.
                let pickerHelper = MenuPicker("OpenAI · Work")
                NotificationCenter.default.addObserver(
                    pickerHelper,
                    selector: #selector(MenuPicker.opened(_:)),
                    name: NSMenu.didBeginTrackingNotification,
                    object: nil
                )
                defer { NotificationCenter.default.removeObserver(pickerHelper) }
                let providerControl = try #require(nodes(host).first { attribute("accessibilityIdentifier", $0) as? String == "agentFork.provider" })
                _ = action("accessibilityPerformPress", on: providerControl)
                try await wait("manual provider selected") { pickerHelper.selected && values(host).contains("OpenAI · Work") }

                let toggleWithEdit = try #require(nodes(host).first { attribute("accessibilityLabel", $0) as? String == "Use Context Fork" })
                #expect(action("accessibilityPerformPress", on: toggleWithEdit))
                try await wait("manual provider preserved in context fork") {
                    values(host).contains("OpenAI · Work")
                        && nodes(host).contains {
                            (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                                || attribute("accessibilityLabel", $0) as? String == "Context Fork")
                                && action("isAccessibilityEnabled", on: $0)
                        }
                }
                let createManual = try #require(nodes(host).first {
                    (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Context Fork")
                        && action("isAccessibilityEnabled", on: $0)
                })
                #expect(action("accessibilityPerformPress", on: createManual))
                try await wait("submitted manual") { submissions.count == 2 }
                #expect(submissions[1].useContextFork == true)
                #expect(submissions[1].targetProviderID == "openai:c1")

                // 3d. R01 (Round 2): User explicitly picks "Auto" in Context Fork, toggles Context Fork OFF
                //     (programmatically restoring source `openai`), then toggles Context Fork back ON ->
                //     MUST return to "Auto" (`targetProviderID == nil`), NOT treat restored `openai` as a user edit.
                NotificationCenter.default.removeObserver(pickerHelper)
                let autoPicker = MenuPicker("Auto")
                NotificationCenter.default.addObserver(
                    autoPicker,
                    selector: #selector(MenuPicker.opened(_:)),
                    name: NSMenu.didBeginTrackingNotification,
                    object: nil
                )
                defer { NotificationCenter.default.removeObserver(autoPicker) }
                let providerControlForAuto = try #require(nodes(host).first { attribute("accessibilityIdentifier", $0) as? String == "agentFork.provider" })
                _ = action("accessibilityPerformPress", on: providerControlForAuto)
                try await wait("explicit Auto selected") { autoPicker.selected && values(host).contains("Auto") }

                let toggleOffAfterAuto = try #require(nodes(host).first { attribute("accessibilityLabel", $0) as? String == "Use Context Fork" })
                #expect(action("accessibilityPerformPress", on: toggleOffAfterAuto))
                try await wait("source openai restored after explicit Auto") { values(host).contains("OpenAI (official login)") }

                let toggleOnAgainAfterAuto = try #require(nodes(host).first { attribute("accessibilityLabel", $0) as? String == "Use Context Fork" })
                #expect(action("accessibilityPerformPress", on: toggleOnAgainAfterAuto))
                try await wait("Auto restored on second Context Fork toggle") {
                    values(host).contains("Auto")
                        && nodes(host).contains {
                            (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                                || attribute("accessibilityLabel", $0) as? String == "Context Fork")
                                && action("isAccessibilityEnabled", on: $0)
                        }
                }
                let createAutoAgain = try #require(nodes(host).first {
                    (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Context Fork")
                        && action("isAccessibilityEnabled", on: $0)
                })
                #expect(action("accessibilityPerformPress", on: createAutoAgain))
                try await wait("submitted auto after round-trip") { submissions.count == 3 }
                #expect(submissions[2].useContextFork == true)
                #expect(submissions[2].targetPluginID == "codex")
                #expect(submissions[2].targetProviderID == nil)

                // 3e. R01 (Round 2): Switching Target Agent from Codex (with Context Fork checked) to Claude Code
                //     MUST select Claude's default ("Anthropic (official login)") and NEVER restore Codex's `openai`.
                NotificationCenter.default.removeObserver(autoPicker)
                let agentPicker = MenuPicker("Claude Code")
                NotificationCenter.default.addObserver(
                    agentPicker,
                    selector: #selector(MenuPicker.opened(_:)),
                    name: NSMenu.didBeginTrackingNotification,
                    object: nil
                )
                defer { NotificationCenter.default.removeObserver(agentPicker) }
                let targetAgentControl = try #require(nodes(host).first { attribute("accessibilityIdentifier", $0) as? String == "agentFork.targetAgent" })
                _ = action("accessibilityPerformPress", on: targetAgentControl)
                try await wait("switched to Claude Code with Anthropic default") {
                    agentPicker.selected
                        && values(host).contains("Anthropic (official login)")
                        && !values(host).contains("openai")
                }
                try await wait("handoff submit enabled") {
                    nodes(host).contains {
                        (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                            || attribute("accessibilityLabel", $0) as? String == "Hand Off")
                            && action("isAccessibilityEnabled", on: $0)
                    }
                }
                let createHandoff = try #require(nodes(host).first {
                    (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Hand Off")
                        && action("isAccessibilityEnabled", on: $0)
                })
                #expect(action("accessibilityPerformPress", on: createHandoff))
                try await wait("submitted cross-agent handoff") { submissions.count == 4 }
                #expect(submissions[3].useContextFork == nil)
                #expect(submissions[3].targetPluginID == "claude-code")
                #expect(submissions[3].targetProviderID == "anthropic")
            }

            // 4. Antigravity managed-account same-root Fork (`google:g1`): selects `Google · Gravtice`,
            //    hides ADC & CLI options, and submits source-inheriting Fork without cross-account override.
            do {
                let source = try #require(AgentForkSource(pane: .init(
                    paneId: "%33", sessionName: "fixture", currentPath: "/repo",
                    agentSession: .init(paneId: "%33", pluginID: "antigravity"), claudeSessionID: UUID().uuidString
                )))
                let prep = AgentForkPreparation(
                    source: source,
                    worktree: nil,
                    providers: agyProviders,
                    sourceSettings: .init(providerID: "google:g1", modelSelection: nil)
                )
                var submitted: ForkAgentSession?
                let config = AgentForkConfiguration(sources: [source], prepare: { _ in prep }, fork: { submitted = $0 })
                let host = NSHostingView(rootView: AgentForkPanel(configuration: config).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 950), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer { window.close() }

                try await wait("managed account selected") { values(host).contains("Google · Gravtice") }
                let titles = try await inspectMenuTitles(identifier: "agentFork.provider", in: host)
                #expect(titles.contains("Google · Gravtice"))
                #expect(!titles.contains("Current CLI configuration"))
                #expect(!titles.contains("Source CLI configuration"))
                #expect(!titles.contains { $0.contains("Application Default Credentials") })

                let name = try #require(nodes(host).first { $0 is NSTextField && attribute("accessibilityLabel", $0) as? String == "Fork Name" } as? NSTextField)
                name.stringValue = "agy-managed-same-root"
                name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
                try await wait("case4 submit enabled") {
                    nodes(host).contains {
                        (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                            || attribute("accessibilityLabel", $0) as? String == "Fork")
                            && action("isAccessibilityEnabled", on: $0)
                    }
                }
                let create = try #require(nodes(host).first {
                    (attribute("accessibilityIdentifier", $0) as? String == "agentFork.create"
                        || attribute("accessibilityLabel", $0) as? String == "Fork")
                        && action("isAccessibilityEnabled", on: $0)
                })
                #expect(action("accessibilityPerformPress", on: create))
                try await wait("submitted") { submitted != nil }
                #expect(submitted?.inheritsSourceConfiguration == true)
                #expect(submitted?.targetProviderID == nil)
            }
        }

        @Test("R02 & R05: Workflow Auto-create keeps Engine default picker for single-provider Antigravity and scopes ADC fallback name to Antigravity")
        func workflowAutoCreateKeepsEngineDefaultAndScopesADCFallback() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let hostID = UUID()
            let role = AgentWorkflowParticipant(agentInstanceID: UUID(), name: "Worker")
            let catalog = AgentWorkflowLaunchCatalog(
                engines: [
                    .init(
                        id: "antigravity",
                        name: "Antigravity CLI",
                        providers: [.init(id: "google", name: "Google (official login)")],
                        defaultProviderID: nil
                    ),
                    .init(
                        id: "codex",
                        name: "Codex",
                        providers: [.init(id: "openai", name: "OpenAI (official login)")],
                        defaultProviderID: nil
                    ),
                ],
                sessions: []
            )
            let endpoint = AgentWorkflowEndpoint(
                id: "local",
                name: "Local",
                connected: { true },
                supported: { true },
                perform: { _ in
                    var response = AgentWorkflowResponse(hostID: hostID)
                    response.launchCatalog = catalog
                    return response
                }
            )

            // 1. Fresh Antigravity with only `[google]` still renders `workflow-autocreate-provider` showing "Engine default".
            do {
                let initial = AgentWorkflowAgentLaunchSpec(
                    pluginID: "antigravity",
                    providerID: nil,
                    destination: .newRoom,
                    workingDirectory: "/repo"
                )
                let host = NSHostingView(rootView: AgentWorkflowAutoCreateRoleView(
                    endpoint: endpoint,
                    hostID: hostID,
                    role: role,
                    initial: initial,
                    onSave: { _ in }
                ).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 520, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer { window.close() }

                try await wait("antigravity provider picker shown") {
                    nodes(host).contains { attribute("accessibilityIdentifier", $0) as? String == "workflow-autocreate-provider" }
                }
                let picker = try #require(nodes(host).first { attribute("accessibilityIdentifier", $0) as? String == "workflow-autocreate-provider" })
                #expect(attribute("accessibilityValue", picker) as? String == "Engine default")
            }

            // 2. Codex with deleted custom provider `"adc"` renders `"adc"` (NOT Google ADC).
            do {
                let initial = AgentWorkflowAgentLaunchSpec(
                    pluginID: "codex",
                    providerID: "adc",
                    destination: .newRoom,
                    workingDirectory: "/repo"
                )
                let host = NSHostingView(rootView: AgentWorkflowAutoCreateRoleView(
                    endpoint: endpoint,
                    hostID: hostID,
                    role: role,
                    initial: initial,
                    onSave: { _ in }
                ).environment(\.scenePhase, .active))
                host.sizingOptions = []
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 520, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer { window.close() }

                try await wait("codex adc fallback shown") {
                    nodes(host).contains { attribute("accessibilityIdentifier", $0) as? String == "workflow-autocreate-provider" }
                }
                let picker = try #require(nodes(host).first { attribute("accessibilityIdentifier", $0) as? String == "workflow-autocreate-provider" })
                #expect(attribute("accessibilityValue", picker) as? String == "adc")
            }
        }

        private func wait(_ stage: String, _ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw AgentForkError("Fork panel did not update: \(stage).")
        }

        private func attribute(_ name: String, _ node: NSObject) -> Any? {
            let selector = NSSelectorFromString(name)
            return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
        }

        private func action(_ name: String, on node: NSObject) -> Bool {
            let selector = NSSelectorFromString(name)
            guard node.responds(to: selector), let implementation = node.method(for: selector) else { return false }
            let call = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
            return call(node, selector)
        }

        private func nodes(_ root: NSObject) -> [NSObject] {
            var queue = [root], result: [NSObject] = [], seen: Set<ObjectIdentifier> = []
            while !queue.isEmpty {
                let node = queue.removeFirst()
                guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                result.append(node)
                queue += attribute("accessibilityChildren", node) as? [NSObject] ?? []
                queue += (node as? NSView)?.subviews ?? []
            }
            return result
        }

        private func values(_ root: NSObject) -> [String] {
            nodes(root).flatMap { [attribute("accessibilityValue", $0), attribute("accessibilityLabel", $0)].compactMap { $0 as? String } }
        }
    }
#endif
