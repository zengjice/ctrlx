import CtrlxServerCore
import CtrlxServerRuntime
import AppKit
import CtrlxCommon
import Dependencies
import SwiftUI

@MainActor
struct CacheSettingsView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @State private var chatBytes: Int64?
    @Dependency(FileBrowserDownloadClient.self) private var downloads
    @Dependency(NetworkCacheClient.self) private var network

    private enum Action { case refresh, cleanFiles, clearNetwork, clearChat }
    @State private var isBusy = false
    @State private var files: FileBrowserDownloadCacheInfo?
    @State private var networkInfo: NetworkCacheInfo?
    @State private var error: String?
    @State private var status: String?

    var body: some View {
        Form {
            Section("On This Mac") {
                HStack {
                    LabeledContent("Total disk cache") {
                        if let files, let networkInfo {
                            Text(bytes(files.sizeBytes + networkInfo.diskBytes + (chatBytes ?? 0)))
                                .monospacedDigit()
                        } else {
                            Text("—").foregroundStyle(.secondary)
                        }
                    }
                    if isBusy {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel("Updating cache information")
                    }
                    Button {
                        Task { await perform(.refresh) }
                    } label: {
                        Label("Refresh", symbol: .arrowClockwise)
                    }
                    .disabled(isBusy)
                    .accessibilityIdentifier("cache-refresh")
                }
                if let error {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                        .accessibilityIdentifier("cache-error")
                }
                if let status {
                    Text(status).foregroundStyle(.secondary)
                        .accessibilityIdentifier("cache-status")
                }
            }
            .settingsAnchor(.cache)

            Section {
                if let files {
                    LabeledContent("Size", value: bytes(files.sizeBytes))
                    LabeledContent("Cache limit", value: bytes(files.maximumBytes))
                    LabeledContent("Available to clean", value: bytes(files.reclaimableBytes))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(files.directory.path)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("cache-files-path")
                        HStack {
                            Button("Copy Path") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(files.directory.path, forType: .string)
                            }
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([files.directory])
                            }
                            .disabled(!files.exists)
                            Spacer()
                            Button("Clean Expired Copies") {
                                Task { await perform(.cleanFiles) }
                            }
                            .disabled(isBusy || files.reclaimableBytes == 0)
                            .accessibilityIdentifier("cache-clean-files")
                        }
                    }
                } else if !isBusy {
                    Text("File cache information unavailable.").foregroundStyle(.secondary)
                }
            } header: {
                Text("Downloaded File Copies")
            } footer: {
                Text("Copies are kept for 24 hours after use. Cleanup removes expired copies while keeping active downloads and previews.")
            }

            if let chatBytes {
                Section {
                    LabeledContent("Size", value: bytes(chatBytes))
                    Button("Clear Chat History Cache") {
                        Task { await perform(.clearChat) }
                    }.disabled(isBusy || chatBytes == 0)
                } header: {
                    Text("Agent Chat")
                } footer: {
                    Text("Clears the local index. Native conversations, drafts and delivery receipts are preserved. Open chats rebuild their index as needed.")
                }
            }

            Section {
                if let networkInfo {
                    LabeledContent("Disk", value: "\(bytes(networkInfo.diskBytes)) of \(bytes(networkInfo.diskCapacity))")
                    LabeledContent("Memory", value: "\(bytes(networkInfo.memoryBytes)) of \(bytes(networkInfo.memoryCapacity))")
                    LabeledContent("Location", value: "Managed by macOS")
                    HStack {
                        Spacer()
                        Button("Clear Network Cache") {
                            Task { await perform(.clearNetwork) }
                        }
                        .disabled(isBusy || networkInfo.diskBytes + networkInfo.memoryBytes == 0)
                        .accessibilityIdentifier("cache-clear-network")
                    }
                }
            } header: {
                Text("Network Cache")
            } footer: {
                Text("Cached network responses are downloaded again when needed.")
            }
        }
        .formStyle(.grouped)
        .task { await perform(.refresh) }
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func perform(_ action: Action) async {
        guard !isBusy else { return }
        isBusy = true
        error = nil
        status = nil
        defer { isBusy = false }
        do {
            switch action {
            case .refresh:
                let info = await network.info()
                guard !Task.isCancelled else { return }
                networkInfo = info
                let infoFiles = try await downloads.cacheInfo()
                guard !Task.isCancelled else { return }
                files = infoFiles
                chatBytes = try await coordinator.agentChatIndex?.diskBytes()
            case .clearChat:
                try await coordinator.agentChatIndex?.clear()
                chatBytes = try await coordinator.agentChatIndex?.diskBytes()
                status = "Chat history cache cleared."
            case .cleanFiles:
                let remaining = try await downloads.cleanCache()
                guard !Task.isCancelled else { return }
                files = remaining
                status = "Expired copies cleaned up."
            case .clearNetwork:
                let info = await network.clear()
                guard !Task.isCancelled else { return }
                networkInfo = info
                status = "Network cache cleared."
            }
        } catch is CancellationError {
            return
        } catch {
            self.error = "Could not update cache: \(error.localizedDescription)"
        }
    }
}
