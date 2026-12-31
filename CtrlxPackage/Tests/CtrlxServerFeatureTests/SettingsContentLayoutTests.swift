@testable import CtrlxCore
import AppKit
import CtrlxCommon
import CtrlxEncryption
import CtrlxPluginProtocol
import Dependencies
import SwiftUI
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct SettingsContentLayoutTests {
    @Test("Switching Settings pages keeps navigation and detail inside the window")
    func switchingPagesKeepsLayoutBounded() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[LoginItemService.self] = .previewValue
            $0[RelayCredentials.self] = .inMemory()
            $0[RelayAccessClient.self].status = { _, _, _ in .init(metered: false) }
            $0[LicensingClient.self].status = { _, _ in .init(state: .notRequired) }
            $0[FileBrowserDownloadClient.self].cacheInfo = {
                .init(directory: URL(fileURLWithPath: "/fixture/cache/Downloads"), exists: false, sizeBytes: 0, reclaimableBytes: 0, maximumBytes: 2 * 1_024 * 1_024 * 1_024)
            }
            $0[NetworkCacheClient.self] = NetworkCacheClient(
                info: { .init(diskBytes: 0, memoryBytes: 0, diskCapacity: 0, memoryCapacity: 0) },
                clear: { .init(diskBytes: 0, memoryBytes: 0, diskCapacity: 0, memoryCapacity: 0) }
            )
        } operation: {
            @Dependency(\.self) var dependencies
            _ = NSApplication.shared
            let coordinator = AppCoordinator()
            coordinator.pluginRegistry = PluginRegistry()
            coordinator.settings.externalServerURL = "wss://settings-test.invalid"
            coordinator.settings.selectedSettingsTab = .appearance
            let encryption = E2EEService(keyPair: .generateNew())
            let pairing = PairingManager(settings: coordinator.settings, e2eeService: encryption)
            let host = NSHostingView(rootView: SettingsView()
                .environment(coordinator)
                .environment(coordinator.settings)
                .environment(coordinator.licenseManager)
                .environment(pairing)
                .environment(\.dependencies, dependencies)
                .e2eeService(encryption))
            let window = NSWindow(
                contentRect: CGRect(x: 100, y: 100, width: 900, height: 600),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }

            for size in [CGSize(width: 760, height: 520), CGSize(width: 900, height: 600), CGSize(width: 1_100, height: 700)] {
                window.setContentSize(size)
                for tab in [SettingsTab.appearance, .browser, .cache, .sidebarLayout, .editors, .agents, .workflow, .relay, .remoteAccess, .remoteHosts, .about, .appearance, .sidebarLayout] {
                    coordinator.settings.selectedSettingsTab = tab
                    try await Task.sleep(for: .milliseconds(100))
                    host.layoutSubtreeIfNeeded()
                    // Previously Sidebar raised the minimum height to 1472 pt,
                    // centering the entire navigation above the visible window.
                    #expect(host.fittingSize.height <= host.bounds.height)
                    #expect(host.fittingSize.width <= host.bounds.width)
                    let split = try #require(splitView(in: host))
                    let frame = split.convert(split.bounds, to: host)
                    #expect(frame.minY >= -1)
                    #expect(frame.maxY <= host.bounds.maxY + 1)
                    if let folder = ProcessInfo.processInfo.environment["CTRLX_SETTINGS_UI_SNAPSHOTS"] {
                        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        let png = try #require(bitmap.representation(using: .png, properties: [:]))
                        try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(tab.rawValue)-\(Int(size.width)).png"))
                    }
                }
            }
        }
    }

    private func splitView(in view: NSView) -> NSSplitView? {
        if let split = view as? NSSplitView {
            return split
        }
        return view.subviews.lazy.compactMap { splitView(in: $0) }.first
    }

    @Test("Searching Recent Rooms navigates to Sidebar and scrolls the retention picker into view")
    func searchingRecentRoomsScrollsControlIntoView() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[LoginItemService.self] = .previewValue
            $0[RelayCredentials.self] = .inMemory()
            $0[RelayAccessClient.self].status = { _, _, _ in .init(metered: false) }
            $0[LicensingClient.self].status = { _, _ in .init(state: .notRequired) }
            $0[FileBrowserDownloadClient.self].cacheInfo = {
                .init(directory: URL(fileURLWithPath: "/fixture/cache/Downloads"), exists: false, sizeBytes: 0, reclaimableBytes: 0, maximumBytes: 2 * 1_024 * 1_024 * 1_024)
            }
            $0[NetworkCacheClient.self] = NetworkCacheClient(
                info: { .init(diskBytes: 0, memoryBytes: 0, diskCapacity: 0, memoryCapacity: 0) },
                clear: { .init(diskBytes: 0, memoryBytes: 0, diskCapacity: 0, memoryCapacity: 0) }
            )
        } operation: {
            @Dependency(\.self) var dependencies
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let item = try #require(SettingsSearchItem.matching("保留时间").first)
            #expect(item.tab == .sidebarLayout)
            #expect(item.section == .sidebarRecentRooms)

            let coordinator = AppCoordinator()
            coordinator.pluginRegistry = PluginRegistry()
            coordinator.settings.externalServerURL = "wss://settings-test.invalid"
            coordinator.settings.selectedSettingsTab = item.tab
            let encryption = E2EEService(keyPair: .generateNew())
            let pairing = PairingManager(settings: coordinator.settings, e2eeService: encryption)
            let host = NSHostingView(rootView: SettingsView(initialSearchRequest: SettingsSearchRequest(item: item))
                .environment(coordinator)
                .environment(coordinator.settings)
                .environment(coordinator.licenseManager)
                .environment(pairing)
                .environment(\.dependencies, dependencies)
                .e2eeService(encryption))
            let window = NSWindow(
                contentRect: CGRect(x: 100, y: 100, width: 760, height: 520),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }

            let control = try await accessibilityElement("settings-recent-rooms-retention", in: host)
            // Allow ScrollViewReader's scroll task to settle.
            try await Task.sleep(for: .milliseconds(250))
            host.layoutSubtreeIfNeeded()

            let windowScreenFrame = window.convertToScreen(host.convert(host.bounds, to: nil))
            let controlFrame = try accessibilityFrame(control)
            #expect(controlFrame.width > 0)
            #expect(controlFrame.height > 0)
            #expect(controlFrame.minX >= windowScreenFrame.minX - 2)
            #expect(controlFrame.maxX <= windowScreenFrame.maxX + 2)
            #expect(controlFrame.minY >= windowScreenFrame.minY - 2)
            #expect(controlFrame.maxY <= windowScreenFrame.maxY + 2)
        }
    }

    private func accessibilityElement(_ id: String, in view: NSView) async throws -> NSObject {
        for _ in 0..<100 {
            view.layoutSubtreeIfNeeded()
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
        throw MissingAccessibilityControl(id: id)
    }

    private func accessibilityFrame(_ node: NSObject) throws -> CGRect {
        let selector = NSSelectorFromString("accessibilityFrame")
        let implementation = try #require(node.method(for: selector))
        return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(node, selector)
    }

    private struct MissingAccessibilityControl: Error { let id: String }
}
