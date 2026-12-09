import CtrlxCommon
import Dependencies
import Foundation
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
}
