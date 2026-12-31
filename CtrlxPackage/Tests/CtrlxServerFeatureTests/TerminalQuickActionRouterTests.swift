@testable import CtrlxCore
import AppKit
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import Foundation
import SwiftUI
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Suite("Mac terminal quick-action routing")
struct TerminalQuickActionRouterTests {
    @Test("Hold releases are bound to the original endpoint and press, for Local and Viewer", arguments: [nil, "office"] as [String?])
    func voiceHold(host: String?) throws {
        let router = TerminalQuickActionRouter()
        let sink = Sink()
        let endpoint = sink.endpoint(host: host)
        router.focus(endpoint)
        endpoint.isReady = false
        #expect(router.beginVoiceInputHold() == nil)
        endpoint.isReady = true
        let first = try #require(router.beginVoiceInputHold())
        #expect(router.beginVoiceInputHold() == nil)
        #expect(router.voiceInputHold?.token == router.token)
        router.endVoiceInputHold(first)
        #expect(router.voiceInputHold?.state == .released)
        let second = try #require(router.beginVoiceInputHold())
        router.endVoiceInputHold(first, cancelled: true)
        #expect(router.voiceInputHold?.state == .pressed)
        router.endVoiceInputHold(second, cancelled: true)
        #expect(router.voiceInputHold?.state == .cancelled)
        _ = router.beginVoiceInputHold()
        router.focus(sink.endpoint(host: host, pane: "%2"))
        #expect(router.voiceInputHold == nil)
        #expect(sink.batches.isEmpty)
    }

    @MainActor
    final private class Sink {
        var batches: [[TmuxKey]] = []
        var visible = true

        func endpoint(host: String? = nil, pane: String = "%1") -> TerminalQuickActionEndpoint {
            let endpoint = TerminalQuickActionEndpoint(
                hostID: host, paneID: pane, isVisible: { [self] in visible },
                enqueue: { [self] in batches.append($0) }
            )
            endpoint.isReady = true
            return endpoint
        }
    }

    @Test("The last focused pane wins, independent of tab order or host pane-ID collisions")
    func focusRouting() throws {
        let router = TerminalQuickActionRouter()
        let left = Sink(), right = Sink(), remote = Sink()
        let leftPane = left.endpoint()
        let rightPane = right.endpoint(pane: "%2")
        let remotePane = remote.endpoint(host: "host-b")
        router.focus(leftPane)
        let old = try #require(router.token)
        router.focus(rightPane)
        #expect(!router.send(AgentQuickCommand.status.keys(for: "codex"), to: old))
        #expect(try router.send(AgentQuickCommand.model.keys(for: "codex"), to: #require(router.token)))
        router.focus(remotePane)
        #expect(try router.send(AgentQuickCommand.usage.keys(for: "codex"), to: #require(router.token)))
        #expect(left.batches.isEmpty)
        #expect(right.batches == [AgentQuickCommand.model.keys(for: "codex")])
        #expect(remote.batches == [AgentQuickCommand.usage.keys(for: "codex")])
    }

    @Test("Local and Viewer goal insertion waits for explicit submission and rejects duplicate actions")
    func goalInsertion() throws {
        for host: String? in [nil, "host-b"] {
            for plugin in ["codex", "claude-code"] {
                let router = TerminalQuickActionRouter()
                let sink = Sink()
                router.focus(sink.endpoint(host: host))
                let captured = try #require(router.token)
                let context = try #require(AgentCommandContext(
                    hostID: host ?? "local", paneID: "%1",
                    session: AgentSession(paneId: "%1", pluginID: plugin),
                    isConnected: true, isInputAvailable: true, hasExternalEditor: false, inputRevision: 0
                ))
                let request = try #require(AgentCommandRequest(.goal, in: context))
                #expect(router.send(request.keys, to: captured))
                #expect(!router.send(request.keys, to: captured))
                #expect(sink.batches == [[.text("/goal ")]])
                #expect(try router.send([.text("finish tests"), .enter], to: #require(router.token)))
                #expect(sink.batches == [[.text("/goal ")], [.text("finish tests"), .enter]])
            }
        }
    }

    @Test("Annotation focus requests are Host-scoped and consumed by native focus")
    func annotationFocusRequest() {
        let router = TerminalQuickActionRouter()
        let view = InteractiveTerminalView(frame: .zero)
        router.requestFocus(hostID: "office", paneID: "%1")
        router.applyRequestedFocus(to: view, hostID: nil, paneID: "%1", autoFocus: true)
        #expect(!view.autoFocusEnabled)
        router.applyRequestedFocus(to: view, hostID: "office", paneID: "%1", autoFocus: false)
        #expect(view.autoFocusEnabled)
        router.focus(Sink().endpoint(host: "office", pane: "%1"))
        #expect(router.requestedFocus == nil)
    }

    @Test("Status-bar controls belong to the focused window and distinguish identical pane IDs on different hosts")
    func statusBarScope() throws {
        let router = TerminalQuickActionRouter()
        let sink = Sink()
        #expect(!router.containsFocus(hostID: nil, paneIDs: ["%1", "%2"]))
        router.focus(sink.endpoint(pane: "%2"))
        let captured = try #require(router.token)
        #expect(router.containsFocus(hostID: nil, paneIDs: ["%1", "%2"]))
        #expect(!router.containsFocus(hostID: nil, paneIDs: ["%3"]))
        #expect(!router.containsFocus(hostID: "office", paneIDs: ["%2"]))
        #expect(router.matches(captured))

        router.focus(sink.endpoint(pane: "%3"))
        #expect(!router.containsFocus(hostID: nil, paneIDs: ["%1", "%2"]))
        #expect(router.containsFocus(hostID: nil, paneIDs: ["%3"]))
        router.focus(sink.endpoint(host: "office", pane: "%3"))
        #expect(!router.containsFocus(hostID: nil, paneIDs: ["%3"]))
        #expect(router.containsFocus(hostID: "office", paneIDs: ["%3"]))
        #expect(!router.containsFocus(hostID: "home", paneIDs: ["%3"]))
    }

    @Test("Status-bar browsing remains available during bootstrap, but unmounted or retired endpoints own no controls")
    func statusBarLifecycle() {
        let router = TerminalQuickActionRouter()
        let sink = Sink()
        let endpoint = sink.endpoint()
        router.focus(endpoint)
        endpoint.isReady = false
        #expect(router.containsFocus(hostID: nil, paneIDs: [endpoint.paneID]))
        endpoint.invalidate()
        #expect(!router.containsFocus(hostID: nil, paneIDs: [endpoint.paneID]))
        router.retire(endpoint)
        #expect(!router.containsFocus(hostID: nil, paneIDs: [endpoint.paneID]))
    }

    @Test("Switching away and back or remounting the same pane never revives an old action")
    func staleFocus() throws {
        let router = TerminalQuickActionRouter()
        let sink = Sink()
        let first = sink.endpoint()
        router.focus(first)
        let old = try #require(router.token)
        router.focus(sink.endpoint(pane: "%2"))
        router.focus(first)
        #expect(!router.matches(old))
        router.focus(sink.endpoint())
        #expect(!router.send(AgentQuickCommand.status.keys(for: "codex"), to: old))
        #expect(sink.batches.isEmpty)
    }

    @Test("Popover focus does not clear the target, but terminal typing invalidates its token")
    func draftChanged() throws {
        let router = TerminalQuickActionRouter()
        let sink = Sink()
        let endpoint = sink.endpoint()
        router.focus(endpoint)
        let captured = try #require(router.token)
        // Native popovers do not register as a new terminal endpoint.
        router.focus(endpoint)
        #expect(router.matches(captured))
        endpoint.recordInput()
        #expect(!router.send(AgentQuickCommand.status.keys(for: "codex"), to: captured))
        #expect(sink.batches.isEmpty)
    }

    @Test("Closing a pane blocks sends synchronously, before deferred router cleanup")
    func dismantle() throws {
        let router = TerminalQuickActionRouter()
        let sink = Sink()
        let endpoint = sink.endpoint()
        router.focus(endpoint)
        let captured = try #require(router.token)
        endpoint.invalidate()
        #expect(!router.send(AgentQuickCommand.status.keys(for: "codex"), to: captured))
        let next = sink.endpoint(pane: "%2")
        router.focus(next)
        router.retire(endpoint) // Late cleanup must not clear the new focus.
        #expect(router.active === next)
        router.focus(endpoint) // Dead views cannot steal the toolbar target.
        #expect(router.active === next)
    }

    @Test("Readiness changes do not prevent browsing; hidden or unavailable panes cannot send")
    func unavailable() throws {
        let router = TerminalQuickActionRouter()
        let sink = Sink()
        let endpoint = sink.endpoint()
        router.focus(endpoint)
        let captured = try #require(router.token)
        endpoint.isReady = false
        #expect(router.token == captured)
        #expect(!router.send(AgentQuickCommand.status.keys(for: "codex"), to: captured))
        endpoint.isReady = true
        sink.visible = false
        #expect(!router.send(AgentQuickCommand.status.keys(for: "codex"), to: captured))
        sink.visible = true
        #expect(router.send(AgentQuickCommand.status.keys(for: "codex"), to: captured))
    }

    @Test("A phrase is one ordered batch, with one Return and no draft-clearing keys or duplicate submission")
    func atomicSubmission() throws {
        let router = TerminalQuickActionRouter()
        let sink = Sink()
        router.focus(sink.endpoint())
        let captured = try #require(router.token)
        let phrase = QuickPhrase(text: "继续检查 👩‍💻")
        #expect(router.send(phrase.keys, to: captured))
        #expect(!router.send(phrase.keys, to: captured))
        #expect(sink.batches == [[.text(phrase.text), .delay(200), .enter]])
    }

    @Test("Separate panes scenes cannot send through each other's endpoint token")
    func sceneIsolation() throws {
        let first = TerminalQuickActionRouter(), second = TerminalQuickActionRouter()
        let sink = Sink()
        first.focus(sink.endpoint())
        second.focus(sink.endpoint())
        #expect(try !second.send(AgentQuickCommand.status.keys(for: "codex"), to: #require(first.token)))
        #expect(sink.batches.isEmpty)
    }

    @Test("Toolbar input joins the keyboard coalescer without merging either neighboring batch")
    func coalescerOrdering() {
        let sink = Sink()
        let coalescer = KeystrokeCoalescer { sink.batches.append($0.keys) }
        let router = TerminalQuickActionRouter()
        let endpoint = TerminalQuickActionEndpoint(
            hostID: nil, paneID: "%1", isVisible: { true },
            enqueue: { coalescer.enqueueImmediately($0) }
        )
        endpoint.isReady = true
        router.focus(endpoint)
        coalescer.enqueue([.escape])
        coalescer.enqueue([.backspace])
        let keys = AgentQuickCommand.status.keys(for: "codex")
        if let captured = router.token {
            #expect(router.send(keys, to: captured))
        } else {
            Issue.record("Focused terminal must provide an input token")
        }
        coalescer.enqueue([.text("after")])
        coalescer.flushPending()
        #expect(sink.batches == [[.escape, .backspace], keys, [.text("after")]])
        #expect(!coalescer.hasPendingKeys)
    }

    @Test("MacQuickPhrasePanel renders mixed-length phrases as an aligned two-column uniform-height grid with header Add button")
    func macQuickPhrasePanelUniformTwoColumnGrid() async throws {
        let store = try withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let store = QuickPhraseStore()
            for text in [
                "提交修改",
                "使用 fix-accepted-findings skill",
                "git status",
                "基于 main 提交构建 Mac 端新版并发布",
                "继续检查 👩‍💻",
                "把报告整理成飞书文档，放到个人文档库，并在飞书群里同步给研发与产品团队确认最终版本",
                "从根因查一下",
                "新版的 iOS 端安装到 iPhone Air 真机并回归验证",
                "隔 10 分钟监控并汇报",
                "打包新版的 iOS 端 IPA 包并检查签名",
            ] {
                try store.add(text)
            }
            return store
        }

        let (window, host) = mountQuickPhrasePanel(
            MacQuickPhrasePanel(store: store, targetLabel: "This Mac · main:zsh · %1", unavailableReason: nil) { _ in true }
        )
        defer { tearDownPanel(window) }
        try await settlePanel(host)

        let addButton = try #require(findAXNode(identifier: "terminal-quick-phrase-add", in: host))
        let addFrame = try #require(axFrame(of: addButton))

        var frames: [CGRect] = []
        for phrase in store.phrases {
            let node = try #require(findAXNode(identifier: "terminal-quick-phrase-\(phrase.id)", in: host))
            let frame = try #require(axFrame(of: node))
            frames.append(frame)
            // Header Add button sits above every phrase card in AppKit screen coordinates (larger minY).
            #expect(addFrame.minY > frame.maxY)
        }
        #expect(frames.count == 10)

        let col0MinX = frames[0].minX
        let col1MinX = frames[1].minX
        let expectedWidth = frames[0].width
        #expect(col1MinX > frames[0].maxX)
        #expect(expectedWidth > 140)

        for (index, frame) in frames.enumerated() {
            #expect(abs(frame.width - expectedWidth) <= 1)
            #expect(abs(frame.height - QuickPhraseGridLayout.macCardHeight) <= 1)
            let columnMinX = index.isMultiple(of: 2) ? col0MinX : col1MinX
            #expect(abs(frame.minX - columnMinX) <= 1)
        }

        for row in 0..<5 {
            let left = frames[row * 2]
            let right = frames[row * 2 + 1]
            #expect(abs(left.minY - right.minY) <= 1)
            #expect(abs(left.maxY - right.maxY) <= 1)
            if row > 0 {
                let previousLeft = frames[(row - 1) * 2]
                let pitch = previousLeft.minY - left.minY
                #expect(abs(pitch - (QuickPhraseGridLayout.macCardHeight + QuickPhraseGridLayout.gridSpacing)) <= 1)
            }
        }
    }

    @Test("MacQuickPhrasePanel sends full truncated phrase once, keeps header Add working offline, and disables Add on loadError")
    func macQuickPhrasePanelFullSendAndHeaderAddAvailability() async throws {
        let longText = String(repeating: "请按规范检查当前分支代码改动并补充测试验证 ", count: 9) + "最终发布到 staging 泳道并通知研发群 👩‍💻"
        #expect(longText.count > QuickPhraseGridLayout.previewMaxCharacters)

        let store = try withDependencies {
            $0[PreferencesService.self] = .inMemory()
        } operation: {
            let store = QuickPhraseStore()
            try store.add(longText)
            return store
        }
        let phrase = try #require(store.phrases.first)

        // 1. Clicking a visually truncated card sends the full unmodified phrase exactly once.
        var sent: [QuickPhrase] = []
        let (liveWindow, liveHost) = mountQuickPhrasePanel(
            MacQuickPhrasePanel(store: store, targetLabel: "This Mac · main:zsh · %1", unavailableReason: nil) { chosen in
                sent.append(chosen)
                return true
            }
        )
        defer { tearDownPanel(liveWindow) }
        try await settlePanel(liveHost)

        let card = try #require(findAXNode(identifier: "terminal-quick-phrase-\(phrase.id)", in: liveHost))
        pressAXNode(card)
        try await settlePanel(liveHost)
        pressAXNode(card)
        try await settlePanel(liveHost)
        #expect(sent == [phrase])
        #expect(sent.first?.keys == [.text(longText), .delay(200), .enter])

        // 2. Offline panel blocks sends while keeping header Add Phrase interactive.
        var offlineSent: [QuickPhrase] = []
        let (offlineWindow, offlineHost) = mountQuickPhrasePanel(
            MacQuickPhrasePanel(store: store, targetLabel: "Remote · main:zsh · %1", unavailableReason: "Offline") { chosen in
                offlineSent.append(chosen)
                return true
            }
        )
        defer { tearDownPanel(offlineWindow) }
        try await settlePanel(offlineHost)

        let offlineCard = try #require(findAXNode(identifier: "terminal-quick-phrase-\(phrase.id)", in: offlineHost))
        pressAXNode(offlineCard)
        try await settlePanel(offlineHost)
        #expect(offlineSent.isEmpty)

        let offlineAdd = try #require(findAXNode(identifier: "terminal-quick-phrase-add", in: offlineHost))
        pressAXNode(offlineAdd)
        try await settlePanel(offlineHost)
        #expect(findAXNode(identifier: "quick-phrase-editor", in: offlineHost) != nil)

        // 3. Corrupt storage disables header Add Phrase.
        let corruptPreferences = PreferencesService.inMemory()
        corruptPreferences.setData(Data("broken".utf8), QuickPhraseStore.storageKey)
        let corruptStore = withDependencies {
            $0[PreferencesService.self] = corruptPreferences
        } operation: {
            QuickPhraseStore()
        }
        #expect(corruptStore.loadError != nil)
        let (corruptWindow, corruptHost) = mountQuickPhrasePanel(
            MacQuickPhrasePanel(store: corruptStore, targetLabel: "This Mac · main:zsh · %1", unavailableReason: nil) { _ in true }
        )
        defer { tearDownPanel(corruptWindow) }
        try await settlePanel(corruptHost)

        let corruptAdd = try #require(findAXNode(identifier: "terminal-quick-phrase-add", in: corruptHost))
        let isEnabled = (corruptAdd.value(forKey: "accessibilityEnabled") as? Bool) ?? true
        #expect(!isEnabled)
    }

    private func mountQuickPhrasePanel<Content: View>(_ view: Content) -> (NSWindow, NSHostingView<Content>) {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 380, height: 520),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        return (window, host)
    }

    private func tearDownPanel(_ window: NSWindow) {
        window.contentView = nil
        window.close()
    }

    private func settlePanel(_ host: NSView) async throws {
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func findAXNode(identifier: String, in root: Any) -> NSObject? {
        var queue: [Any] = [root]
        var visited: Set<ObjectIdentifier> = []
        while !queue.isEmpty {
            let current = queue.removeFirst()
            guard let object = current as? NSObject else { continue }
            let oid = ObjectIdentifier(object)
            guard visited.insert(oid).inserted else { continue }
            if let id = axAttribute("accessibilityIdentifier", of: object) as? String, id == identifier {
                return object
            }
            if let children = axAttribute("accessibilityChildren", of: object) as? [Any] {
                queue.append(contentsOf: children)
            }
            if let view = object as? NSView {
                queue.append(contentsOf: view.subviews)
            }
        }
        return nil
    }

    private func axAttribute(_ name: String, of object: NSObject) -> Any? {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector) else { return nil }
        return object.value(forKey: name)
    }

    private func axFrame(of object: NSObject) -> CGRect? {
        guard let value = axAttribute("accessibilityFrame", of: object) as? NSValue else { return nil }
        return value.rectValue
    }

    private func pressAXNode(_ object: NSObject) {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        if object.responds(to: selector) {
            _ = object.perform(selector)
        }
    }
}
