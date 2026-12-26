import XCTest
import GRDB
@testable import FinchCore

/// A same-currency transfer's two sides are compared as they will be stored
/// (#928): each rounded to its currency's minor units (#926) first, then they
/// must be equal. They used to be compared as typed, within a flat 0.005, so a
/// dinar 1.234 out, 1.230 in passed and was saved with a 0.004 fx leg (the
/// shape check summed the legs at the cent). Mirrors the web's
/// same-currency-transfer.test.ts.
final class SameCurrencyTransferTests: XCTestCase {

    /// A dollar ledger, a dinar ledger and a yen ledger, two accounts each in its
    /// own currency.
    private func db() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { db in
            for (id, ccy) in [("usd", "USD"), ("dinar", "BHD"), ("jpy", "JPY")] {
                try db.execute(sql: "INSERT INTO ledgers (id,name,base_currency,is_default,created_at,updated_at) VALUES (?,?,?,?,datetime('now'),datetime('now'))",
                               arguments: [id, id, ccy, id == "usd" ? 1 : 0])
                for n in [1, 2] { try account(db, "\(id)-\(n)", id, ccy) }
            }
        }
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

    private func transfer(_ q: DatabaseQueue, _ ledger: String, _ from: Double, _ to: Double? = nil,
                          accounts: (String, String)? = nil) throws {
        var args: [String: JSONValue] = [
            "fromAccountId": .string(accounts?.0 ?? "\(ledger)-1"), "toAccountId": .string(accounts?.1 ?? "\(ledger)-2"),
            "fromAmount": .double(from), "date": .string("2026-05-01")]
        if let to { args["toAmount"] = .double(to) }
        try apply(q, "createTransfer", args)
    }

    private func errorCode(_ body: () throws -> Void) -> String? {
        do { try body(); return nil } catch { return (error as? I18nError)?.code ?? "\(error)" }
    }

    /// The last transfer's id and its two account legs' stored amounts, out then in.
    private func lastTransfer(_ q: DatabaseQueue) throws -> (id: String, amounts: [Double]) {
        try q.read { db in
            let id = try String.fetchOne(db, sql: "SELECT id FROM entries WHERE kind = 'transfer' ORDER BY rowid DESC LIMIT 1")!
            let amounts = try Double.fetchAll(db, sql: "SELECT amount FROM postings WHERE entry_id = ? AND account_id IS NOT NULL ORDER BY sort_order",
                                              arguments: [id])
            return (id, amounts)
        }
    }

    private func legs(_ q: DatabaseQueue, _ entryId: String) throws -> [[Double]] {
        try q.read { db in
            try Row.fetchAll(db, sql: "SELECT amount, amount_base FROM postings WHERE entry_id = ? ORDER BY sort_order",
                             arguments: [entryId]).map { [$0["amount"], $0["amount_base"]] }
        }
    }

    /// Every same-currency transfer whose stored account legs are not equal and opposite.
    private func unequalTransfers(_ q: DatabaseQueue) throws -> [String] {
        try q.read { try String.fetchAll($0, sql: """
            SELECT e.id FROM entries e
            JOIN postings a ON a.entry_id = e.id AND a.account_id IS NOT NULL
            JOIN postings b ON b.entry_id = e.id AND b.account_id IS NOT NULL AND b.sort_order > a.sort_order
            WHERE e.kind = 'transfer' AND a.currency = b.currency AND a.amount + b.amount <> 0
            """) }
    }

    private func transferCount(_ q: DatabaseQueue) throws -> Int {
        try q.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM entries WHERE kind = 'transfer'")! }
    }

    // MARK: create

    func test_a_dollar_transfer_of_10_004_out_and_10_006_in_is_refused() throws {
        let q = try db()
        XCTAssertEqual(errorCode { try transfer(q, "usd", 10.004, 10.006) }, "error.transfer.sameCurrencyMismatch")
        XCTAssertEqual(try transferCount(q), 0)
    }

    func test_postTransfer_itself_refuses_10_004_and_10_006() throws {
        let q = try db()
        XCTAssertEqual(errorCode {
            try q.write { db in
                _ = try Entries.postTransfer(db, fromAccountId: "usd-1", toAccountId: "usd-2",
                                             fromAmount: 10.004, toAmount: 10.006, date: "2026-05-01")
            }
        }, "error.transfer.sameCurrencyMismatch")
    }

    func test_a_dollar_transfer_of_10_00_and_10_00_still_works() throws {
        let q = try db()
        try transfer(q, "usd", 10, 10)
        XCTAssertEqual(try lastTransfer(q).amounts, [-10, 10])
    }

    func test_10_00_out_and_10_004_in_round_to_the_same_cents_so_it_is_accepted() throws {
        let q = try db()
        try transfer(q, "usd", 10, 10.004)
        XCTAssertEqual(try lastTransfer(q).amounts, [-10, 10])
    }

    func test_a_dinar_transfer_of_1_234_out_and_1_230_in_is_refused() throws {
        let q = try db()
        XCTAssertEqual(errorCode { try transfer(q, "dinar", 1.234, 1.23) }, "error.transfer.sameCurrencyMismatch")
        XCTAssertEqual(try transferCount(q), 0)
    }

    func test_a_dinar_transfer_of_1_234_and_1_234_works_with_no_fx_leg() throws {
        let q = try db()
        try transfer(q, "dinar", 1.234, 1.234)
        let t = try lastTransfer(q)
        XCTAssertEqual(t.amounts, [-1.234, 1.234])
        XCTAssertEqual(try legs(q, t.id).count, 2)
    }

    // MARK: update

    func test_editing_both_sides_of_a_dollar_transfer_to_10_004_and_10_006_is_refused() throws {
        let q = try db()
        try transfer(q, "usd", 5)
        let id = try lastTransfer(q).id
        XCTAssertEqual(errorCode {
            try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["fromAmount": .double(10.004), "toAmount": .double(10.006)])])
        }, "error.transfer.sameCurrencyMismatch")
        XCTAssertEqual(try lastTransfer(q).amounts, [-5, 5])
    }

    func test_editing_both_sides_to_10_00_and_10_004_is_accepted_and_stored_equal() throws {
        let q = try db()
        try transfer(q, "usd", 5)
        let id = try lastTransfer(q).id
        try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["fromAmount": .double(10), "toAmount": .double(10.004)])])
        XCTAssertEqual(try lastTransfer(q).amounts, [-10, 10])
    }

    func test_editing_both_sides_of_a_dinar_transfer_to_1_234_and_1_230_is_refused() throws {
        let q = try db()
        try transfer(q, "dinar", 1)
        let id = try lastTransfer(q).id
        XCTAssertEqual(errorCode {
            try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["fromAmount": .double(1.234), "toAmount": .double(1.23)])])
        }, "error.transfer.sameCurrencyMismatch")
        XCTAssertEqual(try lastTransfer(q).amounts, [-1, 1])
    }

    /// 3.00 / 3.00, out edited to 0.105: scaling the in side by 0.105 / 3 gives
    /// 0.10499999999999998, which rounds to 0.10 while 0.105 rounds to 0.11.
    func test_editing_one_side_moves_the_other_to_the_same_stored_amount() throws {
        let q = try db()
        try transfer(q, "usd", 3)
        let id = try lastTransfer(q).id
        try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["fromAmount": .double(0.105)])])
        XCTAssertEqual(try lastTransfer(q).amounts, [-0.11, 0.11])
        try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["toAmount": .double(0.225)])])
        XCTAssertEqual(try lastTransfer(q).amounts, [-0.23, 0.23])
    }

    // MARK: one amount, valued once

    /// 10.00 / 10.004 is $10.00 both ways. Valued side by side, 10.004 / 2.65 was
    /// 3.775 against 10.00's 3.774: a one-fils fx leg between two dollar accounts.
    func test_a_same_currency_transfer_is_valued_once_so_a_dollar_transfer_in_a_dinar_ledger_has_no_fx_leg() throws {
        let q = try db()
        try q.write { db in
            try account(db, "dinar-usd1", "dinar", "USD")
            try account(db, "dinar-usd2", "dinar", "USD")
        }
        try apply(q, "setExchangeRate", ["date": .string("2026-04-01"), "currency": .string("BHD"), "rate": .double(2.65)])
        let pair = ("dinar-usd1", "dinar-usd2")

        try transfer(q, "dinar", 10, 10.004, accounts: pair)
        let id = try lastTransfer(q).id
        XCTAssertEqual(try legs(q, id), [[-10, -3.774], [10, 3.774]])

        // Only the out side typed, 10.004: it was valued at 3.775 and the in side,
        // converted to $10.00 first, at 3.774.
        try transfer(q, "dinar", 10.004, accounts: pair)
        XCTAssertEqual(try legs(q, try lastTransfer(q).id), [[-10, -3.774], [10, 3.774]])

        // Edited on both sides the same way; the pinned rate is kept (3.774 × 2).
        try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["fromAmount": .double(20), "toAmount": .double(20.004)])])
        XCTAssertEqual(try legs(q, id), [[-20, -7.548], [20, 7.548]])
    }

    // MARK: the stored legs

    func test_the_entry_engine_refuses_a_same_currency_transfer_whose_stored_legs_differ_on_post_and_on_rebuild() throws {
        let q = try db()
        XCTAssertEqual(errorCode {
            try q.write { db in
                _ = try Entries.postEntry(db, Entries.NewEntry(
                    ledgerId: "dinar", date: "2026-05-01", description: "Transfer", kind: .transfer,
                    legs: [.account(Entries.AccountLeg(accountId: "dinar-1", amount: -1.234)),
                           .account(Entries.AccountLeg(accountId: "dinar-2", amount: 1.23))],
                    skipRules: true))
            }
        }, "error.transfer.sameCurrencyMismatch")

        try transfer(q, "usd", 10)
        let id = try lastTransfer(q).id
        XCTAssertEqual(errorCode {
            try q.write { db in
                var p = Entries.EntryPatch()
                p.legs = .set([.account(Entries.AccountLeg(accountId: "usd-1", amount: -10)),
                               .account(Entries.AccountLeg(accountId: "usd-2", amount: 10.01))])
                _ = try Entries.rebuildEntry(db, id, p)
            }
        }, "error.transfer.sameCurrencyMismatch")
        XCTAssertEqual(try lastTransfer(q).amounts, [-10, 10])
    }

    /// The grid save (native-only) posts a transfer's two cells as typed; the
    /// shape check is what refuses a dinar pair a few fils apart.
    func test_the_grid_save_refuses_a_dinar_transfer_a_few_fils_apart_and_keeps_an_equal_one() throws {
        let q = try db()
        func save(_ out: Double, _ into: Double) throws {
            try apply(q, "saveTransaction", [
                "ledgerId": .string("dinar"), "date": .string("2026-05-01"), "merchant": .string(""),
                "kind": .string("transfer"), "currency": .string("BHD"),
                "cells": .array([.object(["accountId": .string("dinar-1"), "amount": .double(out)]),
                                 .object(["accountId": .string("dinar-2"), "amount": .double(into)])])])
        }
        XCTAssertEqual(errorCode { try save(-1.234, 1.23) }, "error.transfer.sameCurrencyMismatch")
        XCTAssertEqual(try transferCount(q), 0)
        try save(-1.234, 1.234)
        XCTAssertEqual(try lastTransfer(q).amounts, [-1.234, 1.234])
    }

    func test_no_saved_same_currency_transfer_has_unequal_stored_legs() throws {
        let q = try db()
        let attempts: [(String, Double, Double?)] = [
            ("usd", 10.004, 10.006), ("usd", 10, 10), ("usd", 10, 10.004), ("usd", 0.105, 0.104), ("usd", 0.105, nil),
            ("usd", 7.995, 7.994), ("dinar", 1.234, 1.23), ("dinar", 1.234, 1.234), ("dinar", 1.2345, 1.2341),
            ("dinar", 0.0005, 0.0014), ("dinar", 2.468, nil),
        ]
        for (ledger, from, to) in attempts { try? transfer(q, ledger, from, to) }
        let ids = try q.read { try String.fetchAll($0, sql: "SELECT id FROM entries WHERE kind = 'transfer'") }
        for (i, id) in ids.enumerated() {
            let patch: [String: JSONValue] = i % 2 == 1
                ? ["fromAmount": .double(0.105)]
                : ["fromAmount": .double(1.2345), "toAmount": .double(1.2341)]
            try? apply(q, "updateTransfer", ["id": .string(id), "patch": .object(patch)])
        }
        XCTAssertGreaterThan(ids.count, 3)
        XCTAssertEqual(try unequalTransfers(q), [])
    }

    // MARK: older transfers, saved a cent apart before this rule

    /// A transfer `out` → `into` stored the way the older code could save it:
    /// the two account legs unequal and an fx leg for the difference. Built by
    /// posting an equal transfer and rewriting its in leg, since no write path
    /// saves this now.
    @discardableResult
    private func storedApart(_ q: DatabaseQueue, _ ledger: String, _ out: Double, _ into: Double) throws -> String {
        try transfer(q, ledger, out)
        let id = try lastTransfer(q).id
        try q.write { db in
            let ccy = try String.fetchOne(db, sql: "SELECT base_currency FROM ledgers WHERE id = ?", arguments: [ledger])!
            let sys = try Entries.ensureSystemCategories(db, ledger)
            try db.execute(sql: "UPDATE entries SET sealed = 0 WHERE id = ?", arguments: [id])
            try db.execute(sql: "UPDATE postings SET amount = ?, amount_base = ? WHERE entry_id = ? AND amount > 0",
                           arguments: [into, into, id])
            let fx = Currencies.roundToMinorUnits(out - into, for: ccy)
            try db.execute(sql: """
                INSERT INTO postings (id,entry_id,account_id,category_id,amount,currency,amount_base,exchange_rate,sort_order)
                VALUES (?,?,NULL,?,?,?,?,1,2)
                """, arguments: ["\(id)-fx", id, sys.fx, fx, ccy, fx])
            try db.execute(sql: "UPDATE entries SET sealed = 1 WHERE id = ?", arguments: [id])
            for a in ["\(ledger)-1", "\(ledger)-2"] { try Entries.recomputeAccountFromPostings(db, a) }
        }
        return id
    }

    private let olderTransfers: [(String, Double, Double)] = [("usd", 10, 10.01), ("dinar", 1.234, 1.23)]

    func test_an_older_transfer_stored_apart_survives_a_date_edit_and_a_note_edit_unchanged() throws {
        for (ledger, out, into) in olderTransfers {
            let q = try db()
            let id = try storedApart(q, ledger, out, into)
            try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["date": .string("2026-05-02")])])
            try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["note": .string("rent")])])
            XCTAssertEqual(try lastTransfer(q).amounts, [-out, into], ledger)
            let e = try q.read { try Row.fetchOne($0, sql: "SELECT date, notes FROM entries WHERE id = ?", arguments: [id])! }
            XCTAssertEqual(e["date"] as String, "2026-05-02")
            XCTAssertEqual(e["notes"] as String?, "rent")
        }
    }

    /// The edit sheet saves through `saveTransaction`, which rebuilds the legs
    /// even when only the note changed.
    func test_an_older_transfer_stored_apart_survives_a_note_edit_from_the_sheet_unchanged() throws {
        for (ledger, out, into) in olderTransfers {
            let q = try db()
            let id = try storedApart(q, ledger, out, into)
            let ccy = ledger == "usd" ? "USD" : "BHD"
            try apply(q, "saveTransaction", [
                "id": .string(id), "ledgerId": .string(ledger), "date": .string("2026-05-01"), "merchant": .string(""),
                "kind": .string("transfer"), "currency": .string(ccy), "note": .string("rent"),
                "cells": .array([.object(["accountId": .string("\(ledger)-1"), "amount": .double(-out)]),
                                 .object(["accountId": .string("\(ledger)-2"), "amount": .double(into)])])])
            XCTAssertEqual(try lastTransfer(q).amounts, [-out, into], ledger)
            XCTAssertEqual(try q.read { try String.fetchOne($0, sql: "SELECT notes FROM entries WHERE id = ?", arguments: [id]) }, "rent")
        }
    }

    /// The edit sheet seeds each amount at its currency's precision, without the
    /// sign: a yen transfer booked at −1000.49 / +1000.50 shows "1000" and comes back
    /// as −1000 / +1000. Taken as the amounts the transfer was booked at, the row
    /// stays exactly as it was: both legs, their ticks and ids, and the fx leg (#7).
    func test_an_old_yen_transfer_saved_with_cents_survives_a_note_edit_from_the_sheet_unchanged() throws {
        let q = try db()
        let id = try storedYenApart(q, "jpy", 1000.49, 1000.5)
        var ids: [String] = []
        try q.write { db in
            for p in ["jpy-1", "jpy-2"] {
                try db.execute(sql: "UPDATE postings SET cleared_at = '2026-05-03T10:00:00Z' WHERE entry_id = ? AND account_id = ?",
                               arguments: [id, p])
                ids.append(try String.fetchOne(db, sql: "SELECT id FROM postings WHERE entry_id = ? AND account_id = ?",
                                               arguments: [id, p])!)
            }
        }
        try apply(q, "saveTransaction", [
            "id": .string(id), "ledgerId": .string("jpy"), "date": .string("2026-05-01"), "merchant": .string(""),
            "kind": .string("transfer"), "currency": .string("JPY"), "note": .string("rent"),
            "cells": .array([.object(["accountId": .string("jpy-1"), "amount": .double(-1000)]),
                             .object(["accountId": .string("jpy-2"), "amount": .double(1000)])])])

        XCTAssertEqual(try lastTransfer(q).amounts, [-1000.49, 1000.5])
        let stored = try legs(q, id)
        XCTAssertEqual(stored.count, 3, "the cent still rides as an fx leg")
        XCTAssertEqual(stored[0], [-1000.49, -1000.49])
        XCTAssertEqual(stored[1], [1000.5, 1000.5])
        XCTAssertEqual(stored[2][0], -0.01, accuracy: 1e-9)
        XCTAssertEqual(stored[2][1], -0.01, accuracy: 1e-9)
        let after = try q.read { db in try Row.fetchAll(db, sql: "SELECT id, cleared_at FROM postings WHERE entry_id = ? AND account_id IS NOT NULL ORDER BY sort_order", arguments: [id]) }
        XCTAssertEqual(after.map { $0["id"] as String }, ids, "the same postings, not new ones")
        XCTAssertEqual(after.map { $0["cleared_at"] as String? }, ["2026-05-03T10:00:00Z", "2026-05-03T10:00:00Z"], "ticks survive")
        let note = try q.read { try String.fetchOne($0, sql: "SELECT notes FROM entries WHERE id = ?", arguments: [id]) }
        XCTAssertEqual(note, "rent")
        XCTAssertTrue(try Audit.run(on: q).isEmpty)
    }

    /// One yen up, the incoming leg alone formats to "1002" (half to even) while the
    /// sheet shows "1001", the outgoing leg, and sends it for both sides.
    func test_an_odd_yen_pair_survives_a_note_edit_from_the_sheet_unchanged() throws {
        let q = try db()
        let id = try storedYenApart(q, "jpy", 1001.49, 1001.5)
        try apply(q, "saveTransaction", [
            "id": .string(id), "ledgerId": .string("jpy"), "date": .string("2026-05-01"), "merchant": .string(""),
            "kind": .string("transfer"), "currency": .string("JPY"), "note": .string("rent"),
            "cells": .array([.object(["accountId": .string("jpy-1"), "amount": .double(-1001)]),
                             .object(["accountId": .string("jpy-2"), "amount": .double(1001)])])])
        XCTAssertEqual(try lastTransfer(q).amounts, [-1001.49, 1001.5])
        XCTAssertEqual(try legs(q, id).count, 3)
    }

    /// The older USD shape stored a cent apart, sent the way the sheet really does:
    /// one amount for both sides.
    func test_an_older_usd_pair_survives_a_note_edit_with_the_sheet_single_amount() throws {
        let q = try db()
        let id = try storedApart(q, "usd", 10, 10.01)
        try apply(q, "saveTransaction", [
            "id": .string(id), "ledgerId": .string("usd"), "date": .string("2026-05-01"), "merchant": .string(""),
            "kind": .string("transfer"), "currency": .string("USD"), "note": .string("rent"),
            "cells": .array([.object(["accountId": .string("usd-1"), "amount": .double(-10)]),
                             .object(["accountId": .string("usd-2"), "amount": .double(10)])])])
        XCTAssertEqual(try lastTransfer(q).amounts, [-10, 10.01])
        XCTAssertEqual(try legs(q, id).count, 3)
    }

    /// A reversed transfer is a change, not the booked amount.
    func test_reversing_a_transfer_from_the_sheet_saves_it_reversed() throws {
        let q = try db()
        try transfer(q, "usd", 100)
        let id = try lastTransfer(q).id
        try apply(q, "saveTransaction", [
            "id": .string(id), "ledgerId": .string("usd"), "date": .string("2026-05-01"), "merchant": .string(""),
            "kind": .string("transfer"), "currency": .string("USD"),
            "cells": .array([.object(["accountId": .string("usd-1"), "amount": .double(100)]),
                             .object(["accountId": .string("usd-2"), "amount": .double(-100)])])])
        XCTAssertEqual(try lastTransfer(q).amounts, [100, -100])
    }

    /// Changing the amount is still an edit: it is rounded as saved, and the old
    /// cent fx leg goes.
    func test_editing_an_amount_of_an_old_yen_transfer_from_the_sheet_repairs_it() throws {
        let q = try db()
        let id = try storedYenApart(q, "jpy", 1000.49, 1000.5)
        try apply(q, "saveTransaction", [
            "id": .string(id), "ledgerId": .string("jpy"), "date": .string("2026-05-01"), "merchant": .string(""),
            "kind": .string("transfer"), "currency": .string("JPY"),
            "cells": .array([.object(["accountId": .string("jpy-1"), "amount": .double(-2000)]),
                             .object(["accountId": .string("jpy-2"), "amount": .double(2000)])])])
        XCTAssertEqual(try lastTransfer(q).amounts, [-2000, 2000])
        XCTAssertEqual(try legs(q, id).count, 2)
        XCTAssertTrue(try Audit.run(on: q).isEmpty)
    }

    /// "Unchanged" is judged on what the sheet shows: the currency's precision,
    /// rounded to even at the half (as `DecimalInput.text` seeds it).
    func test_a_typed_amount_matches_the_booked_one_only_when_they_show_the_same() {
        XCTAssertTrue(SaveTransaction.showsTheSame(1000, 1000.49, currency: "JPY"))
        XCTAssertTrue(SaveTransaction.showsTheSame(-1000, -1000.49, currency: "JPY"))
        XCTAssertTrue(SaveTransaction.showsTheSame(1000, 1000.5, currency: "JPY"))
        XCTAssertFalse(SaveTransaction.showsTheSame(1001, 1000.5, currency: "JPY"))
        XCTAssertFalse(SaveTransaction.showsTheSame(1000, 1000.51, currency: "JPY"))
        XCTAssertFalse(SaveTransaction.showsTheSame(1000, -1000, currency: "JPY"), "a reversed sign is a change")
        XCTAssertFalse(SaveTransaction.showsTheSame(-10, 10, currency: "USD"))
        XCTAssertFalse(SaveTransaction.showsTheSame(10.02, 10.01, currency: "USD"))
        XCTAssertTrue(SaveTransaction.showsTheSame(10.01, 10.01, currency: "USD"))
    }

    func test_an_older_transfer_stored_apart_does_not_block_a_change_of_its_ledgers_base_currency() throws {
        for (ledger, out, into, newBase, rate) in [("usd", 10.0, 10.01, "EUR", 1.1), ("dinar", 1.234, 1.23, "USD", 0)] {
            let q = try db()
            try apply(q, "setExchangeRate", ["date": .string("2026-04-01"), "currency": .string("BHD"), "rate": .double(2.65)])
            if rate > 0 {
                try apply(q, "setExchangeRate", ["date": .string("2026-04-01"), "currency": .string(newBase), "rate": .double(rate)])
            }
            try storedApart(q, ledger, out, into)
            try apply(q, "changeLedgerBase", ["ledgerId": .string(ledger), "newBase": .string(newBase)])
            XCTAssertEqual(try q.read { try String.fetchOne($0, sql: "SELECT base_currency FROM ledgers WHERE id = ?", arguments: [ledger]) },
                           newBase)
            XCTAssertEqual(try lastTransfer(q).amounts, [-out, into], ledger)
        }
    }

    func test_editing_an_amount_of_an_older_transfer_a_cent_apart_repairs_it() throws {
        let q = try db()
        let id = try storedApart(q, "usd", 10, 10.01)
        try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["fromAmount": .double(12)])])
        XCTAssertEqual(try lastTransfer(q).amounts, [-12, 12])
        XCTAssertEqual(try legs(q, id).count, 2)
    }

    /// $10.00 / $10.00 in a dinar ledger, valued 3.774 and 3.775 by the older code
    /// (a −0.001 fx leg). Edited to $20, each side scaled by its own pinned rate
    /// gave 7.548 against 7.55: a −0.002 fx leg.
    func test_editing_one_side_of_an_older_same_currency_transfer_saved_with_an_fx_leg_gives_both_sides_one_value() throws {
        let q = try db()
        try q.write { db in
            try account(db, "dinar-usd1", "dinar", "USD")
            try account(db, "dinar-usd2", "dinar", "USD")
        }
        try apply(q, "setExchangeRate", ["date": .string("2026-04-01"), "currency": .string("BHD"), "rate": .double(2.65)])
        let id = try q.write { db in
            try Entries.postEntry(db, Entries.NewEntry(
                ledgerId: "dinar", date: "2026-05-01", description: "Transfer", kind: .transfer,
                legs: [.account(Entries.AccountLeg(accountId: "dinar-usd1", amount: -10, amountBase: -3.774, exchangeRate: 0.3774)),
                       .account(Entries.AccountLeg(accountId: "dinar-usd2", amount: 10, amountBase: 3.775, exchangeRate: 0.3775))],
                skipRules: true))
        }
        XCTAssertEqual(try legs(q, id).count, 3)
        try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["fromAmount": .double(20)])])
        XCTAssertEqual(try legs(q, id), [[-20, -7.548], [20, 7.548]])
    }

    // MARK: an old yen transfer saved with cents (#936)

    /// A yen transfer stored the way the older code could save it: the two
    /// account legs a cent apart, kept to the cent whatever the currency, with
    /// the cent booked as an fx leg. The yen has no minor unit, so no write path
    /// saves this now — it is built by rewriting a posted transfer's legs.
    @discardableResult
    private func storedYenApart(_ q: DatabaseQueue, _ ledger: String, _ out: Double, _ into: Double) throws -> String {
        try transfer(q, ledger, out)
        let id = try lastTransfer(q).id
        try q.write { db in
            let ccy = try String.fetchOne(db, sql: "SELECT base_currency FROM ledgers WHERE id = ?", arguments: [ledger])!
            let sys = try Entries.ensureSystemCategories(db, ledger)
            try db.execute(sql: "UPDATE entries SET sealed = 0 WHERE id = ?", arguments: [id])
            try db.execute(sql: "UPDATE postings SET amount = ?, amount_base = ? WHERE entry_id = ? AND account_id IS NOT NULL AND amount > 0",
                           arguments: [into, into, id])
            try db.execute(sql: "UPDATE postings SET amount = ?, amount_base = ? WHERE entry_id = ? AND account_id IS NOT NULL AND amount < 0",
                           arguments: [-out, -out, id])
            let fx = out - into   // the cent the two sides differ by
            try db.execute(sql: """
                INSERT INTO postings (id,entry_id,account_id,category_id,amount,currency,amount_base,exchange_rate,sort_order)
                VALUES (?,?,NULL,?,?,?,?,1,2)
                """, arguments: ["\(id)-fx", id, sys.fx, fx, ccy, fx])
            try db.execute(sql: "UPDATE entries SET sealed = 1 WHERE id = ?", arguments: [id])
            for a in ["\(ledger)-1", "\(ledger)-2"] { try Entries.recomputeAccountFromPostings(db, a) }
        }
        return id
    }

    func test_an_old_yen_transfer_saved_with_cents_survives_a_date_edit_unchanged() throws {
        let q = try db()
        let id = try storedYenApart(q, "jpy", 1000.49, 1000.5)
        try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["date": .string("2026-05-02")])])
        XCTAssertEqual(try lastTransfer(q).amounts, [-1000.49, 1000.5])
        let e = try q.read { try Row.fetchOne($0, sql: "SELECT date FROM entries WHERE id = ?", arguments: [id])! }
        XCTAssertEqual(e["date"] as String, "2026-05-02")
    }

    func test_an_old_yen_transfer_saved_with_cents_does_not_block_a_change_of_its_ledgers_base_currency() throws {
        let q = try db()
        try apply(q, "setExchangeRate", ["date": .string("2026-04-01"), "currency": .string("EUR"), "rate": .double(1.087)])
        try storedYenApart(q, "jpy", 1000.49, 1000.5)
        try apply(q, "changeLedgerBase", ["ledgerId": .string("jpy"), "newBase": .string("EUR")])
        XCTAssertEqual(try q.read { try String.fetchOne($0, sql: "SELECT base_currency FROM ledgers WHERE id = ?", arguments: ["jpy"]) },
                       "EUR")
        XCTAssertEqual(try lastTransfer(q).amounts, [-1000.49, 1000.5])
    }

    func test_editing_an_amount_of_an_old_yen_transfer_saved_with_cents_repairs_it() throws {
        let q = try db()
        let id = try storedYenApart(q, "jpy", 1000.49, 1000.5)
        try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["fromAmount": .double(2000)])])
        XCTAssertEqual(try lastTransfer(q).amounts, [-2000, 2000])
        XCTAssertEqual(try legs(q, id).count, 2)
    }

    /// A pre-#926 yen transfer stored BELOW one yen: both legs at the cent,
    /// which the yen's precision rounds to 0. Built by posting a whole-yen
    /// transfer and rewriting its legs, since no write path saves this now.
    @discardableResult
    private func storedYenBelowOne(_ q: DatabaseQueue, _ ledger: String, _ amount: Double) throws -> String {
        try transfer(q, ledger, 5)
        let id = try lastTransfer(q).id
        try q.write { db in
            try db.execute(sql: "UPDATE entries SET sealed = 0 WHERE id = ?", arguments: [id])
            try db.execute(sql: "UPDATE postings SET amount = ?, amount_base = ? WHERE entry_id = ? AND account_id IS NOT NULL AND amount > 0",
                           arguments: [amount, amount, id])
            try db.execute(sql: "UPDATE postings SET amount = ?, amount_base = ? WHERE entry_id = ? AND account_id IS NOT NULL AND amount < 0",
                           arguments: [-amount, -amount, id])
            try db.execute(sql: "UPDATE entries SET sealed = 1 WHERE id = ?", arguments: [id])
            for a in ["\(ledger)-1", "\(ledger)-2"] { try Entries.recomputeAccountFromPostings(db, a) }
        }
        return id
    }

    func test_a_legacy_yen_transfer_stored_below_one_yen_survives_a_date_edit_and_a_base_change() throws {
        // Its amount rounds to 0 yen, so the zero-amount check would refuse the
        // rebuild of a transfer nobody is editing (#936 review round 1).
        let q = try db()
        try apply(q, "setExchangeRate", ["date": .string("2026-04-01"), "currency": .string("EUR"), "rate": .double(1.087)])
        let id = try storedYenBelowOne(q, "jpy", 0.01)
        try apply(q, "updateTransfer", ["id": .string(id), "patch": .object(["date": .string("2026-05-02")])])
        XCTAssertEqual(try lastTransfer(q).amounts, [-0.01, 0.01])
        try apply(q, "changeLedgerBase", ["ledgerId": .string("jpy"), "newBase": .string("EUR")])
        XCTAssertEqual(try q.read { try String.fetchOne($0, sql: "SELECT base_currency FROM ledgers WHERE id = ?", arguments: ["jpy"]) },
                       "EUR")
        XCTAssertEqual(try lastTransfer(q).amounts, [-0.01, 0.01])
    }

    func test_a_write_that_sets_a_zero_leg_is_still_refused() throws {
        let q = try db()
        let id = try storedYenBelowOne(q, "jpy", 0.01)
        // Amounts the write sets, not the stored ones: not carried, so still judged.
        XCTAssertEqual(errorCode {
            try q.write { db in
                var p = Entries.EntryPatch()
                p.legs = .set([.account(Entries.AccountLeg(accountId: "jpy-1", amount: -0.4)),
                               .account(Entries.AccountLeg(accountId: "jpy-2", amount: 0.4))])
                _ = try Entries.rebuildEntry(db, id, p)
            }
        }, "error.transfer.amountGt0")
        XCTAssertEqual(try lastTransfer(q).amounts, [-0.01, 0.01])
    }
}
