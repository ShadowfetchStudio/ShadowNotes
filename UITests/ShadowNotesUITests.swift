import notify
import XCTest
import AppKit

/// End-to-end checks against the real app, always in a throwaway workspace (never the user's notebooks).
final class ShadowNotesUITests: XCTestCase {
    var app: XCUIApplication!
    var workspace: URL!

    private let env = ProcessInfo.processInfo.environment
    private var suffix: String { env["SHADOWNOTES_QA_SUFFIX"] ?? "" }
    private var folder: URL!
    private var activationObserver: NSObjectProtocol?
    private var fixtures: URL { folder.appendingPathComponent("Fixtures", isDirectory: true) }

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard suffix.hasPrefix(".QA") else { throw FixtureError.unsafeBundle }
        let fm = FileManager.default
        let base = fm.temporaryDirectory
        folder = base.appendingPathComponent("ShadowNotesUITest-\(UUID().uuidString)")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        workspace = folder.appendingPathComponent("library")
        for directory in ["library", "home/Library/Caches", "tmp", "Fixtures"] {
            try fm.createDirectory(at: folder.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        print("Synthetic test: \(name) \(folder.path)")
        let observedID = "studio.shadowfetch.ShadowNotes" + suffix
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main
        ) { event in
            guard let lost = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  lost.bundleIdentifier == observedID else { return }
            print("SNDEACTIVATED \(lost.processIdentifier) \(Date().timeIntervalSince1970)")
            fflush(stdout)
        }
        app = launch()
    }

    override func tearDownWithError() throws {
        app?.terminate()
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        if let folder, folder.lastPathComponent.hasPrefix("ShadowNotesUITest-") {
            try FileManager.default.removeItem(at: folder)
        }
    }

    private enum FixtureError: Error { case unsafeBundle, noWindow, captureFailed }

    private func launch(appearance: String = "light") -> XCUIApplication {
        let app = XCUIApplication()
        let home = folder.appendingPathComponent("home").path
        let socket = workspace.appendingPathComponent("agent.sock").path
        app.launchEnvironment = [
            "SHADOWNOTES_WORKSPACE": workspace.path, "SHADOWNOTES_DISABLE_PET": "1",
            "SHADOWNOTES_TOKEN": "", "SHADOWNOTES_SOCKET": socket,
            "CFFIXED_USER_HOME": home, "HOME": home, "TMPDIR": folder.appendingPathComponent("tmp").path + "/"
        ]
        app.launchArguments += ["-appearance", appearance, "-showMenuBarIcon", name.contains("testPointerQuickCapture") ? "YES" : "NO", "-agentsEnabled", "NO",
                                "-agentHTTPEnabled", "NO", "-petEnabled", "NO", "-ApplePersistenceIgnoreState", "YES"]
        if !name.contains("testCaptureFromCompanion") { app.launchArguments += ["-captureShortcutEnabled", "NO"] }
        if name.contains("testWindowGeometry") {
            // The QA bundle and home are unique. Allow normal window restoration in this fixture.
            if let i = app.launchArguments.firstIndex(of: "-ApplePersistenceIgnoreState") {
                app.launchArguments.removeSubrange(i...i+1)
            }
        }
        if name.contains("testPetWindow") {
            app.launchEnvironment["SHADOWNOTES_DISABLE_PET"] = nil
            if let i = app.launchArguments.firstIndex(of: "-petEnabled") { app.launchArguments.removeSubrange(i...i+1) }
        }
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 20), "The main window should open")
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("ShadowNotes.sqlite").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("Caches").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: socket))
        return app
    }

    /// Window-only capture works on secondary displays with negative origins.
    /// Never fall back to a screenshot of the desktop or another application.
    private func capture(_ name: String) throws {
        let owners = NSRunningApplication.runningApplications(withBundleIdentifier: "studio.shadowfetch.ShadowNotes" + suffix)
        guard owners.count == 1, let owner = owners.first,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let window = windows.first(where: {
                  guard ($0["kCGWindowOwnerPID"] as? Int32) == owner.processIdentifier,
                        let bounds = $0["kCGWindowBounds"] as? [String: Any],
                        let width = bounds["Width"] as? CGFloat, let level = $0["kCGWindowLayer"] as? Int else { return false }
                  if name.hasPrefix("capture-") { return width == 400 && [0, NSWindow.Level.floating.rawValue].contains(level) }
                  if name == "pet-window" { return width <= 160 && level == NSWindow.Level.floating.rawValue }
                  return level == 0 && width > 250 && (bounds["Height"] as? CGFloat ?? 0) > 90
              }), let id = window["kCGWindowNumber"] as? Int else { throw FixtureError.noWindow }
        print("Captured \(name) \(window["kCGWindowBounds"] ?? "")")
        if env["SHADOWNOTES_CAPTURE_RELAY"] == "YES" {
            // A sandboxed runner may not capture pixels from another process.
            // The acceptance harness validates this exact window and acknowledges
            // only a successfully decoded PNG. No desktop-wide screenshot.
            let key = "studio.shadowfetch.ShadowNotes.QA.capture." + UUID().uuidString
            var token: Int32 = 0, changed: Int32 = 0
            guard notify_register_check(key, &token) == NOTIFY_STATUS_OK else { throw FixtureError.captureFailed }
            defer { notify_cancel(token) }
            notify_check(token, &changed)
            print("SNWINDOW \(key) \(owner.processIdentifier) \(id) \(name)")
            fflush(stdout)
            let deadline = Date().addingTimeInterval(20)
            repeat {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                notify_check(token, &changed)
            } while changed == 0 && Date() < deadline
            guard changed != 0 else { throw FixtureError.captureFailed }
        } else {
            let url = folder.appendingPathComponent(name + ".png")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l", String(id), url.path]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0, let image = NSImage(contentsOf: url), image.size.width > 0 else {
                throw FixtureError.captureFailed
            }
            let shot = XCTAttachment(data: try Data(contentsOf: url), uniformTypeIdentifier: "public.png")
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + "-accessibility"
        tree.lifetime = .keepAlways
        add(tree)
    }

    private func typeLines(_ lines: [String]) {
        for (index, line) in lines.enumerated() {
            if index > 0 { app.typeKey(.return, modifierFlags: []) }
            if !line.isEmpty { app.typeText(line) }
        }
    }

    /// Finds an element by its spoken name, whatever control type the system reports.
    private func named(_ name: String) -> XCUIElement { app.descendants(matching: .any)[name].firstMatch }
    private func containing(_ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR title CONTAINS %@ OR value CONTAINS %@", text, text, text)).firstMatch
    }
    private var body: XCUIElement { app.textViews["Note body"] }

    private func value(_ text: String, in element: XCUIElement, timeout: TimeInterval = 10,
                       file: StaticString = #filePath, line: UInt = #line) {
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", text),
                                                                    object: element)], timeout: timeout)
        let actual = element.exists ? String(describing: element.value) : "missing element"
        XCTAssertEqual(result, .completed, "Expected \(text.debugDescription), found \(actual)",
                       file: file, line: line)
    }

    private func saved(file: StaticString = #filePath, line: UInt = #line) {
        value("Saved", in: app.staticTexts["Save status"].firstMatch, file: file, line: line)
    }

    private func eventually(_ explanation: String, timeout: TimeInterval = 8,
                            file: StaticString = #filePath, line: UInt = #line, _ condition: @escaping () -> Bool) {
        let predicate = NSPredicate { _, _ in condition() }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: app)], timeout: timeout)
        XCTAssertEqual(result, .completed, explanation, file: file, line: line)
    }

    private func menu(_ name: String, _ command: String, file: StaticString = #filePath, line: UInt = #line) {
        app.menuBars.menuBarItems[name].click()
        let item = app.menuBars.menuItems[command].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 4), file: file, line: line)
        XCTAssertTrue(item.isEnabled, file: file, line: line)
        item.click()
    }

    func testPointerNotebookSearchAndOpen() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("Cedar grove")
        saved()
        app.buttons["New Note"].firstMatch.click()
        value("\n", in: body)
        app.typeText("Loon lake")
        saved()
        let add = app.buttons["New Notebook"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(add.frame.width, 22)
        add.click()
        let name = app.textFields["Notebook name"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        // The field should select its default name ready for replacement.
        app.typeText("Summer")
        app.staticTexts["All Notes"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["Summer"].firstMatch.waitForExistence(timeout: 5))
        let note = app.staticTexts.matching(NSPredicate(format: "value BEGINSWITH %@", "Loon lake")).firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        note.rightClick()
        let move = app.windows.firstMatch.menus.menuItems["Move To"].firstMatch
        XCTAssertTrue(move.waitForExistence(timeout: 5))
        move.hover()
        let summer = move.descendants(matching: .menuItem)["Summer"].firstMatch
        XCTAssertTrue(summer.waitForExistence(timeout: 5))
        summer.click()
        app.staticTexts["Summer"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["1 item"].firstMatch.waitForExistence(timeout: 6))
        value("Loon lake\n", in: body)
        app.textFields["Search all notes"].firstMatch.click()
        app.typeText("Cedar")
        XCTAssertTrue(app.staticTexts["1 result"].waitForExistence(timeout: 6))
        let result = app.staticTexts.matching(NSPredicate(format: "value BEGINSWITH %@", "Cedar grove")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        result.click()
        value("Cedar grove\n", in: body)
        try capture("pointer-search")
        menu("ShadowNotes", "Quit ShadowNotes")
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 8))
        app = launch()
        value("Cedar grove\n", in: body)
        app.staticTexts["Summer"].firstMatch.click()
        value("Loon lake\n", in: body)
    }

    func testPointerQuickCapture() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("On the trail")
        saved()
        let url = URL(fileURLWithPath: try XCTUnwrap(env["SHADOWNOTES_COMPANION"]))
        XCTAssertEqual(url.lastPathComponent, "ShadowNotesUITestCompanion.app")
        let companion = XCUIApplication(url: url)
        companion.launchEnvironment = app.launchEnvironment
        companion.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
        companion.launch()
        defer { companion.terminate() }
        companion.activate()
        let previous = companion.textViews["Companion draft"].firstMatch
        XCTAssertTrue(previous.waitForExistence(timeout: 10))
        companion.typeText("Bird guide")
        value("Bird guide", in: previous)
        let status = app.statusItems["ShadowNotes Quick Capture"].firstMatch
        let field = app.textViews["Quick capture text"].firstMatch
        let save = app.buttons["Save to Inbox"].firstMatch
        for saveThis in [false, true] {
            XCTAssertTrue(status.waitForExistence(timeout: 8))
            // An XCUIElement.click on another process first activates the
            // owner, unlike clicking a real status item. Use a coordinate
            // relative to the frontmost app, after resolving the AX frame.
            let frame = status.frame
            XCTAssertTrue(frame.width >= 16 && frame.height >= 16)
            let start = previous.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let pointer = start.withOffset(CGVector(dx: frame.midX - previous.frame.midX, dy: frame.midY - previous.frame.midY))
            pointer.click()
            XCTAssertTrue(field.waitForExistence(timeout: 6))
            XCTAssertFalse(save.isEnabled)
            field.click()
            field.typeText(saveThis ? "Kestrel" : "Discard")
            value(saveThis ? "Kestrel" : "Discard", in: field)
            XCTAssertTrue(save.isEnabled)
            if saveThis { save.click() }
            else { app.buttons["Cancel"].firstMatch.click() }
            eventually("Close the menu bar panel") { !field.exists }
            XCTAssertTrue(companion.wait(for: .runningForeground, timeout: 5))
            companion.typeText(".")
        }
        value("Bird guide..", in: previous)
        app.activate()
        value("On the trail\n", in: body)
        app.staticTexts["Inbox"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["1 item"].waitForExistence(timeout: 5))
        value("Kestrel\n", in: body)
        app.staticTexts["All Notes"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["2 items"].waitForExistence(timeout: 5))
    }

    func testKeyboardTrashConfirmCancelAndRecover() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("Pine meadow")
        saved()
        let restore = app.menuBars.menuItems["Restore from Trash"].firstMatch
        XCTAssertFalse(restore.isEnabled)
        app.typeKey("l", modifierFlags: [.control, .command])
        app.typeKey(.delete, modifierFlags: .command)
        XCTAssertTrue(app.buttons["Undo"].firstMatch.waitForExistence(timeout: 6), "Move the note to Trash")
        let undo = app.buttons["Undo"].firstMatch
        let search = app.textFields["Search all notes"].firstMatch
        XCTAssertFalse(undo.frame.intersects(search.frame))
        XCTAssertFalse(body.exists)
        app.typeKey("t", modifierFlags: [.control, .command])
        eventually("The trashed item should be selected and restorable") { restore.isEnabled }
        XCTAssertFalse(app.menuBars.menuItems["Edit Title"].firstMatch.isEnabled)
        XCTAssertFalse(app.menuBars.menuItems["Move to Trash"].firstMatch.isEnabled)
        try capture("trash-selected")
        app.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(app.buttons["Cancel"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Delete"].firstMatch.isEnabled)
        XCTAssertTrue(containing("This can’t be undone").exists)
        try capture("confirm-delete")
        app.typeKey(.escape, modifierFlags: [])
        eventually("Cancel the permanent deletion") { !self.app.buttons["Cancel"].firstMatch.exists }
        XCTAssertTrue(restore.isEnabled)
        app.typeKey("r", modifierFlags: [.command, .shift])
        XCTAssertTrue(containing("Trash is empty").waitForExistence(timeout: 5))
        XCTAssertFalse(restore.isEnabled)
        app.typeKey("f", modifierFlags: [.command, .option])
        app.typeText("Pine")
        XCTAssertTrue(app.staticTexts["1 result"].waitForExistence(timeout: 6))
        app.typeKey(.return, modifierFlags: [])
        value("Pine meadow\n", in: body)
        app.typeText("!")
        value("Pine meadow!\n", in: body)
        saved()
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 8))
        app = launch()
        value("Pine meadow!\n", in: body)
    }

    func testWriteOrganizeMoveSearchAndReopen() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("North star")
        app.typeKey("n", modifierFlags: .command)
        value("\n", in: body)
        app.typeText("Plum orchard")
        value("Plum orchard\n", in: body)
        app.typeKey("n", modifierFlags: [.command, .shift])
        let field = app.textFields["Notebook name"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        app.typeKey("a", modifierFlags: .command)
        app.typeText("Fieldwork")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.staticTexts["Fieldwork"].firstMatch.waitForExistence(timeout: 6))
        app.typeKey("f", modifierFlags: [.option, .command])
        app.typeText("Plum")
        app.typeKey(.return, modifierFlags: [])
        value("Plum orchard\n", in: body)
        app.menuBars.menuBarItems["Item"].click()
        let move = app.menuBars.menuItems["Move To"].firstMatch
        XCTAssertTrue(move.isEnabled)
        move.hover()
        // The Window menu also contains an item called Fieldwork.
        let destination = move.descendants(matching: .menuItem)["Fieldwork"].firstMatch
        XCTAssertTrue(destination.waitForExistence(timeout: 5))
        destination.click()
        if app.buttons["Clear search"].firstMatch.exists { app.buttons["Clear search"].firstMatch.click() }
        app.staticTexts["Fieldwork"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["1 item"].firstMatch.waitForExistence(timeout: 5))
        value("Plum orchard\n", in: body)
        try capture("organized")
        app.typeKey("f", modifierFlags: [.option, .command])
        app.typeText("North")
        XCTAssertTrue(app.staticTexts["1 result"].waitForExistence(timeout: 6))
        app.typeKey(.return, modifierFlags: [])
        value("North star\n", in: body)
        app.typeText("!")
        value("North star!\n", in: body)
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 8))
        app = launch()
        value("North star!\n", in: body)
        app.staticTexts["Fieldwork"].firstMatch.click()
        value("Plum orchard\n", in: body)
    }

    func testWritingMenuAndFindReplace() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("Mint Mint")
        app.typeKey("a", modifierFlags: .command)
        app.typeKey("b", modifierFlags: .command)
        app.typeKey("z", modifierFlags: .command)
        value("Mint Mint\n", in: body)
        app.typeKey("z", modifierFlags: [.shift, .command])
        value("Mint Mint\n", in: body)
        app.typeKey("f", modifierFlags: [.command, .shift])
        try capture("replace")
        let find = app.searchFields.firstMatch
        let replace = app.textFields.matching(NSPredicate(format: "placeholderValue == 'Replace'")).firstMatch
        XCTAssertTrue(find.waitForExistence(timeout: 5))
        find.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeText("Mint")
        replace.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeText("Fern")
        let all = app.buttons.matching(NSPredicate(format: "label IN {'All','Replace All'}")).firstMatch
        XCTAssertTrue(all.isEnabled)
        all.click()
        value("Fern Fern\n", in: body)
        app.typeKey(.escape, modifierFlags: [])
        saved()
        try capture("after-replace")
        XCTAssertFalse(find.exists, "Escape should close the find bar")
        app.typeKey("z", modifierFlags: .command)
        value("Mint Mint\n", in: body)
        app.typeKey("z", modifierFlags: [.command, .shift])
        value("Fern Fern\n", in: body)
    }

    func testNativeUndoTargetsTheActiveBody() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("Evergreen")
        saved()
        app.typeKey("z", modifierFlags: .command)
        value("\n", in: body)
        app.typeKey("z", modifierFlags: [.shift, .command])
        value("Evergreen\n", in: body)
        app.typeKey("n", modifierFlags: .command)
        value("\n", in: body)
        app.typeKey("z", modifierFlags: .command)
        value("\n", in: body)
        app.typeKey("f", modifierFlags: [.command, .option])
        app.typeText("Evergreen")
        app.typeKey(.return, modifierFlags: [])
        value("Evergreen\n", in: body)
    }

    func testPaperInBothAppearances() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        let title = named("Note title")
        title.click()
        title.typeText("Field notes from the coast\r")
        body.click()
        typeLines(["# North beach", "At first light the tide left a line of clear shells along the sand.", "", "- Sketch the cove", "- Check the tide tables"])
        XCTAssertTrue((body.value as? String ?? "").contains("Sketch the cove\nCheck the tide tables\n"))
        XCTAssertTrue(containing("Saved").waitForExistence(timeout: 8))
        for mode in ["light", "dark"] {
            app.terminate()
            app = launch(appearance: mode)
            XCTAssertTrue(containing("clear shells").waitForExistence(timeout: 10))
            XCTAssertTrue((body.value as? String ?? "").contains("Sketch the cove\nCheck the tide tables\n"))
            try capture(mode)
        }
    }

    func testFirstLaunchOpensEditableNote() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10), "First launch should open straight into a note")
        XCTAssertTrue(body.isEnabled, "Assistive clients must see the writable note as enabled")
        app.typeText("Hello from the UI test")
        XCTAssertTrue((body.value as? String ?? "").contains("Hello from the UI test"))
    }

    func testBackupCommandCancelAndStorageRecovery() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("Forest floor")
        value("Forest floor\n", in: body)
        menu("File", "Back Up Everything…")
        let message = app.staticTexts["Choose where to save the backup."].firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 8), "File > Back Up Everything should open the destination panel")
        app.typeKey(.escape, modifierFlags: [])
        eventually("Closing the panel returns to writing") { !message.exists && self.body.exists }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixtures.path).isEmpty)
        app.typeText(" and ferns")
        value("Forest floor and ferns\n", in: body)
        saved()
        menu("File", "Back Up Everything…")
        XCTAssertTrue(message.waitForExistence(timeout: 8))
        let wherePopup = app.popUpButtons["where popup"].firstMatch
        guard wherePopup.waitForExistence(timeout: 6), wherePopup.value as? String == "Fixtures" else {
            throw FixtureError.unsafeBundle
        }
        let save = app.buttons["Save"].firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 6))
        save.click()
        let result = app.staticTexts.matching(NSPredicate(format: "value BEGINSWITH %@", "Backup saved")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 12))
        let files = try FileManager.default.contentsOfDirectory(at: fixtures, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        XCTAssertEqual(files.count, 1)
        let archive = try XCTUnwrap(files.first)
        XCTAssertEqual(archive.pathExtension, "zip")
        XCTAssertEqual(try Data(contentsOf: archive).prefix(4), Data([80, 75, 3, 4]))
        app.typeKey(",", modifierFlags: .command)
        let tab = app.buttons["Storage & Backups"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 6))
        tab.click()
        let restore = app.buttons["Restore from Backup…"].firstMatch
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        for cancel in [true, false] {
            restore.click()
            guard wherePopup.waitForExistence(timeout: 6), wherePopup.value as? String == "Fixtures" else {
                throw FixtureError.unsafeBundle
            }
            let row = app.textFields.matching(NSPredicate(format: "value == %@ OR value == %@",
                archive.lastPathComponent, archive.deletingPathExtension().lastPathComponent)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 6))
            row.click()
            app.buttons["Choose"].firstMatch.click()
            let skip = app.radioButtons["Keep what’s here, skip the backup’s copy"].firstMatch
            XCTAssertTrue(skip.waitForExistence(timeout: 6))
            XCTAssertEqual((skip.value as? NSNumber)?.intValue, 1)
            if cancel { app.typeKey(.escape, modifierFlags: []) }
            else { app.buttons["Restore"].firstMatch.click() }
            eventually("Collision choice dismissed") { !skip.exists }
        }
        let summary = app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@", "already here and skipped")).firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 10))
        app.buttons["Check Database"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["Database structure and search entry counts and IDs match."].firstMatch.waitForExistence(timeout: 6))
        app.buttons["Rebuild Search Index"].firstMatch.click()
        let rebuilt = app.staticTexts.matching(NSPredicate(format: "value BEGINSWITH %@", "Search index rebuilt")).firstMatch
        XCTAssertTrue(rebuilt.waitForExistence(timeout: 8))
        app.typeKey("w", modifierFlags: .command)
        value("Forest floor and ferns\n", in: body)
    }

    func testWritingWindowAccessibilityAudit() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        // The system accessibility audit takes its own screenshot and can
        // fail before inspecting any controls on a negative-origin display.
        let window = app.windows.firstMatch
        let main = CGDisplayBounds(CGMainDisplayID())
        if !main.contains(window.frame) {
            let grip = window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0))
                .withOffset(CGVector(dx: 0, dy: 22))
            let delta = CGVector(dx: main.midX - window.frame.midX, dy: main.midY - window.frame.midY)
            grip.click(forDuration: 0.25, thenDragTo: grip.withOffset(delta))
            eventually("The audit window is fully on the primary display") { main.contains(window.frame) }
        }
        app.typeText("Larch grove")
        value("Larch grove\n", in: body)
        saved()
        try capture("audit-writing")
        continueAfterFailure = true
        defer { continueAfterFailure = false }
        try app.performAccessibilityAudit(for: [.contrast, .elementDetection, .hitRegion, .sufficientElementDescription]) { issue in
            // Capture the actual offending control in the log for repeatable
            // diagnosis. Returning false keeps every issue a test failure.
            print("SNAUDIT \(issue.compactDescription) \(issue.element?.debugDescription.prefix(750) ?? "")")
            return false
        }
    }

    func testCleanWindow() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        try capture("clean")
    }

    private func resize(_ window: XCUIElement, by offset: CGVector) {
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
            .withOffset(CGVector(dx: -2, dy: -2))
        corner.click(forDuration: 0.2, thenDragTo: corner.withOffset(offset))
    }

    func testWindowGeometryAndSidebar() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("Juniper")
        let window = app.windows.firstMatch
        if window.frame.width < 1100 || window.frame.height < 680 {
            resize(window, by: CGVector(dx: 1180 - window.frame.width, dy: 760 - window.frame.height))
            eventually("Provide room for the split view to expand") { window.frame.width > 1100 }
        }
        let sidebar = window.splitters.element(boundBy: 0)
        let before = sidebar.frame.midX
        let point = sidebar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        point.click(forDuration: 0.2, thenDragTo: point.withOffset(CGVector(dx: 45, dy: 0)))
        eventually("The sidebar follows the drag") { sidebar.frame.midX > before + 20 }
        let width = sidebar.frame.midX - window.frame.minX
        let original = window.frame
        resize(window, by: CGVector(dx: -120, dy: -110))
        eventually("The window can be resized") { window.frame.width < original.width - 80 }
        let changed = window.frame
        print("Geometry \(original) to \(changed), sidebar \(width)")
        try capture("resized")
        app.typeKey("e", modifierFlags: [.control, .command])
        let restore = app.buttons["Show Sidebar and List"].firstMatch
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        eventually("The writing surface expands to the full split width") { self.body.frame.width > changed.width - 20 }
        try capture("expanded")
        app.typeText("s")
        value("Junipers\n", in: body)
        app.typeKey("e", modifierFlags: [.control, .command])
        try capture("collapsed")
        XCTAssertTrue(app.buttons["Expand Note"].firstMatch.waitForExistence(timeout: 5))
        eventually("The sidebar width is retained") { abs(sidebar.frame.midX - window.frame.minX - width) < 3 }
        XCTAssertEqual(window.frame.width, changed.width, accuracy: 3)
        XCTAssertEqual(window.frame.minX, changed.minX, accuracy: 3)
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 8))
        app = launch()
        value("Junipers\n", in: body)
        let reopened = app.windows.firstMatch
        try capture("restored")
        print("Restored geometry \(reopened.frame), sidebar \(reopened.splitters.element(boundBy: 0).frame)")
        XCTAssertEqual(reopened.frame.width, changed.width, accuracy: 3)
        XCTAssertEqual(reopened.frame.height, changed.height, accuracy: 3)
        XCTAssertEqual(reopened.frame.minX, changed.minX, accuracy: 3)
        XCTAssertEqual(reopened.frame.minY, changed.minY, accuracy: 3)
        XCTAssertEqual(reopened.splitters.element(boundBy: 0).frame.midX - reopened.frame.minX, width, accuracy: 3)
    }

    func testMinimumAndFullScreenInBothAppearances() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("A place to write")
        saved()
        for mode in ["light", "dark"] {
            if mode != "light" {
                app.terminate()
                app = launch(appearance: mode)
                value("A place to write\n", in: body)
            }
            let window = app.windows.firstMatch
            let original = window.frame
            if original.width > 900 || original.height > 550 {
                resize(window, by: CGVector(dx: 600 - original.width, dy: 350 - original.height))
            }
            eventually("Constrained window size") { window.frame.width < 930 && window.frame.height < 560 }
            value("A place to write\n", in: body)
            try capture("minimum-" + mode)
            XCTAssertTrue(body.isHittable)
            XCTAssertTrue(app.buttons["New Note"].firstMatch.isHittable)
            XCTAssertTrue(window.frame.contains(app.menuButtons["More note actions"].firstMatch.frame))
            XCTAssertTrue(window.frame.contains(window.splitters.element(boundBy: 0).frame))
            let compact = window.frame
            menu("View", "Enter Full Screen")
            eventually("Full screen", timeout: 15) { window.frame.width > compact.width + 200 && window.frame.minY <= 35 }
            value("A place to write\n", in: body)
            try capture("full-" + mode)
            menu("View", "Exit Full Screen")
            eventually("Leave full screen", timeout: 15) { abs(window.frame.width - compact.width) < 3 }
            value("A place to write\n", in: body)
        }
    }

    func testCloseSettingsAndDockReopen() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("Cobalt")
        app.menuBars.menuBarItems["File"].click()
        XCTAssertTrue(app.menuBars.menuItems["Add Files to This Note…"].firstMatch.isEnabled)
        XCTAssertFalse(app.menuBars.menuItems["Export Board"].firstMatch.exists)
        XCTAssertTrue(app.menuBars.menuItems["Export Note"].firstMatch.isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(",", modifierFlags: .command)
        let settings = app.buttons["Desktop Pet"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        try capture("settings")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertFalse(settings.exists)
        app.typeText(" blue")
        value("Cobalt blue\n", in: body)
        app.typeKey("w", modifierFlags: .command)
        eventually("Close leaves the application running without a note window") {
            self.app.state != .notRunning && !self.body.exists
        }
        let owners = NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.lastPathComponent == "ShadowNotes.app" }
        guard owners.count == 1, owners.first?.bundleIdentifier == "studio.shadowfetch.ShadowNotes" + suffix else {
            throw FixtureError.unsafeBundle
        }
        let dock = XCUIApplication(bundleIdentifier: "com.apple.dock")
        let icons = dock.dockItems.matching(NSPredicate(format: "title == %@ OR label == %@", "ShadowNotes", "ShadowNotes"))
        guard icons.count == 1 else { return XCTFail("Expected one verified ShadowNotes icon in the Dock") }
        icons.element(boundBy: 0).click()
        value("Cobalt blue\n", in: body)
        app.typeText("!")
        value("Cobalt blue!\n", in: body)
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 8))
    }

    func testPetWindowOptInOpensClosedNoteWithoutTakingFocusOnEnable() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("Otter")
        let pet = app.buttons["Shadow, open ShadowNotes"].firstMatch
        XCTAssertFalse(pet.exists)
        app.typeKey(",", modifierFlags: .command)
        let tab = app.buttons["Desktop Pet"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 6))
        tab.click()
        let enable = app.checkBoxes["Show desktop pet along the bottom of the screen"].firstMatch
        XCTAssertTrue(enable.waitForExistence(timeout: 5))
        enable.click()
        XCTAssertTrue(pet.waitForExistence(timeout: 5))
        try capture("pet-window")
        try capture("pet-settings")
        XCTAssertTrue(tab.exists)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertFalse(tab.exists, "Enabling the pet should leave Settings in front")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertFalse(body.exists)
        pet.hover()
        pet.rightClick()
        let customize = app.menuItems["Customize Pet…"].firstMatch
        XCTAssertTrue(customize.waitForExistence(timeout: 5))
        customize.click()
        XCTAssertTrue(enable.waitForExistence(timeout: 5), "Customize Pet must open the Desktop Pet pane")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertFalse(body.exists)
        pet.click()
        value("Otter\n", in: body)
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(tab.waitForExistence(timeout: 5))
        tab.click()
        enable.click()
        XCTAssertFalse(pet.waitForExistence(timeout: 1))
    }

    private func insertViaPicker(_ file: URL, link: Bool = false, including additional: [URL] = []) throws {
        XCTAssertTrue(file.path.hasPrefix(folder.path + "/"))
        app.typeKey("k", modifierFlags: [.command, .shift])
        let mode = app.popUpButtons["Attachment storage"].firstMatch
        XCTAssertTrue(mode.waitForExistence(timeout: 10))
        if link {
            mode.click()
            let linked = app.menuItems["Link to original (saves space)"].firstMatch
            XCTAssertTrue(linked.waitForExistence(timeout: 5))
            linked.click()
        } else {
            XCTAssertTrue(String(describing: mode.value).contains("Copy into notebook"))
        }
        let wherePopup = app.popUpButtons["where popup"].firstMatch
        XCTAssertTrue(wherePopup.waitForExistence(timeout: 8))
        guard wherePopup.value as? String == "Fixtures" else { throw FixtureError.unsafeBundle }
        let files = [file] + additional
        guard Set(try FileManager.default.contentsOfDirectory(atPath: fixtures.path).filter { !$0.hasPrefix(".") })
                == Set(files.map(\.lastPathComponent)) else { throw FixtureError.unsafeBundle }
        for target in files {
            let row = app.textFields.matching(NSPredicate(format: "value == %@ OR value == %@",
                target.lastPathComponent, target.deletingPathExtension().lastPathComponent)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 8))
            if link, additional.isEmpty { row.click() }
        }
        if !additional.isEmpty { app.typeKey("a", modifierFlags: .command) }
        else if !link { app.typeKey(.downArrow, modifierFlags: []) }
        let add = app.buttons["Add"].firstMatch
        eventually("Open panel selects the synthetic file") { add.exists && add.isEnabled }
        app.typeKey(.return, modifierFlags: [])
        eventually("Insert panel closed") { !mode.exists }
    }

    @MainActor
    func testMediaPanelMultipleFilesAndInlinePlayback() async throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("Valley archive")
        let still = try MediaFixtures.still(in: fixtures)
        let raw = try MediaFixtures.raw(in: fixtures)
        let mov = try await MediaFixtures.movie(in: fixtures, type: .mov)
        let renamed = fixtures.appendingPathComponent("Water.mov")
        try FileManager.default.moveItem(at: mov, to: renamed)
        let movie = try await MediaFixtures.movie(in: fixtures, type: .mp4, seconds: 25)
        let files = [still, raw, movie, renamed]
        let originals = try files.map { try Data(contentsOf: $0) }
        try insertViaPicker(still, including: [raw, movie, renamed])
        let objects = workspace.appendingPathComponent("Objects")
        func copies() -> [URL] {
            let files = FileManager.default.enumerator(at: objects, includingPropertiesForKeys: nil)
            return (files?.allObjects as? [URL] ?? []).filter { $0.lastPathComponent.count == 64 }
        }
        eventually("The open panel delivered all four files", timeout: 25) { copies().count == 4 }
        let play = app.buttons["Play Sunrise.mp4"].firstMatch
        eventually("Insertion completed", timeout: 15) { self.app.menuBars.menuItems["Preview Attachment"].firstMatch.isEnabled }
        saved()
        let stored = try copies().map { try Data(contentsOf: $0) }
        for source in originals { XCTAssertTrue(stored.contains(source)) }
        for _ in 0..<4 {
            if play.exists, body.frame.contains(play.frame), play.isHittable { break }
            app.typeKey(.downArrow, modifierFlags: [.command, .option])
        }
        eventually("The movie can be played in the editor") { play.exists && play.isHittable }
        try capture("inline-before-play")
        play.click()
        let player = named("Video player")
        XCTAssertTrue(player.waitForExistence(timeout: 8))
        player.hover()
        let transport = player.checkBoxes["play/pause"].firstMatch
        let time = player.staticTexts["elapsed time"].firstMatch
        let timeline = player.sliders["timeline"].firstMatch
        func seconds() -> Int? {
            guard let label = time.value as? String else { return nil }
            let parts = label.split(separator: ":").compactMap { Int($0) }
            guard parts.count >= 2 else { return nil }
            return parts.reduce(0) { $0 * 60 + $1 }
        }
        func playing() -> Bool? { (transport.value as? NSNumber)?.boolValue }
        XCTAssertTrue(transport.waitForExistence(timeout: 8))
        eventually("The native player is moving through the movie") {
            playing() == true && (seconds() ?? 0) >= 1
        }
        try capture("inline-playing")
        XCTAssertFalse(play.exists)
        XCTAssertTrue(player.frame.width >= 200)
        transport.hover()
        transport.click()
        eventually("The inline movie paused") { playing() == false }
        let paused = try XCTUnwrap(seconds())
        XCTAssertTrue(timeline.exists)
        let fraction = paused < 12 ? 0.8 : 0.2
        timeline.hover()
        timeline.coordinate(withNormalizedOffset: CGVector(dx: fraction, dy: 0.5)).click()
        eventually("Seeking updates the displayed time while paused") {
            guard let now = seconds() else { return false }
            return abs(Double(now) - 25 * fraction) < 2 && abs(paused - now) > 3 && playing() == false
        }
        print("SNTRANSPORT duration=25 paused=\(paused) seek=\(try XCTUnwrap(seconds()))")
        try capture("inline-seek")
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 8))
        try FileManager.default.moveItem(at: fixtures, to: folder.appendingPathComponent("Archive"))
        app = launch()
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        XCTAssertTrue((body.value as? String)?.contains("Valley archive") == true)
        XCTAssertFalse(named("Video player").exists, "A restored note must not start playing by itself")
    }

    func testMediaPickerAndPreviewWithKeyboard() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("Alpine dawn")
        let preview = app.menuBars.menuItems["Preview Attachment"].firstMatch
        XCTAssertTrue(preview.exists)
        XCTAssertFalse(preview.isEnabled)
        let file = try MediaFixtures.still(in: fixtures)
        try insertViaPicker(file)
        eventually("The attachment is ready for keyboard navigation") { preview.isEnabled }
        saved()
        try capture("inserted-image")
        app.typeKey(.downArrow, modifierFlags: [.command, .option])
        app.typeKey("y", modifierFlags: .command)
        XCTAssertTrue(app.buttons["Fit to window"].firstMatch.waitForExistence(timeout: 6))
        XCTAssertTrue(containing("Stored in notebook").exists)
        XCTAssertTrue(containing(file.lastPathComponent).exists)
        try capture("image-preview")
        app.typeKey(.escape, modifierFlags: [])
        eventually("Escape returns to the editor") { !self.app.buttons["Fit to window"].firstMatch.exists }
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 8))
        try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("Moved.png"))
        app = launch()
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        XCTAssertTrue((body.value as? String)?.contains("Alpine dawn") == true)
        app.typeKey("y", modifierFlags: .command)
        XCTAssertTrue(app.buttons["Fit to window"].firstMatch.waitForExistence(timeout: 6))
        XCTAssertTrue(containing("Stored in notebook").exists)
        try capture("image-reopened")
    }

    func testMediaLinkMissingOriginalAndRelink() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("Island survey")
        let file = try MediaFixtures.still(in: fixtures, name: "Island")
        let original = try Data(contentsOf: file)
        try insertViaPicker(file, link: true)
        eventually("Linked image inserted") { self.app.menuBars.menuItems["Preview Attachment"].firstMatch.isEnabled }
        saved()
        app.typeKey("y", modifierFlags: .command)
        XCTAssertTrue(containing("Linked to original").waitForExistence(timeout: 7))
        try capture("linked-photo")
        app.typeKey(.escape, modifierFlags: [])
        eventually("Preview closed") { !self.app.buttons["Done"].firstMatch.exists }
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 8))
        let replacement = fixtures.appendingPathComponent("Recovered.png")
        try original.write(to: replacement, options: .withoutOverwriting)
        // A move on one volume can still resolve via its bookmark. Simulate a
        // disconnected volume by removing only this generated source inode.
        try FileManager.default.removeItem(at: file)
        app = launch()
        let relink = app.buttons["Relink…"].firstMatch
        XCTAssertTrue(relink.waitForExistence(timeout: 10))
        XCTAssertTrue(containing("linked original").exists)
        try capture("missing-photo")
        relink.click()
        let location = app.popUpButtons["where popup"].firstMatch
        XCTAssertTrue(location.waitForExistence(timeout: 8))
        guard location.value as? String == "Fixtures" else { throw FixtureError.unsafeBundle }
        let replacementRow = app.textFields.matching(NSPredicate(format: "value == %@ OR value == %@",
            replacement.lastPathComponent, replacement.deletingPathExtension().lastPathComponent)).firstMatch
        XCTAssertTrue(replacementRow.waitForExistence(timeout: 8))
        replacementRow.doubleClick()
        eventually("Relink removes the missing-original state") { !relink.exists && !location.exists }
        app.typeKey("y", modifierFlags: .command)
        XCTAssertTrue(app.buttons["Fit to window"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(containing("Linked to original").exists)
        try capture("relinked-photo")
        XCTAssertEqual(try Data(contentsOf: replacement), original)
        let objects = workspace.appendingPathComponent("Objects")
        let files = FileManager.default.enumerator(at: objects, includingPropertiesForKeys: nil)
        XCTAssertFalse((files?.allObjects as? [URL] ?? []).contains { $0.lastPathComponent.count == 64 })
    }

    @MainActor
    func testMediaDragFromCompanionAndKeepEveryCopy() async throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("Summer research")
        let still = try MediaFixtures.still(in: fixtures)
        let raw = try MediaFixtures.raw(in: fixtures)
        let movie = try await MediaFixtures.movie(in: fixtures, type: .mov)
        let clip = try await MediaFixtures.movie(in: fixtures, type: .mp4)
        let originals = try [still, raw, movie, clip].map { try Data(contentsOf: $0) }
        let frame = app.windows.firstMatch.frame
        let url = URL(fileURLWithPath: try XCTUnwrap(env["SHADOWNOTES_COMPANION"]))
        XCTAssertEqual(url.lastPathComponent, "ShadowNotesUITestCompanion.app")
        let companion = XCUIApplication(url: url)
        companion.launchEnvironment = app.launchEnvironment.merging([
            "SHADOWNOTES_DRAG": "1", "SHADOWNOTES_LEFT": String(Double(frame.minX)), "SHADOWNOTES_TOP": String(Double(frame.minY))
        ]) { _, new in new }
        companion.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
        companion.launch()
        defer { companion.terminate() }
        let source = companion.buttons["Drag fixtures"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 8))
        let center = CGVector(dx: 0.5, dy: 0.5)
        let start = source.coordinate(withNormalizedOffset: center)
        // Coordinates share the global screen space even on the left display.
        let target = start.withOffset(CGVector(dx: body.frame.midX - source.frame.midX, dy: body.frame.midY - source.frame.midY))
        start.click(forDuration: 0.4, thenDragTo: target)
        let objects = workspace.appendingPathComponent("Objects")
        func copies() -> [URL] {
            let files = FileManager.default.enumerator(at: objects, includingPropertiesForKeys: nil)
            return (files?.allObjects as? [URL] ?? []).filter { $0.lastPathComponent.count == 64 }
        }
        eventually("All four originals were accepted from a real drag", timeout: 30) { copies().count == 4 }
        app.activate()
        eventually("The files are attached to this note", timeout: 15) { self.app.menuBars.menuItems["Preview Attachment"].firstMatch.isEnabled }
        saved()
        let bytes = try copies().map { try Data(contentsOf: $0) }
        for data in originals { XCTAssertTrue(bytes.contains(data)) }
        try capture("dragged-media")
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 8))
        try FileManager.default.moveItem(at: fixtures, to: folder.appendingPathComponent("Camera"))
        app = launch()
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        XCTAssertTrue((body.value as? String)?.contains("Summer research") == true)
        app.typeKey(.downArrow, modifierFlags: [.option, .command])
        try capture("dragged-reopened")
        var files = Set<String>()
        let names = [still, raw, movie, clip].map(\.lastPathComponent)
        for _ in 0..<4 {
            app.typeKey("y", modifierFlags: .command)
            XCTAssertTrue(app.buttons["Done"].firstMatch.waitForExistence(timeout: 7))
            XCTAssertTrue(containing("Stored in notebook").exists)
            for name in names where app.staticTexts[name].firstMatch.exists { files.insert(name) }
            app.typeKey(.escape, modifierFlags: [])
            eventually("Close media preview") { !self.app.buttons["Done"].firstMatch.exists }
            app.typeKey(.downArrow, modifierFlags: [.option, .command])
        }
        XCTAssertEqual(files, Set(names))
    }

    func testCaptureFromCompanionAndReturnToBothDrafts() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("Original garden")
        let url = URL(fileURLWithPath: try XCTUnwrap(env["SHADOWNOTES_COMPANION"]))
        XCTAssertEqual(url.lastPathComponent, "ShadowNotesUITestCompanion.app")
        let companion = XCUIApplication(url: url)
        companion.launchEnvironment = app.launchEnvironment
        companion.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
        companion.launch()
        defer { companion.terminate() }
        companion.activate()
        let previous = companion.textViews["Companion draft"].firstMatch
        XCTAssertTrue(previous.waitForExistence(timeout: 10))
        companion.typeText("Not finished")
        value("Not finished", in: previous)
        for save in [true, false, false] {
            companion.typeKey("n", modifierFlags: [.command, .control])
            let captureField = app.textViews["Quick capture text"].firstMatch
            XCTAssertTrue(captureField.waitForExistence(timeout: 7))
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 4))
            let saveButton = app.buttons["Save to Inbox"].firstMatch
            XCTAssertFalse(saveButton.isEnabled)
            if save {
                app.typeText("Blue heron")
                try capture("capture-filled")
                value("Blue heron", in: captureField)
                XCTAssertTrue(saveButton.isEnabled)
                app.typeKey(.return, modifierFlags: .command)
            } else {
                if (previous.value as? String) == "Not finished!" { app.typeText("Discard this") }
                app.typeKey(.escape, modifierFlags: [])
            }
            XCTAssertTrue(companion.wait(for: .runningForeground, timeout: 5), "Restore the previous app without a click")
            XCTAssertFalse(captureField.exists)
            companion.typeText("!")
        }
        value("Not finished!!!", in: previous)
        app.activate()
        value("Original garden\n", in: body)
        app.staticTexts["Inbox"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["1 item"].waitForExistence(timeout: 5))
        value("Blue heron\n", in: body)
        app.staticTexts["All Notes"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["2 items"].waitForExistence(timeout: 5))
    }

    func testNewNoteStartsInBodyAndRestoresCaret() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeText("West Coast")
        XCTAssertEqual(body.value as? String, "West Coast\n")
        app.typeKey(.leftArrow, modifierFlags: .option)
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 8))
        app = launch()
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        XCTAssertEqual(body.value as? String, "West Coast\n")
        app.typeText("Sea")
        XCTAssertEqual(body.value as? String, "West SeaCoast\n")
    }

    func testCreateNoteFindItBySearchAndKeepItAfterRelaunch() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        app.typeKey("n", modifierFlags: .command)
        let title = named("Note title")
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.click()
        title.typeText("Quarterly zebra plan\r")
        body.click()
        typeLines(["# Stripes", "- savannah logistics", "second item"])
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

    /// Default discovery performs one full iteration. The dedicated
    /// endurance run sets SHADOWNOTES_SOAK_SECONDS=1800 in its Xcode scheme.
    func testMixedEditingSessionAndReopen() throws {
        let requested = Int(env["SHADOWNOTES_SOAK_SECONDS"] ?? "") ?? 0
        guard (0...28_800).contains(requested) else { throw FixtureError.unsafeBundle }
        let center = NSWorkspace.shared.notificationCenter
        let observers = [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { incident in
                print("SNPOWER \(incident.name.rawValue) \(Date().timeIntervalSince1970)")
                fflush(stdout)
            }
        }
        defer { observers.forEach { center.removeObserver($0) } }
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        let start = ProcessInfo.processInfo.systemUptime
        func elapsed() -> TimeInterval { ProcessInfo.processInfo.systemUptime - start }
        var notes = ["Grove000000"], cards: [String] = []
        var cycle = 0, nextPicture = 0
        func verifiedName(_ text: String, in field: XCUIElement, ending: String) {
            guard app.wait(for: .runningForeground, timeout: 6) else {
                XCTFail("Foreground interrupted before typing \(text)")
                return
            }
            let stem = String(text.dropLast())
            app.typeText(stem)
            value(stem + ending, in: field)
            XCTAssertEqual(app.state, .runningForeground)
            app.typeKey(XCUIKeyboardKey(rawValue: String(text.suffix(1))), modifierFlags: [])
            value(text + ending, in: field)
        }
        verifiedName(notes[0], in: body, ending: "\n")
        saved()
        try SoakAudit.sample(suffix: suffix, elapsed: elapsed(), cycle: cycle, notes: notes.count, cards: 0)
        repeat {
            cycle += 1
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
            let key = String(format: "%06d", cycle)
            let text = "Grove" + key
            app.typeKey("n", modifierFlags: .command)
            value("\n", in: body)
            verifiedName(text, in: body, ending: "\n")
            app.typeKey("a", modifierFlags: .command)
            app.typeKey("b", modifierFlags: .command)
            app.typeKey("z", modifierFlags: .command)
            app.typeKey("z", modifierFlags: [.shift, .command])
            value(text + "\n", in: body)
            saved()
            notes.append(text)
            if cycle.isMultiple(of: 2) || cycle == 1 {
                app.typeKey("n", modifierFlags: [.option, .command])
                XCTAssertTrue(app.buttons["Create"].waitForExistence(timeout: 6))
                app.typeKey(.return, modifierFlags: [])
                XCTAssertTrue(named("board.canvas").waitForExistence(timeout: 8))
                app.typeKey(.return, modifierFlags: [])
                let field = app.textViews["Card text"].firstMatch
                XCTAssertTrue(field.waitForExistence(timeout: 5))
                let label = "Map" + key
                verifiedName(label, in: field, ending: "")
                app.typeKey(.return, modifierFlags: .command)
                let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Card: " + label)).firstMatch
                XCTAssertTrue(card.waitForExistence(timeout: 5))
                cards.append(label)
                app.typeKey(.rightArrow, modifierFlags: [])
                app.typeKey("1", modifierFlags: .command)
            }
            let target = cycle.isMultiple(of: 3) ? text : notes[0]
            app.typeKey("f", modifierFlags: [.option, .command])
            app.typeKey("a", modifierFlags: .command)
            verifiedName(target, in: app.textFields["Search all notes"].firstMatch, ending: "")
            XCTAssertTrue(app.staticTexts["1 result"].waitForExistence(timeout: 7))
            app.typeKey(.return, modifierFlags: [])
            value(target + "\n", in: body)
            app.typeKey("e", modifierFlags: [.control, .command])
            XCTAssertTrue(app.buttons["Show Sidebar and List"].firstMatch.waitForExistence(timeout: 6))
            value(target + "\n", in: body)
            if Int(elapsed()) >= nextPicture {
                try capture("soak-" + key)
                nextPicture += 600
            }
            app.typeKey("e", modifierFlags: [.control, .command])
            XCTAssertTrue(app.buttons["Expand Note"].firstMatch.waitForExistence(timeout: 6))
            value(target + "\n", in: body)
            try SoakAudit.sample(suffix: suffix, elapsed: elapsed(), cycle: cycle, notes: notes.count, cards: cards.count)
        } while elapsed() < Double(requested)
        let last = cycle.isMultiple(of: 3) ? notes.last! : notes[0]
        XCTAssertGreaterThanOrEqual(elapsed(), Double(requested))
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        try SoakAudit.verify(workspace: workspace, notes: notes, cards: cards)
        app = launch()
        value(last + "\n", in: body)
        app.typeKey("f", modifierFlags: [.option, .command])
        app.typeKey("a", modifierFlags: .command)
        verifiedName(notes.last!, in: app.textFields["Search all notes"].firstMatch, ending: "")
        XCTAssertTrue(app.staticTexts["1 result"].waitForExistence(timeout: 7))
        app.typeKey(.return, modifierFlags: [])
        value(notes.last! + "\n", in: body)
        try capture("session-reopened")
    }

    func testBoardWithKeyboardOnly() throws {
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        XCTAssertTrue(app.menuBars.menuItems["New Board…"].firstMatch.isEnabled)
        app.typeKey("n", modifierFlags: [.command, .option])
        XCTAssertTrue(app.buttons["Create"].waitForExistence(timeout: 5))
        try capture("board-choices")
        app.typeKey(.return, modifierFlags: [])
        let canvas = named("board.canvas")
        XCTAssertTrue(canvas.waitForExistence(timeout: 8))
        try capture("board-blank")
        app.typeKey(.return, modifierFlags: [])
        app.typeText("North")
        try capture("board-edit")
        let text = app.textViews["Card text"].firstMatch
        value("North", in: text)
        app.typeKey(.return, modifierFlags: .command)
        let first = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Card: North")).firstMatch
        let second = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Card: South")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        app.typeText("South")
        value("South", in: text)
        app.typeKey(.return, modifierFlags: .command)
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.tab, modifierFlags: [])
        app.typeKey(.tab, modifierFlags: .option)
        app.typeKey("l", modifierFlags: .command)
        eventually("Two selected cards are connected") { canvas.label.contains("2 cards, 1 connection") }
        try capture("board-connected")
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.tab, modifierFlags: [])
        let initial = first.frame
        app.typeKey(.rightArrow, modifierFlags: [])
        eventually("Arrow moves the card") { first.frame.minX > initial.minX }
        app.typeKey(.rightArrow, modifierFlags: .option)
        eventually("Option-arrow changes width") { first.frame.width > initial.width }
        let edited = first.frame
        app.typeKey(.delete, modifierFlags: [])
        eventually("Delete cleans up the edge") { canvas.label.contains("1 card, 0 connections") && !first.exists }
        app.typeKey("z", modifierFlags: .command)
        eventually("Undo restores the connection") { canvas.label.contains("2 cards, 1 connection") && first.exists }
        XCTAssertEqual(first.frame, edited)
        app.typeKey("z", modifierFlags: [.shift, .command])
        eventually("Redo removes the connected card") { canvas.label.contains("1 card, 0 connections") }
        app.typeKey("z", modifierFlags: .command)
        app.typeKey("1", modifierFlags: .command)
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 8))
        app = launch()
        XCTAssertTrue(named("board.canvas").waitForExistence(timeout: 8))
        XCTAssertTrue(named("board.canvas").label.contains("2 cards, 1 connection"))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Card: North")).firstMatch.exists)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Card: South")).firstMatch.exists)
        try capture("board-reopened")
    }

    func testEveryBoardTemplateAndCompactControls() throws {
        let choices = [("Blank Board", "0 cards, 0 connections"), ("Mind Map", "6 cards, 5 connections"),
                       ("Project Plan", "8 cards, 2 connections"), ("Mood Board", "6 cards, 0 connections"),
                       ("Freeform", "3 cards, 1 connection")]
        let canvas = named("board.canvas")
        for (index, choice) in choices.enumerated() {
            app.typeKey("n", modifierFlags: [.option, .command])
            let create = app.buttons["Create"].firstMatch
            XCTAssertTrue(create.waitForExistence(timeout: 5))
            app.buttons.matching(NSPredicate(format: "label CONTAINS %@", choice.0)).firstMatch.click()
            create.click()
            eventually(choice.0) { canvas.exists && canvas.label.contains(choice.1) }
            try capture("template-\(index)")
        }
        let window = app.windows.firstMatch
        let original = window.frame
        if original.width > 900 || original.height > 550 {
            resize(window, by: CGVector(dx: 600 - original.width, dy: 350 - original.height))
        }
        eventually("Compact board") { window.frame.width < 930 && window.frame.height < 560 }
        try capture("board-compact")
        XCTAssertTrue(window.frame.contains(named("Board title").frame))
        XCTAssertTrue(window.frame.contains(named("Export board").frame))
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
