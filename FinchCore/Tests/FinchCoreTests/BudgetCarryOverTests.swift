import XCTest
import GRDB
@testable import FinchCore

/// What a write does to a budget's stored carry-over (finch#1053): which budgets it
/// resets for the next turnover to work out again, which it works out on the spot, and
/// which keep what they have. What the turnover then makes of them is
/// `BudgetTurnoverTests`.
///
/// `Apply` reads the real clock, so "ended" is May 2026 and "running" has no end date.
final class BudgetCarryOverTests: XCTestCase {
    private struct State: Equatable { var start: String; var rolled: String?; var carry: Double }

    /// Untouched: April 2026 rolled, 40 carried over.
    private let kept = State(start: "2026-04-01", rolled: "2026-04-01", carry: 40)
    private let reset = State(start: "2026-04-01", rolled: nil, carry: 0)
    /// Worked out on the spot: April's whole 100, as nothing was spent.
    private let recalculated = State(start: "2026-04-01", rolled: "2026-04-01", carry: 100)

    /// l1 with accounts a1 and a2 and categories c1 and c2.
    private func seeded() throws -> DatabaseQueue {
        let q = try TestSeed.base()
        try q.write { db in
            try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES ('a2','l1','Card','credit_card','USD',0,1,1,1,datetime('now'),datetime('now'))")
            try db.execute(sql: "INSERT INTO categories (id,ledger_id,parent_id,name,kind,sort_order,created_at,updated_at) VALUES ('c2','l1',NULL,'Fun','expense',1,datetime('now'),datetime('now'))")
        }
        return q
    }

    private func apply(_ q: DatabaseQueue, _ action: String, _ args: [String: JSONValue]) throws {
        try Apply.apply(dbQueue: q, action: action, args: Args(args))
    }

    /// Post one transaction (10 April, on a1 and c1 unless said otherwise) and return its entry id.
    @discardableResult
    private func spend(_ q: DatabaseQueue, _ amount: Double, _ over: [String: JSONValue] = [:]) throws -> String {
        let args: [String: JSONValue] = [
            "ledgerId": .string("l1"), "accountId": .string("a1"), "amount": .double(amount), "merchant": .string("Shop"),
            "categoryId": .string("c1"), "date": .string("2026-04-10"), "skipRules": .bool(true),
        ]
        try apply(q, "addTransaction", args.merging(over) { $1 })
        return try XCTUnwrap(try q.read { try String.fetchOne($0, sql: "SELECT id FROM entries ORDER BY rowid DESC LIMIT 1") })
    }

    /// A $100 monthly budget from April, with April rolled.
    private func rolledBudget(_ q: DatabaseQueue, accounts: [String] = [], categories: [String] = [], set: String? = nil) throws {
        try apply(q, "createBudget", [
            "id": .string("b"), "ledgerId": .string("l1"), "name": .string("B"), "type": .string("expense"),
            "amount": .double(100), "frequency": .string("monthly"), "startDate": .string("2026-04-01"), "rollover": .bool(true),
            "accountIds": .array(accounts.map { .string($0) }), "categoryIds": .array(categories.map { .string($0) }),
        ])
        try roll(q, set: set)
    }

    private func roll(_ q: DatabaseQueue, set: String? = nil) throws {
        try q.write { db in
            try db.execute(sql: "UPDATE budgets SET last_rolled_period = '2026-04-01', carry_forward = 40 WHERE id = 'b'")
            if let set { try db.execute(sql: "UPDATE budgets SET \(set) WHERE id = 'b'") }
        }
    }

    private func state(_ db: Database) throws -> State {
        let r = try XCTUnwrap(try Row.fetchOne(db, sql: "SELECT start_date, last_rolled_period, carry_forward FROM budgets WHERE id = 'b'"))
        return State(start: r["start_date"], rolled: r["last_rolled_period"], carry: r["carry_forward"])
    }
    private func state(_ q: DatabaseQueue) throws -> State { try q.read { try state($0) } }

    private func edit(_ q: DatabaseQueue, _ patch: [String: JSONValue]) throws {
        try apply(q, "updateBudget", ["id": .string("b"), "patch": .object(patch)])
    }

    // MARK: 1. A budget that isn't running keeps its carry-over

    func test_budgetThatIsNotRunning_keepsItsCarryOver() throws {
        for set in ["end_date = '2026-05-31'", "is_recurring = 0", "start_date = '2999-01-01', last_rolled_period = '2999-02-01'"] {
            let q = try seeded()
            let id = try spend(q, -60)
            try rolledBudget(q, set: set)
            let before = try state(q)
            XCTAssertEqual(before.carry, 40)
            try apply(q, "updateTransaction", ["id": .string(id), "patch": .object(["amount": .double(-61)])])
            XCTAssertEqual(try state(q), before, set)
            try apply(q, "deleteTransaction", ["id": .string(id)])
            XCTAssertEqual(try state(q), before, set)
        }
    }

    func test_runningBudget_isReset() throws {
        let q = try seeded()
        let id = try spend(q, -60)
        try rolledBudget(q)
        try apply(q, "updateTransaction", ["id": .string(id), "patch": .object(["amount": .double(-61)])])
        XCTAssertEqual(try state(q), reset)
    }

    func test_budgetRunsOnItsFirstAndLastDay() throws {
        for (today, expected) in [("2026-03-31", kept), ("2026-04-01", reset), ("2026-05-31", reset), ("2026-06-01", kept)] {
            let q = try seeded()
            try rolledBudget(q, set: "end_date = '2026-05-31'")
            try q.write { db in
                try Budgets.invalidateRollover(db, [.init(date: "2026-04-10", categoryIds: ["c1"], accountIds: ["a1"])], today: today)
                XCTAssertEqual(try state(db), expected, today)
            }
        }
    }

    // MARK: 2. Expenses and refunds only, on every account

    func test_purchaseOnTwoAccounts_resetsTheBudgetOnEither() throws {
        for account in ["a1", "a2"] {
            let q = try seeded()
            try rolledBudget(q, accounts: [account])
            let id = try spend(q, -90, [
                "accountId": .null, "currency": .string("USD"),
                "accounts": .array([.object(["accountId": .string("a1"), "amount": .double(-50)]),
                                    .object(["accountId": .string("a2"), "amount": .double(-40)])]),
            ])
            XCTAssertEqual(try state(q), reset, "add, \(account)")
            try roll(q)
            try apply(q, "deleteTransaction", ["id": .string(id)])
            XCTAssertEqual(try state(q), reset, "delete, \(account)")
        }
    }

    func test_transfersAndIncome_leaveTheCarryOverAlone() throws {
        let q = try seeded()
        try rolledBudget(q)
        let income = try spend(q, 25, ["kind": .string("income"), "status": .string("pending")])
        try apply(q, "createTransfer", ["ledgerId": .string("l1"), "fromAccountId": .string("a1"), "toAccountId": .string("a2"),
                                        "fromAmount": .double(5), "date": .string("2026-04-10")])
        let transfer = try XCTUnwrap(try q.read { try String.fetchOne($0, sql: "SELECT id FROM entries WHERE kind = 'transfer'") })
        for id in [income, transfer] {
            for action in ["confirmTransaction", "confirmPendingWithMerchant"] {
                try q.write { try $0.execute(sql: "UPDATE entries SET status = 'pending' WHERE id = ?", arguments: [id]) }
                try apply(q, action, ["id": .string(id)])
            }
            try apply(q, "updateTransaction", ["id": .string(id), "patch": .object(["note": .string("x")])])
        }
        try q.write { try $0.execute(sql: "UPDATE entries SET status = 'pending'") }
        try apply(q, "confirmAllPending", ["ledgerId": .string("l1")])
        try apply(q, "deleteTransaction", ["id": .string(income)])
        XCTAssertEqual(try state(q), kept)
    }

    func test_refund_resets() throws {
        let q = try seeded()
        try rolledBudget(q, categories: ["c1"])
        try spend(q, 20, ["kind": .string("refund")])
        XCTAssertEqual(try state(q), reset)
    }

    /// The entry before the edit still counts, and so does the one after.
    func test_expenseTurnedIntoIncomeAndBack_resetsBothTimes() throws {
        let q = try seeded()
        let id = try spend(q, -60)
        try rolledBudget(q)
        for kind in ["income", "expense"] {
            try roll(q)
            try apply(q, "updateTransaction", ["id": .string(id), "patch": .object(["kind": .string(kind)])])
            XCTAssertEqual(try state(q), reset, kind)
        }
    }

    // MARK: 3. Confirming

    func test_confirming_resetsTheClosedPeriodItCountsIn() throws {
        for action in ["confirmTransaction", "confirmPendingWithMerchant", "confirmAllPending"] {
            for (amount, kind) in [(-20.0, "expense"), (20.0, "refund")] {
                let q = try seeded()
                let id = try spend(q, amount, ["kind": .string(kind), "status": .string("pending"), "accountId": .string("a2")])
                try rolledBudget(q, categories: ["c1"])
                try apply(q, action, action == "confirmAllPending" ? ["ledgerId": .string("l1")]
                    : ["id": .string(id), "newCounterpartyName": .string("Cafe")])
                XCTAssertEqual(try q.read { try String.fetchOne($0, sql: "SELECT status FROM entries WHERE id = ?", arguments: [id]) }, "confirmed")
                XCTAssertEqual(try state(q), reset, "\(action), \(kind)")
            }
        }
    }

    func test_confirmAll_goesThroughTheBudgetsOnce() throws {
        let q = try seeded()
        for i in 1...3 { try spend(q, -10, ["status": .string("pending"), "merchant": .string("M\(i)")]) }
        try rolledBudget(q)
        var passes = 0
        q.inDatabase { db in
            db.trace { if "\($0)".contains("FROM budgets") { passes += 1 } }
        }
        try apply(q, "confirmAllPending", ["ledgerId": .string("l1")])
        q.inDatabase { $0.trace() }
        XCTAssertEqual(passes, 1)
        XCTAssertEqual(try state(q), reset)
    }

    /// Between them the rows touch the budget's category and its account, but neither does both.
    func test_confirmAll_leavesABudgetAloneThatNoneOfTheRowsFallsUnder() throws {
        let q = try seeded()
        try spend(q, -10, ["status": .string("pending"), "accountId": .string("a2")])
        try spend(q, -20, ["status": .string("pending"), "categoryId": .string("c2")])
        try rolledBudget(q, accounts: ["a1"], categories: ["c1"])
        try apply(q, "confirmAllPending", ["ledgerId": .string("l1")])
        XCTAssertEqual(try state(q), kept)
    }

    /// Only what it confirms: a row left pending by `dueAsOf` counts nowhere yet.
    func test_confirmAll_ignoresRowsItLeavesPending() throws {
        let q = try seeded()
        try spend(q, -10, ["status": .string("pending"), "date": .string("2026-04-20")])
        try rolledBudget(q)
        try apply(q, "confirmAllPending", ["ledgerId": .string("l1"), "dueAsOf": .string("2026-04-19")])
        XCTAssertEqual(try state(q), kept)
    }

    // MARK: 4. Editing the budget

    func test_changingTheFilters_recalculates() throws {
        for patch: [String: JSONValue] in [["accountIds": .array([.string("a2")])], ["accountIds": .array([])],
                                           ["categoryIds": .array([.string("c1"), .string("c2")])]] {
            let q = try seeded()
            try rolledBudget(q, accounts: ["a1"], categories: ["c1"])
            try edit(q, patch)
            XCTAssertEqual(try state(q), recalculated, "\(patch)")
        }
    }

    func test_editThatLeavesTheFiltersAlone_keepsTheCarryOver() throws {
        let q = try seeded()
        try rolledBudget(q, accounts: ["a1", "a2"], categories: ["c1"])
        try edit(q, ["name": .string("New"), "amount": .double(120), "accountIds": .array([.string("a2"), .string("a1")]),
                     "categoryIds": .array([.string("c1")])])
        XCTAssertEqual(try state(q), kept)
    }

    func test_changingTheFiltersOfABudgetThatIsNotRunning_keepsTheCarryOver() throws {
        for set in ["end_date = '2026-05-31'", "is_recurring = 0"] {
            let q = try seeded()
            try rolledBudget(q, accounts: ["a1"], set: set)
            try edit(q, ["accountIds": .array([.string("a2")])])
            XCTAssertEqual(try state(q), kept, set)
        }
        // Stopped by the very edit that changes the filters: it is the state after that counts.
        let q = try seeded()
        try rolledBudget(q, accounts: ["a1"])
        try edit(q, ["accountIds": .array([.string("a2")]), "isRecurring": .int(0)])
        XCTAssertEqual(try state(q), kept)
    }

    func test_budgetThatRunsAgain_isRecalculated() throws {
        for (set, patch) in [("is_recurring = 0", ["isRecurring": JSONValue.int(1)]), ("end_date = '2026-05-31'", ["endDate": .null])] {
            let q = try seeded()
            try rolledBudget(q, set: set)
            try edit(q, patch)
            XCTAssertEqual(try state(q), recalculated, set)
        }
    }

    // MARK: 5. Changing the cycle

    private func changeCycle(_ db: Database, _ frequency: String, _ startDate: String, endDate: String? = nil, today: String) throws {
        var patch: [String: JSONValue] = ["frequency": .string(frequency), "startDate": .string(startDate)]
        if let endDate { patch["endDate"] = .string(endDate) }
        try Budgets.updateCycle(db, Args(["id": .string("b"), "patch": .object(patch)]), today: today)
    }

    func test_cycleChange_startsOverAtThePeriodInProgress() throws {
        for (frequency, start, end, expected) in [
            ("monthly", "2026-04-01", nil, "2026-05-01"),
            ("weekly", "2026-04-06", nil, "2026-05-11"),
            ("monthly", "2026-05-01", nil, "2026-05-01"),            // still in its first period
            ("monthly", "2026-06-01", nil, "2026-06-01"),            // not started
            ("monthly", "2026-03-01", "2026-04-30", "2026-03-01"),   // ended
        ] as [(String, String, String?, String)] {
            let q = try seeded()
            try rolledBudget(q)
            try q.write { db in
                try changeCycle(db, frequency, start, endDate: end, today: "2026-05-15")
                XCTAssertEqual(try state(db), State(start: expected, rolled: nil, carry: 0), "\(frequency) \(start)")
            }
        }
    }

    func test_cycleChangeOfABudgetThatDoesNotRepeat_keepsTheDateGiven() throws {
        let q = try seeded()
        try rolledBudget(q, set: "is_recurring = 0")
        try q.write { db in
            try changeCycle(db, "monthly", "2026-03-01", today: "2026-05-15")
            XCTAssertEqual(try state(db), State(start: "2026-03-01", rolled: nil, carry: 0))
        }
    }

    /// Feb 28 can't start a cycle on the 31st: it starts on the last 31st, and the
    /// periods closed since count as rolled.
    func test_cycleChangeInAShortenedPeriod_startsOnTheCyclesOwnDay() throws {
        for (frequency, start, today, expected) in [
            ("monthly", "2025-10-31", "2026-03-10", State(start: "2026-01-31", rolled: "2026-01-31", carry: 0)),
            // Nov 30 and Feb 28 are both short, so two periods have closed since Aug 31.
            ("quarterly", "2025-08-31", "2026-03-10", State(start: "2025-08-31", rolled: "2025-11-30", carry: 0)),
            ("yearly", "2024-02-29", "2026-03-10", State(start: "2024-02-29", rolled: "2025-02-28", carry: 0)),
            ("monthly", "2025-10-31", "2026-04-05", State(start: "2026-03-31", rolled: nil, carry: 0)),
        ] {
            let q = try seeded()
            try rolledBudget(q)
            try q.write { db in
                try changeCycle(db, frequency, start, today: today)
                XCTAssertEqual(try state(db), expected, "\(frequency) \(start)")
            }
        }
    }

    /// Every later period is the one it would have been without the restart.
    func test_startingOver_neverMovesTheDayThePeriodsStartOn() throws {
        let q = try seeded()
        try rolledBudget(q)
        let day = { (from: String, n: Int) in Selectors.ymd(Selectors.addDays(Selectors.date(from), n)) }
        var shortened = 0
        try q.write { db in
            for frequency in ["weekly", "biweekly", "monthly", "quarterly", "yearly"] {
                for startDate in ["2024-01-28", "2024-01-29", "2024-01-30", "2024-01-31", "2024-02-29", "2023-11-30"] {
                    for n in stride(from: 40, to: 1500, by: 46) {
                        let today = day(startDate, n), label = "\(frequency) \(startDate) \(today)"
                        try changeCycle(db, frequency, startDate, today: today)
                        let s = try state(db)
                        let current = Selectors.cycleWindow(frequency, startDate, today).from
                        for m in stride(from: 0, to: 800, by: 74) {
                            XCTAssertEqual(Selectors.cycleWindow(frequency, s.start, day(today, m)).from,
                                           Selectors.cycleWindow(frequency, startDate, day(today, m)).from, label)
                        }
                        XCTAssertEqual(s.carry, 0, label)
                        if s.start == current { XCTAssertNil(s.rolled, label) } else {
                            shortened += 1
                            XCTAssertEqual(s.start.suffix(2), startDate.suffix(2), label)
                            XCTAssertEqual(s.rolled, Selectors.cycleWindow(frequency, s.start, day(current, -1)).from, label)
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(shortened, 10)
    }

    /// The action itself, on the real clock.
    func test_cycleChangeThroughApply_startsOverAndRefusesADuplicate() throws {
        let q = try seeded()
        try rolledBudget(q)
        let cycle: [String: JSONValue] = ["id": .string("b"), "patch": .object(["frequency": .string("daily"), "startDate": .string("2026-04-01")])]
        let day = { String(ISO8601DateFormatter().string(from: Date()).prefix(10)) }
        let before = day()
        try apply(q, "updateBudgetCycle", cycle)
        let s = try state(q)
        XCTAssertTrue([before, day()].contains(s.start), s.start)
        XCTAssertEqual(s, State(start: s.start, rolled: nil, carry: 0))

        // Another budget of that name already starts on the first day of this period
        // (a yearly one, so the date can't change under the test).
        let yearly: [String: JSONValue] = ["frequency": .string("yearly"), "startDate": .string("2020-01-01")]
        try apply(q, "createBudget", ["id": .string("b2"), "ledgerId": .string("l1"), "name": .string("B"), "type": .string("expense"),
                                      "amount": .double(100), "frequency": .string("yearly"), "startDate": .string("\(s.start.prefix(4))-01-01")])
        XCTAssertThrowsError(try apply(q, "updateBudgetCycle", ["id": .string("b"), "patch": .object(yearly)])) {
            XCTAssertEqual(($0 as? I18nError)?.code, "error.duplicate.budget")
        }
    }
}
