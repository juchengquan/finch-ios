import XCTest
import GRDB
@testable import FinchCore

/// The split and reconcile tolerances follow the currency the amounts are in:
/// half its smallest unit (ISO 4217 minor units), 0.5 for JPY, 0.005 for USD,
/// 0.0005 for BHD (#758). They used to be a flat 0.005 — exact cent equality —
/// which demanded sub-yen exactness in a yen ledger and let a dinar split be off
/// by several fils. Mirrors the web's minor-unit-tolerance.test.ts.
final class MinorUnitToleranceTests: XCTestCase {

    /// One ledger per precision: USD (2), JPY (0), BHD (3), each with two
    /// accounts in its own currency and two categories. `dinar` also holds two
    /// USD cards, for shares that have to be converted.
    private func db() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { db in
            for (id, ccy) in [("usd", "USD"), ("yen", "JPY"), ("dinar", "BHD")] {
                try db.execute(sql: "INSERT INTO ledgers (id,name,base_currency,is_default,created_at,updated_at) VALUES (?,?,?,?,datetime('now'),datetime('now'))",
                               arguments: [id, id, ccy, id == "usd" ? 1 : 0])
                try db.execute(sql: "INSERT INTO categories (id,ledger_id,parent_id,name,kind,sort_order,created_at,updated_at) VALUES (?,?,NULL,'Food','expense',0,datetime('now'),datetime('now'))",
                               arguments: ["\(id)-food", id])
                try db.execute(sql: "INSERT INTO categories (id,ledger_id,parent_id,name,kind,sort_order,created_at,updated_at) VALUES (?,?,NULL,'Fun','expense',1,datetime('now'),datetime('now'))",
                               arguments: ["\(id)-fun", id])
                for n in [1, 2] { try account(db, "\(id)-\(n)", id, ccy) }
            }
            try account(db, "dinar-usd1", "dinar", "USD")
            try account(db, "dinar-usd2", "dinar", "USD")
        }
        return q
    }

    private func account(_ db: Database, _ id: String, _ ledgerId: String, _ currency: String) throws {
        try db.execute(sql: """
            INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at)
            VALUES (?,?,?,'cash',?,0,0,1,1,datetime('now'),datetime('now'))
            """, arguments: [id, ledgerId, id, currency])
    }

    /// A one-category purchase, returning its account posting id (what
    /// setTransactionSplits takes).
    private func purchase(_ q: DatabaseQueue, _ ledgerId: String, _ amount: Double,
                          cleared: Bool = false) throws -> String {
        try Apply.apply(dbQueue: q, action: "addTransaction", args: Args([
            "ledgerId": .string(ledgerId), "accountId": .string("\(ledgerId)-1"), "amount": .double(amount),
            "merchant": .string("Shop"), "categoryId": .string("\(ledgerId)-food"),
            "date": .string("2026-05-01"), "skipRules": .bool(true), "cleared": .bool(cleared)]))
        return try q.read { db in
            try String.fetchOne(db, sql: "SELECT id FROM postings WHERE account_id IS NOT NULL ORDER BY rowid DESC LIMIT 1")!
        }
    }

    private func split(_ q: DatabaseQueue, _ id: String, _ ledgerId: String, _ a: Double, _ b: Double) throws {
        try Apply.apply(dbQueue: q, action: "setTransactionSplits", args: Args([
            "id": .string(id), "splits": .array([
                .object(["categoryId": .string("\(ledgerId)-food"), "amount": .double(a)]),
                .object(["categoryId": .string("\(ledgerId)-fun"), "amount": .double(b)]),
            ])]))
    }

    private func errorOf(_ body: () throws -> Void) -> I18nError? {
        do { try body(); return nil } catch { return (error as? I18nError) ?? I18nError("unexpected", [:], "\(error)") }
    }

    // MARK: setTransactionSplits — two splits, so the tolerance is half a unit × 2

    func test_yen_split_off_by_0_4_is_accepted() throws {
        let q = try db()
        let id = try purchase(q, "yen", -1000)
        XCTAssertNil(errorOf { try split(q, id, "yen", -600, -399.6) })
    }

    func test_yen_split_off_by_1_1_is_refused() throws {
        let q = try db()
        let id = try purchase(q, "yen", -1000)
        XCTAssertEqual(errorOf { try split(q, id, "yen", -600, -398.9) }?.code, "error.split.sumMismatch")
    }

    func test_dinar_split_off_by_two_fils_is_refused() throws {
        let q = try db()
        let id = try purchase(q, "dinar", -10)
        XCTAssertEqual(errorOf { try split(q, id, "dinar", -6.002, -4) }?.code, "error.split.sumMismatch")
    }

    func test_dinar_split_inside_half_a_fils_per_split_is_accepted() throws {
        let q = try db()
        let id = try purchase(q, "dinar", -10)
        XCTAssertNil(errorOf { try split(q, id, "dinar", -6.0008, -4) })
    }

    func test_dollar_split_is_unchanged() throws {
        let q = try db()
        let id = try purchase(q, "usd", -100)
        XCTAssertEqual(errorOf { try split(q, id, "usd", -60, -40.011) }?.code, "error.split.sumMismatch")
        XCTAssertNil(errorOf { try split(q, id, "usd", -60, -40.009) })
    }

    // MARK: addTransaction with `accounts` — N shares + the stated total = N + 1 figures

    private func tender(_ q: DatabaseQueue, _ ledgerId: String, _ amount: Double, _ currency: String,
                        _ shares: [(String, Double)]) throws {
        try Apply.apply(dbQueue: q, action: "addTransaction", args: Args([
            "ledgerId": .string(ledgerId), "amount": .double(amount), "currency": .string(currency),
            "merchant": .string("Split tender"), "categoryId": .string("\(ledgerId)-food"),
            "date": .string("2026-05-01"), "skipRules": .bool(true),
            "accounts": .array(shares.map { .object(["accountId": .string($0.0), "amount": .double($0.1)]) }),
        ]))
    }

    func test_yen_accounts_split_off_by_0_4_is_accepted() throws {
        let q = try db()
        XCTAssertNil(errorOf { try tender(q, "yen", -1000, "JPY", [("yen-1", -600), ("yen-2", -400.4)]) })
    }

    func test_yen_accounts_split_past_tolerance_is_refused_in_whole_yen() throws {
        let q = try db()
        let e = errorOf { try tender(q, "yen", -1000, "JPY", [("yen-1", -600), ("yen-2", -401.6)]) }
        XCTAssertEqual(e?.code, "error.split.accountsMismatch")
        XCTAssertEqual(e?.params, ["total": "-1002", "amount": "-1000"])
    }

    func test_dinar_accounts_split_off_by_two_fils_is_refused_in_three_decimals() throws {
        let q = try db()
        let e = errorOf { try tender(q, "dinar", -10, "BHD", [("dinar-1", -6.002), ("dinar-2", -4)]) }
        XCTAssertEqual(e?.code, "error.split.accountsMismatch")
        XCTAssertEqual(e?.params, ["total": "-10.002", "amount": "-10.000"])
    }

    /// Each converted figure is rounded to the fils (#926), so the shares and the
    /// stated total can disagree by a fils while both are right: $10.00 → 3.774
    /// BHD and $19.01 → 7.174 BHD make 10.948, but $29.01 → 10.947. Each figure
    /// is at most half a fils out, so half a fils per figure accepts it.
    func test_dinar_accounts_split_paid_in_dollars_is_accepted() throws {
        let q = try db()
        try Apply.apply(dbQueue: q, action: "setExchangeRate", args: Args([
            "date": .string("2026-04-01"), "currency": .string("BHD"), "rate": .double(2.65)]))
        XCTAssertNil(errorOf { try tender(q, "dinar", -29.01, "USD", [("dinar-usd1", -10), ("dinar-usd2", -19.01)]) })
    }

    /// Both shares are dinar (not converted); only the stated $29.01 is, and it
    /// converts to 10.947 BHD (#926; it used to round to 10.95, and a converted
    /// figure kept a half-cent allowance, #758's decision 1). Shares of 10.945 are
    /// two fils off, past half a fils × 3, and refused; shares of 10.947 pass.
    func test_dinar_accounts_split_with_a_dollar_total_is_held_to_the_fils() throws {
        let q = try db()
        try Apply.apply(dbQueue: q, action: "setExchangeRate", args: Args([
            "date": .string("2026-04-01"), "currency": .string("BHD"), "rate": .double(2.65)]))
        let e = errorOf { try tender(q, "dinar", -29.01, "USD", [("dinar-1", -3.77), ("dinar-2", -7.175)]) }
        XCTAssertEqual(e?.code, "error.split.accountsMismatch")
        XCTAssertEqual(e?.params, ["total": "-10.945", "amount": "-10.947"])
        XCTAssertNil(errorOf { try tender(q, "dinar", -29.01, "USD", [("dinar-1", -3.772), ("dinar-2", -7.175)]) })
    }

    /// 1.5 off is exactly half a yen × 3, so it is refused; the -998.5 total
    /// prints as -999 on both engines (half away from zero, the engine's rule),
    /// not -998 (round-half-even).
    func test_yen_accounts_split_message_rounds_half_away_from_zero() throws {
        let q = try db()
        let e = errorOf { try tender(q, "yen", -1000, "JPY", [("yen-1", -600), ("yen-2", -398.5)]) }
        XCTAssertEqual(e?.code, "error.split.accountsMismatch")
        XCTAssertEqual(e?.params, ["total": "-999", "amount": "-1000"])
    }

    func test_dollar_accounts_split_is_unchanged() throws {
        let q = try db()
        let e = errorOf { try tender(q, "usd", -100, "USD", [("usd-1", -60), ("usd-2", -30)]) }
        XCTAssertEqual(e?.code, "error.split.accountsMismatch")
        XCTAssertEqual(e?.params, ["total": "-90.00", "amount": "-100.00"])
        XCTAssertNil(errorOf { try tender(q, "usd", -100, "USD", [("usd-1", -60), ("usd-2", -40.01)]) })
    }

    // MARK: reconcileAccount — the adjustment is in the account's currency

    private func adjustments(_ q: DatabaseQueue, _ accountId: String) throws -> Int {
        try q.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM postings p JOIN entries e ON e.id = p.entry_id WHERE p.account_id = ? AND e.kind = 'adjustment'",
                             arguments: [accountId]) ?? 0
        }
    }

    private func reconcile(_ q: DatabaseQueue, _ accountId: String, _ statementBalance: Double) throws {
        try Apply.apply(dbQueue: q, action: "reconcileAccount", args: Args([
            "accountId": .string(accountId), "statementBalance": .double(statementBalance),
            "statementDate": .string("2026-05-31"), "postAdjustment": .bool(true)]))
    }

    func test_yen_reconcile_under_half_a_yen_posts_no_adjustment() throws {
        let q = try db()
        _ = try purchase(q, "yen", -1000.3, cleared: true)
        try reconcile(q, "yen-1", -1000)
        XCTAssertEqual(try adjustments(q, "yen-1"), 0)
    }

    func test_yen_reconcile_of_a_yen_still_posts_one() throws {
        let q = try db()
        _ = try purchase(q, "yen", -1000, cleared: true)
        try reconcile(q, "yen-1", -1001)
        XCTAssertEqual(try adjustments(q, "yen-1"), 1)
    }

    func test_dollar_reconcile_of_a_cent_is_unchanged() throws {
        let q = try db()
        _ = try purchase(q, "usd", -10, cleared: true)
        try reconcile(q, "usd-1", -10.01)
        XCTAssertEqual(try adjustments(q, "usd-1"), 1)
    }

    // MARK: reconcileState — "balanced" agrees with the adjustment threshold

    func test_reconcileState_balanced_follows_the_account_currency() {
        XCTAssertTrue(Selectors.reconcileState(AccountRow(id: "a", balance: -1000.3, currency: "JPY"), [], -1000).balanced)
        XCTAssertFalse(Selectors.reconcileState(AccountRow(id: "a", balance: -1000.3, currency: "USD"), [], -1000).balanced)
        XCTAssertTrue(Selectors.reconcileState(AccountRow(id: "a", balance: -1000.3, currency: "USD"), [], -1000.3).balanced)
    }

    // MARK: Currencies.halfMinorUnit

    func test_halfMinorUnit_is_exactly_0_005_for_two_decimal_codes() {
        XCTAssertEqual(Currencies.halfMinorUnit(for: "JPY"), 0.5)
        XCTAssertEqual(Currencies.halfMinorUnit(for: "USD"), 0.005)
        XCTAssertEqual(Currencies.halfMinorUnit(for: "ZZZ"), 0.005)
        XCTAssertEqual(Currencies.halfMinorUnit(for: "BHD"), 0.0005)
    }
}
