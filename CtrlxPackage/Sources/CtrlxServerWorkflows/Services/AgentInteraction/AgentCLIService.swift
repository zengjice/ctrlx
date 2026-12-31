import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
#if os(macOS)
    import CtrlxVaultProtocol
#endif
import Foundation

/// Ordinary Agent commands are scoped to the authenticated process ancestry,
/// not the UI selection or a caller-supplied tmux pane.
package actor AgentCLIService {
    package nonisolated static let methods = ["agent.current", "agent.receipt", "agent.fork.prepare", "agent.fork"]
    private let instances: @Sendable () async throws -> [AgentWorkflowInstance]
    private let source: @Sendable (AgentWorkflowInstance) async throws -> AgentForkSource
    private let prepare: @Sendable (AgentForkSource) async throws -> AgentForkPreparation
    private let sourceProviderID: (@Sendable (AgentForkSource) async throws -> String?)?
    private let fork: @Sendable (ForkAgentSession) async throws -> String
    private let message: @Sendable (UUID) async throws -> AgentMessage?

    package init(
        instances: @escaping @Sendable () async throws -> [AgentWorkflowInstance],
        source: @escaping @Sendable (AgentWorkflowInstance) async throws -> AgentForkSource,
        prepare: @escaping @Sendable (AgentForkSource) async throws -> AgentForkPreparation,
        sourceProviderID: (@Sendable (AgentForkSource) async throws -> String?)? = nil,
        fork: @escaping @Sendable (ForkAgentSession) async throws -> String,
        message: @escaping @Sendable (UUID) async throws -> AgentMessage? = { _ in nil }
    ) {
        self.instances = instances
        self.source = source
        self.prepare = prepare
        self.sourceProviderID = sourceProviderID
        self.fork = fork
        self.message = message
    }

    package func handle(_ request: JSONRPCRequest, peer: PluginIngressPeer?) async -> JSONRPCResponse {
        guard Self.methods.contains(request.method) else { return .methodNotFound(id: request.id, request.method) }
        guard let peer else { return denied(request.id, "Cannot verify the calling Agent process.") }
        do {
            let matches = try await instances().filter { peer.contains(processID: $0.processID, runtimeID: $0.processRuntimeID) }
            guard matches.count == 1, let caller = matches.first else { return denied(request.id, "The caller is not one unambiguous live Agent.") }
            let verified = try await source(caller)
            guard
                verified.pluginID == caller.pluginID, verified.sessionID == caller.conversationID,
                verified.workspaceIdentity?.isSamePane(as: caller.workspacePane) == true else { return denied(request.id, "The Agent process or conversation changed.") }
            let p = request.params
            switch request.method {
            case "agent.current":
                guard p.isEmpty else { return .invalidParams(id: request.id, "Current Agent takes no target parameters.") }
                return try .init(id: request.id, result: ["agent": encode(caller), "source": encode(verified)])
            case "agent.receipt":
                guard Set(p.keys) == ["message_id"], let raw = p["message_id"]?.stringValue, let id = UUID(uuidString: raw) else { return .invalidParams(id: request.id, "Expected a message_id UUID.") }
                guard let receipt = try await message(id), receipt.instance.matchesConversation(caller) else { return denied(request.id, "The message does not belong to this Agent conversation.") }
                guard try await source(caller) == verified else { return denied(request.id, "The Agent changed while reading its receipt.") }
                return .init(id: request.id, result: ["message_id": .string(id.uuidString), "status": .string(receipt.status.rawValue), "native_accepted": .bool(receipt.nativeEvent != nil), "retry_of": receipt.retryOf.map { .string($0.uuidString) } ?? .null, "recovery_retry_id": receipt.recovery.map { .string($0.retryMessageID.uuidString) } ?? .null, "recovery_phase": receipt.recovery.map { .string($0.phase.rawValue) } ?? .null, "issue": receipt.issue.map { .string(String($0.prefix(4_096))) } ?? .null, "answer": receipt.answer.map { .string(String($0.prefix(65_536))) } ?? .null, "answer_truncated": .bool((receipt.answer?.count ?? 0) > 65_536)])
            case "agent.fork.prepare":
                guard p.isEmpty else { return .invalidParams(id: request.id, "Fork preparation takes no target parameters.") }
                let preparation = try await prepare(verified)
                guard try await source(caller) == verified else { return denied(request.id, "The source changed while preparing Fork.") }
                return try .init(id: request.id, result: ["preparation": encode(preparation)])
            default:
                let allowed: Set = ["request_id", "conversation_id", "name", "target_agent", "context", "provider", "inherit_configuration", "default_configuration", "model_policy", "model", "effort", "directory", "worktree", "expected_head", "allow_uncommitted", "prompt", "pinned_items", "return_to"]
                guard
                    Set(p.keys).isSubset(of: allowed), let rawID = p["request_id"]?.stringValue, let id = UUID(uuidString: rawID),
                    p["conversation_id"]?.stringValue == verified.sessionID else { return .invalidParams(id: request.id, "Expected a stable request_id UUID and the current conversation_id from agent current/agent fork prepare.") }
                let target = try string(p, "target_agent"), worktreeName = try string(p, "worktree"), head = try string(p, "expected_head")
                guard (worktreeName == nil) == (head == nil), worktreeName == nil || p["directory"] == nil else { return .invalidParams(id: request.id, "A worktree requires expected_head and cannot be combined with directory.") }
                let pins: [String]?
                if let raw = p["pinned_items"] {
                    guard case let .array(values) = raw, values.count <= 256, values.allSatisfy({ $0.stringValue != nil }) else { return .invalidParams(id: request.id, "Expected at most 256 pinned item IDs.") }
                    pins = values.compactMap(\.stringValue)
                } else {
                    pins = nil
                }
                let returnTo = try string(p, "return_to")
                guard returnTo == nil || UUID(uuidString: returnTo ?? "") != nil else { return .invalidParams(id: request.id, "Expected a return_to handoff UUID.") }
                let context = try bool(p, "context", default: false)
                let provider = try string(p, "provider")
                let defaultConfig = try bool(p, "default_configuration", default: false)
                let rawModelPolicy = try string(p, "model_policy")
                let model = try string(p, "model")
                let effort = try string(p, "effort")
                if defaultConfig && (model != nil || effort != nil || (rawModelPolicy != nil && rawModelPolicy != AgentForkModelPolicy.targetDefault.rawValue)) {
                    return .invalidParams(id: request.id, "default_configuration cannot be combined with model, effort, or another model_policy.")
                }
                let isNativeSameAgent = !context && returnTo == nil && (target == nil || target == verified.pluginID)
                let supportsModelCustomization = verified.pluginID == "codex"
                    || verified.pluginID == "claude-code"
                    || verified.pluginID == "antigravity"
                var modelPolicy: AgentForkModelPolicy?
                if let rawModelPolicy {
                    guard let parsed = AgentForkModelPolicy(rawValue: rawModelPolicy) else {
                        return .invalidParams(id: request.id, "Unsupported model_policy '\(rawModelPolicy)'. Expected inherit_source, target_default, or custom.")
                    }
                    modelPolicy = parsed
                } else if model != nil {
                    modelPolicy = .custom
                } else if effort != nil {
                    modelPolicy = .inheritSource
                } else if isNativeSameAgent && supportsModelCustomization {
                    if defaultConfig {
                        modelPolicy = .targetDefault
                    } else if let provider,
                              (verified.pluginID == "codex" && (provider == "openai" || provider.hasPrefix("openai:")))
                              || (verified.pluginID == "claude-code" && (provider == "anthropic" || provider.hasPrefix("anthropic:")))
                              || (verified.pluginID == "antigravity" && (provider == "google" || provider == "cli" || provider.hasPrefix("google:"))) {
                        // Cross-subscription official CLI Fork inherits the verified source
                        // model by default unless --default-configuration is passed.
                        modelPolicy = .inheritSource
                    }
                }
                let modelSelection = model.map { AgentModelSelection(model: $0, effort: effort) }
                let customEffort = model == nil ? effort : nil
                // R03/R13: When CLI overrides only --model/--effort (without --provider or
                // --default-configuration), resolve the verified source Provider upfront so
                // AgentForkService.forkHasSideEffects and plugin commandForFork see the exact
                // same concrete targetProviderID, while nil unambiguously stays Current CLI config.
                let resolvedProvider: String?
                if let provider {
                    resolvedProvider = provider
                } else if isNativeSameAgent && supportsModelCustomization && !defaultConfig
                    && (model != nil || effort != nil || (modelPolicy != nil && modelPolicy != .targetDefault)) {
                    if let sourceProviderID {
                        resolvedProvider = try await sourceProviderID(verified)
                    } else {
                        resolvedProvider = try await prepare(verified).sourceSettings?.providerID
                    }
                } else {
                    resolvedProvider = nil
                }
                let hasModelOverrides = defaultConfig || modelPolicy != nil || modelSelection != nil || customEffort != nil
                let inherits = try bool(
                    p,
                    "inherit_configuration",
                    default: isNativeSameAgent && provider == nil && !hasModelOverrides
                )
                let allowUncommitted = try bool(p, "allow_uncommitted", default: false)
                guard worktreeName != nil || !allowUncommitted else { return .invalidParams(id: request.id, "allow_uncommitted requires a worktree.") }
                let forkRequest = try ForkAgentSession(
                    requestID: id,
                    source: verified,
                    windowName: string(p, "name"),
                    worktree: worktreeName.map { .init(name: $0, expectedHead: head ?? "", allowUncommittedChanges: allowUncommitted) },
                    workingDirectory: string(p, "directory"),
                    targetProviderID: resolvedProvider,
                    inheritsSourceConfiguration: inherits,
                    targetPluginID: target ?? (context ? verified.pluginID : nil),
                    useContextFork: context,
                    continuationPrompt: string(p, "prompt"),
                    pinnedItemIDs: pins,
                    returnToHandoffID: returnTo.flatMap(UUID.init(uuidString:)),
                    modelPolicy: modelPolicy,
                    modelSelection: modelSelection,
                    customEffort: customEffort
                )
                guard returnTo == nil || target != nil else { return .invalidParams(id: request.id, "Returning to a handoff requires its target_agent from prepare.") }
                try forkRequest.validateName()
                let pane = try await fork(forkRequest)
                return .init(id: request.id, result: ["request_id": .string(id.uuidString), "pane_id": .string(pane)])
            }
        } catch {
            #if os(macOS)
                if let wrapped = error as? WorktreeVaultLaunchError {
                    return .init(id: request.id, error: .init(code: wrapped.vaultError.errorCode, message: wrapped.localizedDescription))
                }
                if let wrapped = error as? VaultWrappedError {
                    return .init(id: request.id, error: .init(code: wrapped.vaultError.errorCode, message: wrapped.localizedDescription))
                }
                if let vaultError = error as? VaultError {
                    return .init(id: request.id, error: .init(code: vaultError.errorCode, message: vaultError.localizedDescription))
                }
            #endif
            return denied(request.id, error.localizedDescription)
        }
    }

    private func encode(_ value: some Encodable) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }

    private func string(_ p: [String: JSONValue], _ key: String) throws -> String? {
        guard let value = p[key] else { return nil }
        guard let text = value.stringValue, !text.isEmpty, text.utf8.count <= 64 * 1_024 else { throw AgentForkError("Expected a nonempty string of at most 64 KiB for \(key).") }
        return text
    }

    private func bool(_ p: [String: JSONValue], _ key: String, default fallback: Bool) throws -> Bool {
        guard let value = p[key] else { return fallback }
        guard let flag = value.boolValue else { throw AgentForkError("Expected a boolean for \(key).") }
        return flag
    }

    private func denied(_ id: String, _ message: String) -> JSONRPCResponse {
        .init(id: id, error: .init(code: "agent_denied", message: message))
    }
}
