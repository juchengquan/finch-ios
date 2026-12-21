import XCTest
import GRDB
@testable import FinchCore

/// Mirrors the web's updateTransaction orig_* clearing (finch PR #1026 / #1014):
/// editing the amount or currency re-denominates the posting in the account's
/// currency, so the stale orig_amount/orig_currency pair is cleared. Date-only
/// and account-only edits keep the typed figure.
final class UpdateTransactionOrigTests: XCTestCase {
    private func seeded() throws -> DatabaseQueue {
        let q = try TestSeed.base()
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at)
                VALUES ('a2','l1','Card','credit_card','USD',0,1,1,1,datetime('now'),datetime('now'))
                """)
            try db.execute(sql: "INSERT INTO exchange_rates (date,currency,rate) VALUES ('2026-05-08','JPY',0.0065)")
        }
        return q
    }

    /// A USD account in a USD ledger holding a ¥3,820 purchase.
    private func addForeign(_ q: DatabaseQueue) throws {
        try Apply.apply(dbQueue: q, action: "addTransaction", args: Args([
            "ledgerId": .string("l1"), "accountId": .string("a1"), "amount": .double(-3820),
            "currency": .string("JPY"), "merchant": .string("Yodobashi"), "categoryId": .string("c1"),
            "date": .string("2026-05-08"), "skipRules": .bool(true)]))
    }

    private func accountPosting(_ q: DatabaseQueue) throws -> String {
        try XCTUnwrap(try q.read { try String.fetchOne($0, sql: "SELECT id FROM postings WHERE account_id IS NOT NULL") })
    }

    private func orig(_ q: DatabaseQueue) throws -> (Double?, String?) {
        try q.read { db in
            let r = try Row.fetchOne(db, sql: "SELECT orig_amount, orig_currency FROM postings WHERE account_id IS NOT NULL")!
            return (r["orig_amount"], r["orig_currency"])
        }
    }

    private func edit(_ q: DatabaseQueue, _ patch: [String: JSONValue]) throws {
        try Apply.apply(dbQueue: q, action: "updateTransaction", args: Args([
            "id": .string(try accountPosting(q)), "patch": .object(patch)]))
    }

    /// Amount + currency in the account's currency (JPY → USD) clears orig.
    func test_amountAndCurrencyEditClearsOrig() throws {
        let q = try seeded()
        try addForeign(q)
        try edit(q, ["amount": .double(-30), "currency": .string("USD")])
        let (oa, oc) = try orig(q)
        XCTAssertNil(oa)
        XCTAssertNil(oc)
        try q.read { db in
            let r = try Row.fetchOne(db, sql: "SELECT amount, amount_base FROM postings WHERE account_id IS NOT NULL")!
            XCTAssertEqual(r["amount"] as Double, -30, accuracy: 0.001)
            XCTAssertEqual(r["amount_base"] as Double, -30, accuracy: 0.001)
        }
    }

    /// An amount-only edit is in the account's currency (even when numerically
    /// equal to the old typed figure) and clears orig.
    func test_amountOnlyEditClearsOrig() throws {
        let q = try seeded()
        try addForeign(q)
        try edit(q, ["amount": .double(-3820)])
        let (oa, oc) = try orig(q)
        XCTAssertNil(oa)
        XCTAssertNil(oc)
        try q.read { db in
            let r = try Row.fetchOne(db, sql: "SELECT amount_base FROM postings WHERE account_id IS NOT NULL")!
            XCTAssertEqual(r["amount_base"] as Double, -3820, accuracy: 0.001)
        }
    }

    /// A date-only re-lock keeps the typed figure — it is still what was entered.
    func test_dateOnlyEditPreservesOrig() throws {
        let q = try seeded()
        try addForeign(q)
        try edit(q, ["date": .string("2026-05-09")])
        let (oa, oc) = try orig(q)
        XCTAssertEqual(oa, -3820)
        XCTAssertEqual(oc, "JPY")
    }

    /// An account-only move (no money patch) keeps the typed figure.
    func test_accountOnlyEditPreservesOrig() throws {
        let q = try seeded()
        try addForeign(q)
        try edit(q, ["account": .string("a2")])
        let (oa, oc) = try orig(q)
        XCTAssertEqual(oa, -3820)
        XCTAssertEqual(oc, "JPY")
    }
}
