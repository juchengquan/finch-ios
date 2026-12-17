import XCTest
@testable import FinchApp
import FinchCore

/// The two-page flow's decisions and the payload it produces.
///
/// These are deliberately tested here rather than through the allocation model:
/// the predecessor plan shipped unsigned shares that made the engine reject every
/// expense split, and 407 green tests missed it because all of them exercised the
/// model — which was already correct. The bug was in what the sheet SENT.
final class PurchaseCellsTests: XCTestCase {

    // MARK: which page 2, if any

    func test_oneCardOneCategory_needsNoSecondPage() {
        XCTAssertEqual(PurchaseFlow.page2(accounts: 1, categories: 1), .notNeeded,
                       "nothing to divide, so the tick saves straight from page 1")
    }

    func test_oneAxisSplit_isAList() {
        XCTAssertEqual(PurchaseFlow.page2(accounts: 2, categories: 1), .list)
        XCTAssertEqual(PurchaseFlow.page2(accounts: 1, categories: 3), .list)
    }

    /// Previously unreachable by construction: the sheet made the two splits
    /// mutually exclusive on purpose, because the engine could not store the shape.
    /// It can now — as one transaction per card — so the combination routes to the
    /// grid instead of being blocked.
    func test_bothAxesSplit_isAGrid() {
        XCTAssertEqual(PurchaseFlow.page2(accounts: 2, categories: 2), .grid)
        XCTAssertEqual(PurchaseFlow.page2(accounts: 3, categories: 4), .grid)
    }

    // MARK: the payload

    private func alloc(total: Double, currency: String = "USD",
                       _ cells: [(String, String?, Double)]) -> SplitAllocation {
        var a = SplitAllocation(total: total, currency: currency)
        for (acct, cat, amount) in cells {
            let key = PurchaseFlow.cellKey(account: acct, category: cat)
            a.tick(key)
            a.setAmount(key, amount)
        }
        return a
    }

    /// A 2×2 grid is sent as FOUR cells. The engine derives the shape from the
    /// category count (Decision 15); the sheet does not pre-group by card.
    func test_aTwoByTwoGrid_issentAsFourCells() {
        let a = alloc(total: 100, [
            ("a1", "c1", 40), ("a1", "c2", 20), ("a2", "c1", 30), ("a2", "c2", 10),
        ])
        let cells = PurchaseFlow.cells(from: a, kind: .expense)
        XCTAssertEqual(cells.count, 4, "four cells, sent as four — the engine groups them")
    }

    /// The bug the predecessor shipped: unsigned shares. An expense's cells must be
    /// NEGATIVE, or the engine rejects the split.
    func test_anExpensesCellsAreNegative_andIncomesArePositive() {
        let a = alloc(total: 100, [("a1", "c1", 60), ("a2", "c1", 40)])

        let expense = PurchaseFlow.cells(from: a, kind: .expense).compactMap { cellAmount($0) }
        XCTAssertEqual(expense.sorted(), [-60, -40].sorted(), "an expense leaves the account")

        let income = PurchaseFlow.cells(from: a, kind: .income).compactMap { cellAmount($0) }
        XCTAssertEqual(income.sorted(), [40, 60], "income arrives")
    }

    /// An absent cell is absent — not a zero. A zero-amount cell would become a $0
    /// category leg on that transaction and pollute category counts.
    func test_aCrossedOutCellIsAbsent_notZero() {
        let a = alloc(total: 100, [("a1", "c1", 60), ("a2", "c2", 40)])
        let cells = PurchaseFlow.cells(from: a, kind: .expense)
        XCTAssertEqual(cells.count, 2, "only the two combinations that happened")
    }

    /// The composite key has to survive a round trip, including the
    /// uncategorized case, or a cell is silently reassigned.
    func test_theCellKeyRoundTrips() {
        let withCat = PurchaseFlow.cellKey(account: "a1", category: "c1")
        XCTAssertEqual(PurchaseFlow.splitCellKey(withCat).account, "a1")
        XCTAssertEqual(PurchaseFlow.splitCellKey(withCat).category, "c1")

        let noCat = PurchaseFlow.cellKey(account: "a1", category: nil)
        XCTAssertEqual(PurchaseFlow.splitCellKey(noCat).account, "a1")
        XCTAssertNil(PurchaseFlow.splitCellKey(noCat).category, "uncategorized stays uncategorized")
    }

    // MARK: the margins

    /// The cells drive the totals, and saving is refused until they reach the
    /// purchase amount. Reachable only when every cell is pinned — a single
    /// floating cell absorbs the difference, so a test that leaves one would never
    /// see the block.
    func test_savingIsRefusedWhileTheCellsDoNotReachTheTotal() {
        let short = alloc(total: 100, [("a1", "c1", 60), ("a2", "c1", 35)])
        XCTAssertFalse(PurchaseFlow.isBalanced(short), "$5 unaccounted")
        XCTAssertEqual(PurchaseFlow.unallocated(short), 5, accuracy: 0.001)

        let exact = alloc(total: 100, [("a1", "c1", 60), ("a2", "c1", 40)])
        XCTAssertTrue(PurchaseFlow.isBalanced(exact))
    }

    /// An amount that does not divide evenly must still sum exactly — the last
    /// floating cell takes the remainder, the same trick the engine uses on its
    /// final leg rather than leaving a residue.
    func test_anUnevenSplitStillSumsExactly() {
        var a = SplitAllocation(total: 100)
        for key in ["a1|c1", "a2|c1", "a3|c1"] { a.tick(key) }
        XCTAssertEqual(a.allocated, 100, accuracy: 0.001, "33.33 + 33.33 + 33.34")
    }

    /// Going back to page 1 and adding a card must not disturb what was already
    /// typed. This falls out of `redistribute` respecting `pinned`, so it should
    /// pass immediately — it is here because it is the behaviour a later refactor
    /// is most likely to break silently.
    func test_addingACardLeavesTypedCellsAlone() {
        var a = alloc(total: 100, [("a1", "c1", 60)])
        a.tick(PurchaseFlow.cellKey(account: "a2", category: "c1"))
        let typed = a.rows.first { $0.id == "a1|c1" }
        XCTAssertEqual(typed?.amount, 60, "what the user typed still stands")
        XCTAssertEqual(a.allocated, 100, accuracy: 0.001, "and the new cell took the rest")
    }

    /// The shape follows what is TICKED, not what is funded.
    ///
    /// `payload` returns funded rows only, and the pickers no longer collect
    /// amounts — so keying the decision off it would leave page 2 unreachable
    /// for every new purchase, which is exactly the bug this guards.
    func test_theShapeFollowsTickedRowsNotFundedOnes() {
        var accounts = SplitAllocation(total: 0)   // no amount typed yet
        accounts.tick("a1"); accounts.tick("a2")
        var categories = SplitAllocation(total: 0)
        categories.tick("c1"); categories.tick("c2")

        XCTAssertTrue(accounts.payload.isEmpty, "nothing is funded yet")
        XCTAssertEqual(PurchaseFlow.page2(accounts: accounts.rows.count,
                                          categories: categories.rows.count), .grid)
    }

    /// Which axis a one-axis split divides — page 2 renders a flat list for it
    /// rather than N sections of one row each.
    func test_theSplitAxisNamesWhatIsBeingDivided() {
        XCTAssertEqual(PurchaseFlow.splitAxis(accounts: 1, categories: 3), .categories)
        XCTAssertEqual(PurchaseFlow.splitAxis(accounts: 3, categories: 1), .accounts)
        XCTAssertEqual(PurchaseFlow.splitAxis(accounts: 2, categories: 2), .both)
        XCTAssertEqual(PurchaseFlow.splitAxis(accounts: 1, categories: 1), .none)
    }

    // MARK: the currency's own precision (#927)
    //
    // "Fully allocated" is within half the purchase currency's smallest unit —
    // the engine's own line (`Currencies.halfMinorUnit`): 0.005 for dollars, as
    // before; ¥0.5; 0.0005 BHD.

    func test_aYenGridOffByLessThanHalfAYenIsFullyAllocated() {
        // A total carrying a fraction of a yen (a converted figure) against
        // whole-yen cells. Nobody can type the difference, and nothing shows it.
        let a = alloc(total: 1000.4, currency: "JPY", [("a1", "c1", 600), ("a2", "c1", 400)])
        XCTAssertTrue(PurchaseFlow.isBalanced(a))
    }

    func test_aYenGridOffByMoreThanHalfAYenIsNot() {
        let a = alloc(total: 1000.6, currency: "JPY", [("a1", "c1", 600), ("a2", "c1", 400)])
        XCTAssertFalse(PurchaseFlow.isBalanced(a))
        let aYenShort = alloc(total: 1000, currency: "JPY", [("a1", "c1", 600), ("a2", "c1", 399)])
        XCTAssertFalse(PurchaseFlow.isBalanced(aYenShort))
    }

    func test_aDinarGridOffByTwoFilsIsNotFullyAllocated() {
        let a = alloc(total: 10, currency: "BHD", [("a1", "c1", 5), ("a2", "c1", 5.002)])
        XCTAssertFalse(PurchaseFlow.isBalanced(a))
        XCTAssertEqual(PurchaseFlow.unallocated(a), -0.002, accuracy: 1e-9)

        let exact = alloc(total: 10, currency: "BHD", [("a1", "c1", 4.998), ("a2", "c1", 5.002)])
        XCTAssertTrue(PurchaseFlow.isBalanced(exact))
    }

    func test_aDollarGridIsFullyAllocatedExactlyAsBefore() {
        let underHalfACent = alloc(total: 100.004, [("a1", "c1", 60), ("a2", "c1", 40)])
        XCTAssertTrue(PurchaseFlow.isBalanced(underHalfACent))
        let aCentShort = alloc(total: 100, [("a1", "c1", 60), ("a2", "c1", 39.99)])
        XCTAssertFalse(PurchaseFlow.isBalanced(aCentShort))
    }

    /// Seeding from both margins rounds every cell, and the last cell's balancing
    /// amount, to the purchase currency — whole yen, not 166.50.
    func test_aSeededYenGridHasWholeYenCells_theLastBalancing() {
        let g = PurchaseFlow.seedGrid(accounts: [("a1", 333), ("a2", 667)],
                                      categories: [("c1", 500), ("c2", 500)],
                                      total: 1000, currency: "JPY")
        XCTAssertEqual(g.rows.map(\.amount), [167, 167, 334, 332])
        XCTAssertTrue(PurchaseFlow.isBalanced(g))
    }

    func test_aSeededDinarGridKeepsFils_theLastBalancing() {
        let g = PurchaseFlow.seedGrid(accounts: [("a1", 3.333), ("a2", 6.667)],
                                      categories: [("c1", 4.5), ("c2", 5.5)],
                                      total: 10, currency: "BHD")
        XCTAssertEqual(g.rows.map(\.amount), [1.5, 1.833, 3.0, 3.667])
        XCTAssertEqual(g.allocated, 10, accuracy: 1e-9)
    }

    /// A cell worth a few fils is money, not a zero: it is sent. Rounded to
    /// cents, 0.004 BHD read as nothing and the leg silently disappeared.
    func test_aFewFilsIsACellNotAZero() {
        let a = alloc(total: 10, currency: "BHD", [("a1", "c1", 9.996), ("a2", "c1", 0.004)])
        let cells = PurchaseFlow.cells(from: a, kind: .expense)
        XCTAssertEqual(cells.count, 2)
        XCTAssertEqual(cells.compactMap(cellAmount).last ?? 0, -0.004, accuracy: 1e-9)
    }

    private func cellAmount(_ v: JSONValue) -> Double? {
        guard case .object(let o) = v, case .double(let d)? = o["amount"] else { return nil }
        return d
    }
}
