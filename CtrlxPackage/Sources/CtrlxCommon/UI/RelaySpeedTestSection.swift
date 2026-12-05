import Dependencies
import SwiftUI

@MainActor
public struct RelaySpeedTestSection: View {
    let server: String
    let pairedHostIDs: [String]

    public init(server: String, pairedHostIDs: [String] = []) {
        self.server = server
        self.pairedHostIDs = pairedHostIDs
    }

    public var body: some View {
        RelaySpeedTestControls(server: server, pairedHostIDs: pairedHostIDs)
            .id([server] + pairedHostIDs)
    }
}

@MainActor
private struct RelaySpeedTestControls: View {
    @Environment(\.scenePhase) private var scenePhase
    let server: String
    let pairedHostIDs: [String]
    @Dependency(RelaySpeedTestClient.self) private var client
    @State private var requestID: UUID?
    @State private var testing = false
    @State private var progress: RelaySpeedTestProgress?
    @State private var result: RelaySpeedTestResult?
    @State private var error: String?
    @State private var notice: String?

    var body: some View {
        Section {
            HStack {
                Button(result == nil ? "Test Relay Connection" : "Test Again") {
                    result = nil
                    error = nil
                    notice = nil
                    progress = .init(phase: .connecting)
                    testing = true
                    requestID = UUID()
                }
                .disabled(testing || server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("relay-speed-test-start")
                Spacer()
                if testing {
                    Button("Cancel", role: .cancel) {
                        cancelTest()
                    }
                    .accessibilityIdentifier("relay-speed-test-cancel")
                }
            }
            .buttonStyle(.borderless)
            if testing, let progress {
                VStack(alignment: .leading, spacing: 6) {
                    Text(progress.phase == .upload && progress.fraction >= 1 ? "Confirming upload…" : phaseTitle(progress.phase))
                        .font(.caption).foregroundStyle(.secondary)
                    if progress.phase == .connecting {
                        ProgressView().controlSize(.small)
                    } else {
                        ProgressView(value: progress.fraction)
                    }
                }
                .accessibilityIdentifier("relay-speed-test-progress")
            }
            if let result {
                LabeledContent("Connection setup", value: milliseconds(result.connectionMilliseconds))
                LabeledContent("Latency (5 samples)", value: milliseconds(result.averageLatency))
                LabeledContent("Jitter", value: milliseconds(result.jitterMilliseconds))
                LabeledContent("Upload", value: String(format: "%.2f Mbps", result.uploadMbps))
                LabeledContent("Download", value: String(format: "%.2f Mbps", result.downloadMbps))
                LabeledContent("Last tested", value: result.measuredAt.formatted(date: .omitted, time: .shortened))
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    .accessibilityIdentifier("relay-speed-test-error")
            }
            if let notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("relay-speed-test-notice")
            }
        } header: {
            Text("Relay Speed Test")
        } footer: {
            Text("Measures this device’s connection to the Relay, not the remote Host. Uses up to 8 MiB and counts toward Relay traffic allowances and speed limits.")
        }
        .task(id: requestID) {
            guard let id = requestID, testing else { return }
            defer {
                if requestID == id {
                    testing = false
                }
            }
            do {
                let measured = try await client.run(server, pairedHostIDs) { update in
                    await MainActor.run {
                        guard !Task.isCancelled, requestID == id else { return }
                        progress = update
                    }
                }
                guard !Task.isCancelled, requestID == id else { return }
                result = measured
            } catch {
                guard !Task.isCancelled, requestID == id else { return }
                self.error = error.localizedDescription
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background, testing {
                cancelTest()
                notice = "Speed test stopped when the app moved to the background. Run it again to measure the current connection."
            }
        }
        .onDisappear { cancelTest() }
    }

    private func cancelTest() {
        requestID = nil
        testing = false
        progress = nil
    }

    private func phaseTitle(_ phase: RelaySpeedTestProgress.Phase) -> String {
        switch phase {
        case .connecting: "Connecting…"
        case .latency: "Measuring latency…"
        case .upload: "Measuring upload…"
        case .download: "Measuring download…"
        }
    }

    private func milliseconds(_ value: Double) -> String {
        String(format: "%.1f ms", value)
    }
}
