import XCTest
import GRDB
@testable import FinchCore

/// Every leg-rebuild path must carry the account leg's reconcile mark
/// (cleared_at) + foreign-entry display fields (orig_*) across the rebuild —
/// the bug class from #167 where only updateTransaction forwarded them.
final class LegMetadataTests: XCTestCase {
    private func seeded() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { db in
            try db.execute(sql: "INSERT INTO ledgers (id,name,base_currency,is_default,created_at,updated_at) VALUES ('l1','L','USD',1,datetime('now'),datetime('now'))")
            try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES ('a1','l1','Cash','cash','USD',0,0,1,1,datetime('now'),datetime('now'))")
            for c in ["c1", "c2"] {
                try db.execute(sql: "INSERT INTO categories (id,ledger_id,parent_id,name,kind,sort_order,created_at,updated_at) VALUES (?,'l1',NULL,?,'expense',0,datetime('now'),datetime('now'))", arguments: [c, c])
            }
        }
        return q
    }

    /// Add an expense, mark its account posting cleared, return the posting id.
    private func addClearedExpense(_ q: DatabaseQueue, amount: Double = -50, date: String = "2026-05-01") throws -> String {
        try Apply.apply(dbQueue: q, action: "addTransaction", args: Args([
            "ledgerId": .string("l1"), "accountId": .string("a1"), "amount": .double(amount),
            "merchant": .string("Shop"), "categoryId": .string("c1"), "date": .string(date),
            "time": .string("10:00"), "skipRules": .bool(true),
        ]))
        let pid = try q.read { db in try String.fetchOne(db, sql: "SELECT id FROM postings WHERE account_id = 'a1'") }!
        try Apply.apply(dbQueue: q, action: "setCleared", args: Args(["id": .string(pid), "cleared": .bool(true)]))
        return pid
    }

    private func clearedAt(_ q: DatabaseQueue, _ pid: String) throws -> String? {
        try q.read { db in try String.fetchOne(db, sql: "SELECT cleared_at FROM postings WHERE id = ?", arguments: [pid]) }
    }

    func test_bulkRecategorize_preservesClearedAt() throws {
        let q = try seeded()
        let pid = try addClearedExpense(q)
        XCTAssertNotNil(try clearedAt(q, pid))
        try Apply.apply(dbQueue: q, action: "bulkRecategorize", args: Args(["ids": .array([.string(pid)]), "categoryId": .string("c2")]))
        // category moved c1 → c2, and the account leg stays cleared.
        try q.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT category_id FROM postings WHERE category_id IS NOT NULL"), "c2")
        }
        XCTAssertNotNil(try clearedAt(q, pid), "bulkRecategorize must not un-clear the account leg")
    }

    /// An opening-balance row in the selection is skipped; the rest still move.
    /// It used to abort the whole batch (the rebuild refuses the equity shape).
    func test_bulkRecategorize_skipsOpeningBalance() throws {
        let q = try seeded()
        let spend = try addClearedExpense(q)   // first: its helper reads the account's only posting
        try Apply.apply(dbQueue: q, action: "setOpeningBalance", args: Args(["id": .string("a1"), "amount": .double(100)]))
        let opening = try q.read { db in
            try String.fetchOne(db, sql: "SELECT p.id FROM postings p JOIN entries e ON e.id = p.entry_id WHERE e.kind = 'opening' AND p.account_id IS NOT NULL")
        }!
        try Apply.apply(dbQueue: q, action: "bulkRecategorize",
                        args: Args(["ids": .array([.string(opening), .string(spend)]), "categoryId": .string("c2")]))
        try q.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT p.category_id FROM postings p JOIN entries e ON e.id = p.entry_id WHERE e.kind = 'expense' AND p.account_id IS NULL"), "c2")
            XCTAssertNotEqual(try String.fetchOne(db, sql: "SELECT p.category_id FROM postings p JOIN entries e ON e.id = p.entry_id WHERE e.kind = 'opening' AND p.account_id IS NULL"), "c2")
        }
    }

    /// `cleared: true` on addTransaction books the account leg cleared in the
    /// same write (the web's reconcile "add missing" sends it).
    func test_addTransaction_clearedFlag() throws {
        let q = try seeded()
        try Apply.apply(dbQueue: q, action: "addTransaction", args: Args([
            "ledgerId": .string("l1"), "accountId": .string("a1"), "amount": .double(-12),
            "merchant": .string("On statement"), "categoryId": .string("c1"), "date": .string("2026-05-01"),
            "skipRules": .bool(true), "cleared": .bool(true),
        ]))
        try q.read { db in
            XCTAssertNotNil(try String.fetchOne(db, sql: "SELECT cleared_at FROM postings WHERE account_id = 'a1'"))
        }
    }

    func test_dateOnlyEdit_preservesClearedAt() throws {
        let q = try seeded()
        let pid = try addClearedExpense(q)
        try Apply.apply(dbQueue: q, action: "updateTransaction", args: Args(["id": .string(pid), "patch": .object(["date": .string("2026-06-15")])]))
        XCTAssertNotNil(try clearedAt(q, pid), "a date-only edit must not un-clear the account leg")
    }

    /// Editing a split's amount keeps every category and re-scales them in
    /// proportion; a category patch alongside is ignored, the amount still applies.
    func test_splitAmountEdit_keepsCategoriesInProportion() throws {
        let q = try seeded()
        let pid = try addClearedExpense(q, amount: -100)
        try Apply.apply(dbQueue: q, action: "setTransactionSplits", args: Args(["id": .string(pid), "splits": .array([
            .object(["categoryId": .string("c1"), "amount": .double(60)]),
            .object(["categoryId": .string("c2"), "amount": .double(40)]),
        ])]))
        func legs() throws -> [String] {
            try q.read { db in
                try Row.fetchAll(db, sql: "SELECT category_id, amount_base FROM postings WHERE account_id IS NULL ORDER BY sort_order")
                    .map { "\($0["category_id"] as String):\(Entries.r2($0["amount_base"] as Double))" }
            }
        }
        XCTAssertEqual(try legs(), ["c1:60.0", "c2:40.0"])
        try Apply.apply(dbQueue: q, action: "updateTransaction", args: Args(["id": .string(pid), "patch": .object(["amount": .double(-120)])]))
        XCTAssertEqual(try legs(), ["c1:72.0", "c2:48.0"])
        try Apply.apply(dbQueue: q, action: "updateTransaction",
                        args: Args(["id": .string(pid), "patch": .object(["amount": .double(-10), "category": .string("c1")])]))
        XCTAssertEqual(try legs(), ["c1:6.0", "c2:4.0"])
        XCTAssertNotNil(try clearedAt(q, pid))
    }

    func test_scaleSplitLegs() {
        XCTAssertEqual(Transactions.scaleSplitLegs([60, 40], 120, currency: "USD"), [72, 48])
        let thirds = Transactions.scaleSplitLegs([1, 1, 1], 10, currency: "USD")
        XCTAssertEqual(thirds.reduce(0, +), 10, accuracy: 1e-9)
        XCTAssertEqual(thirds.filter { $0 == 3.33 }.count, 2)
        XCTAssertEqual(Transactions.scaleSplitLegs([0, 0], 5, currency: "USD"), [5, 0])
    }

    func test_setTransactionSplits_preservesClearedAt() throws {
        let q = try seeded()
        let pid = try addClearedExpense(q, amount: -100)
        let splits: JSONValue = .array([
            .object(["categoryId": .string("c1"), "amount": .double(60)]),
            .object(["categoryId": .string("c2"), "amount": .double(40)]),
        ])
        try Apply.apply(dbQueue: q, action: "setTransactionSplits", args: Args(["id": .string(pid), "splits": splits]))
        XCTAssertNotNil(try clearedAt(q, pid), "splitting must not un-clear the account leg")
    }

    func test_changeLedgerBase_preservesClearedAt() throws {
        let q = try seeded()
        let pid = try addClearedExpense(q)
        try Apply.apply(dbQueue: q, action: "changeLedgerBase", args: Args(["ledgerId": .string("l1"), "newBase": .string("EUR")]))
        XCTAssertNotNil(try clearedAt(q, pid), "changing the ledger base must not un-reconcile every leg")
    }

    /// The opening-balance leg is the reconcile anchor — pre-cleared (web parity).
    func test_openingLeg_isPreCleared() throws {
        let q = try seeded()
        try Apply.apply(dbQueue: q, action: "createAccount", args: Args([
            "id": .string("a2"), "ledgerId": .string("l1"), "name": .string("Savings"),
            "type": .string("savings"), "currency": .string("USD"), "openingBalance": .double(1000),
        ]))
        try q.read { db in
            let cleared = try String.fetchOne(db, sql: """
                SELECT p.cleared_at FROM postings p JOIN entries e ON e.id = p.entry_id
                 WHERE e.kind = 'opening' AND p.account_id = 'a2'
                """)
            XCTAssertNotNil(cleared, "the opening account leg must be pre-cleared")
        }
    }
}
