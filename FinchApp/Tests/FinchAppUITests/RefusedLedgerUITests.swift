import XCTest

/// A ledger saved by a newer finch, as the user meets it (#892): the launch says so,
/// and Settings › Backup & Sync › Backups offers Export a copy, which an open ledger's
/// Backups screen doesn't.
///
/// `-plantRefusedLedger needsNewerApp` (DEBUG, with `-resetStore YES`) makes the live
/// file one this build refuses before `bootstrap` opens anything.
final class RefusedLedgerUITests: XCTestCase {

    private var app: XCUIApplication!

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
    }

    private func launch(_ extra: [String] = []) {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-resetStore", "YES", "-disableNotifications", "YES",
                               "-uikitActivity", "YES", "-initialTab", "settings"] + extra
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "app did not reach foreground")
    }

    private func openBackups() {
        let backupSync = app.staticTexts["Backup & Sync"].firstMatch
        XCTAssertTrue(backupSync.waitForExistence(timeout: 10), "no Backup & Sync row in Settings")
        backupSync.tap()
        // The row, not the section header of the same name: the one that navigates.
        let backups = app.cells.containing(.image, identifier: "chevron.forward")
            .matching(NSPredicate(format: "label == %@", "Backups")).firstMatch
        XCTAssertTrue(backups.waitForExistence(timeout: 10), "no Backups row")
        backups.tap()
        XCTAssertTrue(app.staticTexts["Back up now"].firstMatch.waitForExistence(timeout: 10),
                      "the Backups screen did not open")
    }

    private func screenshot(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testARefusedLedgerSaysSo_andBackupsOffersExportACopy() throws {
        launch(["-plantRefusedLedger", "needsNewerApp"])

        let alert = app.alerts["Update finch"].firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "the launch did not say the ledger was refused")
        let message = alert.staticTexts.matching(NSPredicate(
            format: "label == %@",
            "This ledger was saved by a newer version of finch. Update finch to open it. Nothing in it has been changed."))
        XCTAssertTrue(message.firstMatch.exists, "the refusal's words: \(alert.debugDescription)")
        screenshot("refused-launch")
        alert.buttons["OK"].tap()

        openBackups()
        let export = app.staticTexts["Export a copy"].firstMatch
        XCTAssertTrue(export.waitForExistence(timeout: 5), "no Export a copy row while the ledger is refused")
        screenshot("refused-backups")

        // It exports: the share sheet opens, and no error does.
        export.tap()
        let share = app.otherElements["ActivityListView"].firstMatch
        let shared = share.waitForExistence(timeout: 10) || app.navigationBars["UIActivityContentView"].exists
        XCTAssertFalse(app.alerts["Export failed"].exists, "the export failed")
        XCTAssertTrue(shared, "no share sheet: \(app.debugDescription)")
        screenshot("refused-export-share")
    }

    func testAnOpenLedgerHasNoExportACopyRow() throws {
        launch()
        openBackups()
        XCTAssertFalse(app.staticTexts["Export a copy"].exists, "Export a copy shows for a ledger that opened")
        screenshot("open-backups")
    }
}
