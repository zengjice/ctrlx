@testable import CtrlxCore
import CtrlxCommon
import Dependencies
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

struct SettingsSearchTests {
    @Test("Search accepts setting names, aliases and Chinese keywords", arguments: [
        ("font", SettingsTab.appearance, SettingsSection.terminalAppearance),
        ("字体", .appearance, .terminalAppearance),
        ("terminal colors", .appearance, .appAppearance),
        ("solarized", .appearance, .appAppearance),
        ("app appearance", .appearance, .appAppearance),
        ("Agent Chat", .appearance, .agentChat),
        ("双视图", .appearance, .agentChat),
        ("休眠", .general, .behavior),
        ("Open Quick Fork in split tab", .general, .behavior),
        ("Quick Fork", .general, .behavior),
        ("快速 分屏", .general, .behavior),
        ("分栏 fork", .general, .behavior),
        ("tmux socket", .general, .tmux),
        ("provider", .agents, .agentProviders),
        ("yolo", .agents, .agentBehavior),
        ("自动批准", .agents, .agentBehavior),
        ("自动重试", .workflow, .workflowRetry),
        ("workflow retry", .workflow, .workflowRetry),
        ("workflow agent types", .workflow, .workflowRetry),
        ("agy location", .workflow, .workflowRetry),
        ("404", .workflow, .workflowRetry),
        ("NOT_FOUND", .workflow, .workflowRetry),
        ("Entity not found", .workflow, .workflowRetry),
        ("Requested entity was not found", .workflow, .workflowRetry),
        ("实体未找到", .workflow, .workflowRetry),
        ("未找到", .workflow, .workflowRetry),
        ("无限", .workflow, .workflowRetry),
        ("retry count", .workflow, .workflowRetry),
        ("stream disconnected before completion: response.failed event received", .workflow, .workflowRetry),
        ("stream disconnected before completion: stream closed before response.completed", .workflow, .workflowRetry),
        ("stream closed before response.completed", .workflow, .workflowRetry),
        ("断流", .workflow, .workflowRetry),
        ("telemetry", .agents, .agentAdvanced),
        ("  LOG   level  ", .agents, .agentAdvanced),
        ("reconnect", .relay, .reconnection),
        ("Server URL", .relay, .relay),
        ("Relay Authorization", .relay, .relayAuthorization),
        ("access key", .relay, .relayAccess),
        ("Remote Hosts Relay Traffic", .relay, .relayAccess),
        ("CLI update", .agents, .agentCLI),
        ("CtrlX Plugin", .agents, .agentStatus),
        ("Plugin Updates", .agents, .agentUpdates),
        ("缓存", .cache, .cache),
        ("cache path", .cache, .cache),
        ("快捷键", .keyboardShortcuts, .shortcuts),
        ("Fork in Place", .keyboardShortcuts, .shortcuts),
        ("Orbie Global Shortcut", .keyboardShortcuts, .orbie),
        ("Recent Rooms", .sidebarLayout, .sidebarRecentRooms),
        ("recent retention", .sidebarLayout, .sidebarRecentRooms),
        ("保留时间", .sidebarLayout, .sidebarRecentRooms),
        ("最近房间", .sidebarLayout, .sidebarRecentRooms),
        ("最近分区", .sidebarLayout, .sidebarRecentRooms),
        ("最近 保留", .sidebarLayout, .sidebarRecentRooms),
        ("Swift Build Queue", .general, .swiftBuildQueue),
        ("编译队列", .general, .swiftBuildQueue),
        ("并行度", .general, .swiftBuildQueue),
        ("编译线程", .general, .swiftBuildQueue),
        ("xcodebuild", .general, .swiftBuildQueue),
    ])
    func destinations(query: String, tab: SettingsTab, section: SettingsSection) throws {
        let result = try #require(SettingsSearchItem.matching(query).first)
        #expect(result.tab == tab)
        #expect(result.section == section)
    }

    @Test("Empty, whitespace-only and unrelated searches have no matches")
    func emptySearches() {
        for query in ["", " \n ", "not-a-setting-87492"] {
            #expect(SettingsSearchItem.matching(query).isEmpty)
        }
    }

    @Test("Search results have unique stable identities and cover every Settings page")
    func catalogCoverage() {
        let items = SettingsSearchItem.all
        #expect(Set(items.map(\.id)).count == items.count)
        let tabs: [SettingsTab] = [.general, .appearance, .keyboardShortcuts, .browser, .cache, .sidebarLayout, .editors, .relay, .remoteAccess, .remoteHosts, .quickPhraseSync, .voiceInput, .agents, .workflow, .feishu, .about]
        for tab in tabs {
            #expect(items.contains { $0.tab == tab })
        }
    }

    @Test("Searching a shortcut targets its row on the unified page")
    func shortcutRow() throws {
        let item = try #require(SettingsSearchItem.matching("Fork in Place").first)
        #expect(item.tab == .keyboardShortcuts)
        #expect(item.shortcut == .fork)
    }

    @Test("Searching voice debug log keywords targets the Voice Input diagnostics section")
    func voiceDebugSearch() throws {
        for query in ["voice debug", "copy banner", "jsonl", "语音 日志", "语音日志", "语音调试日志", "调试日志", "复制横幅"] {
            let item = try #require(SettingsSearchItem.matching(query).first)
            #expect(item.tab == .voiceInput)
            #expect(item.section == .voiceDebugDiagnostics)
        }
        for query in ["Voice Input", "语音输入"] {
            let item = try #require(SettingsSearchItem.matching(query).first)
            #expect(item.tab == .voiceInput)
            #expect(item.section == .voiceInput)
        }
    }

    @MainActor
    @Test("Open Quick Fork in split tab defaults to false and persists across AppSettings reloads")
    func quickForkSplitSettingDefaultAndPersistence() {
        let preferences = PreferencesService.inMemory()
        withDependencies {
            $0[PreferencesService.self] = preferences
        } operation: {
            let initial = AppSettings()
            #expect(!initial.openQuickForkInSplit)

            initial.openQuickForkInSplit = true
            #expect(AppSettings().openQuickForkInSplit)

            initial.openQuickForkInSplit = false
            #expect(!AppSettings().openQuickForkInSplit)
        }
    }
}
