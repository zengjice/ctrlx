import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CodexPluginCore

@Suite("Codex Native Control Channel & Traex Isolation")
struct CodexNativeControlTests {
    private let workspacePane = WorkspacePaneIdentity(
        serverID: "1:1",
        sessionID: UUID(),
        windowID: UUID(),
        paneID: UUID()
    )

    @Test("Four-state identity derivation enforces monotonic initialUnbound and rejects legacy nil bindings")
    func fourStateBindingIdentity() {
        let caps = CodexNativeControlCapabilities(
            threadNameSet: true,
            threadSettingsUpdate: true,
            modelList: true,
            threadReadSettings: true
        )
        let initial = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: nil, selectionState: .initial, hasHadConversation: false, selectionEpoch: 0, controlCapabilities: caps
        )
        #expect(initial.identityState == .initialUnbound)

        // Once hasHadConversation is true (or epoch > 0), initialUnbound is permanently revoked.
        let revokedInitial = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: nil, selectionState: .initial, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: caps
        )
        #expect(revokedInitial.identityState == .unknown)

        let switching = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: nil, selectionState: .switching, hasHadConversation: true, selectionEpoch: 2, controlCapabilities: caps
        )
        #expect(switching.identityState == .switching)

        let unverified = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: nil, selectionState: .unverified, hasHadConversation: true, selectionEpoch: 2, controlCapabilities: caps
        )
        #expect(unverified.identityState == .unknown)

        let verified = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: "thr-A", selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: caps
        )
        #expect(verified.identityState == .verified("thr-A"))

        // Legacy binding lacking selectionState with nil conversationID -> .unknown (never .initialUnbound).
        let legacyNil = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: nil
        )
        #expect(legacyNil.identityState == .unknown)

        let legacyBound = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: "thr-legacy"
        )
        #expect(legacyBound.identityState == .verified("thr-legacy"))
    }

    @Test("Traex distribution is strictly isolated from Codex native app-server control")
    func traexStrictIsolation() async throws {
        let caps = CodexNativeControlCapabilities(
            threadNameSet: true,
            threadSettingsUpdate: true,
            modelList: true,
            threadReadSettings: true
        )
        let binding = CodexNativeChatBinding(
            runtimeID: "r1", serverPID: 200, serverRuntimeID: "sr1", socketPath: "/tmp/s",
            conversationID: "thr-A", selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: caps
        )
        let context = AgentSessionControlContext(
            paneID: "%1",
            workspacePane: workspacePane,
            pluginID: "traex",
            processID: "123",
            runtimeID: "r1",
            identityState: .verified("thr-A"),
            workingDirectory: "/repo"
        )

        try await withDependencies {
            $0[CodexNativeChatClient.self].binding = { _, _ in binding }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in binding }
            $0[CodexNativeChatClient.self].rename = { _, _, _, _, _, _ in
                Issue.record("Traex must never invoke Codex native rename")
                return .applied("nope")
            }
            $0[CodexNativeChatClient.self].readModels = { _, _, _, _ in
                Issue.record("Traex must never invoke Codex native readModels")
                return nil
            }
            $0[CodexNativeChatClient.self].setModel = { _, _, _, _, _, _ in
                Issue.record("Traex must never invoke Codex native setModel")
                return .applied(.init(model: "x", effort: "y"))
            }
        } operation: {
            let traex = CodexPluginCore(distribution: .traex)
            #expect(traex.nativeControlIdentity(paneID: "%1", processID: 123, runtimeID: "r1") == nil)
            let renameOutcome = await traex.renameSessionNative("Title", context: context) { try $0() }
            if case .unsupported = renameOutcome {
                // expected
            } else {
                Issue.record("Expected .unsupported for Traex rename, got \(renameOutcome)")
            }
            let models = try await traex.readNativeModels(context, forceRefresh: false)
            #expect(models == nil)
            let modelOutcome = await traex.selectModelNative(.init(model: "gpt-5.4", effort: "high"), expectedSelection: nil, context: context) { try $0() }
            if case .unsupported = modelOutcome {
                // expected
            } else {
                Issue.record("Expected .unsupported for Traex selectModelNative, got \(modelOutcome)")
            }
            #expect(traex.modelSwitchIssue(lines: ["Test Model high · /repo"], models: [.init(id: "m", name: "Test Model", efforts: ["high"], defaultEffort: "high")])?.contains("Traex") == true)
        }
    }

    @Test("Codex native write distinguishes pre-launch beforeWrite rejection (notSent) from post-launch failure (uncertain)")
    func preLaunchVsPostLaunchOutcomeBoundary() async {
        let titleFile = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-test-title-\(UUID()).txt")
        try? Data("New Title".utf8).write(to: titleFile)
        defer { try? FileManager.default.removeItem(at: titleFile) }

        // 1. beforeWrite throws before process launches -> .notSent(fallbackEligible: false)
        await withDependencies {
            $0[ProcessRunner.self].runWithPreparedLaunch = { _, _, _, _, prepare, beforeWrite in
                _ = try await prepare()
                try await beforeWrite {
                    Issue.record("Launch should not execute when beforeWrite rejects")
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let outcome = await CodexNativeChatClient.liveValue.rename(123, "r1", "thr-A", titleFile, 7.0) { _ in
                throw AgentWorkflowError("Authorization revoked")
            }
            if case let .notSent(_, fallbackEligible) = outcome {
                #expect(!fallbackEligible)
            } else {
                Issue.record("Expected .notSent(fallbackEligible: false), got \(outcome)")
            }
        }

        // 2. Process launches, then times out / crashes -> .uncertain (NEVER .notSent)
        await withDependencies {
            $0[ProcessRunner.self].runWithPreparedLaunch = { _, _, _, _, prepare, beforeWrite in
                _ = try await prepare()
                try await beforeWrite { }
                throw ProcessRunnerError.timeout
            }
        } operation: {
            let outcome = await CodexNativeChatClient.liveValue.rename(123, "r1", "thr-A", titleFile, 7.0) { launch in
                try launch()
            }
            if case .uncertain = outcome {
                // expected
            } else {
                Issue.record("Expected .uncertain after post-launch timeout, got \(outcome)")
            }
        }
    }
}
