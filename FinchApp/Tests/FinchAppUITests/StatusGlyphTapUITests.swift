import XCTest

/// Tapping a transaction's leading glyph flips pending ⇄ confirmed.
///
/// **Written BEFORE the swipe's status action was removed, and passing while it still
/// exists.** The swipe was the only status path any UI test drove; this one has to be
/// green first, or the removal trades a tested affordance for an untested one.
///
/// **Why a coordinate tap.** The control is deliberately NOT a `Button` — wrapping the
/// glyph in one silently dropped the KIND from every row's VoiceOver label
/// ("Expense, Groceries, …" became "Groceries, …"), because `children: .combine` does
/// not merge an interactive child's label. It is a `simultaneousGesture` on an
/// 18pt image in a 22pt box at the leading edge, so `app.buttons[…]` cannot find it and
/// a normalised x-offset is the honest way in. Kept small (6%) so it lands on the glyph
/// rather than the title beside it.
///
/// **Scope, against `TxRowTapTargetsUITests`.** That file guards the two tap targets on
/// the compact Activity feed — row body opens the editor, glyph confirms — and its
/// row-body case is the one that fails on the commit before the overlay fix. This file
/// covers what it does not: the OTHER direction (a confirmed row tapped back INTO the
/// pending bucket) on a DIFFERENT screen (the account detail).
///
/// A second test here originally asserted the glyph tap does not also open the editor.
/// It was removed: it passed on the build where row selection was broken outright, so
/// it never detected the defect it appeared to be about. `TxRowTapTargetsUITests` holds
/// that ground properly.
final class StatusGlyphTapUITests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-resetStore", "YES", "-disableNotifications", "YES",
                               "-uikitActivity", "YES", "-routeTo", "account:credit"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "app did not reach foreground")
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
    }

    func testTappingTheGlyphMovesARowIntoThePendingBucket() throws {
        let header = pendingHeader()
        XCTAssertNotNil(header, "no \"To confirm\" bucket — the seed has no pending rows")

        app.tapStatusGlyphOfFirstConfirmedRow()

        let after = waitForChange(from: header) { self.pendingHeader() }
        XCTAssertNotEqual(after, header,
                          "header BEFORE: \(header ?? "nil") | AFTER: \(after ?? "nil") — tapping "
                          + "the glyph did not move the row into the pending bucket")
    }

    // MARK: Reading the screen

    private func pendingHeader() -> String? {
        let h = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH[c] %@", "To confirm")).firstMatch
        guard h.waitForExistence(timeout: 20) else { return nil }
        return h.label
    }

    private func waitForChange(from before: String?, read: () -> String?) -> String? {
        let deadline = Date().addingTimeInterval(5)
        var now = read()
        while now == before && Date() < deadline {
            usleep(100_000)
            now = read()
        }
        return now
    }
}
