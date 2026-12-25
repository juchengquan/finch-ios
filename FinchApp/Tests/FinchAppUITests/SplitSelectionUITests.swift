import XCTest

/// Regular-width (iPad) selection: picking a row in the list column fills the detail
/// column. Skipped on compact width, so the suite stays valid on an iPhone destination.
///
/// **Why this exists.** `idb`'s synthetic taps do not drive SwiftUI `List(selection:)` —
/// verified against the SwiftUI shell itself, where the same tap left the placeholder
/// showing — so the simulator-driving tools used everywhere else in this project cannot
/// answer whether selection works. XCUITest sends real touches and can.
///
/// That matters beyond tidiness: Phase 3 is replacing the iPad shell with a
/// `UISplitViewController`, and "does picking a row still fill the detail column" is the
/// single behaviour most likely to break in a way nobody notices until they use an iPad.
/// It was written against the SwiftUI shell so it captured the behaviour BEFORE the
/// swap, which is the only way it could prove the swap preserved it. The swap has since
/// happened for the Ledger, Budgets and Scheduled columns, and those converted screens
/// now SHIP BY DEFAULT — so this class runs twice, like `NavigationUITests`.
///
/// **Runs twice.** The base is the shipping default (`-uikitActivity YES`, native
/// columns); `SplitSelectionHostedUITests` below re-runs everything with `NO`. Both pass
/// the flag explicitly: inheriting the default would silently drop the hosted path, and
/// the hosted path is the fallback nobody looks at — exactly the kind of thing that rots
/// unwatched. `NavigationUITests` covers that fallback on iPhone; this is the only thing
/// covering it at regular width.
class SplitSelectionUITests: XCTestCase {

    var app: XCUIApplication!

    /// Overridden by `SplitSelectionHostedUITests`. Defaults to what ships.
    var uikitActivity: Bool { true }

    /// Prefixes assertion messages, so a failure says which implementation broke.
    var mode: String { uikitActivity ? "uikit" : "hosted" }

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-resetStore", "YES", "-disableNotifications", "YES",
                               "-uikitActivity", uikitActivity ? "YES" : "NO"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "[\(mode)] app did not reach foreground")

        // Regular width only. An iPhone destination has no detail column to fill, and
        // asserting one exists there would fail for the wrong reason.
        let width = app.windows.firstMatch.frame.width
        try XCTSkipUnless(width >= 700, "[\(mode)] regular width only — got \(width)pt")
    }

    override func tearDownWithError() throws {
        recordScreenIfFailed(app)
        app?.terminate()
        app = nil
    }

    /// A row in the list column, found by label across ANY element type.
    ///
    /// Deliberately not `.buttons` or `.cells`. In compact mode the rows are
    /// `NavigationLink`s and surface as buttons; in `List(selection:)` mode they are
    /// neither — a query for either type finds nothing, which is how the first version
    /// of this test failed while the app was working perfectly. Phase 3b will change
    /// the type again when the list column becomes a `UICollectionView`. The label is
    /// the stable thing across all three, so match on that.
    private func row(labelled prefix: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH[c] %@", prefix))
            .firstMatch
    }

    /// Bring the sidebar on screen if it isn't already.
    ///
    /// iPadOS auto-collapses columns in portrait, so on a portrait destination the
    /// sidebar is an overlay behind a toggle. The toggle is found by label rather than
    /// position: `navigationBars.buttons.element(boundBy: 0)` picks whichever nav bar
    /// the query resolves to first, and once a detail column is populated that is not
    /// reliably the one carrying the toggle — it found nothing on the UIKit split
    /// shell while the button was plainly there and tappable.
    private func revealSidebarIfNeeded() {
        if row(labelled: "Budgets").exists { return }
        let named = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "sidebar")).firstMatch
        if named.exists { named.tap(); return }
        let positional = app.navigationBars.buttons.element(boundBy: 0)
        if positional.exists { positional.tap() }
    }

    /// The whole contract in one test: the placeholder is up, a row is tapped, the
    /// detail column shows that account instead.
    func testSelectingAnAccountFillsTheDetailColumn() throws {
        // `DetailPlaceholder` — "Select an account" — is the empty state of the detail
        // column, so its presence proves the column exists and nothing is selected yet.
        let placeholder = app.staticTexts["Select an account"]
        XCTAssertTrue(placeholder.waitForExistence(timeout: 30),
                      "[\(mode)] no detail placeholder — this doesn't look like the split shell")

        let cell = row(labelled: "Checking")
        XCTAssertTrue(cell.waitForExistence(timeout: 30), "[\(mode)] no 'Checking' row in the list column")
        cell.tap()

        XCTAssertTrue(placeholder.waitForNonExistence(timeout: 15),
                      "[\(mode)] placeholder still showing — the selection never reached the detail column")
        // And the column actually rendered the account, rather than merely going blank.
        XCTAssertTrue(app.staticTexts["Transactions"].waitForExistence(timeout: 15),
                      "[\(mode)] detail column has no Transactions section — it cleared but didn't render the account")

        let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        shot.name = "iPad-account-selected-\(mode)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Switching section in the sidebar must not carry a stale detail across: Budgets
    /// should come up on its own placeholder, not the previously selected account.
    func testSwitchingSectionResetsTheDetailColumn() throws {
        let cell = row(labelled: "Checking")
        XCTAssertTrue(cell.waitForExistence(timeout: 30), "[\(mode)] no 'Checking' row in the list column")
        cell.tap()
        XCTAssertTrue(app.staticTexts["Select an account"].waitForNonExistence(timeout: 15),
                      "[\(mode)] selection never reached the detail column")

        revealSidebarIfNeeded()
        let target = row(labelled: "Budgets")
        XCTAssertTrue(target.waitForExistence(timeout: 15), "[\(mode)] no Budgets entry in the sidebar")
        target.tap()

        XCTAssertTrue(app.staticTexts["Select a budget"].waitForExistence(timeout: 15),
                      "[\(mode)] Budgets didn't come up on its own placeholder — a stale detail carried across")
    }
}

/// Every test above, re-run against the hosted SwiftUI columns — the fallback that
/// `-uikitActivity NO` selects. One flag, double the coverage, same as
/// `NavigationUIKitUITests` does for the compact shell.
final class SplitSelectionHostedUITests: SplitSelectionUITests {
    override var uikitActivity: Bool { false }
}
