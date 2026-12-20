import XCTest
import GRDB
@testable import FinchCore

/// Every amount is stored to its own currency's precision (#926): ISO 4217 minor
/// units, 0 for JPY, 2 for USD, 3 for BHD. It used to be 2 decimals whatever the
/// currency, so a 1.234-dinar purchase was saved as 1.23 and a converted amount
/// in a yen ledger kept two decimals of yen. Dollars are exactly as before.
/// Mirrors the web's minor-unit-storage.test.ts.
final class MinorUnitStorageTests: XCTestCase {

    /// One ledger per precision: USD (2), JPY (0), BHD (3), each with two accounts
    /// in its own currency and two categories. The yen ledger also holds a dollar
    /// card and the dollar ledger a dinar one, for amounts that are converted.
    /// Rates (USD per unit): JPY 0.0067, BHD 2.65.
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
            try account(db, "yen-usd", "yen", "USD")
            try account(db, "usd-bhd", "usd", "BHD")
        }
        try apply(q, "setExchangeRate", ["date": .string("2026-04-01"), "currency": .string("JPY"), "rate": .double(0.0067)])
        try apply(q, "setExchangeRate", ["date": .string("2026-04-01"), "currency": .string("BHD"), "rate": .double(2.65)])
        return q
    }

    private func account(_ db: Database, _ id: String, _ ledgerId: String, _ currency: String) throws {
        try db.execute(sql: """
            INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at)
            VALUES (?,?,?,'cash',?,0,0,1,1,datetime('now'),datetime('now'))
            """, arguments: [id, ledgerId, id, currency])
    }

    private func apply(_ q: DatabaseQueue, _ action: String, _ args: [String: JSONValue]) throws {
        try Apply.apply(dbQueue: q, action: action, args: Args(args))
    }

    /// A one-category purchase on `accountId`, returning its entry id.
    @discardableResult
    private func purchase(_ q: DatabaseQueue, _ ledgerId: String, _ accountId: String, _ amount: Double,
                          merchant: String = "Shop", cleared: Bool = false) throws -> String {
        try apply(q, "addTransaction", [
            "ledgerId": .string(ledgerId), "accountId": .string(accountId), "amount": .double(amount),
            "merchant": .string(merchant), "categoryId": .string("\(ledgerId)-food"),
            "date": .string("2026-05-01"), "skipRules": .bool(true), "cleared": .bool(cleared)])
        return try q.read { db in
            try String.fetchOne(db, sql: "SELECT entry_id FROM postings WHERE account_id IS NOT NULL ORDER BY rowid DESC LIMIT 1")!
        }
    }

    private struct Leg: Equatable { let amount: Double; let amountBase: Double }

    /// An entry's postings, account leg first.
    private func legs(_ q: DatabaseQueue, _ entryId: String) throws -> [Leg] {
        try q.read { db in
            try Row.fetchAll(db, sql: """
                SELECT amount, amount_base FROM postings WHERE entry_id = ?
                 ORDER BY (account_id IS NULL), sort_order
                """, arguments: [entryId]).map { Leg(amount: $0["amount"], amountBase: $0["amount_base"]) }
        }
    }

    private func balance(_ q: DatabaseQueue, _ accountId: String) throws -> Double {
        try q.read { try Double.fetchOne($0, sql: "SELECT current_balance FROM accounts WHERE id = ?", arguments: [accountId])! }
    }

    private func adjustmentAmount(_ q: DatabaseQueue, _ accountId: String) throws -> Double? {
        try q.read { try Double.fetchOne($0, sql: """
            SELECT p.amount FROM postings p JOIN entries e ON e.id = p.entry_id
             WHERE e.kind = 'adjustment' AND p.account_id = ?
            """, arguments: [accountId]) }
    }

    // MARK: the acceptance cases

    func test_a_1_234_dinar_purchase_is_stored_and_read_back_as_1_234() throws {
        let q = try db()
        let id = try purchase(q, "dinar", "dinar-1", -1.234)
        let l = try legs(q, id)
        XCTAssertEqual(l[0], Leg(amount: -1.234, amountBase: -1.234))
        XCTAssertEqual(l[1].amountBase, 1.234)
        let tx = try XCTUnwrap(try Projection.run(dbQueue: q, ledgerId: "dinar").first)
        XCTAssertEqual(tx.amount, -1.234)
        XCTAssertEqual(tx.nativeAmount, -1.234)
        XCTAssertEqual(try Projection.accounts(dbQueue: q, ledgerId: "dinar").first { $0.id == "dinar-1" }?.balance, -1.234)
    }

    /// $10.01 at 149.2537 yen to the dollar is ¥1,494.0298: ¥1,494, not ¥1,494.03.
    func test_a_dollar_purchase_in_a_yen_ledger_is_stored_as_whole_yen() throws {
        let q = try db()
        let l = try legs(q, try purchase(q, "yen", "yen-usd", -10.01))
        XCTAssertEqual(l[0], Leg(amount: -10.01, amountBase: -1494))
        XCTAssertEqual(l[1].amountBase, 1494)
    }

    func test_dollars_are_unchanged() throws {
        let q = try db()
        // A half cent rounds away from zero, as before.
        XCTAssertEqual(try legs(q, try purchase(q, "usd", "usd-1", -10.125))[0], Leg(amount: -10.13, amountBase: -10.13))
        // 1.234 BHD × 2.65 = $3.2701 → $3.27; the dinar card itself keeps its fils.
        let l = try legs(q, try purchase(q, "usd", "usd-bhd", -1.234))
        XCTAssertEqual(l[0], Leg(amount: -1.234, amountBase: -3.27))
        XCTAssertEqual(l[1].amountBase, 3.27)
    }

    /// The helper is `r2` to the bit for every two-decimal code.
    func test_roundToMinorUnits_is_r2_for_two_decimal_codes() {
        for i in -20_000...20_000 {
            let n = Double(i) * 0.000_731 - 0.5
            for code in ["USD", "EUR", "SGD", "ZZZ"] {
                XCTAssertEqual(Currencies.roundToMinorUnits(n, for: code).bitPattern, Entries.r2(n).bitPattern, "\(n) \(code)")
            }
        }
        XCTAssertEqual(Currencies.roundToMinorUnits(-1234.5, for: "JPY"), -1235)
        XCTAssertEqual(Currencies.roundToMinorUnits(1.2346, for: "BHD"), 1.235)
    }

    /// A sum of two-decimal amounts rounds exactly as `r2` did.
    func test_roundSum_is_r2_for_sums_of_cents() {
        var sum = 0.0
        for i in 0..<5_000 {
            sum += Double((i * 7919) % 100_001 - 50_000) / 100
            XCTAssertEqual(Currencies.roundSum(sum).bitPattern, Entries.r2(sum).bitPattern, "\(sum)")
        }
        XCTAssertEqual(Currencies.finestMinorUnits, 3)
    }

    // MARK: the rest of the write paths

    func test_a_yen_amount_typed_with_a_fraction_is_stored_as_whole_yen() throws {
        let q = try db()
        let l = try legs(q, try purchase(q, "yen", "yen-1", -1000.4))
        XCTAssertEqual(l[0], Leg(amount: -1000, amountBase: -1000))
        XCTAssertEqual(l[1].amountBase, 1000)
        XCTAssertEqual(try balance(q, "yen-1"), -1000)
    }

    /// The DDL writes the CASE out (a trigger cannot call a function); this pins
    /// it to the minor-units table.
    func test_the_balance_trigger_rounds_to_the_digits_the_audit_uses() {
        XCTAssertTrue(Schema.ddl.contains("ROUND(current_balance + NEW.amount, \(Currencies.balanceDigitsSQL("currency")))"))
    }

    /// A running total rounded to the cent at each purchase drifted: -1.23, -2.46, -3.69.
    func test_a_dinar_account_balance_keeps_its_fils_across_several_purchases() throws {
        let q = try db()
        for i in 0..<3 { try purchase(q, "dinar", "dinar-1", -1.234, merchant: "Shop \(i)") }
        XCTAssertEqual(try balance(q, "dinar-1"), -3.702)
    }

    /// Written straight into the database, with no app code after it: the
    /// trigger is the only thing that moves the cached balance, as it is for an
    /// import or any future writer (#935).
    func test_the_balance_trigger_alone_keeps_a_dinar_account_to_the_fils() throws {
        let q = try db()
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO entries (id,ledger_id,date,kind,status,created_at,updated_at)
                VALUES ('e-trig','dinar','2026-05-01','expense','confirmed',datetime('now'),datetime('now'))
                """)
            try db.execute(sql: """
                INSERT INTO postings (id,entry_id,account_id,amount,currency,amount_base,exchange_rate)
                VALUES ('p-trig','e-trig','dinar-1',-1.234,'BHD',-1.234,1)
                """)
        }
        XCTAssertEqual(try balance(q, "dinar-1"), -1.234)
    }

    func test_a_dinar_opening_balance_keeps_its_fils() throws {
        let q = try db()
        try q.write { db in
            _ = try Entries.postOpening(db, ledgerId: "dinar", accountId: "dinar-2", amount: 12.345, date: "2026-01-01")
        }
        XCTAssertEqual(try balance(q, "dinar-2"), 12.345)
    }

    func test_a_dinar_balance_adjustment_keeps_its_fils() throws {
        let q = try db()
        try purchase(q, "dinar", "dinar-1", -1.234)
        try apply(q, "adjustAccountBalance", ["accountId": .string("dinar-1"), "targetBalance": .double(-5.555),
                                              "date": .string("2026-05-02")])
        XCTAssertEqual(try adjustmentAmount(q, "dinar-1"), -4.321)
        XCTAssertEqual(try balance(q, "dinar-1"), -5.555)
    }

    func test_a_dinar_reconcile_posts_a_one_fils_adjustment() throws {
        let q = try db()
        try purchase(q, "dinar", "dinar-1", -1.234, cleared: true)
        try apply(q, "reconcileAccount", ["accountId": .string("dinar-1"), "statementBalance": .double(-1.235),
                                          "statementDate": .string("2026-05-31"), "postAdjustment": .bool(true)])
        XCTAssertEqual(try adjustmentAmount(q, "dinar-1"), -0.001)
        XCTAssertEqual(try balance(q, "dinar-1"), -1.235)
    }

    private func split(_ q: DatabaseQueue, _ entryId: String, _ a: Double, _ b: Double) throws {
        try apply(q, "setTransactionSplits", ["id": .string(entryId), "splits": .array([
            .object(["categoryId": .string("dinar-food"), "amount": .double(a)]),
            .object(["categoryId": .string("dinar-fun"), "amount": .double(b)]),
        ])])
    }

    func test_a_dinar_split_keeps_its_fils() throws {
        let q = try db()
        let id = try purchase(q, "dinar", "dinar-1", -1.234)
        try split(q, id, -0.611, -0.623)
        XCTAssertEqual(try legs(q, id).dropFirst().map(\.amountBase), [0.611, 0.623])
    }

    func test_a_dinar_split_rescaled_by_a_new_amount_keeps_its_fils() throws {
        let q = try db()
        let id = try purchase(q, "dinar", "dinar-1", -1.234)
        try split(q, id, -0.617, -0.617)
        try apply(q, "updateTransaction", ["id": .string(id), "patch": .object(["amount": .double(-2.469)])])
        let l = try legs(q, id)
        XCTAssertEqual(l[0].amount, -2.469)
        // 0.617 / 1.234 of 2.469 is 1.2345 each: one takes 1.235 and the other the rest.
        XCTAssertEqual(l.dropFirst().map(\.amountBase).sorted(), [1.234, 1.235])
    }

    private func transferId(_ q: DatabaseQueue) throws -> String {
        try q.read { try String.fetchOne($0, sql: "SELECT id FROM entries WHERE kind = 'transfer'")! }
    }

    func test_a_dinar_transfer_rescaled_from_one_side_keeps_its_fils_and_needs_no_fx_leg() throws {
        let q = try db()
        try apply(q, "createTransfer", ["fromAccountId": .string("dinar-1"), "toAccountId": .string("dinar-2"),
                                        "fromAmount": .double(1.234), "date": .string("2026-05-01")])
        let id = try transferId(q)
        try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["fromAmount": .double(2.468)])])
        XCTAssertEqual(try legs(q, id), [Leg(amount: -2.468, amountBase: -2.468), Leg(amount: 2.468, amountBase: 2.468)])
        XCTAssertEqual(try balance(q, "dinar-2"), 2.468)
    }

    /// $10.00 → 10 / 2.65 = 3.77358… BHD: 3.774, not 3.77.
    func test_a_transfer_into_a_dinar_ledger_converts_to_fils() throws {
        let q = try db()
        try q.write { try account($0, "dinar-usd", "dinar", "USD") }
        try apply(q, "createTransfer", ["fromAccountId": .string("dinar-usd"), "toAccountId": .string("dinar-1"),
                                        "fromAmount": .double(10), "date": .string("2026-05-01")])
        XCTAssertEqual(try legs(q, try transferId(q)), [Leg(amount: -10, amountBase: -3.774), Leg(amount: 3.774, amountBase: 3.774)])
    }

    /// The grid save (native-only): a dinar cell keeps its fils, a dollar cell
    /// in the yen ledger is whole yen.
    func test_the_grid_save_stores_each_currency_to_its_own_precision() throws {
        let q = try db()
        try apply(q, "saveTransaction", [
            "ledgerId": .string("dinar"), "merchant": .string("Grid"), "date": .string("2026-05-01"), "skipRules": .bool(true),
            "cells": .array([.object(["accountId": .string("dinar-1"), "categoryId": .string("dinar-food"), "amount": .double(-1.234)])])])
        let dinarId = try q.read { try String.fetchOne($0, sql: "SELECT entry_id FROM postings WHERE account_id = 'dinar-1'")! }
        let dinar = try legs(q, dinarId)
        XCTAssertEqual(dinar[0], Leg(amount: -1.234, amountBase: -1.234))
        XCTAssertEqual(dinar[1].amountBase, 1.234)
        XCTAssertEqual(try balance(q, "dinar-1"), -1.234)
        try apply(q, "saveTransaction", [
            "ledgerId": .string("yen"), "merchant": .string("Grid"), "date": .string("2026-05-01"), "skipRules": .bool(true),
            "currency": .string("USD"),
            "cells": .array([.object(["accountId": .string("yen-usd"), "categoryId": .string("yen-food"), "amount": .double(-10.01)])])])
        let yen = try q.read { try Row.fetchOne($0, sql: "SELECT amount, amount_base FROM postings WHERE account_id = 'yen-usd'")! }
        XCTAssertEqual(yen["amount"] as Double, -10.01)
        XCTAssertEqual(yen["amount_base"] as Double, -1494)
    }

    private func grid(_ q: DatabaseQueue, id: String? = nil, ledgerId: String, accountId: String, amount: Double) throws {
        var args: [String: JSONValue] = [
            "ledgerId": .string(ledgerId), "merchant": .string("Grid"), "date": .string("2026-05-01"), "skipRules": .bool(true),
            "cells": .array([.object(["accountId": .string(accountId), "categoryId": .string("\(ledgerId)-food"),
                                      "amount": .double(amount)])])]
        if let id { args["id"] = .string(id) }
        try apply(q, "saveTransaction", args)
    }

    /// A grid payment counts once it is not zero in its card's currency: four
    /// fils is a payment, four tenths of a yen is not.
    func test_the_grid_save_judges_a_zero_payment_in_the_cards_currency() throws {
        let q = try db()
        XCTAssertNoThrow(try grid(q, ledgerId: "dinar", accountId: "dinar-1", amount: -0.004))
        XCTAssertThrowsError(try grid(q, ledgerId: "yen", accountId: "yen-1", amount: -0.4)) {
            XCTAssertEqual(($0 as? I18nError)?.code, "error.split.zeroShare")
        }
    }

    /// The reconcile mark drops when the amount changes, even by one fils.
    func test_the_grid_save_drops_the_cleared_mark_on_a_one_fils_change() throws {
        let q = try db()
        try grid(q, ledgerId: "dinar", accountId: "dinar-1", amount: -1.234)
        let (entryId, posting) = try q.read { db -> (String, String) in
            let r = try Row.fetchOne(db, sql: "SELECT entry_id, id FROM postings WHERE account_id = 'dinar-1'")!
            return (r["entry_id"], r["id"])
        }
        try apply(q, "setCleared", ["id": .string(posting), "cleared": .bool(true)])
        try grid(q, id: entryId, ledgerId: "dinar", accountId: "dinar-1", amount: -1.235)
        let cleared = try q.read { try String.fetchOne($0, sql: "SELECT cleared_at FROM postings WHERE account_id = 'dinar-1'") }
        XCTAssertNil(cleared)
    }

    /// Setting a dinar account's opening balance to four fils posts it.
    func test_a_four_fils_opening_balance_is_posted() throws {
        let q = try db()
        try apply(q, "setOpeningBalance", ["id": .string("dinar-2"), "amount": .double(0.004), "date": .string("2026-01-01")])
        XCTAssertEqual(try balance(q, "dinar-2"), 0.004)
    }

    /// The fx residue leg of an entry, if any, and Σ amount_base (balanced = 0).
    private func residue(_ q: DatabaseQueue, _ entryId: String) throws -> (fx: Double?, sum: Double) {
        try q.read { db in
            let fx = try Double.fetchOne(db, sql: """
                SELECT p.amount_base FROM postings p JOIN categories c ON c.id = p.category_id
                 WHERE p.entry_id = ? AND c.system = 'fx'
                """, arguments: [entryId])
            let sum = try Double.fetchOne(db, sql: "SELECT SUM(amount_base) FROM postings WHERE entry_id = ?", arguments: [entryId]) ?? 0
            return (fx, sum)
        }
    }

    /// $10.00 → 3.774 BHD out; €9.21 × 1.087 / 2.65 = 3.778 BHD in: 4 fils of fx.
    func test_a_dinar_ledger_keeps_a_one_fils_fx_residue_as_its_own_leg() throws {
        let q = try db()
        try q.write { db in
            try account(db, "dinar-usd", "dinar", "USD")
            try account(db, "dinar-eur", "dinar", "EUR")
        }
        try apply(q, "setExchangeRate", ["date": .string("2026-04-01"), "currency": .string("EUR"), "rate": .double(1.087)])
        try apply(q, "createTransfer", ["fromAccountId": .string("dinar-usd"), "toAccountId": .string("dinar-eur"),
                                        "fromAmount": .double(10), "toAmount": .double(9.21), "date": .string("2026-05-01")])
        let r = try residue(q, try transferId(q))
        XCTAssertEqual(r.fx, -0.004)
        XCTAssertEqual(r.sum, 0, accuracy: 1e-9)
    }

    /// KRW has no rate (and no fallback): the won side is worth what $10.00 is, 3.774 BHD.
    func test_a_transfer_leg_with_no_rate_is_valued_from_its_partner_to_the_fils() throws {
        let q = try db()
        try q.write { db in
            try account(db, "dinar-usd", "dinar", "USD")
            try account(db, "dinar-krw", "dinar", "KRW")
        }
        try apply(q, "createTransfer", ["fromAccountId": .string("dinar-usd"), "toAccountId": .string("dinar-krw"),
                                        "fromAmount": .double(10), "toAmount": .double(13700), "date": .string("2026-05-01")])
        let id = try transferId(q)
        XCTAssertEqual(try legs(q, id).map(\.amountBase), [-3.774, 3.774])
        XCTAssertNil(try residue(q, id).fx)
    }

    func test_a_rule_that_splits_a_dinar_purchase_keeps_each_share_to_the_fils() throws {
        let q = try db()
        try apply(q, "createRule", [
            "id": .string("r1"), "ledgerId": .string("dinar"),
            "condition": .object(["field": .string("merchant"), "op": .string("contains"), "value": .string("souq")]),
            "actions": .array([.object(["type": .string("split"), "splits": .array([
                .object(["fraction": .double(0.5), "categoryId": .string("dinar-food")]),
                .object(["fraction": .double(0.5), "categoryId": .string("dinar-fun")]),
            ])])])])
        try apply(q, "addTransaction", ["ledgerId": .string("dinar"), "accountId": .string("dinar-1"), "amount": .double(-1.235),
                                        "merchant": .string("Souq"), "categoryId": .string("dinar-food"), "date": .string("2026-05-01")])
        let id = try q.read { try String.fetchOne($0, sql: "SELECT entry_id FROM postings WHERE account_id IS NOT NULL ORDER BY rowid DESC LIMIT 1")! }
        XCTAssertEqual(try legs(q, id).dropFirst().map(\.amountBase).sorted(), [0.617, 0.618])
    }

    /// $10.00 at 2.60 is 3.846 BHD (it was 3.774 at 2.65); the category leg follows exactly.
    func test_moving_a_converted_dinar_purchase_to_a_new_date_revalues_it_to_the_fils() throws {
        let q = try db()
        try q.write { try account($0, "dinar-usd", "dinar", "USD") }
        let id = try purchase(q, "dinar", "dinar-usd", -10)
        try apply(q, "setExchangeRate", ["date": .string("2026-05-10"), "currency": .string("BHD"), "rate": .double(2.6)])
        let posting = try q.read { try String.fetchOne($0, sql: "SELECT id FROM postings WHERE entry_id = ? AND account_id IS NOT NULL", arguments: [id])! }
        try apply(q, "updateTransaction", ["id": .string(posting), "patch": .object(["date": .string("2026-05-15")])])
        XCTAssertEqual(try legs(q, id).map(\.amountBase), [-3.846, 3.846])
        XCTAssertNil(try residue(q, id).fx)
    }

    /// $10.01 / 2.65 = 3.7774 BHD: 3.777 on both legs, so no fx leg.
    func test_changing_a_dollar_ledger_to_a_dinar_base_converts_its_figures_to_the_fils() throws {
        let q = try db()
        try purchase(q, "usd", "usd-1", -10.01)
        try apply(q, "changeLedgerBase", ["ledgerId": .string("usd"), "newBase": .string("BHD")])
        let id = try q.read { try String.fetchOne($0, sql: "SELECT entry_id FROM postings WHERE account_id = 'usd-1'")! }
        XCTAssertEqual(try legs(q, id).map(\.amountBase), [-3.777, 3.777])
        XCTAssertNil(try residue(q, id).fx)
    }

    /// A transfer between ledgers (native-only): each half in its own account's
    /// currency, to its own precision, on create and on an edit of one side.
    func test_an_interledger_transfer_keeps_each_halfs_own_precision() throws {
        let q = try db()
        try apply(q, "createInterledgerTransfer", ["fromAccountId": .string("dinar-1"), "toAccountId": .string("usd-1"),
                                                   "fromAmount": .double(1.234), "toAmount": .double(3.27),
                                                   "date": .string("2026-05-01")])
        XCTAssertEqual(try balance(q, "dinar-1"), -1.234)
        let id = try q.read { try String.fetchOne($0, sql: "SELECT id FROM entries WHERE ledger_id = 'dinar' AND kind = 'interledger'")! }
        try apply(q, "updateInterledgerTransfer", ["id": .string(id), "fromAmount": .double(2.468)])
        // The received side follows the pair's own rate: 2.468 × 3.27 / 1.234 = $6.54.
        XCTAssertEqual(try balance(q, "dinar-1"), -2.468)
        XCTAssertEqual(try balance(q, "usd-1"), 6.54)
    }

    // MARK: the audit agrees with a balance kept to the fils

    /// -0.125 and -15.955 are exact in fils; rounded to cents they are a cent off
    /// (-0.13, -15.96), which the balance-drift check used to report.
    func test_the_audit_finds_nothing_wrong_with_dinar_balances_ending_in_a_half_cent() throws {
        let q = try db()
        try purchase(q, "dinar", "dinar-1", -0.125)
        try purchase(q, "dinar", "dinar-2", -15.955)
        XCTAssertEqual(try balance(q, "dinar-1"), -0.125)
        XCTAssertEqual(try balance(q, "dinar-2"), -15.955)
        XCTAssertEqual(try Audit.run(on: q).map(\.detail), [])
        XCTAssertEqual(try Audit.run(on: q, ledgerId: "dinar").map(\.detail), [])
    }

    func test_the_audit_still_reports_a_dinar_balance_one_fils_off() throws {
        let q = try db()
        try purchase(q, "dinar", "dinar-1", -0.125)
        try q.write { try $0.execute(sql: "UPDATE accounts SET current_balance = -0.126 WHERE id = 'dinar-1'") }
        XCTAssertEqual(try Audit.run(on: q, ledgerId: "dinar").map(\.detail), ["account dinar-1: cached -0.126 vs derived -0.125"])
    }

    /// Recovering a ledger an older finch opened re-derives every cached balance;
    /// a dinar one keeps its fils.
    func test_the_rederive_keeps_a_dinar_balance_to_the_fils() throws {
        let q = try db()
        try purchase(q, "dinar", "dinar-1", -0.125)
        try q.write { try $0.execute(sql: "UPDATE accounts SET current_balance = 0 WHERE id = 'dinar-1'") }
        try q.writeWithoutTransaction { try ContractDump.rederive($0, now: "2026-06-01T00:00:00Z") }
        XCTAssertEqual(try balance(q, "dinar-1"), -0.125)
        XCTAssertEqual(try Audit.run(on: q).map(\.detail), [])
    }

    // MARK: what the screens read — selectors over dinar figures keep the fils

    func test_reconcileState_a_dinar_account_one_fils_off_is_not_balanced_and_says_so_in_fils() {
        let s = Selectors.reconcileState(AccountRow(id: "a", balance: -1.234, currency: "BHD"), [], -1.235)
        XCTAssertEqual(s.clearedBalance, -1.234)
        XCTAssertEqual(s.difference, -0.001)
        XCTAssertFalse(s.balanced)
    }

    func test_monthlySpending_two_1_234_dinar_purchases_make_2_468() {
        let tx = { (id: String) in Tx(id: id, merchant: "m", category: "food", amount: -1.234, account: "a",
                                     date: "2026-05-01", pending: false, ledgerId: "dinar") }
        XCTAssertEqual(Selectors.monthlySpending([tx("1"), tx("2")], "dinar", "2026-05", 1).first?.v, 2.468)
    }

    func test_accountForecast_and_investmentAccountTotal_keep_a_dinar_balance_to_the_fils() {
        let a = AccountRow(id: "a", balance: -1.234, ledgerId: "dinar", currency: "BHD")
        let f = Selectors.accountForecast(a, [], "2026-06-01", 3)
        XCTAssertEqual([f.startingBalance, f.endingBalance, f.trough.balance], [-1.234, -1.234, -1.234])
        XCTAssertEqual(Selectors.investmentAccountTotal(AccountRow(id: "a", balance: -1.234, currency: "BHD", type: "investment"), []), -1.234)
    }
}
