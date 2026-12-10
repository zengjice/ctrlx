import CtrlxNetworking
import Dependencies
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct AgentWorkflowTaskInput: View {
    let title: String
    @Binding var text: String
    let ids: [UUID]
    let attachments: [UUID: AgentWorkflowAttachment]
    let add: () -> Void
    let photos: () -> Void
    let canAddPhotos: Bool
    let receive: ([AgentWorkflowImageSource]) -> Void
    let remove: (UUID) -> Void
    let progress: (name: String, value: Double)?
    let error: String?
    var thumbnails: [UUID: Data] = [:]
    var pasteError: (String) -> Void = { _ in }
    @Environment(\.isEnabled) private var isEnabled
    @Dependency(ClipboardClient.self) private var clipboard
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            AgentWorkflowTextInput(title: title, text: $text, isEditable: isEnabled, receive: receive, pasteError: pasteError)
                // A locked task still allows selection and copying.
                .environment(\.isEnabled, true)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(title).foregroundStyle(.tertiary).padding(.top, 8).allowsHitTesting(false)
                    }
                }
            AgentWorkflowAttachmentRows(ids: ids, attachments: attachments, remove: remove, thumbnails: thumbnails)
            HStack(spacing: 16) {
                Menu {
                    Button("Photo Library…", action: photos).disabled(!canAddPhotos)
                    Button("Choose image files…", action: add)
                } label: { Label("Add images", symbol: .photoBadgePlus) }
                #if os(macOS)
                    PasteButton(supportedContentTypes: AgentWorkflowImageSource.contentTypes + [UTType(exportedAs: RoomNoteClipboardClient.contentType), .flatRTFD]) { providers in
                        do {
                            if let note = try clipboard.imageNoteContent() {
                                text += note.plainText
                                receive(note.images.map { .image(.init(data: $0.data, format: $0.format == .png ? .png : .jpeg)) })
                            } else {
                                receiveProviders(providers)
                            }
                        } catch { pasteError(error.localizedDescription) }
                    }
                    .labelStyle(.titleOnly)
                #endif
            }
            .buttonStyle(.borderless)
            Text("Paste or drop images here. Reference other files by their workspace paths.")
                .font(.caption).foregroundStyle(.secondary)
            if let progress {
                Text(progress.name).font(.caption)
                ProgressView(value: progress.value)
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onDrop(of: AgentWorkflowImageSource.contentTypes, isTargeted: $targeted) { providers in
            guard isEnabled, !providers.isEmpty else { return false }
            receiveProviders(providers)
            return true
        }
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 8).stroke(.tint, lineWidth: 2).allowsHitTesting(false)
            }
        }
    }

    private func receiveProviders(_ providers: [NSItemProvider]) {
        let images = providers.filter { provider in
            AgentWorkflowImageSource.contentTypes.contains { provider.hasItemConformingToTypeIdentifier($0.identifier) }
        }
        if !images.isEmpty {
            receive(images.map(AgentWorkflowImageSource.provider))
        }
    }
}
