import XCTest

/// `-disableNotifications YES` promises a UI test that no finch banner comes down over
/// the screen it is driving (#899).
///
/// It did not keep that promise. The flag skipped the permission prompt and the
/// launch-time planner, yet a launch under it still scheduled the demo's two over-budget
/// alerts ("Budget alert: Rent", "Budget alert: Shopping") a few seconds in: the gate
/// logs show a banner at the same point of the same tests in every run, tests that
/// write nothing. Any write re-planned them as well, through the ambient side effects,
/// and `-resetStore` reseeds the budgets under new ids, so nothing counted them as
/// already sent. The app's `willPresent` shows them as banners even in the foreground.
/// A banner spans the top of the screen, and on the Add sheet it covers the toolbar,
/// Cancel and Save. When it slid in after XCTest's check for interrupting elements and
/// before the tap, the tap opened the banner and the sheet stayed up:
/// `TabRootMechanicsUITests.testFABOpensTheAddSheet`'s "the Add sheet would not dismiss".
///
/// Only on a simulator where finch may notify, outside quiet hours. No other test raises
/// the permission prompt (`LaunchSequence.asksForNotifications`), so this one grants it
/// itself, turns quiet hours off, and first REQUIRES a banner from a launch without the
/// flag: with permission denied nothing is ever scheduled, and the check below would
/// pass for nothing.
final class NotificationsStayQuietUITests: XCTestCase {

    private var app: XCUIApplication!
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
    }

    func testNoFinchBannerAfterAWriteUnderDisableNotifications() throws {
        requireABannerWithoutTheFlag()

        app.launchArguments = ["-resetStore", "YES", "-disableNotifications", "YES",
                               "-uikitActivity", "YES", "-routeTo", "account:credit"]
                              + quietHours(from: 0, to: 0)   // equal hours: never quiet
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "app did not reach foreground")

        // A write, so the ambient round re-plans. Confirm it landed, or "no banner"
        // would also be what a missed tap produces.
        let pending = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH[c] %@", "To confirm")).firstMatch
        XCTAssertTrue(pending.waitForExistence(timeout: 20), "no \"To confirm\" bucket on the account")
        let before = pending.label
        app.tapStatusGlyphOfFirstConfirmedRow()
        XCTAssertTrue(waitUntil(timeout: 5) { pending.label != before },
                      "the glyph tap did not move a row, so nothing was written")

        // The alerts would go on a 3 s trigger about half a second after the launch or the
        // write (the ambient round's 400 ms debounce). Go to the home screen before they
        // are due: in the foreground `willPresent` decides whether a banner shows, but one
        // that fires with the app gone shows regardless, which is how alerts came down
        // over the NEXT test's launch. So this asserts that nothing was scheduled, not
        // only that nothing was presented. A banner stays up for about five seconds: ten
        // covers the arrival with room.
        Thread.sleep(forTimeInterval: 1.5)
        XCUIDevice.shared.press(.home)
        if waitUntil(timeout: 10, { finchBanner.exists }) {
            keepScreen(named: "finch banner under -disableNotifications")
            XCTFail("a finch banner came down under -disableNotifications: \(finchBanner.label)")
        }
    }

    // MARK: Helpers

    private var finchBanner: XCUIElement {
        springboard.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'NotificationShortLookView' AND label CONTAINS[c] 'finch'"))
            .firstMatch
    }

    /// The precondition: on this simulator, at this hour, finch's alerts DO come down.
    /// Launch without the flag (allowing notifications if asked) and with quiet hours
    /// off, so the launch planner schedules the over-budget alerts, and require a finch
    /// banner. In the FOREGROUND: without the flag `willPresent` shows them there, and
    /// the planner only starts once permission is granted, so going home on a timer
    /// could leave before iOS had the alerts on a fresh simulator. Then wait for the
    /// banners to go, so none is still up when the flagged half starts looking.
    private func requireABannerWithoutTheFlag() {
        app.launchArguments = ["-resetStore", "YES", "-uikitActivity", "YES"]
                              + quietHours(from: 0, to: 0)
        app.launch()
        // The prompt on a fresh simulator, or a banner where permission was granted before.
        let allow = springboard.alerts.buttons["Allow"]
        var cameDown = false
        _ = waitUntil(timeout: 30) {
            cameDown = finchBanner.exists
            return cameDown || allow.exists
        }
        // Again if it is still up: a slow machine can lose a tap (#32). Only ever "Allow".
        if allow.exists {
            for _ in 0..<3 where allow.exists {
                allow.tap()
                if allow.waitForNonExistence(timeout: 10) { break }
            }
            // Launch again. Budget periods closing at launch plan the alerts while the
            // prompt is still up, which records them as shown, so none would come now.
            // `-resetStore` seeds new budgets, whose alerts are planned with permission.
            cameDown = false
            app.terminate()
            app.launch()
        }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "app did not reach foreground")
        guard cameDown || waitUntil(timeout: 30, { finchBanner.exists }) else {
            keepScreen(named: "no finch banner without the flag")
            XCTFail("precondition not met: no finch banner came down even WITHOUT "
                    + "-disableNotifications, so this simulator would hide a banner the flag let "
                    + "through. Is finch's notification permission denied here?")
            return
        }
        // Two alerts, which can arrive one after the other.
        for _ in 0..<2 {
            XCTAssertTrue(waitUntil(timeout: 45) { !finchBanner.exists },
                          "the precondition's finch banner never went away")
            Thread.sleep(forTimeInterval: 2)
        }
        XCTAssertFalse(finchBanner.exists, "the precondition's finch banners are still coming down")
        app.terminate()
    }

    private func keepScreen(named name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Typed, not `"0"`: a launch argument's value is read as a property list, and a
    /// bare number arrives as a string, which `NotificationPrefs.quietHours` ignores.
    private func quietHours(from start: Int, to end: Int) -> [String] {
        ["-finch.notifications.quietStart", "<integer>\(start)</integer>",
         "-finch.notifications.quietEnd", "<integer>\(end)</integer>"]
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return condition()
    }
}
