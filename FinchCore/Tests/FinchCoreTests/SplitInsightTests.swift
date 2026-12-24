import XCTest
@testable import FinchCore

/// The insight, digest and duplicate-check surfaces, which counted `Tx` rows as
/// transactions the same way the selectors did — plus two that go further wrong:
/// "biggest expense" ranked a leg against a whole purchase, and the duplicate
/// warning never fired for a split purchase at all.
final class SplitInsightTests: XCTestCase {

    private func leg(_ id: String, _ entry: String, _ amount: Double, account: String,
                     merchant: String = "Market", category: String? = "c1",
                     date: String = "2026-05-14", pending: Bool = false) -> Tx {
        Tx(id: id, merchant: merchant, category: category, amount: amount, account: account,
           date: date, pending: pending, ledgerId: "l1", kind: "expense", entryId: entry)
    }

    /// A $200 purchase paid $120 + $80, against an unsplit $150. The margins
    /// matter: each leg alone ($120, $80) loses to $150, so before the fix the
    /// smaller purchase won "biggest". Only a purchase-sized comparison gets it
    /// right, which is what makes this the adversarial case rather than a split
    /// that would have won either way.
    func test_weeklyDigest_countsPurchases_andRanksTheWholePurchaseAsBiggest() {
        let txns = [
            leg("p1", "e1", -120, account: "a1"),
            leg("p2", "e1", -80, account: "a2"),
            leg("p3", "e2", -150, account: "a1", merchant: "Sofa"),
        ]
        let digest = try! XCTUnwrap(Selectors.weeklyDigest(txns, "l1", "2026-05-20"))
        XCTAssertEqual(digest.txCount, 2, "two purchases, not three payment legs")
        XCTAssertEqual(digest.spent, 350, accuracy: 0.001, "the total was always right and must stay right")
        XCTAssertEqual(digest.biggestExpense?.merchant, "Market", "a $200 purchase outranks a $150 one")
        XCTAssertEqual(digest.biggestExpense?.amount ?? 0, 200, accuracy: 0.001, "at its true size")
    }

    /// The comparison is a FRACTION, which the Insights card turns into a percentage
    /// (#21). No parity fixture has the four weeks of history it needs.
    func test_weeklyDigest_comparesWithTheAverageAsAFraction() throws {
        let history = ["2026-04-14", "2026-04-21", "2026-04-28", "2026-05-05"].enumerated().map { i, date in
            leg("h\(i)", "h\(i)", -100, account: "a1", date: date)
        }
        let digest = try XCTUnwrap(Selectors.weeklyDigest(
            history + [leg("p1", "e1", -125, account: "a1", date: "2026-05-14")], "l1", "2026-05-20"))
        XCTAssertEqual(digest.avgWeeks, 4)
        XCTAssertEqual(try XCTUnwrap(digest.vsAvgPct), 0.25, accuracy: 0.0001)
    }

    /// A habitually-split merchant otherwise gets double weight in the vote.
    func test_suggestCategory_weighsAPurchaseOnce() {
        let txns = [
            leg("p1", "e1", -60, account: "a1", category: "food"),
            leg("p2", "e1", -40, account: "a2", category: "food"),
            leg("p3", "e2", -50, account: "a1", category: "shop"),
        ]
        let s = try! XCTUnwrap(Selectors.suggestCategory(txns, "l1", "Market"))
        XCTAssertEqual(s.count, 1, "the split purchase votes once")
        XCTAssertEqual(s.confidence, 0.5, accuracy: 0.001, "one vote each, so it is a tie — not 2:1")
    }

    func test_pendingInsight_countsPurchases() {
        let txns = [
            leg("p1", "e1", -60, account: "a1", pending: true),
            leg("p2", "e1", -40, account: "a2", pending: true),
        ]
        let insights = Selectors.generateInsights(InsightContext(
            txns: txns, accounts: [], budgets: [], categories: [],
            ledgerId: "l1", month: "2026-05", today: "2026-05-20", budgetToday: "2026-05-20"), fmt: { "$\($0)" })
        let pending = insights.first { $0.title.contains("pending to review") }
        XCTAssertEqual(pending?.title, "1 pending to review", "one purchase awaits confirmation, not two payments")
    }

    /// #904: a grid purchase (one entry per card) collapses into one row that
    /// keeps each card's categories by amount; the legs of ONE entry paid from
    /// two cards already share its splits and must not have them doubled.
    func test_byPurchase_keepsAGridPurchasesCategories_andOneEntrysSplitsOnce() {
        var g1 = leg("p1", "e1", -60, account: "a1", category: "food"); g1.groupId = "g"
        var g2 = leg("p2", "e2", -40, account: "a2", category: "transport"); g2.groupId = "g"
        let grid = try! XCTUnwrap(Selectors.byPurchase([g1, g2]).first)
        XCTAssertEqual(grid.amount, -100, accuracy: 0.001)
        XCTAssertEqual(grid.category, "food", "the largest share, as the projection picks")
        XCTAssertEqual(grid.splits?.map(\.categoryId), ["food", "transport"])
        XCTAssertEqual(grid.splits?.map(\.amountBase), [-60, -40])

        let splits = [TxSplit(id: "s1", categoryId: "food", amount: -70, amountBase: -70),
                      TxSplit(id: "s2", categoryId: "fun", amount: -30, amountBase: -30)]
        // A piece typed in another currency keeps that figure only while it is
        // alone: summed with another card's piece, it no longer names one.
        var y1 = leg("y1", "e4", -30, account: "a1", category: "food"); y1.groupId = "h"
        y1.splits = [TxSplit(id: "y1f", categoryId: "food", amount: -30, amountBase: -30, origAmount: -4000, origCurrency: "JPY")]
        var y2 = leg("y2", "e5", -20, account: "a2", category: "food"); y2.groupId = "h"
        let summed = try! XCTUnwrap(Selectors.byPurchase([y1, y2]).first?.splits)
        XCTAssertEqual(summed.map(\.amountBase), [-50])
        XCTAssertNil(summed[0].origAmount)
        XCTAssertNil(summed[0].origCurrency)

        var l1 = leg("q1", "e3", -60, account: "a1"); l1.splits = splits
        var l2 = leg("q2", "e3", -40, account: "a2"); l2.splits = splits
        XCTAssertEqual(Selectors.byPurchase([l1, l2]).first?.splits, splits)
    }

    /// The Watch can only write a single-card transaction, so a purchase paid on
    /// two cards cannot be repeated in one tap. Offering it twice ate two of three
    /// slots; offering it once would silently book the whole amount to one card.
    func test_recentExpenses_omitsSplitPurchasesEntirely() {
        var split1 = leg("p1", "e1", -60, account: "a1"); split1.accountLegCount = 2
        var split2 = leg("p2", "e1", -40, account: "a2"); split2.accountLegCount = 2
        var plain = leg("p3", "e2", -4, account: "a1", merchant: "Coffee"); plain.accountLegCount = 1
        let out = Selectors.recentExpenses([split1, split2, plain], "l1", 3)
        XCTAssertEqual(out.map(\.merchant), ["Coffee"], "no shortcut for a purchase a shortcut cannot make")
    }

    /// #904: a grid purchase (one entry per card, each with one account leg) is
    /// left out for the same reason a two-card purchase is.
    func test_recentExpenses_omitsGridPurchases() {
        var g1 = leg("g1", "e1", -60, account: "a1"); g1.accountLegCount = 1; g1.groupId = "g"
        var g2 = leg("g2", "e2", -40, account: "a2"); g2.accountLegCount = 1; g2.groupId = "g"
        var plain = leg("p3", "e3", -4, account: "a1", merchant: "Coffee"); plain.accountLegCount = 1
        XCTAssertEqual(Selectors.recentExpenses([g1, g2, plain], "l1", 3).map(\.merchant), ["Coffee"])
    }

    /// Re-adding a purchase that already exists as two payments got no warning at
    /// all, because the check compared the draft against a single leg.
    func test_findDuplicate_matchesAPurchaseByItsTotal_onAnyPayingCard() {
        let existing = [leg("p1", "e1", -60, account: "a1"), leg("p2", "e1", -40, account: "a2")]

        let onFirstCard = Selectors.findDuplicate(existing, "l1", DuplicateDraft(
            merchant: "Market", amount: -100, accountId: "a1", date: "2026-05-14", excludeId: nil))
        XCTAssertNotNil(onFirstCard, "a $100 Market purchase already exists as $60 + $40")

        let onSecondCard = Selectors.findDuplicate(existing, "l1", DuplicateDraft(
            merchant: "Market", amount: -100, accountId: "a2", date: "2026-05-14", excludeId: nil))
        XCTAssertNotNil(onSecondCard, "either paying card counts — a split has no single account")

        let unrelatedCard = Selectors.findDuplicate(existing, "l1", DuplicateDraft(
            merchant: "Market", amount: -100, accountId: "a9", date: "2026-05-14", excludeId: nil))
        XCTAssertNil(unrelatedCard, "a card that paid nothing towards it is not a match")

        let justALeg = Selectors.findDuplicate(existing, "l1", DuplicateDraft(
            merchant: "Market", amount: -60, accountId: "a1", date: "2026-05-14", excludeId: nil))
        XCTAssertNil(justALeg, "$60 is a payment, not the purchase — not the same thing")
    }

    /// Editing one leg of a split must not make the sheet warn about the purchase
    /// being edited. `excludeId` arrives as a posting id, so it has to exclude the
    /// whole purchase, not just that one row.
    func test_findDuplicate_excludesTheWholePurchaseBeingEdited() {
        let existing = [leg("p1", "e1", -60, account: "a1"), leg("p2", "e1", -40, account: "a2")]
        let m = Selectors.findDuplicate(existing, "l1", DuplicateDraft(
            merchant: "Market", amount: -100, accountId: "a1", date: "2026-05-14", excludeId: "p2"))
        XCTAssertNil(m, "excluding any leg excludes the purchase it belongs to")
    }
}
