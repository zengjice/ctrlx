#if os(macOS)
    import CtrlxServerCore
    import Darwin
    import Dependencies
    import DependenciesMacros
    import Foundation

    @DependencyClient
    package struct FeishuChannelClient: Sendable {
        package var start: @Sendable () async throws -> AsyncThrowingStream<FeishuEvent, any Error>
        package var send: @Sendable (FeishuCommand) async throws -> Void
        package var stop: @Sendable () async -> Void
    }

    extension FeishuChannelClient: DependencyKey {
        package static var liveValue: Self {
            let process = FeishuChannelProcess()
            return Self(start: { try await process.start() }, send: { try await process.send($0) }, stop: { await process.stop() })
        }
    }

    /// One owned process with bounded NDJSON framing. No credentials enter argv or the environment.
    package actor FeishuChannelProcess {
        private var process: Process?
        private var input: FileHandle?
        private var output: FileHandle?
        private var reader: Task<Void, Never>?
        private var continuation: AsyncThrowingStream<FeishuEvent, any Error>.Continuation?
        private var writing = false

        package func start() async throws -> AsyncThrowingStream<FeishuEvent, any Error> {
            await stop()
            let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/FeishuChannel")
            let root: URL
            if FileManager.default.fileExists(atPath: bundled.appendingPathComponent("node").path) {
                root = bundled
            } else {
                #if DEBUG
                    root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                        .deletingLastPathComponent().appendingPathComponent(".build-local/feishu-channel")
                #else
                    throw FeishuError.unavailable
                #endif
            }
            guard
                FileManager.default.isExecutableFile(atPath: root.appendingPathComponent("node").path),
                FileManager.default.fileExists(atPath: root.appendingPathComponent("channel.cjs").path) else { throw FeishuError.unavailable }
            let child = Process(), stdin = Pipe(), stdout = Pipe()
            child.executableURL = root.appendingPathComponent("node")
            child.arguments = ["--jitless", root.appendingPathComponent("channel.cjs").path]
            child.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path, "LANG": "en_US.UTF-8"]
            child.standardInput = stdin
            child.standardOutput = stdout
            child.standardError = FileHandle.nullDevice
            let chunks = AsyncStream<Data> { continuation in
                stdout.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty {
                        handle.readabilityHandler = nil
                        continuation.finish()
                    } else {
                        continuation.yield(data)
                    }
                }
            }
            let events = AsyncThrowingStream<FeishuEvent, any Error>.makeStream()
            do { try child.run() } catch {
                stdout.fileHandleForReading.readabilityHandler = nil
                throw FeishuError.transport
            }
            try stdin.fileHandleForReading.close()
            try stdout.fileHandleForWriting.close()
            let descriptor = stdin.fileHandleForWriting.fileDescriptor
            _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
            _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
            process = child
            input = stdin.fileHandleForWriting
            output = stdout.fileHandleForReading
            continuation = events.continuation
            reader = Task {
                var buffer = Data()
                do {
                    for await chunk in chunks {
                        try Task.checkCancellation()
                        buffer.append(chunk)
                        guard buffer.count <= 1_048_576 else { throw FeishuError.transport }
                        while let end = buffer.firstIndex(of: 10) {
                            let data = buffer.prefix(upTo: end)
                            buffer.removeSubrange(...end)
                            let event = try JSONDecoder().decode(FeishuEvent.self, from: data)
                            guard event.version == 1 else { throw FeishuError.transport }
                            events.continuation.yield(event)
                        }
                    }
                    events.continuation.finish(throwing: FeishuError.transport)
                } catch { events.continuation.finish(throwing: FeishuError.transport) }
            }
            return events.stream
        }

        package func send(_ command: FeishuCommand) async throws {
            var offset = 0
            do {
                while writing {
                    try await Task.sleep(for: .milliseconds(10))
                }
                writing = true
                defer { writing = false }
                guard let process, process.isRunning, let input else { throw FeishuError.transport }
                var data = try JSONEncoder().encode(command)
                guard data.count <= 1_048_576 else { throw FeishuError.transport }
                data.append(10)
                let deadline = ContinuousClock.now.advanced(by: .seconds(10))
                while offset < data.count {
                    guard self.process === process, process.isRunning else { throw FeishuError.transport }
                    let written = data.withUnsafeBytes { bytes in
                        Darwin.write(input.fileDescriptor, bytes.baseAddress?.advanced(by: offset), data.count - offset)
                    }
                    if written > 0 {
                        offset += written
                    } else if written < 0, errno != EAGAIN, errno != EINTR {
                        throw FeishuError.transport
                    } else {
                        guard ContinuousClock.now < deadline else { await stop()
                            throw FeishuError.transport
                        }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
            } catch {
                // Only a failure before the first byte proves the command was not dispatched.
                if offset == 0 {
                    throw FeishuError.notWritten
                }
                throw error
            }
        }

        package func stop() async {
            reader?.cancel()
            reader = nil
            continuation?.finish()
            continuation = nil
            output?.readabilityHandler = nil
            let retired = process
            if let retired, retired.isRunning {
                retired.terminate()
            }
            process = nil
            try? input?.close()
            try? output?.close()
            input = nil
            output = nil
            if let retired {
                let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                while retired.isRunning, ContinuousClock.now < deadline {
                    do { try await Task.sleep(for: .milliseconds(20)) } catch { break }
                }
                if retired.isRunning {
                    _ = Darwin.kill(retired.processIdentifier, SIGKILL)
                }
            }
        }
    }
#endif
