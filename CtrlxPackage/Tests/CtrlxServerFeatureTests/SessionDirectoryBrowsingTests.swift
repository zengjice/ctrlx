#if os(macOS)
    import CtrlxCommon
    import CtrlxNetworking
    import Darwin
    import Dependencies
    import Foundation
    import os
    import Testing
    @testable import CtrlxServerFeature

    @Suite(.serialized)
    struct SessionDirectoryBrowsingTests {
        private func fixture() throws -> URL {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-browse-test-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            return root
        }

        @Test("Lists only immediate directories, supports literal names and directory symlinks")
        func directChildren() async throws {
            let files = FileManager.default
            let root = try fixture()
            defer { try? files.removeItem(at: root) }
            for name in ["Project 10", "Project 2", "新项目 ' $(x)", ".hidden", "outer/inner"] {
                try files.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
            }
            try Data("not a directory".utf8).write(to: root.appendingPathComponent("file"))
            try files.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: root.appendingPathComponent("outer"))
            try files.createSymbolicLink(at: root.appendingPathComponent("file-link"), withDestinationURL: root.appendingPathComponent("file"))
            try files.createSymbolicLink(at: root.appendingPathComponent("broken-link"), withDestinationURL: root.appendingPathComponent("missing"))
            try files.createSymbolicLink(atPath: root.appendingPathComponent("loop-link").path, withDestinationPath: "loop-link")
            let resolver = RoomDirectoryResolver()
            let result = try await resolver.list(.init(path: root.path + "/"))
            #expect(result.isExactDirectory)
            #expect(result.directory == root.path)
            #expect(!result.isTruncated)
            #expect(Set(result.entries.map(\.name)) == ["linked", "outer", "Project 2", "Project 10", "新项目 ' $(x)"])
            #expect(result.entries.map(\.name).filter { $0.hasPrefix("Project") } == ["Project 2", "Project 10"])
            for entry in result.entries {
                #expect(entry.path == root.appendingPathComponent(entry.name).path)
            }
            #expect(!result.entries.contains { $0.name == "inner" || $0.name == "file" })
            let hidden = try await resolver.list(.init(path: root.path, includeHidden: true))
            #expect(hidden.entries.contains { $0.name == ".hidden" })
            let explicitHidden = try await resolver.list(.init(path: root.path + "/.hi"))
            #expect(explicitHidden.entries.map(\.name) == [".hidden"])
            let alias = try await resolver.list(.init(path: root.path + "/linked/"))
            #expect(alias.entries.first?.path == root.path + "/linked/inner")
            #expect(alias.parentDirectory == root.path)
        }

        @Test("Known directories and mounted-directory entries never require child metadata")
        func entryTypesAvoidMetadata() {
            // Invalid descriptor: any accidental fstatat cannot return a directory.
            #expect(RoomDirectoryResolver.isDirectoryEntry(type: UInt8(DT_DIR), name: "offline-mount", descriptor: -1))
            for type in [DT_REG, DT_FIFO, DT_SOCK, DT_BLK, DT_CHR] {
                #expect(!RoomDirectoryResolver.isDirectoryEntry(type: UInt8(type), name: "not-a-directory", descriptor: -1))
            }
            #expect(!RoomDirectoryResolver.isDirectoryEntry(type: UInt8(DT_UNKNOWN), name: "missing", descriptor: -1))
            #expect(!RoomDirectoryResolver.isDirectoryEntry(type: UInt8(DT_LNK), name: "missing", descriptor: -1))
        }

        @Test("Explicit read-only Home probe", .enabled(if: ProcessInfo.processInfo.environment["CTRLX_VERIFY_HOME_DIRECTORY"] == "1"))
        func liveHomeProbe() async throws {
            let clock = ContinuousClock()
            let start = clock.now
            let result = try await RoomDirectoryResolver().list(.init(path: "~/"))
            let elapsed = start.duration(to: clock.now)
            #expect(result.isExactDirectory)
            #expect(result.directory == FileManager.default.homeDirectoryForCurrentUser.path)
            #expect(result.entries.allSatisfy { !$0.name.hasPrefix(".") })
            print("Home directory probe: \(result.entries.count) directory entries in \(elapsed)")
        }

        @Test("Unknown entry types and relative directory links preserve directory-only filtering")
        func unknownTypesAndRelativeLinks() async throws {
            let files = FileManager.default
            let root = try fixture()
            defer { try? files.removeItem(at: root) }
            try files.createDirectory(at: root.appendingPathComponent("folder"), withIntermediateDirectories: true)
            try Data().write(to: root.appendingPathComponent("file"))
            try files.createSymbolicLink(atPath: root.appendingPathComponent("relative-link").path, withDestinationPath: "folder")
            let result = try await RoomDirectoryResolver().list(.init(path: root.path))
            #expect(Set(result.entries.map(\.name)) == ["folder", "relative-link"])

            let handle = try #require(opendir(root.path))
            defer { closedir(handle) }
            #expect(RoomDirectoryResolver.isDirectoryEntry(type: UInt8(DT_UNKNOWN), name: "folder", descriptor: dirfd(handle)))
            #expect(!RoomDirectoryResolver.isDirectoryEntry(type: UInt8(DT_UNKNOWN), name: "file", descriptor: dirfd(handle)))
            #expect(RoomDirectoryResolver.isDirectoryEntry(type: UInt8(DT_LNK), name: "relative-link", descriptor: dirfd(handle)))
        }

        @Test("Partial paths complete case-insensitively, while exact paths browse children")
        func completion() async throws {
            let files = FileManager.default
            let root = try fixture()
            defer { try? files.removeItem(at: root) }
            try files.createDirectory(at: root.appendingPathComponent("Projects/child"), withIntermediateDirectories: true)
            let resolver = RoomDirectoryResolver()
            let partial = try await resolver.list(.init(path: root.path + "/pro"))
            #expect(!partial.isExactDirectory)
            #expect(partial.parentDirectory == root.path)
            #expect(partial.entries.map(\.name) == ["Projects"])
            let exact = try await resolver.list(.init(path: root.path + "/Projects"))
            #expect(exact.isExactDirectory)
            #expect(exact.parentDirectory == root.path)
            #expect(exact.entries.map(\.name) == ["child"])
            let empty = try await resolver.list(.init(path: root.path + "/no-match"))
            #expect(empty.entries.isEmpty)
            #expect(!empty.isExactDirectory)
        }

        @Test("Home expansion uses the Host, root has no parent, and response size is bounded")
        func homeAndLimits() async throws {
            let files = FileManager.default
            let root = try fixture()
            defer { try? files.removeItem(at: root) }
            for index in 0...RoomDirectoryResolver.maximumResults {
                try files.createDirectory(at: root.appendingPathComponent("repo-\(index)"), withIntermediateDirectories: true)
            }
            let resolver = RoomDirectoryResolver()
            // Check expansion without enumerating user-owned mounts in Home.
            let home = try await resolver.resolve("~/")
            #expect(home == files.homeDirectoryForCurrentUser.standardizedFileURL.path)
            #expect(try await resolver.list(.init(path: "/")).parentDirectory == nil)
            let limited = try await resolver.list(.init(path: root.path))
            #expect(limited.isTruncated)
            #expect(limited.entries.count == RoomDirectoryResolver.maximumResults)
            let filtered = try await resolver.list(.init(path: root.path + "/repo-20x"))
            #expect(filtered.entries.isEmpty)
            #expect(!filtered.isTruncated)
        }

        @Test("Invalid paths, missing parents, explicit missing directories and files fail")
        func invalidPaths() async throws {
            let root = try fixture()
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("file")
            try Data().write(to: file)
            let resolver = RoomDirectoryResolver()
            for path in ["", "relative", "~other/repo", "/x\ny", "/" + String(repeating: "x", count: 4096), root.path + "/missing/child", root.path + "/missing/", file.path] {
                await #expect(throws: RoomDirectoryResolver.DirectoryError.self) {
                    try await resolver.list(.init(path: path))
                }
            }
        }

        @Test("Long directory paths cannot produce oversized encrypted responses")
        func byteLimit() async throws {
            let files = FileManager.default
            let root = try fixture()
            defer { try? files.removeItem(at: root) }
            var parent = root
            for _ in 0..<4 { parent.appendPathComponent(String(repeating: "p", count: 120)) }
            try files.createDirectory(at: parent, withIntermediateDirectories: true)
            for index in 0..<200 {
                try files.createDirectory(
                    at: parent.appendingPathComponent(String(repeating: "n", count: 180) + "-\(index)"),
                    withIntermediateDirectories: true
                )
            }
            let result = try await RoomDirectoryResolver().list(.init(path: parent.path))
            #expect(result.isTruncated)
            #expect(!result.entries.isEmpty)
            #expect(result.entries.count < 200)
            #expect(try JSONEncoder().encode(result.entries).count <= RoomDirectoryResolver.maximumEntryBytes + 2)
            #expect(try JSONEncoder().encode(result).count * 2 < RelayPayloadLimits.maxWebSocketFrameBytes)
        }

        @Test("Unreadable directories report an error instead of appearing empty")
        func permissionDenied() async throws {
            let root = try fixture()
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
                try? FileManager.default.removeItem(at: root)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)
            await #expect(throws: RoomDirectoryResolver.DirectoryError.self) {
                try await RoomDirectoryResolver().list(.init(path: root.path))
            }
        }

        @Test("Read-only command handler preserves correlation and propagates listing errors")
        func handler() async {
            let spec = ListRoomDirectories(path: "~/Pro")
            let command = CommandMessage(paneId: "", command: spec.commandType)
            let listing = RoomDirectoryListing(directory: "/Host", parentDirectory: "/Host", isExactDirectory: false, entries: [])
            await withDependencies {
                $0[RoomDirectoryClient.self].list = { request in
                    #expect(request == spec)
                    return listing
                }
            } operation: {
                let response = await RoomDirectoryResolver.respond(to: command, request: spec)
                #expect(response.commandId == command.id)
                #expect(response.success)
                #expect(response.directoryListing == listing)
                #expect(response.paneId == nil)
            }
            await withDependencies {
                $0[RoomDirectoryClient.self].list = { _ in throw RoomDirectoryResolver.DirectoryError.inaccessible("/Host") }
            } operation: {
                let response = await RoomDirectoryResolver.respond(to: command, request: spec)
                #expect(!response.success)
                #expect(response.commandId == command.id)
                #expect(response.error?.contains("not accessible") == true)
            }
        }

        @Test("Large mixed directories match full localizedStandardCompare top-200 order and exclude files")
        func largeMixedDirectoryMatchesFullSortTop200() async throws {
            let files = FileManager.default
            let root = try fixture()
            defer { try? files.removeItem(at: root) }
            var expectedDirs: [String] = []
            for index in 0..<350 {
                let name = index.isMultiple(of: 2) ? "Project \(index)" : "repo-\(350 - index)"
                try files.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
                expectedDirs.append(name)
            }
            try files.createDirectory(at: root.appendingPathComponent(".hidden-dir"), withIntermediateDirectories: false)
            for index in 0..<400 {
                files.createFile(atPath: root.appendingPathComponent("file-\(index).txt").path, contents: nil)
            }
            try files.createSymbolicLink(atPath: root.appendingPathComponent("00-link-dir").path, withDestinationPath: "Project 0")
            try files.createSymbolicLink(atPath: root.appendingPathComponent("00-link-file").path, withDestinationPath: "file-0.txt")
            expectedDirs.append("00-link-dir")

            let result = try await RoomDirectoryResolver().list(.init(path: root.path))
            let fullSortedTop200 = expectedDirs
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                .prefix(RoomDirectoryResolver.maximumResults)
            #expect(result.isTruncated)
            #expect(result.entries.count == RoomDirectoryResolver.maximumResults)
            #expect(result.entries.map(\.name) == Array(fullSortedTop200))
            #expect(!result.entries.contains { $0.name == ".hidden-dir" || $0.name == "00-link-file" || $0.name.hasSuffix(".txt") })
        }

        @Test("Live RoomDirectoryClient allows concurrent directory listing and path resolution")
        func liveClientRunsConcurrently() async throws {
            let files = FileManager.default
            let slowRoot = try fixture()
            let fastRoot = try fixture()
            defer {
                RoomDirectoryResolver.setScanObserverForTesting(nil)
                try? files.removeItem(at: slowRoot)
                try? files.removeItem(at: fastRoot)
            }
            try files.createDirectory(at: slowRoot.appendingPathComponent("alpha"), withIntermediateDirectories: false)
            try files.createDirectory(at: fastRoot.appendingPathComponent("beta"), withIntermediateDirectories: false)

            let slowStarted = OSAllocatedUnfairLock(initialState: false)
            let slowFinished = OSAllocatedUnfairLock(initialState: false)
            let slowGate = BlockingThreadGate()
            defer { slowGate.open() }

            RoomDirectoryResolver.setScanObserverForTesting { request in
                guard request.path == slowRoot.path else { return }
                slowStarted.withLock { $0 = true }
                slowGate.wait()
            }

            let slowTask = Task {
                let result = try await RoomDirectoryClient.liveValue.list(.init(path: slowRoot.path))
                slowFinished.withLock { $0 = true }
                return result
            }
            defer { slowTask.cancel() }

            try await waitUntil { slowStarted.withLock { $0 } }

            // While the slow scan is blocked inside live `list`, an independent `resolve`
            // and a healthy `list` must both complete before the latch is released.
            let resolvedPath = try await runBounded(onTimeout: { slowGate.open() }) {
                try await RoomDirectoryClient.liveValue.resolve(fastRoot.path)
            }
            let fastListing = try await runBounded(onTimeout: { slowGate.open() }) {
                try await RoomDirectoryClient.liveValue.list(.init(path: fastRoot.path))
            }
            #expect(resolvedPath == fastRoot.path)
            #expect(fastListing.entries.map(\.name) == ["beta"])
            #expect(!slowFinished.withLock { $0 })

            slowGate.open()
            let slowListing = try await runBounded(onTimeout: { slowGate.open() }) {
                try await slowTask.value
            }
            #expect(slowListing.entries.map(\.name) == ["alpha"])
        }

        @Test("Scan coordinator coalesces duplicate hung scans, honors cancellation, and caps workers")
        func scanCoordinatorCoalescesCancelsAndCapsHungScans() async throws {
            let hungGate1 = BlockingThreadGate()
            let hungGate2 = BlockingThreadGate()
            defer {
                hungGate1.open()
                hungGate2.open()
            }
            let scanCounts = OSAllocatedUnfairLock(initialState: [String: Int]())
            let coordinator = RoomDirectoryScanCoordinator(maximumConcurrentScans: 2) { request, _ in
                scanCounts.withLock { $0[request.path, default: 0] += 1 }
                switch request.path {
                case "/mnt/hung-1":
                    hungGate1.wait()
                case "/mnt/hung-2":
                    hungGate2.wait()
                default:
                    break
                }
                return RoomDirectoryListing(
                    directory: request.path,
                    parentDirectory: "/",
                    isExactDirectory: true,
                    entries: [.init(name: "ok", path: request.path + "/ok")]
                )
            }

            let hungTasks = (0..<6).map { _ in
                Task { try await coordinator.list(.init(path: "/mnt/hung-1")) }
            }
            defer {
                for task in hungTasks {
                    task.cancel()
                }
            }

            try await waitUntil { scanCounts.withLock { $0["/mnt/hung-1"] == 1 } }
            #expect(coordinator.activeWorkerCount == 1)

            // Cancelling all callers immediately unblocks them while the hung OS call remains isolated.
            for task in hungTasks {
                task.cancel()
                await #expect(throws: CancellationError.self) {
                    try await task.value
                }
            }
            #expect(scanCounts.withLock { $0["/mnt/hung-1"] == 1 })
            #expect(coordinator.activeWorkerCount == 1)

            // A post-timeout retry of the same hung path coalesces onto the existing worker instead of spawning another.
            let retryTask = Task { try await coordinator.list(.init(path: "/mnt/hung-1")) }
            defer { retryTask.cancel() }
            try await Task.sleep(for: .milliseconds(30))
            #expect(scanCounts.withLock { $0["/mnt/hung-1"] == 1 })
            #expect(coordinator.activeWorkerCount == 1)
            retryTask.cancel()
            await #expect(throws: CancellationError.self) {
                try await retryTask.value
            }

            // A healthy directory still succeeds while one mount is hung.
            let healthy = try await runBounded(onTimeout: {
                hungGate1.open()
                hungGate2.open()
            }) {
                try await coordinator.list(.init(path: "/Users/healthy"))
            }
            #expect(healthy.entries.map(\.name) == ["ok"])
            #expect(coordinator.activeWorkerCount == 1)

            // Occupying the remaining cap with a second distinct hung mount fails fast instead of spawning unbounded workers.
            let hung2Task = Task { try await coordinator.list(.init(path: "/mnt/hung-2")) }
            defer { hung2Task.cancel() }
            try await waitUntil { scanCounts.withLock { $0["/mnt/hung-2"] == 1 } }
            #expect(coordinator.activeWorkerCount == 2)
            await #expect(throws: RoomDirectoryResolver.DirectoryError.tooManyScans) {
                try await coordinator.list(.init(path: "/Users/third"))
            }
            #expect(coordinator.activeWorkerCount == 2)

            hung2Task.cancel()
            hungGate1.open()
            hungGate2.open()
            try await waitUntil { coordinator.activeWorkerCount == 0 }
        }

        private func waitUntil(timeout: Duration = .seconds(2), _ condition: @Sendable () -> Bool) async throws {
            let deadline = ContinuousClock.now + timeout
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(condition(), "Timed out waiting for scan condition")
        }

        private struct BoundedTimeoutError: Error { }

        private func runBounded<T: Sendable>(
            timeout: Duration = .seconds(2),
            onTimeout: (@Sendable () -> Void)? = nil,
            operation: @escaping @Sendable () async throws -> T
        ) async throws -> T {
            try await withThrowingTaskGroup(of: T.self) { group in
                group.addTask { try await operation() }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    // Release any test gate before throwing so structured cancellation
                    // cannot deadlock waiting for a serialized actor call to unwind.
                    onTimeout?()
                    Issue.record("Timed out after \(timeout) waiting for concurrent directory operation")
                    throw BoundedTimeoutError()
                }
                let result = try await group.next()
                group.cancelAll()
                return try #require(result)
            }
        }
    }

    final private class BlockingThreadGate: @unchecked Sendable {
        private let condition = NSCondition()
        private var opened = false

        func wait() {
            condition.lock()
            while !opened {
                condition.wait()
            }
            condition.unlock()
        }

        func open() {
            condition.lock()
            opened = true
            condition.broadcast()
            condition.unlock()
        }
    }
#endif
