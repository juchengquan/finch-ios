import XCTest
import GRDB
@testable import FinchCore

/// Changing only the category of a legacy expense must leave its base figures and
/// legs as they are. In a yen ledger a dollar side can be stored at the cent
/// (−1562.53); rounding that leg alone against an exact category side booked the
/// difference as a new fx leg (#42).
final class LegacyForeignExpenseTests: XCTestCase {
    private struct Leg: Equatable {
        let account: String
        let amount: Double
        let base: Double
        let currency: String
    }

    private let legacy = [
        Leg(account: "jpy-usd", amount: -10, base: -1562.53, currency: "USD"),
        Leg(account: "category", amount: 1562.53, base: 1562.53, currency: "JPY"),
    ]

    /// A yen ledger with a dollar account, and two expense categories.
    private func db() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { db in
            try db.execute(sql: "INSERT INTO ledgers (id,name,base_currency,is_default,created_at,updated_at) VALUES ('jpy','JPY','JPY',1,datetime('now'),datetime('now'))")
            for (id, ccy) in [("jpy-1", "JPY"), ("jpy-usd", "USD")] {
                try db.execute(sql: """
                    INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at)
                    VALUES (?,?,?,'cash',?,0,0,1,1,datetime('now'),datetime('now'))
                    """, arguments: [id, "jpy", id, ccy])
            }
            for c in ["jpy-food", "jpy-fun"] {
                try db.execute(sql: "INSERT INTO categories (id,ledger_id,parent_id,name,kind,sort_order,created_at,updated_at) VALUES (?,'jpy',NULL,?,'expense',0,datetime('now'),datetime('now'))",
                               arguments: [c, c])
            }
        }
        return q
    }

    /// A legacy expense: USD −10 at base −1562.53, category +1562.53, written to the
    /// unsealed row after posting (no current write path stores a cent in yen).
    private func legacyExpense(_ q: DatabaseQueue) throws -> String {
        let id = try q.write { db in
            try Entries.postEntry(db, Entries.NewEntry(
                ledgerId: "jpy", date: "2026-05-01", description: "Market", kind: .expense,
                legs: [.account(Entries.AccountLeg(accountId: "jpy-usd", amount: -10, amountBase: -1562.53, exchangeRate: 156.253)),
                       .category(Entries.CategoryLeg(categoryId: "jpy-food", amountBase: 1562.53))],
                skipRules: true))
        }
        try q.write { db in
            try db.execute(sql: "UPDATE entries SET sealed = 0 WHERE id = ?", arguments: [id])
            try db.execute(sql: "UPDATE postings SET amount = -10, amount_base = -1562.53, exchange_rate = 156.253 WHERE entry_id = ? AND account_id = 'jpy-usd'", arguments: [id])
            try db.execute(sql: "UPDATE postings SET amount = 1562.53, amount_base = 1562.53 WHERE entry_id = ? AND account_id IS NULL", arguments: [id])
            try db.execute(sql: "UPDATE entries SET sealed = 1 WHERE id = ?", arguments: [id])
            try Entries.recomputeAccountFromPostings(db, "jpy-usd")
        }
        XCTAssertEqual(try legs(q, id), legacy, "the premise: the row really is stored this way")
        XCTAssertTrue(try Audit.run(on: q).isEmpty)
        return id
    }

    private func legs(_ q: DatabaseQueue, _ entryId: String) throws -> [Leg] {
        try q.read { db in
            try Row.fetchAll(db, sql: "SELECT account_id, amount, amount_base, currency FROM postings WHERE entry_id = ? ORDER BY sort_order",
                             arguments: [entryId]).map {
                Leg(account: ($0["account_id"] as String?) ?? "category", amount: $0["amount"] as Double,
                    base: $0["amount_base"] as Double, currency: $0["currency"] as String)
            }
        }
    }

    private func category(_ q: DatabaseQueue, _ entryId: String) throws -> String? {
        try q.read { db in
            try String.fetchOne(db, sql: "SELECT category_id FROM postings WHERE entry_id = ? AND account_id IS NULL", arguments: [entryId])
        }
    }

    func test_bulkRecategorize_keepsTheLegacyBasesAndAddsNoFxLeg() throws {
        let q = try db()
        let id = try legacyExpense(q)
        try Apply.apply(dbQueue: q, action: "bulkRecategorize", args: Args([
            "ids": .array([.string(id)]), "categoryId": .string("jpy-fun")]))
        XCTAssertEqual(try legs(q, id), legacy)
        XCTAssertEqual(try category(q, id), "jpy-fun")
        XCTAssertTrue(try Audit.run(on: q).isEmpty)
    }

    func test_ruleRecategorize_keepsTheLegacyBasesAndAddsNoFxLeg() throws {
        let q = try db()
        let id = try legacyExpense(q)
        let condition: JSONValue = .object(["field": .string("merchant"), "op": .string("contains"), "value": .string("market")])
        let actions: JSONValue = .array([.object(["type": .string("set_category"), "categoryId": .string("jpy-fun")])])
        try Apply.apply(dbQueue: q, action: "createRule", args: Args([
            "id": .string("r1"), "ledgerId": .string("jpy"), "name": .string("Market→fun"),
            "condition": condition, "actions": actions]))
        try Apply.apply(dbQueue: q, action: "backfillRule", args: Args(["id": .string("r1")]))
        XCTAssertEqual(try legs(q, id), legacy)
        XCTAssertEqual(try category(q, id), "jpy-fun")
        XCTAssertTrue(try Audit.run(on: q).isEmpty)
    }

    func test_clearingSplits_keepsTheLegacyBasesAndAddsNoFxLeg() throws {
        let q = try db()
        let id = try legacyExpense(q)
        try Apply.apply(dbQueue: q, action: "setTransactionSplits", args: Args([
            "id": .string(id), "splits": .array([])]))
        XCTAssertEqual(try legs(q, id), legacy)
        XCTAssertTrue(try Audit.run(on: q).isEmpty)
    }
}
