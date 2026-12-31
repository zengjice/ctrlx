@testable import CtrlxCore
import AppKit
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import SwiftUI
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct TabSelectionAppearanceTests {
    @Test(arguments: [AppearancePreset.light, .dark, .solarizedLight, .solarizedDark])
    func selectedTabsKeepAnAccentUnderline(preset: AppearancePreset) throws {
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let settings = AppSettings()
            settings.appearancePreset = preset
            @MainActor
            func tab(selected: Bool, right: Bool = false) throws -> NSBitmapImageRep {
                try bitmap(Color.clear.frame(width: 120, height: 32)
                    .tabStripItemStyle(isSelected: selected, isOnRightSplit: right, isSplit: right)
                    .background(settings.theme.chromeBackgroundColor)
                    .environment(settings).environment(\.colorScheme, settings.theme.workspaceColorScheme).accentColor(appAccent))
            }
            let selected = try tab(selected: true)
            let idle = try tab(selected: false)
            let swatch = try bitmap(settings.theme.workspaceAccentColor.frame(width: 10, height: 10)
                .environment(\.colorScheme, settings.theme.workspaceColorScheme).accentColor(appAccent))
            let accent = try pixel(swatch, x: 0, y: 0)
            let x = selected.pixelsWide / 2
            let scale = selected.pixelsWide / 120
            let underlineRows = try (1...(3 * scale)).filter { offset in
                try pixel(selected, x: x, y: selected.pixelsHigh - offset) == accent
            }
            #expect(underlineRows.count >= 3 * scale - 1)
            let line = try pixel(selected, x: x, y: selected.pixelsHigh - scale)
            let background = try pixel(idle, x: x, y: idle.pixelsHigh - scale)
            #expect(contrast(line, background) >= 3)
            let split = try tab(selected: true, right: true)
            #expect(try pixel(split, x: 1, y: 20) != pixel(selected, x: 1, y: 20))
            #expect(try pixel(split, x: x, y: split.pixelsHigh - scale) == line)
        }
    }

    @Test(arguments: [ColorScheme.light, .dark], [false, true])
    func selectedGroupsHaveAVisibleCheckmark(scheme: ColorScheme, rightSide: Bool) throws {
        let selected = try bitmap(group(selected: true, rightSide: rightSide).environment(\.colorScheme, scheme))
        let idle = try bitmap(group(selected: false, rightSide: rightSide).environment(\.colorScheme, scheme))
        let scale = selected.pixelsWide / 280
        @MainActor
        func markPixels(_ bitmap: NSBitmapImageRep) throws -> Int {
            var count = 0
            for x in (12 * scale)..<(22 * scale) {
                for y in (15 * scale)..<(25 * scale) {
                    let color = try pixel(bitmap, x: x, y: y)
                    if scheme == .dark ? luminance(color) > 0.75 : luminance(color) < 0.2 {
                        count += 1
                    }
                }
            }
            return count
        }
        #expect(try markPixels(selected) >= markPixels(idle) + 3 * scale * scale)
    }

    @Test
    func appearanceEvidence() throws {
        guard let folder = ProcessInfo.processInfo.environment["CTRLX_TAB_SELECTION_EVIDENCE"] else { return }
        try withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let light = AppSettings(), dark = AppSettings()
            light.appearancePreset = .light
            dark.appearancePreset = .dark
            @MainActor
            func row(_ settings: AppSettings, title: String) -> some View {
                VStack(alignment: .leading, spacing: 16) {
                    Text(title).font(.headline).foregroundStyle(settings.theme.workspacePrimaryTextColor)
                    HStack(spacing: 0) {
                        Text("dev").padding(12).tabStripItemStyle(isSelected: false)
                        Text("review").padding(12).tabStripItemStyle(isSelected: true)
                        Text("Files").padding(12).tabStripItemStyle(isSelected: false)
                    }
                    HStack {
                        group(selected: false)
                        group(selected: true)
                    }
                }
                .padding(20)
                .frame(width: 640, alignment: .leading)
                .background(settings.theme.chromeBackgroundColor)
                .environment(settings).environment(\.colorScheme, settings.theme.workspaceColorScheme).accentColor(appAccent)
            }
            let output = try bitmap(VStack(spacing: 0) {
                row(light, title: "Light")
                row(dark, title: "Dark")
            })
            let directory = URL(fileURLWithPath: folder)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try #require(output.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("tab-selection.png"))
        }
    }

    /// Matches the Mac App's AccentColor asset.
    private var appAccent: Color {
        Color(.sRGB, red: 0xB8 / 255.0, green: 0x6E / 255.0, blue: 0x51 / 255.0)
    }

    private func group(selected: Bool, rightSide: Bool = false) -> some View {
        let first = UUID(), second = UUID(), id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let tabs = RoomFileTabsState()
        let members: [TabDragPayload] = [.file(first), .file(second)]
        tabs.manualTabGroups = [members[0]: id, members[1]: id]
        return HStack(spacing: 0) {
            PaneLinkedTabStrip(
                order: members, sessionOrder: members, tabs: tabs, panes: [], paneOrder: [],
                selection: selected ? members[0] : nil, rightSide: rightSide, title: { _ in "Workspace" },
                onSelect: { _ in }, onDrop: { _, _ in false }, onEndDrop: { _, _ in false },
                onUngroup: { _ in }, onGroupMoved: { _ in }, trailingDropID: "selection-proof-trailing"
            ) { _ in EmptyView() } accessory: { EmptyView() }
        }
        .frame(width: 280, height: 40, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func bitmap(_ view: some View) throws -> NSBitmapImageRep {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.fixedSize())
        host.frame.size = host.fittingSize
        let window = NSWindow(contentRect: host.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(.init(x: -10_000, y: -10_000))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    private func pixel(_ bitmap: NSBitmapImageRep, x: Int, y: Int) throws -> NSColor {
        try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
    }

    private func luminance(_ color: NSColor) -> Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04_045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2_126 * linear(color.redComponent) + 0.7_152 * linear(color.greenComponent) + 0.0_722 * linear(color.blueComponent)
    }

    private func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        let first = luminance(a), second = luminance(b)
        return (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }
}
