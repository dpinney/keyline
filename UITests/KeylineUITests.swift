import XCTest

final class KeylineUITests: XCTestCase {
    #if targetEnvironment(simulator)
    @MainActor
    func testClipboardRoundTrip() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        defer { app.terminate() }
        let history = app.buttons["clipboard-history"]
        XCTAssertTrue(history.waitForExistence(timeout: 25))
        history.tap()
        let add = app.buttons["clipboard-new"]
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.tap()
        let editor = app.textViews["clipboard-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let token = "42fixture" + String(UUID().uuidString.prefix(8)).lowercased()
        editor.tap()
        editor.typeText(token)
        app.buttons["clipboard-save"].tap()
        let copy = app.buttons["Copy " + token]
        XCTAssertTrue(copy.waitForExistence(timeout: 10))
        app.terminate()
        app.launch()
        XCTAssertTrue(history.waitForExistence(timeout: 25))
        history.tap()
        let field = app.textFields["clipboard-search"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(token)
        XCTAssertTrue(copy.waitForExistence(timeout: 10))
        capture("Keyline-iPhone-Clipboard")

        // Repeat the same search outside history, then run a local action.
        app.terminate()
        app.launch()
        let launcher = app.textFields.firstMatch
        XCTAssertTrue(launcher.waitForExistence(timeout: 25))
        launcher.tap()
        launcher.typeText(token)
        let run = app.buttons["launcher-run-action"]
        XCTAssertTrue(run.waitForExistence(timeout: 12))
        run.tap()
        let action = app.textFields["action-query"]
        XCTAssertTrue(action.waitForExistence(timeout: 10))
        action.tap()
        action.typeText("upper")
        let upper = app.buttons["action-upper"]
        XCTAssertTrue(upper.waitForExistence(timeout: 10))
        upper.tap()
        let preview = app.staticTexts["action-preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        XCTAssertEqual(preview.label, token.uppercased())
        XCTAssertTrue(app.buttons["action-result-copy"].exists)
        capture("Keyline-iPhone-Run-Action")
    }
    #endif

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
        selectFilter("Fastmail", in: app)
        let mode = app.buttons["Full Text"]
        mode.tap()
        XCTAssertTrue(app.buttons["Clear filter"].exists)
        XCTAssertEqual(mode.value as? String, "On")
        app.buttons["Sources and settings"].tap()
        // The gear in a filtered search still bypasses the settings list.
        let back = app.navigationBars["Fastmail"]
        XCTAssertTrue(back.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.secureTextFields["fastmail-token"].waitForExistence(timeout: 8), app.debugDescription)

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
        defer { app.terminate() }
        launchSettings(app)
        for group in ["accounts", "apple", "preferences"] {
            XCTAssertTrue(app.staticTexts["settings-group-\(group)"].waitForExistence(timeout: 5), app.debugDescription)
        }
        for pane in ["drive", "mail", "calendar", "contacts", "reminders"] {
            XCTAssertTrue(app.buttons["settings-\(pane)"].exists, pane)
        }
        XCTAssertFalse(app.staticTexts["settings-group-local"].exists)
        for removed in ["files", "device", "sync", "personal", "safari", "shortcuts", "apps"] {
            XCTAssertFalse(app.buttons["settings-\(removed)"].exists, removed)
        }
        capture("Keyline-iPhone-Settings")
        tapButton("settings-drive", in: app)
        XCTAssertTrue(app.buttons["drive-connect"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["Add client ID"].exists)
        capture("Keyline-iPhone-Drive-Setup")
        backToSettings(app)
        tapButton("settings-mail", in: app)
        let token = app.secureTextFields["fastmail-token"]
        XCTAssertTrue(token.waitForExistence(timeout: 8), app.debugDescription)
        let connect = app.buttons["Connect Fastmail"]
        XCTAssertFalse(connect.isEnabled)
        capture("Keyline-iPhone-Fastmail-Setup")
        token.tap()
        token.typeText("placeholder")
        XCTAssertTrue(connect.isEnabled)
        tapButton("Done", in: app)
        XCTAssertTrue(app.textFields.firstMatch.waitForExistence(timeout: 8))
        app.textFields.firstMatch.typeText("atlas")
        XCTAssertEqual(app.textFields.firstMatch.value as? String, "atlas")
        app.terminate()
        launchSettings(app)
        tapButton("settings-mail", in: app)
        XCTAssertTrue(token.waitForExistence(timeout: 8))
        XCTAssertFalse(connect.isEnabled, "Discard an unsubmitted token")
        backToSettings(app)
        for source in ["calendar", "contacts", "reminders"] {
            tapButton("settings-\(source)", in: app, scrollIfNeeded: true)
            XCTAssertTrue(app.buttons["allow-\(source.capitalized)"].waitForExistence(timeout: 8), app.debugDescription)
            backToSettings(app)
        }
        tapButton("settings-general", in: app, scrollIfNeeded: true)
        XCTAssertTrue(app.switches["tab-suggestions"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.switches["Show example files"].exists)
        capture("Keyline-iPhone-General")
        #else
        throw XCTSkip("Use a clean simulator with no previous accounts.")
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
        let allow = app.buttons["setup-calendar"]
        XCTAssertTrue(allow.waitForExistence(timeout: 8), app.debugDescription)
        let field = app.textFields.firstMatch
        field.tap()
        field.typeText("travel")
        XCTAssertEqual(field.value as? String, "travel")
        XCTAssertTrue(app.buttons["Clear filter"].exists)
        XCTAssertTrue(allow.isHittable)
        capture("Keyline-iPhone-Calendar")
        tapButton("setup-calendar", in: app)
        XCTAssertTrue(app.buttons["allow-Calendar"].waitForExistence(timeout: 8), app.debugDescription)
        capture("Keyline-iPhone-Calendar-Setup")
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
        XCTAssertTrue(app.staticTexts["Drive titles aren’t ready yet"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(manual.isHittable)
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
        XCTAssertTrue(app.buttons["Quick Look"].exists)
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
        selectFilter("Fastmail", in: app)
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
    func testCloudLauncherAndColdSearchLink() throws {
        #if DEBUG && targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--keyline-smoke-test"]
        app.launchEnvironment["KEYLINE_UI_DRIVE"] = "online"
        app.launchEnvironment["KEYLINE_UI_FASTMAIL"] = "archive"
        app.launch()
        defer { app.terminate() }
        let ready = app.descendants(matching: .any)["keyline-smoke-Passed"]
        XCTAssertTrue(ready.waitForExistence(timeout: 45), app.debugDescription)
        print("Keyline \(ready.value as? String ?? "")")
        XCTAssertTrue(app.buttons["Juniper Budget"].exists)
        XCTAssertTrue(app.buttons["Juniper"].exists)
        XCTAssertTrue(app.buttons["Search Fastmail online"].exists)
        capture("Keyline-iPhone-Mixed")
        app.terminate()
        app.launchArguments = []
        app.launchEnvironment = [:]
        app.open(try XCTUnwrap(URL(string: "keyline://search?q=private%20query")))
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 25))
        XCTAssertEqual(field.value as? String, "private query")
        XCTAssertFalse(app.buttons["Juniper Budget"].exists)
        XCTAssertFalse(app.buttons["Juniper"].exists)
        XCTAssertFalse(app.buttons["Clear filter"].exists)
        field.typeText(" 2")
        XCTAssertEqual(field.value as? String, "private query 2")
        #else
        throw XCTSkip("The mixed account test requires a Debug simulator.")
        #endif
    }

    @MainActor
    func testPlanningFromContactAndMail() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.hasPrefix("Keyline-large-Debug-") == true
        else { throw XCTSkip("Requires the disposable simulator created by smoke_ios.sh.") }
        let app = XCUIApplication()
        app.launchArguments = ["--keyline-planning-test"]
        app.launchEnvironment["KEYLINE_UI_FASTMAIL"] = "planning"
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
        app.launchEnvironment = [:]
        app.launchArguments = ["--keyline-planning-reopen"]
        app.launch()
        XCTAssertTrue(field.waitForExistence(timeout: 25))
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
        field.typeText("app.fastmail.com")
        XCTAssertTrue(app.buttons["Review solar proofs"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Full Text"].tap()
        XCTAssertTrue(app.buttons["Review solar proofs"].waitForNonExistence(timeout: 8), app.debugDescription)
        app.buttons["Clear search"].tap()
        field.typeText("alpine wren")
        XCTAssertTrue(meeting.waitForExistence(timeout: 15), app.debugDescription)

        // The same device-only test records must disappear with the isolated
        // account fixture switched off, even though the OS grants still exist.
        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(field.waitForExistence(timeout: 25))
        field.typeText("alpine wren")
        // Permission is still granted but the device-only containers no
        // longer qualify. A fresh simulator must offer account setup again.
        XCTAssertTrue(app.buttons["setup-drive"].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(app.buttons["setup-contacts"].exists)
        XCTAssertTrue(app.buttons["setup-calendar"].exists)
        XCTAssertTrue(app.buttons["setup-reminders"].exists)
        XCTAssertFalse(app.buttons["Alpine Wren"].exists)
        XCTAssertFalse(meeting.exists)
        tapButton("Clear search", in: app)
        field.typeText("solar proofs")
        XCTAssertFalse(app.buttons["Review solar proofs"].exists)
        #else
        throw XCTSkip("Requires a disposable simulator.")
        #endif
    }

    @MainActor
    private func selectFilter(_ title: String, in app: XCUIApplication, captureMenu: Bool = false) {
        let filter = app.buttons["search-filter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 25), app.debugDescription)
        filter.tap()
        let choice = app.buttons[title]
        XCTAssertTrue(choice.waitForExistence(timeout: 10), app.debugDescription)
        if captureMenu {
            for label in ["Google Drive", "Fastmail", "Calendar", "Contacts", "Reminders"] {
                XCTAssertTrue(app.buttons[label].exists, label)
            }
            for label in ["Files", "Mail", "Apps", "Shortcuts", "Safari", "Examples"] {
                XCTAssertFalse(app.buttons[label].exists, label)
            }
            capture("Keyline-iPhone-Filters")
        }
        choice.tap()
        XCTAssertTrue(app.buttons["Clear filter"].waitForExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    private func launchSettings(_ app: XCUIApplication) {
        app.launch()
        let settings = app.buttons["Sources and settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 25))
        XCTAssertTrue(app.buttons["setup-drive"].waitForExistence(timeout: 15))
        capture("Keyline-iPhone-Welcome")
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["settings-drive"].waitForExistence(timeout: 10))
    }

    @MainActor
    private func backToSettings(_ app: XCUIApplication) {
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertNotEqual(back.label, "Done")
        back.tap()
        let bar = app.navigationBars["Settings"]
        XCTAssertTrue(bar.waitForExistence(timeout: 8))
        // Back preserves the scroll position. On a large phone XCTest can
        // report the first row as hittable even when it's behind the bar.
        let first = app.buttons["settings-drive"]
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
