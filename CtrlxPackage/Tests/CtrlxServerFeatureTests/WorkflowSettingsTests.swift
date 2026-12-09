import AppKit
import CtrlxCommon
import Dependencies
import Foundation
import SwiftUI
import Testing
@testable import CtrlxServerFeature

@MainActor
struct WorkflowSettingsTests {
    @Test
    func existingInstallDefaultsAndSavedOverrides() throws {
        let preferences = PreferencesService.inMemory()
        try withDependencies {
            $0[PreferencesService.self] = preferences
        } operation: {
            let settings = AppSettings()
            #expect(settings.enabledWorkflowRetryRules == AgentWorkflowRetryRule.defaultEnabled)
            #expect(settings.isWorkflowRetryEnabled(.antigravityNetwork))
            #expect(!settings.isWorkflowRetryEnabled(.antigravityLocation))
            settings.setWorkflowRetryEnabled(false, for: .connection)
            settings.setWorkflowRetryEnabled(true, for: .antigravityLocation)
            settings.workflowRetryRuleOverrides["future-rule"] = false

            let reopened = AppSettings()
            #expect(!reopened.isWorkflowRetryEnabled(.connection))
            #expect(reopened.isWorkflowRetryEnabled(.timeout))
            #expect(reopened.isWorkflowRetryEnabled(.antigravityLocation))
            #expect(reopened.workflowRetryRuleOverrides["future-rule"] == false)
            let data = try #require(preferences.data(AppSettings.Keys.workflowRetryRuleOverrides.rawValue))
            #expect(try JSONDecoder().decode([String: Bool].self, from: data)["connection"] == false)

            reopened.workflowRetryRuleOverrides = [:]
            #expect(AppSettings().enabledWorkflowRetryRules == AgentWorkflowRetryRule.defaultEnabled)
        }
    }

    @Test
    func noSelectedRulesRemainsDisabledAfterRestart() {
        withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let settings = AppSettings()
            for rule in AgentWorkflowRetryRule.allCases {
                settings.setWorkflowRetryEnabled(false, for: rule)
            }
            #expect(AppSettings().enabledWorkflowRetryRules.isEmpty)
        }
    }

    @Test
    func legacyChoicesAndAgentScopesPersistIndependently() throws {
        let preferences = PreferencesService.inMemory()
        try preferences.setData(JSONEncoder().encode(["connection": false, "antigravityLocation": true]), AppSettings.Keys.workflowRetryRuleOverrides.rawValue)
        try withDependencies {
            $0[PreferencesService.self] = preferences
        } operation: {
            let settings = AppSettings()
            #expect(!settings.isWorkflowRetryEnabled(.connection))
            #expect(settings.isWorkflowRetryEnabled(.antigravityLocation))
            #expect(AgentWorkflowRetryRule.allCases.allSatisfy { settings.workflowRetryAgentTypes(for: $0) == nil })
            settings.setWorkflowRetryAgentTypes(["codex", "removed-plugin"], for: .antigravityLocation)
            settings.setWorkflowRetryAgentTypes([], for: .rateLimit)
            settings.workflowRetryAgentTypes["future-rule"] = ["future-plugin"]

            let reopened = AppSettings()
            #expect(reopened.workflowRetryAgentTypes(for: .antigravityLocation) == ["codex", "removed-plugin"])
            #expect(reopened.workflowRetryAgentTypes(for: .rateLimit) == [])
            #expect(reopened.workflowRetryAgentTypes(for: .timeout) == nil)
            #expect(reopened.workflowRetryAgentTypes["future-rule"] == ["future-plugin"])
            #expect(reopened.workflowRetryConfiguration.enabledRules(for: "codex").contains(.antigravityLocation))
            #expect(!reopened.workflowRetryConfiguration.enabledRules(for: "antigravity").contains(.antigravityLocation))
            #expect(!reopened.workflowRetryConfiguration.enabledRules(for: "codex").contains(.connection))
            reopened.workflowRetryRuleOverrides = [:]
            reopened.workflowRetryAgentTypes = [:]
            #expect(AppSettings().workflowRetryConfiguration == .init())
        }
    }

    @Test
    func individualAgentSelectionLeavesAllTypesAndAllButtonRestoresFutureTypes() {
        withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let settings = AppSettings()
            settings.setWorkflowRetryAgentSelected(false, pluginID: "codex", for: .connection, allPluginIDs: ["codex", "antigravity"])
            #expect(settings.workflowRetryAgentTypes(for: .connection) == ["antigravity"])
            #expect(!settings.workflowRetryConfiguration.enabledRules(for: "codex").contains(.connection))
            #expect(!settings.workflowRetryConfiguration.enabledRules(for: "future-plugin").contains(.connection))
            settings.setWorkflowRetryAgentSelected(true, pluginID: "codex", for: .connection, allPluginIDs: ["codex", "antigravity"])
            #expect(settings.workflowRetryAgentTypes(for: .connection) == ["codex", "antigravity"])
            settings.setWorkflowRetryAgentTypes(nil, for: .connection)
            #expect(settings.workflowRetryConfiguration.enabledRules(for: "future-plugin").contains(.connection))
            #expect(AppSettings().workflowRetryAgentTypes(for: .connection) == nil)
        }
    }

    @Test(arguments: ["all", "selected", "none"])
    func agentTypeControlsRenderWithoutGrowingTheSettingsPage(mode: String) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            _ = NSApplication.shared
            let settings = AppSettings()
            if mode != "all" {
                settings.setWorkflowRetryAgentTypes(mode == "selected" ? ["codex", "antigravity"] : [], for: .connection)
            }
            let agents: [AppCoordinator.AgentPluginEntry] = [
                .init(id: "codex", name: "Codex"), .init(id: "claude-code", name: "Claude Code"),
                .init(id: "antigravity", name: "Antigravity"), .init(id: "opencode", name: "OpenCode"),
                .init(id: "pi", name: "Pi"), .init(id: "traex", name: "Traex"), .init(id: "external", name: "External plugin"),
            ]
            let host = NSHostingView(rootView: Form {
                WorkflowRetryAgentTypesView(rule: .connection, agents: agents)
            }.formStyle(.grouped).frame(width: 500, height: 240).environment(settings))
            host.setFrameSize(.init(width: 500, height: 240))
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width <= 500 && host.fittingSize.height <= 240)
            if let folder = ProcessInfo.processInfo.environment["CTRLX_SETTINGS_UI_SNAPSHOTS"] {
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("agent-types-\(mode).png"))
            }
        }
    }
}
