import AppKit
import Carbon
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import Observation
import Testing
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct OrbieHotkeyTests {
    @Test
    func notificationSelectsTheRequestedChatIncludingRepeatedTaps() {
        withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let controller = OrbiePanelController(settings: AppSettings(), enabled: { true })
            var presented = 0
            controller.start { presented += 1 }
            controller.showConversation("orbiter")
            #expect(controller.selectedAgentID == "orbiter")
            let first = controller.navigationID
            #expect(controller.latestHistoryRequestID == first)
            controller.completeLatestHistoryRequest(UUID())
            #expect(controller.latestHistoryRequestID == first)
            controller.completeLatestHistoryRequest(first)
            #expect(controller.latestHistoryRequestID == nil)
            controller.showConversation(nil)
            #expect(controller.selectedAgentID == nil && controller.navigationID != first)
            let second = controller.navigationID
            controller.showConversation(nil)
            #expect(controller.navigationID != second && presented == 3)
            controller.completeLatestHistoryRequest(second)
            #expect(controller.latestHistoryRequestID == controller.navigationID)
            controller.completeLatestHistoryRequest(controller.navigationID)
            controller.dismiss(restoreFocus: false)
            let navigation = controller.navigationID
            controller.show()
            #expect(controller.navigationID == navigation && controller.latestHistoryRequestID == nil)
            controller.stop()
        }
    }

    @Test
    func manualSelectionCancelsPendingNavigationButIdentityResolutionKeepsIt() {
        withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            let controller = OrbiePanelController(settings: AppSettings(), enabled: { true })
            controller.requestConversation("creation/expert")
            let request = controller.navigationID
            controller.resolveSelectedAgentID("expert")
            #expect(controller.selectedAgentID == "expert" && controller.latestHistoryRequestID == request)
            controller.selectedAgentID = nil
            controller.selectedAgentID = "expert"
            controller.completeLatestHistoryRequest(request)
            #expect(controller.latestHistoryRequestID == nil)
        }
    }

    @Test
    func attachmentPreservesUserWindowSize() {
        withDependencies { $0[PreferencesService.self] = .inMemory() } operation: {
            _ = NSApplication.shared
            let controller = OrbiePanelController(settings: AppSettings(), enabled: { true })
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 680), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let original = window.frame
            controller.attach(window)
            #expect(window.frame == original)
            window.setContentSize(.init(width: 900, height: 740))
            let resized = window.frame
            controller.attach(window)
            #expect(window.frame == resized && window.level == .floating)
        }
    }

    @Observable
    final class Enabled { var value = true }
    final private class Backend {
        var installed: [OrbieShortcut] = []
        var cancelled = 0
        var action: (@MainActor @Sendable () -> Void)?
        var fail = false
    }

    @Test
    func shortcutValidationAllowsOneOrMoreModifiers() {
        let good = OrbieShortcut(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(controlKey | optionKey), keyLabel: "K")
        #expect(OrbieShortcut(rawValue: good.rawValue) == good)
        #expect(good.label == "⌃⌥K")
        for modifiers in [cmdKey, controlKey, optionKey, shiftKey, cmdKey | shiftKey] {
            let shortcut = OrbieShortcut(keyCode: good.keyCode, modifiers: UInt32(modifiers), keyLabel: "K")
            #expect(shortcut.isValid)
            #expect(OrbieShortcut(rawValue: shortcut.rawValue) == shortcut)
        }
        for modifiers in [0, alphaLock] {
            #expect(!OrbieShortcut(keyCode: good.keyCode, modifiers: UInt32(modifiers), keyLabel: "K").isValid)
        }
        for code in [kVK_Escape, kVK_Return, kVK_Delete, kVK_F1] {
            #expect(!OrbieShortcut(keyCode: UInt32(code), modifiers: good.modifiers, keyLabel: "Key").isValid)
        }
        #expect(OrbieShortcut(rawValue: "40:4352:") == nil)
        #expect(OrbieShortcut(rawValue: "garbage") == nil)
    }

    @Test
    func oneRegistrationTracksSettingAndFeatureLifetimeAndKeepsMenuOnConflict() async {
        let backend = Backend(), enabled = Enabled()
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[OrbieHotkeyClient.self] = .init(register: { shortcut, action in
                if backend.fail {
                    throw AgentWorkflowError("Shortcut conflict")
                }
                backend.installed.append(shortcut)
                backend.action = action
                return OrbieHotkeyRegistration { backend.cancelled += 1 }
            })
        } operation: {
            let settings = AppSettings()
            let controller = OrbiePanelController(settings: settings, enabled: { enabled.value })
            var presented = 0
            controller.start { presented += 1 }
            controller.start { presented += 1 }
            #expect(backend.installed.isEmpty)
            let first = OrbieShortcut(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(controlKey), keyLabel: "K")
            settings.orbieShortcutRaw = first.rawValue
            for _ in 0..<100 {
                await Task.yield()
            }
            #expect(backend.installed == [first])
            backend.action?()
            #expect(presented == 1)
            backend.action?()
            #expect(presented == 1 && !controller.isVisible)
            enabled.value = false
            for _ in 0..<100 {
                await Task.yield()
            }
            #expect(backend.cancelled == 1)
            backend.action?()
            #expect(presented == 1)
            backend.fail = true
            enabled.value = true
            for _ in 0..<100 {
                await Task.yield()
            }
            #expect(controller.shortcutIssue == "Shortcut conflict")
            controller.show()
            #expect(presented == 2)
            controller.stop()
            settings.orbieShortcutRaw = nil
            for _ in 0..<100 {
                await Task.yield()
            }
            #expect(backend.installed.count == 1 && backend.cancelled == 1)
        }
    }

    @Test(arguments: [NSRect(x: 0, y: 0, width: 1_440, height: 875), NSRect(x: -1_920, y: 100, width: 1_920, height: 1_080), NSRect(x: 1_440, y: -900, width: 800, height: 600)])
    func panelRemainsInsideTheChosenDisplay(visible: NSRect) {
        let frame = OrbiePanelController.frame(size: .init(width: 900, height: 700), visibleFrame: visible)
        #expect(visible.contains(frame))
        #expect(frame.midX == visible.midX && frame.midY == visible.midY)
    }

    @Test("Existing global binding is retained and suspended while recording any application shortcut")
    func recordingSuspendsGlobalBinding() async {
        let preferences = PreferencesService.inMemory()
        let shortcut = OrbieShortcut(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(controlKey | optionKey), keyLabel: "K")
        preferences.setString(shortcut.rawValue, AppSettings.Keys.orbieShortcut.rawValue)
        let backend = Backend()
        await withDependencies {
            $0[PreferencesService.self] = preferences
            $0[OrbieHotkeyClient.self] = .init(register: { value, action in
                backend.installed.append(value)
                backend.action = action
                return OrbieHotkeyRegistration { backend.cancelled += 1 }
            })
        } operation: {
            let settings = AppSettings()
            #expect(settings.orbieShortcutRaw == shortcut.rawValue)
            let controller = OrbiePanelController(settings: settings, enabled: { true })
            var presented = 0
            controller.start { presented += 1 }
            settings.keyboardShortcuts.isRecording = true
            backend.action?()
            #expect(presented == 0)
            for _ in 0..<100 {
                await Task.yield()
            }
            #expect(backend.cancelled == 1)
            settings.keyboardShortcuts.isRecording = false
            for _ in 0..<100 {
                await Task.yield()
            }
            #expect(backend.installed == [shortcut, shortcut])
            controller.stop()
        }
    }
}
