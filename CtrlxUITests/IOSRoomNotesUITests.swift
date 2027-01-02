import XCTest

final class IOSRoomNotesUITests: XCTestCase {
    private static let d1ID = "11111111-1111-4111-8111-111111111101"
    private static let d2ID = "11111111-1111-4111-8111-111111111102"
    private static let d3ID = "11111111-1111-4111-8111-111111111103"
    private static let d4ID = "11111111-1111-4111-8111-111111111104"

    override func setUpWithError() throws {
        continueAfterFailure = false
        MainActor.assumeIsolated {
            XCUIDevice.shared.orientation = .portrait
        }
    }

    /// TC1, TC2, TC3: Existing image note (D2) supports real touch word selection
    /// with visible highlight, system edit menu (Cut/Copy/Paste), caret menu Paste,
    /// and selection replacement via system Paste without losing the image.
    @MainActor
    func testImageNoteSelectionMenuAndSystemPaste() throws {
        let app = launchNotesHost(clipboardText: "PASTE-中文-123🙂")
        openNote(id: Self.d2ID, in: app)

        let editor = app.textViews["agent-note-editor"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))

        let entryProbe = try waitForProbe(in: app, description: "D2 opened with image") { probe in
            probe["editor"] == "true" && probe["imgCount"] == "1"
        }
        saveShot(named: "tc1-d2-entry.png")
        XCTAssertEqual(entryProbe["tk2"], "true", "TC4: Must stay on TextKit 2 after resizing image")
        XCTAssertEqual(entryProbe["kbH"], "0", "TC5: Existing note must not pop up keyboard on open")
        XCTAssertEqual(entryProbe["hl"], "true", "TC1/TC5: Selection highlight must be visible on open")

        // Tap text line ("BEGIN Hello 中文") to clear select-all and reveal keyboard.
        let helloPt = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.28, dy: 0.04))
        helloPt.tap()
        let afterTapProbe = try waitForProbe(in: app, description: "Single tap places caret and shows keyboard") { probe in
            probe["editor"] == "true" && (Int(probe["kbH"] ?? "0") ?? 0) > 100
        }
        XCTAssertTrue(afterTapProbe["sel"]?.hasSuffix(",0") == true, "Single tap should place caret")

        // TC1: Real double-tap on "Hello" must highlight and show system edit menu.
        helloPt.doubleTap()
        let selectedProbe = try waitForProbe(in: app, description: "TC1 double-tap selects word with highlight and menu") { probe in
            probe["hl"] == "true" && probe["menu"] == "true"
        }
        saveShot(named: "tc1-d2-double-tap-menu.png")
        XCTAssertEqual(selectedProbe["tk2"], "true")
        XCTAssertEqual(selectedProbe["hl"], "true", "TC1: Selected text must render highlight")
        XCTAssertEqual(selectedProbe["menu"], "true", "TC1: Edit menu bar must appear")

        let pasteMenu = findMenuAction("Paste", in: app)
        XCTAssertNotNil(pasteMenu, "TC1/TC3: System Paste menu item must appear")
        XCTAssertNotNil(findMenuAction("Copy", in: app), "TC1: System Copy menu item must appear")
        XCTAssertNotNil(findMenuAction("Cut", in: app), "TC1: System Cut menu item must appear")

        // TC3: Replace selected word via system Paste menu item.
        pasteMenu?.tap()
        let replacedProbe = try waitForProbe(in: app, description: "TC3 Paste replaces selected word exactly once") { probe in
            probe["firstLine"] == "BEGIN PASTE-中文-123🙂 中文"
        }
        saveShot(named: "tc3-d2-after-replace-paste.png")
        XCTAssertEqual(replacedProbe["firstLine"], "BEGIN PASTE-中文-123🙂 中文", "TC3: Paste must replace only Hello once")
        XCTAssertEqual(occurrences(of: "PASTE-中文-123🙂", in: replacedProbe["firstLine"] ?? ""), 1)
        XCTAssertEqual(replacedProbe["imgCount"], "1", "TC3: Original image must remain intact")
        XCTAssertTrue(replacedProbe["suffix"]?.hasSuffix("END") == true)

        // TC2: Tap caret on first line again to summon Paste menu and insert at caret.
        let beginPt = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.04))
        beginPt.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        beginPt.tap()
        _ = try waitForProbe(in: app, description: "TC2 caret tap summons edit menu") { probe in
            probe["menu"] == "true"
        }
        saveShot(named: "tc2-d2-caret-menu.png")
        let caretPaste = try XCTUnwrap(findMenuAction("Paste", in: app), "TC2: Caret Paste menu must appear")
        caretPaste.tap()
        let insertedProbe = try waitForProbe(in: app, description: "TC2 caret Paste inserts exactly once") { probe in
            self.occurrences(of: "PASTE-中文-123🙂", in: probe["firstLine"] ?? "") >= 2
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        let settledInserted = readCurrentProbe(in: app)
        saveShot(named: "tc2-d2-after-caret-paste.png")
        let finalFirstLine = settledInserted["firstLine"] ?? ""
        XCTAssertEqual(occurrences(of: "PASTE-中文-123🙂", in: finalFirstLine), 2, "TC2: Second paste must insert exactly once (got \(finalFirstLine))")
        XCTAssertFalse(finalFirstLine.contains("Hello"), "TC2: Replaced word must stay removed")
        XCTAssertTrue(finalFirstLine.contains("BEGIN") && finalFirstLine.contains("中文"))
        XCTAssertEqual(insertedProbe["imgCount"], "1", "TC2: Original image must remain intact after caret paste")
    }

    /// TC5 & TC6: Opening a 6-image portrait note (D3) from the real Notes list
    /// selects all with visible highlight, stays at top with zero keyboard height,
    /// does not overwrite clipboard, and scrolls smoothly through all 6 images and back.
    @MainActor
    func testMultiImageNoteEntryNoKeyboardSelectAllAndImmediateScroll() throws {
        let app = launchNotesHost(clipboardText: "KEEP-MY-CLIPBOARD")
        openNote(id: Self.d3ID, in: app)

        let editor = app.textViews["agent-note-editor"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))

        let entryProbe = try waitForProbe(in: app, description: "TC5 D3 opens selected at top without keyboard") { probe in
            probe["editor"] == "true"
                && probe["imgCount"] == "6"
                && probe["fr"] == "true"
                && probe["hl"] == "true"
        }
        // Let any delayed layout/keyboard animation settle before asserting.
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        let settledProbe = readCurrentProbe(in: app)
        saveShot(named: "tc5-d3-entry.png")

        XCTAssertEqual(settledProbe["tk2"], "true", "TC4: D3 must stay on TextKit 2")
        XCTAssertEqual(settledProbe["kbH"], "0", "TC5: Software keyboard must NOT pop up on opening existing note")
        XCTAssertEqual(settledProbe["hl"], "true", "TC5: Full selection highlight must be visible")
        XCTAssertEqual(settledProbe["pbDelta"], "0", "TC5: Opening note must not modify clipboard")
        XCTAssertEqual(entryProbe["sel"]?.hasPrefix("0,"), true, "TC5: Must select from location 0")
        let fullLen = Int(settledProbe["textLen"] ?? "0") ?? 0
        XCTAssertEqual(settledProbe["sel"], "0,\(fullLen)", "TC5: Must select full note")
        let offY0 = Int(settledProbe["offY"] ?? "9999") ?? 9999
        let topY0 = Int(settledProbe["topY"] ?? "0") ?? 0
        XCTAssertLessThanOrEqual(abs(offY0 - topY0), 4, "TC5: Initial scroll offset must stay at top (got offY=\(offY0), topY=\(topY0))")
        let bH0 = Int(settledProbe["bH"] ?? "0") ?? 0
        XCTAssertGreaterThan(bH0, 480, "TC5: Viewport must stay full-height without keyboard (got bH=\(bH0))")

        // TC6: Immediate swipe UP in center of editor must scroll down without popping up keyboard or dismissing sheet.
        let botPt = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
        let topPt = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.22))
        botPt.press(forDuration: 0.02, thenDragTo: topPt)
        let afterFirstSwipe = try waitForProbe(in: app, description: "TC6 first swipe up moves offset down") { probe in
            (Int(probe["offY"] ?? "0") ?? 0) > offY0 + 80
        }
        saveShot(named: "tc6-d3-after-first-swipe.png")
        XCTAssertEqual(afterFirstSwipe["kbH"], "0", "TC6: Scrolling must not pop up keyboard")
        XCTAssertEqual(afterFirstSwipe["sheet"], "true", "TC6: Scrolling must not dismiss sheet")

        // Scroll down through all 6 images until reaching true content bottom (END).
        for _ in 0 ..< 16 {
            let current = readCurrentProbe(in: app)
            let curOff = Int(current["offY"] ?? "0") ?? 0
            let curMax = Int(current["maxOffY"] ?? "0") ?? 0
            if curMax > 1500, curOff >= curMax - 40 {
                break
            }
            editor.swipeUp()
            RunLoop.current.run(until: Date().addingTimeInterval(0.18))
        }
        let bottomProbe = readCurrentProbe(in: app)
        saveShot(named: "tc6-d3-bottom.png")
        let bottomOffY = Int(bottomProbe["offY"] ?? "0") ?? 0
        let bottomMaxOffY = Int(bottomProbe["maxOffY"] ?? "0") ?? 0
        let csH = Int(bottomProbe["csH"] ?? "0") ?? 0
        XCTAssertGreaterThan(csH, bH0 * 3, "TC6: 6-image note must exceed 3x viewport height (csH=\(csH), bH=\(bH0))")
        XCTAssertGreaterThan(bottomMaxOffY, 1500, "TC6: Expected tall scrollable content (maxOffY=\(bottomMaxOffY))")
        XCTAssertGreaterThanOrEqual(
            bottomOffY,
            bottomMaxOffY - 80,
            "TC6: Must scroll to real bottom END (offY=\(bottomOffY), maxOffY=\(bottomMaxOffY), csH=\(csH))"
        )
        XCTAssertEqual(bottomProbe["kbH"], "0", "TC6: Keyboard must remain hidden while browsing images")
        XCTAssertEqual(bottomProbe["sheet"], "true")

        // Scroll back to BEGIN without dismissing the sheet.
        for _ in 0 ..< 18 {
            let curOff = Int(readCurrentProbe(in: app)["offY"] ?? "0") ?? 0
            if curOff <= topY0 + 16 {
                break
            }
            topPt.press(forDuration: 0.02, thenDragTo: botPt)
            RunLoop.current.run(until: Date().addingTimeInterval(0.18))
        }
        let backTopProbe = readCurrentProbe(in: app)
        saveShot(named: "tc6-d3-back-top.png")
        let backOffY = Int(backTopProbe["offY"] ?? "9999") ?? 9999
        XCTAssertEqual(backTopProbe["sheet"], "true", "TC6: Returning to top must not dismiss sheet")
        XCTAssertEqual(backTopProbe["kbH"], "0", "TC6: Keyboard must remain hidden after returning to top")
        XCTAssertLessThanOrEqual(
            abs(backOffY - topY0),
            24,
            "TC6: Must return to real top BEGIN (offY=\(backOffY), topY=\(topY0))"
        )

        // TC9: Actively tap text at top -> keyboard appears, caret placed, typing does not erase note.
        let beginTap = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.04))
        beginTap.tap()
        let editProbe = try waitForProbe(in: app, description: "TC9 tap reveals software keyboard") { probe in
            (Int(probe["kbH"] ?? "0") ?? 0) > 100 && probe["sel"]?.hasSuffix(",0") == true
        }
        XCTAssertEqual(editProbe["imgCount"], "6")
        XCTAssertLessThan(Int(editProbe["offY"] ?? "9999") ?? 9999, 100, "TC9: Tapping top text must not jump to bottom")
        editor.typeText("测试输入")
        let typedProbe = try waitForProbe(in: app, description: "TC9 typed text inserted without deleting images") { probe in
            probe["prefix"]?.contains("测试输入") == true
        }
        saveShot(named: "tc9-d3-after-tap-type.png")
        XCTAssertEqual(typedProbe["imgCount"], "6", "TC9: Typing after tap must not replace all 6 images")

        // TC9 continued: scroll to bottom with keyboard visible, tap END, type, verify caret stays above keyboard.
        for _ in 0 ..< 10 {
            editor.swipeUp()
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        let endTap = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.88))
        endTap.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        editor.typeText("底部编辑")
        let bottomTyped = try waitForProbe(in: app, description: "TC9 bottom edit keeps caret above keyboard") { probe in
            probe["suffix"]?.contains("底部编辑") == true && probe["caretOK"] == "true"
        }
        XCTAssertEqual(bottomTyped["imgCount"], "6")
        saveShot(named: "tc9-d3-bottom-edit.png")
    }

    /// TC7 & TC8: Preserved working paths — plain text (D1), small image (D4),
    /// and New Note (D5) with immediate keyboard + typing + paste.
    @MainActor
    func testPlainTextSmallImageAndNewNotePaths() throws {
        let app = launchNotesHost(clipboardText: "PASTE-中文-123🙂")

        // TC8: New Note (D5) must auto-focus AND show software keyboard immediately.
        let newButton = app.buttons["agent-note-header-new"].firstMatch
        XCTAssertTrue(newButton.waitForExistence(timeout: 8))
        newButton.tap()
        let editor = app.textViews["agent-note-editor"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        let d5Probe = try waitForProbe(in: app, description: "TC8 New Note opens with keyboard visible") { probe in
            probe["editor"] == "true" && probe["fr"] == "true" && (Int(probe["kbH"] ?? "0") ?? 0) > 100
        }
        saveShot(named: "tc8-d5-new-note-keyboard.png")
        XCTAssertEqual(d5Probe["tk2"], "true")
        editor.typeText("Hello新笔记 ")
        _ = try waitForProbe(in: app, description: "TC8 typing into New Note") { probe in
            probe["prefix"]?.contains("Hello新笔记") == true
        }
        let caretPt = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.28, dy: 0.10))
        caretPt.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        if readCurrentProbe(in: app)["menu"] != "true" {
            caretPt.tap()
        }
        _ = try waitForProbe(in: app, description: "TC8 Paste menu in New Note") { probe in
            probe["menu"] == "true"
        }
        try XCTUnwrap(findMenuAction("Paste", in: app)).tap()
        let d5After = try waitForProbe(in: app, description: "TC8 Paste succeeded in New Note") { probe in
            self.occurrences(of: "PASTE-中文-123🙂", in: probe["firstLine"] ?? "") == 1
        }
        XCTAssertTrue(d5After["firstLine"]?.contains("Hello新笔记") == true)
        saveShot(named: "tc8-d5-after-paste.png")

        // Return to list (back button saves and returns).
        app.buttons["agent-note-back"].firstMatch.tap()

        // TC7 (D1 plain text): opens selected without keyboard, double-tap & system paste work.
        openNote(id: Self.d1ID, in: app)
        let d1Entry = try waitForProbe(in: app, description: "TC7 D1 opens selected without keyboard") { probe in
            probe["editor"] == "true" && probe["imgCount"] == "0" && probe["hl"] == "true"
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        XCTAssertEqual(readCurrentProbe(in: app)["kbH"], "0", "TC7: Existing plain text note opens without keyboard")
        XCTAssertEqual(d1Entry["hl"], "true")
        let d1Word = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.14, dy: 0.05))
        d1Word.tap()
        _ = try waitForProbe(in: app, description: "TC7 D1 tap reveals keyboard") { probe in
            (Int(probe["kbH"] ?? "0") ?? 0) > 100
        }
        d1Word.doubleTap()
        _ = try waitForProbe(in: app, description: "TC7 D1 double-tap shows menu") { probe in
            probe["hl"] == "true" && probe["menu"] == "true"
        }
        try XCTUnwrap(findMenuAction("Paste", in: app)).tap()
        let d1After = try waitForProbe(in: app, description: "TC7 D1 paste replaces selected word exactly once") { probe in
            probe["firstLine"] == "PASTE-中文-123🙂 中文 Note 123"
        }
        XCTAssertEqual(occurrences(of: "PASTE-中文-123🙂", in: d1After["firstLine"] ?? ""), 1)
        saveShot(named: "tc7-d1-after-paste.png")
        app.buttons["agent-note-back"].firstMatch.tap()

        // TC7 (D4 small 120x80 image): opens selected without keyboard, double-tap & system paste work.
        openNote(id: Self.d4ID, in: app)
        _ = try waitForProbe(in: app, description: "TC7 D4 opens selected without keyboard") { probe in
            probe["editor"] == "true" && probe["imgCount"] == "1" && probe["hl"] == "true"
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        XCTAssertEqual(readCurrentProbe(in: app)["kbH"], "0", "TC7: Small image note opens without keyboard")
        let d4Word = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.28, dy: 0.04))
        d4Word.tap()
        _ = try waitForProbe(in: app, description: "TC7 D4 tap reveals keyboard") { probe in
            (Int(probe["kbH"] ?? "0") ?? 0) > 100
        }
        d4Word.doubleTap()
        _ = try waitForProbe(in: app, description: "TC7 D4 double-tap shows menu") { probe in
            probe["hl"] == "true" && probe["menu"] == "true"
        }
        try XCTUnwrap(findMenuAction("Paste", in: app)).tap()
        let d4After = try waitForProbe(in: app, description: "TC7 D4 paste replaces Hello once and preserves small image") { probe in
            probe["firstLine"] == "Small PASTE-中文-123🙂"
        }
        XCTAssertEqual(occurrences(of: "PASTE-中文-123🙂", in: d4After["firstLine"] ?? ""), 1)
        XCTAssertEqual(d4After["imgCount"], "1")
        saveShot(named: "tc7-d4-after-paste.png")
    }

    /// TC10: Rich paste (C2), Save & Close, and reopen preserves text, image order, and Unicode.
    @MainActor
    func testRichPasteSaveAndReopenPreservesContent() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-room-notes"]
        app.launchEnvironment["CTRLX_UITEST_CLIPBOARD_MODE"] = "rich"
        app.launch()

        openNote(id: Self.d2ID, in: app)
        let editor = app.textViews["agent-note-editor"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        _ = try waitForProbe(in: app, description: "TC10 D2 opened") { probe in
            probe["editor"] == "true" && probe["imgCount"] == "1" && probe["hl"] == "true"
        }

        let topWord = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.28, dy: 0.04))
        topWord.tap()
        _ = try waitForProbe(in: app, description: "TC10 tap clears select-all") { probe in
            (Int(probe["kbH"] ?? "0") ?? 0) > 100
        }
        topWord.doubleTap()
        _ = try waitForProbe(in: app, description: "TC10 menu appears for rich paste") { probe in
            probe["menu"] == "true"
        }
        try XCTUnwrap(findMenuAction("Paste", in: app)).tap()
        let pastedProbe = try waitForProbe(in: app, description: "TC10 rich paste adds second image") { probe in
            probe["imgCount"] == "2" && probe["prefix"]?.contains("CLIP-HEAD") == true
        }
        XCTAssertEqual(pastedProbe["tk2"], "true")
        saveShot(named: "tc10-d2-after-rich-paste.png")

        // Save & Close
        let saveButton = app.buttons["agent-note-editor-save"].firstMatch
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5))
        saveButton.tap()
        _ = try waitForProbe(in: app, description: "TC10 sheet closed after save") { probe in
            probe["sheet"] == "false" && (Int(probe["saves"] ?? "0") ?? 0) >= 1
        }

        // Reopen Notes sheet & reopen D2 to confirm persistence
        let reopenButton = app.buttons["ui-test-reopen-notes"].firstMatch
        XCTAssertTrue(reopenButton.waitForExistence(timeout: 5))
        reopenButton.tap()
        openNote(id: Self.d2ID, in: app)
        let reopenedProbe = try waitForProbe(in: app, description: "TC10 reopened D2 retains both images") { probe in
            probe["editor"] == "true" && probe["imgCount"] == "2" && probe["hl"] == "true"
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        let settled = readCurrentProbe(in: app)
        XCTAssertEqual(settled["kbH"], "0")
        XCTAssertEqual(reopenedProbe["imgCount"], "2")
        XCTAssertTrue(settled["prefix"]?.contains("CLIP-HEAD") == true)
        XCTAssertTrue(settled["suffix"]?.hasSuffix("END") == true)
        saveShot(named: "tc10-d2-reopened.png")
    }

    /// TC11 (P2-2): Interactive Sheet pull-down exercises RoomNotesSheetDismissal,
    /// endEditing(true) / resignFirstResponder(), first-save failure draft retention,
    /// keyboard recovery on re-focus, retry pull-down save success, and unmodified pull-down close.
    @MainActor
    func testSheetPullDownSaveFailurePreservesDraftRestoresKeyboardAndRetries() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-room-notes"]
        app.launchEnvironment["CTRLX_UITEST_CLIPBOARD_TEXT"] = "PASTE-中文-123🙂"
        app.launchEnvironment["CTRLX_UITEST_FAIL_FIRST_SAVE"] = "1"
        app.launch()

        openNote(id: Self.d2ID, in: app)
        let editor = app.textViews["agent-note-editor"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        _ = try waitForProbe(in: app, description: "TC11 D2 opened with image") { probe in
            probe["editor"] == "true" && probe["imgCount"] == "1" && probe["hl"] == "true"
        }
        XCTAssertEqual(readCurrentProbe(in: app)["kbH"], "0")

        // Tap text line to reveal keyboard and edit draft.
        let topLine = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.04))
        topLine.tap()
        _ = try waitForProbe(in: app, description: "TC11 tap reveals keyboard for edit") { probe in
            (Int(probe["kbH"] ?? "0") ?? 0) > 100 && probe["fr"] == "true"
        }
        editor.typeText(" 首次修改")
        _ = try waitForProbe(in: app, description: "TC11 first edit recorded") { probe in
            probe["firstLine"]?.contains("首次修改") == true
        }

        // First interactive Sheet pull-down triggers RoomNotesSheetDismissal -> endEditing(true) -> save failure.
        pullDownNotesSheet(in: app)
        let failedProbe = try waitForProbe(in: app, description: "TC11 pull-down hit first save failure and ended editing") { probe in
            probe["attempts"] == "1" && probe["kbH"] == "0" && probe["editable"] == "true"
        }
        XCTAssertEqual(failedProbe["sheet"], "true", "TC11: Failed save must keep sheet presented")
        XCTAssertEqual(failedProbe["saves"], "0", "TC11: First save attempt must not succeed")
        XCTAssertEqual(failedProbe["imgCount"], "1", "TC11: Image must remain intact after failed save")
        XCTAssertTrue(failedProbe["firstLine"]?.contains("首次修改") == true, "TC11: Draft must survive save failure")
        XCTAssertTrue(app.staticTexts["Isolated save failure"].waitForExistence(timeout: 4))
        saveShot(named: "tc11-pulldown-save-failed.png")

        // Refocus after endEditing(true) + re-enable: software keyboard must reappear and accept more input.
        topLine.tap()
        _ = try waitForProbe(in: app, description: "TC11 refocus restores software keyboard after failed pull-down") { probe in
            (Int(probe["kbH"] ?? "0") ?? 0) > 100 && probe["fr"] == "true"
        }
        editor.typeText(" 重试成功")
        _ = try waitForProbe(in: app, description: "TC11 retry edit recorded") { probe in
            probe["firstLine"]?.contains("重试成功") == true
        }

        // Second interactive Sheet pull-down saves successfully and dismisses sheet.
        pullDownNotesSheet(in: app)
        let dismissedProbe = try waitForProbe(in: app, description: "TC11 second pull-down saves and dismisses sheet") { probe in
            probe["sheet"] == "false" && probe["attempts"] == "2" && probe["saves"] == "1"
        }
        XCTAssertEqual(dismissedProbe["sheet"], "false")

        // Reopen Notes sheet & D2 to confirm persisted edits and clean pull-down from keyboard-suppressed state.
        let reopenButton = app.buttons["ui-test-reopen-notes"].firstMatch
        XCTAssertTrue(reopenButton.waitForExistence(timeout: 5))
        reopenButton.tap()
        openNote(id: Self.d2ID, in: app)
        let reopenedProbe = try waitForProbe(in: app, description: "TC11 reopened D2 preserves edits and image") { probe in
            probe["editor"] == "true"
                && probe["imgCount"] == "1"
                && probe["hl"] == "true"
                && probe["firstLine"]?.contains("首次修改") == true
                && probe["firstLine"]?.contains("重试成功") == true
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        XCTAssertEqual(readCurrentProbe(in: app)["kbH"], "0")
        XCTAssertEqual(reopenedProbe["imgCount"], "1")
        saveShot(named: "tc11-pulldown-reopened.png")

        // Sibling check: pull-down directly from initial keyboard-suppressed state closes cleanly without extra writes.
        pullDownNotesSheet(in: app)
        let cleanCloseProbe = try waitForProbe(in: app, description: "TC11 clean pull-down closes sheet") { probe in
            probe["sheet"] == "false"
        }
        XCTAssertEqual(cleanCloseProbe["saves"], "1")
    }

    /// TC13: Rotating a live iPhone sheet to landscape while the software keyboard is
    /// visible must resize images, preserve selection, keep the editor viewport visibly
    /// tall and hittable during typing, preserve landscape New Note / multi-image viewing,
    /// and restore portrait cleanly.
    @MainActor
    func testLandscapeRotationKeepsEditorVisibleEditableAndPreservesSelection() throws {
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }

        let app = launchNotesHost(clipboardText: "PASTE-中文-123🙂")
        openNote(id: Self.d2ID, in: app)

        let editor = app.textViews["agent-note-editor"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        let portraitEntry = try waitForProbe(in: app, description: "TC13 D2 opened in portrait") { probe in
            probe["editor"] == "true" && probe["imgCount"] == "1" && probe["hl"] == "true"
        }
        let portraitImgW = Int(portraitEntry["maxImgW"] ?? "0") ?? 0
        XCTAssertGreaterThan(portraitImgW, 200)

        let helloPt = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.28, dy: 0.04))
        helloPt.tap()
        _ = try waitForProbe(in: app, description: "TC13 portrait tap reveals keyboard") { probe in
            (Int(probe["kbH"] ?? "0") ?? 0) > 100
        }
        helloPt.doubleTap()
        let selectedPortrait = try waitForProbe(in: app, description: "TC13 portrait double-tap selects Hello") { probe in
            probe["sel"] == "6,5" && probe["hl"] == "true" && probe["menu"] == "true"
        }
        XCTAssertEqual(selectedPortrait["tk2"], "true")

        // Rotate to landscape with keyboard visible and verify editor viewport stays visible & hittable.
        XCUIDevice.shared.orientation = .landscapeLeft
        let landscapeStable = try waitForProbe(in: app, timeout: 10, description: "TC13 landscape layout resized image with visible editor") { probe in
            let imgW = Int(probe["maxImgW"] ?? "0") ?? 0
            let kbH = Int(probe["kbH"] ?? "0") ?? 0
            let bH = Int(probe["bH"] ?? "0") ?? 0
            return imgW > portraitImgW + 150 && kbH > 100 && bH >= 44
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        let settledLandscape = readCurrentProbe(in: app)
        saveShot(named: "tc13-landscape-stable.png")
        let landscapeBH = Int(settledLandscape["bH"] ?? "0") ?? 0
        XCTAssertEqual(settledLandscape["tk2"], "true", "TC13: Must stay on TextKit 2 after rotation")
        XCTAssertEqual(settledLandscape["sel"], "6,5", "TC13: Rotation must preserve selection")
        XCTAssertEqual(settledLandscape["hl"], "true", "TC13: Selection highlight must stay visible in landscape")
        XCTAssertGreaterThanOrEqual(landscapeBH, 44, "TC13: Landscape editor height must remain visible above keyboard (bH=\(landscapeBH))")
        XCTAssertGreaterThanOrEqual(editor.frame.height, 44, "TC13: Landscape editor accessibility frame must be visible (frame=\(editor.frame))")
        XCTAssertTrue(editor.isHittable, "TC13: Landscape editor must remain hittable")
        XCTAssertTrue(app.buttons["agent-note-editor-save"].firstMatch.isHittable, "TC13: Save & Close must remain accessible above keyboard")
        XCTAssertGreaterThan(Int(landscapeStable["maxImgW"] ?? "0") ?? 0, portraitImgW + 150)

        // Type in landscape via software keyboard and confirm visible viewport & text replacement.
        let zKey = app.keyboards.keys["z"].firstMatch
        if zKey.exists, zKey.isHittable {
            zKey.tap()
        } else {
            editor.typeText("z")
        }
        let landscapeTyped = try waitForProbe(in: app, description: "TC13 landscape typing updates selected word") { probe in
            probe["firstLine"]?.lowercased() == "begin z 中文"
        }
        saveShot(named: "tc13-landscape-typed.png")
        XCTAssertGreaterThanOrEqual(Int(landscapeTyped["bH"] ?? "0") ?? 0, 44, "TC13: Editor must stay visible while typing in landscape")
        XCTAssertTrue(editor.isHittable)
        XCTAssertEqual(landscapeTyped["imgCount"], "1")
        XCTAssertEqual(landscapeTyped["tk2"], "true")

        // Rotate back to portrait and verify text, image width, and portrait height restore cleanly.
        XCUIDevice.shared.orientation = .portrait
        let restoredPortrait = try waitForProbe(in: app, timeout: 10, description: "TC13 portrait restored after landscape typing") { probe in
            let imgW = Int(probe["maxImgW"] ?? "0") ?? 0
            let bH = Int(probe["bH"] ?? "0") ?? 0
            return imgW > 200 && imgW <= portraitImgW + 10 && bH >= 150
        }
        XCTAssertEqual(restoredPortrait["firstLine"]?.lowercased(), "begin z 中文")
        XCTAssertEqual(restoredPortrait["imgCount"], "1")
        XCTAssertEqual(restoredPortrait["tk2"], "true")
        saveShot(named: "tc13-portrait-restored.png")

        // Sibling paths in landscape (fresh launch): D3 opened directly in landscape (no keyboard)
        // and New Note D5 opened in landscape (immediate keyboard).
        let landscapeApp = launchNotesHost(clipboardText: "PASTE-中文-123🙂")
        XCUIDevice.shared.orientation = .landscapeLeft
        openNote(id: Self.d3ID, in: landscapeApp)
        let landscapeEditor = landscapeApp.textViews["agent-note-editor"].firstMatch
        XCTAssertTrue(landscapeEditor.waitForExistence(timeout: 8))
        let landscapeD3 = try waitForProbe(in: landscapeApp, timeout: 10, description: "TC13 landscape D3 opens without keyboard and tall viewport") { probe in
            probe["editor"] == "true" && probe["imgCount"] == "6" && probe["hl"] == "true" && (Int(probe["maxImgW"] ?? "0") ?? 0) > portraitImgW + 150
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        let settledD3 = readCurrentProbe(in: landscapeApp)
        XCTAssertEqual(settledD3["kbH"], "0")
        XCTAssertGreaterThan(Int(settledD3["bH"] ?? "0") ?? 0, 200)
        XCTAssertTrue(landscapeEditor.isHittable)
        XCTAssertEqual(landscapeD3["tk2"], "true")

        landscapeApp.buttons["agent-note-header-new"].firstMatch.tap()
        let landscapeNew = try waitForProbe(in: landscapeApp, description: "TC13 landscape New Note opens with visible editor above keyboard") { probe in
            probe["editor"] == "true" && probe["textLen"] == "0" && (Int(probe["kbH"] ?? "0") ?? 0) > 100 && (Int(probe["bH"] ?? "0") ?? 0) >= 44
        }
        XCTAssertTrue(landscapeEditor.isHittable)
        XCTAssertEqual(landscapeNew["tk2"], "true")
    }

    /// TC13 / P3-3: Full landscape toolbar (Pin, active Reminder date + Clear, Add Images,
    /// Copy, Send to Terminal, Delete, Previous Status, Pending Acceptance, Save & Close)
    /// must stay non-overlapping and untruncated across keyboard-hidden, keyboard-visible,
    /// and save/reopen states while keeping the editor viewport tall and hittable.
    @MainActor
    func testLandscapeFullToolbarNoOverlapOrTruncation() throws {
        defer { XCUIDevice.shared.orientation = .portrait }

        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-room-notes"]
        app.launchEnvironment["CTRLX_UITEST_CLIPBOARD_TEXT"] = "PASTE-中文-123🙂"
        app.launchEnvironment["CTRLX_UITEST_FULL_TOOLBAR"] = "1"
        app.launch()

        openNote(id: Self.d2ID, in: app)
        let editor = app.textViews["agent-note-editor"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        _ = try waitForProbe(in: app, description: "TC13 full-toolbar D2 opened in portrait") { probe in
            probe["editor"] == "true" && probe["imgCount"] == "1" && probe["hl"] == "true"
        }
        let statusBtn = app.buttons["agent-note-editor-done"].firstMatch
        let saveBtn = app.buttons["agent-note-editor-save"].firstMatch
        let portraitDateEl = app.descendants(matching: .any)["agent-note-reminder-date"].firstMatch
        XCTAssertTrue(statusBtn.waitForExistence(timeout: 5))
        XCTAssertTrue(saveBtn.waitForExistence(timeout: 5))
        XCTAssertTrue(portraitDateEl.waitForExistence(timeout: 5))
        let portraitStatusWidth = statusBtn.frame.width
        let portraitSaveWidth = saveBtn.frame.width
        let portraitDateWidth = portraitDateEl.frame.width
        XCTAssertGreaterThan(portraitStatusWidth, 160, "Expected full Pending Acceptance pill width in portrait")
        XCTAssertGreaterThan(portraitSaveWidth, 110, "Expected full Save & Close width in portrait")
        XCTAssertGreaterThan(portraitDateWidth, 100, "Expected full reminder date pill width in portrait")

        func assertLandscapeToolbarClean(label: String) {
            let back = app.buttons["agent-note-back"].firstMatch
            let pin = app.buttons["agent-note-editor-pin"].firstMatch
            let reminderDate = app.descendants(matching: .any)["agent-note-reminder-date"].firstMatch
            let reminderClear = app.buttons["agent-note-reminder-clear"].firstMatch
            let headerNew = app.buttons["agent-note-header-new"].firstMatch
            let headerClose = app.buttons["agent-note-close"].firstMatch
            let addImages = app.descendants(matching: .any)["agent-note-add-images"].firstMatch
            let copyBtn = app.buttons["agent-note-editor-copy"].firstMatch
            let sendBtn = app.buttons["agent-note-editor-send"].firstMatch
            let deleteBtn = app.buttons["agent-note-editor-delete"].firstMatch
            let revertBtn = app.buttons["agent-note-editor-revert-status"].firstMatch

            for el in [back, pin, reminderDate, reminderClear, headerNew, headerClose, addImages, copyBtn, sendBtn, deleteBtn, revertBtn, statusBtn, saveBtn] {
                XCTAssertTrue(el.exists && el.isHittable, "\(label): \(el.identifier) must exist and be hittable")
            }
            // Top bar non-overlap: Back -> Pin -> Reminder date -> Clear -> New -> Close
            XCTAssertLessThanOrEqual(back.frame.maxX, pin.frame.minX + 1, "\(label): back overlaps pin")
            XCTAssertLessThanOrEqual(pin.frame.maxX, reminderDate.frame.minX + 1, "\(label): pin overlaps reminder date")
            XCTAssertLessThanOrEqual(reminderDate.frame.maxX, reminderClear.frame.minX + 1, "\(label): reminder date overlaps clear")
            XCTAssertLessThanOrEqual(reminderClear.frame.maxX, headerNew.frame.minX + 1, "\(label): reminder clear overlaps new")
            XCTAssertLessThanOrEqual(headerNew.frame.maxX, headerClose.frame.minX + 1, "\(label): new overlaps close")

            // Bottom bar non-overlap: Add -> Copy -> Send -> Delete -> Revert -> Status -> Save & Close
            XCTAssertLessThanOrEqual(addImages.frame.maxX, copyBtn.frame.minX + 1, "\(label): add overlaps copy")
            XCTAssertLessThanOrEqual(copyBtn.frame.maxX, sendBtn.frame.minX + 1, "\(label): copy overlaps send")
            XCTAssertLessThanOrEqual(sendBtn.frame.maxX, deleteBtn.frame.minX + 1, "\(label): send overlaps delete")
            XCTAssertLessThanOrEqual(deleteBtn.frame.maxX, revertBtn.frame.minX + 1, "\(label): delete overlaps revert")
            XCTAssertLessThanOrEqual(revertBtn.frame.maxX, statusBtn.frame.minX + 1, "\(label): revert overlaps status")
            XCTAssertLessThanOrEqual(statusBtn.frame.maxX, saveBtn.frame.minX + 1, "\(label): status overlaps save")

            // No width compression or truncation of Pending Acceptance / Save & Close.
            XCTAssertGreaterThanOrEqual(
                statusBtn.frame.width,
                portraitStatusWidth - 10,
                "\(label): Pending Acceptance width shrank from \(portraitStatusWidth) to \(statusBtn.frame.width)"
            )
            XCTAssertGreaterThanOrEqual(
                saveBtn.frame.width,
                portraitSaveWidth - 6,
                "\(label): Save & Close width shrank from \(portraitSaveWidth) to \(saveBtn.frame.width)"
            )
            XCTAssertGreaterThanOrEqual(
                reminderDate.frame.width,
                portraitDateWidth - 2,
                "\(label): Reminder date width shrank from \(portraitDateWidth) to \(reminderDate.frame.width)"
            )
        }

        // 1. Rotate directly to landscape (keyboard hidden).
        XCUIDevice.shared.orientation = .landscapeLeft
        _ = try waitForProbe(in: app, timeout: 10, description: "TC13 full-toolbar rotated to landscape") { probe in
            (Int(probe["maxImgW"] ?? "0") ?? 0) > 500 && (Int(probe["bH"] ?? "0") ?? 0) > 200
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        saveShot(named: "tc13-full-toolbar-direct.png")
        assertLandscapeToolbarClean(label: "direct-landscape")

        // 2. Tap editor to reveal landscape keyboard, verify Copy toast + full toolbar + visible editor.
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.10)).tap()
        let kbProbe = try waitForProbe(in: app, description: "TC13 full-toolbar landscape keyboard visible") { probe in
            (Int(probe["kbH"] ?? "0") ?? 0) > 100 && (Int(probe["bH"] ?? "0") ?? 0) >= 44
        }
        XCTAssertTrue(editor.isHittable)
        XCTAssertEqual(kbProbe["tk2"], "true")
        saveShot(named: "tc13-full-toolbar-keyboard.png")
        assertLandscapeToolbarClean(label: "keyboard-landscape")

        // Sibling check: Copy feedback capsule remains visible (not clipped) in compact landscape.
        app.buttons["agent-note-editor-copy"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["agent-note-copy-feedback"].firstMatch.waitForExistence(timeout: 3))

        // 3. Edit, save via Save & Close, reopen in landscape, verify content & clean toolbar again.
        editor.typeText("R8")
        _ = try waitForProbe(in: app, description: "TC13 full-toolbar edit recorded") { probe in
            probe["firstLine"]?.contains("R8") == true
        }
        saveBtn.tap()
        _ = try waitForProbe(in: app, description: "TC13 full-toolbar saved and closed") { probe in
            probe["sheet"] == "false" && probe["saves"] == "1"
        }

        let reopenButton = app.buttons["ui-test-reopen-notes"].firstMatch
        XCTAssertTrue(reopenButton.waitForExistence(timeout: 5))
        reopenButton.tap()
        openNote(id: Self.d2ID, in: app)
        let reopened = try waitForProbe(in: app, description: "TC13 full-toolbar reopened in landscape") { probe in
            probe["editor"] == "true"
                && probe["imgCount"] == "1"
                && probe["firstLine"]?.contains("R8") == true
                && (Int(probe["bH"] ?? "0") ?? 0) > 200
        }
        XCTAssertEqual(reopened["kbH"], "0")
        saveShot(named: "tc13-full-toolbar-reopened.png")
        assertLandscapeToolbarClean(label: "reopened-landscape")
    }

    // MARK: - Helpers

    @MainActor
    private func pullDownNotesSheet(in app: XCUIApplication) {
        let backButton = app.buttons["agent-note-back"].firstMatch
        XCTAssertTrue(backButton.waitForExistence(timeout: 5), "Expected sheet header back button for pull-down")
        let headerY = backButton.frame.midY
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
            .withOffset(CGVector(dx: 0, dy: headerY))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.88))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    private func occurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        return haystack.components(separatedBy: needle).count - 1
    }

    @MainActor
    private func launchNotesHost(clipboardText: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-room-notes"]
        app.launchEnvironment["CTRLX_UITEST_CLIPBOARD_TEXT"] = clipboardText
        app.launch()
        return app
    }

    @MainActor
    private func openNote(id: String, in app: XCUIApplication) {
        let card = app.descendants(matching: .any)["agent-note-open-\(id)"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10), "Expected note card agent-note-open-\(id)")
        card.tap()
    }

    @MainActor
    private func findMenuAction(_ title: String, in app: XCUIApplication) -> XCUIElement? {
        if app.menuItems[title].exists {
            return app.menuItems[title]
        }
        if app.buttons[title].exists {
            return app.buttons[title]
        }
        return nil
    }

    @MainActor
    private func readCurrentProbe(in app: XCUIApplication) -> [String: String] {
        let el = app.descendants(matching: .any)["ui-test-room-notes-probe"].firstMatch
        guard el.exists, let raw = el.value as? String else { return [:] }
        return parseProbe(raw)
    }

    @MainActor
    private func waitForProbe(
        in app: XCUIApplication,
        timeout: TimeInterval = 8,
        description: String,
        predicate: ([String: String]) -> Bool
    ) throws -> [String: String] {
        let el = app.descendants(matching: .any)["ui-test-room-notes-probe"].firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        var lastRaw = "<missing>"
        while Date() < deadline {
            if el.exists, let raw = el.value as? String {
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
            result[String(pair[..<eq])] = String(pair[pair.index(after: eq)...])
        }
        return result
    }

    @MainActor
    private func saveShot(named filename: String) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = filename
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let dir = ProcessInfo.processInfo.environment["CTRLX_UITEST_SCREENSHOT_DIR"], !dir.isEmpty else { return }
        let url = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try? shot.pngRepresentation.write(to: url.appendingPathComponent(filename))
    }
}
