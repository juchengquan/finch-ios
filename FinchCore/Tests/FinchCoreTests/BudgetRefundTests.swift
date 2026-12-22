import XCTest
import GRDB
@testable import FinchCore

/// Refunds lower what a spending budget has used (finch#1052). The rule itself is
/// pinned against the web by the `refund-*` selector fixtures; here it runs over real
/// entries, plus the parts only this app has: the budget's list and the widget figure.
final class BudgetRefundTests: XCTestCase {

    private func ledger() throws -> DatabaseQueue {
        let q = try TestSeed.base()   // l1 (USD) / a1 / c1 (Food)
        try q.write { db in
            for (id, currency) in [("a2", "USD"), ("yen", "JPY")] {
                try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES (?,'l1',?,'cash',?,0,1,1,1,datetime('now'),datetime('now'))", arguments: [id, id, currency])
            }
            for (id, parent) in [("c1-sub", "c1"), ("c2", nil)] as [(String, String?)] {
                try db.execute(sql: "INSERT INTO categories (id,ledger_id,parent_id,name,kind,sort_order,created_at,updated_at) VALUES (?,'l1',?,?,'expense',1,datetime('now'),datetime('now'))", arguments: [id, parent, id])
            }
            try db.execute(sql: "INSERT INTO exchange_rates (date,currency,rate) VALUES ('2026-04-01','JPY',0.0067)")
        }
        return q
    }

    private func add(_ q: DatabaseQueue, _ amount: Double, _ category: String = "c1", account: String = "a1",
                     date: String = "2026-04-10", more: [String: JSONValue] = [:]) throws {
        var args: [String: JSONValue] = [
            "ledgerId": .string("l1"), "accountId": .string(account), "amount": .double(amount), "merchant": .string("Shop"),
            "categoryId": .string(category), "date": .string(date), "kind": .string(amount > 0 ? "refund" : "expense"),
            "skipRules": .bool(true)]
        args.merge(more) { _, new in new }
        try Apply.apply(dbQueue: q, action: "addTransaction", args: Args(args))
    }
    private func split(_ q: DatabaseQueue, _ c1: Double, _ c2: Double) throws {
        let id = try q.read { db in try String.fetchOne(db, sql: "SELECT id FROM postings WHERE account_id IS NOT NULL ORDER BY rowid DESC LIMIT 1")! }
        try Apply.apply(dbQueue: q, action: "setTransactionSplits", args: Args(["id": .string(id), "splits": .array([
            .object(["categoryId": .string("c1"), "amount": .double(c1)]),
            .object(["categoryId": .string("c2"), "amount": .double(c2)])])]))
    }
    private func shares(_ a1: Double, _ a2: Double) -> [String: JSONValue] {
        ["accountId": .null, "currency": .string("USD"), "accounts": .array([
            .object(["accountId": .string("a1"), "amount": .double(a1)]),
            .object(["accountId": .string("a2"), "amount": .double(a2)])])]
    }

    private func budget(_ amount: Double = 400, categories: [String] = [], accounts: [String] = [],
                        type: String = "expense", warningPct: Double = 80) -> BudgetRow {
        BudgetRow(id: "b1", ledgerId: "l1", groupId: nil, name: "B", type: type, amount: amount, saved: 0,
                  carryForward: 0, frequency: "monthly", startDate: "2026-03-01", endDate: nil, isRecurring: 1,
                  rollover: 0, rolloverLimit: nil, pendingAmount: nil, lastRolledPeriod: nil,
                  accountIds: accounts, categoryIds: categories, warningPct: warningPct)
    }

    /// The spending the web's rollover counts for April (`spentInRange` in
    /// `lib/budgets/rollover.ts`): the plain category legs of confirmed expenses and refunds,
    /// and of one paid from several accounts only the filtered accounts' part. The rollover
    /// runs on the web only; this app reads what it stored.
    private func rolloverSpent(_ q: DatabaseQueue, categories: [String], accounts: [String]) throws -> Double {
        func list(_ ids: [String]) -> String { ids.map { "'\($0)'" }.joined(separator: ",") }
        let part = accounts.isEmpty ? "1" : """
            (SELECT SUM(CASE WHEN a.account_id IN (\(list(accounts))) THEN a.amount_base ELSE 0 END) / SUM(a.amount_base)
               FROM postings a WHERE a.entry_id = e.id AND a.account_id IS NOT NULL)
            """
        return try q.read { db in try Double.fetchOne(db, sql: """
            SELECT COALESCE(ROUND(SUM(p.amount_base * \(part)), 2), 0) FROM postings p JOIN entries e ON e.id = p.entry_id
             WHERE e.ledger_id = 'l1' AND e.date BETWEEN '2026-04-01' AND '2026-04-30'
               AND e.kind IN ('expense','refund') AND e.status = 'confirmed' AND p.account_id IS NULL
               AND (p.category_id IS NULL OR (SELECT c.kind FROM categories c WHERE c.id = p.category_id) != 'equity')
               \(categories.isEmpty ? "" : "AND p.category_id IN (\(list(categories)))")
               \(accounts.isEmpty ? "" : "AND EXISTS (SELECT 1 FROM postings a WHERE a.entry_id = e.id AND a.account_id IN (\(list(accounts))))")
            """)! }
    }

    func test_usedIsTheSpendingTheRolloverCounts() throws {
        let q = try ledger()
        try add(q, -300); try add(q, 300, date: "2026-04-12")                 // in full
        try add(q, -80.55, "c1-sub"); try add(q, 20.05, "c1-sub")             // in part, one level down
        try add(q, -100, account: "a2"); try split(q, -60, -40)
        try add(q, 50, account: "a2"); try split(q, 20, 30)
        try add(q, -6123, account: "yen"); try add(q, 3001, account: "yen")
        try add(q, -90, more: shares(-50, -40)); try add(q, 30, more: shares(20, 10))
        try add(q, -10, "c2"); try add(q, 75, "c2", date: "2026-04-30")       // more than was spent
        try add(q, 40, more: ["status": .string("pending")])
        try add(q, -15, date: "2026-05-02"); try add(q, 60, date: "2026-05-03")
        let txns = try Projection.run(dbQueue: q, ledgerId: "l1")
        let nodes = [CategoryNode(id: "c1", parentId: nil), CategoryNode(id: "c1-sub", parentId: "c1"), CategoryNode(id: "c2", parentId: nil)]

        let filters: [(categories: [String], covered: [String], accounts: [String])] = [
            (["c1"], ["c1", "c1-sub"], []), (["c2"], ["c2"], []), ([], [], ["yen"]), ([], [], ["a1", "a2"]),
            (["c1"], ["c1", "c1-sub"], ["a1", "a2"]), ([], [], []),
            // Each paid its share of a purchase made on both.
            ([], [], ["a1"]), ([], [], ["a2"]), (["c1"], ["c1", "c1-sub"], ["a2"]),
        ]
        for f in filters {
            let used = Selectors.budgetProgress(budget(categories: f.categories, accounts: f.accounts), txns, "2026-04-30", nodes).used
            XCTAssertEqual(used, try rolloverSpent(q, categories: f.covered, accounts: f.accounts), accuracy: 0.0001, "\(f)")
            XCTAssertNotEqual(used, 0, "\(f)")
        }
        XCTAssertEqual(Selectors.budgetProgress(budget(categories: ["c2"]), txns, "2026-04-30", nodes).used, -55, accuracy: 0.0001)
    }

    private func tx(_ id: String, _ amount: Double, _ date: String, kind: String? = nil, pending: Bool = false, category: String = "c1") -> Tx {
        Tx(id: id, merchant: "M", category: category, amount: amount, account: "a1", date: date, pending: pending,
           ledgerId: "l1", kind: kind ?? (amount > 0 ? "refund" : "expense"))
    }

    /// The rows under the figure add up to it.
    func test_theBudgetListsItsRefunds() {
        let txns = [tx("jacket", -300, "2026-04-03"), tx("back", 100, "2026-04-10"), tx("later", 50, "2026-04-11", pending: true),
                    tx("bus", 70, "2026-04-12", category: "c2"), tx("gift", 20, "2026-04-13", kind: "income")]
        let b = budget(categories: ["c1"])
        let rows = Selectors.budgetMatchedTransactions(b, txns, "2026-04-20")
        XCTAssertEqual(rows.map(\.id), ["back", "jacket"])
        XCTAssertEqual(-rows.reduce(0) { $0 + $1.amount }, Selectors.budgetProgress(b, txns, "2026-04-20").used)
    }

    /// The refund lowers the period it is dated in, which can go below zero.
    func test_aRefundInALaterPeriod() {
        let txns = [tx("jacket", -300, "2026-03-28"), tx("back", 300, "2026-04-02"), tx("lunch", -40, "2026-04-10")]
        let points = Selectors.budgetCycleHistory(budget(100, categories: ["c1"]), txns, "2026-04-20")
        XCTAssertEqual(points.map(\.used), [300, -260])
        XCTAssertEqual(points.map(\.over), [true, false])
        let p = Selectors.budgetProgress(budget(100, categories: ["c1"]), txns, "2026-04-20")
        XCTAssertEqual([p.used, p.remaining], [-260, 360])
        XCTAssertEqual(p.pct, -260)
    }

    /// An income budget still adds money in, refunds too, as before.
    func test_incomeBudgetsAreUnchanged() {
        let txns = [tx("pay", 500, "2026-04-01", kind: "income"), tx("back", 20, "2026-04-02"), tx("lunch", -40, "2026-04-03")]
        XCTAssertEqual(Selectors.budgetProgress(budget(type: "income"), txns, "2026-04-20").used, 520)
    }

    /// The widget and the Watch: refunds lower the share used, below zero too.
    func test_budgetUsedPct_netsRefunds() {
        let b = [budget(categories: ["c1"])]
        XCTAssertEqual(WidgetSnapshot.budgetUsedPct(b, [tx("a", -300, "2026-04-03"), tx("b", 100, "2026-04-04")], "2026-04-20", []), 50)
        XCTAssertEqual(WidgetSnapshot.budgetUsedPct(b, [tx("a", -300, "2026-04-03"), tx("b", 300, "2026-04-04")], "2026-04-20", []), 0)
        XCTAssertEqual(WidgetSnapshot.budgetUsedPct(b, [tx("b", 100, "2026-04-04")], "2026-04-20", []), -25)
    }
}
