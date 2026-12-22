import XCTest
import GRDB
@testable import FinchCore

/// Confirming a transfer between two ledgers (finch#1044). It is stored as two
/// linked halves; confirming either one, through any confirming action, confirms
/// both, so money never leaves one ledger without arriving in the other. The web
/// half is `confirm-interledger.test.ts`.
final class ConfirmInterledgerTests: XCTestCase {

    /// Which half the user is looking at.
    private enum Side: CaseIterable {
        case out, `in`
        var ledger: String { self == .out ? "personal" : "travel" }
        var account: String { self == .out ? "checking" : "card" }
        var amount: Double { self == .out ? -100 : 92.5 }
        var other: Side { self == .out ? .in : .out }
    }
    private struct Half: Equatable {
        let entryId, postingId, status, description: String
        let confirmedAt, counterpartyId: String?
    }
    private struct Pair: Equatable {
        let link: String
        let out, `in`: Half
        subscript(_ side: Side) -> Half { side == .out ? out : self.in }
        var statuses: [String] { [out.status, self.in.status] }
    }

    /// Personal (USD) and Travel (EUR), each with an account in its own base
    /// currency and a real opening balance.
    private func twoLedgers() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { db in
            for (id, base, isDefault) in [("personal", "USD", 1), ("travel", "EUR", 0)] {
                try db.execute(sql: "INSERT INTO ledgers (id,name,base_currency,is_default,created_at,updated_at) VALUES (?,?,?,?,datetime('now'),datetime('now'))",
                               arguments: [id, id.capitalized, base, isDefault])
            }
            for (id, ledger, currency) in [("checking", "personal", "USD"), ("savings", "personal", "USD"),
                                           ("card", "travel", "EUR"), ("yen", "travel", "JPY")] {
                try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES (?,?,?,'cash',?,0,0,1,1,datetime('now'),datetime('now'))",
                               arguments: [id, ledger, id.capitalized, currency])
            }
            for (currency, rate) in [("EUR", 1.10), ("JPY", 0.0065)] {
                try db.execute(sql: "INSERT INTO exchange_rates (date,currency,rate) VALUES ('2026-01-01',?,?)", arguments: [currency, rate])
            }
            try db.execute(sql: "INSERT INTO counterparties (id,name,is_verified,created_at,updated_at) VALUES ('cp1','Wise',1,datetime('now'),datetime('now'))")
            try Entries.postOpening(db, ledgerId: "personal", accountId: "checking", amount: 1000, date: "2026-01-01")
            try Entries.postOpening(db, ledgerId: "travel", accountId: "card", amount: 500, date: "2026-01-01")
        }
        return q
    }

    /// A pending transfer from Personal's Checking to an account in Travel.
    private func pendingPair(_ q: DatabaseQueue, to account: String = "card", received: Double = 92.5,
                             date: String = "2026-05-20") throws -> Pair {
        try apply(q, "createInterledgerTransfer", [
            "fromAccountId": .string("checking"), "toAccountId": .string(account), "fromAmount": .double(100),
            "toAmount": .double(received), "date": .string(date), "status": .string("pending"),
        ])
        let link = try q.read { db in try String.fetchOne(db, sql:
            "SELECT interledger_link_id FROM entries WHERE interledger_link_id IS NOT NULL ORDER BY rowid DESC LIMIT 1")! }
        return try pair(q, link)
    }

    private func pair(_ q: DatabaseQueue, _ link: String) throws -> Pair {
        try q.read { db in
            func half(_ sign: String) throws -> Half {
                let r = try XCTUnwrap(Row.fetchOne(db, sql: """
                    SELECT e.id, p.id AS pid, e.status, e.description, e.confirmed_at, e.counterparty_id
                      FROM entries e JOIN postings p ON p.entry_id = e.id AND p.account_id IS NOT NULL
                     WHERE e.interledger_link_id = ? AND p.amount \(sign) 0
                    """, arguments: [link]))
                return Half(entryId: r["id"], postingId: r["pid"], status: r["status"], description: r["description"],
                            confirmedAt: r["confirmed_at"], counterpartyId: r["counterparty_id"])
            }
            return Pair(link: link, out: try half("<"), in: try half(">"))
        }
    }

    private func apply(_ q: DatabaseQueue, _ action: String, _ args: [String: JSONValue]) throws {
        try Apply.apply(dbQueue: q, action: action, args: Args(args))
    }
    private func balance(_ q: DatabaseQueue, _ account: String) throws -> Double {
        try q.read { db in try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = ?", arguments: [account])! }
    }
    private func status(_ q: DatabaseQueue, _ entryId: String) throws -> String? {
        try q.read { db in try String.fetchOne(db, sql: "SELECT status FROM entries WHERE id = ?", arguments: [entryId]) }
    }

    /// Both halves confirmed, each account moved by its own amount, both ledgers' audits clean.
    private func assertBothMoved(_ q: DatabaseQueue, _ pair: Pair, _ name: String,
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        let now = try self.pair(q, pair.link)
        XCTAssertEqual(now.statuses, ["confirmed", "confirmed"], name, file: file, line: line)
        XCTAssertNotNil(now.out.confirmedAt, name, file: file, line: line)
        XCTAssertNotNil(now.in.confirmedAt, name, file: file, line: line)
        XCTAssertEqual(try balance(q, "checking"), 900, accuracy: 0.001, name, file: file, line: line)
        XCTAssertEqual(try balance(q, "card"), 592.5, accuracy: 0.001, name, file: file, line: line)
        XCTAssertEqual(try Audit.run(on: q).count, 0, name, file: file, line: line)
    }

    /// Every way to confirm the half on `side`.
    private func eachAction(_ body: (_ name: String, _ side: Side,
                                     _ confirm: (DatabaseQueue, Pair) throws -> Void) throws -> Void) throws {
        for side in Side.allCases {
            try body("confirmTransaction, \(side)", side) { q, p in
                try self.apply(q, "confirmTransaction", ["id": .string(p[side].postingId)])
            }
            try body("confirmTransaction by entry id, \(side)", side) { q, p in
                try self.apply(q, "confirmTransaction", ["id": .string(p[side].entryId)])
            }
            try body("confirmPendingWithMerchant, \(side)", side) { q, p in
                try self.apply(q, "confirmPendingWithMerchant", ["id": .string(p[side].postingId)])
            }
            try body("confirmAllPending, \(side)", side) { q, _ in
                try self.apply(q, "confirmAllPending", ["ledgerId": .string(side.ledger)])
            }
            try body("confirmAllPending with dueAsOf, \(side)", side) { q, _ in
                try self.apply(q, "confirmAllPending", ["ledgerId": .string(side.ledger), "dueAsOf": .string("2026-05-20")])
            }
        }
    }

    func test_eitherSideConfirmsBoth() throws {
        try eachAction { name, _, confirm in
            let q = try twoLedgers()
            let p = try pendingPair(q)
            XCTAssertEqual(try balance(q, "checking"), 1000, name)
            XCTAssertEqual(try balance(q, "card"), 500, name)
            try confirm(q, p)
            try assertBothMoved(q, p, name)
        }
    }

    /// What confirming one half used to leave behind: the confirmed half is left as it was.
    func test_anOtherHalfAlreadyConfirmedIsLeftAlone() throws {
        try eachAction { name, side, confirm in
            let q = try twoLedgers()
            let p = try pendingPair(q)
            try q.write { db in
                try db.execute(sql: "UPDATE entries SET status = 'confirmed', confirmed_at = '2026-05-21T00:00:00Z' WHERE id = ?",
                               arguments: [p[side.other].entryId])
                try Entries.recomputeAccountFromPostings(db, side.other.account)
            }
            try confirm(q, p)
            try assertBothMoved(q, p, name)
            XCTAssertEqual(try pair(q, p.link)[side.other].confirmedAt, "2026-05-21T00:00:00Z", name)
        }
    }

    func test_aMissingOtherHalfIsNoError() throws {
        try eachAction { name, side, confirm in
            let q = try twoLedgers()
            let p = try pendingPair(q)
            try q.write { db in try db.execute(sql: "DELETE FROM entries WHERE id = ?", arguments: [p[side.other].entryId]) }
            try confirm(q, p)
            XCTAssertEqual(try status(q, p[side].entryId), "confirmed", name)
            XCTAssertEqual(try balance(q, side.account), (side == .out ? 1000 : 500) + side.amount, accuracy: 0.001, name)
            XCTAssertEqual(try balance(q, side.other.account), side == .out ? 500 : 1000, accuracy: 0.001, name)
            XCTAssertEqual(try Audit.run(on: q).count, 0, name)
        }
    }

    func test_confirmingAConfirmedHalfStillConfirmsAPendingOther() throws {
        let q = try twoLedgers()
        let p = try pendingPair(q)
        try q.write { db in
            try db.execute(sql: "UPDATE entries SET status = 'confirmed', confirmed_at = '2026-05-21T00:00:00Z' WHERE id = ?",
                           arguments: [p.out.entryId])
        }
        try apply(q, "confirmTransaction", ["id": .string(p.out.postingId)])
        try assertBothMoved(q, p, "from the confirmed half")
        let first = try pair(q, p.link)
        XCTAssertEqual(first.out.confirmedAt, "2026-05-21T00:00:00Z")

        try apply(q, "confirmTransaction", ["id": .string(p.in.postingId)])
        XCTAssertEqual(try pair(q, p.link), first, "confirming again changes nothing")
    }

    /// An account whose currency is not its ledger's base moves by its own amount.
    func test_foreignCurrencyAccount() throws {
        let q = try twoLedgers()
        let p = try pendingPair(q, to: "yen", received: 15000)
        try apply(q, "confirmTransaction", ["id": .string(p.out.postingId)])
        XCTAssertEqual(try balance(q, "checking"), 900, accuracy: 0.001)
        XCTAssertEqual(try balance(q, "yen"), 15000, accuracy: 0.001)
        XCTAssertEqual(try Audit.run(on: q).count, 0)
    }

    func test_merchantGoesOnTheChosenHalfOnly() throws {
        for (args, name, linked) in [(["counterpartyId": JSONValue.string("cp1")], "Wise", true),
                                     (["newCounterpartyName": .string("Remit")], "Remit", false)] {
            for side in Side.allCases {
                let q = try twoLedgers()
                let p = try pendingPair(q)
                try apply(q, "confirmPendingWithMerchant", args.merging(["id": .string(p[side].postingId)]) { a, _ in a })
                let now = try pair(q, p.link)
                XCTAssertEqual(now.statuses, ["confirmed", "confirmed"])
                XCTAssertEqual(now[side].description, name)
                if linked { XCTAssertEqual(now[side].counterpartyId, "cp1") } else { XCTAssertNotNil(now[side].counterpartyId) }
                XCTAssertEqual(now[side.other].description, p[side.other].description, "the other half keeps its name")
                XCTAssertNil(now[side.other].counterpartyId)
            }
        }
    }

    // MARK: confirmAllPending

    private func addPending(_ q: DatabaseQueue, _ ledger: String, _ account: String, _ name: String, _ date: String) throws {
        try apply(q, "addTransaction", [
            "ledgerId": .string(ledger), "accountId": .string(account), "amount": .double(-10), "merchant": .string(name),
            "date": .string(date), "status": .string("pending"), "skipRules": .bool(true),
        ])
    }
    private func statusOf(_ q: DatabaseQueue, _ description: String) throws -> String? {
        try q.read { db in try String.fetchOne(db, sql: "SELECT status FROM entries WHERE description = ?", arguments: [description]) }
    }

    func test_confirmAllPending_reachesTheOtherLedgerOnlyForLinkedHalves() throws {
        let q = try twoLedgers()
        try addPending(q, "travel", "yen", "Theirs", "2026-05-20")
        let p = try pendingPair(q)
        try apply(q, "confirmAllPending", ["ledgerId": .string("personal")])
        try assertBothMoved(q, p, "confirm all")
        XCTAssertEqual(try statusOf(q, "Theirs"), "pending")
        XCTAssertEqual(try balance(q, "yen"), 0)
    }

    /// A half this ledger confirmed earlier is not a row being confirmed now.
    func test_confirmAllPending_ignoresHalvesAlreadyConfirmedHere() throws {
        let q = try twoLedgers()
        let p = try pendingPair(q)
        try q.write { db in try db.execute(sql: "UPDATE entries SET status = 'confirmed' WHERE id = ?", arguments: [p.out.entryId]) }
        try apply(q, "confirmAllPending", ["ledgerId": .string("personal")])
        XCTAssertEqual(try status(q, p.in.entryId), "pending")
    }

    func test_dueAsOf_leavesLaterRowsPending() throws {
        let q = try twoLedgers()
        try addPending(q, "personal", "savings", "Due", "2026-05-25")
        try addPending(q, "personal", "savings", "Later", "2026-05-26")
        let later = try pendingPair(q, date: "2026-06-20")
        try apply(q, "confirmAllPending", ["ledgerId": .string("personal"), "dueAsOf": .string("2026-05-25")])
        XCTAssertEqual(try statusOf(q, "Due"), "confirmed")
        XCTAssertEqual(try statusOf(q, "Later"), "pending")
        XCTAssertEqual(try pair(q, later.link).statuses, ["pending", "pending"])
        XCTAssertEqual(try balance(q, "savings"), -10)
        XCTAssertEqual(try balance(q, "checking"), 1000)
        XCTAssertEqual(try balance(q, "card"), 500)
    }

    /// The row being confirmed decides, not the other half's date. The halves carry
    /// one date; two can only differ in a file written elsewhere.
    func test_dueAsOf_followsTheRowBeingConfirmed() throws {
        let q = try twoLedgers()
        let p = try pendingPair(q)
        try q.write { db in try db.execute(sql: "UPDATE entries SET date = '2026-06-20' WHERE id = ?", arguments: [p.in.entryId]) }
        try apply(q, "confirmAllPending", ["ledgerId": .string("travel"), "dueAsOf": .string("2026-05-25")])
        XCTAssertEqual(try pair(q, p.link).statuses, ["pending", "pending"])
        try apply(q, "confirmAllPending", ["ledgerId": .string("personal"), "dueAsOf": .string("2026-05-25")])
        try assertBothMoved(q, p, "from the due half")
    }

    /// Refused, not read as "no day given", which would confirm everything.
    func test_dueAsOf_thatIsNotARealDayIsRefused() throws {
        let q = try twoLedgers()
        try addPending(q, "personal", "savings", "Due", "2026-05-25")
        for day in ["", "today", "2026-05-25T00:00", "9999-99-99", "2026-02-30", "2026-00-10", "2025-02-29"] {
            XCTAssertThrowsError(try apply(q, "confirmAllPending", ["ledgerId": .string("personal"), "dueAsOf": .string(day)]), day) {
                XCTAssertEqual(($0 as? I18nError)?.code, "error.invalidArgs", day)
            }
        }
        for day in [JSONValue.int(20260525), .bool(true), .array([.string("2026-05-25")])] {
            XCTAssertThrowsError(try apply(q, "confirmAllPending", ["ledgerId": .string("personal"), "dueAsOf": day]), "\(day)") {
                XCTAssertEqual(($0 as? I18nError)?.code, "error.invalidArgs", "\(day)")
            }
        }
        XCTAssertEqual(try statusOf(q, "Due"), "pending")
        try apply(q, "confirmAllPending", ["ledgerId": .string("personal"), "dueAsOf": .string("2028-02-29")])
        XCTAssertEqual(try statusOf(q, "Due"), "confirmed", "a leap day is a real day")
    }

    // MARK: Set pending (updateTransaction with a status)

    private func setStatus(_ q: DatabaseQueue, _ half: Half, _ status: String, _ more: [String: JSONValue] = [:]) throws {
        try apply(q, "updateTransaction", ["id": .string(half.postingId),
                                           "patch": .object(more.merging(["status": .string(status)]) { a, _ in a })])
    }

    /// Confirm, then "Set pending" from either side: both ledgers are back where they were.
    func test_setPendingUndoesConfirmInBothLedgers() throws {
        for confirmed in Side.allCases {
            for undone in Side.allCases {
                let name = "confirmed from \(confirmed), set pending from \(undone)"
                let q = try twoLedgers()
                let p = try pendingPair(q)
                try apply(q, "confirmTransaction", ["id": .string(p[confirmed].postingId)])
                try assertBothMoved(q, p, name)

                try setStatus(q, p[undone], "pending")

                XCTAssertEqual(try pair(q, p.link), p, "both halves are as they were before confirming: \(name)")
                XCTAssertEqual(try balance(q, "checking"), 1000, accuracy: 0.001, name)
                XCTAssertEqual(try balance(q, "card"), 500, accuracy: 0.001, name)
                XCTAssertEqual(try Audit.run(on: q).count, 0, name)
            }
        }
    }

    func test_setPending_foreignCurrencyAccount() throws {
        for side in Side.allCases {
            let q = try twoLedgers()
            let p = try pendingPair(q, to: "yen", received: 15000)
            try apply(q, "confirmTransaction", ["id": .string(p.out.postingId)])
            XCTAssertEqual(try balance(q, "yen"), 15000, accuracy: 0.001)
            try setStatus(q, p[side], "pending")
            XCTAssertEqual(try balance(q, "checking"), 1000, accuracy: 0.001)
            XCTAssertEqual(try balance(q, "yen"), 0, accuracy: 0.001)
            XCTAssertEqual(try Audit.run(on: q).count, 0)
        }
    }

    func test_setPending_withTheOtherHalfMissing() throws {
        for side in Side.allCases {
            let q = try twoLedgers()
            let p = try pendingPair(q)
            try q.write { db in try db.execute(sql: "DELETE FROM entries WHERE id = ?", arguments: [p[side.other].entryId]) }
            try apply(q, "confirmTransaction", ["id": .string(p[side].postingId)])
            try setStatus(q, p[side], "pending")
            XCTAssertEqual(try status(q, p[side].entryId), "pending")
            XCTAssertEqual(try balance(q, "checking"), 1000, accuracy: 0.001)
            XCTAssertEqual(try balance(q, "card"), 500, accuracy: 0.001)
            XCTAssertEqual(try Audit.run(on: q).count, 0)
        }
    }

    /// The other direction of the same edit, and a pair whose halves differ.
    func test_statusEditConfirmsBothHalvesToo() throws {
        for side in Side.allCases {
            let q = try twoLedgers()
            let p = try pendingPair(q)
            try setStatus(q, p[side], "confirmed")
            try assertBothMoved(q, p, "\(side)")

            try q.write { db in
                try db.execute(sql: "UPDATE entries SET status = 'pending', confirmed_at = NULL WHERE id = ?", arguments: [p[side].entryId])
                try Entries.recomputeAccountFromPostings(db, side.account)
            }
            try setStatus(q, p[side], "pending")
            XCTAssertEqual(try pair(q, p.link).statuses, ["pending", "pending"], "already pending here, still confirmed there")
            XCTAssertEqual(try balance(q, side.other.account), side == .out ? 500 : 1000, accuracy: 0.001)
        }
    }

    /// Only the status crosses over: every other field still changes the named half alone.
    func test_otherFieldsChangeOnlyTheNamedHalf() throws {
        func header(_ q: DatabaseQueue, _ id: String) throws -> Row {
            try q.read { db in try XCTUnwrap(Row.fetchOne(db, sql: "SELECT date, time, description, notes, counterparty_id, status, confirmed_at FROM entries WHERE id = ?", arguments: [id])) }
        }
        let fields: [String: JSONValue] = ["note": .string("hello"), "merchant": .string("Wise"), "time": .string("08:00"), "date": .string("2026-05-22")]
        let q = try twoLedgers()
        let p = try pendingPair(q)
        try apply(q, "confirmTransaction", ["id": .string(p.out.postingId)])
        let other = try header(q, p.in.entryId)

        try apply(q, "updateTransaction", ["id": .string(p.out.postingId), "patch": .object(fields)])
        XCTAssertEqual(try header(q, p.in.entryId), other, "no status in the patch: the other half is untouched")
        XCTAssertEqual(try pair(q, p.link).statuses, ["confirmed", "confirmed"])

        try setStatus(q, p.out, "pending", ["note": .string("again")])
        let mine = try header(q, p.out.entryId), theirs = try header(q, p.in.entryId)
        XCTAssertEqual(mine["notes"], "again")
        XCTAssertEqual(mine["description"], "Wise")
        XCTAssertEqual(theirs["status"], "pending")
        for column in ["date", "time", "description", "notes", "counterparty_id"] {
            XCTAssertEqual(theirs[column] as String?, other[column] as String?, column)
        }
    }

    /// An ordinary transfer, and an ordinary row, still change only themselves.
    func test_setPending_onOrdinaryRows() throws {
        let q = try twoLedgers()
        let p = try pendingPair(q)
        try apply(q, "confirmTransaction", ["id": .string(p.out.postingId)])
        try addPending(q, "personal", "savings", "Lunch", "2026-05-20")
        let lunch = try q.read { db in try String.fetchOne(db, sql: "SELECT id FROM entries WHERE description = 'Lunch'")! }
        for status in ["confirmed", "pending"] {
            try apply(q, "updateTransaction", ["id": .string(lunch), "patch": .object(["status": .string(status)])])
            XCTAssertEqual(try statusOf(q, "Lunch"), status)
            XCTAssertEqual(try balance(q, "savings"), status == "confirmed" ? -10 : 0, accuracy: 0.001)
        }
        try assertBothMoved(q, p, "the pair is untouched")
    }

    // MARK: links no app writes, pinned as they behave today

    /// Everything that carries the link is confirmed, and set pending, together.
    func test_aLinkSharedByMoreThanTwoEntries() throws {
        for side in Side.allCases {
            let q = try twoLedgers()
            let p = try pendingPair(q)
            try addPending(q, "travel", "yen", "Third", "2026-05-20")
            try addPending(q, "travel", "yen", "Unlinked", "2026-05-20")
            try q.write { db in try db.execute(sql: "UPDATE entries SET interledger_link_id = ? WHERE description = 'Third'", arguments: [p.link]) }
            let third = { try self.statusOf(q, "Third") }

            try apply(q, "confirmTransaction", ["id": .string(p[side].postingId)])
            XCTAssertEqual([try status(q, p.out.entryId), try status(q, p.in.entryId), try third()], ["confirmed", "confirmed", "confirmed"])
            XCTAssertEqual(try balance(q, "checking"), 900, accuracy: 0.001)
            XCTAssertEqual(try balance(q, "card"), 592.5, accuracy: 0.001)
            XCTAssertEqual(try balance(q, "yen"), -10, accuracy: 0.001)

            try setStatus(q, p[side], "pending")
            XCTAssertEqual([try status(q, p.out.entryId), try status(q, p.in.entryId), try third()], ["pending", "pending", "pending"])
            XCTAssertEqual(try balance(q, "yen"), 0, accuracy: 0.001)

            try apply(q, "confirmAllPending", ["ledgerId": .string("personal")])
            XCTAssertEqual([try status(q, p.out.entryId), try status(q, p.in.entryId), try third()], ["confirmed", "confirmed", "confirmed"])
            XCTAssertEqual(try statusOf(q, "Unlinked"), "pending")
            XCTAssertEqual(try Audit.run(on: q).count, 0)
        }
    }

    func test_aLinkInsideASingleLedger() throws {
        let actions: [(String, [String: JSONValue])] = [
            ("confirmTransaction", [:]), ("confirmPendingWithMerchant", [:]),
            ("confirmAllPending", ["ledgerId": .string("personal"), "dueAsOf": .string("2026-05-20")]),
        ]
        for (action, args) in actions {
            let q = try twoLedgers()
            try addPending(q, "personal", "checking", "One", "2026-05-20")
            try addPending(q, "personal", "savings", "Two", "2026-06-20")
            try addPending(q, "personal", "savings", "Unlinked", "2026-06-20")
            try q.write { db in try db.execute(sql: "UPDATE entries SET interledger_link_id = 'same' WHERE description IN ('One', 'Two')") }
            let one = try q.read { db in try String.fetchOne(db, sql: "SELECT id FROM entries WHERE description = 'One'")! }

            try apply(q, action, args.isEmpty ? ["id": .string(one)] : args)

            XCTAssertEqual([try statusOf(q, "One"), try statusOf(q, "Two"), try statusOf(q, "Unlinked")],
                           ["confirmed", "confirmed", "pending"], action)
            XCTAssertEqual(try balance(q, "checking"), 990, accuracy: 0.001, action)
            XCTAssertEqual(try balance(q, "savings"), -10, accuracy: 0.001, action)
            XCTAssertEqual(try Audit.run(on: q).count, 0, action)

            // These are ordinary rows, not halves (`kind`), so a status edit stays with one.
            try apply(q, "updateTransaction", ["id": .string(one), "patch": .object(["status": .string("pending")])])
            XCTAssertEqual([try statusOf(q, "One"), try statusOf(q, "Two")], ["pending", "confirmed"], action)
        }
    }

    // MARK: everything else as before

    func test_anOrdinaryTransferConfirmsItsOwnLegsOnly() throws {
        let q = try twoLedgers()
        let p = try pendingPair(q)
        try apply(q, "createTransfer", ["fromAccountId": .string("checking"), "toAccountId": .string("savings"),
                                        "fromAmount": .double(40), "date": .string("2026-05-20")])
        let id = try q.read { db in try String.fetchOne(db, sql: "SELECT id FROM entries WHERE kind = 'transfer'")! }
        try apply(q, "updateTransaction", ["id": .string(id), "patch": .object(["status": .string("pending")])])
        XCTAssertEqual(try balance(q, "savings"), 0)

        try apply(q, "confirmTransaction", ["id": .string(id)])

        XCTAssertEqual(try balance(q, "checking"), 960, accuracy: 0.001)
        XCTAssertEqual(try balance(q, "savings"), 40, accuracy: 0.001)
        XCTAssertEqual(try balance(q, "card"), 500)
        XCTAssertEqual(try pair(q, p.link).statuses, ["pending", "pending"])
        XCTAssertEqual(try Audit.run(on: q).count, 0)
    }
}
