import XCTest

// Steps more than one UI-test class drives, kept in one file so a helper shared across
// classes is not hidden in some other test.

extension XCUIApplication {

    /// Tap the leading glyph of the first row under the "Transactions" section — a
    /// CONFIRMED row, so the tap moves it INTO the bucket and the count rises.
    ///
    /// Moving a row in rather than out matters: with this seed a category can hold a
    /// single pending row, and confirming the last one empties the section, which
    /// removes it and its header entirely. That looks correct however the code behaves.
    ///
    /// Call it on the account detail (`-routeTo account:<id>`). Shared because a glyph
    /// tap is the cheapest write a UI test can make (`StatusGlyphTapUITests`,
    /// `NotificationsStayQuietUITests`).
    func tapStatusGlyphOfFirstConfirmedRow() {
        // The account detail groups by MONTH — there is no "Transactions" section header
        // here, that one belongs to the category/tag screens. Anchor on the first month
        // header and take the row under it: the pending bucket is pinned above every
        // month, so that row is confirmed, and it sits mid-screen.
        //
        // NOT the last row. `isHittable` is true for the row at the bottom of the list,
        // but the floating tab bar overlaps it, so the tap lands on the tab bar and
        // nothing happens — silently, because the count simply does not change.
        let months = staticTexts.matching(
            NSPredicate(format: "label MATCHES %@", "^[A-Za-z]+ [0-9]{4}$")).allElementsBoundByIndex
        guard let month = months.min(by: { $0.frame.minY < $1.frame.minY }) else {
            return XCTFail("no month header on the account detail")
        }
        let rows = cells.allElementsBoundByIndex.filter(\.isHittable)
        guard let row = rows.first(where: { $0.frame.minY > month.frame.minY }) else {
            return XCTFail("no confirmed row under the first month header")
        }
        // 10.5% from the leading edge. MEASURED, not estimated: the glyph's tinted
        // pixels span 8.2%–13.0% of the screen width on this row, because the cell
        // spans the full width and the inset-grouped card sits inside it. A first
        // attempt at 6% — reasoning from "22pt glyph in a 390pt row" — landed in the
        // margin, and the row-does-not-open-the-editor assertion PASSED anyway, because
        // a tap that hits nothing opens no sheet either. A miss is silent here.
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.105, dy: 0.5)).tap()
    }
}

extension XCTestCase {
    /// Keep a screenshot and the element tree with the result, for a failure that has to
    /// explain itself. CI uploads the iPad result bundle when a test failed there, even if
    /// its retry passed (#32).
    func recordScreen(of app: XCUIApplication, named name: String) {
        // The screen, not `app.screenshot()`: that queries the app first, so it fails on
        // one that is frozen or gone, which is when the picture matters most.
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
        guard app.state == .runningForeground else { return }
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "\(name): element tree"
        tree.lifetime = .keepAlways
        add(tree)
    }

    /// For `tearDownWithError`, before the app is terminated.
    func recordScreenIfFailed(_ app: XCUIApplication?) {
        guard let app, (testRun?.totalFailureCount ?? 0) > 0 else { return }
        // Reading the element tree of a frozen app can fail too. Keep the picture and
        // let the rest of the teardown run.
        continueAfterFailure = true
        recordScreen(of: app, named: "screen at the failure")
    }
}
