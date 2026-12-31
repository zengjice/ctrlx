#if os(macOS)
    import AppKit
    import Dependencies
    import SwiftUI
    import Testing
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor
    @Suite(.serialized)
    struct RelaySpeedTestUITests {
        @Test(arguments: [false, true], [false, true])
        func resultPresentationAndServerChange(dark: Bool, backgroundFirst: Bool) async throws {
            let paused = AsyncStream<Void>.makeStream()
            defer { paused.continuation.finish() }
            let calls = Calls()
            try await withDependencies {
                $0[RelaySpeedTestClient.self] = .init(run: { server, _, progress in
                    await calls.record(server)
                    await progress(.init(phase: .upload, fraction: 0.5))
                    if server.hasSuffix("a.example") {
                        for await _ in paused.stream {
                            break
                        }
                        return .init(connectionMilliseconds: 999, latencyMilliseconds: [999], uploadMbps: 999, downloadMbps: 999)
                    }
                    return .init(connectionMilliseconds: 84, latencyMilliseconds: [40, 42, 41, 39, 43], uploadMbps: 12.34, downloadMbps: 56.78)
                })
            } operation: {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
                @MainActor
                func view(_ server: String, phase: ScenePhase = .active) -> AnyView {
                    AnyView(Form {
                        RelaySpeedTestSection(server: server)
                    }
                    .formStyle(.grouped)
                    .environment(\.scenePhase, phase)
                    .environment(\.colorScheme, dark ? .dark : .light))
                }
                let hosting = NSHostingView(rootView: view("wss://relay-a.example"))
                let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 600, height: 650), styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = hosting
                window.orderBack(nil)
                defer { window.close() }

                try press(await waitFor("relay-speed-test-start", in: hosting))
                _ = try await waitFor("relay-speed-test-cancel", in: hosting)
                if backgroundFirst {
                    hosting.rootView = view("wss://relay-a.example", phase: .background)
                    try await waitForIdle(in: hosting)
                    #expect(labels(in: hosting).contains { $0.contains("background") })
                }
                hosting.rootView = view("wss://relay-b.example")
                try await waitForIdle(in: hosting)
                try press(await waitFor("relay-speed-test-start", in: hosting))
                for _ in 0..<100 {
                    if labels(in: hosting).contains(where: { $0.contains("56.78") }) {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let text = labels(in: hosting).joined(separator: " ")
                #expect(text.contains("41.0 ms"))
                #expect(text.contains("12.34 Mbps") && text.contains("56.78 Mbps"))
                #expect(!text.contains("999"))
                #expect(calls.servers == ["wss://relay-a.example", "wss://relay-b.example"])
                if let directory = ProcessInfo.processInfo.environment["CTRLX_RELAY_SPEED_EVIDENCE"] {
                    hosting.layoutSubtreeIfNeeded()
                    let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                    hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                    try #require(bitmap.representation(using: .png, properties: [:]))
                        .write(to: URL(fileURLWithPath: directory).appendingPathComponent(dark ? "relay-speed-dark.png" : "relay-speed-light.png"))
                }
                try press(await waitFor("relay-speed-test-start", in: hosting))
                for _ in 0..<100 {
                    if calls.servers.count == 3 {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(calls.servers == ["wss://relay-a.example", "wss://relay-b.example", "wss://relay-b.example"])
            }
        }

        private func press(_ element: NSObject) throws {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            let implementation = try #require(element.method(for: selector))
            #expect(unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(element, selector))
        }

        private func waitFor(_ identifier: String, in root: NSView) async throws -> NSObject {
            for _ in 0..<100 {
                root.layoutSubtreeIfNeeded()
                if let node = nodes(in: root).first(where: { attribute($0, "accessibilityIdentifier") as? String == identifier }) {
                    return node
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw CocoaError(.coderValueNotFound)
        }

        private func waitForIdle(in root: NSView) async throws {
            for _ in 0..<100 {
                root.layoutSubtreeIfNeeded()
                if !nodes(in: root).contains(where: { attribute($0, "accessibilityIdentifier") as? String == "relay-speed-test-cancel" }) {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw CocoaError(.coderValueNotFound)
        }

        private func labels(in root: NSView) -> [String] {
            nodes(in: root).flatMap { node in
                ["accessibilityLabel", "accessibilityValue"].compactMap { attribute(node, $0) as? String }
            }
        }

        private func nodes(in root: NSView) -> [NSObject] {
            var queue: [Any] = [root], result: [NSObject] = []
            var visited: Set<ObjectIdentifier> = []
            while !queue.isEmpty {
                guard let node = queue.removeFirst() as? NSObject, visited.insert(ObjectIdentifier(node)).inserted else { continue }
                result.append(node)
                queue += attribute(node, "accessibilityChildren") as? [Any] ?? []
                if let view = node as? NSView {
                    queue += view.subviews
                }
            }
            return result
        }

        private func attribute(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue()
        }

        @MainActor
        final private class Calls {
            var servers: [String] = []
            func record(_ server: String) {
                servers.append(server)
            }
        }
    }
#endif
