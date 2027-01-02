#if os(macOS)
    @testable import CtrlxCore
    import AppKit
    import ConcurrencyExtras
    import CtrlxBrowserBridge
    import CtrlxCommon
    import CtrlxEncryption
    import CtrlxNetworking
    import Dependencies
    import Testing
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows
    @testable import CtrlxServerRuntime
    @testable import CtrlxServerFeature

    @Suite("Pane-bound Host browser") @MainActor
    struct PaneBrowserOpeningTests {
        @MainActor
        final class Runtime: NSObject, @preconcurrency CXBrowserRuntime {
            weak var delegate: (any CXBrowserHostDelegate)?
            var requests: [[String: String]] = []
            var navigations: [(String, String)] = []
            var closed: [String] = []
            var failure: String?
            var ready = true
            var initializationFailure: String?
            var shutdowns = 0
            var holdCreation = false
            var pending: [() -> Void] = []

            func start(with delegate: any CXBrowserHostDelegate, profile: String, state: String) throws { }
            func isReady() -> Bool {
                ready
            }

            func startupError() -> String? {
                initializationFailure
            }

            func openManualTab(route: [String: String], url: String, completion: @escaping (String?) -> Void) {
                requests.append(route)
                let finish = {
                    if let failure = self.failure {
                        completion(failure)
                        return
                    }
                    let id = UUID().uuidString
                    self.delegate?.browserTabCreated(id, view: NSView(), route: route, owner: "", parent: nil)
                    self.delegate?.browserTabChanged(id, title: "Page", url: url, loading: false)
                    completion(nil)
                }
                if holdCreation {
                    pending.append(finish)
                } else {
                    finish()
                }
            }

            func navigateTab(_ identifier: String, url: String) {
                navigations.append((identifier, url))
                delegate?.browserTabChanged(identifier, title: "Page", url: url, loading: false)
            }

            func goBack(_ identifier: String) { }
            func goForward(_ identifier: String) { }
            func reloadTab(_ identifier: String) { }
            func showDevTools(_ identifier: String) { }
            func setHumanControl(_ token: String?, forTab identifier: String) -> Bool {
                true
            }

            func requestBrowserTab(_ identifier: String, request: Data, completion: @escaping (Data?, String?) -> Void) {
                completion(nil, "Not configured")
            }

            func closeTab(_ identifier: String) {
                closed.append(identifier)
                delegate?.browserTabClosed(identifier)
            }

            func beginShutdown() {
                shutdowns += 1
            }

            func finishShutdown() -> Bool {
                true
            }
        }

        static func pane(_ id: String = "%1", session: String = "work", index: Int = 1, identity: WorkspacePaneIdentity? = nil) -> PaneInfo {
            PaneInfo(
                paneId: id,
                target: "\(session):\(index).0",
                sessionName: session,
                windowIndex: index,
                paneIndex: 0,
                command: "zsh",
                currentPath: "/tmp",
                width: 80,
                height: 24,
                isActive: true,
                workspaceIdentity: identity
            )
        }

        func fixture() -> (AgentBrowserService, Runtime) {
            let runtime = Runtime()
            let service = AgentBrowserService(runtime: runtime)
            runtime.delegate = service
            service.resolveSourcePane = { session, id in
                guard session == "work", ["%1", "%2"].contains(id) else { throw RemoteBrowserError.message("Missing source") }
                return Self.pane(id)
            }
            return (service, runtime)
        }

        @Test("Independent browser opens load the homepage or explicit URL with the intended address focus", arguments: [
            String?.none, "https://www.google.com/", "http://localhost:3000/page?mode=preview#section",
        ])
        func independentHomepage(location: String?) async throws {
            let (service, runtime) = fixture()
            let session = ResourceRoom(id: UUID(), name: "work", directory: "/tmp")
            let url = location.flatMap { URL(string: $0) }
            let page = try await service.openResourceBrowser(session: session, url: url)
            let expected = location ?? BrowserWebURL.homepage.absoluteString
            #expect(runtime.requests.count == 1)
            #expect(runtime.navigations.map { $0.1 } == [expected])
            #expect(page.url == expected)
            #expect(page.requestsInitialAddressFocus == (location == nil))
            #expect(page.resourceSessionID == session.id)
            #expect(service.descriptor(page).sourcePaneID == nil)
            await service.shutdown()
        }

        @Test("The shared Host resource entry opens a fresh homepage for each no-URL request")
        func resourceEntryHomepage() async throws {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            } operation: {
                let (service, runtime) = fixture()
                let coordinator = AppCoordinator(agentBrowser: service)
                let session = ResourceRoom(id: UUID(), name: "work", directory: "/tmp")
                coordinator.resourceRooms.restore([session])
                coordinator.resourceRooms.retainResources(in: [session.id])
                let locations: [String?] = [nil, "https://example.com/source-link", nil]
                var ids: [UUID] = []
                for location in locations {
                    let response = try await coordinator.handleResourceTab(.init(sessionID: session.id, operation: .open(kind: .browser, location: location)))
                    let browser = try #require(response.browser)
                    #expect(browser.url == (location ?? BrowserWebURL.homepage.absoluteString))
                    #expect(browser.sourcePaneID == nil && browser.resourceSessionID == session.id)
                    ids.append(browser.id)
                }
                #expect(Set(ids).count == 3)
                #expect(runtime.requests.count == 3)
                #expect(runtime.navigations.map { $0.0 } == ids.map(\.uuidString))
                #expect(service.sharedBrowserTabs.first { $0.id == ids[1] }?.url == locations[1])
                await service.shutdown()
            }
        }

        @Test("Resource tab requests propagate sourceRoomID on Files and Browser tabs and child web popups inherit it")
        func resourceTabsPropagateAndInheritSourceRoomID() async throws {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            } operation: {
                let (service, runtime) = fixture()
                let coordinator = AppCoordinator(agentBrowser: service)
                let session = ResourceRoom(id: UUID(), name: "work", directory: "/tmp")
                let roomID = UUID()
                coordinator.resourceRooms.restore([session])
                coordinator.resourceRooms.retainResources(in: [session.id])

                let browserResp = try await coordinator.handleResourceTab(
                    .init(sessionID: session.id, operation: .open(kind: .browser, location: "https://example.com/room"), sourceRoomID: roomID)
                )
                let browser = try #require(browserResp.browser)
                #expect(browser.sourceRoomID == roomID)
                #expect(browser.sourcePaneID == nil)

                // Child popup inherits sourceRoomID from parent Room-attributed browser tab (even without sourceRoom in route)
                var childRoute = try #require(runtime.requests.first)
                childRoute.removeValue(forKey: "sourceRoom")
                let popupUUID = UUID()
                service.browserTabCreated(popupUUID.uuidString, view: NSView(), route: childRoute, owner: "", parent: browser.id.uuidString)
                let popup = try #require(service.sharedBrowserTabs.first(where: { $0.id == popupUUID }))
                #expect(popup.sourceRoomID == roomID)
                #expect(popup.sourcePaneID == nil)

                // Files tab opened from Room preserves sourceRoomID while Folder-opened Files tab keeps nil
                let roomFileResp = try await coordinator.handleResourceTab(
                    .init(sessionID: session.id, operation: .open(kind: .files, location: "/tmp"), sourceRoomID: roomID)
                )
                #expect(roomFileResp.file?.sourceRoomID == roomID)

                let folderFileResp = try await coordinator.handleResourceTab(
                    .init(sessionID: session.id, operation: .open(kind: .files, location: "/tmp"))
                )
                #expect(folderFileResp.file?.sourceRoomID == nil)

                await service.shutdown()
            }
        }

        @Test("A terminal link's new independent page attaches to the source native window")
        func independentLinkFollowsClaimedWindow() async throws {
            let (service, runtime) = fixture()
            let manager = DetachedTerminalWindows()
            let target = try #require(DetachedTerminalTarget(hostID: nil, windowID: "@1"))
            let group = try #require(manager.detach(target, position: nil, session: { _ in "work" }))
            let main = AgentBrowserWorkspace()
            let detached = AgentBrowserWorkspace()
            main.acceptsTab = { manager.browserOwner(hostID: nil, session: "work", id: $0.id, windowID: nil) == nil }
            detached.acceptsTab = { manager.browserOwner(hostID: nil, session: "work", id: $0.id, windowID: nil) == group.id }
            var created: AgentBrowserTabState?
            var selections = 0
            detached.onCreate = { state, _ in created = state }
            detached.onSelect = { _ in selections += 1 }
            service.register(main)
            service.register(detached)
            defer {
                service.unregister(detached)
                service.unregister(main)
            }

            let url = URL(staticString: "https://example.com/source-link")
            let page = try await service.openResourceBrowser(session: .init(id: UUID(), name: "work", directory: "/tmp"), url: url)
            let view = page.view
            var tab = BrowserTab(id: page.id, url: url)
            tab.isAgentBrowser = true
            #expect(manager.claimOpenedBrowser(tab, hostID: nil, session: "work", workspaceID: group.id, resolveSession: { _ in "work" }))
            service.register(detached)

            #expect(created === page && page.workspaceID == detached.id)
            #expect(page.view === view && !page.isClosed)
            #expect(page.url == url.absoluteString && !page.requestsInitialAddressFocus)
            #expect(selections == 0 && runtime.closed.isEmpty)
            #expect(manager.mainTabs.tabs(hostID: nil, session: "work").openBrowserTabs.isEmpty)
            service.browserTabClosed(page.identifier)
        }

        @Test
        func linkPreferencesSurviveRetiredEngineSetting() {
            let preferences = PreferencesService.inMemory()
            preferences.setString("webkit", "newBrowserEngine")
            withDependencies {
                $0[PreferencesService.self] = preferences
                $0[LoginItemService.self] = .previewValue
            } operation: {
                let settings = AppSettings()
                settings.browserLinkBehavior = .alwaysInDefaultBrowser
                settings.setBrowserBehavior(.alwaysInApp, for: "localhost:3000")
                let reloaded = AppSettings()
                #expect(reloaded.browserLinkBehavior == .alwaysInDefaultBrowser)
                #expect(reloaded.browserBehavior(for: URL(string: "http://localhost:3000/page")!) == .alwaysInApp)
            }
        }

        @Test("One-click destinations override domain/global rules without saving them", arguments: BrowserLinkBehavior.allCases)
        func linkClickOverridesAreTransient(global: BrowserLinkBehavior) throws {
            let preferences = PreferencesService.inMemory()
            try withDependencies {
                $0[PreferencesService.self] = preferences
                $0[LoginItemService.self] = .previewValue
            } operation: {
                let settings = AppSettings()
                settings.browserLinkBehavior = global
                let url = try #require(URL(string: "https://example.com/path"))
                #expect(settings.effectiveBrowserBehavior(for: url) == global)
                for domain in BrowserLinkBehavior.allCases {
                    settings.setBrowserBehavior(domain, for: "example.com")
                    for override in [nil, .alwaysInApp, .alwaysInDefaultBrowser] as [BrowserLinkBehavior?] {
                        #expect(settings.effectiveBrowserBehavior(for: url, override: override) == (override ?? domain))
                    }
                    let reloaded = AppSettings()
                    #expect(reloaded.browserLinkBehavior == global)
                    #expect(reloaded.browserBehavior(for: url) == domain)
                }
            }
        }

        @Test
        func plainTerminalAlwaysCreatesPagesWithoutChangingExistingOnes() async throws {
            let (service, runtime) = fixture()
            let url = try #require(URL(string: "http://localhost:3000/page"))
            let first = try await service.openPaneBrowser(sessionName: "work", paneID: "%1", url: url)
            let same = try await service.openPaneBrowser(sessionName: "work", paneID: "%1", url: url)
            let reveal = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            let other = try await service.openPaneBrowser(sessionName: "work", paneID: "%2", url: url)
            #expect(Set([first.id, same.id, reveal.id, other.id]).count == 4)
            #expect(runtime.requests.count == 4 && runtime.navigations.count == 3)
            #expect(first.owner.isEmpty && first.sourceAgent == nil)
            #expect(service.descriptor(first).sourcePaneID == "%1")
            #expect(first.windowID == "work:1")
            #expect(runtime.requests.allSatisfy { $0["pane"] != nil && $0["host"] == nil && $0["remote"] == "true" })
            await service.shutdown()
        }

        @Test
        func localAndViewerRequestsCreateSeparateHostPages() async throws {
            let (service, runtime) = fixture()
            let local = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            let request = BrowseBrowser(
                sessionName: "work",
                surfaceID: UUID(),
                operation: .openPane(url: "https://example.com"),
                sourcePaneID: "%1"
            )
            let remote = try await service.handleBrowser(request, viewerID: "phone")
            #expect(remote.tab?.id != local.id)
            #expect(remote.tab?.sourcePaneID == "%1")
            #expect(runtime.requests.count == 2 && runtime.navigations.count == 1)
            await service.shutdown()
        }

        @Test
        func legacyCreateAndOpenPaneBothCreateNewPages() async throws {
            let (service, runtime) = fixture()
            let first = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            var ids: Set<UUID> = [first.id]
            for operation in [RemoteBrowserOperation.create, .openPane(url: nil), .openPane(url: nil)] {
                let remote = try await service.handleBrowser(.init(sessionName: "work", surfaceID: UUID(), operation: operation, sourcePaneID: "%1"), viewerID: "phone")
                let id = try #require(remote.tab?.id)
                #expect(ids.insert(id).inserted)
            }
            #expect(runtime.requests.count == 4)
            service.close(first)
            let replacement = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            #expect(!ids.contains(replacement.id))
            await service.shutdown()
        }

        @Test(arguments: [
            ("http://localhost:3000", "http://localhost:3000/"),
            ("HTTP://LOCALHOST:3000", "http://localhost:3000/"),
            ("https://EXAMPLE.com:443", "https://example.com/"),
        ])
        func sameURLCreatesNewPagesWithoutReloadingOrStealingExistingLease(_ address: String, _ cefAddress: String) async throws {
            let (service, runtime) = fixture()
            let tab = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            service.browserTabChanged(tab.identifier, title: "Page", url: cefAddress, loading: false)
            let url = try #require(URL(string: address))
            let second = try await service.openPaneBrowser(sessionName: "work", paneID: "%1", url: url)
            #expect(second !== tab && second.url == cefAddress)
            service.remoteControls[tab.id] = .init(id: UUID(), viewerID: "other", surfaceID: UUID(), expires: .now.advanced(by: .seconds(20)))
            let result = try await service.handleBrowser(.init(
                sessionName: "work",
                surfaceID: UUID(),
                operation: .openPane(url: address),
                sourcePaneID: "%1"
            ), viewerID: "phone")
            #expect(result.tab?.id != tab.id && result.tab?.id != second.id)
            #expect(runtime.requests.count == 3 && runtime.navigations.count == 2)
            #expect(runtime.navigations.allSatisfy { $0.0 != tab.identifier })
            #expect(service.remoteControls[tab.id]?.viewerID == "other")
            await service.shutdown()
        }

        @Test
        func credentialURLsFailBeforeCreatingOrNavigating() async throws {
            let (service, runtime) = fixture()
            let address = "https://user:pass@example.com/path"
            let url = try #require(URL(string: address))
            do {
                _ = try await service.openPaneBrowser(sessionName: "work", paneID: "%1", url: url)
                Issue.record("Credential URL should be rejected")
            } catch {
                #expect(error.localizedDescription.contains("usernames or passwords"))
            }
            #expect(runtime.requests.isEmpty && runtime.navigations.isEmpty)
            let tab = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            do {
                _ = try await service.handleBrowser(.init(
                    sessionName: "work",
                    surfaceID: UUID(),
                    operation: .openPane(url: address),
                    sourcePaneID: "%1"
                ), viewerID: "phone")
                Issue.record("Remote credential URL should be rejected")
            } catch {
                #expect(error.localizedDescription.contains("usernames or passwords"))
            }
            #expect(runtime.requests.count == 1 && runtime.navigations.isEmpty && tab.url == "about:blank")
            await service.shutdown()
        }

        @Test(arguments: ["terminal", "git", "files"])
        func delayedOpenRespectsContentSelection(_ content: String) async throws {
            let (service, runtime) = fixture()
            let tabs = RoomFileTabsState()
            var fileWindows: Set<String> = []
            let selection = {
                BrowserOpenSelection(
                    localWindowID: "work:1",
                    remoteSession: nil,
                    remoteWindowID: nil,
                    tabs: tabs,
                    fileBrowserActiveWindowIDs: fileWindows
                )
            }
            let initial = selection()
            runtime.holdCreation = true
            let opening = Task {
                let tab = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
                if selection() == initial {
                    tabs.selectedBrowserTabId = tab.id
                }
            }
            for _ in 0..<100 where runtime.pending.isEmpty {
                await Task.yield()
            }
            try #require(!runtime.pending.isEmpty)
            if content == "git" {
                tabs.selectLeftGit()
            }
            if content == "files" {
                fileWindows.insert("work:1")
            }
            runtime.pending.removeFirst()()

            try await opening.value
            #expect((tabs.selectedBrowserTabId != nil) == (content == "terminal"))
            #expect(runtime.requests.count == 1)
            await service.shutdown()
        }

        @Test
        func selectionSnapshotTracksTabsAndHostIdentityButNotMetadata() {
            let tabs = RoomFileTabsState()
            let host = RemoteRoomSelection(hostId: "host-a", hostName: "Mac", sessionName: "work")
            let otherHost = RemoteRoomSelection(hostId: "host-b", hostName: "Mac", sessionName: "work")
            func selection(_ remote: RemoteRoomSelection? = nil) -> BrowserOpenSelection {
                BrowserOpenSelection(
                    localWindowID: nil,
                    remoteSession: remote ?? host,
                    remoteWindowID: "work:1",
                    tabs: tabs,
                    fileBrowserActiveWindowIDs: []
                )
            }
            let initial = selection()
            tabs.openBrowserTabs.append(BrowserTab(url: URL(staticString: "https://example.com")))
            #expect(selection() == initial)
            #expect(selection(otherHost) != initial)
            tabs.selectedRight = .git
            #expect(selection() != initial)
            tabs.selectedRight = nil
            tabs.selectedFileTabId = UUID()
            #expect(selection() != initial)
            tabs.selectedFileTabId = nil
            tabs.selectedBrowserTabId = UUID()
            #expect(selection() != initial)
        }

        @Test
        func simultaneousOpensCreateIndependentPages() async throws {
            let (service, runtime) = fixture()
            runtime.holdCreation = true
            let first = Task { try await service.openPaneBrowser(sessionName: "work", paneID: "%1") }
            let second = Task { try await service.openPaneBrowser(sessionName: "work", paneID: "%1") }
            for _ in 0..<100 where runtime.pending.count < 2 {
                await Task.yield()
            }
            try #require(runtime.pending.count == 2)
            runtime.holdCreation = false
            for finish in runtime.pending {
                finish()
            }
            runtime.pending.removeAll()

            let a = try await first.value, b = try await second.value
            #expect(a !== b && runtime.requests.count == 2)
            await service.shutdown()
        }

        @Test
        func newHumanPagesLeaveAgentsAndPopupChildrenUntouched() async throws {
            let (service, runtime) = fixture()
            let agentID = UUID().uuidString
            service.browserTabCreated(agentID, view: NSView(), route: [
                "workspace": UUID().uuidString,
                "pane": "%1",
                "session": "work",
                "window": "work:1",
            ], owner: "agent", parent: nil)
            let manual = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            let route = try #require(runtime.requests.first)
            let childID = UUID().uuidString
            service.browserTabCreated(childID, view: NSView(), route: route, owner: "", parent: manual.identifier)
            let child = try #require(service.tabs[childID])
            #expect(child.paneID == "%1" && child.owner.isEmpty && child.parentID == manual.id)
            let added = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            #expect(added !== manual && added.identifier != agentID && added.identifier != childID)
            service.close(manual)
            let replacement = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            #expect(replacement.id != manual.id && replacement.id != child.id)
            #expect(runtime.navigations.isEmpty)
            await service.shutdown()
        }

        @Test
        func openDoesNotNavigateOrReleaseAnotherTabsLease() async throws {
            let (service, runtime) = fixture()
            let tab = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            let lease = UUID()
            service.remoteControls[tab.id] = .init(id: lease, viewerID: "other", surfaceID: UUID(), expires: .now.advanced(by: .seconds(20)))
            let blank = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            let url = try #require(URL(string: "https://example.com/new"))
            let linked = try await service.openPaneBrowser(sessionName: "work", paneID: "%1", url: url)
            #expect(Set([tab.id, blank.id, linked.id]).count == 3)
            #expect(runtime.navigations.count == 1 && runtime.navigations.first?.0 == linked.identifier)
            #expect(service.remoteControls[tab.id]?.id == lease)
            #expect(tab.url == "about:blank")
            await service.shutdown()
        }

        @Test
        func missingOrInvalidSourceAndURLCannotCreatePages() async throws {
            let (service, runtime) = fixture()
            for operation in [RemoteBrowserOperation.create, .openPane(url: nil)] {
                await #expect(throws: (any Error).self) {
                    try await service.handleBrowser(.init(sessionName: "work", surfaceID: UUID(), operation: operation), viewerID: "phone")
                }
            }
            for address in ["file:///tmp/a", "javascript:alert(1)", "ftp://example.com", "https:///", "about:blank"] {
                await #expect(throws: (any Error).self) {
                    try await service.handleBrowser(.init(
                        sessionName: "work",
                        surfaceID: UUID(),
                        operation: .openPane(url: address),
                        sourcePaneID: "%1"
                    ), viewerID: "phone")
                }
            }
            await #expect(throws: (any Error).self) { try await service.openPaneBrowser(sessionName: "other", paneID: "%1") }
            await #expect(throws: (any Error).self) { try await service.openPaneBrowser(sessionName: "work", paneID: "%99") }
            #expect(runtime.requests.isEmpty)
            await service.shutdown()
        }

        @Test
        func creationFailureCanRetryWithoutFallback() async throws {
            let (service, runtime) = fixture()
            runtime.failure = "Creation failed"
            await #expect(throws: (any Error).self) { try await service.openPaneBrowser(sessionName: "work", paneID: "%1") }
            runtime.failure = nil
            _ = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            #expect(runtime.requests.count == 2)
            await service.shutdown()
            await #expect(throws: (any Error).self) { try await service.openPaneBrowser(sessionName: "work", paneID: "%1") }
        }

        @Test
        func closedSourceDuringPreparationNeverNavigatesAnotherPane() async throws {
            let (service, runtime) = fixture()
            let sourceAvailable = LockIsolated(true)
            service.resolveSourcePane = { _, id in
                guard sourceAvailable.value else { throw RemoteBrowserError.message("Source closed") }
                return Self.pane(id)
            }
            runtime.holdCreation = true
            let opening = Task {
                try await service.openPaneBrowser(sessionName: "work", paneID: "%1", url: URL(string: "https://example.com"))
            }
            for _ in 0..<100 where runtime.pending.isEmpty {
                await Task.yield()
            }
            try #require(!runtime.pending.isEmpty)
            sourceAvailable.setValue(false)
            runtime.pending.removeFirst()()

            await #expect(throws: (any Error).self) { try await opening.value }
            #expect(runtime.navigations.isEmpty)
            await #expect(throws: (any Error).self) { try await service.openPaneBrowser(sessionName: "work", paneID: "%1") }
            await service.shutdown()
        }

        @Test("Moving a pane transfers its browser while revoking access to the original room's page")
        func agentTabMoveBrowserOwnership() async throws {
            let (service, _) = fixture()
            let source = ResourceRoom(id: UUID(), name: "work", directory: "/tmp")
            var identity = WorkspacePaneIdentity(serverID: "1:2", sessionID: source.id, windowID: UUID(), paneID: UUID())
            let page = try await service.openResourceBrowser(session: source)
            let linked = try await service.openPaneBrowser(sessionName: source.name, paneID: "%1")
            page.grant = .init(agent: .init(id: "test", title: "Agent", paneID: "%1"), canWrite: true)
            page.grantAgentID = .init(hostID: UUID(), paneID: identity.paneID)
            service.updateBrowserRoutes([Self.pane(identity: identity)])
            #expect(page.grant?.canWrite == true)
            identity.sessionID = UUID()
            service.updateBrowserRoutes([Self.pane(session: "other", identity: identity)])
            #expect(page.grant == nil && page.grantAgentID == nil)
            #expect(page.resourceSessionID == source.id && page.sessionName == source.name)
            #expect(linked.sessionName == "other" && linked.paneID == "%1")
            #expect(service.tabs.count == 2)
            await service.shutdown()
        }

        @Test
        func paneMovesAndRenamesKeepAssociationAndChildren() async throws {
            let (service, runtime) = fixture()
            let parent = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            let route = try #require(runtime.requests.first)
            service.updateBrowserRoutes([Self.pane()])
            service.updateBrowserRoutes([Self.pane(session: "renamed", index: 3)])
            let childID = UUID().uuidString
            service.browserTabCreated(childID, view: NSView(), route: route, owner: "", parent: parent.identifier)
            #expect(parent.sessionName == "renamed" && parent.windowID == "renamed:3")
            #expect(service.tabs[childID]?.paneID == "%1")
            #expect(service.tabs[childID]?.sessionName == "renamed")
            #expect(service.tabs[childID]?.windowID == "renamed:3")
            service.resolveSourcePane = { _, id in Self.pane(id, session: "renamed", index: 3) }
            #expect(runtime.requests.count == 1)
            await service.shutdown()
        }

        @Test
        func movingPaneTransfersDisplayWithoutClosingOrDuplicatingPage() async throws {
            let (service, runtime) = fixture()
            let old = AgentBrowserWorkspace(), new = AgentBrowserWorkspace()
            old.acceptsSession = { $0 == "work" }
            new.acceptsPane = { $0.sessionName == "destination" }
            var detached: UUID?, adopted: UUID?
            old.onDetach = { tab in detached = tab.id
                service.close(tab)
            }
            new.onCreate = { tab, _ in adopted = tab.id }
            service.register(old)
            service.register(new)
            let first = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            service.updateBrowserRoutes([Self.pane(session: "destination", index: 3)])
            #expect(first.workspaceID == new.id)
            #expect(detached == first.id && adopted == first.id)
            #expect(runtime.closed.isEmpty && runtime.requests.count == 1)
            service.unregister(old)
            service.unregister(new)
            await service.shutdown()
        }

        @Test
        func closingHostWindowParksExistingPageForWindowReopening() async throws {
            let (service, runtime) = fixture()
            let first = AgentBrowserWorkspace()
            first.acceptsSession = { $0 == "work" }
            service.register(first)
            let tab = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            service.unregister(first)
            #expect(runtime.closed.isEmpty)
            let reopened = AgentBrowserWorkspace()
            reopened.acceptsSession = { $0 == "work" }
            service.register(reopened)
            #expect(tab.workspaceID == reopened.id && runtime.requests.count == 1)
            service.unregister(reopened)
            await service.shutdown()
        }

        @Test
        func cancellingPreparationDoesNotNavigateOrCreateAnUnboundFallback() async throws {
            let (service, runtime) = fixture()
            runtime.holdCreation = true
            let opening = Task {
                try await service.openPaneBrowser(sessionName: "work", paneID: "%1", url: URL(string: "https://example.com"))
            }
            for _ in 0..<100 where runtime.pending.isEmpty {
                await Task.yield()
            }
            try #require(!runtime.pending.isEmpty)
            opening.cancel()
            runtime.pending.removeFirst()()

            await #expect(throws: CancellationError.self) { try await opening.value }
            runtime.holdCreation = false
            let next = try await service.openPaneBrowser(sessionName: "work", paneID: "%1")
            #expect(runtime.requests.count == 2 && runtime.navigations.isEmpty)
            #expect(next.paneID == "%1" && next.url == "about:blank")
            await service.shutdown()
        }
    }
#endif
