import Foundation
import GRDB

/// Budgets domain — port of lib/db/domain/budgets/mutations.ts (the budget
/// actions; the budget-group actions live in Groups.swift). create() wraps its
/// INSERT in Dedup.wrap for a friendly duplicate-name error.
public enum Budgets {

    // MARK: Carry-over (port of the web's lib/budgets/rollover.ts)

    /// The columns that say which periods a budget has.
    private struct Cycle {
        var frequency: String, startDate: String, endDate: String?, isRecurring: Int

        init(frequency: String, startDate: String, endDate: String?, isRecurring: Int) {
            self.frequency = frequency; self.startDate = startDate
            self.endDate = endDate; self.isRecurring = isRecurring
        }
        init(_ b: Row) {
            self.init(frequency: b["frequency"], startDate: b["start_date"], endDate: b["end_date"],
                      isRecurring: (b["is_recurring"] as Int?) ?? 1)
        }

        /// Whether the web's rollover works on this budget: it repeats, has started and
        /// has not ended. Any other keeps the carry-over it has: nothing would work it
        /// out again after a reset (finch#1053).
        func rolls(_ today: String) -> Bool {
            if let endDate, !endDate.isEmpty, endDate < today { return false }
            return isRecurring == 1 && startDate <= today
        }

        /// The first day of the period `day` falls in, which is also the period's name.
        func period(of day: String) -> String { Selectors.cycleWindow(frequency, startDate, day).from }

        private func period(before period: String) -> String {
            self.period(of: Selectors.ymd(Selectors.addDays(Selectors.date(period), -1)))
        }

        /// The latest period of a running budget to have closed by `today`. Nil while its
        /// first is open, and for a budget that isn't running.
        func lastClosedPeriod(_ today: String) -> String? {
            guard rolls(today) else { return nil }
            let current = period(of: today)
            return current == period(of: startDate) ? nil : period(before: current)
        }

        /// The start date a running budget starts over from: that of the period in
        /// progress, so the closed ones are gone from every later count. A shortened one
        /// (Feb 28 for a cycle on the 31st) would move the cycle to the 28th for good, so
        /// then it is the last period before it to start on the cycle's own day. Any other
        /// budget keeps its own.
        func restartDate(_ today: String) -> String {
            guard rolls(today) else { return startDate }
            var start = period(of: today)
            if ["monthly", "quarterly", "yearly"].contains(frequency) {
                let day = period(of: startDate).suffix(2)
                while start.suffix(2) != day { start = period(before: start) }
            }
            return start
        }
    }

    /// Today as the engine stamps it: the UTC day, like the web's `nowIso()`.
    private static func utcToday() -> String { String(ISO8601DateFormatter().string(from: Date()).prefix(10)) }

    /// What one transaction touches (the web's `Touched`).
    struct Touched { let date: String; let categoryIds: [String]; let accountIds: [String] }

    /// Reset the cached rollover (last_rolled_period → NULL, carry_forward → 0) on
    /// budgets that one of these transactions falls under, in a period at or before the
    /// last rolled one. The web then replays the periods. iOS doesn't roll budgets
    /// itself, so this matters for a ledger the web has opened; a budget made here has
    /// a null last_rolled_period and is skipped.
    ///
    /// A budget that isn't running keeps what it has (`Cycle.rolls`). A write to many
    /// rows hands them all over at once, so each budget is worked on once.
    static func invalidateRollover(_ db: Database, _ touched: [Touched], today: String = utcToday()) throws {
        guard !touched.isEmpty else { return }
        for b in try Row.fetchAll(db, sql: """
            SELECT id, frequency, start_date, end_date, is_recurring, last_rolled_period, account_ids, category_ids
              FROM budgets WHERE last_rolled_period IS NOT NULL
            """) {
            let cycle = Cycle(b)
            guard cycle.rolls(today) else { continue }
            let lastRolled: String = b["last_rolled_period"]
            let bCats = parseIds(b["category_ids"]), bAccts = parseIds(b["account_ids"])
            // A budget on a category covers its subcategories too (as progress does).
            let covered = try withDescendants(db, bCats)
            // One transaction has to match on all three: two that match a part each don't.
            let affected = touched.contains { t in
                (bCats.isEmpty || t.categoryIds.contains(where: covered.contains))
                    && (bAccts.isEmpty || t.accountIds.contains(where: bAccts.contains))
                    && cycle.period(of: t.date) <= lastRolled
            }
            if affected { try resetRollover(db, b["id"]) }
        }
    }

    private static func resetRollover(_ db: Database, _ id: String) throws {
        try db.execute(sql: "UPDATE budgets SET last_rolled_period = NULL, carry_forward = 0, updated_at = datetime('now') WHERE id = ?", arguments: [id])
    }

    /// `ids` plus every category below them. Mirrors the web's `withDescendants`.
    static func withDescendants(_ db: Database, _ ids: [String]) throws -> Set<String> {
        if ids.isEmpty { return [] }
        let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
        return Set(try String.fetchAll(db, sql: """
            WITH RECURSIVE sub(id) AS (
              SELECT id FROM categories WHERE id IN (\(marks))
              UNION SELECT c.id FROM categories c JOIN sub ON c.parent_id = sub.id
            ) SELECT id FROM sub
            """, arguments: StatementArguments(ids)))
    }

    /// Nil for a transaction no rollover counts: anything but an expense or a refund.
    /// Every account that paid is in it: a budget may cover only the second one.
    private static func touches(_ db: Database, _ entryId: String) throws -> Touched? {
        guard let date = try String.fetchOne(db, sql: "SELECT date FROM entries WHERE id = ? AND kind IN ('expense','refund')",
                                             arguments: [entryId]) else { return nil }
        let legs = try Row.fetchAll(db, sql: "SELECT account_id, category_id FROM postings WHERE entry_id = ?", arguments: [entryId])
        let accounts = legs.compactMap { $0["account_id"] as String? }
        if accounts.isEmpty { return nil }
        return Touched(date: date, categoryIds: legs.compactMap { $0["category_id"] as String? }, accountIds: accounts)
    }

    /// Feed what these entries touch (web `txTouches`) to `invalidateRollover`.
    /// Call BEFORE deleting an entry (it reads the entry's postings).
    static func invalidateForEntries(_ db: Database, _ entryIds: [String]) throws {
        try invalidateRollover(db, try entryIds.compactMap { try touches(db, $0) })
    }

    static func invalidateForEntry(_ db: Database, _ entryId: String) throws {
        try invalidateForEntries(db, [entryId])
    }

    private static func parseIds(_ raw: String?) -> [String] {
        guard let raw, let d = raw.data(using: .utf8), let arr = try? JSONDecoder().decode([String].self, from: d) else { return [] }
        return arr
    }

    public static let handlers: [ActionName: Apply.Handler] = [
        .createBudget: create,
        .updateBudget: update,
        .updateBudgetCycle: updateCycle,
        .clearPendingAmount: clearPending,
        .removeBudget: remove,
    ]

    /// JSON array text, or nil for an empty list — matches the web `idsToJson`
    /// (`ids.length ? JSON.stringify(ids) : null`), so the column stores NULL.
    private static func idsToJson(_ ids: [String]) -> String? {
        if ids.isEmpty { return nil }
        return (try? JSONEncoder().encode(ids)).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func create(_ db: Database, _ args: Args) throws {
        struct A: Decodable {
            let id: String?; let ledgerId: String?; let groupId: String?; let name: String; let type: String?
            let amount: Double; let saved: Double?; let frequency: String?; let startDate: String?; let endDate: String?
            let startTime: String?; let endTime: String?
            let isRecurring: Double?; let rolloverLimit: Double?
            let accountIds: [String]?; let categoryIds: [String]?
            let tagIds: [String]?; let counterpartyIds: [String]?; let warningPct: Double?
            let notes: String?; let icon: String?; let color: String?
        }
        let a = try args.to(A.self)
        let name = a.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { throw I18nError("error.required.budgetName", [:], "Budget name is required") }
        let type = a.type == "income" ? "income" : "expense"
        if !(a.amount > 0) { throw I18nError("error.budget.amountGt0", [:], "Budget amount must be greater than 0") }
        let rollover = (args.values["rollover"]?.isTruthy ?? false) ? 1 : 0
        let isRecurring = a.isRecurring.map { Int($0) } ?? (type == "income" ? 0 : 1)
        let startDate = a.startDate ?? String(ISO8601DateFormatter().string(from: Date()).prefix(10))
        // UNIQUE(ledger_id, name, frequency, start_date) → friendly dup error (web parity).
        try Dedup.wrap {
            try db.execute(sql: """
                INSERT INTO budgets (id, ledger_id, group_id, name, kind, amount, saved, carry_forward,
                    frequency, start_date, start_time, end_date, end_time, is_recurring, rollover, rollover_limit,
                    account_ids, category_ids, tag_ids, counterparty_ids, warning_pct, notes, icon, color, created_at, updated_at)
                VALUES (?,?,?,?,?,?,?,0,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,datetime('now'),datetime('now'))
                """, arguments: [a.id ?? Entries.newId("bgt"), a.ledgerId ?? "personal", a.groupId, name, type,
                                 a.amount, a.saved ?? 0, a.frequency ?? "monthly", startDate, a.startTime,
                                 a.endDate, a.endTime, isRecurring,
                                 rollover, a.rolloverLimit, idsToJson(a.accountIds ?? []), idsToJson(a.categoryIds ?? []),
                                 idsToJson(a.tagIds ?? []), idsToJson(a.counterpartyIds ?? []),
                                 a.warningPct ?? 80, a.notes, a.icon, a.color])
        }
    }

    private static let cols: [String: String] = [
        "groupId": "group_id", "name": "name", "type": "kind", "amount": "amount", "frequency": "frequency",
        "startDate": "start_date", "startTime": "start_time", "endDate": "end_date", "endTime": "end_time",
        "isRecurring": "is_recurring", "rollover": "rollover",
        "rolloverLimit": "rollover_limit", "accountIds": "account_ids", "categoryIds": "category_ids",
        "tagIds": "tag_ids", "counterpartyIds": "counterparty_ids", "saved": "saved", "warningPct": "warning_pct", "notes": "notes", "icon": "icon", "color": "color",
    ]

    static func update(_ db: Database, _ args: Args) throws {
        guard let id = args.idString else { throw I18nError("error.invalidArgs", [:], "updateBudget requires an id") }
        let patch = args.patchObject
        if let n = patch["name"], !n.isNonEmptyTrimmedString { throw I18nError("error.required.budgetName", [:], "Budget name is required") }
        if let amt = patch["amount"], let a = amt.asDouble, !(a > 0) { throw I18nError("error.budget.amountGt0", [:], "Budget amount must be greater than 0") }

        // Amount-only edit on a recurring budget → stage it for the next cycle.
        if patch.count == 1, let amt = patch["amount"]?.asDouble {
            if try Int.fetchOne(db, sql: "SELECT is_recurring FROM budgets WHERE id = ?", arguments: [id]) == 1 {
                try db.execute(sql: "UPDATE budgets SET pending_amount = ?, updated_at = datetime('now') WHERE id = ?", arguments: [amt, id])
                return
            }
        }

        var sets: [String] = []
        var bind: [DatabaseValueConvertible?] = []
        for (key, col) in cols where patch.keys.contains(key) {
            sets.append("\(col) = ?")
            if key == "accountIds" || key == "categoryIds" || key == "tagIds" || key == "counterpartyIds" {
                bind.append(idsToJson(patch[key]!.asStringArray))
            } else { bind.append(patch[key]!.sqlBind) }
        }
        if sets.isEmpty { return }
        sets.append("updated_at = datetime('now')")
        bind.append(id)
        let before = try rolloverState(db, id)
        try db.execute(sql: "UPDATE budgets SET \(sets.joined(separator: ", ")) WHERE id = ?", arguments: StatementArguments(bind))
        try resetIfCoverageChanged(db, id, before: before)
    }

    private static func rolloverState(_ db: Database, _ id: String) throws -> Row? {
        try Row.fetchOne(db, sql: """
            SELECT frequency, start_date, end_date, is_recurring, last_rolled_period, account_ids, category_ids
              FROM budgets WHERE id = ?
            """, arguments: [id])
    }

    /// After an edit, reset the carry-over of a running budget that now covers other
    /// accounts or categories, or that runs again after a time when `invalidateRollover`
    /// passed it over. The web's `editBudgetWithRollover` works the amount out on the
    /// spot; without a rollover engine, iOS leaves that to the web's next catch-up.
    private static func resetIfCoverageChanged(_ db: Database, _ id: String, before: Row?) throws {
        let today = utcToday()
        guard let before, before["last_rolled_period"] as String? != nil,
              let after = try rolloverState(db, id), Cycle(after).rolls(today) else { return }
        let sameFilters = ["account_ids", "category_ids"].allSatisfy {
            Set(parseIds(before[$0])) == Set(parseIds(after[$0]))
        }
        if sameFilters && Cycle(before).rolls(today) { return }
        try resetRollover(db, id)
    }

    static func updateCycle(_ db: Database, _ args: Args) throws { try updateCycle(db, args, today: utcToday()) }

    /// Apply a cycle change at once: a staged amount is dropped, and the budget starts
    /// over with nothing carried over, as that amount belonged to the old cycle
    /// (finch#1053). A running budget starts at the new cycle's current period
    /// (`Cycle.restartDate`), so its closed periods can't be carried over later either.
    static func updateCycle(_ db: Database, _ args: Args, today: String) throws {
        guard let id = args.idString else { throw I18nError("error.invalidArgs", [:], "updateBudgetCycle requires an id") }
        let patch = args.patchObject
        let validFreqs: Set<String> = ["daily", "weekly", "biweekly", "monthly", "quarterly", "yearly"]
        guard let frequency = patch["frequency"]?.asString, validFreqs.contains(frequency) else {
            throw I18nError("error.budget.unknownFreq", ["freq": patch["frequency"]?.asString ?? "nil"], "Unknown frequency")
        }
        guard let startDate = patch["startDate"]?.asString, isYMD(startDate) else {
            throw I18nError("error.budget.dateFormat", [:], "startDate must be YYYY-MM-DD")
        }
        if let amt = patch["amount"]?.asDouble, !(amt > 0) { throw I18nError("error.budget.amountGt0", [:], "Budget amount must be greater than 0") }
        // The turnover time travels with the start date it belongs to; malformed
        // values are rejected here rather than silently skewing the cycle window,
        // which is plain "HH:mm" string comparison.
        if let t = patch["startTime"]?.asString, !isHM(t) {
            throw I18nError("error.budget.timeFormat", [:], "startTime must be HH:mm")
        }
        guard let existing = try Row.fetchOne(db, sql: "SELECT amount, end_date, end_time, is_recurring FROM budgets WHERE id = ?", arguments: [id]) else {
            throw I18nError("error.notFound.budget", [:], "Budget not found")
        }
        let amount = patch["amount"]?.asDouble ?? (existing["amount"] as Double)
        // undefined keeps existing; explicit (incl. null) sets it.
        let startTime: String? = patch["startTime"]?.asString
        let endDate: String? = patch.keys.contains("endDate") ? patch["endDate"]?.asString : (existing["end_date"] as String?)
        let endTime: String? = patch.keys.contains("endTime") ? patch["endTime"]?.asString : (existing["end_time"] as String?)
        var cycle = Cycle(frequency: frequency, startDate: startDate, endDate: endDate,
                          isRecurring: (existing["is_recurring"] as Int?) ?? 1)
        cycle.startDate = cycle.restartDate(today)
        // The start date can move onto that of another budget with this name.
        try Dedup.wrap {
            try db.execute(sql: """
                UPDATE budgets SET amount = ?, frequency = ?, start_date = ?, start_time = ?, end_date = ?, end_time = ?,
                    pending_amount = NULL, carry_forward = 0, last_rolled_period = ?, updated_at = datetime('now')
                 WHERE id = ?
                """, arguments: [amount, frequency, cycle.startDate, startTime, endDate, endTime,
                                 // Nil, unless the start date is a period or more back.
                                 cycle.lastClosedPeriod(today), id])
        }
    }

    static func clearPending(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let id: String }
        try db.execute(sql: "UPDATE budgets SET pending_amount = NULL, updated_at = datetime('now') WHERE id = ?", arguments: [try args.to(A.self).id])
    }

    static func remove(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let id: String }
        try db.execute(sql: "DELETE FROM budgets WHERE id = ?", arguments: [try args.to(A.self).id])
    }
}
