import CtrlxVaultProtocol
import Darwin
import Foundation

/// Shared JSON-RPC probe for `codex app-server --stdio` and local `auth.json`
/// metadata used by both `CtrlxCLI` (`account add/ls`) and `CtrlX` GUI
/// (`ManagedAccountLoginSheet`).
///
/// Key invariants:
/// - Keeps stdin open until the expected response IDs arrive or timeout
///   elapses so real Codex CLI (which exits immediately on stdin EOF) finishes
///   `initialize -> initialized -> account/read -> account/rateLimits/read -> account/read`.
/// - Always fetches `accountId` (via `account/rateLimits/read`) for ChatGPT
///   accounts so duplicate detection uses the same canonical identity key
///   (`openai:<accountId>:<email>`) across add, default comparison, refresh,
///   and GUI login without conflating distinct workspaces sharing an email.
/// - In keyring mode (no `auth.json`), requires a successful post-limits
///   `account/read` matching the pre-limits account before accepting rate
///   limits or workspace `accountId`, retrying once on mismatch/failure so
///   mid-probe account switches never mix Account B's quotas into Account A.
public struct CodexAppServerProbeResult: Sendable, Equatable {
    public let loggedIn: Bool
    public let email: String?
    public let accountID: String?
    public let accountType: String?
    public let identityKey: String?
    public let quotaSummary: String?
    public let resetCreditsAvailableCount: Int?

    public var hint: String? {
        email ?? accountType
    }

    public init(
        loggedIn: Bool,
        email: String?,
        accountID: String?,
        accountType: String?,
        identityKey: String?,
        quotaSummary: String? = nil,
        resetCreditsAvailableCount: Int? = nil
    ) {
        self.loggedIn = loggedIn
        self.email = email
        self.accountID = accountID
        self.accountType = accountType
        self.identityKey = identityKey
        self.quotaSummary = quotaSummary
        self.resetCreditsAvailableCount = resetCreditsAvailableCount
    }
}

public enum CodexAppServerProbe {
    /// Reads non-secret identity metadata from `<configRoot>/auth.json` if present.
    /// Produces the same canonical identity key (`openai:<accountId>:<email>`) as
    /// `probe(...)` whenever `email` is present in the JWT claims.
    public static func readAuthJSONIdentity(configRoot: String) -> CodexAppServerProbeResult? {
        let authURL = URL(fileURLWithPath: configRoot).appendingPathComponent("auth.json")
        guard
            let data = try? Data(contentsOf: authURL),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tokens = root["tokens"] as? [String: Any],
            let accountID = tokens["account_id"] as? String, !accountID.isEmpty,
            let idToken = tokens["id_token"] as? String else {
            return nil
        }
        let parts = idToken.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard
            let bytes = Data(base64Encoded: payload),
            let claims = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            return nil
        }
        let rawEmail = (claims["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = (rawEmail?.isEmpty == false) ? rawEmail : nil
        let authMeta = claims["https://api.openai.com/auth"] as? [String: Any]
        let userID = (authMeta?["chatgpt_user_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let identitySubject = email?.lowercased() ?? ((userID?.isEmpty == false) ? userID : nil)
        let identityKey = identitySubject.map { "openai:\(accountID):\($0)" } ?? "openai:\(accountID):"
        return CodexAppServerProbeResult(
            loggedIn: true,
            email: email,
            accountID: accountID,
            accountType: "chatgpt",
            identityKey: identityKey
        )
    }

    /// Probes `codex app-server --stdio` sequentially while keeping stdin open.
    public static func probe(
        command: String,
        environment: [String: String],
        includeQuotas: Bool,
        hasFileIdentity: Bool = false,
        clientName: String = "ctrlx",
        timeout: TimeInterval = 30
    ) -> CodexAppServerProbeResult? {
        let process = Process()
        if command.hasPrefix("/") {
            process.executableURL = URL(fileURLWithPath: command)
            process.arguments = ["app-server", "--stdio"]
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [command, "app-server", "--stdio"]
        }
        process.environment = environment
        let inPipe = Pipe()
        let outPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }
        defer {
            try? inPipe.fileHandleForWriting.close()
            if process.isRunning {
                kill(process.processIdentifier, SIGTERM)
                let stopDeadline = Date().addingTimeInterval(0.25)
                while process.isRunning && Date() < stopDeadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            process.waitUntilExit()
            try? outPipe.fileHandleForReading.close()
        }

        let session = RPCSession(
            writeHandle: inPipe.fileHandleForWriting,
            readFD: outPipe.fileHandleForReading.fileDescriptor,
            process: process
        )
        let deadline = Date().addingTimeInterval(timeout)

        // Step 1: initialize (wait for reply BEFORE sending subsequent RPCs,
        // keeping stdin open throughout).
        let initID = session.nextID()
        let initPayload = #"{"id":\#(initID),"method":"initialize","params":{"clientInfo":{"name":"\#(clientName)","version":"1"}}}"#
        guard session.send(initPayload) else { return nil }
        guard case .result = session.readResponse(id: initID, deadline: deadline) else {
            return nil
        }

        // Step 2: initialized notification.
        guard session.send(#"{"method":"initialized"}"#) else { return nil }

        // Step 3: account/read -> (for ChatGPT) account/rateLimits/read ->
        // post-check account/read in keyring mode, with 1 retry on mismatch/failure.
        let maxAttempts = 2
        for attempt in 0..<maxAttempts {
            guard Date() < deadline else { return nil }
            guard let beforeRead = readAccount(session: session, deadline: deadline) else {
                return nil
            }
            guard let beforeAccount = beforeRead else {
                // Explicitly signed out (`"account": null`).
                return CodexAppServerProbeResult(
                    loggedIn: false,
                    email: nil,
                    accountID: nil,
                    accountType: nil,
                    identityKey: nil
                )
            }

            let accountType = beforeAccount["type"] as? String
            let rawEmail = (beforeAccount["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let email = (rawEmail?.isEmpty == false) ? rawEmail : nil

            if accountType != "chatgpt" {
                let key = email.map { "openai::\($0.lowercased())" }
                return CodexAppServerProbeResult(
                    loggedIn: true,
                    email: email,
                    accountID: nil,
                    accountType: accountType,
                    identityKey: key
                )
            }

            // Always request rateLimits/read for ChatGPT accounts so `accountId`
            // (workspace ID) is consistent across add, refresh, default check,
            // and GUI login. Use a bounded wait when quotas are not strictly
            // required so minimal stubs don't hang for the full 30s timeout.
            let limitsID = session.nextID()
            guard session.send(#"{"id":\#(limitsID),"method":"account/rateLimits/read","params":{}}"#) else {
                return nil
            }
            let limitsDeadline = includeQuotas ? deadline : min(deadline, Date().addingTimeInterval(5.0))
            let limitsResponse = session.readResponse(id: limitsID, deadline: limitsDeadline)

            switch limitsResponse {
            case let .result(limitsResult):
                if !hasFileIdentity {
                    // Keyring mode: MUST verify post-limits account/read succeeds
                    // and matches the pre-limits account before trusting limits or accountId.
                    guard
                        let afterRead = readAccount(session: session, deadline: deadline),
                        let afterAccount = afterRead,
                        accountsMatch(beforeAccount, afterAccount) else {
                        if attempt + 1 < maxAttempts {
                            continue
                        }
                        // Post-check failed or account switched mid-probe: never
                        // return potentially mixed quotas or workspace IDs.
                        return nil
                    }
                }
                let rawAccountID = (limitsResult["accountId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let accountID = (rawAccountID?.isEmpty == false) ? rawAccountID : nil
                let identityKey = buildIdentityKey(accountID: accountID, email: email)
                let formatted: (summary: String?, resetCredits: Int?) = includeQuotas ? formatQuotas(from: limitsResult) : (nil, nil)
                return CodexAppServerProbeResult(
                    loggedIn: true,
                    email: email,
                    accountID: accountID,
                    accountType: accountType,
                    identityKey: identityKey,
                    quotaSummary: formatted.summary,
                    resetCreditsAvailableCount: formatted.resetCredits
                )

            case .rpcError,
                 .timeout,
                 .eof:
                // Rate limits unavailable; when not requesting quotas we can
                // still return the verified account/read identity without accountId.
                let identityKey = buildIdentityKey(accountID: nil, email: email)
                return CodexAppServerProbeResult(
                    loggedIn: true,
                    email: email,
                    accountID: nil,
                    accountType: accountType,
                    identityKey: identityKey,
                    quotaSummary: nil,
                    resetCreditsAvailableCount: nil
                )
            }
        }
        return nil
    }

    private enum RPCResponse {
        case result([String: Any])
        case rpcError(code: Int?, message: String?)
        case timeout
        case eof
    }

    private final class RPCSession {
        private let writeHandle: FileHandle
        private let readFD: Int32
        private let process: Process
        private var buffer = Data()
        private var currentID = 0

        init(writeHandle: FileHandle, readFD: Int32, process: Process) {
            self.writeHandle = writeHandle
            self.readFD = readFD
            self.process = process
        }

        func nextID() -> Int {
            currentID += 1
            return currentID
        }

        func send(_ line: String) -> Bool {
            do {
                try writeHandle.write(contentsOf: Data((line + "\n").utf8))
                return true
            } catch {
                return false
            }
        }

        func readResponse(id targetID: Int, deadline: Date) -> RPCResponse {
            if let buffered = popMatchingResponse(id: targetID) {
                return buffered
            }
            while Date() < deadline {
                var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { break }
                let waitMs = max(20, Int32(min(0.25, remaining) * 1000))
                let ready = poll(&pfd, 1, waitMs)
                if ready > 0 {
                    var chunk = [UInt8](repeating: 0, count: 4096)
                    let count = Darwin.read(readFD, &chunk, chunk.count)
                    if count <= 0 {
                        return popMatchingResponse(id: targetID) ?? .eof
                    }
                    buffer.append(contentsOf: chunk[0..<count])
                    if let matched = popMatchingResponse(id: targetID) {
                        return matched
                    }
                } else if ready == 0 {
                    if !process.isRunning {
                        // Drain any final bytes still buffered in pipe before reporting EOF.
                        var checkPfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                        if poll(&checkPfd, 1, 0) > 0 {
                            continue
                        }
                        return popMatchingResponse(id: targetID) ?? .eof
                    }
                } else if errno != EINTR {
                    return .eof
                }
            }
            return .timeout
        }

        private func popMatchingResponse(id targetID: Int) -> RPCResponse? {
            while let newline = buffer.firstIndex(of: 10) {
                let lineData = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                guard
                    let msg = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                    let id = msg["id"] as? Int,
                    id == targetID else {
                    continue
                }
                if let errorObj = msg["error"] as? [String: Any] {
                    return .rpcError(code: errorObj["code"] as? Int, message: errorObj["message"] as? String)
                }
                if let result = msg["result"] as? [String: Any] {
                    return .result(result)
                }
                return .result([:])
            }
            return nil
        }
    }

    /// Returns `.some(accountDict)` when logged in, `.some(nil)` when explicitly
    /// signed out (`account: null`), or `nil` when the RPC failed/timed out.
    private static func readAccount(session: RPCSession, deadline: Date) -> [String: Any]?? {
        for retry in 0..<2 {
            let id = session.nextID()
            guard session.send(#"{"id":\#(id),"method":"account/read","params":{"refreshToken":false}}"#) else {
                return nil
            }
            switch session.readResponse(id: id, deadline: deadline) {
            case let .result(result):
                if let acct = result["account"] as? [String: Any] {
                    return .some(acct)
                }
                return .some(nil)
            case let .rpcError(code, message):
                if retry == 0, code == -32603, message?.localizedCaseInsensitiveContains("workspace routing discovery") == true {
                    Thread.sleep(forTimeInterval: 0.25)
                    continue
                }
                return nil
            case .timeout,
                 .eof:
                return nil
            }
        }
        return nil
    }

    private static func accountsMatch(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
        let lType = (lhs["type"] as? String) ?? ""
        let rType = (rhs["type"] as? String) ?? ""
        guard lType == rType else { return false }
        let lEmail = (lhs["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let rEmail = (rhs["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let lPlan = (lhs["planType"] as? String)?.lowercased() ?? ""
        let rPlan = (rhs["planType"] as? String)?.lowercased() ?? ""
        return lEmail == rEmail && lPlan == rPlan
    }

    private static func buildIdentityKey(accountID: String?, email: String?) -> String? {
        if let email, !email.isEmpty {
            return "openai:\(accountID ?? ""):\(email.lowercased())"
        }
        if let accountID, !accountID.isEmpty {
            return "openai:\(accountID):"
        }
        return nil
    }

    private static func formatQuotas(from limitsResult: [String: Any]) -> (summary: String?, resetCredits: Int?) {
        var resetCreditsCount: Int?
        if let resetObj = limitsResult["rateLimitResetCredits"] as? [String: Any],
           let count = resetObj["availableCount"] as? Int {
            resetCreditsCount = count
        }
        var buckets: [[String: Any]] = []
        if let byID = limitsResult["rateLimitsByLimitId"] as? [String: [String: Any]] {
            buckets = byID.keys.sorted().compactMap { byID[$0] }
        } else if let single = limitsResult["rateLimits"] as? [String: Any] {
            buckets = [single]
        }
        var remainingValues: [(percent: Int, mins: Int?)] = []
        var reached = false
        for bucket in buckets {
            if let reachedType = bucket["rateLimitReachedType"] as? String, !reachedType.isEmpty {
                reached = true
            }
            for key in ["primary", "secondary"] {
                if let win = bucket[key] as? [String: Any],
                   let used = win["usedPercent"] as? Double,
                   used.isFinite, used >= 0 {
                    let rem = Int(max(0, 100 - used).rounded())
                    remainingValues.append((rem, win["windowDurationMins"] as? Int))
                }
            }
        }
        var quotaSummary: String?
        if reached {
            quotaSummary = "limit reached"
        } else if let tightest = remainingValues.min(by: { $0.percent < $1.percent }) {
            let label: String = if let mins = tightest.mins, mins > 0 {
                if mins % 1_440 == 0 { "\(mins / 1_440)d" } else if mins % 60 == 0 { "\(mins / 60)h" } else { "\(mins)m" }
            } else {
                "quota"
            }
            quotaSummary = "\(tightest.percent)% left (\(label))"
        }
        if let resetCreditsCount {
            let suffix = "reset credits: \(resetCreditsCount)"
            quotaSummary = quotaSummary.map { "\($0), \(suffix)" } ?? suffix
        }
        return (quotaSummary, resetCreditsCount)
    }
}
