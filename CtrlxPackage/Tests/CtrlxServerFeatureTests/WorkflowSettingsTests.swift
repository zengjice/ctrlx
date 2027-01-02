@testable import CtrlxCore
import AppKit
import CtrlxCommon
import Dependencies
import Foundation
import SwiftUI
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
struct WorkflowSettingsTests {
    @Test
    func retryLimitsPersistPerRuleAndDefaultsPreserveExistingInstalls() throws {
        let preferences = PreferencesService.inMemory()
        try withDependencies {
            $0[PreferencesService.self] = preferences
        } operation: {
            let settings = AppSettings()
            #expect(AgentWorkflowRetryRule.allCases.allSatisfy { settings.workflowRetryLimit(for: $0) == 3 })
            settings.setWorkflowRetryLimit(8, for: .connection)
            settings.setWorkflowRetryLimit(nil, for: .antigravityNetwork)
            settings.workflowRetryLimits["future-rule"] = 9
            let reopened = AppSettings()
            #expect(reopened.workflowRetryLimit(for: .connection) == 8)
            #expect(reopened.workflowRetryLimit(for: .antigravityNetwork) == nil)
            #expect(reopened.workflowRetryLimit(for: .timeout) == 3)
            #expect(reopened.workflowRetryLimits["future-rule"] == 9)
            let data = try #require(preferences.data(AppSettings.Keys.workflowRetryLimits.rawValue))
            #expect(try JSONDecoder().decode([String: Int].self, from: data)["antigravityNetwork"] == 0)
            reopened.workflowRetryLimits = [:]
            #expect(AppSettings().workflowRetryConfiguration == .init())
            reopened.workflowRetryLimits["connection"] = -1
            #expect(AppSettings().workflowRetryLimit(for: .connection) == 3)
            reopened.setWorkflowRetryLimit(-2, for: .connection)
            #expect(reopened.workflowRetryLimit(for: .connection) == 1)
        }
    }

    @Test(arguments: [3, 8, 0])
    func retryLimitControlsFitTheSettingsRow(limit: Int) async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            _ = NSApplication.shared
            let settings = AppSettings()
            settings.setWorkflowRetryLimit(limit == 0 ? nil : limit, for: .connection)
            let host = NSHostingView(rootView: Form {
                WorkflowRetryLimitView(rule: .connection)
            }.formStyle(.grouped).frame(width: 500, height: 120).environment(settings))
            host.setFrameSize(.init(width: 500, height: 120))
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width <= 500 && host.fittingSize.height <= 120)
            if let folder = ProcessInfo.processInfo.environment["CTRLX_SETTINGS_UI_SNAPSHOTS"] {
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("retry-limit-\(limit).png"))
            }
        }
    }

    @Test
    func existingInstallDefaultsAndSavedOverrides() throws {
        let preferences = PreferencesService.inMemory()
        try withDependencies {
            $0[PreferencesService.self] = preferences
        } operation: {
            let settings = AppSettings()
            #expect(settings.enabledWorkflowRetryRules == AgentWorkflowRetryRule.defaultEnabled)
            #expect(settings.isWorkflowRetryEnabled(.antigravityNetwork))
            #expect(settings.isWorkflowRetryEnabled(.antigravityNotFound))
            #expect(!settings.isWorkflowRetryEnabled(.antigravityLocation))
            settings.setWorkflowRetryEnabled(false, for: .connection)
            settings.setWorkflowRetryEnabled(false, for: .antigravityNotFound)
            settings.setWorkflowRetryEnabled(true, for: .antigravityLocation)
            settings.workflowRetryRuleOverrides["future-rule"] = false

            let reopened = AppSettings()
            #expect(!reopened.isWorkflowRetryEnabled(.connection))
            #expect(!reopened.isWorkflowRetryEnabled(.antigravityNotFound))
            #expect(reopened.isWorkflowRetryEnabled(.timeout))
            #expect(reopened.isWorkflowRetryEnabled(.antigravityLocation))
            #expect(reopened.workflowRetryRuleOverrides["future-rule"] == false)
            let data = try #require(preferences.data(AppSettings.Keys.workflowRetryRuleOverrides.rawValue))
            #expect(try JSONDecoder().decode([String: Bool].self, from: data)["connection"] == false)
            #expect(try JSONDecoder().decode([String: Bool].self, from: data)["antigravityNotFound"] == false)

            reopened.workflowRetryRuleOverrides = [:]
            #expect(AppSettings().enabledWorkflowRetryRules == AgentWorkflowRetryRule.defaultEnabled)
            #expect(AppSettings().isWorkflowRetryEnabled(.antigravityNotFound))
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

    @Test("D2: Upgrading an install where all legacy retry rules were disabled enables antigravityNotFound by default without changing legacy choices")
    func upgradeFromAllLegacyRulesDisabledEnablesAntigravityNotFoundByDefault() throws {
        let preferences = PreferencesService.inMemory()
        let legacyDisabled: [String: Bool] = [
            "connection": false,
            "timeout": false,
            "temporaryService": false,
            "rateLimit": false,
            "antigravityNetwork": false,
            "antigravityLocation": false,
        ]
        try preferences.setData(JSONEncoder().encode(legacyDisabled), AppSettings.Keys.workflowRetryRuleOverrides.rawValue)
        withDependencies {
            $0[PreferencesService.self] = preferences
        } operation: {
            let settings = AppSettings()
            #expect(settings.enabledWorkflowRetryRules == [.antigravityNotFound])
            #expect(settings.isWorkflowRetryEnabled(.antigravityNotFound))
            #expect(settings.workflowRetryLimit(for: .antigravityNotFound) == 3)
            #expect(settings.workflowRetryAgentTypes(for: .antigravityNotFound) == nil)
            for legacy in AgentWorkflowRetryRule.allCases where legacy != .antigravityNotFound {
                #expect(!settings.isWorkflowRetryEnabled(legacy))
            }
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

    @Test
    func stallWatchdogSettingsPersistClampAndRestoreDefaults() {
        let preferences = PreferencesService.inMemory()
        withDependencies {
            $0[PreferencesService.self] = preferences
        } operation: {
            let settings = AppSettings()
            #expect(settings.workflowStallCheckInEnabled == true)
            #expect(settings.workflowStallBackgroundMinutes == AgentWorkflowStallConfiguration.defaultBackgroundSilenceMinutes)
            #expect(settings.workflowStallGeneralMinutes == AgentWorkflowStallConfiguration.defaultGeneralSilenceMinutes)
            #expect(settings.workflowStallMaxCheckIns == AgentWorkflowStallConfiguration.defaultMaxCheckIns)
            #expect(settings.workflowStallConfiguration == .init())

            settings.workflowStallCheckInEnabled = false
            settings.workflowStallBackgroundMinutes = 0
            settings.workflowStallGeneralMinutes = 999
            settings.workflowStallMaxCheckIns = 99
            #expect(settings.workflowStallBackgroundMinutes == AgentWorkflowStallConfiguration.minimumSilenceMinutes)
            #expect(settings.workflowStallGeneralMinutes == AgentWorkflowStallConfiguration.maximumSilenceMinutes)
            #expect(settings.workflowStallMaxCheckIns == AgentWorkflowStallConfiguration.maximumCheckIns)

            let reopened = AppSettings()
            #expect(reopened.workflowStallCheckInEnabled == false)
            #expect(reopened.workflowStallBackgroundMinutes == AgentWorkflowStallConfiguration.minimumSilenceMinutes)
            #expect(reopened.workflowStallGeneralMinutes == AgentWorkflowStallConfiguration.maximumSilenceMinutes)
            #expect(reopened.workflowStallMaxCheckIns == AgentWorkflowStallConfiguration.maximumCheckIns)
            #expect(reopened.workflowStallConfiguration == .init(
                isEnabled: false,
                backgroundSilenceSeconds: TimeInterval(AgentWorkflowStallConfiguration.minimumSilenceMinutes * 60),
                generalSilenceSeconds: TimeInterval(AgentWorkflowStallConfiguration.maximumSilenceMinutes * 60),
                maxCheckIns: AgentWorkflowStallConfiguration.maximumCheckIns
            ))

            reopened.restoreWorkflowStallDefaults()
            #expect(AppSettings().workflowStallConfiguration == .init())
            #expect(AppSettings().workflowStallMaxCheckIns == 4)
            #expect(AppSettings().workflowStallConfiguration.effectiveHardMaxCheckIns == 20)
        }
    }

    @Test
    func stallWatchdogUpgradePreservesExplicitMaxCheckInsOverride() {
        let preferences = PreferencesService.inMemory()
        preferences.setInt(2, "workflowStallMaxCheckIns")
        withDependencies {
            $0[PreferencesService.self] = preferences
        } operation: {
            let upgraded = AppSettings()
            #expect(upgraded.workflowStallMaxCheckIns == 2)
            #expect(upgraded.workflowStallConfiguration.effectiveMaxCheckIns == 2)
            #expect(upgraded.workflowStallConfiguration.effectiveHardMaxCheckIns == 20)
        }

        let alertOnlyPrefs = PreferencesService.inMemory()
        alertOnlyPrefs.setInt(0, "workflowStallMaxCheckIns")
        withDependencies {
            $0[PreferencesService.self] = alertOnlyPrefs
        } operation: {
            let alertOnly = AppSettings()
            #expect(alertOnly.workflowStallMaxCheckIns == 0)
            #expect(alertOnly.workflowStallConfiguration.effectiveHardMaxCheckIns == 0)
        }
    }
}
