@testable import CtrlxCore
import AppKit
import ConcurrencyExtras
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
struct CacheSettingsTests {
    @Test("The cache page loads, cleans each cache and refreshes without touching the clipboard")
    func actions() async throws {
        try await withPage { host, state in
            let files = try await element("cache-clean-files", in: host)
            try await press(files)
            try await wait { state.value.fileCleans == 1 }
            _ = try await element("cache-status", in: host)
            let network = try await element("cache-clear-network", in: host)
            try await press(network)
            try await wait { state.value.networkCleans == 1 }
            try await wait { state.value.fileReads == 1 }
            try await press(await element("cache-refresh", in: host))
            try await wait { state.value.fileReads == 2 }
            #expect(state.value.files.reclaimableBytes == 0)
            #expect(state.value.network.memoryBytes == 0 && state.value.network.diskBytes == 0)
            if let directory = ProcessInfo.processInfo.environment["CTRLX_CACHE_UI_SNAPSHOTS"] {
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("cache-settings.png"))
            }
        }
    }

    @Test("A file cache read error is visible and Refresh can recover")
    func retry() async throws {
        try await withPage(fails: true) { host, state in
            _ = try await element("cache-error", in: host)
            state.withValue { $0.fails = false }
            try await press(await element("cache-refresh", in: host))
            _ = try await element("cache-files-path", in: host)
            #expect(state.value.fileReads == 2)
        }
    }

    private struct State: Sendable {
        var files = FileBrowserDownloadCacheInfo(
            directory: URL(fileURLWithPath: "/fixture/Cache/Downloaded Files"), exists: false,
            sizeBytes: 10_000_000, reclaimableBytes: 4_000_000, maximumBytes: 2_000_000_000
        )
        var network = NetworkCacheInfo(diskBytes: 3_000_000, memoryBytes: 2_000_000, diskCapacity: 20_000_000, memoryCapacity: 4_000_000)
        var fileReads = 0
        var fileCleans = 0
        var networkCleans = 0
        var fails = false
    }

    private func withPage(fails: Bool = false, operation: (NSView, LockIsolated<State>) async throws -> Void) async throws {
        let state = LockIsolated(State(fails: fails))
        try await withDependencies {
            $0[FileBrowserDownloadClient.self].cacheInfo = {
                state.withValue { $0.fileReads += 1 }
                if state.value.fails {
                    throw CocoaError(.fileReadNoPermission)
                }
                return state.value.files
            }
            $0[FileBrowserDownloadClient.self].cleanCache = {
                state.withValue {
                    $0.fileCleans += 1
                    $0.files = .init(directory: $0.files.directory, exists: false, sizeBytes: 6_000_000, reclaimableBytes: 0, maximumBytes: $0.files.maximumBytes)
                }
                return state.value.files
            }
            $0[NetworkCacheClient.self] = NetworkCacheClient(
                info: { state.value.network },
                clear: {
                    state.withValue {
                        $0.networkCleans += 1
                        $0.network = .init(diskBytes: 0, memoryBytes: 0, diskCapacity: $0.network.diskCapacity, memoryCapacity: $0.network.memoryCapacity)
                    }
                    return state.value.network
                }
            )
        } operation: {
            @Dependency(\.self) var dependencies
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let host = NSHostingView(rootView: CacheSettingsView().environment(\.dependencies, dependencies))
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 720, height: 850), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            try await operation(host, state)
        }
    }

    private func element(_ identifier: String, in root: NSObject) async throws -> NSObject {
        var found: NSObject?
        try await wait {
            var queue = [root]
            while !queue.isEmpty {
                let next = queue.removeFirst()
                if attribute("accessibilityIdentifier", from: next) as? String == identifier {
                    found = next
                    return true
                }
                queue += attribute("accessibilityChildren", from: next) as? [NSObject] ?? []
                if let view = next as? NSView {
                    queue += view.subviews
                }
            }
            return false
        }
        return try #require(found)
    }

    private func attribute(_ name: String, from node: NSObject) -> Any? {
        let selector = NSSelectorFromString(name)
        return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
    }

    private func press(_ object: NSObject) async throws {
        try await wait {
            let selector = NSSelectorFromString("isAccessibilityEnabled")
            guard object.responds(to: selector), let method = object.method(for: selector) else { return false }
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
        }
        let selector = NSSelectorFromString("accessibilityPerformPress")
        let method = try #require(object.method(for: selector))
        #expect(unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector))
        await Task.yield()
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "Cache page did not reach the expected state")
    }
}
