import CtrlxNetworking
import Foundation
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

struct AgentChatInputScopeTests {
    @Test(arguments: ["codex", "claude-code", "antigravity"])
    func observationsPreserveTheDraftButReplacementPickersCannotFollowIt(plugin: String) {
        let instance = AgentWorkflowInstance(hostID: UUID(), pluginID: plugin, processID: 123, processRuntimeID: "original", workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "same-conversation", displayName: "Agent", workingDirectory: "/fixture", capabilities: nil, readiness: .ready)
        let scope = AgentChatInputScope(instance: instance, draftID: "draft")
        let observation = AgentWorkflowInstance(hostID: instance.hostID, pluginID: instance.pluginID, processID: instance.processID, processRuntimeID: instance.processRuntimeID, workspacePane: instance.workspacePane, paneID: instance.paneID, conversationID: instance.conversationID, displayName: "Renamed", workingDirectory: instance.workingDirectory, capabilities: nil, readiness: .busy)
        #expect(scope.matches(observation, draftID: "draft"))
        #expect(!scope.matches(observation, draftID: "another-draft"))
        let replacement = AgentWorkflowInstance(hostID: instance.hostID, pluginID: instance.pluginID, processID: 124, processRuntimeID: "replacement", workspacePane: instance.workspacePane, paneID: instance.paneID, conversationID: instance.conversationID, displayName: "Agent", workingDirectory: instance.workingDirectory, capabilities: nil, readiness: .ready)
        #expect(!scope.matches(replacement, draftID: "draft"))
        var changed = observation
        changed.conversationID = "new-conversation"
        #expect(!scope.matches(changed, draftID: "draft"))
        changed = observation
        changed.workingDirectory = "/elsewhere"
        #expect(!scope.matches(changed, draftID: "draft"))
        changed = observation
        changed.workspacePane.paneID = UUID()
        #expect(!scope.matches(changed, draftID: "draft"))
        #expect(!scope.matches(nil, draftID: "draft"))
    }

    @Test
    func pendingBotScopeMatchesUnstartedAndFirstInstanceTransitionButRejectsTargetChanges() {
        let hostID = UUID()
        let otherHostID = UUID()
        let bot = AgentChatPendingBotIdentity(hostID: hostID, conversationID: "orbiter-1", botRevision: 2)
        let scope = AgentChatInputScope(pendingBot: bot, draftID: "orbiter-1")

        // Unstarted state (`instance == nil`) matches exact pendingBot + draftID.
        let newerRevision = AgentChatPendingBotIdentity(hostID: hostID, conversationID: "orbiter-1", botRevision: 3)
        let otherConversation = AgentChatPendingBotIdentity(hostID: hostID, conversationID: "orbiter-2", botRevision: 2)
        let otherHostBot = AgentChatPendingBotIdentity(hostID: otherHostID, conversationID: "orbiter-1", botRevision: 2)
        #expect(scope.matches(nil, draftID: "orbiter-1", pendingBot: bot))
        #expect(!scope.matches(nil, draftID: "orbiter-2", pendingBot: bot))
        #expect(!scope.matches(nil, draftID: "orbiter-1", pendingBot: nil))
        #expect(!scope.matches(nil, draftID: "orbiter-1", pendingBot: newerRevision))
        #expect(!scope.matches(nil, draftID: "orbiter-1", pendingBot: otherConversation))
        #expect(!scope.matches(nil, draftID: "orbiter-1", pendingBot: otherHostBot))

        // Normal first-instance adoption (`nil -> preparedInstance`) on the same Host & botRevision stays valid.
        let prepared = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 42,
            processRuntimeID: "first-runtime",
            workspacePane: .init(serverID: "local", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%9",
            conversationID: "native-1",
            displayName: "Orbiter",
            workingDirectory: "/repo",
            capabilities: nil,
            readiness: .ready
        )
        #expect(scope.matches(prepared, draftID: "orbiter-1", pendingBot: bot))
        #expect(!scope.matches(prepared, draftID: "orbiter-1", pendingBot: .init(hostID: hostID, conversationID: "orbiter-1", botRevision: 3)))
        #expect(!scope.matches(prepared, draftID: "orbiter-2", pendingBot: bot))

        let wrongHostPrepared = AgentWorkflowInstance(
            hostID: otherHostID,
            pluginID: "codex",
            processID: 42,
            processRuntimeID: "first-runtime",
            workspacePane: prepared.workspacePane,
            paneID: "%9",
            conversationID: "native-1",
            displayName: "Orbiter",
            workingDirectory: "/repo",
            capabilities: nil,
            readiness: .ready
        )
        #expect(!scope.matches(wrongHostPrepared, draftID: "orbiter-1", pendingBot: bot))
    }

    @Test
    func cameraLifecyclePreservesInactiveAndFullScreenCoverDisappearAndRejectsBackgroundOrTargetChange() {
        #expect(AgentChatPhotoPickerLifecycle.cameraLaunchDecision(available: true, status: .authorized) == .presentCamera)
        #expect(AgentChatPhotoPickerLifecycle.cameraLaunchDecision(available: true, status: .notDetermined) == .requestAuthorization)
        #expect(AgentChatPhotoPickerLifecycle.cameraLaunchDecision(available: true, status: .denied) == .denied(AgentChatPhotoPickerLifecycle.cameraDeniedMessage))
        #expect(AgentChatPhotoPickerLifecycle.cameraLaunchDecision(available: false, status: .authorized) == .unavailable("Camera is unavailable on this device."))

        // iOS camera survives transient `.inactive` (permission prompt, active camera, or pending reconnect photo)
        // and `.fullScreenCover` disappear, while cancelling cleanly on `.background` or non-iOS platforms.
        let iosInactive = AgentChatPhotoPickerLifecycle.shouldPreserveMediaPickerOnSceneDeactivation(
            isPickingPhotos: false,
            isAuthorizingPhotos: false,
            isTakingPhoto: true,
            scenePhase: .inactive,
            isIOS: true
        )
        #expect(!iosInactive.preservePhotos && iosInactive.preserveCamera)

        let iosAuthorizingCamera = AgentChatPhotoPickerLifecycle.shouldPreserveMediaPickerOnSceneDeactivation(
            isPickingPhotos: false,
            isAuthorizingPhotos: false,
            isTakingPhoto: false,
            isAuthorizingCamera: true,
            scenePhase: .inactive,
            isIOS: true
        )
        #expect(iosAuthorizingCamera.preserveCamera)

        let iosPendingCamera = AgentChatPhotoPickerLifecycle.shouldPreserveMediaPickerOnSceneDeactivation(
            isPickingPhotos: false,
            isAuthorizingPhotos: false,
            isTakingPhoto: false,
            hasPendingCameraPhoto: true,
            scenePhase: .inactive,
            isIOS: true
        )
        #expect(iosPendingCamera.preserveCamera)

        let iosBackground = AgentChatPhotoPickerLifecycle.shouldPreserveMediaPickerOnSceneDeactivation(
            isPickingPhotos: false,
            isAuthorizingPhotos: false,
            isTakingPhoto: true,
            isAuthorizingCamera: true,
            hasPendingCameraPhoto: true,
            scenePhase: .background,
            isIOS: true
        )
        #expect(!iosBackground.preservePhotos && !iosBackground.preserveCamera)

        let macInactive = AgentChatPhotoPickerLifecycle.shouldPreserveMediaPickerOnSceneDeactivation(
            isPickingPhotos: false,
            isAuthorizingPhotos: false,
            isTakingPhoto: true,
            scenePhase: .inactive,
            isIOS: false
        )
        #expect(!macInactive.preserveCamera)

        #expect(AgentChatPhotoPickerLifecycle.shouldIgnoreDisappear(isTakingPhoto: true, isIOS: true))
        #expect(!AgentChatPhotoPickerLifecycle.shouldIgnoreDisappear(isTakingPhoto: false, isIOS: true))
        #expect(!AgentChatPhotoPickerLifecycle.shouldIgnoreDisappear(isTakingPhoto: true, isIOS: false))

        // Camera submission defers on transient enabled == false / busy, uploads when ready,
        // and fails cleanly on target/revision change or missing Host support.
        let hostID = UUID()
        let bot = AgentChatPendingBotIdentity(hostID: hostID, conversationID: "orbiter-1", botRevision: 1)
        let pendingScope = AgentChatInputScope(pendingBot: bot, draftID: "orbiter-1")

        #expect(AgentChatPhotoPickerLifecycle.resolveCameraSubmission(
            pendingScope,
            instance: nil,
            draftID: "orbiter-1",
            pendingBot: bot,
            isVisible: true,
            sceneActive: true,
            enabled: true,
            isBusy: false,
            canStage: true
        ) == .upload(pendingScope))

        #expect(AgentChatPhotoPickerLifecycle.resolveCameraSubmission(
            pendingScope,
            instance: nil,
            draftID: "orbiter-1",
            pendingBot: bot,
            isVisible: true,
            sceneActive: true,
            enabled: false,
            isBusy: false,
            canStage: true
        ) == .deferUntilReady("Reconnecting to the Agent session. Your photo will attach once connected."))

        // #3a: During real Host disconnect/re-negotiation, both enabled == false AND canStage == false;
        // must still defer rather than failing permanently before capabilities re-negotiate.
        #expect(AgentChatPhotoPickerLifecycle.resolveCameraSubmission(
            pendingScope,
            instance: nil,
            draftID: "orbiter-1",
            pendingBot: bot,
            isVisible: true,
            sceneActive: true,
            enabled: false,
            isBusy: false,
            canStage: false
        ) == .deferUntilReady("Reconnecting to the Agent session. Your photo will attach once connected."))

        // Sibling (#3a): Photo Library validation during disconnect also reports reconnect rather than unsupported Host.
        #expect(AgentChatPhotoPickerLifecycle.validateSubmission(
            pendingScope,
            instance: nil,
            draftID: "orbiter-1",
            pendingBot: bot,
            isVisible: true,
            enabled: false,
            isBusy: false,
            canStage: false
        ) == .retryable("Reconnecting to the Agent session. Try Add again in a moment."))

        #expect(AgentChatPhotoPickerLifecycle.resolveCameraSubmission(
            pendingScope,
            instance: nil,
            draftID: "orbiter-1",
            pendingBot: .init(hostID: hostID, conversationID: "orbiter-1", botRevision: 2),
            isVisible: true,
            sceneActive: true,
            enabled: true,
            isBusy: false,
            canStage: true
        ) == .fail(AgentChatPhotoPickerLifecycle.targetChangedAttachmentMessage))

        #expect(AgentChatPhotoPickerLifecycle.resolveCameraSubmission(
            pendingScope,
            instance: nil,
            draftID: "orbiter-1",
            pendingBot: bot,
            isVisible: true,
            sceneActive: true,
            enabled: true,
            isBusy: false,
            canStage: false
        ) == .fail("Attachments require an updated Host connection."))

        // Client/Host shared 240-byte upload filename validation (#5).
        #expect(ChatStagedAttachmentParser.isValidUploadFilename(String(repeating: "a", count: 240)))
        #expect(!ChatStagedAttachmentParser.isValidUploadFilename(String(repeating: "a", count: 241)))
        #expect(!ChatStagedAttachmentParser.isValidUploadFilename("."))
        #expect(!ChatStagedAttachmentParser.isValidUploadFilename(".."))
        #expect(!ChatStagedAttachmentParser.isValidUploadFilename("bad\u{0007}name.txt"))
    }
}
