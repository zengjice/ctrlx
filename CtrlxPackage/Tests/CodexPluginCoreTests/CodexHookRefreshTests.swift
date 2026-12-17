import CtrlxNetworking
import CtrlxPluginProtocol
import Testing
@testable import CodexPluginCore

struct CodexHookRefreshTests {
    @Test("Refresh recognizes the dedicated hook plugin and the legacy source, never another marketplace", arguments: ["ctrlx-hooks@ctrlx", "ctrlx@ctrlx", "ctrlx-hooks@other", "other@other"])
    func refreshSources(_ source: String) {
        let lines = ["UserPromptSubmit hooks", "Turn hooks on or off. Your changes are saved automatically.", "› [x] 1 Hook", "Event UserPromptSubmit", "Source Plugin - \(source)", "Command /fixture/hook.py", "Mode Sync", "Trust Trusted", "space/enter toggle · esc back"]
        #expect(CodexPluginCore().hookTrustAllows(.toggle, lines: lines) == ["ctrlx-hooks@ctrlx", "ctrlx@ctrlx"].contains(source))
    }

    @Test("Refresh preserves disabled and foreign hooks and confirms persistence", arguments: [140, 60, 48])
    func refresh(width: Int) async throws {
        let replay = RefreshReplay(width: width)
        let result = try await CodexPluginCore().trustHooks(terminal: await replay.terminal, refreshIfTrusted: true)
        #expect(result == .alreadyTrusted)
        #expect(await replay.enabled == [true, false, true])
        #expect(await replay.persisted == [true, false, true])
        #expect(await replay.toggled == [2, 2])
        #expect(await replay.opens == 3)
        #expect(await replay.page == .composer)
    }

    @Test("A trusted bridge upgrade is reidentified after disabling or restoring it", arguments: [2, 3], [false, true])
    func upgrade(reloadAt: Int, quoted: Bool) async throws {
        let replay = RefreshReplay(reloadAt: reloadAt, quoted: quoted)
        #expect(try await CodexPluginCore().trustHooks(terminal: await replay.terminal, refreshIfTrusted: true) == .alreadyTrusted)
        #expect(await replay.persisted == [true, false, true])
        #expect(await replay.toggled == [2, 2])
        #expect(await replay.page == .composer)
    }

    @Test("Native command wrapping survives upgrades and error restoration", arguments: [60, 80, 100, 240], [RefreshReplay.Failure.none, .afterOff, .restoreOnce])
    fileprivate func wrappedUpgrade(width: Int, failure: RefreshReplay.Failure) async throws {
        let replay = RefreshReplay(failure: failure, reloadAt: 2, capturedCommand: RefreshReplay.hostCommands[width])
        do {
            #expect(try await CodexPluginCore().trustHooks(terminal: await replay.terminal, refreshIfTrusted: true) == .alreadyTrusted)
            #expect(failure == .none)
        } catch let error as AgentHookTrustError {
            #expect(failure != .none)
            #expect(!error.preservePanel)
        }
        #expect(await replay.persisted == [true, false, true])
        #expect(await replay.toggled == [2, 2])
        #expect(await replay.page == (failure == .none ? .composer : .root))
    }

    @Test("Unchanged native wrapped commands retain their enabled state", arguments: [60, 80, 100, 240])
    func wrappedUnchanged(width: Int) async throws {
        let replay = RefreshReplay(capturedCommand: RefreshReplay.hostCommands[width])
        #expect(try await CodexPluginCore().trustHooks(terminal: await replay.terminal, refreshIfTrusted: true) == .alreadyTrusted)
        #expect(await replay.persisted == [true, false, true])
        #expect(await replay.toggled == [2, 2])
    }

    @Test("Incomplete or unsupported commands are rejected before disabling", arguments: [
        ["  Command   \"/private/tmp/cx-hook-review-", "            30odce1k/codex/plugins/cache/", "            ctrlx/ctrlx-hooks/1.1.0/scripts/…"],
        ["Command /fixture/hook..."],
        ["Command \"/fixture/hook.py"],
        ["Command \"/fixture/hook.py\" && /usr/bin/true"],
        ["Command \"/fixture/", "invalid padding/hook.py\""],
        ["Command \"/fixture/    ", "                    ", "        hook.py\"  "],
    ])
    func incompleteCommand(command: [String]) async throws {
        let replay = RefreshReplay(capturedCommand: command)
        await #expect(throws: AgentHookTrustError.self) {
            _ = try await CodexPluginCore().trustHooks(terminal: await replay.terminal, refreshIfTrusted: true)
        }
        #expect(await replay.persisted == [true, false, true])
        #expect(await replay.toggled.isEmpty)
    }

    @Test("Wrapped paths retain literal spaces and require saved restoration")
    func wrappedSpacesAndPersistence() async throws {
        let command = ["  Command   \"/fixture/with  spaces/plugins/cache/ctrlx/      ", "            ctrlx-hooks/1.1.0/scripts/hook.py\"       "]
        let replay = RefreshReplay(reloadAt: 2, capturedCommand: command)
        #expect(try await CodexPluginCore().trustHooks(terminal: await replay.terminal, refreshIfTrusted: true) == .alreadyTrusted)
        #expect(await replay.persisted == [true, false, true])
        let failed = RefreshReplay(failure: .persistOn, reloadAt: 2, capturedCommand: RefreshReplay.hostCommands[60])
        do {
            _ = try await CodexPluginCore().trustHooks(terminal: await failed.terminal, refreshIfTrusted: true)
            Issue.record("Unpersisted wrapped restoration must fail")
        } catch let error as AgentHookTrustError {
            #expect(error.preservePanel)
        }
        #expect(await failed.persisted == [true, false, false])
    }

    @Test("Recovery reidentifies the upgraded bridge and confirms the saved enabled state", arguments: [RefreshReplay.Failure.afterOff, .restoreOnce, .persistOn])
    fileprivate func upgradedRecovery(failure: RefreshReplay.Failure) async throws {
        let replay = RefreshReplay(failure: failure, reloadAt: 2, quoted: true)
        do {
            _ = try await CodexPluginCore().trustHooks(terminal: await replay.terminal, refreshIfTrusted: true)
            Issue.record("Injected failure must not be reported as a successful refresh")
        } catch let error as AgentHookTrustError {
            #expect(error.preservePanel == (failure == .persistOn))
        }
        #expect(await replay.persisted == [true, false, failure != .persistOn])
        #expect(await replay.toggled.allSatisfy { $0 == 2 })
        #expect(await replay.page == (failure == .persistOn ? .details : .root))
    }

    @Test("Reload cannot adopt another source, cache, script, command, downgrade or untrusted hook", arguments: [RefreshReplay.Reload.foreignSource, .differentRoot, .differentScript, .shellSuffix, .downgrade, .untrusted, .pathSpaces])
    fileprivate func rejectsUnverifiedReload(change: RefreshReplay.Reload) async throws {
        let replay = RefreshReplay(reloadAt: 2, change: change, quoted: change == .pathSpaces)
        do {
            _ = try await CodexPluginCore().trustHooks(terminal: await replay.terminal, refreshIfTrusted: true)
            Issue.record("Unverified hook must not be adopted")
        } catch let error as AgentHookTrustError {
            #expect(error.preservePanel)
        }
        #expect(await replay.persisted == [true, false, false])
        #expect(await replay.toggled == [2])
    }

    @Test("Restoration is attempted after an ambiguous off or a failed on", arguments: [RefreshReplay.Failure.afterOff, .restoreOnce])
    fileprivate func restoresAfterFailure(failure: RefreshReplay.Failure) async throws {
        let replay = RefreshReplay(failure: failure)
        do {
            _ = try await CodexPluginCore().trustHooks(terminal: await replay.terminal, refreshIfTrusted: true)
            Issue.record("Injected failure must not be reported as success")
        } catch let error as AgentHookTrustError {
            #expect(!error.preservePanel)
        }
        #expect(await replay.persisted == [true, false, true])
        #expect(await replay.toggled == [2, 2])
    }

    @Test("Human takeover never receives recovery keystrokes")
    func takeover() async throws {
        let replay = RefreshReplay(failure: .takeover)
        do {
            _ = try await CodexPluginCore().trustHooks(terminal: await replay.terminal, refreshIfTrusted: true)
            Issue.record("Takeover must fail")
        } catch let error as AgentHookTrustError {
            #expect(error.preservePanel)
            #expect(error.message.contains("turn it back on"))
        }
        #expect(await replay.toggled == [2])
        #expect(await replay.actionsAfterTakeover == 0)
    }

    @Test("Optimistic enablement cannot report successful restoration")
    func failedPersistence() async throws {
        let replay = RefreshReplay(failure: .persistOn)
        do {
            _ = try await CodexPluginCore().trustHooks(terminal: await replay.terminal, refreshIfTrusted: true)
            Issue.record("Unpersisted enablement must fail")
        } catch let error as AgentHookTrustError {
            #expect(error.preservePanel)
        }
        #expect(await replay.persisted == [true, false, false])
    }

    @Test("An unsaved disable cannot report a successful refresh")
    func failedDisablePersistence() async throws {
        let replay = RefreshReplay(failure: .persistOff)
        do {
            _ = try await CodexPluginCore().trustHooks(terminal: await replay.terminal, refreshIfTrusted: true)
            Issue.record("Unpersisted disablement must fail")
        } catch let error as AgentHookTrustError {
            #expect(!error.preservePanel)
            #expect(error.message.contains("temporary hook setting"))
        }
        #expect(await replay.persisted == [true, false, true])
        #expect(await replay.toggled == [2])
    }

    @Test("Missing enabled CtrlX hooks cannot enable disabled or foreign hooks", arguments: [false, true])
    func noEligibleHook(foreign: Bool) async throws {
        let replay = RefreshReplay(noEligible: true, foreign: foreign)
        await #expect(throws: AgentHookTrustError.self) {
            _ = try await CodexPluginCore().trustHooks(terminal: await replay.terminal, refreshIfTrusted: true)
        }
        #expect(await replay.toggled.isEmpty)
        #expect(await replay.persisted == (foreign ? [true, false, true] : [true, false, false]))
    }

    @Test("Legacy approval-only clients never toggle an already trusted hook")
    func legacy() async throws {
        let replay = RefreshReplay()
        #expect(try await CodexPluginCore().trustHooks(terminal: await replay.terminal, refreshIfTrusted: false) == .alreadyTrusted)
        #expect(await replay.toggled.isEmpty)
    }
}

private actor RefreshReplay {
    /// Command fields from Codex 0.177.4 private native captures, including
    /// its value-column padding and the 48-column truncation case above.
    static let nativeCommands: [Int: [String]] = [
        240: ["  Command   \"/private/tmp/cx-hook-review-30odce1k/codex/plugins/cache/ctrlx/ctrlx-hooks/1.1.0/scripts/hook.py\""],
        100: ["  Command   \"/private/tmp/cx-hook-review-30odce1k/codex/plugins/cache/ctrlx/ctrlx-hooks/1.1.0/", "            scripts/hook.py\""],
        80: ["  Command   \"/private/tmp/cx-hook-review-30odce1k/codex/plugins/cache/ctrlx/", "            ctrlx-hooks/1.1.0/scripts/hook.py\""],
        60: ["  Command   \"/private/tmp/cx-hook-review-30odce1k/codex/", "            plugins/cache/ctrlx/ctrlx-hooks/1.1.0/scripts/", "            hook.py\""],
    ]
    /// Actual Host capture (-p -e -N) after plainLines ANSI removal.
    static let hostCommands: [Int: [String]] = [
        240: ["  Command   \"/private/tmp/cx-hook-review-huttgff7/codex/plugins/cache/ctrlx/ctrlx-hooks/1.1.0/scripts/hook.py\"          "],
        100: ["  Command   \"/private/tmp/cx-hook-review-huttgff7/codex/plugins/cache/ctrlx/ctrlx-hooks/1.1.0/      ", "            scripts/hook.py\"                      "],
        80: ["  Command   \"/private/tmp/cx-hook-review-huttgff7/codex/plugins/cache/ctrlx/    ", "            ctrlx-hooks/1.1.0/scripts/hook.py\"                                  "],
        60: ["  Command   \"/private/tmp/cx-hook-review-huttgff7/codex/    ", "            plugins/cache/ctrlx/ctrlx-hooks/1.1.0/scripts/  ", "            hook.py\"          "],
    ]

    enum Failure: Sendable { case none, afterOff, restoreOnce, takeover, persistOn, persistOff }
    enum Reload: Sendable { case version, foreignSource, differentRoot, differentScript, shellSuffix, downgrade, untrusted, pathSpaces }
    enum Page { case composer, root, details }
    var page = Page.composer
    var enabled = [true, false, true]
    var persisted = [true, false, true]
    var toggled: [Int] = []
    var opens = 0
    var actionsAfterTakeover = 0
    private var takenOver = false
    private var didFail = false
    private var event = 0
    private var handler = 0
    private let width: Int
    private let failure: Failure
    private let foreign: Bool
    private let reloadAt: Int?
    private let change: Reload
    private let quoted: Bool
    private let capturedCommand: [String]?

    init(width: Int = 140, failure: Failure = .none, noEligible: Bool = false, foreign: Bool = false, reloadAt: Int? = nil, change: Reload = .version, quoted: Bool = false, capturedCommand: [String]? = nil) {
        self.width = width
        self.failure = failure
        self.foreign = foreign
        self.reloadAt = reloadAt
        self.change = change
        self.quoted = quoted
        self.capturedCommand = capturedCommand
        if noEligible && !foreign {
            enabled[2] = false
            persisted[2] = false
        }
    }

    var terminal: AgentHookTrustTerminal {
        .init(read: { try await self.read() }, perform: { try await self.perform($0) })
    }

    func perform(_ action: AgentHookTrustAction) throws {
        if takenOver {
            actionsAfterTakeover += 1
            throw CancellationError()
        }
        switch action {
        case .open:
            opens += 1
            page = .root
            event = 0
            enabled = persisted
        case .close: page = .composer
        case .trustAll: Issue.record("Already trusted hooks must not be reapproved")
        case let .press(key, expected):
            #expect(try read() == expected)
            #expect(CodexPluginCore().hookTrustAllows(key, lines: expected))
            switch key {
            case .next:
                if page == .root {
                    event = min(2, event + 1)
                } else {
                    handler = min(2, handler + 1)
                }
            case .details: page = .details
                handler = 0
            case .back: page = .root
            case .toggle:
                if failure == .restoreOnce, !enabled[handler], !didFail {
                    didFail = true
                    throw AgentHookTrustError("Fixture: restore key was not sent")
                }
                enabled[handler].toggle()
                toggled.append(handler)
                if !(failure == .persistOn && enabled[handler]) && !(failure == .persistOff && !enabled[handler]) {
                    persisted[handler] = enabled[handler]
                }
                if failure == .afterOff, !didFail {
                    didFail = true
                    throw AgentHookTrustError("Fixture: off outcome was unknown")
                }
                if failure == .takeover {
                    takenOver = true
                }
            }
        }
    }

    func read() throws -> [String] {
        if takenOver {
            throw CancellationError()
        }
        if page == .composer {
            return ["› Ask Codex to do anything"]
        }
        if page == .root {
            let description = width == 48 ? ["Lifecycle hooks from config and enabled", "plugins."] : ["Lifecycle hooks from config and enabled plugins."]
            return ["Hooks"] + description + [width < 80 ? "Event Active/Installed" : "Event Installed Active Description"]
                + ["PreToolUse", "PostToolUse", "UserPromptSubmit"].enumerated().map { ($0.offset == event ? "› " : "  ") + $0.element + " 3 2 Description" }
                + ["enter details · esc close"]
        }
        let reloaded = handler == 2 && reloadAt.map { opens >= $0 } == true
        let source = handler == 0 ? "foreign@foreign" : (foreign || reloaded && change == .foreignSource ? "ctrlx-hooks@other" : "ctrlx-hooks@ctrlx")
        var command = "/fixture/hook-\(handler).sh"
        if handler == 2, reloadAt != nil {
            let root = change == .pathSpaces ? (reloaded ? "/fixture/with spaces" : "/fixture/with  spaces") : (reloaded && change == .differentRoot ? "/other" : "/fixture")
            let version = reloaded ? (change == .downgrade ? "1.0.0" : "1.1.1") : "1.1.0"
            let script = reloaded && change == .differentScript ? "other.py" : "hook.py"
            command = "\(root)/plugins/cache/ctrlx/ctrlx-hooks/\(version)/scripts/\(script)"
            if quoted {
                command = "\"\(command)\""
            }
            if reloaded, change == .shellSuffix {
                command += " && /usr/bin/true"
            }
        }
        let trust = reloaded && change == .untrusted ? "Needs review" : "Trusted"
        let description = width < 80 ? ["Turn hooks on or off. Your changes are", "saved automatically."] : ["Turn hooks on or off. Your changes are saved automatically."]
        let commandRows = handler == 2 ? capturedCommand?.map { $0.replacingOccurrences(of: "/1.1.0/", with: reloaded ? "/1.1.1/" : "/1.1.0/") } : nil
        return ["UserPromptSubmit hooks"] + description
            + enabled.enumerated().map { ($0.offset == handler ? "› " : "  ") + "[\($0.element ? "x" : " ")] \($0.offset + 1) Hook" }
            + ["Event UserPromptSubmit", "Source Plugin - \(source)"]
            + (commandRows ?? ["Command \(command)"])
            + ["Mode Sync", "Trust \(trust)", "space/enter toggle · esc back"]
    }
}
