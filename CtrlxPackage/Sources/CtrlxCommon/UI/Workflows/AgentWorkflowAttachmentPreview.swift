import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowAttachmentPreview: View {
    let attachment: AgentWorkflowAttachment
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    @State private var data: Data?
    @State private var error: String?
    @State private var retry = 0
    @State private var showingPreview = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AgentWorkflowAttachmentLabel(attachment: attachment)
            if let data {
                Button { showingPreview = true } label: {
                    AgentWorkflowImageThumbnail(data: data)
                        .frame(maxWidth: .infinity, maxHeight: 300, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Preview \(attachment.name)")
                .accessibilityIdentifier("workflow-run-image-\(attachment.id)")
            } else if let error {
                Text(error).font(.caption).foregroundStyle(.secondary)
                Button("Retry loading image") { retry += 1 }.disabled(!endpoint.isConnected)
            } else if endpoint.isConnected {
                ProgressView("Loading image…")
            } else {
                Text("Connect to the Host to load this image.").foregroundStyle(.secondary)
            }
        }
        .task(id: "\(endpoint.isConnected):\(retry)") {
            guard data == nil, endpoint.isConnected else { return }
            error = nil
            do {
                let bytes = try await endpoint.imageData(attachment, hostID: hostID)
                guard PhotoPreviewImage(data: bytes) != nil else { throw AgentWorkflowError("The workflow image could not be decoded.") }
                try Task.checkCancellation()
                data = bytes
            } catch is CancellationError {
                // Reconnect and navigation own the lifetime of this read.
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                }
            }
        }
        .sheet(isPresented: $showingPreview) {
            if let data, let image = PhotoPreviewImage(data: data) {
                VStack(spacing: 8) {
                    HStack {
                        Text(attachment.name).font(.headline).lineLimit(1)
                        Spacer()
                        Button("Done") { showingPreview = false }.keyboardShortcut(.cancelAction)
                    }.padding()
                    ZoomablePhotoPreview(image: image)
                }
                #if os(macOS)
                .frame(minWidth: 520, idealWidth: 800, minHeight: 430, idealHeight: 600)
                #endif
            }
        }
    }
}
