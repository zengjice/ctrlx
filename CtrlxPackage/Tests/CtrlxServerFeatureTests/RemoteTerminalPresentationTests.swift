import AppKit
import ConcurrencyExtras
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import DependenciesTestSupport
import Observation
import SwiftUI
import Testing
import Vapor
@testable import CtrlxServerFeature

@MainActor
final private class PresentationTestWindow: NSWindow {
    var keyForTesting = false
    override var isKeyWindow: Bool {
        keyForTesting
    }
}

@MainActor
@Observable
final private class ChatToggleHarnessState {
    var chatEnabled = false
}

@MainActor @Suite(.serialized)
struct RemoteTerminalPresentationTests {
    @Test("Chat toggles cannot expose or focus an uninitialized remote terminal")
    func bootstrapStaysHidden() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
        } operation: {
            _ = NSApplication.shared
            let encryption = try await E2EEService()
            let connection = ViewerConnection(pairedDevice: .init(
                id: "isolated", hostName: "Test", username: "test",
                partnerPublicKey: encryption.publicKey.base64EncodedString(), partnerPublicKeyId: encryption.keyId
            ), e2eeService: encryption)
            let settings = AppSettings()
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 800, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            @MainActor
            func root(visible: Bool) -> some SwiftUI.View {
                RemoteTerminalContainerView(paneId: "%1", hostName: "Test", connection: connection, settings: settings, showStatusBar: false)
                    .environment(\.agentChatTerminalVisible, visible)
            }
            let host = NSHostingView(rootView: root(visible: true))
            window.contentView = host
            defer { window.contentView = nil
                window.close()
            }
            for visible in [true, false, true, false, true] {
                host.rootView = root(visible: visible)
                host.layoutSubtreeIfNeeded()
                await Task.megaYield()
                let terminal = try #require(findTerminal(in: host))
                #expect(terminal.isHidden)
                #expect(window.firstResponder !== terminal.terminalView)
            }
        }
    }

    @Test("Enabling Chat defers hiding a focused local terminal out of updateNSView and cancels stale hides")
    func localTerminalHideDefersResponderOutOfUpdateNSView() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ClipboardClient.self].getString = { "pasted-secret" }
            $0[ClipboardClient.self].getImage = { nil }
            $0[ClipboardClient.self].hasDataTypes = { _ in false }
            $0[ClipboardClient.self].getData = { _ in nil }
            $0[ProcessRunner.self].run = { _, _, _, _ in
                ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("isolated test".utf8))
            }
            $0.continuousClock = ContinuousClock()
        } operation: {
            _ = NSApplication.shared
            let settings = AppSettings()
            let tmux = TmuxService()
            let paneStreamManager = PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager())
            let editorSessionManager = EditorSessionManager()
            let state = ChatToggleHarnessState()
            let pane = PaneState(paneId: "%91", sessionName: "local-test", tmuxWindowId: "@1")

            struct Harness: SwiftUI.View {
                let state: ChatToggleHarnessState
                let pane: PaneState
                let settings: AppSettings
                let tmux: TmuxService
                let paneStreamManager: PaneStreamManager
                let editorSessionManager: EditorSessionManager
                @State private var mode = 1

                var body: some SwiftUI.View {
                    NavigationSplitView {
                        VStack {
                            Button("Room A") { }
                            Button("Room B") { }
                        }
                    } detail: {
                        VStack(spacing: 0) {
                            if state.chatEnabled {
                                Picker("Mode", selection: $mode) {
                                    Text("Terminal").tag(0)
                                    Text("Chat").tag(1)
                                }
                                .pickerStyle(.segmented)
                            }
                            ZStack {
                                TerminalContainerView(
                                    paneState: pane,
                                    autoFocus: true,
                                    onStateChange: nil,
                                    onTitleChange: nil
                                )
                                .environment(\.agentChatTerminalVisible, !state.chatEnabled)
                                .opacity(state.chatEnabled ? 0 : 1)
                                .allowsHitTesting(!state.chatEnabled)
                                if state.chatEnabled {
                                    VStack {
                                        Button("Send") { }
                                    }
                                }
                            }
                            if !state.chatEnabled {
                                Button("Status") { }
                            }
                        }
                    }
                    .environment(settings)
                    .environment(tmux)
                    .environment(paneStreamManager)
                    .environment(editorSessionManager)
                }
            }

            let window = PresentationTestWindow(
                contentRect: .init(x: -10_000, y: -10_000, width: 900, height: 600),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: Harness(
                state: state,
                pane: pane,
                settings: settings,
                tmux: tmux,
                paneStreamManager: paneStreamManager,
                editorSessionManager: editorSessionManager
            ))
            window.contentView = host
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            host.layoutSubtreeIfNeeded()
            try await wait { self.findTerminal(in: host)?.window === window }
            let terminal = try #require(findTerminal(in: host))
            #expect(!terminal.isHidden)
            #expect(!terminal.isTerminalHidden)
            #expect(window.makeFirstResponder(terminal.terminalView))
            #expect(window.firstResponder === terminal.terminalView)

            var receivedInput: [TmuxKey] = []
            var receivedRawInput: [Data] = []
            terminal.onInput = { receivedInput.append(contentsOf: $0) }
            terminal.onRawInput = { receivedRawInput.append($0) }

            // Simulate toggling Settings while main window is non-key but still
            // holds terminalView as firstResponder.
            state.chatEnabled = true
            host.layoutSubtreeIfNeeded()

            // Immediately after updateNSView: logically hidden (blocks key input & paste),
            // while NSView.isHidden is deferred out of the AttributeGraph pass.
            #expect(terminal.isTerminalHidden)
            #expect(terminal.isEffectivelyHidden)
            #expect(!terminal.isHidden)
            let keyEvent = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "a",
                charactersIgnoringModifiers: "a",
                isARepeat: false,
                keyCode: 0
            ))
            let pasteEvent = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "v",
                charactersIgnoringModifiers: "v",
                isARepeat: false,
                keyCode: 9
            ))
            #expect(!terminal.interceptTerminalKeyDown(keyEvent))
            terminal.terminalView.keyDown(with: keyEvent)
            #expect(!terminal.performKeyEquivalent(with: pasteEvent))
            terminal.terminalView.paste(NSNull())
            #expect(receivedInput.isEmpty)
            #expect(receivedRawInput.isEmpty)

            try await wait { terminal.isHidden && window.firstResponder !== terminal.terminalView }

            // Returning to Terminal makes the view visible, restores focus on key windows,
            // and resumes normal keyboard and Cmd+V paste delivery.
            window.keyForTesting = true
            state.chatEnabled = false
            host.layoutSubtreeIfNeeded()
            #expect(!terminal.isTerminalHidden)
            #expect(!terminal.isHidden)
            try await wait { window.firstResponder === terminal.terminalView }

            terminal.terminalView.keyDown(with: keyEvent)
            #expect(terminal.performKeyEquivalent(with: pasteEvent))
            #expect(receivedInput == [.text("a"), .text("pasted-secret")])

            // Rapid true -> false -> true before yielding must cancel the stale deferred hide.
            state.chatEnabled = true
            host.layoutSubtreeIfNeeded()
            #expect(terminal.isTerminalHidden)
            state.chatEnabled = false
            host.layoutSubtreeIfNeeded()
            #expect(!terminal.isTerminalHidden)
            await Task.megaYield()
            try await Task.sleep(for: .milliseconds(30))
            #expect(!terminal.isHidden)
            #expect(!terminal.isTerminalHidden)
            #expect(window.firstResponder === terminal.terminalView)
        }
    }

    @Test("Streaming remote terminal defers hide on Chat toggle and Host disconnect while focused")
    func streamingRemoteTerminalHideAndDisconnectDeferOutOfUpdateNSView() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[RelayCredentials.self] = .inMemory()
            $0[ClipboardClient.self].getString = { "remote-paste" }
            $0[ClipboardClient.self].getImage = { nil }
            $0[ClipboardClient.self].hasDataTypes = { _ in false }
            $0[ClipboardClient.self].getData = { _ in nil }
            $0.continuousClock = ContinuousClock()
        } operation: {
            _ = NSApplication.shared
            try await TestAppVersionOverride.withVersion("3.1.51") {
                let relay = PhraseTestRelay()
                let app = try await Application.make(.testing)
                app.webSocket("api", "ws") { _, socket in
                    socket.onBinary { socket, bytes in
                        let data = Data(bytes.readableBytesView)
                        Task { await relay.receive(data, from: socket) }
                    }
                    socket.onClose.whenComplete { _ in Task { await relay.closed(socket) } }
                }
                try await app.asyncBoot()
                try await app.server.start(address: .hostname("127.0.0.1", port: 0))

                let hostCrypto = try await E2EEService()
                let viewerCrypto = try await E2EEService()
                let host = ConnectedViewer(
                    pairedViewer: .init(
                        id: "presentation-pair",
                        deviceName: "Viewer",
                        partnerPublicKey: viewerCrypto.publicKey.base64EncodedString(),
                        partnerPublicKeyId: viewerCrypto.keyId
                    ),
                    e2eeService: hostCrypto
                )
                let connection = ViewerConnection(
                    pairedDevice: .init(
                        id: "presentation-pair",
                        hostName: "Host",
                        username: "test",
                        partnerPublicKey: hostCrypto.publicKey.base64EncodedString(),
                        partnerPublicKeyId: hostCrypto.keyId
                    ),
                    e2eeService: viewerCrypto
                )
                let settings = AppSettings()
                let state = ChatToggleHarnessState()
                let scope = WorkspaceIdentityScope(hostID: UUID(), serverID: "presentation-server")
                let pane = PaneState(
                    paneId: "%1",
                    sessionName: "remote-test",
                    tmuxWindowId: "@1",
                    workspaceIdentity: .init(serverID: scope.serverID ?? "", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                )
                host.onSessionStateRequest = {
                    .init(
                        pairId: "presentation-pair",
                        paneStates: ["%1": pane],
                        workspaceIdentity: scope,
                        hasAuthoritativePaneSnapshot: true,
                        supportsWorkspaceInputIdentity: true,
                        supportsTerminalStreamIdentity: true
                    )
                }
                host.onCommand = { [weak host] command in
                    switch command.command {
                    case let .startTerminalStream(spec):
                        await host?.sendTerminalStream(
                            .init(
                                paneId: command.paneId,
                                updateType: .initialState(.init(width: 80, height: 24, content: Data("Ready %1".utf8))),
                                leaseId: spec.leaseId
                            )
                        )
                        return .success(for: command.id)
                    case .stopTerminalStream:
                        return .success(for: command.id)
                    default:
                        return .failure(for: command.id, error: "Unexpected command")
                    }
                }

                struct RemoteHarness: SwiftUI.View {
                    let state: ChatToggleHarnessState
                    let connection: ViewerConnection
                    let settings: AppSettings
                    @State private var mode = 1

                    var body: some SwiftUI.View {
                        NavigationSplitView {
                            VStack {
                                Button("Remote Room") { }
                            }
                        } detail: {
                            VStack(spacing: 0) {
                                if state.chatEnabled {
                                    Picker("Mode", selection: $mode) {
                                        Text("Terminal").tag(0)
                                        Text("Chat").tag(1)
                                    }
                                    .pickerStyle(.segmented)
                                }
                                ZStack {
                                    RemoteTerminalContainerView(
                                        paneId: "%1",
                                        hostName: "Host",
                                        connection: connection,
                                        settings: settings,
                                        showStatusBar: false,
                                        autoFocus: true
                                    )
                                    .environment(\.agentChatTerminalVisible, !state.chatEnabled)
                                    .opacity(state.chatEnabled ? 0 : 1)
                                    .allowsHitTesting(!state.chatEnabled)
                                    if state.chatEnabled {
                                        Button("Chat Action") { }
                                    }
                                }
                            }
                        }
                    }
                }

                let window = PresentationTestWindow(
                    contentRect: .init(x: -10_000, y: -10_000, width: 900, height: 600),
                    styleMask: [.titled, .resizable],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                let hosting = NSHostingView(rootView: RemoteHarness(state: state, connection: connection, settings: settings))
                window.contentView = hosting
                window.orderBack(nil)

                do {
                    let port = try #require(app.http.server.shared.localAddress?.port)
                    let url = try #require(URL(string: "ws://127.0.0.1:\(port)"))
                    await host.connect(
                        serverURL: url,
                        deviceId: "host",
                        deviceName: "Host",
                        username: "test",
                        publicKey: hostCrypto.publicKey.base64EncodedString(),
                        publicKeyId: hostCrypto.keyId
                    )
                    await connection.connect(
                        serverURL: url,
                        deviceId: "viewer",
                        deviceName: "Viewer",
                        publicKey: viewerCrypto.publicKey.base64EncodedString(),
                        publicKeyId: viewerCrypto.keyId
                    )
                    try await wait { connection.isHostConnected }
                    hosting.layoutSubtreeIfNeeded()
                    try await wait { self.findTerminal(in: hosting)?.isHidden == false }
                    let terminal = try #require(findTerminal(in: hosting))
                    #expect(window.makeFirstResponder(terminal.terminalView))
                    #expect(window.firstResponder === terminal.terminalView)

                    var remoteInputs: [TmuxKey] = []
                    let previousOnInput = terminal.onInput
                    terminal.onInput = { keys in
                        remoteInputs.append(contentsOf: keys)
                        previousOnInput?(keys)
                    }

                    // 1. Toggle Chat on while remote terminal is streaming and holds firstResponder.
                    state.chatEnabled = true
                    hosting.layoutSubtreeIfNeeded()
                    #expect(terminal.isTerminalHidden)
                    #expect(terminal.isEffectivelyHidden)
                    #expect(!terminal.isHidden)
                    let keyEvent = try #require(NSEvent.keyEvent(
                        with: .keyDown,
                        location: .zero,
                        modifierFlags: [],
                        timestamp: 0,
                        windowNumber: window.windowNumber,
                        context: nil,
                        characters: "b",
                        charactersIgnoringModifiers: "b",
                        isARepeat: false,
                        keyCode: 11
                    ))
                    let pasteEvent = try #require(NSEvent.keyEvent(
                        with: .keyDown,
                        location: .zero,
                        modifierFlags: [.command],
                        timestamp: 0,
                        windowNumber: window.windowNumber,
                        context: nil,
                        characters: "v",
                        charactersIgnoringModifiers: "v",
                        isARepeat: false,
                        keyCode: 9
                    ))
                    terminal.terminalView.keyDown(with: keyEvent)
                    #expect(!terminal.performKeyEquivalent(with: pasteEvent))
                    terminal.terminalView.paste(NSNull())
                    #expect(remoteInputs.isEmpty)
                    try await wait { terminal.isHidden && window.firstResponder !== terminal.terminalView }

                    // 2. Toggle Chat off and verify visibility, focus restore, and normal input resume.
                    window.keyForTesting = true
                    state.chatEnabled = false
                    hosting.layoutSubtreeIfNeeded()
                    #expect(!terminal.isTerminalHidden)
                    #expect(!terminal.isHidden)
                    try await wait { window.firstResponder === terminal.terminalView }

                    terminal.terminalView.keyDown(with: keyEvent)
                    #expect(terminal.performKeyEquivalent(with: pasteEvent))
                    #expect(remoteInputs == [.text("b"), .text("remote-paste")])

                    // 3. Disconnect Host while focused (synchronizeStream -> prepareForReconnect in updateNSView).
                    await host.disconnect()
                    try await wait { !connection.isHostConnected }
                    hosting.layoutSubtreeIfNeeded()
                    #expect(terminal.isTerminalHidden)
                    try await wait { terminal.isHidden && window.firstResponder !== terminal.terminalView }

                    hosting.rootView = RemoteHarness(state: state, connection: connection, settings: settings)
                    window.contentView = nil
                    window.close()
                    await connection.disconnect()
                    await app.server.shutdown()
                    try await app.asyncShutdown()
                } catch {
                    window.contentView = nil
                    window.close()
                    await connection.disconnect()
                    await host.disconnect()
                    await app.server.shutdown()
                    try await app.asyncShutdown()
                    throw error
                }
            }
        }
    }

    private func wait(_ condition: @MainActor () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("Timed out waiting for terminal presentation state")
    }

    private func findTerminal(in view: NSView) -> InteractiveTerminalView? {
        if let terminal = view as? InteractiveTerminalView {
            return terminal
        }
        return view.subviews.lazy.compactMap { findTerminal(in: $0) }.first
    }
}
