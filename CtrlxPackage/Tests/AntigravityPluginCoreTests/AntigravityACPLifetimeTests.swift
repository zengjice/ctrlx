#if os(macOS)
    import CtrlxCommon
    import Darwin
    import Dependencies
    import Foundation
    import Testing
    @testable import AntigravityPluginCore

    struct AntigravityACPLifetimeTests {
        @Test("Real native Fork uses only disposable local history", .enabled(if: ProcessInfo.processInfo.environment["CTRLX_AGY_NATIVE_FORK_TESTS"] == "1"), .timeLimit(.minutes(1)))
        func nativeForkKeepsTheSourceTranscript() async throws {
            try await withDependencies {
                $0.continuousClock = ContinuousClock()
            } operation: {
                try await nativeFork()
            }
        }

        private func nativeFork() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-agy-native-fork-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let gemini = root.appendingPathComponent(".gemini"), cli = gemini.appendingPathComponent("antigravity-cli")
            try FileManager.default.createDirectory(at: cli, withIntermediateDirectories: true)
            let settings = #"{"onboardingComplete":true,"modelProvider":"gemini","model":"Fixture","customModelsConfig":{"customModels":{"fixture":{"modelName":"gemini-api://fixture","label":"Fixture","toolFormatterType":"TOOL_FORMATTER_TYPE_NONE","modelFeatures":{"supportsThinking":false}}}}}"#
            try Data(settings.utf8).write(to: cli.appendingPathComponent("settings.json"))
            let runner = ProcessRunner.liveValue
            let located = try await runner.run("/usr/bin/which", ["agy"], nil, 5)
            let executable = located.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            try #require(located.isSuccess && executable.hasPrefix("/"))
            let environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin", "HOME": root.path, "XDG_CONFIG_HOME": root.appendingPathComponent(".config").path, "ANTIGRAVITY_GEMINI_DIR": gemini.path, "GEMINI_API_KEY": "private-fixture-only", "AGY_ADC_AUTH": "false", "AGY_CLI_DISABLE_AUTO_UPDATE": "1", "HTTPS_PROXY": "http://127.0.0.1:1", "HTTP_PROXY": "http://127.0.0.1:1", "ALL_PROXY": "http://127.0.0.1:1", "NO_PROXY": "", "BROWSER": "false"]
            func quote(_ text: String) -> String {
                "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
            }
            let wrapper = root.appendingPathComponent("private-agy")
            let exports = environment.sorted { $0.key < $1.key }.map { quote("\($0.key)=\($0.value)") }.joined(separator: " ")
            try Data(("#!/bin/sh\ncd " + quote(root.path) + " || exit 1\nexec /usr/bin/env -i " + exports + " " + quote(executable) + " \"$@\"\n").utf8).write(to: wrapper)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
            let version = try await runner.run(wrapper.path, ["--version"], nil, 5)
            let normalized = try #require(AntigravityPluginCore.supportedVersion(version.stdoutString))
            let arguments = try AntigravityPluginCore.standaloneArguments(["--settings", #"{"modelProvider":"gemini"}"#], version: normalized)
            _ = try await runner.run(wrapper.path, arguments + ["-p", "Private offline Fork fixture", "--output-format", "json"], nil, 20)
            let databases = try FileManager.default.contentsOfDirectory(at: cli.appendingPathComponent("conversations"), includingPropertiesForKeys: nil).filter { $0.pathExtension == "db" }
            try #require(databases.count == 1)
            let source = try #require(databases.first?.deletingPathExtension().lastPathComponent)
            let logs = cli.appendingPathComponent("brain/\(source)/.system_generated/logs")
            let log = try #require(["transcript_full.jsonl", "transcript.jsonl"].map { logs.appendingPathComponent($0) }.first { FileManager.default.fileExists(atPath: $0.path) })
            let transcript = try Data(contentsOf: log)
            let child = try await AntigravityACPClient.liveValue.fork(wrapper.path, gemini.path, source, root.path)
            #expect(UUID(uuidString: child) != nil && child != source)
            try await AntigravitySessionClient.liveValue.verify(gemini.path, child)
            #expect(try Data(contentsOf: log) == transcript)
        }

        @Test(.timeLimit(.minutes(1)))
        func nativeExchangeReapsItsOwnedChildProcesses() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-acp-lifetime-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let command = root.appendingPathComponent("fixture-agy")
            let script = #"""
            #!/usr/bin/python3
            import json,sys,subprocess
            from pathlib import Path
            for line in sys.stdin:
                request=json.loads(line)
                if request['method']=='initialize':
                    result={'protocolVersion':1,'agentCapabilities':{'sessionCapabilities':{'fork':{}}}}
                else:
                    child=subprocess.Popen(['/bin/sleep','60'])
                    (Path(__file__).parent/'child.pid').write_text(str(child.pid))
                    result={'sessionId':'22222222-2222-4222-8222-222222222222'}
                print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':result}),flush=True)
            """#
            try Data(script.utf8).write(to: command)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
            let childID = try await withDependencies {
                $0.continuousClock = ContinuousClock()
                $0[LoginShellPath.self].resolve = { "/usr/bin:/bin" }
            } operation: {
                try await AntigravityACPClient.liveValue.fork(command.path, root.path, "11111111-1111-4111-8111-111111111111", root.path)
            }
            #expect(childID == "22222222-2222-4222-8222-222222222222")
            let text = try String(contentsOf: root.appendingPathComponent("child.pid"), encoding: .utf8)
            let pid = try #require(Int32(text))
            defer {
                if kill(pid, 0) == 0 {
                    kill(pid, SIGKILL)
                }
            }
            for _ in 0..<100 {
                if kill(pid, 0) != 0 {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(kill(pid, 0) == -1)
        }
    }
#endif
