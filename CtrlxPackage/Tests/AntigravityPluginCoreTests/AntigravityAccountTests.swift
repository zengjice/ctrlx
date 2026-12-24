import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityAccountTests {
    private func usage(remaining: Double = 0.25, window: String = "5h", reset: String? = "2026-12-09T01:00:00Z", duplicate: Bool = false) throws -> Data {
        var bucket: [String: Any] = ["id": "model-pool", "name": "Models", "window": window, "remaining_fraction": remaining]
        if let reset {
            bucket["reset_time"] = reset
        }
        return try JSONSerialization.data(withJSONObject: ["command": ["name": "usage", "data": ["groups": [["name": "Pro", "buckets": duplicate ? [bucket, bucket] : [bucket]]]]]])
    }

    @Test("Native quota pools remain configuration-scoped and expose provider reset times")
    func quotaWindows() throws {
        let now = Date(timeIntervalSince1970: 100)
        let account = try AntigravityQuotaParser.account(usage(), root: "/profile", label: "Work", now: now)
        #expect(account.pluginID == "antigravity")
        #expect(account.identity == nil)
        #expect(account.authentication == .signedIn)
        #expect(account.availability == .available)
        #expect(account.quotaObservedAt == now)
        #expect(account.windows.count == 1)
        #expect(account.windows.first?.usedPercent == 75)
        #expect(account.windows.first?.resetsAt == ISO8601DateFormatter().date(from: "2026-12-09T01:00:00Z"))
    }

    @Test("Invalid or ambiguous native quotas are never published as available", arguments: [-0.1, 1.1])
    func invalidQuota(remaining: Double) throws {
        #expect(throws: (any Error).self) {
            try AntigravityQuotaParser.account(usage(remaining: remaining), root: "/profile", label: "Work", now: Date())
        }
        #expect(throws: (any Error).self) {
            try AntigravityQuotaParser.account(usage(duplicate: true), root: "/profile", label: "Work", now: Date())
        }
    }

    @Test("An empty usage report does not infer subscription identity or sign-in")
    func emptyQuota() throws {
        let data = Data(#"{"command":{"name":"usage","data":{"groups":[]}}}"#.utf8)
        let account = try AntigravityQuotaParser.account(data, root: "/profile", label: "Work", now: Date())
        #expect(account.authentication == .unknown)
        #expect(account.availability == .unsupported)
        #expect(account.quotaObservedAt == nil)
    }

    @Test("Refresh failures cannot reuse quotas from an earlier login")
    func failedRefresh() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let data = try usage()
        await withDependencies {
            $0.date.now = Date(timeIntervalSince1970: 100)
            #if os(macOS)
                $0[ProcessRunner.self].runWithExactEnvironment = { _, args, env, _, _, _ in
                    #expect(args == ["usage", "--json"])
                    #expect(env["TMUX_PANE"] == "")
                    #expect(env["ANTIGRAVITY_GEMINI_DIR"] == nil)
                    #expect(env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == nil)
                    #expect(env["GEMINI_API_KEY"] == nil)
                    return .init(exitCode: 0, stdout: data, stderr: Data())
                }
            #else
                $0[ProcessRunner.self].run = { _, args, env, _ in
                    #expect(args == ["usage", "--json"])
                    #expect(env?["TMUX_PANE"] == "")
                    return .init(exitCode: 0, stdout: data, stderr: Data())
                }
            #endif
        } operation: {
            #expect(await core.dashboardAccounts().first?.availability == .available)
        }
        await withDependencies {
            $0.date.now = Date(timeIntervalSince1970: 100)
            #if os(macOS)
                $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                    .init(exitCode: 1, stdout: Data(), stderr: Data("private native error".utf8))
                }
            #else
                $0[ProcessRunner.self].run = { _, _, _, _ in
                    .init(exitCode: 1, stdout: Data(), stderr: Data("private native error".utf8))
                }
            #endif
        } operation: {
            let account = await core.dashboardAccounts().first
            #expect(account?.availability == .failed)
            #expect(account?.windows.isEmpty == true)
            #expect(account?.detail?.contains("private") == false)
        }
    }
}
