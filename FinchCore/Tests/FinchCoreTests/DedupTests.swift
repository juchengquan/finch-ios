import XCTest
import GRDB
@testable import FinchCore

/// A UNIQUE dedup collision should surface as a friendly localized I18nError
/// rather than a raw SQLite constraint error — port of the web's
/// _shared/with-dedup-message.ts behavior (Dedup.wrap).
final class DedupTests: XCTestCase {
    private func seeded() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { db in
            try db.execute(sql: "INSERT INTO ledgers (id,name,base_currency,is_default,created_at,updated_at) VALUES ('l1','L','USD',1,datetime('now'),datetime('now'))")
            try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES ('a1','l1','Cash','cash','USD',0,0,1,1,datetime('now'),datetime('now'))")
            try db.execute(sql: "INSERT INTO categories (id,ledger_id,parent_id,name,kind,sort_order,created_at,updated_at) VALUES ('c1','l1',NULL,'Food','expense',0,datetime('now'),datetime('now'))")
        }
        return q
    }

    private func addCoffee(_ q: DatabaseQueue) throws {
        // `time` is required for a non-NULL dedup_hash, so an identical second
        // insert collides on idx_entry_dedup.
        try Apply.apply(dbQueue: q, action: "addTransaction", args: Args([
            "ledgerId": .string("l1"), "accountId": .string("a1"), "amount": .double(-4.50),
            "merchant": .string("Blue Bottle"), "categoryId": .string("c1"),
            "date": .string("2026-05-01"), "time": .string("08:30"), "skipRules": .bool(true),
        ]))
    }

    func test_duplicateTransaction_throwsFriendlyError() throws {
        let q = try seeded()
        try addCoffee(q)
        XCTAssertThrowsError(try addCoffee(q)) { err in
            guard let e = err as? I18nError else { return XCTFail("expected I18nError, got \(err)") }
            XCTAssertEqual(e.code, "error.duplicate.txn")
            XCTAssertTrue(e.message.contains("duplicate"), e.message)
        }
        // The first transaction is still the only one — the dup never landed.
        try q.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM entries"), 1)
        }
    }

    func test_duplicateBudget_throwsFriendlyError() throws {
        let q = try seeded()
        let mk: () throws -> Void = {
            try Apply.apply(dbQueue: q, action: "createBudget", args: Args([
                "ledgerId": .string("l1"), "name": .string("Groceries"), "amount": .double(300),
                "frequency": .string("monthly"), "startDate": .string("2026-05-01"),
            ]))
        }
        try mk()
        XCTAssertThrowsError(try mk()) { err in
            guard let e = err as? I18nError else { return XCTFail("expected I18nError, got \(err)") }
            XCTAssertEqual(e.code, "error.duplicate.budget")
        }
        try q.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM budgets"), 1)
        }
    }

    // MARK: per-currency precision (mirror of finch #1027 / #1021)

    private func hash(_ amount: Double, _ currency: String) -> String? {
        Entries.dedupHash("2026-06-05", "09:00", "x", [
            Entries.ResolvedLeg(id: "p", accountId: "a", categoryId: nil, amount: amount,
                                currency: currency, amountBase: amount, exchangeRate: 1, memo: nil),
        ])
    }

    /// Each account leg is formatted at its own currency's precision — the same
    /// SHA-256 input as the web's `dedupHash`.
    func test_dedupHash_formatsEachLegAtItsOwnCurrencyPrecision() {
        // Three-decimal currencies keep the third decimal: 1.001 and 1.002 differ.
        XCTAssertNotEqual(hash(-1.001, "KWD"), hash(-1.002, "KWD"))
        XCTAssertEqual(hash(-1.001, "KWD"), hash(-1.001, "KWD"))
        // Two-decimal currencies stay at cents, with the hash input unchanged.
        XCTAssertEqual(hash(-1, "USD"), hash(-1.004, "USD"))
        XCTAssertNotEqual(hash(-1, "USD"), hash(-1.01, "USD"))
        XCTAssertEqual(hash(-1, "USD"),
                       Pack.sha256Hex(Data("2026-06-05|09:00|x|a:-1.00".utf8)))
        // Zero-decimal currencies round to whole units.
        XCTAssertEqual(hash(-100, "JPY"), hash(-100.4, "JPY"))
        XCTAssertNotEqual(hash(-100, "JPY"), hash(-101, "JPY"))
    }

    /// JS `toFixed` rounds the exact binary value, ties away from zero; Swift's
    /// `%.Nf` (printf) rounds ties to even, so the hash must not use printf
    /// directly. Values checked against `bun -e '(x).toFixed(n)'`.
    func test_jsToFixed_matchesJavaScriptOnTiesAndNearTies() {
        // Exact binary ties: away from zero in JS, printf would round to even.
        XCTAssertEqual(Entries.jsToFixed(0.125, 2), "0.13")      // printf: 0.12
        XCTAssertEqual(Entries.jsToFixed(-0.125, 2), "-0.13")    // printf: -0.12
        XCTAssertEqual(Entries.jsToFixed(0.0625, 3), "0.063")    // printf: 0.062
        XCTAssertEqual(Entries.jsToFixed(-0.0625, 3), "-0.063")
        XCTAssertEqual(Entries.jsToFixed(2.5, 0), "3")           // printf: 2
        XCTAssertEqual(Entries.jsToFixed(-2.5, 0), "-3")         // printf: -2
        XCTAssertEqual(Entries.jsToFixed(1000.5, 0), "1001")     // printf: 1000
        // Decimal literals that are not binary ties keep JS's nearest rounding.
        XCTAssertEqual(Entries.jsToFixed(0.0005, 3), "0.001")
        XCTAssertEqual(Entries.jsToFixed(0.0015, 3), "0.002")
        XCTAssertEqual(Entries.jsToFixed(1.2345, 3), "1.234")
        XCTAssertEqual(Entries.jsToFixed(1.005, 2), "1.00")      // below the tie, not 1.01
        XCTAssertEqual(Entries.jsToFixed(2.675, 2), "2.67")      // below the tie, not 2.68
        XCTAssertEqual(Entries.jsToFixed(-1.0005, 3), "-1.000")
        // JS gives "0.00" for -0.0 (sign test is x < 0, false for -0).
        XCTAssertEqual(Entries.jsToFixed(-0.0, 2), "0.00")
    }

    /// The dedup hash uses JS toFixed rounding, so a tie hashes to the same
    /// string the web produces.
    func test_dedupHash_tieRoundsLikeJavaScript() {
        XCTAssertEqual(hash(-0.125, "USD"),
                       Pack.sha256Hex(Data("2026-06-05|09:00|x|a:-0.13".utf8)))
        XCTAssertEqual(hash(-0.125, "USD"), hash(-0.13, "USD"))
        XCTAssertNotEqual(hash(-0.125, "USD"), hash(-0.12, "USD"))
    }

    /// Two same-second, same-account entries of 1.001 and 1.002 KWD both post;
    /// only an exact repeat collides.
    func test_threeDecimalLedger_doesNotTreatSubCentAmountsAsDuplicates() throws {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try Apply.apply(dbQueue: q, action: "createLedger", args: Args([
            "id": .string("lk"), "name": .string("L"), "base": .string("KWD")]))
        try Apply.apply(dbQueue: q, action: "createAccount", args: Args([
            "ledgerId": .string("lk"), "id": .string("a-kwd"), "name": .string("A"),
            "type": .string("cash"), "currency": .string("KWD")]))
        let mk: (Double) throws -> Void = { amount in
            try Apply.apply(dbQueue: q, action: "addTransaction", args: Args([
                "ledgerId": .string("lk"), "accountId": .string("a-kwd"), "amount": .double(-amount),
                "merchant": .string("Dinar"), "date": .string("2026-06-05"),
                "time": .string("09:00"), "skipRules": .bool(true)]))
        }
        try mk(1.001)
        try mk(1.002)
        XCTAssertThrowsError(try mk(1.001)) { err in
            XCTAssertEqual((err as? I18nError)?.code, "error.duplicate.txn")
        }
        try q.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM entries WHERE ledger_id = 'lk'"), 2)
        }
    }
}
