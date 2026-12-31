@testable import CtrlxCore
import AppKit
import CtrlxCommon
import Dependencies
import SwiftUI
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct AppearanceSettingsTests {
    @Test("Experimental Agent Chat is opt-in, persists locally and can be toggled in Appearance")
    func experimentalAgentChat() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let app = NSApplication.shared
            app.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let settings = AppSettings()
            #expect(!settings.experimentalAgentChatEnabled)
            let host = NSHostingView(rootView: AppearanceSettingsView().environment(settings))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 640, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.contentView = nil
                window.close()
            }
            let toggle = try await element("settings-experimental-agent-chat", in: host)
            _ = press(toggle)
            #expect(settings.experimentalAgentChatEnabled && AppSettings().experimentalAgentChatEnabled)
            _ = try press(await element("settings-experimental-agent-chat", in: host))
            #expect(!settings.experimentalAgentChatEnabled && !AppSettings().experimentalAgentChatEnabled)
        }
    }

    @Test("One preset pairs app appearance and terminal colors", arguments: [
        (AppearancePreset.light, AppearanceMode.light, TerminalTheme.codexLight),
        (.dark, .dark, .anysphereDark),
        (.solarizedLight, .light, .solarizedLight),
        (.solarizedDark, .dark, .solarizedDark),
    ])
    func pairedColors(preset: AppearancePreset, mode: AppearanceMode, theme: TerminalTheme) {
        #expect(preset.appearanceMode == mode)
        for system in [ColorScheme.light, .dark] {
            #expect(preset.terminalTheme(for: system) == theme)
        }
        #expect(AppearancePreset.system.appearanceMode == .system)
        #expect(AppearancePreset.system.terminalTheme(for: .light) == .codexLight)
        #expect(AppearancePreset.system.terminalTheme(for: .dark) == .anysphereDark)
    }

    @Test("Legacy settings migrate once, preserving chosen palettes and font settings", arguments: [
        (nil, nil, AppearancePreset.system),
        (AppearanceMode.light, nil, .light),
        (.dark, nil, .dark),
        (.system, TerminalTheme.defaultDark, .system),
        (.light, .defaultDark, .light),
        (.dark, .defaultLight, .light),
        (.dark, .codexLight, .light),
        (.light, .anysphereDark, .dark),
        (.dark, .solarizedLight, .solarizedLight),
        (.light, .solarizedDark, .solarizedDark),
    ] as [(AppearanceMode?, TerminalTheme?, AppearancePreset)])
    func migration(mode: AppearanceMode?, theme: TerminalTheme?, expected: AppearancePreset) {
        let preferences = PreferencesService.inMemory()
        preferences.setString(mode?.rawValue, AppSettings.Keys.appearanceMode.rawValue)
        preferences.setString(theme?.rawValue, AppSettings.Keys.theme.rawValue)
        preferences.setString("Menlo", AppSettings.Keys.fontName.rawValue)
        preferences.setDouble(16, AppSettings.Keys.fontSize.rawValue)
        withDependencies {
            $0[PreferencesService.self] = preferences
        } operation: {
            let settings = AppSettings()
            #expect(settings.appearancePreset == expected)
            #expect(preferences.string(AppSettings.Keys.appearancePreset.rawValue) == expected.rawValue)
            #expect(settings.fontName == "Menlo")
            #expect(settings.fontSize == 16)
            preferences.setString(TerminalTheme.solarizedDark.rawValue, AppSettings.Keys.theme.rawValue)
            #expect(AppSettings().appearancePreset == expected)
        }
    }

    @Test("Each unified choice persists independently of legacy keys", arguments: AppearancePreset.allCases)
    func persistence(preset: AppearancePreset) {
        withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let previous = NSApp?.appearance
            defer { NSApp?.appearance = previous }
            let settings = AppSettings()
            settings.appearancePreset = preset
            #expect(AppSettings().appearancePreset == preset)
        }
    }

    @Test("System appearance changes update terminal colors without replacing the saved System choice")
    func followSystem() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let app = NSApplication.shared
            let previous = app.appearance
            defer { app.appearance = previous }
            let settings = AppSettings()
            settings.applyAppearance()
            #expect(app.appearance == nil)
            for (name, expected) in [(NSAppearance.Name.darkAqua, TerminalTheme.anysphereDark), (.aqua, .codexLight), (.darkAqua, .anysphereDark)] {
                // Change only this test application's effective appearance, never the user's system setting.
                app.appearance = NSAppearance(named: name)
                for _ in 0..<100 where settings.theme != expected {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(settings.theme == expected)
                #expect(settings.appearancePreset == .system)
                #expect(AppSettings().appearancePreset == .system)
            }
        }
    }

    @Test("All five preview cards update both colors and remain within the Settings page")
    func nativeSelection() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let app = NSApplication.shared
            let previous = app.appearance
            app.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let settings = AppSettings()
            settings.fontName = "Menlo"
            settings.fontSize = 14
            let host = NSHostingView(rootView: AppearanceSettingsView().environment(settings))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 540, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
                app.appearance = previous
            }
            for width in [480, 640] {
                window.setContentSize(.init(width: width, height: 560))
                for preset in AppearancePreset.allCases {
                    let button = try await element("appearance-preset-\(preset.rawValue)", in: host)
                    #expect(press(button))
                    #expect(settings.appearancePreset == preset)
                    #expect(app.appearance?.name == preset.appearanceMode.nsAppearance?.name)
                    try await Task.sleep(for: .milliseconds(50))
                    let preview = try await element("settings-terminal-preview", in: host)
                    #expect(preview.perform(NSSelectorFromString("accessibilityLabel"))?.takeUnretainedValue() as? String == "Terminal preview, Menlo, 14 points, \(settings.theme.rawValue)")
                    host.layoutSubtreeIfNeeded()
                    let frame = try accessibilityFrame(button)
                    let bounds = window.convertToScreen(host.convert(host.bounds, to: nil))
                    #expect(frame.minX >= bounds.minX && frame.maxX <= bounds.maxX)
                    #expect(settings.fontName == "Menlo" && settings.fontSize == 14)
                    if let folder = ProcessInfo.processInfo.environment["CTRLX_APPEARANCE_SNAPSHOTS"] {
                        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        try #require(bitmap.representation(using: .png, properties: [:]))
                            .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(preset.rawValue)-\(width).png"))
                    }
                }
            }
        }
    }

    private func element(_ id: String, in view: NSView) async throws -> NSObject {
        for _ in 0..<100 {
            var queue: [Any] = [view]
            while !queue.isEmpty {
                guard let node = queue.removeFirst() as? NSObject else { continue }
                let identifier = NSSelectorFromString("accessibilityIdentifier")
                if node.responds(to: identifier), node.perform(identifier)?.takeUnretainedValue() as? String == id {
                    return node
                }
                let children = NSSelectorFromString("accessibilityChildren")
                if node.responds(to: children) {
                    queue += node.perform(children)?.takeUnretainedValue() as? [Any] ?? []
                }
                queue += (node as? NSView)?.subviews ?? []
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw MissingControl(id: id)
    }

    private func press(_ node: NSObject) -> Bool {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard node.responds(to: selector), let implementation = node.method(for: selector) else { return false }
        return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(node, selector)
    }

    private func accessibilityFrame(_ node: NSObject) throws -> CGRect {
        let selector = NSSelectorFromString("accessibilityFrame")
        let implementation = try #require(node.method(for: selector))
        return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(node, selector)
    }

    private struct MissingControl: Error { let id: String }
}
