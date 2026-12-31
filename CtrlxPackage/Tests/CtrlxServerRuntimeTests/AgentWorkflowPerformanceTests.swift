import CtrlxLoopbackTestSupport
import CodexPluginCore
import ConcurrencyExtras
@testable import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Darwin
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@Suite("Workflow loading performance and correctness")
struct AgentWorkflowPerformanceTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeObservations(count: Int, readiness: AgentWorkflowReadiness = .ready) -> [AgentWorkflowObservation] {
        (0..<count).map { index in
            AgentWorkflowObservation(
                pluginID: index.isMultiple(of: 2) ? "codex" : "antigravity",
                processID: Int32(200 + index),
                processRuntimeID: "501:\(200 + index):1000:0",
                workspacePane: .init(serverID: "1:100", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%\(index + 1)",
                conversationID: UUID().uuidString,
                displayName: "Room \(index / 4) · Agent \(index)",
                workingDirectory: "/work/project-\(index % 5)",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: readiness
            )
        }
    }

    @Test("405 runs and 54 instances paginate cleanly in 3 run pages and 1 catalog page within wire budget")
    func runsAndCatalogPaginationScaleCleanly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-wf-perf-page-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let fileURL = root.appendingPathComponent("ledger.json")
        let observations = makeObservations(count: 54)
        let instances = observations.map { $0.instance(hostID: hostID, id: UUID()) }
        let node = AgentWorkflowNode(name: "Developer", agentInstanceID: instances[0].id, input: .init(text: "Implement task"))
        let definition = AgentWorkflowDefinition(
            name: "Perf Workflow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id,
            initialInput: .init(text: "Default initial task")
        )

        var runs: [AgentWorkflowRun] = []
        runs.reserveCapacity(405)
        for index in 0..<405 {
            let boundInstance = index >= 402 ? instances[index - 402] : instances[0]
            var runNode = node
            runNode.agentInstanceID = boundInstance.id
            var runDef = definition
            runDef.nodes = [runNode]
            runDef.initialInput = .init(text: "Workflow task #\(index): optimize loading and verify pagination")
            let created = now.addingTimeInterval(Double(index))
            var run = AgentWorkflowRun(
                definition: runDef,
                instances: [boundInstance],
                createdAt: created,
                authorizationExpiresAt: created.addingTimeInterval(3_600)
            )
            if index < 402 {
                run.status = .completed
            } else if index == 402 {
                run.status = .paused
            }
            runs.append(run)
        }
        let seeded = AgentWorkflowArchive(hostID: hostID, definitions: [definition], instances: instances, runs: runs)
        try JSONEncoder().encode(seeded).write(to: fileURL, options: .atomic)

        let store = AgentWorkflowStore(fileURL: fileURL, hostID: hostID)
        let service = AgentWorkflowService(store: store, scan: { _ in observations }, schedule: { _ in }, now: { now })
        let createdIDs = runs.map(\.id)

        // Catalog of 54 instances now fits in 1 page instead of 2.
        let catalogResponse = try await service.handle(.init(.catalog(offset: 0), expectedHostID: hostID))
        let catalogPage = try #require(catalogResponse.instances)
        #expect(catalogPage.items.count == 54)
        #expect(catalogPage.nextOffset == nil)

        // 405 runs traverse in 3 pages (160 + 160 + 85) instead of 11.
        var offset: Int? = 0
        var listed: [UUID] = []
        var pageCount = 0
        let clock = ContinuousClock()
        let started = clock.now
        while let current = offset {
            let response = try await service.handle(.init(.runs(offset: current), expectedHostID: hostID))
            #expect(try JSONEncoder().encode(response).count <= AgentWorkflowWire.maximumEncodedBytes)
            let page = try #require(response.runs)
            #expect(!page.items.isEmpty && page.items.count <= AgentWorkflowWire.maximumPageItems)
            listed += page.items.map(\.id)
            pageCount += 1
            offset = page.nextOffset
        }
        let elapsed = started.duration(to: clock.now)
        #expect(pageCount == 3)
        #expect(listed == Array(createdIDs.reversed()))
        #expect(elapsed < .seconds(2))
    }

    @Test("reconcile skips rewriting ledger.json for volatile readiness changes while persisting durable changes")
    func reconcileSkipsDiskRewriteOnVolatileReadinessOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-wf-perf-reconcile-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("ledger.json")
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: fileURL, hostID: hostID)
        var observations = makeObservations(count: 20, readiness: .ready)
        _ = try await store.reconcile(observations)

        func fileStat(_ url: URL) throws -> (inode: UInt64, mtimeSec: Int, mtimeNsec: Int) {
            var info = stat()
            try #require(stat(url.path, &info) == 0)
            return (info.st_ino, info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
        }

        let initialStat = try fileStat(fileURL)

        // Pure readiness and inputIssue transitions must update in-memory state without touching disk.
        observations[0].readiness = .busy
        observations[1].readiness = .unavailable
        observations[1].inputIssue = "Waiting for input prompt"
        let updated = try await store.reconcile(observations)
        #expect(updated[0].readiness == .busy)
        #expect(updated[1].readiness == .unavailable)
        #expect(updated[1].inputIssue == "Waiting for input prompt")
        #expect(try await store.snapshot().instances[0].readiness == .busy)
        #expect(try fileStat(fileURL) == initialStat)

        // Durable metadata change must persist to disk and survive a cold reload.
        observations[0].displayName = "Renamed · Agent 0"
        _ = try await store.reconcile(observations)
        let afterDurableStat = try fileStat(fileURL)
        #expect(afterDurableStat != initialStat)

        let reloaded = AgentWorkflowStore(fileURL: fileURL, hostID: hostID)
        let snapshot = try await reloaded.snapshot()
        #expect(snapshot.instances.first { $0.paneID == "%1" }?.displayName == "Renamed · Agent 0")
        #expect(snapshot.instances.first { $0.paneID == "%1" }?.readiness == .unavailable)

        // After cold reload, a volatile-only readiness reconcile also skips rewriting disk.
        let afterReloadStat = try fileStat(fileURL)
        observations[0].readiness = .ready
        _ = try await reloaded.reconcile(observations)
        #expect(try await reloaded.snapshot().instances.first { $0.paneID == "%1" }?.readiness == .ready)
        #expect(try fileStat(fileURL) == afterReloadStat)
    }

    @Test("Guarded batched terminal capture parses multi-pane output and falls back cleanly on chunk failure")
    func batchedTerminalCaptureAndFallback() async throws {
        let nonce = "__ctrlx_cap_test__"
        let sep = "\u{1f}"
        let screen1 = "80\u{1f}2\u{1f}2\u{1f}0\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n› \u{1b}[2mAsk\u{1b}[0m\n\n"
        let screen2 = "80\u{1f}2\u{1f}2\u{1f}0\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n› draft\n\n"
        let combined = "\(nonce)\(sep)%1\(sep)\(screen1)\(nonce)\(sep)%2\(sep)\(WorkspaceTerminalInputGuard.rejection)\n\(nonce)\(sep)%3\(sep)\(screen2)"
        let parsed = try #require(TmuxService.parseBatchedTerminalCaptures(combined, nonce: nonce, expectedPanes: ["%1", "%2", "%3"]))
        #expect(parsed.count == 3)
        if case let .success(first) = parsed[0].1 {
            #expect(first == (try AgentWorkflowTerminalCapture.parse(screen1)))
        } else {
            Issue.record("Expected first pane to parse cleanly")
        }
        if case let .failure(error) = parsed[1].1 {
            #expect((error as? TmuxError)?.indicatesMissingOrChangedPane == true)
        } else {
            Issue.record("Expected second pane to report guard rejection")
        }
        if case let .success(third) = parsed[2].1 {
            #expect(third == (try AgentWorkflowTerminalCapture.parse(screen2)))
        } else {
            Issue.record("Expected third pane to parse cleanly")
        }

        // Wrong pane order or missing nonce must reject the batch so caller falls back per-pane.
        #expect(TmuxService.parseBatchedTerminalCaptures(combined, nonce: nonce, expectedPanes: ["%1", "%3", "%2"]) == nil)
        #expect(TmuxService.parseBatchedTerminalCaptures("garbage", nonce: nonce, expectedPanes: ["%1"]) == nil)

        // End-to-end fallback when one pane closes mid-chunk: healthy panes succeed, closed pane surfaces its error.
        let targets = (1...18).map { index in
            (
                paneID: "%\(index)",
                identity: WorkspacePaneIdentity(serverID: "1:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            )
        }
        let batchCalls = LockIsolated(0)
        let singleCalls = LockIsolated(0)
        try await withDependencies {
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                let joined = arguments.joined(separator: " ")
                if arguments.contains(";") {
                    batchCalls.withValue { $0 += 1 }
                    // Fail chunk 1 (contains %5) to force per-pane fallback; succeed chunk 2.
                    if joined.contains("'%5'") {
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("can't find pane: %5\n".utf8))
                    }
                    // Extract nonce from first header format and synthesize chunk 2 (%17, %18) output.
                    let marker = "__ctrlx_cap_"
                    guard let start = joined.range(of: marker)?.lowerBound else {
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("missing nonce".utf8))
                    }
                    let rest = joined[start...]
                    let end = rest.firstIndex(of: "\u{1f}") ?? rest.endIndex
                    let foundNonce = String(rest[..<end])
                    let out = "\(foundNonce)\(sep)%17\(sep)\(screen1)\(foundNonce)\(sep)%18\(sep)\(screen2)"
                    return ProcessResult(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                singleCalls.withValue { $0 += 1 }
                if arguments.contains("%5") {
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("can't find pane: %5\n".utf8))
                }
                return ProcessResult(exitCode: 0, stdout: Data(screen1.utf8), stderr: Data())
            }
        } operation: {
            let service = await MainActor.run { TmuxService() }
            let results = await service.captureAgentTerminals(targets)
            #expect(batchCalls.value == 2)
            #expect(singleCalls.value == 16)
            #expect(results.count == 18)
            for index in 1...18 {
                let outcome = try #require(results["%\(index)"])
                if index == 5 {
                    if case let .failure(error) = outcome {
                        #expect((error as? TmuxError)?.indicatesMissingOrChangedPane == true)
                    } else {
                        Issue.record("Expected closed pane %5 to fail")
                    }
                } else {
                    if case .failure = outcome {
                        Issue.record("Expected healthy pane %\(index) to succeed")
                    }
                }
            }
        }
    }

    @Test("Native Darwin process tree captures live process hierarchy while custom run mocks still intercept /bin/ps")
    func nativeDarwinProcessTreeCapturesLiveProcess() async throws {
        let selfPID = String(getpid())
        let parentPID = String(getppid())
        let result = try await ProcessRunner.$nativeProcessTreeRoots.withValue([selfPID]) {
            try await ProcessRunner.liveValue.run("/bin/ps", ["-eo", "pid,ppid,comm"], nil, 5)
        }
        #expect(result.isSuccess)
        let lines = result.stdoutString.split(separator: "\n")
        let ownLine = try #require(lines.first { $0.split(whereSeparator: \.isWhitespace).first == Substring(selfPID) })
        let cols = ownLine.split(whereSeparator: \.isWhitespace)
        #expect(cols.count >= 3)
        #expect(String(cols[1]) == parentPID)

        // Mutating `$0[ProcessRunner.self].run` (standard test pattern) must replace liveValue's fast path completely.
        let mockInvoked = LockIsolated(false)
        try await withDependencies {
            $0[ProcessRunner.self].run = { executable, _, _, _ in
                if executable == "/bin/ps" {
                    mockInvoked.setValue(true)
                }
                return ProcessResult(exitCode: 0, stdout: Data("PID PPID COMM\n42 1 mock-agent\n".utf8), stderr: Data())
            }
        } operation: {
            @Dependency(ProcessRunner.self) var runner
            let mocked = try await ProcessRunner.$nativeProcessTreeRoots.withValue(["42"]) {
                try await runner.run("/bin/ps", ["-eo", "pid,ppid,comm"], nil, 5)
            }
            #expect(mockInvoked.value)
            #expect(mocked.stdoutString.contains("mock-agent"))
        }
    }

    @MainActor
    @Test("workflowLaunchCatalog probes engines concurrently and caches readiness with binary fingerprint invalidation")
    func workflowLaunchCatalogConcurrentAndCachedReadiness() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-wf-perf-launch-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let codexBin = root.appendingPathComponent("codex-fake")
        let claudeBin = root.appendingPathComponent("claude-fake")
        try Data("#!/bin/sh\necho codex-cli 0.180.1\n".utf8).write(to: codexBin)
        try Data("#!/bin/sh\necho 2.1.358\n".utf8).write(to: claudeBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codexBin.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claudeBin.path)

        let inspectCounts = LockIsolated<[String: Int]>([:])
        let inFlight = LockIsolated(0)
        let maxConcurrent = LockIsolated(0)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentCLIClient.self].resolveExecutable = { installable, _ in
                switch installable {
                case .codex: codexBin.path
                case .claudeCode: claudeBin.path
                default: nil
                }
            }
            $0[AgentCLIClient.self].inspect = { installable, _ in
                inspectCounts.withValue { $0[installable.rawValue, default: 0] += 1 }
                let active = inFlight.withValue { count -> Int in
                    count += 1
                    return count
                }
                maxConcurrent.withValue { $0 = max($0, active) }
                try? await Task.sleep(for: .milliseconds(60))
                inFlight.withValue { $0 -= 1 }
                switch installable {
                case .codex:
                    guard FileManager.default.isExecutableFile(atPath: codexBin.path) else {
                        return .missing
                    }
                    return .available(path: codexBin.path, version: "codex-cli 0.180.1", requiresPathRepair: false)
                case .claudeCode:
                    guard FileManager.default.isExecutableFile(atPath: claudeBin.path) else {
                        return .missing
                    }
                    return .available(path: claudeBin.path, version: "2.1.358 (Claude Code)", requiresPathRepair: false)
                default:
                    return .missing
                }
            }
            $0[ProcessRunner.self].run = { _, _, _, _ in
                ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            await registry.enable("codex", host: MockPluginHost(), env: PluginEnv(
                pluginRoot: root.appendingPathComponent("plugin-codex"),
                stateDir: root,
                appVersion: "test",
                settings: Data(#"{"autoRun":true}"#.utf8),
                marketplaceSource: root
            ))
            await registry.enable("claude-code", host: MockPluginHost(), env: PluginEnv(
                pluginRoot: root.appendingPathComponent("plugin-claude"),
                stateDir: root,
                appVersion: "test",
                settings: Data(#"{"autoRun":true}"#.utf8),
                marketplaceSource: root
            ))
            coordinator.pluginRegistry = registry
            defer {
                Task {
                    await registry.disable("codex")
                    await registry.disable("claude-code")
                }
            }

            // 1. Cold call inspects both engines concurrently.
            let first = try await coordinator.workflowLaunchCatalog(pluginID: nil, providerID: nil, refresh: false)
            #expect(first.engines.count >= 2)
            #expect(maxConcurrent.value >= 2)
            #expect(inspectCounts.value["codex"] == 1)
            #expect(inspectCounts.value["claude-code"] == 1)

            // 2. Warm call with refresh: false hits cache with zero extra CLI spawns.
            _ = try await coordinator.workflowLaunchCatalog(pluginID: nil, providerID: nil, refresh: false)
            #expect(inspectCounts.value["codex"] == 1)
            #expect(inspectCounts.value["claude-code"] == 1)

            // 3. Binary modification on disk invalidates ONLY the modified engine immediately.
            try Data("#!/bin/sh\necho codex-cli 0.181.1 --updated\n".utf8).write(to: codexBin)
            _ = try await coordinator.workflowLaunchCatalog(pluginID: nil, providerID: nil, refresh: false)
            #expect(inspectCounts.value["codex"] == 2)
            #expect(inspectCounts.value["claude-code"] == 1)

            // 4. Revoking execute permission (`chmod -x`) invalidates cache immediately for both
            //    `workflowLaunchCatalog` and `validateWorkflowAutoCreateRoles`, even when size/inode/mtime match.
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: codexBin.path)
            let afterChmod = try await coordinator.workflowLaunchCatalog(pluginID: nil, providerID: nil, refresh: false)
            #expect(inspectCounts.value["codex"] == 3)
            #expect(inspectCounts.value["claude-code"] == 1)
            #expect(afterChmod.engines.first { $0.id == "codex" }?.unavailableReason != nil)
            #expect(afterChmod.engines.first { $0.id == "claude-code" }?.unavailableReason == nil)

            let roleID = UUID()
            let node = AgentWorkflowNode(name: "Builder", agentInstanceID: roleID, input: .init(text: "Build"))
            var roleDef = AgentWorkflowDefinition(
                name: "Auto Role Permission Check",
                hostID: UUID(),
                nodes: [node],
                edges: [],
                entryNodeID: node.id,
                initialInput: .init(text: "Build"),
                participants: [.init(agentInstanceID: roleID, name: "Builder")]
            )
            roleDef.usesRoles = true
            roleDef.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: root.path), for: roleID)
            await #expect(throws: AgentWorkflowStartRejection.self) {
                _ = try await coordinator.validateWorkflowAutoCreateRoles(roleDef, instances: [], panes: [])
            }
            #expect(inspectCounts.value["codex"] == 4)

            // Restore execute bit so cache warms again, validateWorkflowAutoCreateRoles succeeds, then verify refresh.
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codexBin.path)
            _ = try await coordinator.validateWorkflowAutoCreateRoles(roleDef, instances: [], panes: [])
            #expect(inspectCounts.value["codex"] == 5)
            #expect(inspectCounts.value["claude-code"] == 1)
            // Warm cache hit right after validateWorkflowAutoCreateRoles re-warmed it:
            let warmedAgain = try await coordinator.workflowLaunchCatalog(pluginID: nil, providerID: nil, refresh: false)
            #expect(warmedAgain.engines.first { $0.id == "codex" }?.unavailableReason == nil)
            #expect(inspectCounts.value["codex"] == 5)

            // 5. Explicit refresh: true bypasses cache for all engines.
            _ = try await coordinator.workflowLaunchCatalog(pluginID: nil, providerID: nil, refresh: true)
            #expect(inspectCounts.value["codex"] == 6)
            #expect(inspectCounts.value["claude-code"] == 2)
        }
    }

    @MainActor
    @Test("Replacing a CLI binary while its version probe is suspended never caches the stale version across installable and custom engines")
    func midProbeBinaryReplacementNeverCachesStaleVersion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-wf-perf-midprobe-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let codexBin = root.appendingPathComponent("codex-midprobe")
        let traexBin = root.appendingPathComponent("traex-midprobe")
        try Data("#!/bin/sh\necho codex-cli 0.180.1\n".utf8).write(to: codexBin)
        try Data("#!/bin/sh\necho traecli 1.0.0\n".utf8).write(to: traexBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codexBin.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: traexBin.path)

        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var enteredCont: CheckedContinuation<Bool, Never>?
            private var releaseCont: CheckedContinuation<Void, Never>?
            private var entryTimeoutTask: Task<Void, Never>?
            private var hasEntered = false
            private var isReleased = false

            func markEnteredAndWait() async {
                let (notify, timeout): (CheckedContinuation<Bool, Never>?, Task<Void, Never>?) = lock.withLock {
                    hasEntered = true
                    let c = enteredCont
                    enteredCont = nil
                    let t = entryTimeoutTask
                    entryTimeoutTask = nil
                    return (c, t)
                }
                timeout?.cancel()
                notify?.resume(returning: true)
                await withCheckedContinuation { continuation in
                    let immediate = lock.withLock { () -> Bool in
                        if isReleased { return true }
                        releaseCont = continuation
                        return false
                    }
                    if immediate { continuation.resume() }
                }
            }

            func waitForEntry(timeout: Duration = .seconds(3)) async -> Bool {
                await withCheckedContinuation { continuation in
                    let immediate = lock.withLock { () -> Bool in
                        if hasEntered { return true }
                        enteredCont = continuation
                        entryTimeoutTask = Task {
                            do {
                                try await Task.sleep(for: timeout)
                            } catch {
                                return
                            }
                            let (timedOutEntry, waitingRelease): (CheckedContinuation<Bool, Never>?, CheckedContinuation<Void, Never>?) = self.lock.withLock {
                                guard let pending = self.enteredCont else { return (nil, nil) }
                                self.enteredCont = nil
                                self.entryTimeoutTask = nil
                                self.isReleased = true
                                let r = self.releaseCont
                                self.releaseCont = nil
                                return (pending, r)
                            }
                            timedOutEntry?.resume(returning: false)
                            waitingRelease?.resume()
                        }
                        return false
                    }
                    if immediate { continuation.resume(returning: true) }
                }
            }

            func release() {
                let (cont, timeout): (CheckedContinuation<Void, Never>?, Task<Void, Never>?) = lock.withLock {
                    isReleased = true
                    let c = releaseCont
                    releaseCont = nil
                    let t = entryTimeoutTask
                    entryTimeoutTask = nil
                    return (c, t)
                }
                timeout?.cancel()
                cont?.resume()
            }
        }

        let codexGate = Gate()
        let codexCalls = LockIsolated(0)
        let traexGate = Gate()
        let traexArmed = LockIsolated(false)
        let traexCalls = LockIsolated(0)
        defer {
            codexGate.release()
            traexGate.release()
        }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentCLIClient.self].resolveExecutable = { installable, _ in
                installable == .codex ? codexBin.path : nil
            }
            $0[AgentCLIClient.self].inspect = { installable, _ in
                guard installable == .codex else { return .missing }
                let call = codexCalls.withValue { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 {
                    await codexGate.markEnteredAndWait()
                    // Old process still reports supported 0.180.1 even though the file on disk was downgraded/replaced.
                    return .available(path: codexBin.path, version: "codex-cli 0.180.1", requiresPathRepair: false)
                }
                return .available(path: codexBin.path, version: "codex-cli 0.0.1", requiresPathRepair: false)
            }
            $0[AgentResumeExecutableClient.self].resolve = { _, _ in traexBin.path }
            $0[WorkspaceAgentProcessClient.self].version = { path in
                guard path == traexBin.path else { return nil }
                guard traexArmed.value else { return "traecli 0.9.0" }
                let call = traexCalls.withValue { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 {
                    await traexGate.markEnteredAndWait()
                    return "traecli 1.0.0"
                }
                return "traecli 2.0.0"
            }
            $0[ProcessRunner.self].run = { _, _, _, _ in
                ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.ctrlxPaths = CtrlxPaths(stateRootOverride: root)
            let registry = PluginRegistry()
            await registry.enable("codex", host: MockPluginHost(), env: PluginEnv(
                pluginRoot: root.appendingPathComponent("plugin-codex"),
                stateDir: root,
                appVersion: "test",
                settings: Data(#"{"autoRun":true}"#.utf8),
                marketplaceSource: root
            ))
            await registry.enable("traex", host: MockPluginHost(), env: PluginEnv(
                pluginRoot: root.appendingPathComponent("plugin-traex"),
                stateDir: root,
                appVersion: "test",
                settings: Data(#"{"autoRun":true}"#.utf8),
                marketplaceSource: root
            ))
            coordinator.pluginRegistry = registry
            defer {
                Task {
                    await registry.disable("codex")
                    await registry.disable("traex")
                }
            }

            // 1. Installable CLI (`codex`): replace binary while `cli.inspect` is suspended.
            let codexTask = Task {
                await coordinator.inspectOrbieEngineReadiness(pluginID: "codex", refresh: false)
            }
            try #require(await codexGate.waitForEntry())
            try Data("#!/bin/sh\necho codex-cli 0.0.1 --replaced\n".utf8).write(to: codexBin)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codexBin.path)
            codexGate.release()
            let staleResult = await codexTask.value
            #expect(staleResult.cliVersion == "codex-cli 0.180.1")
            #expect(codexCalls.value == 1)

            // The stale 0.180.1 result must NOT be cached against the new binary's fingerprint.
            let nextCatalog = try await coordinator.workflowLaunchCatalog(pluginID: nil, providerID: nil, refresh: false)
            #expect(codexCalls.value == 2)
            #expect(nextCatalog.engines.first { $0.id == "codex" }?.unavailableReason?.contains("0.0.1") == true)

            let roleID = UUID()
            let node = AgentWorkflowNode(name: "Builder", agentInstanceID: roleID, input: .init(text: "Build"))
            var roleDef = AgentWorkflowDefinition(
                name: "Mid-Probe Compatibility Check",
                hostID: UUID(),
                nodes: [node],
                edges: [],
                entryNodeID: node.id,
                initialInput: .init(text: "Build"),
                participants: [.init(agentInstanceID: roleID, name: "Builder")]
            )
            roleDef.usesRoles = true
            roleDef.setLaunchSpec(.init(pluginID: "codex", destination: .newRoom, workingDirectory: root.path), for: roleID)
            await #expect(throws: AgentWorkflowStartRejection.self) {
                _ = try await coordinator.validateWorkflowAutoCreateRoles(roleDef, instances: [], panes: [])
            }
            // The clean second probe cached 0.0.1 safely without re-spawning.
            #expect(codexCalls.value == 2)

            // 2. Non-installable CLI (`traex`): replace binary while `processes.version` is suspended.
            traexArmed.setValue(true)
            let traexTask = Task {
                await coordinator.inspectOrbieEngineReadiness(pluginID: "traex", refresh: true)
            }
            try #require(await traexGate.waitForEntry())
            try Data("#!/bin/sh\necho traecli 2.0.0 --replaced\n".utf8).write(to: traexBin)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: traexBin.path)
            traexGate.release()
            let staleTraex = await traexTask.value
            #expect(staleTraex.cliVersion == "traecli 1.0.0")
            #expect(traexCalls.value == 1)

            // Immediate follow-up must re-probe and return 2.0.0, then warm-cache 2.0.0 cleanly.
            let freshTraex = await coordinator.inspectOrbieEngineReadiness(pluginID: "traex", refresh: false)
            #expect(freshTraex.cliVersion == "traecli 2.0.0")
            #expect(traexCalls.value == 2)
            let cachedTraex = await coordinator.inspectOrbieEngineReadiness(pluginID: "traex", refresh: false)
            #expect(cachedTraex.cliVersion == "traecli 2.0.0")
            #expect(traexCalls.value == 2)
        }
    }

    @Test("Native process tree rejects partial reads of live owned processes or truncated listings so callers fall back to /bin/ps")
    func nativeProcessTreeFallsBackOnPartialLiveReadFailureOrTruncation() async throws {
        // 1. Partial non-ESRCH shortInfo failure for a live same-user PID must return nil (triggering /bin/ps fallback).
        let liveOwnedFailure = try await ProcessRunner.readNativeProcessTreeOutput(
            resolveFullNameForRoots: ["100"],
            syscalls: .init(
                listAllPIDs: { ([100, 200], false) },
                shortInfo: { pid in pid == 100 ? .info(ppid: 1, shortComm: "zsh") : .failed(EACCES) },
                isLiveOwnedProcess: { pid in pid == 100 || pid == 200 },
                argv0: { _ in nil }
            )
        )
        #expect(liveOwnedFailure == nil)

        // 2. A known live root PID missing from proc_listallpids must return nil.
        let missingLiveRoot = try await ProcessRunner.readNativeProcessTreeOutput(
            resolveFullNameForRoots: ["100", "300"],
            syscalls: .init(
                listAllPIDs: { ([100], false) },
                shortInfo: { pid in
                    switch pid {
                    case 100: .info(ppid: 1, shortComm: "zsh")
                    case 300: .info(ppid: 1, shortComm: "zsh")
                    default: .exited
                    }
                },
                isLiveOwnedProcess: { pid in pid == 100 || pid == 300 },
                argv0: { _ in nil }
            )
        )
        #expect(missingLiveRoot == nil)

        // 3. Truncated proc_listallpids listing must return nil.
        let truncated = try await ProcessRunner.readNativeProcessTreeOutput(
            resolveFullNameForRoots: ["100"],
            syscalls: .init(
                listAllPIDs: { ([100], true) },
                shortInfo: { _ in .info(ppid: 1, shortComm: "zsh") },
                isLiveOwnedProcess: { _ in true },
                argv0: { _ in nil }
            )
        )
        #expect(truncated == nil)

        // 4. Preserved path: unreadable other-user PIDs (`EPERM`, not owned) and `<defunct>` zombies (`ESRCH`) succeed cleanly.
        let otherUserAndZombieSkipped = try await ProcessRunner.readNativeProcessTreeOutput(
            resolveFullNameForRoots: ["100"],
            syscalls: .init(
                listAllPIDs: { ([1, 55, 100, 200], false) },
                shortInfo: { pid in
                    switch pid {
                    case 1: .failed(EPERM)
                    case 55: .exited
                    case 100: .info(ppid: 1, shortComm: "zsh")
                    case 200: .info(ppid: 100, shortComm: "codex")
                    default: .exited
                    }
                },
                isLiveOwnedProcess: { pid in pid == 55 || pid == 100 || pid == 200 },
                argv0: { pid in pid == 200 ? "/opt/homebrew/bin/codex" : nil }
            )
        )
        let data = try #require(otherUserAndZombieSkipped)
            let text = try #require(String(bytes: data, encoding: .utf8))
        #expect(text.contains("100 1 zsh\n"))
        #expect(text.contains("200 100 codex\n"))
    }

    @Test("Multi-chunk batched capture failure enforces global fallback concurrency cap of 4")
    func batchedTerminalCaptureFallbackEnforcesGlobalConcurrencyLimit() async throws {
        let screen = "80\u{1f}2\u{1f}2\u{1f}0\u{1f}1\u{1f}1\u{1f}0\u{1f}codex\n› \u{1b}[2mAsk\u{1b}[0m\n\n"
        let targets = (1...36).map { index in
            (
                paneID: "%\(index)",
                identity: WorkspacePaneIdentity(serverID: "1:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            )
        }
        let batchCalls = LockIsolated(0)
        let activeFallback = LockIsolated(0)
        let maxConcurrentFallback = LockIsolated(0)
        let fallbackCalls = LockIsolated(0)

        await withDependencies {
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains(";") {
                    batchCalls.withValue { $0 += 1 }
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("can't find pane: %99\n".utf8))
                }
                fallbackCalls.withValue { $0 += 1 }
                let active = activeFallback.withValue { value -> Int in
                    value += 1
                    return value
                }
                maxConcurrentFallback.withValue { $0 = max($0, active) }
                try? await Task.sleep(for: .milliseconds(20))
                activeFallback.withValue { $0 -= 1 }
                return ProcessResult(exitCode: 0, stdout: Data(screen.utf8), stderr: Data())
            }
        } operation: {
            let service = await MainActor.run { TmuxService() }
            let results = await service.captureAgentTerminals(targets)
            #expect(batchCalls.value == 3)
            #expect(fallbackCalls.value == 36)
            #expect(maxConcurrentFallback.value >= 2)
            #expect(maxConcurrentFallback.value <= 4)
            #expect(results.count == 36)
            for index in 1...36 {
                if case .failure = results["%\(index)"] {
                    Issue.record("Expected pane %\(index) fallback to succeed")
                }
            }
        }
    }

    @Test("WorkspaceAgentProcessClient.version coalesces concurrent cold probes for the same executable and invalidates on binary change")
    func workspaceAgentProcessVersionCoalescesConcurrentProbesAndInvalidatesOnChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-wf-perf-ver-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent("codex-coalesce-\(UUID().uuidString)")
        try Data("#!/bin/sh\necho codex-cli 0.180.1\n".utf8).write(to: bin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)

        let versionSpawns = LockIsolated(0)
        let currentVersion = LockIsolated("codex-cli 0.180.1")

        try await withDependencies {
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                if executable == bin.path, arguments == ["--version"] {
                    versionSpawns.withValue { $0 += 1 }
                    try? await Task.sleep(for: .milliseconds(60))
                    return ProcessResult(exitCode: 0, stdout: Data("\(currentVersion.value)\n".utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data())
            }
        } operation: {
            let client = WorkspaceAgentProcessClient.liveValue
            let versions = await withTaskGroup(of: String?.self) { group in
                for _ in 0..<8 {
                    group.addTask {
                        await client.version(bin.path)
                    }
                }
                var collected: [String?] = []
                for await value in group {
                    collected.append(value)
                }
                return collected
            }
            #expect(versionSpawns.value == 1)
            #expect(versions == Array(repeating: "codex-cli 0.180.1", count: 8))

            // Modifying the binary invalidates the cached fingerprint and triggers exactly one new probe.
            currentVersion.setValue("codex-cli 0.181.1")
            try Data("#!/bin/sh\necho codex-cli 0.181.1 --updated\n".utf8).write(to: bin)
            let updated = await client.version(bin.path)
            #expect(updated == "codex-cli 0.181.1")
            #expect(versionSpawns.value == 2)
        }
    }

    @MainActor
    @Test("captureWorkspacePanes ignores unrelated malformed shell rows while omitting corrupted target rows")
    func captureWorkspacePanesIgnoresUnrelatedMalformedRows() async throws {
        let sessionID = UUID()
        let ws1 = WorkspacePaneIdentity(serverID: "1:100", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let sep = String(PaneInfo.fieldSeparator)
        let validRow = [
            "%10", "Work", "0", "0", "codex", "/tmp", "120", "24", "1", "Agent", "", "Agent",
            "1", "", "", "", "@1", "1:100", sessionID.uuidString, ws1.windowID.uuidString, ws1.paneID.uuidString,
            "$1", "", "",
        ].joined(separator: sep)
        let malformedUnrelated = "corrupted\u{1f}unrelated\u{1f}row"

        try await withDependencies {
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                if arguments.contains("list-panes") {
                    return ProcessResult(exitCode: 0, stdout: Data("\(validRow)\n\(malformedUnrelated)\n".utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let service = TmuxService()
            let healthy = try await service.captureWorkspacePanes(targets: ["%10"])
            #expect(healthy.count == 1)
            #expect(healthy["%10"]?.identity.paneID == ws1.paneID)

            // When a requested target pane itself is malformed/missing, it is omitted from the result.
            let partial = try await service.captureWorkspacePanes(targets: ["%10", "%11"])
            #expect(partial["%10"]?.identity.paneID == ws1.paneID)
            #expect(partial["%11"] == nil)
        }
    }

    @Test("Real isolated tmux batched capture preserves %N pane IDs through display-message strftime and falls back cleanly on missing pane")
    func realTmuxBatchedCaptureEscapesPercentAndFallsBackCleanly() async throws {
        let fm = FileManager.default
        let tmuxCandidates = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
        guard let tmuxPath = tmuxCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            return
        }

        let socketPath = "/tmp/ctrlx-wf-batch-\(UUID().uuidString.prefix(8)).sock"
        defer {
            let kill = Process()
            kill.executableURL = URL(fileURLWithPath: tmuxPath)
            kill.arguments = ["-S", socketPath, "kill-server"]
            kill.standardOutput = FileHandle.nullDevice
            kill.standardError = FileHandle.nullDevice
            try? kill.run()
            kill.waitUntilExit()
            try? fm.removeItem(atPath: socketPath)
        }

        func runTmux(_ arguments: [String]) async throws -> String {
            let result = try await withDependencies {
                $0.continuousClock = ContinuousClock()
            } operation: {
                try await ProcessRunner.liveValue.run(tmuxPath, ["-S", socketPath] + arguments, nil, 10)
            }
            guard result.isSuccess else {
                throw TmuxError.commandFailed(message: result.stderrString)
            }
            return result.stdoutString
        }

        _ = try await runTmux(["new-session", "-d", "-s", "batch"])
        _ = try await runTmux(["new-window", "-d", "-t", "batch:"])
        _ = try await runTmux(["new-window", "-d", "-t", "batch:"])
        let paneIDs = try await runTmux(["list-panes", "-a", "-F", "#{pane_id}"])
            .split(separator: "\n")
            .map(String.init)
        #expect(paneIDs.count == 3)
        let serverID = try await runTmux(["display-message", "-p", "#{pid}:#{start_time}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let sessionID = UUID()
        let windowID = UUID()
        let id0 = UUID()
        let id1 = UUID()
        let id2 = UUID()
        _ = try await runTmux(["set-option", "-p", "-t", paneIDs[0], WorkspaceTmuxRecovery.paneKey, id0.uuidString])
        _ = try await runTmux(["set-option", "-p", "-t", paneIDs[1], WorkspaceTmuxRecovery.paneKey, UUID().uuidString])
        _ = try await runTmux(["set-option", "-p", "-t", paneIDs[2], WorkspaceTmuxRecovery.paneKey, id2.uuidString])

        let targets: [(paneID: String, identity: WorkspacePaneIdentity)] = [
            (paneIDs[0], .init(serverID: serverID, sessionID: sessionID, windowID: windowID, paneID: id0)),
            (paneIDs[1], .init(serverID: serverID, sessionID: sessionID, windowID: windowID, paneID: id1)),
            (paneIDs[2], .init(serverID: serverID, sessionID: sessionID, windowID: windowID, paneID: id2)),
        ]

        let liveRun = ProcessRunner.liveValue.run
        let spawns = LockIsolated(0)
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[ProcessRunner.self].run = { executable, arguments, environment, timeout in
                spawns.withValue { $0 += 1 }
                return try await liveRun(executable, arguments, environment, timeout)
            }
        } operation: {
            let service = await MainActor.run { TmuxService(tmuxPath: tmuxPath, socketPath: socketPath) }
            // 1. Batched path must succeed in a single tmux spawn without falling back.
            let results = await service.captureAgentTerminals(targets)
            #expect(spawns.value == 1)
            #expect(results.count == 3)
            if case .success = results[paneIDs[0]] {
                // Expected healthy pane capture.
            } else {
                Issue.record("Expected batched capture of \(paneIDs[0]) to succeed")
            }
            if case let .failure(error) = results[paneIDs[1]] {
                #expect((error as? TmuxError)?.indicatesMissingOrChangedPane == true)
            } else {
                Issue.record("Expected mismatched pane \(paneIDs[1]) to report guard rejection")
            }
            if case .success = results[paneIDs[2]] {
                // Expected healthy pane capture.
            } else {
                Issue.record("Expected batched capture of \(paneIDs[2]) to succeed")
            }

            // 2. Missing pane triggers per-pane fallback: healthy panes still succeed, missing pane fails cleanly.
            let withMissing = targets + [
                ("%999", .init(serverID: serverID, sessionID: sessionID, windowID: windowID, paneID: UUID())),
            ]
            let fallbackResults = await service.captureAgentTerminals(withMissing)
            #expect(fallbackResults.count == 4)
            if case .success = fallbackResults[paneIDs[0]] {
                // Expected healthy pane capture after fallback.
            } else {
                Issue.record("Expected fallback capture of \(paneIDs[0]) to succeed")
            }
            if case .failure = fallbackResults["%999"] {
                // Expected missing pane failure.
            } else {
                Issue.record("Expected missing pane %999 to fail")
            }
        }
    }
}
