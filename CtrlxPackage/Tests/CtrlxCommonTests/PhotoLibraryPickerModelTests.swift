#if os(iOS) || os(macOS)
    import CtrlxNetworking
    import Foundation
    import SwiftUI
    import Testing
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @Suite("PhotoLibraryPickerModel and AgentChat photo lifecycle")
    struct PhotoLibraryPickerModelTests {
        private func photo(_ id: String, modified: TimeInterval? = nil) -> PhotoLibraryPhoto {
            PhotoLibraryPhoto(
                id: id,
                modificationDate: modified.map(Date.init(timeIntervalSince1970:))
            )
        }

        private func workflowInstance(
            paneUUID: UUID = UUID(uuidString: "00000000-0000-0000-0000-000000000030")!,
            conversationID: String = "conv-1",
            workingDirectory: String = "/tmp/repo"
        ) -> AgentWorkflowInstance {
            AgentWorkflowInstance(
                hostID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                pluginID: "codex",
                processID: 100,
                processRuntimeID: "runtime-1",
                workspacePane: .init(
                    serverID: "host-1",
                    sessionID: UUID(uuidString: "00000000-0000-0000-0000-000000000010")!,
                    windowID: UUID(uuidString: "00000000-0000-0000-0000-000000000020")!,
                    paneID: paneUUID
                ),
                paneID: "%1",
                conversationID: conversationID,
                displayName: "Codex",
                workingDirectory: workingDirectory,
                capabilities: nil,
                readiness: .ready
            )
        }

        @Test
        func preheatPlannerResetsOnCollectionShrinkOrSwapAndKeepsIncrementalScroll() {
            // Initial preheat for 40 photos around index 20 -> window 4..<40.
            let first = PhotoLibraryPreheatPlanner.plan(
                previous: nil,
                collectionToken: 1,
                count: 40,
                around: 20,
                pixelSize: 220
            )
            #expect(first.resetAll)
            #expect(first.startIndices == Array(4..<40))
            #expect(first.stopIndices.isEmpty)
            #expect(first.nextWindow?.range == 4..<40)

            // Preserved path: scrolling within the SAME collection incrementally starts/stops in-bounds indices.
            let scrolled = PhotoLibraryPreheatPlanner.plan(
                previous: first.nextWindow,
                collectionToken: 1,
                count: 40,
                around: 0,
                pixelSize: 220
            )
            #expect(!scrolled.resetAll)
            #expect(scrolled.startIndices == Array(0..<4))
            #expect(scrolled.stopIndices == Array(32..<40))
            #expect(scrolled.nextWindow?.range == 0..<32)

            // Regression (#1): shrinking from 40 photos to 10 (delete or Limited reduction) resets all
            // and never produces out-of-bounds stopIndices >= 10.
            let shrunk = PhotoLibraryPreheatPlanner.plan(
                previous: first.nextWindow,
                collectionToken: 1,
                count: 10,
                around: 2,
                pixelSize: 220
            )
            #expect(shrunk.resetAll)
            #expect(shrunk.stopIndices.isEmpty)
            #expect(shrunk.startIndices == Array(0..<10))
            #expect(shrunk.nextWindow?.count == 10)

            // Replacing the fetch result object (different token) also resets safely.
            let swapped = PhotoLibraryPreheatPlanner.plan(
                previous: shrunk.nextWindow,
                collectionToken: 2,
                count: 10,
                around: 2,
                pixelSize: 220
            )
            #expect(swapped.resetAll)
            #expect(swapped.stopIndices.isEmpty)

            // Emptying the album resets preheating and clears the window.
            let empty = PhotoLibraryPreheatPlanner.plan(
                previous: swapped.nextWindow,
                collectionToken: 2,
                count: 0,
                around: 0,
                pixelSize: 220
            )
            #expect(empty.resetAll)
            #expect(empty.startIndices.isEmpty)
            #expect(empty.stopIndices.isEmpty)
            #expect(empty.nextWindow == nil)
        }

        @Test
        func selectionTracksOrderLimitAndResequencesOnDeselect() {
            var model = PhotoLibraryPickerModel(limit: 2)
            let p1 = photo("p1")
            let p2 = photo("p2")
            let p3 = photo("p3")

            #expect(model.toggle(p1) == .selected(1))
            #expect(model.toggle(p2) == .selected(2))
            #expect(model.selectionIndex(of: p1) == 1)
            #expect(model.selectionIndex(of: p2) == 2)
            #expect(model.isAtLimit)
            #expect(!model.canToggle(p3))

            // Tapping past the limit reports limitReached and increments feedback counter.
            #expect(model.toggle(p3) == .limitReached)
            #expect(model.limitNoticeCount == 1)
            #expect(model.selection == [p1, p2])

            // While adding is in progress, toggles are ignored.
            #expect(model.toggle(p1, isAdding: true) == .ignored)
            #expect(model.selection == [p1, p2])

            // Deselecting p1 renumbers p2 to 1 and frees one slot.
            #expect(model.toggle(p1) == .deselected)
            #expect(model.selectionIndex(of: p1) == nil)
            #expect(model.selectionIndex(of: p2) == 1)
            #expect(!model.isAtLimit)
            #expect(model.toggle(p3) == .selected(2))
            #expect(model.selection == [p2, p3])
        }

        @Test
        func previewDirectAddSendsCurrentPhotoWhenSelectionIsEmpty() {
            var model = PhotoLibraryPickerModel(limit: 5)
            let p1 = photo("p1")
            let p2 = photo("p2")

            #expect(!model.canSubmitFromGrid)
            #expect(!model.canSubmitFromPreview)

            // Decision 1A: With empty selection in preview, Add directly submits current photo.
            model.openAlbumPreview(at: p1, albumIndex: 0)
            #expect(!model.canSubmitFromGrid)
            #expect(model.canSubmitFromPreview)
            #expect(model.submitButtonTitle(fromPreview: true) == "Add")
            #expect(model.photosToSubmit(fromPreview: true) == [p1])
            #expect(model.photosToSubmit(fromPreview: false).isEmpty)

            // Swiping to p2 updates direct-add target to p2.
            model.updatePreviewPhoto(p2, albumIndex: 1)
            #expect(model.photosToSubmit(fromPreview: true) == [p2])

            // Once any photo is explicitly selected, preview Add sends the selected list only.
            #expect(model.toggle(p1) == .selected(1))
            #expect(model.submitButtonTitle(fromPreview: true) == "Add (1)")
            #expect(model.photosToSubmit(fromPreview: true) == [p1])
            #expect(model.photosToSubmit(fromPreview: false) == [p1])

            // User explicitly deselecting their own selection still keeps normal 1A direct add.
            #expect(model.toggle(p1) == .deselected)
            #expect(!model.requiresExplicitSelectionAfterExternalClear)
            #expect(model.photosToSubmit(fromPreview: true) == [p2])

            // Zero remaining slots never allows direct add.
            var zeroLimit = PhotoLibraryPickerModel(limit: 0)
            zeroLimit.openAlbumPreview(at: p1, albumIndex: 0)
            #expect(!zeroLimit.canSubmitFromPreview)
            #expect(zeroLimit.photosToSubmit(fromPreview: true).isEmpty)
        }

        @Test
        func externalDeletionOrEditClearingSelectionBlocksSilentDirectAddOfOtherPhoto() {
            var model = PhotoLibraryPickerModel(limit: 5)
            let photoA = photo("A", modified: 100)
            let photoB = photo("B", modified: 100)
            let photoC = photo("C", modified: 100)

            // Select A, then open preview on unselected B.
            #expect(model.toggle(photoA) == .selected(1))
            model.openAlbumPreview(at: photoB, albumIndex: 1)
            #expect(model.photosToSubmit(fromPreview: true) == [photoA])

            // Regression (#2): External deletion/revocation removes A -> selection becomes empty,
            // reconcile flags removedSelectedPhoto & clearedSelectionExternally, and Add must NOT silently send B.
            let albumAfterDelete = [photoB, photoC]
            let deleteResult = model.reconcile(
                accessiblePhotos: [photoB],
                albumCount: albumAfterDelete.count,
                albumIndexForID: { id in albumAfterDelete.firstIndex { $0.id == id } },
                albumPhotoAt: { index in albumAfterDelete.indices.contains(index) ? albumAfterDelete[index] : nil }
            )
            #expect(deleteResult.removedSelectedPhoto)
            #expect(!deleteResult.editedSelectedPhoto)
            #expect(deleteResult.clearedSelectionExternally)
            #expect(model.selection.isEmpty)
            #expect(model.requiresExplicitSelectionAfterExternalClear)
            #expect(!model.canSubmitFromPreview)
            #expect(model.photosToSubmit(fromPreview: true).isEmpty)

            // Swiping to C does not silently re-enable direct-add without explicit confirmation.
            model.updatePreviewPhoto(photoC, albumIndex: 1)
            #expect(model.photosToSubmit(fromPreview: true).isEmpty)

            // Explicitly selecting C confirms the user's intent and re-enables submission.
            #expect(model.toggle(photoC) == .selected(1))
            #expect(!model.requiresExplicitSelectionAfterExternalClear)
            #expect(model.photosToSubmit(fromPreview: true) == [photoC])

            // Same protection applies when external edit clears the only selected photo while previewing B.
            model.updatePreviewPhoto(photoB, albumIndex: 0)
            let photoCEdited = photo("C", modified: 200)
            let albumAfterEdit = [photoB, photoCEdited]
            let editResult = model.reconcile(
                accessiblePhotos: [photoB, photoCEdited],
                albumCount: albumAfterEdit.count,
                albumIndexForID: { id in albumAfterEdit.firstIndex { $0.id == id } },
                albumPhotoAt: { index in albumAfterEdit.indices.contains(index) ? albumAfterEdit[index] : nil }
            )
            #expect(editResult.editedSelectedPhoto)
            #expect(editResult.clearedSelectionExternally)
            #expect(model.photosToSubmit(fromPreview: true).isEmpty)

            // Closing and reopening preview restores normal 1A empty-selection direct add.
            _ = model.closePreview()
            #expect(!model.requiresExplicitSelectionAfterExternalClear)
            model.openAlbumPreview(at: photoB, albumIndex: 0)
            #expect(model.photosToSubmit(fromPreview: true) == [photoB])
        }

        @Test
        func selectedPreviewAutoReturnsToGridWhenLastPhotoIsDeselected() {
            var model = PhotoLibraryPickerModel(limit: 5)
            let p1 = photo("p1")
            let p2 = photo("p2")
            _ = model.toggle(p1)
            _ = model.toggle(p2)

            model.openSelectedPreview()
            #expect(model.preview == .init(scope: .selected, currentPhoto: p1))

            // Deselecting p1 advances to remaining selected photo p2.
            #expect(model.toggle(p1) == .deselected)
            #expect(model.preview == .init(scope: .selected, currentPhoto: p2))

            // Deselecting the last selected photo auto-returns to the grid.
            #expect(model.toggle(p2) == .deselected)
            #expect(model.preview == nil)
            #expect(model.selection.isEmpty)
        }

        @Test
        func albumPreviewSyncsScrollTargetAndHandlesCrossAlbumSelectedStripJump() {
            var model = PhotoLibraryPickerModel(limit: 5)
            let pFromScreenshots = photo("ss-1")
            let pAlbum0 = photo("a-0")
            let pAlbum1 = photo("a-1")
            let pAlbum2 = photo("a-2")

            // Select one photo from another album and one from current album.
            _ = model.toggle(pFromScreenshots)
            _ = model.toggle(pAlbum2)

            model.openAlbumPreview(at: pAlbum0, albumIndex: 0)
            model.updatePreviewPhoto(pAlbum1, albumIndex: 1)
            #expect(model.lastViewedAlbumPhotoID == "a-1")
            #expect(model.lastAlbumPreviewIndex == 1)

            // Jumping to a selected photo present in the current album keeps .album scope.
            let currentAlbum = [pAlbum0, pAlbum1, pAlbum2]
            model.jumpToSelectedPhoto(pAlbum2) { id in
                currentAlbum.firstIndex { $0.id == id }
            }
            #expect(model.preview == .init(scope: .album, currentPhoto: pAlbum2))
            #expect(model.lastViewedAlbumPhotoID == "a-2")
            #expect(model.lastAlbumPreviewIndex == 2)

            // Closing album preview returns the last viewed photo ID for grid scroll sync.
            #expect(model.closePreview() == "a-2")
            #expect(model.preview == nil)

            // Re-open album preview and jump to a cross-album selected photo -> switches to .selected scope.
            model.openAlbumPreview(at: pAlbum0, albumIndex: 0)
            model.jumpToSelectedPhoto(pFromScreenshots) { id in
                currentAlbum.firstIndex { $0.id == id }
            }
            #expect(model.preview == .init(scope: .selected, currentPhoto: pFromScreenshots))
            #expect(model.closePreview() == nil)
        }

        @Test
        func reconcileHandlesEditedDeletedAndRevokedPhotos() {
            var model = PhotoLibraryPickerModel(limit: 5)
            let p1Old = photo("p1", modified: 100)
            let p1Edited = photo("p1", modified: 200)
            let p2 = photo("p2", modified: 100)
            let p3 = photo("p3", modified: 100)

            _ = model.toggle(p1Old)
            _ = model.toggle(p2)
            model.openAlbumPreview(at: p1Old, albumIndex: 0)

            // Background edit on p1 removes p1 from selection (reporting edit), keeps p2,
            // and refreshes the preview snapshot to p1Edited so the user sees the updated image.
            let albumAfterEdit = [p1Edited, p2, p3]
            let editResult = model.reconcile(
                accessiblePhotos: [p1Edited, p2],
                albumCount: albumAfterEdit.count,
                albumIndexForID: { id in albumAfterEdit.firstIndex { $0.id == id } },
                albumPhotoAt: { index in albumAfterEdit.indices.contains(index) ? albumAfterEdit[index] : nil }
            )
            #expect(editResult.editedSelectedPhoto)
            #expect(!editResult.removedSelectedPhoto)
            #expect(!editResult.clearedSelectionExternally)
            #expect(model.selection == [p2])
            #expect(model.preview == .init(scope: .album, currentPhoto: p1Edited))

            // Deleting p1Edited advances album preview to the neighbor at index 0 (p2).
            let albumAfterDelete = [p2, p3]
            let deleteResult = model.reconcile(
                accessiblePhotos: [p2],
                albumCount: albumAfterDelete.count,
                albumIndexForID: { id in albumAfterDelete.firstIndex { $0.id == id } },
                albumPhotoAt: { index in albumAfterDelete.indices.contains(index) ? albumAfterDelete[index] : nil }
            )
            #expect(!deleteResult.editedSelectedPhoto)
            #expect(!deleteResult.removedSelectedPhoto)
            #expect(model.preview == .init(scope: .album, currentPhoto: p2))

            // Revoking access clears selection and preview completely.
            model.clearForRevokedAccess()
            #expect(model.selection.isEmpty)
            #expect(model.preview == nil)
            #expect(model.lastViewedAlbumPhotoID == nil)
        }

        @Test
        func reconcileClosesSelectedPreviewWhenAllSelectedAssetsDisappear() {
            var model = PhotoLibraryPickerModel(limit: 5)
            let p1 = photo("p1")
            _ = model.toggle(p1)
            model.openSelectedPreview()

            let result = model.reconcile(
                accessiblePhotos: [],
                albumCount: 0,
                albumIndexForID: { _ in nil },
                albumPhotoAt: { _ in nil }
            )
            #expect(!result.editedSelectedPhoto)
            #expect(result.removedSelectedPhoto)
            #expect(result.clearedSelectionExternally)
            #expect(model.selection.isEmpty)
            #expect(model.preview == nil)
        }

        @Test
        func emptySelectionPreviewRemovalBlocksSilentDirectAddOfReplacementPhoto() {
            var model = PhotoLibraryPickerModel(limit: 5)
            let pA = photo("pA")
            let pB = photo("pB")
            let pC = photo("pC")

            // Empty selection previewing A -> normal 1A direct add targets A.
            model.openAlbumPreview(at: pA, albumIndex: 0)
            #expect(model.photosToSubmit(fromPreview: true) == [pA])
            #expect(model.canSubmitFromPreview)

            // Regression (#2): External deletion removes A and falls back to B;
            // direct Add must be blocked until user confirms B or reopens preview.
            let remaining = [pB, pC]
            let deleteResult = model.reconcile(
                accessiblePhotos: remaining,
                albumCount: remaining.count,
                albumIndexForID: { id in remaining.firstIndex { $0.id == id } },
                albumPhotoAt: { index in remaining.indices.contains(index) ? remaining[index] : nil }
            )
            #expect(deleteResult.replacedPreviewPhoto)
            #expect(!deleteResult.removedSelectedPhoto)
            #expect(!deleteResult.clearedSelectionExternally)
            #expect(model.preview == .init(scope: .album, currentPhoto: pB))
            #expect(model.requiresExplicitSelectionAfterExternalClear)
            #expect(model.photosToSubmit(fromPreview: true).isEmpty)
            #expect(!model.canSubmitFromPreview)

            // Explicitly selecting replacement B confirms intent and re-enables Add.
            #expect(model.toggle(pB) == .selected(1))
            #expect(!model.requiresExplicitSelectionAfterExternalClear)
            #expect(model.photosToSubmit(fromPreview: true) == [pB])

            // Preserved path: When a different photo (pB) is selected and unselected preview photo (pC) disappears,
            // Add continues to target the explicit selection [pB] without blocking.
            model.openAlbumPreview(at: pC, albumIndex: 1)
            let onlyB = [pB]
            let preservedResult = model.reconcile(
                accessiblePhotos: onlyB,
                albumCount: onlyB.count,
                albumIndexForID: { id in onlyB.firstIndex { $0.id == id } },
                albumPhotoAt: { index in onlyB.indices.contains(index) ? onlyB[index] : nil }
            )
            #expect(preservedResult.replacedPreviewPhoto)
            #expect(!model.requiresExplicitSelectionAfterExternalClear)
            #expect(model.photosToSubmit(fromPreview: true) == [pB])

            // Closing and reopening preview with empty selection restores normal 1A direct add.
            _ = model.toggle(pB)
            model.openAlbumPreview(at: pA, albumIndex: 0)
            _ = model.reconcile(
                accessiblePhotos: onlyB,
                albumCount: onlyB.count,
                albumIndexForID: { id in onlyB.firstIndex { $0.id == id } },
                albumPhotoAt: { index in onlyB.indices.contains(index) ? onlyB[index] : nil }
            )
            #expect(!model.canSubmitFromPreview)
            _ = model.closePreview()
            model.openAlbumPreview(at: pB, albumIndex: 0)
            #expect(model.photosToSubmit(fromPreview: true) == [pB])
        }

        @Test
        func macReconcileClearsDeletedPreviewAndUpdatesEditedPreviewWithoutAdjacentFallback() {
            var model = PhotoLibraryPickerModel(limit: 5)
            let p1Old = photo("mac-1", modified: 100)
            let p1Edited = photo("mac-1", modified: 200)
            let p2 = photo("mac-2", modified: 100)

            model.openAlbumPreview(at: p1Old, albumIndex: 0)

            // Editing current preview updates snapshot without closing preview.
            let editResult = model.reconcile(
                accessiblePhotos: [p1Edited, p2],
                albumCount: 2,
                albumIndexForID: { _ in nil },
                albumPhotoAt: { index in index == 0 ? p1Edited : p2 },
                fallbackToAdjacentAlbumPhoto: false
            )
            #expect(!editResult.replacedPreviewPhoto)
            #expect(model.preview == .init(scope: .album, currentPhoto: p1Edited))

            // Regression (#6): Deleting current preview on macOS clears preview back to grid
            // instead of substituting an adjacent photo.
            let deleteResult = model.reconcile(
                accessiblePhotos: [p2],
                albumCount: 1,
                albumIndexForID: { id in id == p2.id ? 0 : nil },
                albumPhotoAt: { index in index == 0 ? p2 : nil },
                fallbackToAdjacentAlbumPhoto: false
            )
            #expect(!deleteResult.replacedPreviewPhoto)
            #expect(model.preview == nil)
        }

        @Test
        func agentChatPhotoPickerLifecyclePreservesOnlyAuthorizingInactiveAndValidatesRetryableVsTargetChange() throws {
            #expect(AgentChatPhotoPickerLifecycle.maximumPhotos == 8)

            // Regression (#3): iOS preserves active photo picker ONLY across transient `.inactive`
            // caused by an active photo-access authorization interaction; Control Center (`.inactive`
            // without authorization) and true `.background` both cancel cleanly.
            #expect(AgentChatPhotoPickerLifecycle.shouldPreservePickerOnSceneDeactivation(
                isPickingPhotos: true,
                isAuthorizingPhotos: true,
                scenePhase: .inactive,
                isIOS: true
            ))
            #expect(!AgentChatPhotoPickerLifecycle.shouldPreservePickerOnSceneDeactivation(
                isPickingPhotos: true,
                isAuthorizingPhotos: false,
                scenePhase: .inactive,
                isIOS: true
            ))
            #expect(!AgentChatPhotoPickerLifecycle.shouldPreservePickerOnSceneDeactivation(
                isPickingPhotos: true,
                isAuthorizingPhotos: true,
                scenePhase: .background,
                isIOS: true
            ))
            #expect(!AgentChatPhotoPickerLifecycle.shouldPreservePickerOnSceneDeactivation(
                isPickingPhotos: false,
                isAuthorizingPhotos: true,
                scenePhase: .inactive,
                isIOS: true
            ))
            #expect(!AgentChatPhotoPickerLifecycle.shouldPreservePickerOnSceneDeactivation(
                isPickingPhotos: true,
                isAuthorizingPhotos: true,
                scenePhase: .active,
                isIOS: true
            ))
            // macOS keeps existing cancellation semantics.
            #expect(!AgentChatPhotoPickerLifecycle.shouldPreservePickerOnSceneDeactivation(
                isPickingPhotos: true,
                isAuthorizingPhotos: true,
                scenePhase: .inactive,
                isIOS: false
            ))

            let original = workflowInstance()
            let scope = AgentChatInputScope(instance: original, draftID: "draft-A")

            // On returning to .active, identity validation does NOT require enabled == true yet
            // (ChatConversationView refreshes verifiedReadID asynchronously).
            #expect(AgentChatPhotoPickerLifecycle.isTargetIdentityValid(
                scope,
                instance: original,
                draftID: "draft-A",
                isVisible: true
            ))
            #expect(!AgentChatPhotoPickerLifecycle.isTargetIdentityValid(
                scope,
                instance: original,
                draftID: "draft-B",
                isVisible: true
            ))
            #expect(try !AgentChatPhotoPickerLifecycle.isTargetIdentityValid(
                scope,
                instance: workflowInstance(paneUUID: #require(UUID(uuidString: "00000000-0000-0000-0000-000000000031"))),
                draftID: "draft-A",
                isVisible: true
            ))
            #expect(!AgentChatPhotoPickerLifecycle.isTargetIdentityValid(
                scope,
                instance: workflowInstance(conversationID: "conv-2"),
                draftID: "draft-A",
                isVisible: true
            ))
            #expect(!AgentChatPhotoPickerLifecycle.isTargetIdentityValid(
                scope,
                instance: workflowInstance(workingDirectory: "/tmp/other"),
                draftID: "draft-A",
                isVisible: true
            ))
            #expect(!AgentChatPhotoPickerLifecycle.isTargetIdentityValid(
                scope,
                instance: original,
                draftID: "draft-A",
                isVisible: false
            ))

            // Regression (#4): Submission validation distinguishes retryable temporary states
            // (throws error back to picker while preserving scope) vs permanent target changes.
            #expect(AgentChatPhotoPickerLifecycle.validateSubmission(
                scope,
                instance: original,
                draftID: "draft-A",
                isVisible: true,
                enabled: true,
                isBusy: false,
                canStage: true
            ) == .ready(scope))

            if
                case .retryable = AgentChatPhotoPickerLifecycle.validateSubmission(
                    scope,
                    instance: original,
                    draftID: "draft-A",
                    isVisible: true,
                    enabled: false,
                    isBusy: false,
                    canStage: true
                ) {
                // Expected: parent still refreshing or temporarily offline -> keep picker & allow retry.
            } else {
                Issue.record("Expected retryable validation when enabled is temporarily false.")
            }

            if
                case .retryable = AgentChatPhotoPickerLifecycle.validateSubmission(
                    scope,
                    instance: original,
                    draftID: "draft-A",
                    isVisible: true,
                    enabled: true,
                    isBusy: true,
                    canStage: true
                ) {
                // Expected.
            } else {
                Issue.record("Expected retryable validation when busy.")
            }

            if
                case .retryable = AgentChatPhotoPickerLifecycle.validateSubmission(
                    scope,
                    instance: original,
                    draftID: "draft-A",
                    isVisible: true,
                    enabled: true,
                    isBusy: false,
                    canStage: false
                ) {
                // Expected.
            } else {
                Issue.record("Expected retryable validation when Host lacks staging support.")
            }

            if
                case .targetChanged = AgentChatPhotoPickerLifecycle.validateSubmission(
                    scope,
                    instance: workflowInstance(conversationID: "conv-2"),
                    draftID: "draft-A",
                    isVisible: true,
                    enabled: true,
                    isBusy: false,
                    canStage: true
                ) {
                // Expected.
            } else {
                Issue.record("Expected targetChanged when conversation changed.")
            }
        }
    }
#endif
