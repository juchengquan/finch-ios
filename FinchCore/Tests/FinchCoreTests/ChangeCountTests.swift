import XCTest
import GRDB
@testable import FinchCore

/// What counts as a user change (plans/2026-12-15-contract-and-versions-design.md §7.2), through
/// FinchCore's dispatcher: only the handler's own rows count, once per action, and only when the
/// origin is the user. The web's `change-count.test.ts` runs the same rules through /api/mutate.
final class ChangeCountTests: XCTestCase {
    private func seeded() throws -> DatabaseQueue {
        let q = try TestSeed.base()
        try q.write { db in
            try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES ('a2','l1','Bank','cash','USD',0,0,1,1,datetime('now'),datetime('now'))")
        }
        return q
    }

    private func count(_ q: DatabaseQueue) throws -> Int {
        try q.read { try Int.fetchOne($0, sql: "SELECT change_count FROM db_metadata")! }
    }

    /// A monthly template set to add itself, from 2026-01-15.
    private func scheduleDue(_ q: DatabaseQueue) throws {
        try Apply.apply(dbQueue: q, action: "createScheduled", args: Args([
            "id": .string("s1"), "ledgerId": .string("l1"), "name": .string("Rent"), "type": .string("expense"),
            "amount": .double(100), "frequency": .string("monthly"), "dayOfMonth": .int(15),
            "accountId": .string("a1"), "startDate": .string("2026-01-15"), "autoPost": .bool(true),
        ]))
    }

    func test_aNewLedger_startsAtZero() throws {
        XCTAssertEqual(try count(try seeded()), 0)
    }

    func test_everyActionFamily_countsExactlyOne_preferenceWritesIncluded() throws {
        let q = try seeded()
        let families: [(String, [String: JSONValue])] = [
            ("createAccount", ["id": .string("wallet"), "ledgerId": .string("l1"), "name": .string("Wallet"), "type": .string("cash"), "currency": .string("USD")]),
            ("addTransaction", ["ledgerId": .string("l1"), "accountId": .string("a1"), "amount": .double(-5),
                                "merchant": .string("Shop"), "date": .string("2026-06-01"), "skipRules": .bool(true)]),
            ("createCategory", ["ledgerId": .string("l1"), "name": .string("Hobbies"), "type": .string("expense")]),
            ("createCounterparty", ["id": .string("cp-grocer"), "name": .string("Grocer")]),
            ("createTag", ["id": .string("t-trip"), "ledgerId": .string("l1"), "name": .string("trip")]),
            ("createBudget", ["id": .string("b-food"), "ledgerId": .string("l1"), "name": .string("Food"), "amount": .double(50)]),
            ("createLedger", ["id": .string("travel"), "name": .string("Travel"), "base": .string("EUR")]),
            ("setDisplayCurrency", ["ledgerId": .string("l1"), "currency": .string("EUR")]),
            ("setMobileTabIds", ["ids": .array([.string("home"), .string("transactions")])]),
            ("setBackupFrequency", ["frequencyMs": .double(3_600_000)]),
        ]
        for (action, args) in families {
            let before = try count(q)
            try Apply.apply(dbQueue: q, action: action, args: Args(args))
            XCTAssertEqual(try count(q) - before, 1, action)
        }
        // The id- and count-returning entry points count the same way.
        var before = try count(q)
        _ = try Apply.applyReturningId(dbQueue: q, action: "createTag", args: Args(["id": .string("t-id"), "ledgerId": .string("l1"), "name": .string("id")]))
        XCTAssertEqual(try count(q) - before, 1)
        before = try count(q)
        _ = try Apply.applyReturningCount(dbQueue: q, action: "createTag", args: Args(["id": .string("t-n"), "ledgerId": .string("l1"), "name": .string("n")]))
        XCTAssertEqual(try count(q) - before, 1)
    }

    func test_aUserActionThatChangesNothing_doesNotCount() throws {
        let q = try seeded()
        // The day's first run moves the generator's mark, which is a change; the next
        // one finds nothing to do.
        try Apply.apply(dbQueue: q, action: "generateDueScheduled", args: Args(["today": .string("2026-06-01")]))
        let before = try count(q)
        try Apply.apply(dbQueue: q, action: "bulkRecategorize", args: Args(["ids": .array([]), "categoryId": .null]))
        try Apply.apply(dbQueue: q, action: "generateDueScheduled", args: Args(["today": .string("2026-06-01")]))
        XCTAssertEqual(try count(q), before)
    }

    func test_aUserActionThatFails_isRolledBack_countAndAll() throws {
        let q = try seeded()
        let before = try count(q)
        XCTAssertThrowsError(try Apply.apply(dbQueue: q, action: "addTransaction", args: Args([
            "ledgerId": .string("nope"), "accountId": .string("nope"), "amount": .double(1),
            "merchant": .string("x"), "date": .string("2026-06-01")])))
        XCTAssertEqual(try count(q), before)
    }

    func test_anAmbientWrite_changesRows_andCountsNothing() throws {
        let q = try seeded()
        let before = try count(q)
        try Apply.apply(dbQueue: q, action: "setExchangeRate", args: Args([
            "date": .string("2026-06-01"), "currency": .string("EUR"), "rate": .double(0.9), "source": .string("frankfurter")]),
                        origin: .ambient)
        XCTAssertEqual(try q.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM exchange_rates WHERE currency = 'EUR'") }, 1)
        XCTAssertEqual(try count(q), before)
        // The same rate typed in by the user counts.
        try Apply.apply(dbQueue: q, action: "setExchangeRate", args: Args([
            "date": .string("2026-06-02"), "currency": .string("EUR"), "rate": .double(0.91)]))
        XCTAssertEqual(try count(q), before + 1)
    }

    func test_autoPosting_isAlwaysAmbient() throws {
        let q = try seeded()
        try scheduleDue(q)
        let before = try count(q)
        // Its first run posts the day's occurrence (it never backfills).
        let run = try Apply.applyAutoPostDue(dbQueue: q, args: Args(["today": .string("2026-10-15"), "time": .string("09:00")]))
        XCTAssertGreaterThan(run.posted, 0)
        XCTAssertEqual(try count(q), before)
    }
}
