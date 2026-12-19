import XCTest
@testable import FinchApp

/// Typing a new amount over an existing split.
///
/// The rows of a reopened split arrive PINNED (`SplitAllocation.merging`) —
/// they are figures the user set before and must not be re-divided just by
/// opening the sheet. `redistribute()` therefore returns early when every row is
/// pinned, so `setTotal` moves the target without moving a single cell.
///
/// That is correct behaviour for the model and a silent data loss at the sheet:
/// `save()` sends `payload`, which still holds the old figures, so typing 120
/// over a 100 split saved 100 and said nothing. The model already computes the
/// right diagnosis; nothing consulted it.
final class SplitSaveGateTests: XCTestCase {

    /// A reopened two-card split of 100.
    private func reopened() -> SplitAllocation {
        SplitAllocation.merging([(id: Optional("a1"), amount: 60),
                                 (id: Optional("a2"), amount: 40)], total: 100, currency: "USD")
    }

    func test_aReopenedSplitStartsAgreeingWithItsTotal() {
        XCTAssertNil(reopened().problem, "60 + 40 = 100, nothing to complain about")
    }

    /// The bug, stated as an assertion: raising the total leaves the cells alone,
    /// so what would be SAVED no longer matches what is on screen.
    func test_raisingTheTotalLeavesTheCellsBehind() {
        var alloc = reopened()
        alloc.setTotal(120)
        XCTAssertEqual(alloc.allocated, 100, accuracy: 0.001,
                       "every row is pinned, so redistribute cannot move them")
        XCTAssertEqual(alloc.problem, .sumMismatch,
                       "and the model says so — this is the signal the sheet must not ignore")
    }

    /// Correcting a cell clears it. This is the way out of the blocked state, so
    /// it has to actually work.
    func test_correctingACellClearsTheMismatch() {
        var alloc = reopened()
        alloc.setTotal(120)
        alloc.setAmount("a1", 80)
        XCTAssertEqual(alloc.allocated, 120, accuracy: 0.001)
        XCTAssertNil(alloc.problem)
    }

    /// Unpinning a row lets it absorb the difference instead — the other way out.
    func test_unpinningARowAbsorbsTheDifference() {
        var alloc = reopened()
        alloc.setTotal(120)
        alloc.setAmount("a2", nil)
        XCTAssertEqual(alloc.allocated, 120, accuracy: 0.001, "a2 floats and takes the rest")
        XCTAssertNil(alloc.problem)
    }

    /// A single row is not a split, and must never be blocked.
    func test_aSingleRowIsNeverBlocked() {
        var alloc = SplitAllocation.merging([(id: Optional("a1"), amount: 100)], total: 100, currency: "USD")
        alloc.setTotal(120)
        XCTAssertNil(alloc.problem, "one row is a plain purchase, not a split")
    }

    /// The grid's own balance check, which gates the same save.
    func test_theGridBlocksUntilItsCellsReachTheTotal() {
        var grid = SplitAllocation(total: 100)
        for key in ["a1|c1", "a2|c1"] { grid.tick(key) }
        grid.setAmount("a1|c1", 60)
        grid.setAmount("a2|c1", 35)
        XCTAssertFalse(PurchaseFlow.isBalanced(grid), "5 unaccounted")
        grid.setAmount("a2|c1", 40)
        XCTAssertTrue(PurchaseFlow.isBalanced(grid))
    }

    // MARK: - Save waits until the split adds up exactly (#932)
    //
    // `problem` is what the grid page's ✓ is disabled on and what both sheets'
    // save() refuses with; `PurchaseFlow.isBalanced` is what puts "N unaccounted"
    // on the grid. The two must be the same rule in every currency, or ✓ stays
    // live while the red line is on screen — a split one minor unit off was
    // accepted and saved as the sum of its rows, not the typed total.

    private func split(_ total: Double, _ currency: String,
                       _ amounts: [Double]) -> SplitAllocation {
        var a = SplitAllocation(total: total, currency: currency)
        for (i, amount) in amounts.enumerated() {
            let id = "r\(i)"
            a.tick(id)
            a.setAmount(id, amount)
        }
        return a
    }

    /// The save gate and the unaccounted line are one rule.
    private func assertGateMatchesUnaccounted(_ a: SplitAllocation,
                                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.problem == .sumMismatch, !PurchaseFlow.isBalanced(a),
                       "problem = \(String(describing: a.problem)), isBalanced = \(PurchaseFlow.isBalanced(a))",
                       file: file, line: line)
    }

    func test_aDollarSplitOneCentOffIsBlocked_andUnaccounted() {
        let off = split(100, "USD", [50, 50.01])
        XCTAssertEqual(off.problem, .sumMismatch)
        XCTAssertFalse(PurchaseFlow.isBalanced(off))
        assertGateMatchesUnaccounted(off)

        let exact = split(100, "USD", [50, 50])
        XCTAssertNil(exact.problem)
        XCTAssertTrue(PurchaseFlow.isBalanced(exact))
        assertGateMatchesUnaccounted(exact)
    }

    func test_aYenSplitOneYenOffIsBlocked_andUnaccounted() {
        let off = split(1000, "JPY", [500, 501])
        XCTAssertEqual(off.problem, .sumMismatch)
        XCTAssertFalse(PurchaseFlow.isBalanced(off))
        assertGateMatchesUnaccounted(off)

        let exact = split(1000, "JPY", [500, 500])
        XCTAssertNil(exact.problem)
        XCTAssertTrue(PurchaseFlow.isBalanced(exact))
        assertGateMatchesUnaccounted(exact)
    }

    func test_aDinarSplitOneFilsOffIsBlocked_andUnaccounted() {
        let off = split(10, "BHD", [5, 5.001])
        XCTAssertEqual(off.problem, .sumMismatch)
        XCTAssertFalse(PurchaseFlow.isBalanced(off))
        assertGateMatchesUnaccounted(off)

        let exact = split(10, "BHD", [5, 5])
        XCTAssertNil(exact.problem)
        XCTAssertTrue(PurchaseFlow.isBalanced(exact))
        assertGateMatchesUnaccounted(exact)
    }

    /// A difference under half a minor unit (a total carrying a converted
    /// fraction) is still fully allocated; one over half is refused. The rule is
    /// the engine's own `abs(diff) < halfMinorUnit` (strict `<`), so at exactly
    /// half a unit the binary value decides — 100.005 − 100 is just under 0.005
    /// as a Double, while ¥0.5 is exact. A total typed through the UI is always
    /// a whole number of minor units, so the exact-half case is not reachable.
    func test_slackIsHalfAMinorUnitInEveryCurrency() {
        let usdUnder = split(100.004, "USD", [50, 50])
        XCTAssertNil(usdUnder.problem)
        XCTAssertTrue(PurchaseFlow.isBalanced(usdUnder))
        assertGateMatchesUnaccounted(usdUnder)

        let usdOver = split(100.006, "USD", [50, 50])
        XCTAssertEqual(usdOver.problem, .sumMismatch)
        XCTAssertFalse(PurchaseFlow.isBalanced(usdOver))
        assertGateMatchesUnaccounted(usdOver)

        let yenUnder = split(1000.4, "JPY", [500, 500])
        XCTAssertNil(yenUnder.problem)
        XCTAssertTrue(PurchaseFlow.isBalanced(yenUnder))
        assertGateMatchesUnaccounted(yenUnder)

        let yenAtEdge = split(1000.5, "JPY", [500, 500])
        XCTAssertEqual(yenAtEdge.problem, .sumMismatch, "¥0.5 is exactly representable and is not under ¥0.5")
        XCTAssertFalse(PurchaseFlow.isBalanced(yenAtEdge))
        assertGateMatchesUnaccounted(yenAtEdge)

        let bhdUnder = split(10.0004, "BHD", [5, 5])
        XCTAssertNil(bhdUnder.problem)
        XCTAssertTrue(PurchaseFlow.isBalanced(bhdUnder))
        assertGateMatchesUnaccounted(bhdUnder)

        let bhdOver = split(10.0006, "BHD", [5, 5])
        XCTAssertEqual(bhdOver.problem, .sumMismatch)
        XCTAssertFalse(PurchaseFlow.isBalanced(bhdOver))
        assertGateMatchesUnaccounted(bhdOver)
    }

    /// Page 2's ✓ is the grid's gate: valid shape AND fully allocated.
    func test_pageTwoCannotSaveWhileUnaccounted() {
        let off = split(100, "USD", [50, 50.01])
        XCTAssertFalse(PurchaseFlow.canSave(off), "a cent unaccounted blocks ✓")
        XCTAssertTrue(PurchaseFlow.canSave(split(100, "USD", [50, 50])))

        let yenOff = split(1000, "JPY", [500, 501])
        XCTAssertFalse(PurchaseFlow.canSave(yenOff))
        XCTAssertTrue(PurchaseFlow.canSave(split(1000, "JPY", [500, 500])))

        let dinarOff = split(10, "BHD", [5, 5.001])
        XCTAssertFalse(PurchaseFlow.canSave(dinarOff))
        XCTAssertTrue(PurchaseFlow.canSave(split(10, "BHD", [5, 5])))
    }

    /// A grid crossed out down to one cell short of the total still shows
    /// "unaccounted" — save must stay off even though one row is not a split.
    func test_aCrossedOutGridWithOneCellShortOfTheTotalCannotSave() {
        let oneCellShort = split(100, "USD", [60])
        XCTAssertNil(oneCellShort.problem, "one row is a plain purchase, not a split")
        XCTAssertFalse(PurchaseFlow.isBalanced(oneCellShort))
        XCTAssertFalse(PurchaseFlow.canSave(oneCellShort),
                       "page 2 saves its cells, and the lone cell does not reach the total")
        XCTAssertTrue(PurchaseFlow.canSave(split(100, "USD", [100])),
                      "a single cell holding the whole total is a valid save")
        XCTAssertFalse(PurchaseFlow.canSave(SplitAllocation(total: 0, currency: "USD")),
                       "an empty allocation has nothing to save")
    }

    /// A typed or pasted minus sign cannot make the rows look balanced while the
    /// saved cells (written as magnitudes) add up to more: rows are positive
    /// amounts. 150 and −50 against 100 would sum to the total signed, but the
    /// cells written are 150 + 50 = 200.
    func test_aNegativeCellIsStoredAsAMagnitudeAndBlocked() {
        let alloc = split(100, "USD", [150, -50])
        XCTAssertEqual(alloc.allocated, 200, accuracy: 0.001,
                       "the minus sign is dropped, as merging and cells already do")
        XCTAssertEqual(alloc.problem, .sumMismatch)
        XCTAssertFalse(PurchaseFlow.isBalanced(alloc))
        XCTAssertFalse(PurchaseFlow.canSave(alloc))
        assertGateMatchesUnaccounted(alloc)
    }
}
