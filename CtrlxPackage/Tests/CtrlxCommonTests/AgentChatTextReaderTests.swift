import CryptoKit
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

@MainActor
struct AgentChatTextReaderTests {
    private func scope(_ id: String = "connection") -> AgentChatTextReader.Scope {
        .init(viewID: id, instance: .init(hostID: UUID(), pluginID: "codex", processID: 42, processRuntimeID: "fixture", workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "thread", displayName: "dev", workingDirectory: "/fixture", capabilities: nil, readiness: .ready))
    }

    private func reference(_ text: String, id: UUID = UUID()) -> AgentChatTextReference {
        .init(messageID: id, part: .answer, byteCount: text.utf8.count, sha256: SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined())
    }

    private func wait(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AgentWorkflowError("The isolated text transfer did not start")
    }

    @Test
    func automaticTransfersStaySerialWhenHistoryChanges() async throws {
        let reader = AgentChatTextReader(), scope = scope()
        let texts = ["First reply", "Second reply", "Latest reply"], refs = texts.map { reference($0) }
        var starts: [UUID] = [], held: [UUID: CheckedContinuation<String, Never>] = [:]
        let load: @MainActor (AgentChatTextReference, @escaping @MainActor () throws -> Void) async throws -> String = { ref, validate in
            starts.append(ref.messageID)
            let text = await withCheckedContinuation { held[ref.messageID] = $0 }
            try validate()
            return text
        }
        defer {
            reader.reset()
            for continuation in held.values {
                continuation.resume(returning: "")
            }
        }
        reader.update(scope: scope, references: Array(refs.prefix(2)))
        reader.startAutomatic(Array(refs.prefix(2)), scope: scope, load: load)
        try await wait { held[refs[0].messageID] != nil }
        reader.update(scope: scope, references: refs)
        reader.startAutomatic([refs[2], refs[0], refs[1]], scope: scope, load: load)
        try await Task.sleep(for: .milliseconds(60))
        #expect(starts == [refs[0].messageID])
        held.removeValue(forKey: refs[0].messageID)?.resume(returning: texts[0])
        try await wait { held[refs[2].messageID] != nil }
        #expect(starts == [refs[0].messageID, refs[2].messageID])
        held.removeValue(forKey: refs[2].messageID)?.resume(returning: texts[2])
        try await wait { held[refs[1].messageID] != nil }
        held.removeValue(forKey: refs[1].messageID)?.resume(returning: texts[1])
        try await wait { refs.allSatisfy { reader.value($0) != nil } }
        #expect(starts == [refs[0].messageID, refs[2].messageID, refs[1].messageID])
    }

    @Test
    func unchangedReferenceSharesItsTransferAcrossPageChangesAndReaders() async throws {
        let reader = AgentChatTextReader(), scope = scope(), text = "Original reply", ref = reference(text)
        var continuation: CheckedContinuation<String, Never>?, calls = 0
        reader.update(scope: scope, references: [ref])
        let first = reader.start(ref, scope: scope) { _, validate in
            calls += 1
            let text = await withCheckedContinuation { continuation = $0 }
            try validate()
            return text
        }
        defer {
            reader.reset()
            continuation?.resume(returning: text)
        }
        try await wait { continuation != nil }
        reader.update(scope: scope, references: [reference("Another reply"), ref])
        let joined = reader.start(ref, scope: scope) { _, _ in calls += 1
            return text
        }
        #expect(first == joined && calls == 1)
        continuation?.resume(returning: text)
        continuation = nil
        #expect(try await first.value == text)
        #expect(try await joined.value == text)
        #expect(reader.value(ref) == text)
    }

    @Test(arguments: ["removed", "scope", "hash"])
    func retiredTransferCannotPublishOrRemoveItsReplacement(change: String) async throws {
        let reader = AgentChatTextReader(), originalScope = scope(), text = "Verified reply", ref = reference(text)
        reader.update(scope: originalScope, references: [ref])
        var oldContinuation: CheckedContinuation<String, Never>?, newContinuation: CheckedContinuation<String, Never>?
        let old = reader.start(ref, scope: originalScope) { _, validate in
            let value = await withCheckedContinuation { oldContinuation = $0 }
            try validate()
            return value
        }
        defer {
            reader.reset()
            oldContinuation?.resume(returning: text)
            newContinuation?.resume(returning: text)
        }
        try await wait { oldContinuation != nil }
        let currentScope = change == "scope" ? scope("new connection") : originalScope
        let currentText = change == "hash" ? "Updated reply" : text
        let currentRef = change == "hash" ? reference(currentText, id: ref.messageID) : ref
        reader.update(scope: currentScope, references: [])
        reader.update(scope: currentScope, references: [currentRef])
        let current = reader.start(currentRef, scope: currentScope) { _, validate in
            let value = await withCheckedContinuation { newContinuation = $0 }
            try validate()
            return value
        }
        try await wait { newContinuation != nil }
        oldContinuation?.resume(returning: text)
        oldContinuation = nil
        await #expect(throws: CancellationError.self) { try await old.value }
        #expect(reader.value(currentRef) == nil)
        let joined = reader.start(currentRef, scope: currentScope) { _, _ in Issue.record("The current transfer must be retained")
            return currentText
        }
        #expect(current == joined)
        newContinuation?.resume(returning: currentText)
        newContinuation = nil
        #expect(try await current.value == currentText)
        #expect(reader.value(currentRef) == currentText)
    }

    @Test
    func failedReadCanBeRetriedAndThenServedFromTheVerifiedCache() async throws {
        let reader = AgentChatTextReader(), scope = scope(), text = "Verified reply", ref = reference(text)
        reader.update(scope: scope, references: [ref])
        defer { reader.reset() }
        let failed = reader.start(ref, scope: scope) { _, _ in throw AgentWorkflowError("Temporary read failure") }
        await #expect(throws: AgentWorkflowError.self) { try await failed.value }
        #expect(reader.failed(ref) && reader.issue != nil)
        let retry = reader.start(ref, scope: scope) { _, validate in try validate()
            return text
        }
        #expect(try await retry.value == text)
        #expect(!reader.failed(ref) && reader.issue == nil)
        let cached = reader.start(ref, scope: scope) { _, _ in Issue.record("A completed read must not download again")
            return text
        }
        #expect(try await cached.value == text)
    }

    @Test
    func suspensionAndReconnectOnSameBindingKeepVerifiedTextAndCancelInFlightTransfers() async throws {
        let reader = AgentChatTextReader()
        let instance = AgentWorkflowInstance(
            hostID: UUID(), pluginID: "codex", processID: 42, processRuntimeID: "fixture",
            workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "thread", displayName: "dev", workingDirectory: "/fixture",
            capabilities: nil, readiness: .ready
        )
        let firstScope = AgentChatTextReader.Scope(viewID: "visible:active", instance: instance)
        let secondScope = AgentChatTextReader.Scope(viewID: "reconnected:active", instance: instance)
        let completedText = "Complete verified reply"
        let inFlightText = "Pending reply"
        let completedRef = reference(completedText)
        let inFlightRef = reference(inFlightText)

        reader.update(scope: firstScope, references: [completedRef, inFlightRef], bindingKey: firstScope.bindingKey)
        #expect(try await reader.start(completedRef, scope: firstScope) { _, validate in
            try validate()
            return completedText
        }.value == completedText)

        var continuation: CheckedContinuation<String, Never>?
        let inFlight = reader.start(inFlightRef, scope: firstScope) { _, validate in
            let text = await withCheckedContinuation { continuation = $0 }
            try validate()
            return text
        }
        defer {
            reader.reset()
            continuation?.resume(returning: inFlightText)
        }
        try await wait { continuation != nil }

        // Backgrounding / temporary invisibility suspends transfers without collapsing verified text.
        reader.update(scope: nil, references: [], bindingKey: firstScope.bindingKey)
        continuation?.resume(returning: inFlightText)
        continuation = nil
        await #expect(throws: CancellationError.self) { try await inFlight.value }
        #expect(reader.value(completedRef) == completedText)
        #expect(reader.value(inFlightRef) == nil)

        // Returning to foreground / reconnecting with a new viewID keeps the verified text cached.
        reader.update(scope: secondScope, references: [completedRef, inFlightRef], bindingKey: secondScope.bindingKey)
        #expect(reader.value(completedRef) == completedText)
        var downloads = 0
        #expect(try await reader.start(completedRef, scope: secondScope) { _, _ in
            downloads += 1
            return completedText
        }.value == completedText)
        #expect(downloads == 0)

        // Switching to a different binding clears retained values.
        let otherScope = scope("other")
        reader.update(scope: otherScope, references: [completedRef], bindingKey: otherScope.bindingKey)
        #expect(reader.value(completedRef) == nil)
    }
}
