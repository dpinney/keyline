import XCTest

final class KeylineUITests: XCTestCase {
    func testSearchReliability() throws {
        #if DEBUG
        let result = try SearchReliability.verify(size: 5_000)
        #else
        let result = try SearchReliability.verify()
        #endif
        print(result)
        let report = XCTAttachment(string: result)
        report.name = "Search reliability"
        report.lifetime = .keepAlways
        add(report)
    }

    // This test needs no fixtures, credentials or simulator-only code. Run it
    // against the Release app as well, including when built for iPhoneOS.
    @MainActor
    func testSearchLinkReturnsToTitleSearch() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        defer { app.terminate() }
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 25))
        field.typeText("fast launch 42")
        XCTAssertEqual(field.value as? String, "fast launch 42")
        #if targetEnvironment(simulator)
        capture("Keyline-iPhone-Launch-Keyboard")
        // Return to the same process with no tap, URL or App Intent to
        // request focus for the field.
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) ||
                      app.state == .runningBackgroundSuspended, app.debugDescription)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), app.debugDescription)
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.typeText(" again")
        XCTAssertEqual(field.value as? String, "fast launch 42 again")
        capture("Keyline-iPhone-Return-Keyboard")
        #endif
        app.buttons["Clear search"].tap()
        selectFilter("Files", in: app)
        let mode = app.buttons["Full Text"]
        mode.tap()
        XCTAssertTrue(app.buttons["Clear filter"].exists)
        XCTAssertEqual(mode.value as? String, "On")
        app.buttons["Sources and settings"].tap()
        // The gear in a filtered search still bypasses the settings list.
        let back = app.navigationBars["Files & Folders"]
        XCTAssertTrue(back.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["settings-pin-files"].waitForExistence(timeout: 8))

        let url = try XCTUnwrap(URL(string: "keyline://search?q=Caf%C3%A9%20%26%20Tea"))
        app.open(url)
        XCTAssertTrue(back.waitForNonExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertEqual(field.value as? String, "Café & Tea")
        XCTAssertFalse(app.buttons["Clear filter"].exists)
        XCTAssertTrue(app.buttons["search-filter"].exists)
        XCTAssertEqual(mode.value as? String, "Off")
        // Incoming links should leave the field ready for the next keystroke.
        field.typeText(" 42")
        XCTAssertEqual(field.value as? String, "Café & Tea 42")
        #if targetEnvironment(simulator)
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(app.buttons["Launcher actions"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Clear search"].isHittable)
        XCTAssertTrue(mode.isHittable)
        capture("Keyline-iPhone-Landscape")
        #endif
        app.buttons["Clear search"].tap()
        XCTAssertTrue(app.buttons["Clear search"].waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testAccountSetupAndRelaunch() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        launchSettings(app)
        XCTAssertTrue(app.staticTexts["settings-group-cloud"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["settings-mail"].exists)
        XCTAssertTrue(app.buttons["settings-personal"].exists)
        XCTAssertTrue(app.buttons["settings-drive"].exists)
        capture("Keyline-iPhone-Settings")
        XCTAssertFalse(app.staticTexts["settings-group-local"].exists)
        for pane in ["apps", "shortcuts", "safari", "device"] {
            XCTAssertFalse(app.buttons["settings-\(pane)"].exists)
        }
        XCTAssertTrue(app.buttons["settings-sync"].exists)
        tapButton("settings-personal", in: app, scrollIfNeeded: true)
        XCTAssertTrue(app.navigationBars["Apple Sources"].waitForExistence(timeout: 8))
        for name in ["Calendar", "Contacts", "Reminders"] {
            XCTAssertTrue(app.buttons["allow-\(name)"].waitForExistence(timeout: 8))
        }
        capture("Keyline-iPhone-Apple-Sources")
        backToSettings(app)
        tapButton("settings-files", in: app)
        XCTAssertTrue(app.navigationBars["Files & Folders"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["settings-add-folder"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["settings-pin-files"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons["settings-pin-files"].label, "Pin Files")
        capture("Keyline-iPhone-Files-Settings")
        backToSettings(app)
        tapButton("settings-drive", in: app, scrollIfNeeded: true)
        // Exercise the same editor on a preconfigured build. Never start
        // Google authorization or submit real credentials from CI.
        let signIn = app.buttons["Sign in with Google"]
        let preconfigured = signIn.waitForExistence(timeout: 5)
        if preconfigured {
            capture("Keyline-iPhone-Drive-SignIn")
            XCTAssertFalse(app.buttons["Change client ID"].exists)
            tapButton("Advanced", in: app, scrollIfNeeded: true)
            tapButton("Change client ID", in: app, scrollIfNeeded: true)
        }
        let field = app.textFields["Google iOS client ID"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        capture("Keyline-iPhone-Drive")
        field.tap()
        field.typeText("12345-abc")
        let save = app.buttons["Save client ID"]
        save.tap()
        XCTAssertTrue(app.staticTexts["client-error"].waitForExistence(timeout: 8))
        field.tap()
        field.typeText(".apps.googleusercontent.com")
        save.tap()
        XCTAssertTrue(signIn.waitForExistence(timeout: 8))
        app.terminate()
        launchSettings(app)
        tapButton("settings-drive", in: app, scrollIfNeeded: true)
        XCTAssertTrue(signIn.waitForExistence(timeout: 8))
        let remove = app.buttons["Remove saved client ID"]
        tapButton("Advanced", in: app, scrollIfNeeded: true)
        tapButton("Remove saved client ID", in: app, scrollIfNeeded: true)
        XCTAssertTrue(remove.waitForNonExistence(timeout: 5))
        if preconfigured { XCTAssertTrue(signIn.waitForExistence(timeout: 5)) }
        backToSettings(app)
        tapButton("settings-mail", in: app)
        XCTAssertTrue(app.buttons["Connect iCloud Mail…"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.secureTextFields["App-specific password"].exists)
        capture("Keyline-iPhone-Mail")
        tapButton("Connect iCloud Mail…", in: app)
        XCTAssertTrue(app.secureTextFields["App-specific password"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Connect iCloud Mail"].isEnabled)
        capture("Keyline-iPhone-iCloud-Mail")
        tapButton("Cancel", in: app)
        XCTAssertTrue(app.secureTextFields["App-specific password"].waitForNonExistence(timeout: 5))
        tapButton("Connect Fastmail…", in: app)
        XCTAssertTrue(app.secureTextFields["Fastmail API token"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Connect Fastmail"].isEnabled)
        capture("Keyline-iPhone-Fastmail")
        backToSettings(app)
        tapButton("settings-sync", in: app, scrollIfNeeded: true)
        XCTAssertTrue(app.secureTextFields["Pairing code"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Choose sync folder…"].isEnabled)
        capture("Keyline-iPhone-Sync")
        tapButton("Done", in: app)
        // Exercise the launcher entry point on the unconfigured distribution.
        if !preconfigured {
            tapButton("Launcher actions", in: app)
            let setup = app.buttons["Set up Google Drive"]
            XCTAssertTrue(setup.waitForExistence(timeout: 10))
            setup.tap()
            XCTAssertTrue(field.waitForExistence(timeout: 8))
            // A user who only wants one folder can skip the Google client setup.
            tapButton("drive-open-files", in: app, scrollIfNeeded: true)
            XCTAssertTrue(app.buttons["settings-add-folder"].waitForExistence(timeout: 8))
            app.navigationBars.buttons.element(boundBy: 0).tap()
            XCTAssertTrue(field.waitForExistence(timeout: 8))
        }
        app.terminate()
        #else
        throw XCTSkip("Use a disposable simulator for account setup.")
        #endif
    }

    @MainActor
    func testCalendarFilterBeforePermission() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        defer { app.terminate() }
        selectFilter("Calendar", in: app, captureMenu: true)
        // Merely filtering and typing should never prompt for access.
        let allow = app.buttons["Allow Calendar access"]
        XCTAssertTrue(allow.waitForExistence(timeout: 8), app.debugDescription)
        let field = app.textFields.firstMatch
        field.tap()
        field.typeText("travel")
        XCTAssertEqual(field.value as? String, "travel")
        XCTAssertTrue(app.buttons["Clear filter"].exists)
        XCTAssertTrue(allow.isHittable)
        capture("Keyline-iPhone-Calendar")
        #else
        throw XCTSkip("Use a clean simulator without calendar access.")
        #endif
    }

    @MainActor
    func testDriveTitlesSurviveOfflineLaunch() throws {
        #if DEBUG && targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate() }
        @MainActor func launchDrive(_ scenario: String) {
            app.launchEnvironment["KEYLINE_UI_DRIVE"] = scenario
            app.launch()
            selectFilter("Google Drive", in: app)
        }

        let field = app.textFields.firstMatch
        let budget = app.buttons["Juniper Budget"]
        let renamed = app.buttons["Juniper Forecast"]
        let retry = app.buttons["Drive offline · Retry"]
        launchDrive("unindexed")
        let remote = app.buttons["Annual Compass Plan"]
        tapButton("Clear filter", in: app)
        field.typeText("compass")
        let manual = app.buttons["Search Google Drive online"]
        XCTAssertTrue(manual.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(remote.exists)
        capture("Keyline-iPhone-Drive-Manual")
        manual.tap()
        XCTAssertTrue(remote.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(app.buttons["Online · Check index"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(field.value as? String, "compass")
        capture("Keyline-iPhone-Drive-No-Index")
        tapButton("Actions for Annual Compass Plan", in: app)
        tapButton("Copy link", in: app)
        XCTAssertTrue(app.staticTexts["Link copied"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(remote.waitForExistence(timeout: 10))
        app.buttons["Clear search"].tap()
        field.typeText("different")
        XCTAssertTrue(remote.waitForNonExistence(timeout: 5))
        tapButton("Clear search", in: app)
        tapButton("Sources and settings", in: app)
        let automatic = app.switches["automatic-drive"]
        XCTAssertTrue(automatic.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(automatic.value as? String, "0")
        automatic.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(automatic.value as? String, "1")
        capture("Keyline-iPhone-Drive-Consent")
        tapButton("Done", in: app)
        tapButton("Clear filter", in: app)
        field.typeText("compass")
        XCTAssertTrue(remote.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertFalse(manual.exists)
        XCTAssertFalse(app.buttons["Set up sources"].exists)
        XCTAssertEqual(app.buttons.matching(identifier: "Annual Compass Plan").count, 1)
        capture("Keyline-iPhone-Drive-Automatic")
        // The connection recovers, but a complete index is still unavailable.
        // Retry must repeat the active title request without any new typing.
        tapButton("Clear search", in: app)
        field.typeText("crossing")
        XCTAssertTrue(retry.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertFalse(app.staticTexts["No matching items"].exists)
        capture("Keyline-iPhone-Drive-Offline-Empty")
        retry.tap()
        XCTAssertTrue(app.buttons["Crossing Survey"].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertEqual(field.value as? String, "crossing")
        XCTAssertFalse(retry.exists)
        app.terminate()

        // A fresh launch should honor this account's preference. An outside
        // URL must never silently send its text to the connected provider.
        app.launch()
        XCTAssertTrue(field.waitForExistence(timeout: 25))
        field.typeText("compass")
        XCTAssertTrue(remote.waitForExistence(timeout: 15), app.debugDescription)
        app.open(try XCTUnwrap(URL(string: "keyline://search?q=compass")))
        XCTAssertTrue(manual.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(remote.waitForNonExistence(timeout: 5))
        tapButton("Clear search", in: app)
        selectFilter("Google Drive", in: app)
        tapButton("Sources and settings", in: app)
        XCTAssertTrue(automatic.waitForExistence(timeout: 10))
        XCTAssertEqual(automatic.value as? String, "1")
        automatic.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(automatic.value as? String, "0")
        tapButton("Done", in: app)
        tapButton("Clear filter", in: app)
        field.typeText("compass")
        XCTAssertTrue(manual.waitForExistence(timeout: 10))
        XCTAssertFalse(remote.exists)
        app.terminate()

        launchDrive("online")
        XCTAssertTrue(budget.waitForExistence(timeout: 15), app.debugDescription)
        field.tap()
        // One cached hit must not suppress newer files with the same prefix.
        field.typeText("juniper")
        let additional = app.buttons["Juniper Roadmap"]
        XCTAssertTrue(additional.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertEqual(app.buttons.matching(identifier: "Juniper Budget").count, 1)
        capture("Keyline-iPhone-Drive-Shared")
        tapButton("Clear search", in: app)
        field.typeText("nebulamint")
        XCTAssertTrue(additional.waitForNonExistence(timeout: 5))
        XCTAssertTrue(budget.waitForNonExistence(timeout: 5))
        app.buttons["Full Text"].tap()
        XCTAssertTrue(budget.waitForExistence(timeout: 10), app.debugDescription)
        capture("Keyline-iPhone-Drive-Full-Text")
        app.terminate()

        // A new process must find the saved index before networking works.
        launchDrive("offline")
        XCTAssertTrue(retry.waitForExistence(timeout: 15), app.debugDescription)
        field.tap()
        field.typeText("juniper")
        XCTAssertTrue(budget.waitForExistence(timeout: 10))
        XCTAssertTrue(budget.isHittable)
        capture("Keyline-iPhone-Drive-Offline")
        retry.tap()
        // Only the incremental changes feed contains the renamed document.
        XCTAssertTrue(renamed.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertFalse(budget.exists)
        XCTAssertFalse(retry.exists)
        XCTAssertTrue(app.staticTexts["1 Drive item"].exists)
        XCTAssertEqual(field.value as? String, "juniper")
        capture("Keyline-iPhone-Drive-Recovered")
        app.buttons["Actions for Juniper Forecast"].tap()
        let copy = app.buttons["Copy link"]
        XCTAssertTrue(copy.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Open"].exists)
        XCTAssertFalse(app.buttons["Quick Look"].exists)
        copy.tap()
        XCTAssertTrue(app.staticTexts["Link copied"].waitForExistence(timeout: 10))
        XCTAssertTrue(renamed.isSelected)
        XCTAssertEqual(field.value as? String, "juniper")
        app.buttons["Actions for Juniper Forecast"].tap()
        XCTAssertTrue(copy.waitForExistence(timeout: 10))
        copy.tap()
        XCTAssertTrue(copy.waitForNonExistence(timeout: 10))
        app.buttons["Actions for Juniper Forecast"].tap()
        XCTAssertTrue(copy.waitForExistence(timeout: 10))
        XCTAssertTrue((copy.value as? String)?.contains("suggested destination") == true, app.debugDescription)
        app.terminate()

        // Neither title should be visible to a different account while offline.
        launchDrive("other")
        XCTAssertTrue(retry.waitForExistence(timeout: 15), app.debugDescription)
        field.tap()
        field.typeText("juniper")
        XCTAssertFalse(budget.exists)
        XCTAssertFalse(renamed.exists)
        #else
        throw XCTSkip("The in-memory Google account requires a Debug simulator.")
        #endif
    }

    @MainActor
    func testFastmailArchiveAndNativePreview() throws {
        #if DEBUG && targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate() }
        app.launchEnvironment["KEYLINE_UI_FASTMAIL"] = "archive"
        app.launch()
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        selectFilter("Mail", in: app)
        field.tap()
        field.typeText("juniper")
        XCTAssertTrue(app.buttons["Juniper Schedule"].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertEqual(app.buttons.matching(identifier: "Juniper").count, 1)
        XCTAssertFalse(app.buttons["Juniper Archive"].exists)
        tapButton("More from Fastmail", in: app, scrollIfNeeded: true)
        XCTAssertTrue(app.buttons["Juniper Archive"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.buttons["More from Fastmail"].exists)
        XCTAssertEqual(field.value as? String, "juniper")
        capture("Keyline-iPhone-Fastmail-Archive")
        tapButton("Actions for Juniper Archive", in: app, scrollIfNeeded: true)
        XCTAssertTrue(app.buttons["Open"].waitForExistence(timeout: 10))
        tapButton("Quick Look", in: app)
        let body = NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "field notes are ready", "field notes are ready")
        XCTAssertTrue(app.textViews.matching(body).firstMatch.waitForExistence(timeout: 25), app.debugDescription)
        capture("Keyline-iPhone-Fastmail-QuickLook")
        #else
        throw XCTSkip("The in-memory JMAP service is only available on the Debug simulator.")
        #endif
    }

    @MainActor
    func testFileLaunchAndColdSearchLink() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--keyline-smoke-test"]
        app.launch()
        let finished = NSPredicate(format: "identifier BEGINSWITH %@ AND identifier != %@",
                                   "keyline-smoke-", "keyline-smoke-pending")
        let ready = app.descendants(matching: .any).matching(finished).firstMatch
        XCTAssertTrue(ready.waitForExistence(timeout: 60), app.debugDescription)
        XCTAssertEqual(ready.identifier, "keyline-smoke-PASS")
        let latency = try XCTUnwrap(ready.value as? String)
        XCTAssertTrue(latency.hasSuffix(" ms"))
        print("KeylineUITests.swift search field first responder from \(latency)")
        let eye = app.buttons["Quick Look for Aster Report.txt"]
        XCTAssertTrue(eye.waitForExistence(timeout: 15), app.debugDescription)
        // Force a real cold start. The new process only has the saved bookmark
        // and cached titles. No fixture arguments are passed a second time.
        app.terminate()
        app.launchArguments = []
        app.open(try XCTUnwrap(URL(string: "keyline://search?q=aster")))
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30), app.debugDescription)
        let query = NSPredicate(format: "value == %@", "aster")
        let entered = XCTNSPredicateExpectation(predicate: query, object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [entered], timeout: 10), .completed, app.debugDescription)
        XCTAssertTrue(eye.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertFalse(app.buttons["Quick Look for Roadmap.txt"].exists)
        // A cold search link must accept typing without a focus tap.
        // With a result already selected, Space must keep editing the query.
        field.typeText(" report")
        XCTAssertEqual(field.value as? String, "aster report")
        XCTAssertTrue(eye.waitForExistence(timeout: 10))
        capture("Keyline-iPhone-Simulator-search")
        let tab = app.buttons["Tab to actions"]
        XCTAssertTrue(tab.waitForExistence(timeout: 5))
        tab.tap()
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Open"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Quick Look"].exists)
        XCTAssertTrue(app.buttons["Copy path"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Share"].exists)
        capture("Keyline-iPhone-Destinations")
        XCTAssertFalse(app.buttons["1THT"].exists, "A saved Shortcut must not appear on iPhone")
        field.typeText("ql")
        XCTAssertEqual(field.value as? String, "ql")
        XCTAssertTrue(app.buttons["Quick Look"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Open"].exists)
        XCTAssertFalse(app.buttons["Copy path"].exists)
        capture("Keyline-iPhone-Send")
        cancel.tap()
        XCTAssertTrue(eye.waitForExistence(timeout: 10))
        XCTAssertEqual(field.value as? String, "aster report")
        XCTAssertTrue(app.buttons["Aster Report.txt"].isSelected)
        let fileRow = app.buttons["Aster Report.txt"]
        fileRow.press(forDuration: 1)
        let favorite = app.buttons["Add to Favorites"]
        XCTAssertTrue(favorite.waitForExistence(timeout: 8), app.debugDescription)
        favorite.tap()
        let starred = NSPredicate(format: "value CONTAINS[c] %@", "favorite")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: starred, object: fileRow)],
                                      timeout: 8), .completed)
        // Check the touch UI rather than only calling the search model.
        app.buttons["Clear search"].tap()
        XCTAssertTrue(fileRow.waitForExistence(timeout: 10))
        XCTAssertTrue(fileRow.isSelected)
        XCTAssertFalse(app.buttons["Set up sources"].exists)
        XCTAssertFalse(app.buttons["Meeting notes.txt"].exists)
        capture("Keyline-iPhone-Favorites")
        selectFilter("Files", in: app)
        XCTAssertTrue(app.buttons["Meeting notes.txt"].waitForExistence(timeout: 10))
        capture("Keyline-iPhone-Simulator")
        field.tap()
        field.typeText("ar")
        XCTAssertTrue(eye.waitForExistence(timeout: 10))
        XCTAssertTrue(eye.isHittable)
        XCTAssertFalse(fileRow.isSelected, "Missing abbreviations must not arm Return on a different file")
        let forget = app.buttons["Forget abbreviation"]
        XCTAssertTrue(forget.waitForExistence(timeout: 15), app.debugDescription)
        capture("Keyline-iPhone-Abbreviation")
        forget.tap()
        XCTAssertTrue(forget.waitForNonExistence(timeout: 5))
        XCTAssertTrue(fileRow.isSelected)
        app.buttons["Actions for Aster Report.txt"].tap()
        tapButton("Quick Look", in: app)
        // The launcher remains in the accessibility tree underneath Quick Look.
        // Check the actual document body, which cannot appear in a title result.
        let body = NSPredicate(format: "value == %@ OR label == %@", "quartzindigo", "quartzindigo")
        let text = app.textViews.matching(body).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 25), app.debugDescription)
        capture("Keyline-iPhone-QuickLook")
        #else
        throw XCTSkip("Use a disposable simulator for the file fixtures.")
        #endif
    }

    // The smoke script grants access on a fresh, named simulator after the
    // pre-permission tests have passed, then runs this case in isolation.
    @MainActor
    func testPlanningFromContactAndMail() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.hasPrefix("Keyline-large-Debug-") == true
        else { throw XCTSkip("Requires the disposable simulator created by smoke_ios.sh.") }
        let app = XCUIApplication()
        app.launchArguments = ["--keyline-planning-test"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.descendants(matching: .any)["keyline-smoke-Planning"].waitForExistence(timeout: 30),
                      app.debugDescription)
        let field = app.textFields.firstMatch
        let tab = app.buttons["Tab to actions"]
        let create = app.buttons["plan-create"]
        let cancel = app.buttons["plan-cancel"]
        XCTAssertTrue(app.buttons["Alpine Wren"].isSelected)
        tab.tap()
        XCTAssertTrue(app.buttons["Copy title"].waitForExistence(timeout: 8), app.debugDescription)
        field.typeText("friday at noon")
        let event = app.buttons["New event"]
        XCTAssertTrue(event.waitForExistence(timeout: 5))
        event.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Creates an event on your calendar. No invitation will be sent."].exists)
        capture("Keyline-iPhone-Event")
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 8))
        XCTAssertEqual(field.value as? String, "friday at noon")
        XCTAssertTrue(event.isSelected)
        event.tap()
        XCTAssertTrue(create.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(create.isEnabled, app.debugDescription)
        create.tap()
        XCTAssertTrue(tab.waitForExistence(timeout: 10), app.debugDescription)
        let meeting = app.buttons["Meeting with Alpine Wren"]
        XCTAssertTrue(meeting.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertEqual(app.buttons.matching(identifier: "Meeting with Alpine Wren").count, 1)

        app.buttons["Clear search"].tap()
        field.typeText("solar proofs")
        XCTAssertTrue(app.buttons["Review solar proofs"].waitForExistence(timeout: 10), app.debugDescription)
        tab.tap()
        XCTAssertTrue(app.buttons["Copy link"].waitForExistence(timeout: 10), app.debugDescription)
        field.typeText("tomorrow at 9")
        let reminder = app.buttons["New reminder"]
        XCTAssertTrue(reminder.waitForExistence(timeout: 5))
        reminder.tap()
        XCTAssertTrue(create.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(create.isEnabled, app.debugDescription)
        XCTAssertTrue(app.switches["plan-include-link"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        capture("Keyline-iPhone-Reminder")
        create.tap()
        XCTAssertTrue(tab.waitForExistence(timeout: 10), app.debugDescription)
        // On relaunch the synthetic mail is gone. Only the saved reminder
        // and event can satisfy these two searches.
        app.terminate()
        app.launchArguments = []
        app.open(try XCTUnwrap(URL(string: "keyline://search?q=solar%20proofs")))
        XCTAssertTrue(app.buttons["Review solar proofs"].waitForExistence(timeout: 25), app.debugDescription)
        // Recover the original link explicitly without launching the mail app.
        tab.tap()
        let copyLink = app.buttons["Copy original link"]
        XCTAssertTrue(copyLink.waitForExistence(timeout: 10), app.debugDescription)
        copyLink.tap()
        XCTAssertTrue(tab.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(field.value as? String, "solar proofs")
        // Only the saved URL contains this domain. The title and notes do not.
        app.buttons["Full Text"].tap()
        app.buttons["Clear search"].tap()
        field.typeText("example.invalid")
        XCTAssertTrue(app.buttons["Review solar proofs"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Full Text"].tap()
        app.buttons["Clear search"].tap()
        field.typeText("alpine wren")
        XCTAssertTrue(meeting.waitForExistence(timeout: 15), app.debugDescription)
        #else
        throw XCTSkip("Requires a disposable simulator.")
        #endif
    }

    @MainActor
    func testSystemFilesPinAfterExport() throws {
        #if targetEnvironment(simulator)
        // Only save synthetic data on a disposable simulator created by the test script.
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.hasPrefix("Keyline-") == true else {
            throw XCTSkip("Use script/smoke_ios.sh to create an isolated Files library.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate() }
        launchSettings(app)
        tapButton("settings-general", in: app, scrollIfNeeded: true)
        XCTAssertTrue(app.switches["tab-suggestions"].waitForExistence(timeout: 8))
        capture("Keyline-iPhone-General")
        tapButton("Export learning", in: app, scrollIfNeeded: true)
        // Files starts a separate process on a fresh simulator. The sheet
        // can be visible well before it exposes its controls to XCTest.
        let pickerTimeout: TimeInterval = 60
        let save = app.buttons["Save"]
        XCTAssertTrue(save.waitForExistence(timeout: pickerTimeout), app.debugDescription)
        let local = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ OR label == %@", "On My iPhone", "On My iPhone")
        ).firstMatch
        XCTAssertTrue(local.waitForExistence(timeout: pickerTimeout), app.debugDescription)
        capture("Keyline-iPhone-Files-Export")
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 10), app.debugDescription)
        app.terminate()

        launchSettings(app)
        tapButton("settings-files", in: app)
        // On a fresh install the launcher also offers Pin Files behind this sheet.
        tapButton("settings-pin-files", in: app)
        let exported = NSPredicate(format: "label BEGINSWITH %@", "Keyline-Learning")
        let file = app.descendants(matching: .any).matching(exported).firstMatch
        if !file.waitForExistence(timeout: 4), app.tabBars.buttons["Browse"].exists {
            app.tabBars.buttons["Browse"].tap()
            if !file.waitForExistence(timeout: 2), local.exists { local.tap() }
        }
        XCTAssertTrue(file.waitForExistence(timeout: pickerTimeout), app.debugDescription)
        file.tap()
        let open = app.buttons["Open"]
        XCTAssertTrue(open.waitForExistence(timeout: 10), app.debugDescription)
        capture("Keyline-iPhone-Files-Picker")
        open.tap()
        let forget = app.buttons["Forget Keyline-Learning.json"]
        XCTAssertTrue(forget.waitForExistence(timeout: 10), app.debugDescription)
        app.terminate()

        // The new process has to reopen the document through its saved bookmark.
        // "preferences" is a key in the JSON, never part of the filename.
        app.launch()
        selectFilter("Files", in: app)
        let document = app.buttons["Keyline-Learning.json"]
        let field = app.textFields.firstMatch
        field.tap()
        field.typeText("keyline")
        XCTAssertTrue(document.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse((document.value as? String ?? "").contains("File Provider Storage"))
        tapButton("Clear search", in: app)
        field.typeText("preferences")
        XCTAssertTrue(document.waitForNonExistence(timeout: 5))
        tapButton("Full Text", in: app)
        XCTAssertTrue(document.waitForExistence(timeout: 15), app.debugDescription)
        capture("Keyline-iPhone-Files-Restored")
        tapButton("Sources and settings", in: app)
        tapButton("Forget Keyline-Learning.json", in: app)
        XCTAssertTrue(forget.waitForNonExistence(timeout: 10))
        tapButton("Done", in: app)
        XCTAssertTrue(document.waitForNonExistence(timeout: 10))
        #else
        throw XCTSkip("Use a disposable iPhone simulator for the local export.")
        #endif
    }

    @MainActor
    private func selectFilter(_ title: String, in app: XCUIApplication, captureMenu: Bool = false) {
        let filter = app.buttons["search-filter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 25), app.debugDescription)
        filter.tap()
        let choice = app.buttons[title]
        XCTAssertTrue(choice.waitForExistence(timeout: 10), app.debugDescription)
        if captureMenu { capture("Keyline-iPhone-Filters") }
        choice.tap()
        XCTAssertTrue(app.buttons["Clear filter"].waitForExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    private func launchSettings(_ app: XCUIApplication) {
        app.launch()
        let settings = app.buttons["Sources and settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 25))
        settings.tap()
        XCTAssertTrue(app.navigationBars["Keyline settings"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["settings-files"].waitForExistence(timeout: 10))
    }

    @MainActor
    private func backToSettings(_ app: XCUIApplication) {
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertNotEqual(back.label, "Done")
        back.tap()
        let bar = app.navigationBars["Keyline settings"]
        XCTAssertTrue(bar.waitForExistence(timeout: 8))
        // Back preserves the scroll position. On a large phone XCTest can
        // report the first row as hittable even when it's behind the bar.
        let first = app.buttons["settings-files"]
        if !first.exists || first.frame.minY < bar.frame.maxY {
            app.swipeDown()
        }
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        XCTAssertGreaterThanOrEqual(first.frame.minY, bar.frame.maxY)
        XCTAssertTrue(first.isHittable)
    }

    @MainActor
    private func tapButton(_ identifier: String, in app: XCUIApplication, scrollIfNeeded: Bool = false,
                           file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons[identifier]
        // SwiftUI lists may not expose a row below the compact phone’s fold.
        if scrollIfNeeded && (!button.waitForExistence(timeout: 2) || !button.isHittable) {
            app.swipeUp()
        }
        XCTAssertTrue(button.waitForExistence(timeout: 10), app.debugDescription, file: file, line: line)
        button.tap()
    }

    @MainActor
    private func capture(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }
}
