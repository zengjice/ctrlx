#if os(iOS) || os(macOS)
    #if os(macOS)
        import AppKit
        import SwiftUI
    #endif
    import ConcurrencyExtras
    import CtrlxEncryption
    import Dependencies
    import Foundation
    import Testing
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @Suite("Voice input debug log store")
    struct VoiceInputDebugLogStoreTests {
        private func makeEntry(
            id: String = UUID().uuidString,
            text: String = "hello world",
            terminalText: String? = nil,
            delivered: Bool = true
        ) -> VoiceInputDebugLogEntry {
            let recognition = VoiceRecognitionResult(
                primaryTranscript: text,
                liveTranscript: text,
                diagnosticID: id,
                localeIdentifier: "zh-CN"
            )
            let report = VoiceInputDebugReport(
                recognition: recognition,
                context: VoiceInputContextSnapshot(terminalText: terminalText),
                contextualTerms: ["CtrlX"],
                correction: VoiceCorrectionResult(text: text, outcome: .accepted, modelID: "on-device"),
                insertedText: text
            )
            return VoiceInputDebugLogEntry(
                report: report,
                delivered: delivered,
                failureReason: delivered ? nil : "rejected",
                stageTimingsMs: ["recording": 420]
            )
        }

        @Test("Appends single-line JSONL, sets private permissions, exports and clears")
        func appendPermissionsExportAndClear() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-store-basic-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let client = VoiceInputDebugLogClient.fileBacked(directory: root)

            let initial = await client.summary()
            #expect(!initial.hasLogs)
            #expect(!initial.directoryExists)
            #expect(initial.currentFileURL == root.appendingPathComponent("voice-current.jsonl"))

            try await client.append(makeEntry(id: "rec-1", text: "line one\nwith newline", terminalText: "line A\nline B"))
            let afterWrite = await client.summary()
            #expect(afterWrite.hasLogs)
            #expect(afterWrite.currentFileExists)
            #expect(afterWrite.fileCount == 1)
            #expect(afterWrite.totalBytes > 0)

            #if os(macOS)
                let dirPerms = try (FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? NSNumber)?.intValue
                let filePerms = try (FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("voice-current.jsonl").path)[.posixPermissions] as? NSNumber)?.intValue
                #expect(dirPerms == 0o700)
                #expect(filePerms == 0o600)
            #endif

            let exported = try await client.exportData()
            let exportedText = try #require(String(bytes: exported, encoding: .utf8))
            let lines = exportedText.split(whereSeparator: \.isNewline)
            #expect(lines.count == 1)
            let decoded = try #require(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
            #expect(decoded["diagnosticID"] as? String == "rec-1")
            #expect(decoded["schemaVersion"] as? Int == VoiceInputDebugLogEntry.currentSchemaVersion)

            try await client.clear()
            let afterClear = await client.summary()
            #expect(!afterClear.hasLogs)
            #expect(try await client.exportData().isEmpty)
            // Clearing when empty is idempotent.
            try await client.clear()
        }

        @Test("Rotates current -> previous -> older and exports chronologically")
        func rotationAndChronologicalExport() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-store-rotate-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            // Fit 2 entries per file so 8 entries fill current, previous, older and drop the oldest.
            let sampleLineBytes = try makeEntry(id: "rec-8", text: "message-8-\(String(repeating: "x", count: 80))").jsonLineData().count + 1
            let client = VoiceInputDebugLogClient.fileBacked(directory: root, maximumFileBytes: UInt64(sampleLineBytes * 2 + 16))

            for index in 1...8 {
                try await client.append(makeEntry(id: "rec-\(index)", text: "message-\(index)-\(String(repeating: "x", count: 80))"))
            }

            let summary = await client.summary()
            #expect(summary.fileCount == 3)
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("voice-current.jsonl").path))
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("voice-previous.jsonl").path))
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("voice-older.jsonl").path))

            let exported = try await client.exportData()
            let exportedText = try #require(String(bytes: exported, encoding: .utf8))
            let ids = try exportedText
                .split(whereSeparator: \.isNewline)
                .map { line -> String in
                    let obj = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
                    return try #require(obj["diagnosticID"] as? String)
                }
            #expect(ids.last == "rec-8")
            #expect(ids.count < 8)
            // Exported entries must be strictly ascending in chronological write order.
            let numbers = ids.compactMap { Int($0.replacingOccurrences(of: "rec-", with: "")) }
            #expect(numbers == numbers.sorted())
        }

        @Test("Oversized single record and unwritable paths fail cleanly without wedging queue")
        func writeFailureAndOversizedRecord() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-store-fail-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let tinyClient = VoiceInputDebugLogClient.fileBacked(directory: root, maximumFileBytes: 64)
            await #expect(throws: VoiceInputDebugLogError.recordTooLarge) {
                try await tinyClient.append(makeEntry(id: "too-big", text: "definitely larger than sixty four bytes"))
            }
            #expect(!(await tinyClient.summary().hasLogs))

            // Blocking file at directory path simulates disk/permission write failure.
            let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("voice-store-blocker-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: blocker) }
            try Data("not-a-directory".utf8).write(to: blocker)
            let blockedClient = VoiceInputDebugLogClient.fileBacked(directory: blocker)
            blockedClient.enqueueAppend(makeEntry(id: "blocked-1"))
            await #expect(throws: (any Error).self) {
                try await blockedClient.append(makeEntry(id: "blocked-2"))
            }
            // Queue stays responsive after errors.
            #expect(!(await blockedClient.summary().hasLogs))
        }

        @Test("FIFO ordering guarantees queued appends finish before export and clear")
        func fifoOrderingBetweenAppendExportAndClear() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-store-fifo-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let client = VoiceInputDebugLogClient.fileBacked(directory: root)

            for index in 1...10 {
                client.enqueueAppend(makeEntry(id: "seq-\(index)"))
            }
            let exported = try await client.exportData()
            let exportedText = try #require(String(bytes: exported, encoding: .utf8))
            let ids = try exportedText
                .split(whereSeparator: \.isNewline)
                .map { line -> String in
                    let obj = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
                    return try #require(obj["diagnosticID"] as? String)
                }
            #expect(ids == (1...10).map { "seq-\($0)" })

            // Enqueue more writes and immediately clear: cleared state must never be overwritten by earlier writes.
            for index in 11...20 {
                client.enqueueAppend(makeEntry(id: "seq-\(index)"))
            }
            try await client.clear()
            #expect(!(await client.summary().hasLogs))
            #expect(try await client.exportData().isEmpty)
        }

        @Test("Redactor masks private keys, headers, URL passwords, JSON keys, quoted passwords, cookies and tokens while keeping normal paths")
        func redactorPatterns() throws {
            let pem = "-----BEGIN RSA PRIVATE KEY-----\nMIIEpAIBAAKCAQEA123456\n-----END RSA PRIVATE KEY-----"
            #expect(VoiceInputDebugRedactor.redact(pem) == "[REDACTED_PRIVATE_KEY]")

            let mixed = """
            PWD=/Users/zengjice/Projects/ctrlx
            Authorization: Bearer abcdefghijklmnop1234
            "Authorization": "Basic dXNlcjpwYXNzMTIz"
            https://dev:s3cr3tPass!@git.example.com/org/repo.git
            OPENAI_API_KEY="sk-live-1234567890abcdefghij"
            github_pat_1234567890abcdefghij123456
            AWS=AKIA1234567890ABCDEF
            access_token=fixture0123456789
            {"access_token":"fixture0123456789","api_key":"jsonApiSecret999","model":"gpt-5"}
            password="sixword demoSecret789" user="alice"
            password='single quotedSecret456'
            Cookie: session=abc12345; theme=dark; auth=xyz98765
            Set-Cookie: sid=setCookieSecret999; Path=/; HttpOnly
            curl -H 'Cookie: session=curlSingle123; auth=curlSingle456' https://example.com
            {"Cookie":"session=jsonCookie111; auth=jsonCookie222","ok":true}
            version v3.1.56 提交记录正常保留
            """
            let redacted = VoiceInputDebugRedactor.redact(mixed)
            #expect(redacted.contains("PWD=/Users/zengjice/Projects/ctrlx"))
            #expect(redacted.contains("version v3.1.56 提交记录正常保留"))
            #expect(redacted.contains(#""model":"gpt-5""#))
            #expect(redacted.contains(#"user="alice""#))
            #expect(redacted.contains(#""ok":true"#))
            #expect(redacted.contains("https://example.com"))
            for leaked in [
                "abcdefghijklmnop1234",
                "dXNlcjpwYXNzMTIz",
                "s3cr3tPass!",
                "sk-live-1234567890abcdefghij",
                "github_pat_1234567890abcdefghij123456",
                "AKIA1234567890ABCDEF",
                "fixture0123456789",
                "jsonApiSecret999",
                "sixword",
                "demoSecret789",
                "quotedSecret456",
                "abc12345",
                "theme=dark",
                "xyz98765",
                "setCookieSecret999",
                "curlSingle123",
                "curlSingle456",
                "jsonCookie111",
                "jsonCookie222",
            ] {
                #expect(!redacted.contains(leaked), "Expected \(leaked) to be redacted")
            }

            let longPassword257 = String(repeating: "p", count: 257)
            let longPassword384 = "tok_" + String(repeating: "x", count: 380)
            let longUser160 = String(repeating: "u", count: 160)
            let longURLSample = """
            postgres://dbuser:\(longPassword257)@db.internal:5432/prod
            postgresql://\(longUser160):\(longPassword384)@cluster.internal:5432/app
            """
            let redactedLongURL = VoiceInputDebugRedactor.redact(longURLSample)
            #expect(!redactedLongURL.contains(longPassword257))
            #expect(!redactedLongURL.contains(longPassword384))
            #expect(redactedLongURL.contains("postgres://dbuser:[REDACTED]@db.internal:5432/prod"))
            #expect(redactedLongURL.contains("postgresql://\(longUser160):[REDACTED]@cluster.internal:5432/app"))

            let report = VoiceInputDebugReport(
                recognition: .init(primaryTranscript: "hello", liveTranscript: "hello", diagnosticID: "r-1", localeIdentifier: "zh-CN"),
                context: .init(terminalText: mixed + "\n" + longURLSample),
                contextualTerms: ["CtrlX"],
                correction: .init(text: "hello", outcome: .accepted, modelID: "on-device"),
                insertedText: "hello"
            )
            let reportJSON = try report.json()
            #expect(reportJSON.contains("PWD=/Users/zengjice/Projects/ctrlx"))
            #expect(!reportJSON.contains("fixture0123456789"))
            #expect(!reportJSON.contains("demoSecret789"))
            #expect(!reportJSON.contains("xyz98765"))
            #expect(!reportJSON.contains("jsonApiSecret999"))
            #expect(!reportJSON.contains("sk-live-1234567890abcdefghij"))
            #expect(!reportJSON.contains(longPassword257))
            #expect(!reportJSON.contains(longPassword384))

            let logLine = try VoiceInputDebugLogEntry(report: report, delivered: true).jsonLineData()
            let logLineText = try #require(String(bytes: logLine, encoding: .utf8))
            #expect(!logLineText.contains(longPassword257))
            #expect(!logLineText.contains(longPassword384))
        }

        @Test("Redactor runs in linear time on large Base64 payloads and log entry defers redaction until encoding")
        func redactorAvoidsBacktrackingAndDefersUntilSerialization() throws {
            let base64 = String(repeating: "QWxhZGRpbjpvcGVu", count: 750) // 12,000 contiguous chars
            let adversarialPrefix = String(repeating: "A", count: 12_000) + "://notuser@host"
            let adversarialLongSegment = "https://" + String(repeating: "a", count: 12_000) + ":" + String(repeating: "b", count: 12_000) + " tail@host"
            let clock = ContinuousClock()
            let elapsed = clock.measure {
                let first = VoiceInputDebugRedactor.redact(base64)
                let second = VoiceInputDebugRedactor.redact(adversarialPrefix)
                let third = VoiceInputDebugRedactor.redact(adversarialLongSegment)
                #expect(first == base64)
                #expect(second == adversarialPrefix)
                #expect(third == adversarialLongSegment)
            }
            #expect(elapsed < .milliseconds(500))

            // Constructing VoiceInputDebugLogEntry on @MainActor does not run regexes eagerly,
            // while serializing to JSONL always emits redacted bytes.
            let entry = makeEntry(
                id: "deferred-redact",
                text: "ok",
                terminalText: #"{"access_token":"deferredSecret0123456"}"#
            )
            #expect(entry.context.terminalText?.contains("deferredSecret0123456") == true)
            let encoded = try entry.jsonLineData()
            let encodedText = try #require(String(bytes: encoded, encoding: .utf8))
            #expect(!encodedText.contains("deferredSecret0123456"))
            #expect(encodedText.contains("[REDACTED]"))
        }

        @Test("File protection failure aborts write without leaving unprotected data and keeps FIFO queue healthy")
        func fileProtectionFailureAbortsWriteWithoutLeakingUnprotectedData() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-store-protect-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let shouldFailProtection = LockIsolated(true)
            let protectionCalls = LockIsolated(0)

            let client = VoiceInputDebugLogClient.fileBacked(
                directory: root,
                protectFile: { _ in
                    protectionCalls.withValue { $0 += 1 }
                    if shouldFailProtection.value {
                        throw VoiceInputDebugLogError.writeFailed
                    }
                }
            )

            // 1. Failing protection on a brand-new file aborts write and removes the newly created empty file.
            await #expect(throws: VoiceInputDebugLogError.writeFailed) {
                try await client.append(makeEntry(id: "unprotected-1", text: "must-not-be-written"))
            }
            let currentURL = root.appendingPathComponent("voice-current.jsonl")
            #expect(!FileManager.default.fileExists(atPath: currentURL.path))
            #expect(!(await client.summary().hasFiles))
            #expect(try await client.exportData().isEmpty)

            // Fire-and-forget enqueueAppend also refuses to write without wedging the queue.
            client.enqueueAppend(makeEntry(id: "unprotected-queued", text: "must-not-be-written"))
            #expect(try await client.exportData().isEmpty)

            // 2. Once protection succeeds, writing works normally.
            shouldFailProtection.setValue(false)
            try await client.append(makeEntry(id: "protected-1", text: "first-protected"))
            let firstExport = try #require(String(bytes: await client.exportData(), encoding: .utf8))
            #expect(firstExport.contains("first-protected"))

            // 3. If protection verification/re-application fails on an existing non-empty file,
            //    no new bytes are appended and earlier records stay intact.
            shouldFailProtection.setValue(true)
            await #expect(throws: VoiceInputDebugLogError.writeFailed) {
                try await client.append(makeEntry(id: "unprotected-2", text: "second-blocked"))
            }
            let afterBlocked = try #require(String(bytes: await client.exportData(), encoding: .utf8))
            #expect(afterBlocked.contains("first-protected"))
            #expect(!afterBlocked.contains("second-blocked"))

            // 4. Queue recovers cleanly when protection succeeds again.
            shouldFailProtection.setValue(false)
            try await client.append(makeEntry(id: "protected-2", text: "third-protected"))
            let finalExport = try #require(String(bytes: await client.exportData(), encoding: .utf8))
            #expect(finalExport.contains("first-protected"))
            #expect(finalExport.contains("third-protected"))
            #expect(protectionCalls.value >= 5)
        }

        @Test("Store ignores and protects same-named directories, symlinks and unrelated files")
        func storeProtectsDirectoriesSymlinksAndUnrelatedFiles() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-store-guard-\(UUID().uuidString)", isDirectory: true)
            let outside = FileManager.default.temporaryDirectory.appendingPathComponent("voice-store-outside-\(UUID().uuidString)", isDirectory: true)
            defer {
                try? FileManager.default.removeItem(at: root)
                try? FileManager.default.removeItem(at: outside)
            }
            let files = FileManager.default
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            try files.createDirectory(at: outside, withIntermediateDirectories: true)

            // Unrelated file in log directory must always survive clear & rotation.
            let unrelated = root.appendingPathComponent("notes.txt")
            try Data("keep-unrelated".utf8).write(to: unrelated)

            // 1. Directory named voice-current.jsonl with nested content must not be counted, exported, overwritten or deleted.
            let currentDir = root.appendingPathComponent("voice-current.jsonl")
            try files.createDirectory(at: currentDir, withIntermediateDirectories: true)
            let nested = currentDir.appendingPathComponent("keep.txt")
            try Data("preserve-me".utf8).write(to: nested)

            let client = VoiceInputDebugLogClient.fileBacked(directory: root)
            let dirSummary = await client.summary()
            #expect(dirSummary.directoryExists)
            #expect(!dirSummary.currentFileExists)
            #expect(dirSummary.fileCount == 0)
            #expect(!dirSummary.hasFiles)
            #expect(try await client.exportData().isEmpty)

            try await client.clear()
            #expect(files.fileExists(atPath: nested.path))
            #expect(files.fileExists(atPath: unrelated.path))

            await #expect(throws: VoiceInputDebugLogError.writeFailed) {
                try await client.append(makeEntry(id: "blocked-by-dir"))
            }
            #expect(files.fileExists(atPath: nested.path))
            try files.removeItem(at: currentDir)

            // 2. Symlink named voice-current.jsonl pointing outside must not be read, modified or followed.
            let externalFile = outside.appendingPathComponent("secret.txt")
            try Data("outside-secret".utf8).write(to: externalFile)
            let currentLink = root.appendingPathComponent("voice-current.jsonl")
            try files.createSymbolicLink(at: currentLink, withDestinationURL: externalFile)

            let linkSummary = await client.summary()
            #expect(!linkSummary.currentFileExists)
            #expect(linkSummary.fileCount == 0)
            #expect(try await client.exportData().isEmpty)

            await #expect(throws: VoiceInputDebugLogError.writeFailed) {
                try await client.append(makeEntry(id: "blocked-by-symlink"))
            }
            #expect(try Data(contentsOf: externalFile) == Data("outside-secret".utf8))

            try await client.clear()
            #expect(try Data(contentsOf: externalFile) == Data("outside-secret".utf8))
            try files.removeItem(at: currentLink)

            // 3. Directory named voice-older.jsonl blocks rotation without recursively deleting it.
            let olderDir = root.appendingPathComponent("voice-older.jsonl")
            try files.createDirectory(at: olderDir, withIntermediateDirectories: true)
            let olderNested = olderDir.appendingPathComponent("keep-older.txt")
            try Data("preserve-older".utf8).write(to: olderNested)

            let sampleLineBytes = try makeEntry(id: "rot-2", text: "payload").jsonLineData().count + 1
            let tightClient = VoiceInputDebugLogClient.fileBacked(directory: root, maximumFileBytes: UInt64(sampleLineBytes + 16))
            try await tightClient.append(makeEntry(id: "rot-1", text: "payload"))
            // Second append would rotate current -> previous while inspecting olderDir; must fail safely.
            await #expect(throws: VoiceInputDebugLogError.writeFailed) {
                try await tightClient.append(makeEntry(id: "rot-2", text: "payload"))
            }
            #expect(files.fileExists(atPath: olderNested.path))
            try await tightClient.clear()
            #expect(files.fileExists(atPath: olderNested.path))
            #expect(files.fileExists(atPath: unrelated.path))

            // 4. Symlinked log directory itself must be rejected.
            let symlinkedRoot = outside.appendingPathComponent("linked-log-dir")
            try files.createSymbolicLink(at: symlinkedRoot, withDestinationURL: root)
            let symlinkDirClient = VoiceInputDebugLogClient.fileBacked(directory: symlinkedRoot)
            let symlinkDirSummary = await symlinkDirClient.summary()
            #expect(!symlinkDirSummary.directoryExists)
            #expect(symlinkDirSummary.fileCount == 0)
            await #expect(throws: VoiceInputDebugLogError.writeFailed) {
                try await symlinkDirClient.append(makeEntry(id: "blocked-by-dir-link"))
            }
            await #expect(throws: VoiceInputDebugLogError.writeFailed) {
                _ = try await symlinkDirClient.exportData()
            }
            await #expect(throws: VoiceInputDebugLogError.writeFailed) {
                try await symlinkDirClient.clear()
            }
            #expect(files.fileExists(atPath: unrelated.path))
        }

        @Test("E2E mode refuses to fall back to real directory when --ctrlx-state-root is missing")
        func e2eIsolationRefusesRealHomeFallback() async throws {
            let fakeHome = FileManager.default.temporaryDirectory.appendingPathComponent("voice-e2e-home-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: fakeHome) }

            #expect(throws: VoiceInputDebugLogError.missingE2EStateRoot) {
                _ = try VoiceInputDebugLogClient.directory(arguments: ["CtrlX", "--e2e-test"], home: fakeHome)
            }
            #expect(throws: VoiceInputDebugLogError.missingE2EStateRoot) {
                _ = try VoiceInputDebugLogClient.directory(arguments: ["CtrlX", "--e2e-test", "--ctrlx-state-root", "   "], home: fakeHome)
            }

            let failingClient = VoiceInputDebugLogClient.fileBacked(directoryResolver: {
                try VoiceInputDebugLogClient.directory(arguments: ["CtrlX", "--e2e-test"], home: fakeHome)
            })
            #expect(failingClient.currentFileURL() == nil)
            await #expect(throws: VoiceInputDebugLogError.missingE2EStateRoot) {
                try await failingClient.append(makeEntry(id: "e2e-blocked"))
            }
            #if os(macOS)
                #expect(!FileManager.default.fileExists(atPath: fakeHome.appendingPathComponent("Library/Logs/CtrlX/VoiceInput").path))
            #endif

            let stateRoot = fakeHome.appendingPathComponent("isolated-state", isDirectory: true)
            let resolved = try VoiceInputDebugLogClient.directory(
                arguments: ["CtrlX", "--e2e-test", "--ctrlx-state-root", stateRoot.path],
                home: fakeHome
            )
            #expect(resolved == stateRoot.appendingPathComponent("voice-input-diagnostics", isDirectory: true))
        }

        @Test("Export file helper uses fixed filename in unique directories, cleans failed protection, prunes stale copies and redacts unavailableReason")
        func debugLogFileExporterAndReasonRedaction() throws {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("voice-export-test-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: base) }

            let first = try VoiceInputDebugLogFileExporter.writeExportFile(
                data: Data("{\"id\":1}\n".utf8),
                baseTemporaryDirectory: base
            )
            let second = try VoiceInputDebugLogFileExporter.writeExportFile(
                data: Data("{\"id\":2}\n".utf8),
                baseTemporaryDirectory: base
            )
            #expect(first.fileURL.lastPathComponent == "ctrlx-voice-debug.jsonl")
            #expect(second.fileURL.lastPathComponent == "ctrlx-voice-debug.jsonl")
            #expect(first.directoryURL != second.directoryURL)
            #expect(try Data(contentsOf: first.fileURL) == Data("{\"id\":1}\n".utf8))
            #expect(try Data(contentsOf: second.fileURL) == Data("{\"id\":2}\n".utf8))

            // Failed protection removes its export directory so unprotected data never lingers.
            let container = base.appendingPathComponent(VoiceInputDebugLogFileExporter.containerDirectoryName, isDirectory: true)
            let countBeforeFailure = try FileManager.default.contentsOfDirectory(atPath: container.path).count
            #expect(throws: VoiceInputDebugLogError.writeFailed) {
                _ = try VoiceInputDebugLogFileExporter.writeExportFile(
                    data: Data("secret".utf8),
                    baseTemporaryDirectory: base,
                    protectFile: { _ in throw VoiceInputDebugLogError.writeFailed }
                )
            }
            let countAfterFailure = try FileManager.default.contentsOfDirectory(atPath: container.path).count
            #expect(countAfterFailure == countBeforeFailure)

            // Stale export pruning deletes old directories while keeping fresh ones.
            let oldDate = Date().addingTimeInterval(-7_200)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: first.directoryURL.path)
            VoiceInputDebugLogFileExporter.pruneStaleExports(in: base, olderThan: 3_600)
            #expect(!FileManager.default.fileExists(atPath: first.directoryURL.path))
            #expect(FileManager.default.fileExists(atPath: second.fileURL.path))

            VoiceInputDebugLogFileExporter.pruneStaleExports(in: base, olderThan: 0)
            #expect(!FileManager.default.fileExists(atPath: second.directoryURL.path))

            // Redactor also masks credential-shaped text if it ever enters unavailableReason.
            let redactedCorrection = VoiceInputDebugRedactor.redact(
                VoiceCorrectionResult(
                    text: "ok",
                    outcome: .unavailable,
                    unavailableReason: "provider=request_failed token=sk-live-1234567890abcdefghij"
                )
            )
            #expect(redactedCorrection.unavailableReason?.contains("sk-live-1234567890abcdefghij") == false)
            #expect(redactedCorrection.unavailableReason?.contains("[REDACTED]") == true)
        }

        #if os(macOS)
            @MainActor
            @Test("Settings Debug Diagnostics gates copy-banner toggle on Debug Mode while keeping Copy Path and Clear Logs accessible")
            func settingsDebugDiagnosticsControls() async throws {
                _ = NSApplication.shared
                NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-settings-ui-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: root) }
                let logClient = VoiceInputDebugLogClient.fileBacked(directory: root)
                try await logClient.append(makeEntry(id: "existing-1", text: "saved log"))
                let clipboard = ClipboardClient.previewValue

                try await withDependencies {
                    $0[PreferencesService.self] = .inMemory()
                    $0[SecretsService.self] = .inMemory()
                    $0[ClipboardClient.self] = clipboard
                    $0[VoiceInputDebugLogClient.self] = logClient
                    $0[VoiceCorrectionAvailabilityClient.self] = .init(onDevice: { _ in .unavailable("Fixture") })
                } operation: {
                    let settings = VoiceCorrectionSettings()

                    @MainActor
                    func mountWindow(debugModeEnabled: Bool) -> NSWindow {
                        let view = Form {
                            VoiceCorrectionSettingsSection(
                                settings: settings,
                                debugModeEnabled: debugModeEnabled,
                                debugSectionID: "voice-debug-diagnostics"
                            )
                        }
                        .formStyle(.grouped)
                        .frame(width: 560, height: 1_200)
                        let window = NSWindow(
                            contentRect: CGRect(x: -10_000, y: 0, width: 560, height: 1_200),
                            styleMask: [.titled],
                            backing: .buffered,
                            defer: false
                        )
                        window.isReleasedWhenClosed = false
                        window.contentView = NSHostingView(rootView: view)
                        window.orderBack(nil)
                        window.contentView?.layoutSubtreeIfNeeded()
                        return window
                    }

                    @MainActor
                    func attribute(_ name: String, from object: NSObject) -> Any? {
                        let selector = NSSelectorFromString(name)
                        guard object.responds(to: selector) else { return nil }
                        return object.perform(selector)?.takeUnretainedValue()
                    }

                    @MainActor
                    func findElement(_ identifier: String, in view: NSView) -> NSObject? {
                        var stack: [NSObject] = [view]
                        var seen = Set<ObjectIdentifier>()
                        while let node = stack.popLast() {
                            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                            if attribute("accessibilityIdentifier", from: node) as? String == identifier {
                                return node
                            }
                            if let nsView = node as? NSView {
                                if nsView.accessibilityIdentifier() == identifier {
                                    return nsView
                                }
                                stack.append(contentsOf: nsView.subviews)
                            }
                            if let children = attribute("accessibilityChildren", from: node) as? [Any] {
                                stack.append(contentsOf: children.compactMap { $0 as? NSObject })
                            }
                        }
                        return nil
                    }

                    @MainActor
                    func waitElement(_ identifier: String, in window: NSWindow) async throws -> NSObject {
                        for _ in 0..<250 {
                            window.contentView?.layoutSubtreeIfNeeded()
                            if let rootView = window.contentView, let found = findElement(identifier, in: rootView) {
                                return found
                            }
                            try await Task.sleep(for: .milliseconds(10))
                        }
                        throw CocoaError(.fileNoSuchFile)
                    }

                    @MainActor
                    func isEnabled(_ element: NSObject) -> Bool {
                        if let control = element as? NSControl {
                            return control.isEnabled
                        }
                        let selector = NSSelectorFromString("isAccessibilityEnabled")
                        if element.responds(to: selector), let implementation = element.method(for: selector) {
                            return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(element, selector)
                        }
                        return false
                    }

                    @MainActor
                    func press(_ element: NSObject) throws {
                        let selector = NSSelectorFromString("accessibilityPerformPress")
                        let implementation = try #require(element.method(for: selector))
                        _ = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(element, selector)
                    }

                    // 1. Debug Mode OFF: toggle is disabled, but Copy Path & Clear Logs stay usable for existing logs.
                    let offWindow = mountWindow(debugModeEnabled: false)
                    defer { offWindow.close() }
                    let offToggle = try await waitElement("voice-debug-copy-banner-toggle", in: offWindow)
                    #expect(!isEnabled(offToggle))

                    let copyPathButton = try await waitElement("voice-debug-copy-path", in: offWindow)
                    let clearLogsButton = try await waitElement("voice-debug-clear-logs", in: offWindow)
                    for _ in 0..<250 where !isEnabled(clearLogsButton) {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    #expect(isEnabled(copyPathButton))
                    #expect(isEnabled(clearLogsButton))

                    try press(copyPathButton)
                    #expect(clipboard.getString() == root.appendingPathComponent("voice-current.jsonl").path)

                    try press(clearLogsButton)
                    for _ in 0..<250 where await logClient.summary().hasFiles {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    #expect(!(await logClient.summary().hasFiles))

                    // 2. Debug Mode ON: secondary copy-banner toggle becomes enabled.
                    let onWindow = mountWindow(debugModeEnabled: true)
                    defer { onWindow.close() }
                    let onToggle = try await waitElement("voice-debug-copy-banner-toggle", in: onWindow)
                    #expect(isEnabled(onToggle))
                }
            }
        #endif
    }
#endif
