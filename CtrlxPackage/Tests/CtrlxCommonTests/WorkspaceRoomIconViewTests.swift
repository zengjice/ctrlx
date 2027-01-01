import CtrlxCommon
import CtrlxCore
import CtrlxNetworking
import Foundation
import SwiftUI
import Testing

#if os(macOS)
    import AppKit
    import CoreGraphics

    @MainActor
    @Suite("WorkspaceRoomIconView rendering and accessibility", .serialized)
    struct WorkspaceRoomIconViewTests {
        @Test("Identicon renders distinctly across light/dark schemes, UUIDs, RoomColor, and emoji override")
        func renderingVariantsAndEmojiPriority() throws {
            let roomA = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555551"))
            let roomB = try #require(UUID(uuidString: "22222222-3333-4444-5555-666666666662"))

            let lightNil = try renderRGBA(WorkspaceRoomIconView(roomID: roomA, emoji: nil, color: nil, size: 28), colorScheme: .light)
            let lightEmpty = try renderRGBA(WorkspaceRoomIconView(roomID: roomA, emoji: "", color: nil, size: 28), colorScheme: .light)
            let darkNil = try renderRGBA(WorkspaceRoomIconView(roomID: roomA, emoji: nil, color: nil, size: 28), colorScheme: .dark)
            let otherRoom = try renderRGBA(WorkspaceRoomIconView(roomID: roomB, emoji: nil, color: nil, size: 28), colorScheme: .light)

            #expect(!lightNil.isEmpty)
            #expect(lightNil == lightEmpty)
            #expect(lightNil != darkNil)
            #expect(lightNil != otherRoom)

            // Custom RoomColor changes rendered pixels; clearing returns to default palette.
            let colored = try renderRGBA(WorkspaceRoomIconView(roomID: roomA, emoji: nil, color: .green, size: 28), colorScheme: .light)
            let clearedColor = try renderRGBA(WorkspaceRoomIconView(roomID: roomA, emoji: nil, color: nil, size: 28), colorScheme: .light)
            #expect(colored != lightNil)
            #expect(clearedColor == lightNil)

            // Custom emoji overrides identicon; clearing restores identical identicon bitmap.
            let withEmoji = try renderRGBA(WorkspaceRoomIconView(roomID: roomA, emoji: "🚀", color: nil, size: 28), colorScheme: .light)
            let clearedEmoji = try renderRGBA(WorkspaceRoomIconView(roomID: roomA, emoji: nil, color: nil, size: 28), colorScheme: .light)
            #expect(withEmoji != lightNil)
            #expect(clearedEmoji == lightNil)
        }

        @Test("Accessibility identifiers distinguish identicon from custom RoomEmojiBadge")
        func accessibilityIdentifiers() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let roomID = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555551"))

            let identiconIDs = try await collectAccessibilityIdentifiers(
                for: WorkspaceRoomIconView(roomID: roomID, emoji: nil, color: .blue, size: 20)
            )
            #expect(identiconIDs.contains("workspace-room-identicon-\(roomID.uuidString)"))
            #expect(!identiconIDs.contains("session-emoji-badge"))

            let emojiIDs = try await collectAccessibilityIdentifiers(
                for: WorkspaceRoomIconView(roomID: roomID, emoji: "🚀", color: .blue, size: 20)
            )
            #expect(emojiIDs.contains("session-emoji-badge"))
            #expect(!emojiIDs.contains("workspace-room-identicon-\(roomID.uuidString)"))
        }

        /// Renders directly into an explicit software sRGB RGBA8 `CGContext` via
        /// `ImageRenderer.render` so cold-process macOS runs avoid the 1-LSB antialiased
        /// edge drift observed when `ImageRenderer.nsImage`/`cgImage` switches internal
        /// offscreen rasterizer state across color-scheme transitions (TC2).
        private func renderRGBA<V: View>(_ view: V, colorScheme: ColorScheme) throws -> Data {
            let scale: CGFloat = 2
            let renderer = ImageRenderer(
                content: view
                    .padding(4)
                    .background(colorScheme == .dark ? Color.black : Color.white)
                    .environment(\.colorScheme, colorScheme)
            )
            renderer.scale = scale
            let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            var rendered: Data?
            renderer.render { size, draw in
                let width = max(1, Int((size.width * scale).rounded()))
                let height = max(1, Int((size.height * scale).rounded()))
                var pixels = Data(count: width * height * 4)
                let didDraw = pixels.withUnsafeMutableBytes { rawBuffer -> Bool in
                    guard
                        let baseAddress = rawBuffer.baseAddress,
                        let context = CGContext(
                            data: baseAddress,
                            width: width,
                            height: height,
                            bitsPerComponent: 8,
                            bytesPerRow: width * 4,
                            space: colorSpace,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                        ) else {
                        return false
                    }
                    context.scaleBy(x: scale, y: scale)
                    draw(context)
                    return true
                }
                if didDraw {
                    rendered = pixels
                }
            }
            return try #require(rendered)
        }

        private func collectAccessibilityIdentifiers<V: View>(for view: V) async throws -> Set<String> {
            let host = NSHostingView(rootView: view.padding(8))
            let window = NSWindow(
                contentRect: NSRect(x: 100, y: 100, width: 120, height: 120),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            NSApp.setActivationPolicy(.accessory)
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }

            var found: Set<String> = []
            for _ in 0..<40 {
                host.layoutSubtreeIfNeeded()
                var queue: [Any] = [host]
                var visited: Set<ObjectIdentifier> = []
                while !queue.isEmpty {
                    guard let node = queue.removeFirst() as? NSObject, visited.insert(ObjectIdentifier(node)).inserted else { continue }
                    if let id = attribute("accessibilityIdentifier", from: node) as? String, !id.isEmpty {
                        found.insert(id)
                    }
                    queue += attribute("accessibilityChildren", from: node) as? [Any] ?? []
                    if let nsView = node as? NSView {
                        queue += nsView.subviews
                    }
                }
                if !found.isEmpty {
                    return found
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            return found
        }

        private func attribute(_ name: String, from node: NSObject) -> Any? {
            let selector = NSSelectorFromString(name)
            guard node.responds(to: selector) else { return nil }
            return node.perform(selector)?.takeUnretainedValue()
        }
    }
#endif
