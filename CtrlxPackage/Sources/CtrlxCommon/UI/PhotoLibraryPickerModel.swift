#if os(iOS) || os(macOS)
    import Foundation

    package enum PhotoLibraryPreviewScope: Equatable, Sendable {
        case album
        case selected
    }

    package struct PhotoLibraryPreviewSession: Equatable, Sendable {
        package var scope: PhotoLibraryPreviewScope
        package var currentPhoto: PhotoLibraryPhoto

        package init(scope: PhotoLibraryPreviewScope, currentPhoto: PhotoLibraryPhoto) {
            self.scope = scope
            self.currentPhoto = currentPhoto
        }
    }

    package enum PhotoLibraryToggleOutcome: Equatable, Sendable {
        case selected(Int)
        case deselected
        case limitReached
        case ignored
    }

    package struct PhotoLibraryReconcileResult: Equatable, Sendable {
        package let editedSelectedPhoto: Bool
        package let removedSelectedPhoto: Bool
        package let clearedSelectionExternally: Bool
        package let replacedPreviewPhoto: Bool

        package init(
            editedSelectedPhoto: Bool,
            removedSelectedPhoto: Bool = false,
            clearedSelectionExternally: Bool = false,
            replacedPreviewPhoto: Bool = false
        ) {
            self.editedSelectedPhoto = editedSelectedPhoto
            self.removedSelectedPhoto = removedSelectedPhoto
            self.clearedSelectionExternally = clearedSelectionExternally
            self.replacedPreviewPhoto = replacedPreviewPhoto
        }
    }

    /// Pure value-type state machine for PhotoLibraryPicker selection, preview navigation,
    /// direct-add resolution, cross-album jumps, and photo-library change reconciliation.
    package struct PhotoLibraryPickerModel: Equatable, Sendable {
        package let limit: Int
        package private(set) var selection: [PhotoLibraryPhoto] = []
        package private(set) var preview: PhotoLibraryPreviewSession?
        package private(set) var lastViewedAlbumPhotoID: String?
        package private(set) var lastAlbumPreviewIndex: Int?
        package private(set) var limitNoticeCount = 0
        package private(set) var requiresExplicitSelectionAfterExternalClear = false

        package init(limit: Int) {
            self.limit = max(0, limit)
        }

        package var isAtLimit: Bool {
            selection.count >= limit
        }

        package var canSubmitFromGrid: Bool {
            !selection.isEmpty && limit >= 1
        }

        package var canSubmitFromPreview: Bool {
            !photosToSubmit(fromPreview: true).isEmpty
        }

        package func selectionIndex(of photo: PhotoLibraryPhoto) -> Int? {
            selection.firstIndex { $0.id == photo.id }.map { $0 + 1 }
        }

        package func isSelected(_ photo: PhotoLibraryPhoto) -> Bool {
            selectionIndex(of: photo) != nil
        }

        package func canToggle(_ photo: PhotoLibraryPhoto, isAdding: Bool = false) -> Bool {
            !isAdding && (isSelected(photo) || selection.count < limit)
        }

        package func photosToSubmit(fromPreview: Bool) -> [PhotoLibraryPhoto] {
            guard limit >= 1 else { return [] }
            if !selection.isEmpty {
                return selection
            }
            if fromPreview, !requiresExplicitSelectionAfterExternalClear, let current = preview?.currentPhoto {
                return [current]
            }
            return []
        }

        package func submitButtonTitle(fromPreview _: Bool) -> String {
            selection.isEmpty ? "Add" : "Add (\(selection.count))"
        }

        @discardableResult
        package mutating func toggle(_ photo: PhotoLibraryPhoto, isAdding: Bool = false) -> PhotoLibraryToggleOutcome {
            guard !isAdding else { return .ignored }
            if let index = selection.firstIndex(where: { $0.id == photo.id }) {
                selection.remove(at: index)
                if preview?.scope == .selected {
                    if selection.isEmpty {
                        preview = nil
                    } else if preview?.currentPhoto.id == photo.id {
                        let nextIndex = min(index, selection.count - 1)
                        preview = .init(scope: .selected, currentPhoto: selection[nextIndex])
                    }
                }
                return .deselected
            }
            guard selection.count < limit else {
                limitNoticeCount += 1
                return .limitReached
            }
            selection.append(photo)
            requiresExplicitSelectionAfterExternalClear = false
            return .selected(selection.count)
        }

        package mutating func openAlbumPreview(at photo: PhotoLibraryPhoto, albumIndex: Int? = nil) {
            preview = .init(scope: .album, currentPhoto: photo)
            lastViewedAlbumPhotoID = photo.id
            lastAlbumPreviewIndex = albumIndex
            requiresExplicitSelectionAfterExternalClear = false
        }

        package mutating func openSelectedPreview(startingAt photo: PhotoLibraryPhoto? = nil) {
            let target = photo.flatMap { candidate in
                selection.first { $0.id == candidate.id }
            } ?? selection.first
            guard let target else { return }
            preview = .init(scope: .selected, currentPhoto: target)
            requiresExplicitSelectionAfterExternalClear = false
        }

        package mutating func updatePreviewPhoto(_ photo: PhotoLibraryPhoto, albumIndex: Int? = nil) {
            guard var session = preview else { return }
            session.currentPhoto = photo
            preview = session
            if session.scope == .album {
                lastViewedAlbumPhotoID = photo.id
                if let albumIndex {
                    lastAlbumPreviewIndex = albumIndex
                }
            }
        }

        package mutating func jumpToSelectedPhoto(
            _ photo: PhotoLibraryPhoto,
            albumIndexForID: (String) -> Int?
        ) {
            guard let matched = selection.first(where: { $0.id == photo.id }) else { return }
            if preview?.scope == .album, let index = albumIndexForID(matched.id) {
                preview = .init(scope: .album, currentPhoto: matched)
                lastViewedAlbumPhotoID = matched.id
                lastAlbumPreviewIndex = index
            } else {
                preview = .init(scope: .selected, currentPhoto: matched)
            }
        }

        @discardableResult
        package mutating func closePreview() -> String? {
            let scrollTarget = preview?.scope == .album ? lastViewedAlbumPhotoID : nil
            preview = nil
            requiresExplicitSelectionAfterExternalClear = false
            return scrollTarget
        }

        package mutating func clearForRevokedAccess() {
            selection = []
            preview = nil
            lastViewedAlbumPhotoID = nil
            lastAlbumPreviewIndex = nil
            requiresExplicitSelectionAfterExternalClear = false
        }

        @discardableResult
        package mutating func reconcile(
            accessiblePhotos: [PhotoLibraryPhoto],
            albumCount: Int,
            albumIndexForID: (String) -> Int?,
            albumPhotoAt: (Int) -> PhotoLibraryPhoto?,
            fallbackToAdjacentAlbumPhoto: Bool = true
        ) -> PhotoLibraryReconcileResult {
            let accessibleByID = Dictionary(uniqueKeysWithValues: accessiblePhotos.map { ($0.id, $0) })
            let hadSelection = !selection.isEmpty
            let editedSelectedPhoto = selection.contains { selected in
                guard let current = accessibleByID[selected.id] else { return false }
                return current != selected
            }
            let removedSelectedPhoto = selection.contains { selected in
                accessibleByID[selected.id] == nil
            }
            let previousSelectedIndex = preview.flatMap { session in
                session.scope == .selected ? selection.firstIndex { $0.id == session.currentPhoto.id } : nil
            }
            selection.removeAll { selected in
                accessibleByID[selected.id] != selected
            }
            let clearedSelectionExternally = hadSelection && selection.isEmpty
            if clearedSelectionExternally, preview != nil {
                requiresExplicitSelectionAfterExternalClear = true
            }

            var replacedPreviewPhoto = false
            if var session = preview {
                switch session.scope {
                case .selected:
                    if selection.isEmpty {
                        preview = nil
                        requiresExplicitSelectionAfterExternalClear = false
                    } else if let current = selection.first(where: { $0.id == session.currentPhoto.id }) {
                        session.currentPhoto = current
                        preview = session
                    } else {
                        let fallbackIndex = min(previousSelectedIndex ?? 0, selection.count - 1)
                        session.currentPhoto = selection[fallbackIndex]
                        preview = session
                    }
                case .album:
                    if !fallbackToAdjacentAlbumPhoto {
                        if let current = accessibleByID[session.currentPhoto.id] {
                            session.currentPhoto = current
                            preview = session
                        } else {
                            preview = nil
                            requiresExplicitSelectionAfterExternalClear = false
                        }
                    } else if let current = accessibleByID[session.currentPhoto.id], let index = albumIndexForID(current.id) {
                        session.currentPhoto = current
                        preview = session
                        lastViewedAlbumPhotoID = current.id
                        lastAlbumPreviewIndex = index
                    } else if albumCount > 0 {
                        let fallbackIndex = min(lastAlbumPreviewIndex ?? 0, albumCount - 1)
                        if let replacement = albumPhotoAt(fallbackIndex) {
                            session.currentPhoto = replacement
                            preview = session
                            lastViewedAlbumPhotoID = replacement.id
                            lastAlbumPreviewIndex = fallbackIndex
                            replacedPreviewPhoto = true
                            if selection.isEmpty {
                                requiresExplicitSelectionAfterExternalClear = true
                            }
                        } else {
                            preview = nil
                            requiresExplicitSelectionAfterExternalClear = false
                        }
                    } else {
                        preview = nil
                        requiresExplicitSelectionAfterExternalClear = false
                    }
                }
            }

            return PhotoLibraryReconcileResult(
                editedSelectedPhoto: editedSelectedPhoto,
                removedSelectedPhoto: removedSelectedPhoto,
                clearedSelectionExternally: clearedSelectionExternally,
                replacedPreviewPhoto: replacedPreviewPhoto
            )
        }
    }
#endif
