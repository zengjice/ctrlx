@testable import CtrlxCore
import AppKit
import Clocks
import ConcurrencyExtras
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import DependenciesTestSupport
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor @Suite(.serialized, .dependency(\.continuousClock, ContinuousClock()))
struct RemoteTerminalViewCacheTests {
    @Test("Recent detached terminals keep their native view and buffer")
    func retainsNativeView() {
        let cache = RemoteTerminalViewCache()
        let key = key(cache, pane: "%1")
        let coordinator = RemoteTerminalNSView.Coordinator()
        coordinator.terminalView.feedPreservingScroll(Array("Retained text".utf8)[...])
        cache.claim(coordinator, for: key)
        cache.release(coordinator, for: key, reusable: true)
        let reused = cache.take(key)
        #expect(reused === coordinator)
        #expect(reused?.terminalView === coordinator.terminalView)
        #expect(VoiceInputContext.recentTerminalText(coordinator.terminalView.getTerminal())?.contains("Retained text") == true)
        cache.removeAll()
        coordinator.stop()
    }

    @Test("Default cache retains up to eight recently detached terminals and evicts the oldest")
    func capacity() {
        let cache = RemoteTerminalViewCache()
        let values = (0..<9).map { _ in RemoteTerminalNSView.Coordinator() }
        for (index, value) in values.enumerated() {
            value.terminalView.onInput = { _ in }
            let key = key(cache, pane: "%\(index)")
            cache.claim(value, for: key)
            cache.release(value, for: key, reusable: true)
        }
        #expect(cache.count == 8)
        #expect(values[0].terminalView.onInput == nil)
        for index in 1..<9 {
            #expect(values[index].terminalView.onInput != nil)
        }
        cache.removeAll()
        for index in 1..<9 {
            #expect(values[index].terminalView.onInput == nil)
        }

        // Explicit small capacities still enforce LRU eviction strictly.
        let small = RemoteTerminalViewCache(capacity: 2)
        let smallValues = (0..<3).map { _ in RemoteTerminalNSView.Coordinator() }
        for (index, value) in smallValues.enumerated() {
            value.terminalView.onInput = { _ in }
            let key = key(small, pane: "%\(index)")
            small.claim(value, for: key)
            small.release(value, for: key, reusable: true)
        }
        #expect(small.count == 2)
        #expect(smallValues[0].terminalView.onInput == nil)
        #expect(smallValues[1].terminalView.onInput != nil)
        small.removeAll()
        #expect(smallValues[1].terminalView.onInput == nil)
        #expect(smallValues[2].terminalView.onInput == nil)
    }

    @Test("A predecessor cannot retain its terminal after a new presentation claims the same route")
    func presentationReplacement() {
        let cache = RemoteTerminalViewCache(), key = key(cache, pane: "%1")
        let old = RemoteTerminalNSView.Coordinator(), replacement = RemoteTerminalNSView.Coordinator()
        old.terminalView.onInput = { _ in }
        cache.claim(old, for: key)
        cache.claim(replacement, for: key)
        cache.release(old, for: key, reusable: true)
        #expect(cache.isEmpty)
        #expect(old.terminalView.onInput == nil)
        cache.release(replacement, for: key, reusable: true)
        #expect(cache.take(key) === replacement)
        cache.removeAll()
        replacement.stop()
    }

    @Test("Recycled pane IDs cannot reuse another epoch or workspace", arguments: ["epoch", "server", "pane", "host"])
    func staleIdentity(field: String) {
        let cache = RemoteTerminalViewCache(), original = key(cache, pane: "%1")
        let value = RemoteTerminalNSView.Coordinator()
        value.terminalView.onInput = { _ in }
        cache.claim(value, for: original)
        cache.release(value, for: original, reusable: true)
        let workspace = WorkspacePaneIdentity(serverID: field == "server" ? "new-server" : original.workspace.serverID, sessionID: original.workspace.sessionID, windowID: original.workspace.windowID, paneID: field == "pane" ? UUID() : original.workspace.paneID)
        let replacement = RemoteTerminalRetentionKey(connection: original.connection, pairID: original.pairID, epoch: field == "epoch" ? UUID() : original.epoch, hostID: field == "host" ? UUID() : original.hostID, paneID: original.paneID, workspace: workspace)
        #expect(cache.take(replacement) == nil)
        #expect(cache.isEmpty)
        #expect(value.terminalView.onInput == nil)
    }

    @Test("The same numeric pane on another Host does not consume the cached terminal")
    func separateHosts() {
        let cache = RemoteTerminalViewCache(), original = key(cache, pane: "%1")
        let value = RemoteTerminalNSView.Coordinator()
        cache.claim(value, for: original)
        cache.release(value, for: original, reusable: true)
        let other = RemoteTerminalRetentionKey(connection: original.connection, pairID: "other-pair", epoch: original.epoch, hostID: original.hostID, paneID: original.paneID, workspace: original.workspace)
        #expect(cache.take(other) == nil)
        #expect(cache.take(original) === value)
        value.stop()
        cache.removeAll()
    }

    @Test("Uninitialized or unverified terminals are never retained by the presentation")
    func unreadyTerminal() {
        let cache = RemoteTerminalViewCache(), key = key(cache, pane: "%1")
        let value = RemoteTerminalNSView.Coordinator()
        #expect(!value.canReuse(for: key))
        cache.claim(value, for: key)
        cache.release(value, for: key, reusable: false)
        #expect(cache.isEmpty)
    }

    @Test("Inactive cached streams expire without retaining their SwiftUI owners")
    func expiration() async {
        let clock = TestClock()
        await withDependencies {
            $0.continuousClock = clock
        } operation: {
            let cache = RemoteTerminalViewCache(), key = key(cache, pane: "%1")
            let value = RemoteTerminalNSView.Coordinator()
            value.terminalView.onInput = { _ in }
            cache.claim(value, for: key)
            cache.release(value, for: key, reusable: true)
            await Task.megaYield()
            await clock.advance(by: .seconds(60))
            await Task.megaYield()
            #expect(cache.isEmpty)
            #expect(value.terminalView.onInput == nil)
        }
    }

    @Test("A newer stream in another workbench invalidates the previous cached lease")
    func crossWorkbenchLease() {
        let cache = RemoteTerminalViewCache()
        let scope = RemoteTerminalLeaseScope(connection: ObjectIdentifier(cache), paneID: "%1")
        let first = UUID(), newer = UUID()
        RemoteTerminalStreamLeases.claim(first, for: scope)
        #expect(RemoteTerminalStreamLeases.contains(first, for: scope))
        RemoteTerminalStreamLeases.claim(newer, for: scope)
        #expect(!RemoteTerminalStreamLeases.contains(first, for: scope))
        RemoteTerminalStreamLeases.release(first, for: scope)
        #expect(RemoteTerminalStreamLeases.contains(newer, for: scope))
        RemoteTerminalStreamLeases.release(newer, for: scope)
        #expect(!RemoteTerminalStreamLeases.contains(first, for: scope))
    }

    private func key(_ cache: RemoteTerminalViewCache, pane: String) -> RemoteTerminalRetentionKey {
        .init(connection: ObjectIdentifier(cache), pairID: "pair", epoch: UUID(), hostID: UUID(), paneID: pane, workspace: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()))
    }
}
