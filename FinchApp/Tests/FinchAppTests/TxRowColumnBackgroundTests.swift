#if os(iOS)
import XCTest
import UIKit
import FinchCore
@testable import FinchApp

/// The iPad column's transaction-row background: it shows SELECTION and never shows
/// HIGHLIGHT (#711).
///
/// Tapping a swipe action highlights the cell, and diffable moves that cell rather
/// than re-dequeuing it, so a background that follows `isHighlighted` arrives grey in
/// the row's new position and fades there for about half a second. The pushed screen
/// fixed that by pinning the background outright (`txRowBackground()`, #702) — which
/// the column cannot use, because the column's selected row has to look selected.
///
/// These assert resolved colours, not configuration fields: the system background may
/// express a state through `backgroundColor` or through `backgroundColorTransformer`,
/// and only the resolved colour is what the screen shows.
final class TxRowColumnBackgroundTests: XCTestCase {

    private let traits = UITraitCollection(userInterfaceStyle: .light)

    private func state(selected: Bool, highlighted: Bool) -> UICellConfigurationState {
        var s = UICellConfigurationState(traitCollection: traits)
        s.isSelected = selected
        s.isHighlighted = highlighted
        return s
    }

    private func colour(_ config: UIBackgroundConfiguration) -> UIColor {
        config.resolvedBackgroundColor(for: .systemBlue).resolvedColor(with: traits)
    }

    /// The system's own grouped-cell background for a state — what the column painted
    /// before this change, and the look a selected row must keep.
    private func system(_ s: UICellConfigurationState) -> UIColor {
        colour(UIBackgroundConfiguration.listGroupedCell().updated(for: s))
    }

    func testThePlainRowMatchesTheSystemRow() {
        let plain = state(selected: false, highlighted: false)
        XCTAssertEqual(colour(txRowColumnBackground(for: plain)), system(plain))
    }

    func testASelectedRowShowsTheSystemSelectedTint() {
        let selected = state(selected: true, highlighted: false)
        let plain = state(selected: false, highlighted: false)
        // Guards the test itself: if the system stopped tinting selection, the
        // assertion below would pass on a row nobody can see is selected.
        XCTAssertNotEqual(system(selected), system(plain), "the system no longer tints a selected grouped cell")
        XCTAssertEqual(colour(txRowColumnBackground(for: selected)), system(selected))
    }

    /// The bug: a highlighted-only row must look exactly like a plain one.
    func testAHighlightedRowPaintsNothing() {
        let highlighted = state(selected: false, highlighted: true)
        let plain = state(selected: false, highlighted: false)
        // Guards the test itself: without a system highlight colour there is nothing
        // for this test to catch.
        XCTAssertNotEqual(system(highlighted), system(plain), "the system no longer paints a highlighted grouped cell")
        XCTAssertEqual(colour(txRowColumnBackground(for: highlighted)), system(plain))
    }

    /// Selected AND highlighted — touching the selected row — still reads as selected,
    /// and as the plain selected tint rather than a highlighted variant of it.
    func testASelectedHighlightedRowShowsTheSelectedTint() {
        let both = state(selected: true, highlighted: true)
        let selected = state(selected: true, highlighted: false)
        XCTAssertEqual(colour(txRowColumnBackground(for: both)), system(selected))
    }
}

/// The same contract on the real feed's cells, in both of its modes.
///
/// The tests above pin the background builder; these pin that the feed uses it. A
/// recording cannot: the swipe status action that produced the original grey (#702)
/// is gone, and no interaction left in the column both highlights a cell and moves it
/// in a way the frames could tell apart (#711's PR records what was tried). So the
/// highlight is set directly here, on a cell the feed configured.
@MainActor
final class TxRowColumnBackgroundWiringTests: XCTestCase {

    override func setUp() async throws {
        _ = try await SharedStoreFixture.load()
    }

    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }

    /// Show `feed` in a window and return its collection view, laid out.
    private func host(_ feed: ActivityFeedVC, height: CGFloat = 844) throws -> UICollectionView {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: height))
        self.window = window
        let nav = UINavigationController(rootViewController: feed)
        window.rootViewController = nav
        window.makeKeyAndVisible()
        nav.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        nav.view.layoutIfNeeded()
        return try XCTUnwrap(feed.view.subviews.compactMap { $0 as? UICollectionView }.first,
                             "the feed has no collection view")
    }

    /// The visible cells of one kind, found by what the data source says sits at
    /// their index path.
    private func cells(_ kind: ActivityFeedVC.RowKind, in list: UICollectionView,
                       of feed: ActivityFeedVC) -> [UICollectionViewListCell] {
        list.indexPathsForVisibleItems
            .filter { feed.rowKind(at: $0) == kind }
            .compactMap { list.cellForItem(at: $0) as? UICollectionViewListCell }
    }

    private func colour(_ cell: UICollectionViewListCell) throws -> UIColor {
        // The path UIKit itself takes on a state change: a pending update, applied on
        // the next layout pass.
        cell.setNeedsUpdateConfiguration()
        cell.layoutIfNeeded()
        let bg = try XCTUnwrap(cell.backgroundConfiguration, "the cell has no background")
        return bg.resolvedBackgroundColor(for: cell.tintColor).resolvedColor(with: cell.traitCollection)
    }

    func testColumnRowsShowSelectionAndNeverHighlight() throws {
        let feed = ActivityFeedVC(onSelect: { _ in })
        let rows = cells(.transaction, in: try host(feed), of: feed)
        XCTAssertFalse(rows.isEmpty, "the column shows no transaction rows")

        for cell in rows {
            let plain = try colour(cell)
            cell.isHighlighted = true
            XCTAssertEqual(try colour(cell), plain, "a highlighted column row painted the highlight")
            cell.isHighlighted = false
            cell.isSelected = true
            XCTAssertNotEqual(try colour(cell), plain, "a selected column row shows no selection")
            cell.isSelected = false
        }
    }

    /// The pushed feed keeps #702's pinned background: every transaction row shows the
    /// grouped-cell colour, highlighted or not, and none carries the column's handler.
    func testPushedFeedRowsKeepThePinnedBackground() throws {
        let feed = ActivityFeedVC()
        let rows = cells(.transaction, in: try host(feed), of: feed)
        XCTAssertFalse(rows.isEmpty, "the pushed feed shows no transaction rows")

        for cell in rows {
            XCTAssertNil(cell.configurationUpdateHandler, "a pushed-feed row picked up the column's handler")
            let pinned = UIColor.secondarySystemGroupedBackground.resolvedColor(with: cell.traitCollection)
            XCTAssertEqual(try colour(cell), pinned, "a pushed-feed row lost the pinned background")
            cell.isHighlighted = true
            XCTAssertEqual(try colour(cell), pinned, "a highlighted pushed-feed row painted the highlight")
            cell.isHighlighted = false
        }
    }

    /// One cell registration serves every row kind, so a cell that was a column
    /// transaction row comes back as the mode picker or the review bar. Those must not
    /// keep the row's handler, which would repaint their `.clear()` background as a card.
    ///
    /// Reuse is forced: forty more rows, a short window and no prefetching, scrolled to
    /// the end and back so the top rows are dequeued again from a pool of former
    /// transaction cells; then the review queue, whose bar is dequeued the same way.
    func testReusedCellsDropTheColumnBackground() throws {
        let store = FinchStore.shared
        let account = try XCTUnwrap(store.accounts.first)
        for i in 0..<40 {
            try store.apply(.addTransaction, Args([
                "ledgerId": .string(store.activeLedgerId), "accountId": .string(account.id),
                "amount": .double(-Double(i + 1)), "merchant": .string("Reuse \(i)"),
                "date": .string(store.wallToday)]), origin: .ambient)
        }

        let feed = ActivityFeedVC(onSelect: { _ in })
        let list = try host(feed, height: 400)
        list.isPrefetchingEnabled = false

        var seen: Set<ActivityFeedVC.RowKind> = []
        func checkTopRows(_ moment: String) throws {
            for kind in [ActivityFeedVC.RowKind.modePicker, .reviewBar] {
                for cell in cells(kind, in: list, of: feed) {
                    seen.insert(kind)
                    XCTAssertNil(cell.configurationUpdateHandler,
                                 "\(kind) kept a transaction row's handler (\(moment))")
                    var alpha: CGFloat = 0
                    try colour(cell).getRed(nil, green: nil, blue: nil, alpha: &alpha)
                    XCTAssertEqual(alpha, 0, "\(kind) is no longer clear (\(moment))")
                }
            }
        }
        func roundTrip() {
            let top = -list.adjustedContentInset.top
            var y = top
            while y < list.contentSize.height {
                y += 150
                list.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                list.layoutIfNeeded()
            }
            while y > top {
                y = max(top, y - 150)
                list.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                list.layoutIfNeeded()
            }
        }

        try checkTopRows("first layout")
        roundTrip()
        try checkTopRows("after scrolling back up")
        feed.toggleReviewQueue()
        list.layoutIfNeeded()
        try checkTopRows("review queue on")
        roundTrip()
        try checkTopRows("review queue, after scrolling back up")
        XCTAssertEqual(seen, [.modePicker, .reviewBar], "the test never saw both kinds it guards")
    }
}
#endif
