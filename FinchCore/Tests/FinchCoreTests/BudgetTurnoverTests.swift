import XCTest
import GRDB
@testable import FinchCore

/// Closing budget periods (#24): `Budgets.rollIfDue` and what a write makes it count
/// again. The cases and figures are those of the web's `lib/budgets/rollover.test.ts`,
/// so the two apps agree on a ledger they share.
///
/// `Apply` reads the real clock, so a "running" budget has no end date and an "ended" one
/// ended in May 2026. The turnover itself is given its day.
final class BudgetTurnoverTests: XCTestCase {
    private struct Figures: Equatable { var amount = 100.0, carry = 0.0, pending: Double? = nil, rolled: String? = nil }

    /// l1 (USD): accounts a1 and a2; categories c1 and c2, and eating > lunch > sushi.
    private func seeded() throws -> DatabaseQueue {
        let q = try TestSeed.base()
        try q.write { db in
            try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES ('a2','l1','Card','credit_card','USD',0,1,1,1,datetime('now'),datetime('now'))")
            for (id, parent) in [("c2", nil), ("eating", nil), ("lunch", "eating"), ("sushi", "lunch")] as [(String, String?)] {
                try db.execute(sql: "INSERT INTO categories (id,ledger_id,parent_id,name,kind,sort_order,created_at,updated_at) VALUES (?,'l1',?,?,'expense',1,datetime('now'),datetime('now'))",
                               arguments: [id, parent, id])
            }
        }
        return q
    }

    private func apply(_ q: DatabaseQueue, _ action: String, _ args: [String: JSONValue]) throws {
        try Apply.apply(dbQueue: q, action: action, args: Args(args))
    }

    @discardableResult
    private func spend(_ q: DatabaseQueue, _ amount: Double, _ over: [String: JSONValue] = [:]) throws -> String {
        let args: [String: JSONValue] = [
            "ledgerId": .string("l1"), "accountId": .string("a1"), "amount": .double(amount), "merchant": .string("Shop"),
            "categoryId": .string("c1"), "date": .string("2026-04-10"), "skipRules": .bool(true)]
        return try XCTUnwrap(try Apply.applyReturningId(dbQueue: q, action: "addTransaction", args: Args(args.merging(over) { $1 })))
    }

    /// 50 from a1 and 40 from a2.
    @discardableResult
    private func spendOnBoth(_ q: DatabaseQueue) throws -> String {
        try spend(q, -90, ["accountId": .null, "currency": .string("USD"), "accounts": .array([
            .object(["accountId": .string("a1"), "amount": .double(-50)]),
            .object(["accountId": .string("a2"), "amount": .double(-40)])])])
    }

    private func ids(_ v: [String]) -> JSONValue { .array(v.map { .string($0) }) }

    /// A $100 monthly budget from April that carries over.
    private func budget(_ q: DatabaseQueue, _ id: String = "b", accounts: [String] = [], categories: [String] = [],
                        with over: [String: JSONValue] = [:], set: String? = nil) throws {
        let args: [String: JSONValue] = [
            "id": .string(id), "ledgerId": .string("l1"), "name": .string(id), "type": .string("expense"), "amount": .double(100),
            "frequency": .string("monthly"), "startDate": .string("2026-04-01"), "rollover": .bool(true),
            "accountIds": ids(accounts), "categoryIds": ids(categories)]
        try apply(q, "createBudget", args.merging(over) { $1 })
        if let set { try sql(q, "UPDATE budgets SET \(set) WHERE id = '\(id)'") }
    }

    private func sql(_ q: DatabaseQueue, _ s: String) throws { try q.write { try $0.execute(sql: s) } }

    @discardableResult
    private func roll(_ q: DatabaseQueue, _ today: String = "2026-05-15") throws -> Int {
        try q.write { try Budgets.rollIfDue($0, today: today) }
    }

    private func figures(_ q: DatabaseQueue, _ id: String = "b") throws -> Figures {
        let r = try XCTUnwrap(try q.read { try Row.fetchOne($0, sql: "SELECT * FROM budgets WHERE id = ?", arguments: [id]) })
        return Figures(amount: r["amount"], carry: r["carry_forward"], pending: r["pending_amount"], rolled: r["last_rolled_period"])
    }

    /// The carry-over once the next turnover, in May, has caught up.
    private func carriedInMay(_ q: DatabaseQueue, _ id: String = "b") throws -> Double {
        try roll(q)
        return try figures(q, id).carry
    }

    private func edit(_ q: DatabaseQueue, _ patch: [String: JSONValue]) throws {
        try apply(q, "updateBudget", ["id": .string("b"), "patch": .object(patch)])
    }

    // MARK: Closing a period

    /// The issue's example: 40 of 100 left last month, so 140 this month.
    func test_whatIsLeft_isAddedToTheNextPeriod() throws {
        let q = try seeded()
        try spend(q, -60)
        try budget(q)
        XCTAssertEqual(try roll(q), 1)
        XCTAssertEqual(try figures(q), Figures(carry: 40, rolled: "2026-04-01"))
        let row = try XCTUnwrap(try Projection.budgets(dbQueue: q, ledgerId: "l1").first)
        XCTAssertEqual(Selectors.budgetProgress(row, try Projection.run(dbQueue: q, ledgerId: "l1"), "2026-05-15").base, 140)
    }

    func test_nothingIsDue_whileThePeriodIsOpen_andTheDayAfterItIs() throws {
        let q = try seeded()
        try budget(q, set: "pending_amount = 250")
        XCTAssertEqual(try roll(q, "2026-04-30"), 0)
        XCTAssertEqual(try figures(q), Figures(pending: 250))
        XCTAssertEqual(try roll(q, "2026-05-01"), 1)
        XCTAssertEqual(try figures(q), Figures(amount: 250, carry: 100, rolled: "2026-04-01"))
    }

    func test_whatCarriesOver_andWhatDoesNot() throws {
        for (name, over, expected) in [
            ("overspent", ["amount": .double(50)], Figures(amount: 50, carry: 0, rolled: "2026-04-01")),
            ("capped", ["rolloverLimit": .double(25)], Figures(carry: 25, rolled: "2026-04-01")),
            ("under the cap", ["rolloverLimit": .double(500)], Figures(carry: 40, rolled: "2026-04-01")),
            ("does not carry over", ["rollover": .bool(false)], Figures(rolled: "2026-04-01")),
            ("income", ["type": .string("income"), "isRecurring": .int(1)], Figures(rolled: "2026-04-01")),
            ("one-off", ["isRecurring": .int(0)], Figures()),
            ("ended", ["endDate": .string("2026-05-14")], Figures()),
            ("ends today", ["endDate": .string("2026-05-15")], Figures(carry: 40, rolled: "2026-04-01")),
            ("not started", ["startDate": .string("2026-06-01")], Figures()),
        ] as [(String, [String: JSONValue], Figures)] {
            let q = try seeded()
            try spend(q, -60)
            try budget(q, with: over)
            try roll(q)
            XCTAssertEqual(try figures(q), expected, name)
        }
    }

    /// Several at once: each carries into the next, and a staged limit counts from the
    /// second on. April 100−60 = 40; May 250+40 = 290; June 250+290−90 = 450.
    func test_missedPeriods_areClosedOneByOne() throws {
        let q = try seeded()
        try spend(q, -60)
        try spend(q, -90, ["date": .string("2026-06-30")])
        try budget(q, set: "pending_amount = 250")
        XCTAssertEqual(try roll(q, "2026-07-02"), 3)
        XCTAssertEqual(try figures(q), Figures(amount: 250, carry: 450, rolled: "2026-06-01"))
    }

    /// Jan 31, Feb 28, Mar 31: a shortened month moves nothing.
    func test_cycleOnThe31st_closesTheShortenedPeriods() throws {
        let q = try seeded()
        try spend(q, -30, ["date": .string("2026-03-30")])   // in the period from Feb 28
        try budget(q, with: ["startDate": .string("2026-01-31")])
        XCTAssertEqual(try roll(q, "2026-03-30"), 1)
        XCTAssertEqual(try figures(q), Figures(carry: 100, rolled: "2026-01-31"))
        XCTAssertEqual(try roll(q, "2026-03-31"), 1)
        XCTAssertEqual(try figures(q), Figures(carry: 170, rolled: "2026-02-28"))
    }

    /// Rounded to the base currency's own digits: a dinar ledger keeps its fils.
    func test_carryOver_keepsTheBaseCurrencysDigits() throws {
        for (base, expected) in [("USD", 87.65), ("BHD", 87.655), ("JPY", 88)] {
            let q = try seeded()
            try sql(q, "UPDATE ledgers SET base_currency = '\(base)'")
            try sql(q, "UPDATE accounts SET currency = '\(base)'")
            try spend(q, -(base == "USD" ? 12.35 : base == "BHD" ? 12.345 : 12))
            try budget(q)
            XCTAssertEqual(try carriedInMay(q), expected, base)
        }
    }

    /// Every ledger, not only the one on screen.
    func test_everyLedgersBudgets_areClosed() throws {
        let q = try seeded()
        try sql(q, "INSERT INTO ledgers (id,name,base_currency,is_default,created_at,updated_at) VALUES ('l2','Trip','EUR',0,datetime('now'),datetime('now'))")
        try budget(q)
        try budget(q, "other", with: ["ledgerId": .string("l2")])
        XCTAssertEqual(try roll(q), 2)
        XCTAssertEqual(try figures(q, "other").carry, 100)
    }

    /// It isn't a user's change, and a run with nothing due writes nothing at all.
    func test_turnover_isNoUsersChange_andAQuietRunWritesNothing() throws {
        let q = try seeded()
        try budget(q)
        func changes() throws -> Int { try q.read { try Int.fetchOne($0, sql: "SELECT change_count FROM db_metadata")! } }
        let before = try changes()
        try roll(q)
        XCTAssertEqual(try changes(), before)
        try sql(q, "UPDATE budgets SET updated_at = '2026-01-01'")
        let rows = q.inDatabase { $0.totalChangesCount }
        XCTAssertEqual(try roll(q), 0)
        XCTAssertEqual(q.inDatabase { $0.totalChangesCount }, rows)
        XCTAssertEqual(try q.read { try String.fetchOne($0, sql: "SELECT updated_at FROM budgets") }, "2026-01-01")
    }

    /// One walk gives the periods `cycleWindow` gives when it is asked for each in turn, as
    /// the web asks it: every frequency, on days a month may not have, over several years.
    func test_thePeriodsOfOneWalk_areThoseOfCycleWindow() {
        let shift = { (day: String, n: Int) in Selectors.ymd(Selectors.addDays(Selectors.date(day), n)) }
        for (frequency, days) in [("daily", 1100), ("weekly", 2600), ("biweekly", 2600), ("monthly", 2600), ("quarterly", 3700), ("yearly", 5200)] {
            for start in ["2023-01-28", "2023-01-29", "2023-01-30", "2023-01-31", "2024-02-29", "2023-11-30"] {
                let end = shift(start, days)
                var asked: [CycleWindow] = [], window = Selectors.cycleWindow(frequency, start, start)
                while window.from <= end {
                    asked.append(window)
                    window = Selectors.cycleWindow(frequency, start, shift(window.to, 1))
                }
                XCTAssertEqual(Selectors.cycleWindows(frequency, start, after: nil, through: end), asked, "\(frequency) \(start)")
                // From a marker: a period's name, a day inside one, and a day before the start.
                for marker in [asked[1].from, shift(start, days / 2), asked[asked.count - 1].from, shift(start, -40)] {
                    let after = Selectors.cycleWindow(frequency, start, shift(Selectors.cycleWindow(frequency, start, marker).to, 1)).from
                    XCTAssertEqual(Selectors.cycleWindows(frequency, start, after: marker, through: end),
                                   asked.filter { $0.from >= after }, "\(frequency) \(start) after \(marker)")
                }
                XCTAssertEqual(Selectors.cycleWindows(frequency, start, after: nil, through: shift(start, -1)), [])
            }
        }
    }

    /// A marker needn't be a period's name. The web's old one-day build wrote the month
    /// ("2026-03"); it names the period holding that day, which is already counted. Kept
    /// as before: a marker with letters reads as the month a date parser makes of it.
    func test_aMarkerNotNamingAPeriod_isResolvedToThePeriodHoldingIt() throws {
        let from = "2025-01-01", to = "2026-05-01"
        func windows(_ marker: String) -> [String] {
            Selectors.cycleWindows("monthly", from, after: marker, through: to).map(\.from)
        }
        XCTAssertEqual(windows("2026-03"), ["2026-04-01", "2026-05-01"])
        XCTAssertEqual(windows("2026-03-01"), ["2026-04-01", "2026-05-01"])
        XCTAssertEqual(windows("2026-03-15"), ["2026-04-01", "2026-05-01"])
        XCTAssertEqual(windows("2026-Q1"), ["2026-01-01", "2026-02-01", "2026-03-01", "2026-04-01", "2026-05-01"])
        XCTAssertEqual(windows("2026-W12"), ["2026-01-01", "2026-02-01", "2026-03-01", "2026-04-01", "2026-05-01"])

        // The month marker's period is not counted a second time: only April closes.
        let q = try seeded()
        try spend(q, -40, ["date": .string("2026-03-10")])
        try spend(q, -50, ["date": .string("2026-04-10")])
        try budget(q, with: ["startDate": .string("2025-01-01")], set: "last_rolled_period = '2026-03'")
        XCTAssertEqual(try roll(q, "2026-05-20"), 1)
        XCTAssertEqual(try figures(q), Figures(carry: 50, rolled: "2026-04-01"))
    }

    // MARK: Local midnight

    /// A staged limit is the limit from the first of the month where the user is, east and
    /// west of UTC, not from midnight UTC.
    func test_aPeriodIsOverAtLocalMidnight() throws {
        let saved = NSTimeZone.default
        defer { NSTimeZone.default = saved }
        for (zone, instant, limit) in [
            ("Asia/Singapore", "2026-04-30T15:59:59Z", 100.0), ("Asia/Singapore", "2026-04-30T16:00:00Z", 250),
            ("America/New_York", "2026-05-01T03:59:59Z", 100), ("America/New_York", "2026-05-01T04:00:00Z", 250),
        ] {
            NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: zone))
            let q = try seeded()
            try budget(q, set: "pending_amount = 250")
            try roll(q, Budgets.localToday(at: try XCTUnwrap(ISO8601DateFormatter().date(from: instant))))
            XCTAssertEqual(try figures(q).amount, limit, "\(zone) \(instant)")
        }
    }

    // MARK: The turnover and the budget page count the same spending (finch#1052)

    func test_carriesOver_whatTheBudgetPageSaysIsLeft() throws {
        let q = try seeded()
        try spend(q, -300); try spend(q, 300, ["kind": .string("refund"), "date": .string("2026-04-12")])
        try spend(q, -80.55, ["categoryId": .string("lunch")]); try spend(q, 20.05, ["categoryId": .string("lunch"), "kind": .string("refund")])
        try spendOnBoth(q)
        try spend(q, -10, ["categoryId": .string("c2")]); try spend(q, 75, ["categoryId": .string("c2"), "kind": .string("refund"), "date": .string("2026-04-30")])
        try spend(q, 40, ["kind": .string("refund"), "status": .string("pending")])
        try spend(q, 500, ["kind": .string("income")])
        try spend(q, -15, ["date": .string("2026-05-01")]); try spend(q, -16, ["date": .string("2026-03-31")])
        for (categories, accounts, used) in [
            ([], [], 85.5), (["c1"], [], 90), (["c2"], [], -65), (["eating"], [], 60.5), ([], ["a1"], 45.5), ([], ["a2"], 40),
            ([], ["a1", "a2"], 85.5), (["c1"], ["a2"], 40), (["eating", "c1"], ["a1"], 110.5),
        ] as [([String], [String], Double)] {
            let name = "\(categories) \(accounts)"
            try budget(q, name, accounts: accounts, categories: categories, with: ["amount": .double(10_000)])
            let row = try XCTUnwrap(try Projection.budgets(dbQueue: q, ledgerId: "l1").first { $0.id == name })
            let nodes = try Projection.categories(dbQueue: q, ledgerId: "l1").map { CategoryNode(id: $0.id, parentId: $0.parentId) }
            XCTAssertEqual(Selectors.budgetProgress(row, try Projection.run(dbQueue: q, ledgerId: "l1"), "2026-04-30", nodes).used, used, accuracy: 1e-9, name)
            XCTAssertEqual(try carriedInMay(q, name), 10_000 - used, accuracy: 1e-9, name)
        }
    }

    // MARK: Counting closed periods again

    func test_runningBudget_isWorkedOutAgainWhenAnOldTransactionChanges() throws {
        let q = try seeded()
        let id = try spend(q, -60)
        try budget(q)
        XCTAssertEqual(try carriedInMay(q), 40)
        try apply(q, "updateTransaction", ["id": .string(id), "patch": .object(["amount": .double(-61)])])
        XCTAssertEqual(try carriedInMay(q), 39)
        try apply(q, "deleteTransaction", ["id": .string(id)])
        XCTAssertEqual(try carriedInMay(q), 100)
    }

    /// With an amount staged the budget is counted on the spot, so the count has to come
    /// after the write: it stays staged, and the carry-over is right at once.
    func test_everyWrite_isCountedOnTheSpotWhenAnAmountIsStaged() throws {
        func cell(_ account: String, _ amount: Double) -> JSONValue {
            .object(["accountId": .string(account), "categoryId": .string("c1"), "amount": .double(amount)])
        }
        let writes: [(String, (String) -> [String: JSONValue], Double)] = [
            ("deleteTransaction", { ["id": .string($0)] }, 100),
            ("updateTransaction", { ["id": .string($0), "patch": .object(["amount": .double(-70)])] }, 30),
            ("updateTransaction", { ["id": .string($0), "patch": .object(["date": .string("2026-05-02")])] }, 100),
            ("updateTransaction", { ["id": .string($0), "patch": .object(["category": .string("c2")])] }, 100),
            ("updateTransaction", { ["id": .string($0), "patch": .object(["kind": .string("income")])] }, 100),
            ("bulkRecategorize", { ["ids": .array([.string($0)]), "categoryId": .string("c2")] }, 100),
            ("setTransactionSplits", { ["id": .string($0), "splits": .array([
                .object(["categoryId": .string("c1"), "amount": .double(20)]), .object(["categoryId": .string("c2"), "amount": .double(40)])])] }, 80),
            ("saveTransaction", { ["id": .string($0), "ledgerId": .string("l1"), "date": .string("2026-04-10"), "merchant": .string("Shop"),
                                   "kind": .string("expense"), "currency": .string("USD"), "cells": .array([cell("a1", -25)])] }, 75),
            ("saveTransaction", { ["id": .string($0), "ledgerId": .string("l1"), "date": .string("2026-05-10"), "merchant": .string("Shop"),
                                   "kind": .string("expense"), "currency": .string("USD"), "cells": .array([cell("a1", -25)])] }, 100),
        ]
        for (action, args, carry) in writes {
            let q = try seeded()
            let id = try spend(q, -60)
            try budget(q, categories: ["c1"])
            try roll(q)
            try edit(q, ["amount": .double(500)])
            try apply(q, action, args(id))
            XCTAssertEqual(try figures(q), Figures(carry: carry, pending: 500, rolled: "2026-04-01"), "\(action) \(args(id))")
        }
    }

    func test_backfillingARule_countsBothBudgetsAfterIt() throws {
        let q = try seeded()
        try spend(q, -60)
        try budget(q, categories: ["c1"]); try budget(q, "b2", categories: ["c2"])
        try roll(q)
        try sql(q, "UPDATE budgets SET pending_amount = 500")
        try apply(q, "createRule", ["id": .string("r"), "ledgerId": .string("l1"),
            "condition": .object(["field": .string("merchant"), "op": .string("contains"), "value": .string("Shop")]),
            "actions": .array([.object(["type": .string("set_category"), "categoryId": .string("c2")])])])
        try apply(q, "backfillRule", ["id": .string("r")])
        XCTAssertEqual(try [figures(q).carry, figures(q, "b2").carry], [100, 40])
    }

    /// Splitting a purchase moves part of it to another budget.
    func test_splitting_isCountedInTheClosedPeriod() throws {
        let q = try seeded()
        let id = try spend(q, -60)
        try budget(q, categories: ["c2"])
        XCTAssertEqual(try carriedInMay(q), 100)
        try apply(q, "setTransactionSplits", ["id": .string(id), "splits": .array([
            .object(["categoryId": .string("c1"), "amount": .double(20)]), .object(["categoryId": .string("c2"), "amount": .double(40)])])])
        XCTAssertEqual(try carriedInMay(q), 60)
    }

    func test_whatIsBookedBeforeABudgetStarts_leavesItsCarryOverAlone() throws {
        for (date, carry) in [("2026-03-31", 7.0), ("2026-04-01", 70)] {
            let q = try seeded()
            try budget(q)
            try roll(q)
            try sql(q, "UPDATE budgets SET carry_forward = 7")
            try spend(q, -30, ["date": .string(date)])
            XCTAssertEqual(try carriedInMay(q), carry, date)
        }
    }

    // MARK: Editing the budget

    /// The closed period keeps the limit it had: a new one saved with it counts from now on.
    func test_changingWhatABudgetCovers_recalculatesItWithTheOldLimit() throws {
        let q = try seeded()
        try spendOnBoth(q)
        try budget(q, accounts: ["a1"])
        XCTAssertEqual(try carriedInMay(q), 50)
        try edit(q, ["accountIds": ids(["a2"])])
        XCTAssertEqual(try carriedInMay(q), 60)
        try edit(q, ["accountIds": ids([]), "categoryIds": ids(["c2"])])
        XCTAssertEqual(try carriedInMay(q), 100)
        try edit(q, ["categoryIds": ids(["c1"]), "amount": .double(500)])
        XCTAssertEqual(try figures(q), Figures(amount: 500, carry: 10, rolled: "2026-04-01"))
    }

    func test_budgetThatRepeatsAgain_catchesUpWithWhatChangedMeanwhile() throws {
        let q = try seeded()
        let id = try spend(q, -60)
        try budget(q)
        try roll(q)
        try edit(q, ["isRecurring": .int(0)])
        try apply(q, "deleteTransaction", ["id": .string(id)])
        XCTAssertEqual(try carriedInMay(q), 40)
        try edit(q, ["isRecurring": .int(1)])
        XCTAssertEqual(try carriedInMay(q), 100)
    }

    /// A budget started over at the period in progress doesn't bring the closed ones back.
    func test_cycleSavedAgain_carriesNothingFromBefore() throws {
        let q = try seeded()
        try spend(q, -50)
        try spend(q, -30, ["date": .string("2026-05-10")])
        try budget(q)
        XCTAssertEqual(try carriedInMay(q), 50)
        try q.write { try Budgets.updateCycle($0, Args(["id": .string("b"), "patch": .object([
            "frequency": .string("monthly"), "startDate": .string("2026-04-01")])]), today: "2026-05-15") }
        XCTAssertEqual(try carriedInMay(q), 0)
        try spend(q, -5, ["date": .string("2026-04-28")])
        try roll(q, "2026-06-15")
        XCTAssertEqual(try figures(q), Figures(carry: 70, rolled: "2026-05-01"))
    }

    // MARK: Scheduled items and categories (finch#1063)

    func test_scheduledItemBookedIntoAClosedPeriod_isCounted() throws {
        for (action, args) in [
            ("postScheduled", ["templateId": .string("t"), "date": .string("2026-04-20")]),
            ("generateDueScheduled", ["today": .string("2026-05-15")]),
            ("autoPostDueScheduled", ["today": .string("2026-05-15")]),
        ] as [(String, [String: JSONValue])] {
            for (category, autoPost, carry) in [("c1", true, 70.0), ("c2", true, 7), ("c1", false, 7)] {
                if action == "postScheduled" && !autoPost { continue }   // by hand it is always booked
                let q = try seeded()
                try apply(q, "createScheduled", ["id": .string("t"), "ledgerId": .string("l1"), "name": .string("Bill"), "type": .string("expense"),
                    "amount": .double(30), "frequency": .string("monthly"), "dayOfMonth": .int(20), "accountId": .string("a1"),
                    "category": .string("c1"), "startDate": .string("2026-04-20"), "autoPost": .bool(autoPost)])
                try q.write { try AutoPostMark.save($0, "2026-04-15") }
                try budget(q, categories: [category])
                try roll(q)
                try sql(q, "UPDATE budgets SET carry_forward = 7")
                try apply(q, action, args)
                XCTAssertEqual(try q.read { try String.fetchAll($0, sql: "SELECT date FROM entries") }, ["2026-04-20"], action)
                XCTAssertEqual(try carriedInMay(q), carry, "\(action) \(category) \(autoPost)")
            }
        }
    }

    /// eating 10 > lunch 20 > sushi 5, and c2 40, in April.
    private func tree() throws -> DatabaseQueue {
        let q = try seeded()
        for (id, amount) in [("eating", 10.0), ("lunch", 20), ("sushi", 5), ("c2", 40)] {
            try spend(q, -amount, ["categoryId": .string(id), "merchant": .string(id)])
        }
        return q
    }

    private func move(_ id: String, _ parent: String?) -> [String: JSONValue] {
        ["moves": .array([.object(["id": .string(id), "parentId": parent.map { .string($0) } ?? .null, "sortOrder": .int(0)])])]
    }

    func test_categoryChange_thatMovesSpendingInOrOut_isCounted() throws {
        for (action, args, categories, before, after) in [
            ("mergeCategory", ["sourceId": .string("lunch"), "targetId": .string("c2")], ["c2"], 60, 35),
            ("mergeCategory", ["sourceId": .string("lunch"), "targetId": .string("c2")], ["eating"], 65, 90),
            ("mergeCategories", ["sourceIds": ids(["lunch", "eating"]), "targetId": .string("c2")], ["c2"], 60, 25),
            ("updateCategory", ["id": .string("lunch"), "patch": .object(["parentId": .string("c2")])], ["c2"], 60, 35),
            ("updateCategory", ["id": .string("lunch"), "patch": .object(["parentId": .null])], ["eating"], 65, 90),
            ("setCategoryOrder", move("lunch", "c2"), ["c2"], 60, 35),
            ("setCategoryOrder", move("lunch", nil), ["eating"], 65, 90),
            ("deleteCategory", ["id": .string("c2")], ["c2", "lunch"], 35, 75),
            ("deleteCategory", ["id": .string("lunch")], ["eating"], 65, 90),
        ] as [(String, [String: JSONValue], [String], Double, Double)] {
            let label = "\(action) \(args) \(categories)"
            let q = try tree()
            try budget(q, categories: categories)
            XCTAssertEqual(try carriedInMay(q), before, label)
            try apply(q, action, args)
            XCTAssertEqual(try carriedInMay(q), after, label)

            let staged = try tree()
            try budget(staged, categories: categories)
            try roll(staged)
            try edit(staged, ["amount": .double(500)])
            try apply(staged, action, args)
            XCTAssertEqual(try figures(staged), Figures(carry: after, pending: 500, rolled: "2026-04-01"), "staged, \(label)")

            let ended = try tree()
            try budget(ended, categories: categories)
            try roll(ended)
            try sql(ended, "UPDATE budgets SET end_date = '2026-05-31'")
            try apply(ended, action, args)
            XCTAssertEqual(try figures(ended), Figures(carry: before, rolled: "2026-04-01"), "ended, \(label)")
        }
    }

    /// A recount applies today's limit to every old period, so only what moved asks for one.
    func test_categoryChange_thatMovesNothing_leavesTheCarryOverAlone() throws {
        for (action, args, categories) in [
            ("mergeCategory", ["sourceId": .string("sushi"), "targetId": .string("lunch")], ["eating"]),
            ("updateCategory", ["id": .string("sushi"), "patch": .object(["parentId": .string("eating")])], ["eating"]),
            ("deleteCategory", ["id": .string("c2")], ["eating"]),
            ("deleteCategory", ["id": .string("c2")], ["c2"]),   // its only category
            ("deleteCategory", ["id": .string("c2")], []),
            ("setCategoryOrder", move("lunch", "eating"), ["eating"]),
        ] as [(String, [String: JSONValue], [String])] {
            let q = try tree()
            try budget(q, categories: categories)
            try roll(q)
            try sql(q, "UPDATE budgets SET carry_forward = 7")
            try apply(q, action, args)
            XCTAssertEqual(try carriedInMay(q), 7, "\(action) \(args) \(categories)")
        }
    }

    // MARK: Undo of a delete

    private func deleted(_ q: DatabaseQueue, _ id: String) throws -> Args {
        let captured = try q.read { try TransactionUndo.capture($0, txIds: [id]) }
        try apply(q, "deleteTransaction", ["id": .string(id)])
        return try q.read { try TransactionUndo.settle(captured, $0) }.args
    }

    /// The turnover that follows a delete must not get in the way of undoing it.
    func test_undo_afterTheTurnover_putsTheFiguresBack() throws {
        let q = try seeded()
        let id = try spend(q, -60)
        try budget(q)
        try roll(q)
        // As a limit changed since April would leave it: a recount would give 40.
        try sql(q, "UPDATE budgets SET carry_forward = 7")
        let undo = try deleted(q, id)
        XCTAssertEqual(try carriedInMay(q), 100)
        try Apply.apply(dbQueue: q, action: "restoreTransactions", args: undo)
        XCTAssertEqual(try carriedInMay(q), 7)
    }

    /// Midnight passes while the offer is up: the undo doesn't bring the old period back,
    /// and the one that closed counts the transaction again. Also for a budget that had
    /// closed no period before the delete.
    func test_undo_afterAPeriodClosedMeanwhile_countsTheTransactionInIt() throws {
        for (start, rolled, carry) in [("2026-04-01", "2026-04-01", 140.0), ("2026-05-01", nil, 40)] as [(String, String?, Double)] {
            let q = try seeded()
            let id = try spend(q, -60, ["date": .string("2026-05-31")])
            try budget(q, with: ["startDate": .string(start)], set: "pending_amount = NULL")
            try roll(q, "2026-05-31")
            try edit(q, ["amount": .double(250)])
            XCTAssertEqual(try figures(q), Figures(carry: rolled == nil ? 0 : 100, pending: 250, rolled: rolled))
            let undo = try deleted(q, id)
            try roll(q, "2026-06-01")
            XCTAssertEqual(try figures(q), Figures(amount: 250, carry: carry + 60, rolled: "2026-05-01"))
            try Apply.apply(dbQueue: q, action: "restoreTransactions", args: undo)
            try roll(q, "2026-06-01")
            XCTAssertEqual(try figures(q), Figures(amount: 250, carry: carry, rolled: "2026-05-01"))
        }
    }
}
