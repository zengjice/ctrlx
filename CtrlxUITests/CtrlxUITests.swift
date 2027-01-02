import XCTest

final class CtrlxUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// Foreground `UIWindowScene` end-to-end verification on iOS Simulator covering:
    /// - F03: real tap on `room-row-host-1-ux` by accessibility identifier (no hardcoded IndexPath)
    /// - F01: real `isInputPresentationReady == true`, `TerminalAccessory` mounted in keyboard
    ///   window, software keyboard expand & re-collapse, and full-screen zero tab-bar / badge residue
    /// - F02: real left-edge interactive swipe-back cancellation keeping the user in the room
    ///   with the tab bar hidden, followed by completed back navigation restoring the native
    ///   tab bar, badge, `.searchable` search bar, and scrollable Rooms list state.
    @MainActor
    func testRoomTabBarHiddenAcrossRealTapKeyboardToggleAndInteractiveSwipeBackCancel() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-room-tabbar"]
        app.launch()

        // 1. Root Rooms list: native tab bar + Workflows badge visible and hittable.
        let uxRow = app.descendants(matching: .any)["room-row-host-1-ux"].firstMatch
        XCTAssertTrue(uxRow.waitForExistence(timeout: 10), "Expected room-row-host-1-ux in Rooms list")

        let rootProbe = try waitForProbe(in: app, description: "Root Rooms tab bar visible with badge") { probe in
            probe["navDepth"] == "1"
                && probe["tabBarHidden"] == "false"
                && probe["tabBarVisible"] == "true"
                && probe["badge"] == "1"
        }
        XCTAssertEqual(rootProbe["selectedTab"], "0")
        XCTAssertTrue(app.tabBars.firstMatch.exists && app.tabBars.firstMatch.isHittable)
        // TC4: Verify unified WorkspaceRooms render deterministic 5x5 identicons & custom emoji override.
        let alphaRow = app.descendants(matching: .any)["ios-workspace-room-row-11111111-2222-3333-4444-555555555551"].firstMatch
        let betaRow = app.descendants(matching: .any)["ios-workspace-room-row-22222222-3333-4444-5555-666666666662"].firstMatch
        let rocketRow = app.descendants(matching: .any)["ios-workspace-room-row-33333333-4444-5555-6666-777777777773"].firstMatch
        XCTAssertTrue(alphaRow.waitForExistence(timeout: 5), "Expected Alpha Identicon room row")
        XCTAssertTrue(betaRow.waitForExistence(timeout: 5), "Expected Beta Emerald room row")
        XCTAssertTrue(rocketRow.waitForExistence(timeout: 5), "Expected Rocket Override room row")
        XCTAssertTrue(alphaRow.label.contains("Room icon"), "Default room must expose identicon label; got: \(alphaRow.label)")
        XCTAssertTrue(betaRow.label.contains("Room icon"), "Colored room must expose identicon label; got: \(betaRow.label)")
        XCTAssertTrue(rocketRow.label.contains("emoji 🚀"), "Emoji room must expose RoomEmojiBadge label; got: \(rocketRow.label)")
        XCTAssertFalse(rocketRow.label.contains("Room icon"), "Custom emoji room must not expose fallback identicon; got: \(rocketRow.label)")
        attachScreenshot(named: "01-root-rooms-list")
        saveVerificationScreenshot(named: "01-root-rooms-list.png")

        // Verify list can scroll before opening a room, then bring `ux` back into view and tap by ID.
        let list = app.collectionViews.firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        let lowerRoom = app.descendants(matching: .any)["room-row-host-1-room-10"].firstMatch
        for _ in 0..<3 where !lowerRoom.exists {
            list.swipeUp()
        }
        XCTAssertTrue(lowerRoom.waitForExistence(timeout: 5), "Expected scrolled lower room row to be reachable")

        // Scroll back to top so `ux` row is visible, then tap by accessibility identifier (F03).
        for _ in 0..<3 where !uxRow.isHittable {
            list.swipeDown()
        }
        XCTAssertTrue(uxRow.waitForExistence(timeout: 5))
        uxRow.tap()

        // 2. Inside connected Agent room `ux` with collapsed software keyboard (F01):
        // Verify foreground `isInputPresentationReady == true`, `TerminalAccessory` attached to
        // keyboard window, transparent hiddenKeyboardView, and tab bar completely hidden & non-hittable.
        let collapsedProbe = try waitForProbe(
            in: app,
            description: "Connected ux room mounted with foreground shortcut accessory and hidden tab bar"
        ) { probe in
            probe["navDepth"] == "2"
                && probe["prompt"]?.contains("ux dev agent prompt") == true
                && probe["inputReady"] == "true"
                && probe["accessoryInWindow"] == "true"
                && probe["keyboardRequested"] == "false"
                && probe["inputViewClear"] == "true"
                && probe["tabBarHidden"] == "true"
                && probe["tabBarVisible"] == "false"
                && probe["bottomHitTabBar"] == "false"
        }
        XCTAssertEqual(collapsedProbe["selectedTab"], "0")
        let sendButton = app.buttons["terminal-return-control"].firstMatch
        XCTAssertTrue(sendButton.waitForExistence(timeout: 5))
        let ctrlKey = app.buttons["terminal-accessory-ctrl"].firstMatch
        let altKey = app.buttons["terminal-accessory-alt"].firstMatch
        XCTAssertTrue(ctrlKey.waitForExistence(timeout: 5), "Expected ctrl button on CtrlxTerminalAccessory")
        XCTAssertTrue(altKey.waitForExistence(timeout: 5), "Expected alt button next to ctrl on CtrlxTerminalAccessory")
        XCTAssertFalse(app.tabBars.buttons["Workflows"].isHittable, "Workflows tab button must not be hittable inside Agent room")
        XCTAssertFalse(app.tabBars.buttons["Rooms"].isHittable, "Rooms tab button must not be hittable inside Agent room")
        attachScreenshot(named: "02-agent-room-keyboard-collapsed")
        saveVerificationScreenshot(named: "02-agent-room-keyboard-collapsed.png")

        // 3. Expand software keyboard via real tap on the live cursor input row, verify tab bar stays hidden (F01).
        let cursorCoordinates = try XCTUnwrap(collapsedProbe["cursor"]?.split(separator: ",").compactMap { Double($0) })
        XCTAssertEqual(cursorCoordinates.count, 2, "Expected live terminal cursor coordinates in probe")
        let cursorTapPoint = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: cursorCoordinates[0] + 24, dy: cursorCoordinates[1]))
        cursorTapPoint.tap()
        _ = try waitForProbe(
            in: app,
            description: "Software keyboard expanded inside ux room with tab bar hidden"
        ) { probe in
            probe["navDepth"] == "2"
                && probe["inputReady"] == "true"
                && probe["accessoryInWindow"] == "true"
                && probe["keyboardRequested"] == "true"
                && probe["inputViewClear"] == "false"
                && probe["tabBarHidden"] == "true"
                && probe["tabBarVisible"] == "false"
                && probe["bottomHitTabBar"] == "false"
        }
        attachScreenshot(named: "03-agent-room-keyboard-expanded")
        saveVerificationScreenshot(named: "03-agent-room-keyboard-expanded.png")

        // 4. Re-collapse software keyboard via real downward swipe on TerminalKeyboardBar (F01).
        let sendCenter = sendButton.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        sendCenter.press(forDuration: 0.05, thenDragTo: sendCenter.withOffset(CGVector(dx: 0, dy: 140)))
        _ = try waitForProbe(
            in: app,
            description: "Software keyboard re-collapsed to transparent accessory with tab bar hidden"
        ) { probe in
            probe["navDepth"] == "2"
                && probe["inputReady"] == "true"
                && probe["accessoryInWindow"] == "true"
                && probe["keyboardRequested"] == "false"
                && probe["inputViewClear"] == "true"
                && probe["tabBarHidden"] == "true"
                && probe["tabBarVisible"] == "false"
                && probe["bottomHitTabBar"] == "false"
        }
        attachScreenshot(named: "04-agent-room-keyboard-recollapsed")
        saveVerificationScreenshot(named: "04-agent-room-keyboard-recollapsed.png")

        // 5. Real left-edge interactive swipe-back CANCELLATION (F02):
        // Drag slowly 24% across from the left edge and pause before releasing so
        // UIKit cancels the interactive pop instead of treating it as a fast flick.
        let leftEdge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.45))
        let partialDrag = app.coordinate(withNormalizedOffset: CGVector(dx: 0.24, dy: 0.45))
        leftEdge.press(
            forDuration: 0.05,
            thenDragTo: partialDrag,
            withVelocity: .slow,
            thenHoldForDuration: 0.35
        )
        _ = try waitForProbe(
            in: app,
            description: "Cancelled left-edge interactive pop stays in ux with tab bar hidden"
        ) { probe in
            probe["navDepth"] == "2"
                && probe["prompt"]?.contains("ux dev agent prompt") == true
                && probe["tabBarHidden"] == "true"
                && probe["tabBarVisible"] == "false"
                && probe["bottomHitTabBar"] == "false"
                && probe["inputReady"] == "true"
                && probe["accessoryInWindow"] == "true"
        }
        XCTAssertTrue(sendButton.exists)
        XCTAssertFalse(app.tabBars.buttons["Workflows"].isHittable)
        attachScreenshot(named: "05-agent-room-after-cancelled-swipe-back")
        saveVerificationScreenshot(named: "05-agent-room-after-cancelled-swipe-back.png")

        // 6. Real completed left-edge swipe back to Rooms list (F02):
        let fullSwipeEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.45))
        leftEdge.press(forDuration: 0.05, thenDragTo: fullSwipeEnd)
        _ = try waitForProbe(
            in: app,
            description: "Completed swipe-back restores root Rooms list and native tab bar"
        ) { probe in
            probe["navDepth"] == "1"
                && probe["tabBarHidden"] == "false"
                && probe["tabBarVisible"] == "true"
                && probe["badge"] == "1"
        }
        XCTAssertTrue(app.tabBars.firstMatch.exists && app.tabBars.firstMatch.isHittable)
        XCTAssertTrue(app.tabBars.buttons["Workflows"].exists && app.tabBars.buttons["Workflows"].isHittable)

        // Confirm `.searchable` search field is accessible and list scrolling works normally after return.
        let searchField = app.searchFields.firstMatch
        if !searchField.exists {
            list.swipeDown()
        }
        XCTAssertTrue(searchField.waitForExistence(timeout: 5), "Rooms search bar must remain available after returning")
        for _ in 0..<3 where !lowerRoom.exists {
            list.swipeUp()
        }
        XCTAssertTrue(lowerRoom.waitForExistence(timeout: 5), "Rooms list scrolling must remain functional after returning")
        attachScreenshot(named: "06-rooms-restored-after-back")
        saveVerificationScreenshot(named: "06-rooms-restored-after-back.png")
    }

    // MARK: - Helpers

    @MainActor
    private func waitForProbe(
        in app: XCUIApplication,
        timeout: TimeInterval = 10,
        description: String,
        predicate: ([String: String]) -> Bool
    ) throws -> [String: String] {
        let probeElement = app.descendants(matching: .any)["ui-test-tabbar-probe"].firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        var lastRaw = "<missing>"
        while Date() < deadline {
            if probeElement.exists, let raw = probeElement.value as? String {
                lastRaw = raw
                let parsed = parseProbe(raw)
                if predicate(parsed) {
                    return parsed
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTFail("Timed out waiting for: \(description). Last probe: \(lastRaw)")
        return parseProbe(lastRaw)
    }

    private func parseProbe(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in raw.split(separator: ";") {
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let key = String(pair[..<eq])
            let value = String(pair[pair.index(after: eq)...])
            result[key] = value
        }
        return result
    }

    @MainActor
    private func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func saveVerificationScreenshot(named filename: String) {
        guard let outputDir = ProcessInfo.processInfo.environment["CTRLX_UITEST_SCREENSHOT_DIR"],
              !outputDir.isEmpty else { return }
        let directoryURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(
            to: directoryURL.appendingPathComponent(filename)
        )
    }
}
