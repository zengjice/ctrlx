#if os(macOS)
    import AppKit
    import Foundation
    import SwiftUI
    import Testing
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor @Suite(.serialized)
    struct AgentChatQuickActionListTests {
        @Test(arguments: [AgentChatQuickActionList.Kind.commands, .phrases], [false, true])
        func longListsReopenAtTheTopAndCanScroll(kind: AgentChatQuickActionList.Kind, enabled: Bool) async throws {
            _ = NSApplication.shared
            let phrases = (0..<100).map { QuickPhrase(text: "Phrase \($0): " + String(repeating: "Read this phrase. ", count: 3)) }
            for _ in 0..<2 {
                let host = NSHostingView(rootView: AgentChatQuickActionList(kind: kind, pluginID: "codex", phrases: phrases, loadError: nil, isEnabled: enabled, chooseCommand: { _ in Issue.record("Scrolling must not execute commands") }, choosePhrase: { _ in Issue.record("Scrolling must not insert a phrase") }, close: { }))
                let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 390, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderFront(nil)
                defer { window.contentView = nil
                    window.close()
                }
                let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                var scroll: NSScrollView?
                while scroll == nil, ContinuousClock.now < deadline {
                    host.layoutSubtreeIfNeeded()
                    scroll = scrollViews(host).first { ($0.documentView?.bounds.height ?? 0) > $0.contentView.bounds.height + 100 }
                    if scroll == nil {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                }
                let viewport = try #require(scroll)
                #expect(viewport.hasVerticalScroller)
                #expect(abs(viewport.contentView.bounds.minY) < 1)
                let content = try #require(viewport.documentView)
                viewport.contentView.scroll(to: .init(x: 0, y: content.bounds.height - viewport.contentView.bounds.height))
                viewport.reflectScrolledClipView(viewport.contentView)
                #expect(viewport.contentView.bounds.minY > 100)
                viewport.contentView.scroll(to: .zero)
                viewport.reflectScrolledClipView(viewport.contentView)
                #expect(abs(viewport.contentView.bounds.minY) < 1)
            }
        }

        private func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
    }
#endif
