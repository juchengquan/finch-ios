import XCTest
import GRDB
@testable import FinchCore

/// A carried rebuild must keep a legacy off-precision transfer's base figures
/// consistent with its amounts (#944).
///
/// A pre-#926 yen transfer can be stored at the cent: −1000.49 / +1000.50, with
/// the cent as an fx leg. A rebuild that carries the amounts through (a date edit,
/// a base change, a note edit on iOS) used to round each leg's base figure to the
/// yen while keeping its amount at the cent, so I9 (`amount == amount_base` in the
/// base currency) failed and the audit reported `base-identity`. Changing a
/// ledger's base away and back then failed with `error.ledger.recomputeFailed`.
///
/// The fix: a carried leg whose currency IS the ledger base keeps `amount_base`
/// equal to its amount (rate 1), and a carried rebuild books the exact residue
/// (the seal trigger rounds to 2 decimals and would refuse a 0.01 yen leftover).
/// Mirrors the web's carried-transfer-base.test.ts.
final class CarriedTransferBaseTests: XCTestCase {

    private struct StoredLeg: Equatable {
        let account: String
        let amount: Double
        let base: Double
        let currency: String
    }

    private func account(_ db: Database, _ id: String, _ ledgerId: String, _ currency: String) throws {
        try db.execute(sql: """
            INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at)
            VALUES (?,?,?,'cash',?,0,0,1,1,datetime('now'),datetime('now'))
            """, arguments: [id, ledgerId, id, currency])
    }

    /// A dollar and a yen ledger, two accounts each in its own currency, plus a
    /// foreign-currency account in the yen ledger.
    private func db() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { db in
            for (id, ccy) in [("usd", "USD"), ("jpy", "JPY")] {
                try db.execute(sql: "INSERT INTO ledgers (id,name,base_currency,is_default,created_at,updated_at) VALUES (?,?,?,?,datetime('now'),datetime('now'))",
                               arguments: [id, id, ccy, id == "usd" ? 1 : 0])
                for n in [1, 2] { try account(db, "\(id)-\(n)", id, ccy) }
            }
            // A foreign-currency account in the yen ledger, with no rate on or before
            // the transfer's date (a later row stops the static fallback from applying).
            try account(db, "jpy-eur", "jpy", "EUR")
        }
        return q
    }

    private func apply(_ q: DatabaseQueue, _ action: String, _ args: [String: JSONValue]) throws {
        try Apply.apply(dbQueue: q, action: action, args: Args(args))
    }

    private func lastTransfer(_ q: DatabaseQueue) throws -> (id: String, legs: [StoredLeg]) {
        try q.read { db in
            let id = try String.fetchOne(db, sql: "SELECT id FROM entries WHERE kind = 'transfer' ORDER BY rowid DESC LIMIT 1")!
            let rows = try Row.fetchAll(db, sql: "SELECT account_id, amount, amount_base, currency FROM postings WHERE entry_id = ? ORDER BY sort_order",
                                        arguments: [id])
            return (id, rows.map {
                StoredLeg(account: ($0["account_id"] as String?) ?? "category",
                          amount: $0["amount"] as Double, base: $0["amount_base"] as Double,
                          currency: $0["currency"] as String)
            })
        }
    }

    private func legs(_ q: DatabaseQueue, _ entryId: String) throws -> [StoredLeg] {
        try q.read { db in
            try Row.fetchAll(db, sql: "SELECT account_id, amount, amount_base, currency FROM postings WHERE entry_id = ? ORDER BY sort_order",
                             arguments: [entryId]).map {
                StoredLeg(account: ($0["account_id"] as String?) ?? "category",
                          amount: $0["amount"] as Double, base: $0["amount_base"] as Double,
                          currency: $0["currency"] as String)
            }
        }
    }

    private func auditCodes(_ q: DatabaseQueue) throws -> [String] {
        try Audit.run(on: q).map(\.code.rawValue)
    }

    private func transfer(_ q: DatabaseQueue, _ ledger: String, _ fromAmount: Double) throws {
        try apply(q, "createTransfer", [
            "fromAccountId": .string("\(ledger)-1"), "toAccountId": .string("\(ledger)-2"),
            "fromAmount": .double(fromAmount), "date": .string("2026-05-01")])
    }

    /// A yen transfer stored the way the older code could save it: the two account
    /// legs a cent apart, kept to the cent whatever the currency, with the cent
    /// booked as an fx leg. The yen has no minor unit, so no write path saves this
    /// now — it is built by rewriting a posted transfer's legs.
    @discardableResult
    private func storedYenApart(_ q: DatabaseQueue, _ out: Double, _ into: Double) throws -> String {
        try transfer(q, "jpy", out)
        let id = try lastTransfer(q).id
        try q.write { db in
            let sys = try Entries.ensureSystemCategories(db, "jpy")
            try db.execute(sql: "UPDATE entries SET sealed = 0 WHERE id = ?", arguments: [id])
            try db.execute(sql: "UPDATE postings SET amount = ?, amount_base = ? WHERE entry_id = ? AND account_id IS NOT NULL AND amount > 0",
                           arguments: [into, into, id])
            try db.execute(sql: "UPDATE postings SET amount = ?, amount_base = ? WHERE entry_id = ? AND account_id IS NOT NULL AND amount < 0",
                           arguments: [-out, -out, id])
            let fx = out - into
            try db.execute(sql: """
                INSERT INTO postings (id,entry_id,account_id,category_id,amount,currency,amount_base,exchange_rate,sort_order)
                VALUES (?,?,NULL,?,?,?,?,1,2)
                """, arguments: ["\(id)-fx", id, sys.fx, fx, "JPY", fx])
            try db.execute(sql: "UPDATE entries SET sealed = 1 WHERE id = ?", arguments: [id])
            for a in ["jpy-1", "jpy-2"] { try Entries.recomputeAccountFromPostings(db, a) }
        }
        return id
    }

    func test_a_legacy_yen_transfer_survives_a_date_edit_with_a_clean_audit() throws {
        let q = try db()
        let id = try storedYenApart(q, 1000.49, 1000.5)
        try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["date": .string("2026-05-02")])])

        // The amounts are untouched, each base figure equals its amount, and the cent
        // rides as an fx leg (sub-minor in yen, but it is what keeps the entry exact).
        let stored = try lastTransfer(q).legs
        XCTAssertEqual(stored, [
            StoredLeg(account: "jpy-1", amount: -1000.49, base: -1000.49, currency: "JPY"),
            StoredLeg(account: "jpy-2", amount: 1000.5, base: 1000.5, currency: "JPY"),
            StoredLeg(account: "category", amount: -0.01, base: -0.01, currency: "JPY"),
        ])
        XCTAssertEqual(try auditCodes(q), [])
    }

    func test_a_legacy_yen_transfer_survives_a_base_change_away_and_back() throws {
        let q = try db()
        try apply(q, "setExchangeRate", ["date": .string("2026-04-01"), "currency": .string("EUR"), "rate": .double(1.087)])
        let id = try storedYenApart(q, 1000.49, 1000.5)

        try apply(q, "changeLedgerBase", ["ledgerId": .string("jpy"), "newBase": .string("EUR")])
        XCTAssertEqual(try auditCodes(q), [])

        try apply(q, "changeLedgerBase", ["ledgerId": .string("jpy"), "newBase": .string("JPY")])
        let base = try q.read { try String.fetchOne($0, sql: "SELECT base_currency FROM ledgers WHERE id = ?", arguments: ["jpy"]) }
        XCTAssertEqual(base, "JPY")
        let stored = try legs(q, id)
        XCTAssertEqual(stored.map(\.currency), ["JPY", "JPY", "JPY"])
        XCTAssertEqual(stored.map(\.amount), [-1000.49, 1000.5, -0.01])
        XCTAssertEqual(stored.map(\.base), [-1000.49, 1000.5, -0.01])
        XCTAssertEqual(try auditCodes(q), [])
    }

    func test_a_note_only_edit_leaves_the_legacy_yen_transfer_untouched_and_the_audit_clean() throws {
        let q = try db()
        let id = try storedYenApart(q, 1000.49, 1000.5)
        try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["note": .string("rent deposit")])])
        // A header-only patch without a date supplies no legs (mirrors the web),
        // so the stored rows — including the original cent fx leg, with its float
        // dust — are unchanged.
        let stored = try lastTransfer(q).legs
        XCTAssertEqual(stored.count, 3)
        XCTAssertEqual(stored[0], StoredLeg(account: "jpy-1", amount: -1000.49, base: -1000.49, currency: "JPY"))
        XCTAssertEqual(stored[1], StoredLeg(account: "jpy-2", amount: 1000.5, base: 1000.5, currency: "JPY"))
        XCTAssertEqual(stored[2].account, "category")
        XCTAssertEqual(stored[2].currency, "JPY")
        XCTAssertEqual(stored[2].amount, -0.01, accuracy: 1e-9)
        XCTAssertEqual(stored[2].base, -0.01, accuracy: 1e-9)
        let note = try q.read { try String.fetchOne($0, sql: "SELECT notes FROM entries WHERE id = ?", arguments: [id]) }
        XCTAssertEqual(note, "rent deposit")
        XCTAssertEqual(try auditCodes(q), [])
    }

    /// A legacy yen-ledger transfer with a USD side: USD −10.00 at base −1562.53,
    /// yen +1562.53. The sheet shows the USD "10.00" and the yen "1563". A note-only
    /// save keeps both, base figures included, and invents no fx leg (#7).
    ///
    /// Written to the unsealed row, as `storedYenApart` is: `postEntry` rounds every
    /// figure to its currency, which would leave nothing legacy to test.
    func test_a_legacy_yen_ledger_transfer_with_a_dollar_side_survives_a_note_edit_from_the_sheet() throws {
        let q = try db()
        try q.write { db in try account(db, "jpy-usd", "jpy", "USD") }
        let id = try q.write { db in
            try Entries.postEntry(db, Entries.NewEntry(
                ledgerId: "jpy", date: "2026-05-01", description: "Transfer", kind: .transfer,
                legs: [.account(Entries.AccountLeg(accountId: "jpy-usd", amount: -10, amountBase: -1562.53, exchangeRate: 156.253)),
                       .account(Entries.AccountLeg(accountId: "jpy-1", amount: 1562.53, amountBase: 1562.53, exchangeRate: 1))],
                skipRules: true))
        }
        try q.write { db in
            try db.execute(sql: "UPDATE entries SET sealed = 0 WHERE id = ?", arguments: [id])
            try db.execute(sql: "UPDATE postings SET amount = -10, amount_base = -1562.53, exchange_rate = 156.253 WHERE entry_id = ? AND account_id = 'jpy-usd'", arguments: [id])
            try db.execute(sql: "UPDATE postings SET amount = 1562.53, amount_base = 1562.53, exchange_rate = 1 WHERE entry_id = ? AND account_id = 'jpy-1'", arguments: [id])
            try db.execute(sql: "UPDATE entries SET sealed = 1 WHERE id = ?", arguments: [id])
            for a in ["jpy-usd", "jpy-1"] { try Entries.recomputeAccountFromPostings(db, a) }
        }
        let legacy = [
            StoredLeg(account: "jpy-usd", amount: -10, base: -1562.53, currency: "USD"),
            StoredLeg(account: "jpy-1", amount: 1562.53, base: 1562.53, currency: "JPY"),
        ]
        XCTAssertEqual(try legs(q, id), legacy, "the premise: the row really is stored this way")
        try apply(q, "saveTransaction", [
            "id": .string(id), "ledgerId": .string("jpy"), "date": .string("2026-05-01"), "merchant": .string(""),
            "kind": .string("transfer"), "currency": .string("JPY"), "note": .string("rent"),
            "cells": .array([.object(["accountId": .string("jpy-usd"), "amount": .double(-10)]),
                             .object(["accountId": .string("jpy-1"), "amount": .double(1563)])])])
        XCTAssertEqual(try legs(q, id), legacy)
        XCTAssertEqual(try auditCodes(q), [])
    }

    /// Changing the category of a legacy yen-ledger USD expense leaves its legs, base
    /// figures included, and invents no fx leg (#42). The account base used to be
    /// rounded while the category side stayed exact, adding a +0.47 fx leg.
    func test_changing_the_category_of_a_legacy_yen_ledger_expense_keeps_two_legs() throws {
        let q = try db()
        try q.write { db in
            try account(db, "jpy-usd", "jpy", "USD")
            for c in ["food", "fun"] {
                try db.execute(sql: "INSERT INTO categories (id,ledger_id,parent_id,name,kind,sort_order,created_at,updated_at) VALUES (?,?,NULL,?,'expense',0,datetime('now'),datetime('now'))",
                               arguments: ["jpy-\(c)", "jpy", c])
            }
        }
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
            try db.execute(sql: "UPDATE postings SET amount_base = 1562.53 WHERE entry_id = ? AND account_id IS NULL", arguments: [id])
            try db.execute(sql: "UPDATE entries SET sealed = 1 WHERE id = ?", arguments: [id])
            try Entries.recomputeAccountFromPostings(db, "jpy-usd")
        }
        XCTAssertEqual(try legs(q, id).count, 2, "the premise: two legs, no fx leg")
        try apply(q, "updateTransaction", ["id": .string(id), "patch": .object(["category": .string("jpy-fun")])])
        let after = try legs(q, id)
        XCTAssertEqual(after, [
            StoredLeg(account: "jpy-usd", amount: -10, base: -1562.53, currency: "USD"),
            StoredLeg(account: "category", amount: 1562.53, base: 1562.53, currency: "JPY"),
        ])
    }

    func test_a_precision_clean_transfer_gets_no_sub_minor_fx_leg_on_a_date_edit() throws {
        let q = try db()
        try transfer(q, "usd", 10)
        let id = try lastTransfer(q).id
        try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["date": .string("2026-05-02")])])
        let stored = try lastTransfer(q).legs
        XCTAssertEqual(stored, [
            StoredLeg(account: "usd-1", amount: -10, base: -10, currency: "USD"),
            StoredLeg(account: "usd-2", amount: 10, base: 10, currency: "USD"),
        ])
        XCTAssertEqual(try auditCodes(q), [])
    }

    /// A JPY ledger transfer to an unrated EUR account, stored the legacy way: the
    /// JPY side at −1000.49 against a whole-yen −1000 base, the EUR side +7.11
    /// valued at the partner's whole-yen 1000. A EUR rate exists, but only after
    /// the transfer's date, so the EUR leg has no rate on or before it.
    @discardableResult
    private func storedPartnerValuedApart(_ q: DatabaseQueue) throws -> String {
        try apply(q, "setExchangeRate", ["date": .string("2026-06-01"), "currency": .string("EUR"), "rate": .double(1.087)])
        try apply(q, "createTransfer", [
            "fromAccountId": .string("jpy-1"), "toAccountId": .string("jpy-eur"),
            "fromAmount": .double(1000), "toAmount": .double(7.11), "date": .string("2026-05-01")])
        let id = try lastTransfer(q).id
        try q.write { db in
            try db.execute(sql: "UPDATE entries SET sealed = 0 WHERE id = ?", arguments: [id])
            try db.execute(sql: "UPDATE postings SET amount = -1000.49, amount_base = -1000 WHERE entry_id = ? AND account_id = 'jpy-1'", arguments: [id])
            try db.execute(sql: "UPDATE postings SET amount = 7.11, amount_base = 1000 WHERE entry_id = ? AND account_id = 'jpy-eur'", arguments: [id])
            try db.execute(sql: "UPDATE entries SET sealed = 1 WHERE id = ?", arguments: [id])
            for a in ["jpy-1", "jpy-eur"] { try Entries.recomputeAccountFromPostings(db, a) }
        }
        return id
    }

    func test_a_date_edit_of_a_partner_valued_legacy_transfer_keeps_no_fx_leg_updateTransfer() throws {
        let q = try db()
        let id = try storedPartnerValuedApart(q)
        try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["date": .string("2026-05-02")])])

        // Both legs only: the unrated EUR leg is worth exactly the JPY leg's exact
        // base (1000.49), not a whole-yen 1000 that would leave a +0.49 fx leg.
        let stored = try lastTransfer(q).legs
        XCTAssertEqual(stored, [
            StoredLeg(account: "jpy-1", amount: -1000.49, base: -1000.49, currency: "JPY"),
            StoredLeg(account: "jpy-eur", amount: 7.11, base: 1000.49, currency: "EUR"),
        ])
        XCTAssertEqual(try auditCodes(q), [])
    }

    func test_a_date_edit_of_a_partner_valued_legacy_transfer_keeps_no_fx_leg_updateTransaction() throws {
        let q = try db()
        let id = try storedPartnerValuedApart(q)
        try apply(q, "updateTransaction", ["id": .string(id), "patch": .object(["date": .string("2026-05-02")])])

        let stored = try lastTransfer(q).legs
        XCTAssertEqual(stored, [
            StoredLeg(account: "jpy-1", amount: -1000.49, base: -1000.49, currency: "JPY"),
            StoredLeg(account: "jpy-eur", amount: 7.11, base: 1000.49, currency: "EUR"),
        ])
        XCTAssertEqual(try auditCodes(q), [])
    }

    func test_a_date_edit_of_a_legacy_yen_expense_keeps_its_cent_and_no_fx_leg() throws {
        let q = try db()
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO categories (id,ledger_id,parent_id,name,kind,sort_order,created_at,updated_at)
                VALUES ('jpy-food','jpy',NULL,'Food','expense',0,datetime('now'),datetime('now'))
                """)
        }
        try apply(q, "addTransaction", [
            "ledgerId": .string("jpy"), "accountId": .string("jpy-1"), "amount": .double(-5),
            "merchant": .string("Shop"), "categoryId": .string("jpy-food"), "date": .string("2026-05-01"),
            "skipRules": .bool(true)])
        let id = try q.read { try String.fetchOne($0, sql: "SELECT id FROM entries WHERE kind = 'expense' ORDER BY rowid DESC LIMIT 1")! }
        // Rewrite to the legacy shape: account and category both at −1000.49 / +1000.49.
        try q.write { db in
            try db.execute(sql: "UPDATE entries SET sealed = 0 WHERE id = ?", arguments: [id])
            try db.execute(sql: "UPDATE postings SET amount = -1000.49, amount_base = -1000.49 WHERE entry_id = ? AND account_id IS NOT NULL", arguments: [id])
            try db.execute(sql: "UPDATE postings SET amount = 1000.49, amount_base = 1000.49 WHERE entry_id = ? AND account_id IS NULL", arguments: [id])
            try db.execute(sql: "UPDATE entries SET sealed = 1 WHERE id = ?", arguments: [id])
            try Entries.recomputeAccountFromPostings(db, "jpy-1")
        }

        try apply(q, "updateTransaction", ["id": .string(id), "patch": .object(["date": .string("2026-05-02")])])
        XCTAssertEqual(try legs(q, id), [
            StoredLeg(account: "jpy-1", amount: -1000.49, base: -1000.49, currency: "JPY"),
            StoredLeg(account: "category", amount: 1000.49, base: 1000.49, currency: "JPY"),
        ])
        XCTAssertEqual(try auditCodes(q), [])
    }

    func test_moving_a_rated_transfer_to_a_date_before_its_first_rate_row_keeps_its_pinned_legs() throws {
        let q = try db()
        try q.write { db in try account(db, "usd-eur", "usd", "EUR") }
        // The only EUR rate is on the transfer's own date; moving the date earlier
        // must not treat the rated EUR leg as unrated and re-pair it from USD.
        try apply(q, "setExchangeRate", ["date": .string("2026-05-01"), "currency": .string("EUR"), "rate": .double(0.9)])
        try apply(q, "createTransfer", [
            "fromAccountId": .string("usd-1"), "toAccountId": .string("usd-eur"),
            "fromAmount": .double(100), "toAmount": .double(92.6), "date": .string("2026-05-01")])
        let before = try lastTransfer(q)
        XCTAssertEqual(before.legs.count, 3)
        try apply(q, "updateTransfer", ["id": .string(before.id), "patch": .object(["date": .string("2026-03-01")])])
        let after = try lastTransfer(q)
        XCTAssertEqual(after.legs, before.legs)
        XCTAssertEqual(try auditCodes(q), [])
    }
}
