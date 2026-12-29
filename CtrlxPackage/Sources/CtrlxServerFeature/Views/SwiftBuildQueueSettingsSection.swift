#if os(macOS)
    import CtrlxCommon
    import SwiftUI

    /// General Settings section for configuring and monitoring the local Swift build queue.
    struct SwiftBuildQueueSettingsSection: View {
        @Environment(AppSettings.self) private var settings
        @Environment(AppCoordinator.self) private var coordinator

        private let hostCores = SwiftBuildCommandPlanner.defaultHostProcessorCount()

        var body: some View {
            @Bindable var settings = settings
            let monitor = coordinator.swiftBuildQueueMonitor
            let autoJobs = max(1, hostCores / max(1, settings.swiftBuildQueueMaxParallel))

            Section("Swift Build Queue") {
                Stepper(
                    value: $settings.swiftBuildQueueMaxParallel,
                    in: 1...hostCores
                ) {
                    HStack {
                        Text("Max concurrent builds")
                        Spacer()
                        Text("\(settings.swiftBuildQueueMaxParallel)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("swift-build-queue-max-parallel")

                Picker("Compiler threads per build", selection: $settings.swiftBuildQueueCompilerJobs) {
                    Text("Auto (\(autoJobs) / build)").tag(0)
                    Divider()
                    ForEach(1...hostCores, id: \.self) { count in
                        Text("\(count)").tag(count)
                    }
                }
                .accessibilityIdentifier("swift-build-queue-compiler-jobs")

                Text(
                    "Controls build-tool parallelism (-j / -jobs) for jobs submitted via `ctrlx build` when the command does not specify its own flag. Explicit flags always take precedence, and internal compiler subprocess threads are not hard-capped by the OS."
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                Text(
                    "Jobs sharing the same workspace run strictly FIFO; other workspaces use free slots immediately. Unfinished builds prevent automated CtrlX updates from quitting the app."
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                queueStatusView(monitor: monitor)
            }
        }

        @ViewBuilder
        private func queueStatusView(monitor: SwiftBuildQueueMonitor) -> some View {
            HStack(spacing: 12) {
                Label("Running \(monitor.runningJobs.count)", symbol: .playFill)
                    .font(.caption)
                    .foregroundStyle(monitor.runningJobs.isEmpty ? .secondary : .primary)
                Label("Queued \(monitor.queuedJobs.count)", symbol: .hourglass)
                    .font(.caption)
                    .foregroundStyle(monitor.queuedJobs.isEmpty ? .secondary : .primary)
                Label("Completed \(monitor.recentCompletedJobs.count)", symbol: .checkmarkCircleFill)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                Button("Clear Completed") {
                    Task {
                        _ = await coordinator.swiftBuildQueue.clearCompleted()
                    }
                }
                .controlSize(.small)
                .disabled(monitor.recentCompletedJobs.isEmpty)
                .accessibilityIdentifier("swift-build-queue-clear-completed")
            }

            if !monitor.runningJobs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Running")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(monitor.runningJobs) { job in
                        activeJobRow(job: job, badge: job.effectiveCompilerJobs.map { "-j \($0)" })
                    }
                }
            }

            if !monitor.queuedJobs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Queued")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(Array(monitor.queuedJobs.enumerated()), id: \.element.id) { index, job in
                        activeJobRow(job: job, badge: "#\(index + 1)")
                    }
                }
            }

            if !monitor.recentCompletedJobs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Recent Completed")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(monitor.recentCompletedJobs.prefix(5)) { job in
                        completedJobRow(job: job)
                    }
                }
            }
        }

        private func activeJobRow(job: SwiftBuildJobRecord, badge: String?) -> some View {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(job.label)
                            .font(.callout)
                            .lineLimit(1)
                        if let badge {
                            Text(badge)
                                .font(.caption2.monospaced())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                        }
                    }
                    Text(URL(fileURLWithPath: job.workingDirectory).lastPathComponent)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    Task {
                        _ = try? await coordinator.swiftBuildQueue.cancel(jobID: job.id, reason: "settings_cancelled")
                    }
                } label: {
                    Label("Cancel", symbol: .stopCircleFill)
                        .labelStyle(.titleAndIcon)
                }
                .controlSize(.small)
                .accessibilityIdentifier("swift-build-queue-cancel-\(job.id.uuidString)")
            }
        }

        private func completedJobRow(job: SwiftBuildJobRecord) -> some View {
            HStack(spacing: 8) {
                statusSymbol(for: job.state).image
                    .foregroundStyle(statusColor(for: job.state))
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.label)
                        .font(.caption)
                        .lineLimit(1)
                    Text(completedSummary(for: job))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }
        }

        private func statusSymbol(for state: SwiftBuildJobState) -> Symbols {
            switch state {
            case .succeeded: .checkmarkCircleFill
            case .failed: .xmarkCircleFill
            case .cancelled: .stopCircleFill
            case .running: .playFill
            case .queued: .hourglass
            }
        }

        private func statusColor(for state: SwiftBuildJobState) -> Color {
            switch state {
            case .succeeded: .green
            case .failed: .red
            case .cancelled: .orange
            case .running: .accentColor
            case .queued: .secondary
            }
        }

        private func completedSummary(for job: SwiftBuildJobRecord) -> String {
            var parts: [String] = [job.state.rawValue]
            if let code = job.exitCode {
                parts.append("exit \(code)")
            } else if let reason = job.cancellationReason {
                parts.append(reason)
            } else if let error = job.errorMessage {
                parts.append(error)
            }
            if let started = job.startedAt, let finished = job.finishedAt {
                let elapsed = max(0, finished.timeIntervalSince(started))
                parts.append(String(format: "%.1fs", elapsed))
            }
            return parts.joined(separator: " · ")
        }
    }
#endif
