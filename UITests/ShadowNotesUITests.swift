import XCTest

/// End-to-end checks against the real app, always in a throwaway workspace (never the user's notebooks).
final class ShadowNotesUITests: XCTestCase {
    var app: XCUIApplication!
    var workspace: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ShadowNotesUITest-\(UUID().uuidString)")
        app = launch()
    }

    override func tearDownWithError() throws {
        app.terminate()
        try? FileManager.default.removeItem(at: workspace)
    }

    private func launch(appearance: String = "light") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["SHADOWNOTES_WORKSPACE"] = workspace.path
        app.launchArguments += ["-appearance", appearance, "-welcomeDismissed", "YES", "-showMenuBarIcon", "NO", "-agentsEnabled", "NO", "-ApplePersistenceIgnoreState", "YES"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 20), "The main window should open")
        return app
    }

    /// Finds an element by its spoken name, whatever control type the system reports.
    private func named(_ name: String) -> XCUIElement { app.descendants(matching: .any)[name].firstMatch }
    private func containing(_ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR title CONTAINS %@ OR value CONTAINS %@", text, text, text)).firstMatch
    }
    private var body: XCUIElement { app.textViews["Note body"] }

    func testPaperInBothAppearances() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        let title = named("Note title")
        title.click()
        title.typeText("Field notes from the coast\r")
        body.click()
        body.typeText("# North beach\rAt first light the tide left a line of clear shells along the sand.\r\r- Sketch the cove\r- Check the tide tables")
        XCTAssertTrue(containing("Saved").waitForExistence(timeout: 8))
        for mode in ["light", "dark"] {
            app.terminate()
            app = launch(appearance: mode)
            XCTAssertTrue(containing("clear shells").waitForExistence(timeout: 10))
            let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
            shot.name = mode
            shot.lifetime = .keepAlways
            add(shot)
        }
    }

    func testFirstLaunchOpensEditableNote() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10), "First launch should open straight into a note")
        body.click()
        body.typeText("Hello from the UI test")
        XCTAssertTrue((body.value as? String ?? "").contains("Hello from the UI test"))
    }

    func testCreateNoteFindItBySearchAndKeepItAfterRelaunch() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeKey("n", modifierFlags: .command)
        let title = named("Note title")
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.click()
        title.typeText("Quarterly zebra plan\r")
        body.click()
        body.typeText("# Stripes\r- savannah logistics\rsecond item")
        // The system may capitalise the first word of a line (a Keyboard setting on this Mac), so compare without case.
        XCTAssertTrue((body.value as? String ?? "").lowercased().contains("savannah logistics"))
        XCTAssertFalse((body.value as? String ?? "").contains("# "), "the heading shortcut should be applied, not left as text")
        XCTAssertTrue(containing("Saved").waitForExistence(timeout: 6))

        app.typeKey("f", modifierFlags: [.command, .option])
        let search = app.textFields["Search all notes"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.typeText("savannah")
        XCTAssertTrue(app.staticTexts["1 result"].waitForExistence(timeout: 8))

        app.terminate()
        app = launch()
        XCTAssertTrue(containing("Quarterly zebra plan").waitForExistence(timeout: 10), "The note should survive a relaunch")
    }

    func testNewBoardFromTemplate() throws {
        app.typeKey("n", modifierFlags: [.command, .option])
        XCTAssertTrue(app.buttons["Create"].waitForExistence(timeout: 5))
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Mind Map'")).firstMatch.click()
        app.buttons["Create"].click()
        XCTAssertTrue(named("Card color").waitForExistence(timeout: 8), "The board workspace should open")
        XCTAssertTrue(named("Arrange").exists)
    }

    func testSettingsShowsConnectedAgents() throws {
        app.typeKey(",", modifierFlags: .command)
        let tab = app.buttons["Connected Agents"]
        XCTAssertTrue(tab.waitForExistence(timeout: 8))
        tab.click()
        XCTAssertTrue(app.menuButtons["Add Agent…"].waitForExistence(timeout: 5))
        XCTAssertFalse(containing("Verified and connected").exists)
    }

    func testMoveToTrashAndUndo() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        body.click()
        body.typeText("Disposable thought")
        app.typeKey(.delete, modifierFlags: .command)
        XCTAssertFalse(app.buttons["Undo"].waitForExistence(timeout: 1), "⌘⌫ while typing must edit the text, not trash the note")
        XCTAssertFalse((body.value as? String ?? "").contains("Disposable"))
        body.typeText("Second thought")
        app.menuBars.menuBarItems["Item"].click()
        app.menuBars.menuItems["Move to Trash"].click()
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        undo.click()
        XCTAssertFalse(undo.waitForExistence(timeout: 1))
    }
}
