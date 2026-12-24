import XCTest

/// End-to-end checks against the real app, always in a throwaway workspace (never the user's notebooks).
final class ShadowNotesUITests: XCTestCase {
    var app: XCUIApplication!
    var workspace: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ShadowNotesUITest-\(UUID().uuidString)")
        app = XCUIApplication()
        app.launchEnvironment["SHADOWNOTES_WORKSPACE"] = workspace.path
        app.launchArguments += ["-welcomeDismissed", "YES", "-showMenuBarIcon", "NO", "-ApplePersistenceIgnoreState", "YES"]
        app.launch()
    }

    override func tearDownWithError() throws {
        app.terminate()
        try? FileManager.default.removeItem(at: workspace)
    }

    func testFirstLaunchOpensEditableNote() throws {
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        let body = app.textViews["Note body"]
        XCTAssertTrue(body.waitForExistence(timeout: 10), "First launch should open straight into a note")
        body.click()
        body.typeText("Hello from the UI test")
        XCTAssertTrue((body.value as? String ?? "").contains("Hello from the UI test"))
    }

    func testCreateNoteTypeAndFindItBySearch() throws {
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15))
        app.typeKey("n", modifierFlags: .command)
        let title = app.textFields["Note title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.click()
        title.typeText("Quarterly zebra plan\n")
        let body = app.textViews["Note body"]
        body.typeText("Stripes and savannah logistics.")
        sleep(2)   // autosave debounce
        app.typeKey("f", modifierFlags: [.command, .option])
        let search = app.textFields["Search all notes"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.typeText("savannah")
        XCTAssertTrue(app.staticTexts["1 result"].waitForExistence(timeout: 8))
    }

    func testNewBoardFromTemplate() throws {
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15))
        app.typeKey("n", modifierFlags: [.command, .option])
        let create = app.buttons["Create"]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        app.buttons.containing(NSPredicate(format: "label CONTAINS 'Mind Map'")).firstMatch.click()
        create.click()
        XCTAssertTrue(app.staticTexts["Mind Map"].waitForExistence(timeout: 8))
    }

    func testSettingsShowsConnectedAgents() throws {
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15))
        app.typeKey(",", modifierFlags: .command)
        let tab = app.buttons["Connected Agents"]
        XCTAssertTrue(tab.waitForExistence(timeout: 8))
        tab.click()
        XCTAssertTrue(app.buttons.containing(NSPredicate(format: "label CONTAINS 'Add Agent'")).firstMatch.waitForExistence(timeout: 5))
    }
}
