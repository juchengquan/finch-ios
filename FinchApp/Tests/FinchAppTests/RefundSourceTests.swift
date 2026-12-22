import XCTest
import FinchCore
@testable import FinchApp

/// The purchases a refund can be linked to (finch#1038).
@MainActor
final class RefundSourceTests: XCTestCase {
    private func tx(_ id: String, entry: String, amount: Double = -10, kind: String = "expense",
                    ledger: String = "l1", account: String = "a1") -> Tx {
        Tx(id: id, merchant: id, amount: amount, account: account, date: "2026-06-01",
           ledgerId: ledger, kind: kind, entryId: entry)
    }

    /// Every row of the transaction being edited is left out, so it can't be picked
    /// as its own purchase.
    func test_theTransactionBeingEditedIsNotListed() {
        let txns = [tx("p1", entry: "e1"), tx("p2", entry: "e1", account: "a2"), tx("p3", entry: "e2"),
                    tx("p4", entry: "e3", amount: 10, kind: "income"), tx("p5", entry: "e4", ledger: "l2")]
        func listed(_ refund: Set<String>) -> [String] {
            RefundSourcePickerView.sources(txns, ledgerId: "l1", refund: refund).map(\.id)
        }
        XCTAssertEqual(listed([]), ["p1", "p2", "p3"], "a new refund can name any spending in its ledger")
        XCTAssertEqual(listed(["e1"]), ["p3"])
        XCTAssertEqual(listed(["e1", "e2"]), [], "a grid leaves out every card's transaction")
    }
}
