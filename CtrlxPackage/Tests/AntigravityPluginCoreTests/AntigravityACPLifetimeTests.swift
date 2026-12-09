#if os(macOS)
    import CtrlxCommon
    import Darwin
    import Dependencies
    import Foundation
    import Testing
    @testable import AntigravityPluginCore

    struct AntigravityACPLifetimeTests {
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
