import CtrlxNetworking
import Foundation
import Observation

/// One page's text transfers. History revisions do not own their lifetime.
@MainActor @Observable
final package class AgentChatTextReader {
    package static let maximumRenderedAnswerBytes = 512 * 1_024

    package init() { }

    package struct Scope: Equatable {
        package let viewID: String
        package let bindingKey: String
        package let instance: AgentWorkflowInstance?

        package init(viewID: String, instance: AgentWorkflowInstance) {
            self.viewID = viewID
            self.bindingKey = "live:\(instance.hostID.uuidString):\(instance.pluginID):\(instance.processID):\(instance.processRuntimeID):\(instance.workspacePane.serverID):\(instance.workspacePane.paneID.uuidString):\(instance.conversationID):\(instance.workingDirectory)"
            self.instance = instance
        }

        package init(viewID: String, bindingKey: String, instance: AgentWorkflowInstance? = nil) {
            self.viewID = viewID
            self.bindingKey = bindingKey
            self.instance = instance
        }

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.viewID == rhs.viewID && lhs.bindingKey == rhs.bindingKey
        }
    }

    private struct Read {
        package let id: UUID
        package let task: Task<String, Error>
    }

    private var scope: Scope?
    private var retainedBindingKey: String?
    private var references: [String: AgentChatTextReference] = [:]
    private var values: [String: String] = [:]
    private var errors: [String: String] = [:]
    private var reads: [String: Read] = [:]
    private var automaticReferences: [AgentChatTextReference] = []
    private var automaticRead: (id: UUID, task: Task<Void, Never>)?

    package var issue: String? {
        errors.sorted { $0.key < $1.key }.first?.value
    }

    private func key(_ reference: AgentChatTextReference) -> String {
        "\(reference.messageID):\(reference.part.rawValue):\(reference.activityID ?? ""):\(reference.sha256):\(reference.byteCount)"
    }

    package func value(_ reference: AgentChatTextReference) -> String? {
        values[key(reference)]
    }

    package func failed(_ reference: AgentChatTextReference) -> Bool {
        errors[key(reference)] != nil
    }

    package func update(scope: Scope?, references: [AgentChatTextReference], bindingKey: String? = nil) {
        let effectiveBinding = scope?.bindingKey ?? bindingKey
        guard let effectiveBinding else {
            reset()
            return
        }
        if retainedBindingKey != nil, retainedBindingKey != effectiveBinding {
            reset()
        }
        retainedBindingKey = effectiveBinding
        guard let scope else {
            // Brief backgrounding, visibility switches, or reconnects cancel in-flight
            // transfers without collapsing already-verified full text back to 4 KiB previews.
            cancelTransfers()
            self.scope = nil
            return
        }
        if self.scope != scope {
            cancelTransfers()
            self.scope = scope
        }
        self.references = Dictionary(references.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
        for key in Array(reads.keys) where self.references[key] == nil {
            reads.removeValue(forKey: key)?.task.cancel()
        }
        values = values.filter { self.references[$0.key] != nil }
        errors = errors.filter { self.references[$0.key] != nil }
    }

    private func cancelTransfers() {
        automaticRead?.task.cancel()
        automaticRead = nil
        automaticReferences = []
        for read in reads.values {
            read.task.cancel()
        }
        reads = [:]
        errors = [:]
    }

    package func reset() {
        cancelTransfers()
        values = [:]
        references = [:]
        scope = nil
        retainedBindingKey = nil
    }

    package func startAutomatic(_ references: [AgentChatTextReference], scope: Scope, load: @escaping @MainActor (AgentChatTextReference, @escaping @MainActor () throws -> Void) async throws -> String) {
        guard self.scope == scope else { return }
        automaticReferences = references
        guard automaticRead == nil else { return }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.automaticRead?.id == id {
                    self.automaticRead = nil
                }
            }
            // One background transfer leaves the shared Viewer queue available to interactions.
            while
                !Task.isCancelled, self.scope == scope,
                let reference = self.automaticReferences.first(where: {
                    self.references[self.key($0)] == $0 && self.value($0) == nil && !self.failed($0)
                }) {
                _ = try? await self.start(reference, scope: scope, load: load).value
            }
        }
        automaticRead = (id, task)
    }

    @discardableResult
    package func start(_ reference: AgentChatTextReference, scope: Scope, load: @escaping @MainActor (AgentChatTextReference, @escaping @MainActor () throws -> Void) async throws -> String) -> Task<String, Error> {
        let key = key(reference)
        guard self.scope == scope, references[key] == reference else { return Task { throw CancellationError() } }
        if let value = values[key] {
            return Task { value }
        }
        if let read = reads[key] {
            return read.task
        }
        errors[key] = nil
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            let validate: @MainActor () throws -> Void = {
                try Task.checkCancellation()
                guard self.scope == scope, self.references[key] == reference, self.reads[key]?.id == id else { throw CancellationError() }
            }
            do {
                let text = try await load(reference, validate)
                try validate()
                self.values[key] = text
                self.reads[key] = nil
                return text
            } catch {
                if self.scope == scope, self.reads[key]?.id == id {
                    self.reads[key] = nil
                    if !(error is CancellationError) {
                        self.errors[key] = error.localizedDescription
                    }
                }
                throw error
            }
        }
        reads[key] = Read(id: id, task: task)
        return task
    }
}
