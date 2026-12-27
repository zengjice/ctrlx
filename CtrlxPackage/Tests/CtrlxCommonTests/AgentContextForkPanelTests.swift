#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import SwiftUI
    import Testing
    @testable import CtrlxCommon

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
                    || attribute("accessibilityLabel", $0) as? String == "Choose Other Directory")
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
            #expect(!values(sheetView).contains("Loading directories…"))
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
            #expect(listRequests.last == ListRoomDirectories(path: "/repo/child-0/", includeHidden: false))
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
                init(_ targetTitle: String) { self.targetTitle = targetTitle }
                @objc func opened(_ notification: Notification) {
                    guard let menu = notification.object as? NSMenu,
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
