import XCTest
import GRDB
@testable import FinchCore

/// The cross-ledger transfer write path (2026-08-12 design, D1/D4/D5).
///
/// One user action, two entries — one per ledger, each balanced in its OWN base
/// currency, tied by a shared link id. The pair is created, edited and deleted as
/// a unit; neither half is a valid thing to leave behind on its own.
final class InterledgerWriteTests: XCTestCase {

    /// Personal (USD) with Checking, Travel (EUR) with a card, plus a rate so the
    /// arriving amount can be derived when the caller omits it.
    private func twoLedgers() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { db in
            try db.execute(sql: "INSERT INTO ledgers (id,name,base_currency,is_default,created_at,updated_at) VALUES ('personal','Personal','USD',1,datetime('now'),datetime('now'))")
            try db.execute(sql: "INSERT INTO ledgers (id,name,base_currency,is_default,created_at,updated_at) VALUES ('travel','Travel','EUR',0,datetime('now'),datetime('now'))")
            // Balance 0 + a real opening entry, not a hand-set cached number: the
            // audit's balance-drift rule compares the cached balance against the
            // sum of postings, and a fixture that fakes the balance fails it (as
            // this one did, which is the rule working).
            try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES ('checking','personal','Checking','cash','USD',0,0,1,1,datetime('now'),datetime('now'))")
            try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES ('card','travel','Travel Card','credit_card','EUR',0,0,1,1,datetime('now'),datetime('now'))")
            // USD-per-unit, the hub convention: EUR is worth more than USD.
            try db.execute(sql: "INSERT INTO exchange_rates (date,currency,rate) VALUES ('2026-08-12','EUR',1.10)")
            try db.execute(sql: "INSERT INTO exchange_rates (date,currency,rate) VALUES ('2026-08-12','USD',1.0)")
            try Entries.postOpening(db, ledgerId: "personal", accountId: "checking",
                                    amount: 12000, date: "2026-01-01")
        }
        return q
    }

    private func create(_ q: DatabaseQueue, received: Double? = 4600) throws {
        var args: [String: JSONValue] = [
            "fromAccountId": .string("checking"),
            "toAccountId": .string("card"),
            "fromAmount": .double(5000),
            "date": .string("2026-08-12"),
        ]
        if let received { args["toAmount"] = .double(received) }
        try Apply.apply(dbQueue: q, action: "createInterledgerTransfer", args: Args(args))
    }

    // MARK: creating the pair

    func test_createWritesOneBalancedHalfPerLedger() throws {
        let q = try twoLedgers()
        try create(q)
        try q.read { db in
            let kinds = try String.fetchAll(db, sql: "SELECT kind FROM entries WHERE kind = 'interledger' ORDER BY ledger_id")
            XCTAssertEqual(kinds, ["interledger", "interledger"], "exactly two halves, both labelled")
            let ledgers = try String.fetchAll(db, sql: "SELECT ledger_id FROM entries WHERE kind = 'interledger' ORDER BY ledger_id")
            XCTAssertEqual(ledgers, ["personal", "travel"], "one half in each book")

            // Each half balances in its OWN base — the reason a single entry can't
            // span two ledgers in the first place.
            for eid in try String.fetchAll(db, sql: "SELECT id FROM entries WHERE kind = 'interledger'") {
                let sum = try Double.fetchOne(db, sql: "SELECT ROUND(SUM(amount_base), 2) FROM postings WHERE entry_id = ?", arguments: [eid])
                XCTAssertEqual(sum, 0, "half \(eid) must balance on its own")
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM postings WHERE entry_id = ? AND account_id IS NOT NULL", arguments: [eid]), 1,
                               "one account leg per half — two would be an ordinary transfer")
            }
        }
    }

    func test_bothHalvesShareOneLinkId() throws {
        let q = try twoLedgers()
        try create(q)
        try q.read { db in
            let links = try String.fetchAll(db, sql: "SELECT interledger_link_id FROM entries WHERE interledger_link_id IS NOT NULL")
            XCTAssertEqual(links.count, 2)
            XCTAssertFalse(links[0].isEmpty)
            XCTAssertEqual(links[0], links[1], "the pair is one thing — that is what the link is for")
        }
    }

    func test_moneyLeavesOneBookAndArrivesInTheOther() throws {
        let q = try twoLedgers()
        try create(q)
        try q.read { db in
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'checking'"), 7000,
                           "Personal is poorer by the amount that left")
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'card'"), 4600,
                           "Travel is richer by the amount that arrived, in its own currency")
        }
    }

    /// D7: the partner's name is stamped at write time, so a row can say where the
    /// money went without the projection ever reaching into another ledger.
    func test_eachHalfNamesThePartner() throws {
        let q = try twoLedgers()
        try create(q)
        try q.read { db in
            let personal = try String.fetchOne(db, sql: "SELECT description FROM entries WHERE ledger_id = 'personal' AND kind = 'interledger'")
            let travel = try String.fetchOne(db, sql: "SELECT description FROM entries WHERE ledger_id = 'travel' AND kind = 'interledger'")
            XCTAssertEqual(personal, "Travel · Travel Card")
            XCTAssertEqual(travel, "Personal · Checking")
        }
    }

    /// The write path and the audit must agree — a shape the writer produces can
    /// never be one the audit calls corrupt, or import would reject our own data.
    func test_theResultPassesTheAudit() throws {
        let q = try twoLedgers()
        try create(q)
        let problems = try Audit.run(on: q)
        XCTAssertTrue(problems.isEmpty, "the writer must not produce shapes the audit rejects: \(problems)")
    }

    /// D5: omitting the received amount derives it from the stored rate.
    func test_receivedAmountDerivesFromTheRateWhenOmitted() throws {
        let q = try twoLedgers()
        try create(q, received: nil)
        // 5000 USD at 1.10 USD-per-EUR ≈ 4545.45 EUR.
        let arrived = try q.read { try Double.fetchOne($0, sql: "SELECT current_balance FROM accounts WHERE id = 'card'") } ?? 0
        XCTAssertEqual(arrived, 4545.45, accuracy: 0.01)
    }

    // MARK: what it refuses

    func test_refusesTwoAccountsInTheSameLedger() throws {
        let q = try twoLedgers()
        try q.write { db in
            try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES ('savings','personal','Savings','savings','USD',0,1,1,1,datetime('now'),datetime('now'))")
        }
        XCTAssertThrowsError(try Apply.apply(dbQueue: q, action: "createInterledgerTransfer", args: Args([
            "fromAccountId": .string("checking"), "toAccountId": .string("savings"),
            "fromAmount": .double(100), "date": .string("2026-08-12"),
        ])), "same-ledger is an ordinary transfer — taking it here would write two entries where one belongs")
    }

    func test_refusesTheSameAccount() throws {
        let q = try twoLedgers()
        XCTAssertThrowsError(try Apply.apply(dbQueue: q, action: "createInterledgerTransfer", args: Args([
            "fromAccountId": .string("checking"), "toAccountId": .string("checking"),
            "fromAmount": .double(100), "date": .string("2026-08-12"),
        ])))
    }

    // MARK: editing and deleting the pair

    func test_deletingEitherHalfRemovesBoth() throws {
        let q = try twoLedgers()
        try create(q)
        let personalId = try q.read { try String.fetchOne($0, sql: "SELECT id FROM entries WHERE ledger_id = 'personal' AND kind = 'interledger'") }!
        try Apply.apply(dbQueue: q, action: "deleteInterledgerTransfer", args: Args(["id": .string(personalId)]))
        try q.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM entries WHERE kind = 'interledger'"), 0,
                           "deleting one side must not leave an orphan claiming money arrived from nowhere")
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'checking'"), 12000,
                           "both books return to where they started")
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'card'"), 0)
        }
    }

    /// #874: a ledger that holds half of a cross-ledger transfer is not deleted.
    /// Deleting it would take its half and leave the other ledger's half naming a
    /// partner that's gone. Refused from either side, and nothing in either ledger
    /// changes.
    func test_deletingALedgerThatHoldsAHalfIsRefusedAndChangesNothing() throws {
        let q = try twoLedgers()
        try create(q)
        let before = try q.read { try Self.snapshot($0) }
        for (id, name) in [("travel", "Travel"), ("personal", "Personal")] {
            XCTAssertThrowsError(try Apply.apply(dbQueue: q, action: "deleteLedger", args: Args(["id": .string(id)]))) {
                let e = $0 as? I18nError
                XCTAssertEqual(e?.code, "error.ledger.hasInterledgerTransfers")
                XCTAssertEqual(e?.params, ["name": name, "count": "1"])
                XCTAssertEqual(e?.message, "\(name) can't be deleted: 1 transfer links it to another ledger. "
                               + "Delete that transfer first. Deleting a transfer removes it from both ledgers.")
            }
        }
        try q.read { db in
            XCTAssertEqual(try Self.snapshot(db), before, "a refused delete leaves both ledgers exactly as they were")
        }
    }

    /// The count is of transfers, not halves: the ledger holds one half of each.
    func test_theRefusalCountsTransfers() throws {
        let q = try twoLedgers()
        try create(q)
        try create(q)
        XCTAssertThrowsError(try Apply.apply(dbQueue: q, action: "deleteLedger", args: Args(["id": .string("travel")]))) {
            let e = $0 as? I18nError
            XCTAssertEqual(e?.params["count"], "2")
            XCTAssertEqual(e?.message, "Travel can't be deleted: 2 transfers link it to other ledgers. "
                           + "Delete those transfers first. Deleting a transfer removes it from both ledgers.")
        }
        try q.read { db in
            XCTAssertEqual(try Ledgers.deleteRefusal(db, ledgerId: "travel")?.params["count"], "2",
                           "the screens ask the same question the delete does")
        }
    }

    /// The way out the message gives works: once the transfer is deleted (both
    /// halves go), the ledger deletes and the other ledger is back where it began.
    func test_afterDeletingTheTransferTheLedgerDeletes() throws {
        let q = try twoLedgers()
        try create(q)
        let half = try q.read { try String.fetchOne($0, sql: "SELECT id FROM entries WHERE ledger_id = 'travel' AND kind = 'interledger'") }!
        try Apply.apply(dbQueue: q, action: "deleteInterledgerTransfer", args: Args(["id": .string(half)]))
        try q.read { XCTAssertNil(try Ledgers.deleteRefusal($0, ledgerId: "travel")) }
        try Apply.apply(dbQueue: q, action: "deleteLedger", args: Args(["id": .string("travel")]))
        try q.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ledgers WHERE id = 'travel'"), 0)
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'checking'"), 12000)
        }
    }

    /// Every entry and posting, so a refused delete can be shown to change nothing.
    private static func snapshot(_ db: Database) throws -> [Row] {
        try Row.fetchAll(db, sql: "SELECT * FROM entries ORDER BY id")
            + Row.fetchAll(db, sql: "SELECT * FROM postings ORDER BY id")
            + Row.fetchAll(db, sql: "SELECT id, current_balance FROM accounts ORDER BY id")
            + Row.fetchAll(db, sql: "SELECT id, is_default FROM ledgers ORDER BY id")
    }

    /// A half whose partner is gone (a file from a build before #874, which let a
    /// ledger delete take one half, or a ledger row removed outside the app) is
    /// still sound on its own. It is an account leg against "money left these
    /// books", so its own book stays true and the audit accepts it; it simply loses
    /// the partner it could name. The app no longer makes one: the test removes the
    /// ledger row directly, below `deleteLedger`'s refusal.
    func test_aHalfWhosePartnerIsGoneStillStandsAndIsValid() throws {
        let q = try twoLedgers()
        try create(q)
        let before = try q.read { try Double.fetchOne($0, sql: "SELECT current_balance FROM accounts WHERE id = 'checking'") }
        try q.write { db in
            try db.execute(sql: "DELETE FROM ledgers WHERE id = 'travel'")
        }
        try q.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM entries WHERE kind = 'interledger'"), 1,
                           "exactly the surviving half remains")
            XCTAssertEqual(try String.fetchOne(db, sql:
                "SELECT ledger_id FROM entries WHERE kind = 'interledger'"), "personal")
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'checking'"), before,
                           "Personal's balance must not move when the partner goes")
            let sum = try Double.fetchOne(db, sql: """
                SELECT ROUND(SUM(amount_base), 2) FROM postings
                 WHERE entry_id = (SELECT id FROM entries WHERE kind = 'interledger')
                """)
            XCTAssertEqual(sum, 0, "the survivor still balances on its own")
        }
        let problems = try Audit.run(on: q)
        XCTAssertTrue(problems.isEmpty,
                      "an orphaned half is a legitimate state, not corruption: \(problems)")
        // Still a transfer this ledger holds, so it still blocks deleting Personal;
        // deleting the row (which takes just itself) clears the way.
        try q.read { db in
            let refusal = try Ledgers.deleteRefusal(db, ledgerId: "personal")
            XCTAssertEqual(refusal?.code, "error.ledger.hasInterledgerTransfers")
            XCTAssertEqual(refusal?.params["count"], "1")
        }
    }

    /// The refusal catches a half however it is marked, as the rule says ("any
    /// entry with kind 'interledger' or an interledger_link_id"). A damaged or
    /// hand-edited file can carry either mark without the other; each such row is
    /// one transfer, counted once.
    func test_theRefusalCatchesAHalfByEitherMark() throws {
        let q = try twoLedgers()
        try q.write { db in
            for (id, kind, link) in [("kind-only", "interledger", nil), ("link-only", "expense", "link-x")] as [(String, String, String?)] {
                try db.execute(sql: """
                    INSERT INTO entries (id,ledger_id,date,description,kind,status,sealed,interledger_link_id,created_at,updated_at)
                    VALUES (?,'travel','2026-08-12','damaged',?,'confirmed',0,?,datetime('now'),datetime('now'))
                    """, arguments: [id, kind, link])
            }
            XCTAssertEqual(try Ledgers.deleteRefusal(db, ledgerId: "travel")?.params["count"], "2",
                           "one for the row marked only by kind, one for the row marked only by link")
        }
    }

    func test_updatingAmountsRewritesBothHalves() throws {
        let q = try twoLedgers()
        try create(q)
        let personalId = try q.read { try String.fetchOne($0, sql: "SELECT id FROM entries WHERE ledger_id = 'personal' AND kind = 'interledger'") }!
        try Apply.apply(dbQueue: q, action: "updateInterledgerTransfer", args: Args([
            "id": .string(personalId), "fromAmount": .double(6000), "toAmount": .double(5500),
        ]))
        try q.read { db in
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'checking'"), 6000)
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'card'"), 5500)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM entries WHERE kind = 'interledger'"), 2,
                           "still exactly one pair")
            let links = try String.fetchAll(db, sql: "SELECT DISTINCT interledger_link_id FROM entries WHERE interledger_link_id IS NOT NULL")
            XCTAssertEqual(links.count, 1, "the pair keeps its identity across an edit")
        }
        XCTAssertTrue(try Audit.run(on: q).isEmpty, "an edited pair must still be well-formed")
    }

    /// The app addresses a row by its `Tx.id`, which is the account leg's POSTING id.
    /// Edit and delete took only entry ids, so every edit from the Edit sheet failed
    /// with "Not a cross-ledger transfer" and a delete silently did nothing.
    func test_editAndDeleteAcceptThePostingIdTheAppSends() throws {
        let q = try twoLedgers()
        try create(q)
        // Re-read after each write, as the app does after reprojecting: a re-amount
        // rebuilds the legs under new posting ids.
        func postingId() throws -> String {
            try q.read { try String.fetchOne($0, sql: """
                SELECT p.id FROM postings p JOIN entries e ON e.id = p.entry_id
                 WHERE e.ledger_id = 'personal' AND e.kind = 'interledger' AND p.account_id IS NOT NULL
                """) }!
        }
        try Apply.apply(dbQueue: q, action: "updateInterledgerTransfer", args: Args([
            "id": .string(try postingId()), "fromAmount": .double(6000), "toAmount": .double(5500),
        ]))
        try q.read { db in
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'checking'"), 6000)
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'card'"), 5500)
        }
        try Apply.apply(dbQueue: q, action: "deleteInterledgerTransfer", args: Args(["id": .string(try postingId())]))
        try q.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM entries WHERE kind = 'interledger'"), 0)
        }
    }

    // MARK: editing a pair whose account is not in its ledger's base currency

    /// Personal (USD) pays from an SGD account, so that half's account leg has a
    /// native amount (SGD) and a different base amount (USD). Travel is as above.
    private func foreignSideLedgers() throws -> DatabaseQueue {
        let q = try twoLedgers()
        try q.write { db in
            try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES ('sgd','personal','SGD Savings','cash','SGD',0,1,1,1,datetime('now'),datetime('now'))")
            try db.execute(sql: "INSERT INTO exchange_rates (date,currency,rate) VALUES ('2026-08-12','SGD',0.75)")
            try Entries.postOpening(db, ledgerId: "personal", accountId: "sgd",
                                    amount: 10000, date: "2026-01-01")
        }
        try Apply.apply(dbQueue: q, action: "createInterledgerTransfer", args: Args([
            "fromAccountId": .string("sgd"), "toAccountId": .string("card"),
            "fromAmount": .double(1000), "toAmount": .double(600), "date": .string("2026-08-12"),
        ]))
        return q
    }

    private func personalHalf(_ q: DatabaseQueue) throws -> String {
        try q.read { try String.fetchOne($0, sql: "SELECT id FROM entries WHERE ledger_id = 'personal' AND kind = 'interledger'") }!
    }

    private func fxLegCount(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM postings p JOIN categories c ON c.id = p.category_id
              JOIN entries e ON e.id = p.entry_id
             WHERE c.system = 'fx' AND e.kind = 'interledger'
            """) ?? -1
    }

    /// The audit's repro: 1000 SGD edited to 2000 booked the equity leg at the
    /// SGD figure (2000) against an account leg worth 1500 USD, and the gap
    /// surfaced as a −500 FX leg nobody caused.
    func test_editingAForeignCurrencySideInventsNoFxLeg() throws {
        let q = try foreignSideLedgers()
        try Apply.apply(dbQueue: q, action: "updateInterledgerTransfer", args: Args([
            "id": .string(try personalHalf(q)), "fromAmount": .double(2000), "toAmount": .double(1200),
        ]))
        try q.read { db in
            XCTAssertEqual(try fxLegCount(db), 0, "an amount edit is not an FX gain or loss")
            let eq = try Double.fetchOne(db, sql: """
                SELECT p.amount_base FROM postings p JOIN entries e ON e.id = p.entry_id
                 WHERE e.ledger_id = 'personal' AND e.kind = 'interledger' AND p.account_id IS NULL
                """)
            XCTAssertEqual(eq, 1500, "the equity leg mirrors the account leg's BASE value (2000 SGD × 0.75)")
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'sgd'"), 8000)
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'card'"), 1200)
        }
        XCTAssertTrue(try Audit.run(on: q).isEmpty)
    }

    /// Only one side given: the other follows the transfer's own implied rate
    /// (600 / 1000), not today's market rate and not "unchanged".
    func test_editingOneSideScalesTheOtherByTheImpliedRate() throws {
        let q = try foreignSideLedgers()
        try Apply.apply(dbQueue: q, action: "updateInterledgerTransfer", args: Args([
            "id": .string(try personalHalf(q)), "fromAmount": .double(2000),
        ]))
        try q.read { db in
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'card'"), 1200)
            XCTAssertEqual(try fxLegCount(db), 0)
        }
        XCTAssertTrue(try Audit.run(on: q).isEmpty)
    }

    /// The Edit sheet always resends both amounts. A date-only edit must leave
    /// the amounts and legs as they were, and move BOTH halves.
    func test_aDateOnlyEditLeavesTheLegsAlone() throws {
        let q = try foreignSideLedgers()
        try Apply.apply(dbQueue: q, action: "updateInterledgerTransfer", args: Args([
            "id": .string(try personalHalf(q)), "fromAmount": .double(1000), "toAmount": .double(600),
            "date": .string("2026-08-13"), "time": .string("09:30"),
        ]))
        try q.read { db in
            XCTAssertEqual(try fxLegCount(db), 0)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT DISTINCT date FROM entries WHERE kind = 'interledger'"), ["2026-08-13"])
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'sgd'"), 9000)
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'card'"), 600)
        }
        XCTAssertTrue(try Audit.run(on: q).isEmpty)
    }

    /// No amounts at all: the header still reaches both halves — it used to
    /// reach neither, because a half without a new amount was skipped outright.
    func test_aNoteOnlyEditReachesBothHalves() throws {
        let q = try foreignSideLedgers()
        try Apply.apply(dbQueue: q, action: "updateInterledgerTransfer", args: Args([
            "id": .string(try personalHalf(q)), "note": .string("trip float"),
        ]))
        try q.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT notes FROM entries WHERE kind = 'interledger'"),
                           ["trip float", "trip float"])
            XCTAssertEqual(try fxLegCount(db), 0)
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'card'"), 600)
        }
        XCTAssertTrue(try Audit.run(on: q).isEmpty)
    }
}
