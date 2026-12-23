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

        /// Whether `rollIfDue` works on this budget: it repeats, has started and has not
        /// ended. Any other keeps the carry-over it has: nothing would work it out again
        /// after a reset (finch#1053).
        func rolls(_ today: String) -> Bool {
            if let endDate, !endDate.isEmpty, endDate < today { return false }
            return isRecurring == 1 && startDate <= today
        }

        /// The whole days of the period `day` falls in.
        func window(_ day: String) -> CycleWindow { Selectors.cycleWindow(frequency, startDate, day) }

        /// The first day of the period `day` falls in, which is also the period's name.
        func period(of day: String) -> String { window(day).from }

        private func shifted(_ day: String, _ n: Int) -> String { Selectors.ymd(Selectors.addDays(Selectors.date(day), n)) }
        private func period(before period: String) -> String { self.period(of: shifted(period, -1)) }
        func period(after period: String) -> String { self.period(of: shifted(window(period).to, 1)) }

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

    /// The columns the turnover reads and writes.
    private struct Rolling {
        let id: String, ledgerId: String, type: String, amount: Double, carryForward: Double, pendingAmount: Double?
        let rollover: Int, rolloverLimit: Double?, lastRolled: String?, cycle: Cycle
        var accountIds: [String], categoryIds: [String]

        init(_ b: Row) {
            id = b["id"]; ledgerId = b["ledger_id"]; type = b["kind"]; amount = b["amount"]
            carryForward = (b["carry_forward"] as Double?) ?? 0; pendingAmount = b["pending_amount"]
            rollover = (b["rollover"] as Int?) ?? 0; rolloverLimit = b["rollover_limit"]
            lastRolled = b["last_rolled_period"]; cycle = Cycle(b)
            accountIds = Budgets.parseIds(b["account_ids"]); categoryIds = Budgets.parseIds(b["category_ids"])
        }
    }

    private static func rolling(_ db: Database, id: String? = nil) throws -> [Rolling] {
        try Row.fetchAll(db, sql: """
            SELECT id, ledger_id, kind, amount, carry_forward, frequency, start_date, end_date, is_recurring,
                   rollover, rollover_limit, pending_amount, last_rolled_period, account_ids, category_ids
              FROM budgets\(id == nil ? "" : " WHERE id = ?")
            """, arguments: id.map { [$0] } ?? []).map(Rolling.init)
    }

    /// Which category legs a budget counts from `from` to `to`, as a condition on
    /// `postings p` joined to `entries e`, and its values.
    private static func countedLegs(_ b: Rolling, _ from: String, _ to: String) -> (sql: String, args: StatementArguments) {
        var sql = """
            e.ledger_id = ? AND e.date BETWEEN ? AND ? AND e.kind IN ('expense','refund') AND e.status = 'confirmed'
            AND p.account_id IS NULL
            AND (p.category_id IS NULL OR (SELECT c.kind FROM categories c WHERE c.id = p.category_id) != 'equity')
            """
        var args: StatementArguments = [b.ledgerId, from, to]
        // No categories, or no accounts, means every one.
        if !b.categoryIds.isEmpty {
            sql += " AND p.category_id IN (\(descendantsSQL(b.categoryIds.count)))"
            args += StatementArguments(b.categoryIds)
        }
        if !b.accountIds.isEmpty {
            sql += " AND EXISTS (SELECT 1 FROM postings ap WHERE ap.entry_id = e.id AND ap.account_id IN (\(marks(b.accountIds.count))))"
            args += StatementArguments(b.accountIds)
        }
        return (sql, args)
    }

    /// What a period's confirmed expenses, less refunds, come to under the budget's
    /// category and account filters, as `Selectors.budgetProgress` counts it: a budget on
    /// some of the accounts that paid for a purchase counts what those accounts paid
    /// (finch#1052). As on the web, tag and merchant filters and a turnover time are not
    /// applied here.
    private static func spent(_ db: Database, _ b: Rolling, _ base: String, _ from: String, _ to: String) throws -> Double {
        let counted = countedLegs(b, from, to)
        var amount = "p.amount_base"
        var args = StatementArguments()
        if !b.accountIds.isEmpty {
            // These accounts' part of what the entry's accounts paid: exactly 1 when one
            // account paid, so only a purchase or refund on several is scaled.
            amount = """
                p.amount_base * (
                  SELECT SUM(CASE WHEN ap.account_id IN (\(marks(b.accountIds.count))) THEN ap.amount_base ELSE 0 END) / SUM(ap.amount_base)
                    FROM postings ap WHERE ap.entry_id = e.id AND ap.account_id IS NOT NULL)
                """
            args += StatementArguments(b.accountIds)
        }
        // To the base currency's digits, never fewer than 2: older rows were stored to
        // the cent whatever the currency (finch#926).
        args += [max(2, Currencies.minorUnits(for: base))]
        return try Double.fetchOne(db, sql: """
            SELECT COALESCE(ROUND(SUM(\(amount)), ?), 0)
              FROM postings p JOIN entries e ON e.id = p.entry_id WHERE \(counted.sql)
            """, arguments: args + counted.args) ?? 0
    }

    private static func ledgerBase(_ db: Database, _ ledgerId: String) throws -> String {
        try String.fetchOne(db, sql: "SELECT base_currency FROM ledgers WHERE id = ?", arguments: [ledgerId]) ?? "USD"
    }

    /// The carry-over once `period` has closed, when `carry` came into it and the limit
    /// was `amount`: what is left of a spending budget that carries over, up to its cap;
    /// otherwise `carry`.
    private static func carry(_ db: Database, _ b: Rolling, _ base: String, amount: Double,
                              after period: String, _ carry: Double) throws -> Double {
        guard b.rollover == 1, b.type == "expense" else { return carry }
        let window = b.cycle.window(period)
        let leftover = max(0, amount + carry - (try spent(db, b, base, window.from, window.to)))
        return Currencies.roundToMinorUnits(b.rolloverLimit.map { min(leftover, $0) } ?? leftover, for: base)
    }

    /// Close every period that is over, on every running budget of every ledger. For each
    /// one, oldest first: what is left carries into the next (if the budget carries over),
    /// then an amount staged for the next period becomes the limit. Port of the web's
    /// `rollBudgetsIfDue`.
    ///
    /// The app runs it on its own, never as an action: it isn't a user's change, so the
    /// overwrite warning doesn't count it, and it isn't synced, as every device closes the
    /// same periods itself. With nothing due it writes nothing. `today` is the user's
    /// calendar day: a period is over at local midnight.
    ///
    /// Returns how many periods it closed.
    @discardableResult
    public static func rollIfDue(_ db: Database, today: String = localToday()) throws -> Int {
        var rolled = 0
        for b in try rolling(db) {
            guard let target = b.cycle.lastClosedPeriod(today), b.lastRolled.map({ $0 < target }) ?? true else { continue }
            let base = try ledgerBase(db, b.ledgerId)
            var last = b.lastRolled, amount = b.amount, carried = b.carryForward, pending = b.pendingAmount
            while last.map({ $0 < target }) ?? true {
                let period = last.map(b.cycle.period(after:)) ?? b.cycle.period(of: b.cycle.startDate)
                if period > target { break }
                // The period that closes still had the limit from before the staged one.
                carried = try carry(db, b, base, amount: amount, after: period, carried)
                if let staged = pending { amount = staged; pending = nil }
                last = period
                rolled += 1
            }
            if last == b.lastRolled { continue }
            try db.execute(sql: """
                UPDATE budgets SET amount = ?, carry_forward = ?, pending_amount = ?, last_rolled_period = ?,
                       updated_at = datetime('now') WHERE id = ?
                """, arguments: [amount, carried, pending, last, b.id])
        }
        return rolled
    }

    /// Work the carry-over out again for the periods already closed, from the first one.
    /// Neither the marker nor a staged amount moves.
    private static func recalculate(_ db: Database, _ b: Rolling, through lastRolled: String) throws {
        let base = try ledgerBase(db, b.ledgerId)
        var carried = 0.0
        var period = b.cycle.period(of: b.cycle.startDate)
        while period <= lastRolled {
            carried = try carry(db, b, base, amount: b.amount, after: period, carried)
            period = b.cycle.period(after: period)
        }
        try db.execute(sql: "UPDATE budgets SET carry_forward = ?, updated_at = datetime('now') WHERE id = ?", arguments: [carried, b.id])
    }

    /// Have a budget's closed periods counted again: now if an amount is staged, else by
    /// the next `rollIfDue`. That one would take the reset for periods nobody closed yet,
    /// and apply the staged amount at the first of them.
    private static func countAgain(_ db: Database, _ b: Rolling, through lastRolled: String) throws {
        if b.pendingAmount != nil { return try recalculate(db, b, through: lastRolled) }
        try db.execute(sql: "UPDATE budgets SET last_rolled_period = NULL, carry_forward = 0, updated_at = datetime('now') WHERE id = ?", arguments: [b.id])
    }

    /// Today where finch runs, `YYYY-MM-DD` on the Gregorian calendar: a budget's period
    /// is over at midnight there, not at midnight UTC. The web's `localToday`.
    public static func localToday(at now: Date = Date()) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = NSTimeZone.default
        let c = calendar.dateComponents([.year, .month, .day], from: now)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    /// What one transaction touches (the web's `Touched`).
    struct Touched { let date: String; let categoryIds: [String]; let accountIds: [String] }

    /// After a write, have the closed periods counted again for every budget that one of
    /// these transactions falls under in one of them. Of an edit, pass the transaction as
    /// it was before and as it is after (`touches`), and call this AFTER the write: a
    /// budget with a staged amount is counted on the spot.
    ///
    /// A budget that isn't running keeps what it has (`Cycle.rolls`). A write to many
    /// rows hands them all over at once, so each budget is worked on once.
    static func invalidateRollover(_ db: Database, _ touched: [Touched], today: String = localToday()) throws {
        guard !touched.isEmpty else { return }
        for b in try rolling(db) {
            guard let lastRolled = b.lastRolled, b.cycle.rolls(today) else { continue }
            // A budget on a category covers its subcategories too (as progress does).
            let covered = try withDescendants(db, b.categoryIds)
            // One transaction has to match on all three: two that match a part each don't.
            let affected = touched.contains { t in
                (b.categoryIds.isEmpty || t.categoryIds.contains(where: covered.contains))
                    && (b.accountIds.isEmpty || t.accountIds.contains(where: b.accountIds.contains))
                    && t.date >= b.cycle.startDate && b.cycle.period(of: t.date) <= lastRolled
            }
            if affected { try countAgain(db, b, through: lastRolled) }
        }
    }

    /// Run `edit` on a budget, then recalculate its carry-over if the budget now covers
    /// other accounts or categories, or runs again after a time when `invalidateRollover`
    /// passed it over. The closed periods are counted with the limit and the rollover
    /// setting from before the edit: new ones saved with it count from the period in
    /// progress. The web's `editBudgetWithRollover`.
    private static func editWithRollover(_ db: Database, _ id: String, today: String = localToday(), _ edit: () throws -> Void) throws {
        let before = try rolling(db, id: id).first
        try edit()
        guard var before, let lastRolled = before.lastRolled,
              let after = try rolling(db, id: id).first, after.cycle.rolls(today) else { return }
        let sameFilters = Set(before.accountIds) == Set(after.accountIds) && Set(before.categoryIds) == Set(after.categoryIds)
        if sameFilters && before.cycle.rolls(today) { return }
        before.accountIds = after.accountIds
        before.categoryIds = after.categoryIds
        try recalculate(db, before, through: lastRolled)
    }

    /// Run `edit`, which merges, moves or deletes categories, then have the closed periods
    /// counted again for every budget on a category that now counts other spending in them
    /// (finch#1063). It compares the category legs counted before and after, so a change
    /// that stays inside a budget leaves its carry-over alone: a recount would apply
    /// today's limit to every old period. A budget on every category is never affected.
    ///
    /// A budget left with no category that exists keeps what it has: it counts nothing any
    /// more, and would carry a full limit over for every closed period. Giving it another
    /// category recalculates it (`editWithRollover`). The web's `editCategoriesWithRollover`.
    static func editCategoriesWithRollover(_ db: Database, today: String = localToday(), _ edit: () throws -> Void) throws {
        func closedLegs(_ b: Rolling, _ lastRolled: String) throws -> Set<String> {
            let counted = countedLegs(b, b.cycle.period(of: b.cycle.startDate), b.cycle.window(lastRolled).to)
            return try String.fetchSet(db, sql: "SELECT p.id FROM postings p JOIN entries e ON e.id = p.entry_id WHERE \(counted.sql)",
                                       arguments: counted.args)
        }
        var before: [String: Set<String>] = [:]
        for b in try rolling(db) where !b.categoryIds.isEmpty && b.cycle.rolls(today) {
            if let lastRolled = b.lastRolled { before[b.id] = try closedLegs(b, lastRolled) }
        }
        try edit()
        if before.isEmpty { return }
        for b in try rolling(db) {
            guard let legs = before[b.id], let lastRolled = b.lastRolled,
                  try !withDescendants(db, b.categoryIds).isEmpty else { continue }
            if try closedLegs(b, lastRolled) != legs { try countAgain(db, b, through: lastRolled) }
        }
    }

    private static func marks(_ n: Int) -> String { Array(repeating: "?", count: n).joined(separator: ",") }

    private static func descendantsSQL(_ n: Int) -> String {
        """
        WITH RECURSIVE sub(id) AS (
          SELECT id FROM categories WHERE id IN (\(marks(n)))
          UNION SELECT c.id FROM categories c JOIN sub ON c.parent_id = sub.id
        ) SELECT id FROM sub
        """
    }

    /// `ids` plus every category below them. Mirrors the web's `withDescendants`.
    static func withDescendants(_ db: Database, _ ids: [String]) throws -> Set<String> {
        if ids.isEmpty { return [] }
        return try String.fetchSet(db, sql: descendantsSQL(ids.count), arguments: StatementArguments(ids))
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

    /// What these entries touch now (web `txTouches`), for `invalidateRollover`. Of a
    /// delete or an edit, read it BEFORE the write; the postings are gone afterwards.
    static func touches(_ db: Database, _ entryIds: [String]) throws -> [Touched] {
        try entryIds.compactMap { try touches(db, $0) }
    }

    /// Entries just added or confirmed: the closed periods they fall in count them now.
    static func invalidateForEntries(_ db: Database, _ entryIds: [String]) throws {
        try invalidateRollover(db, try touches(db, entryIds))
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
        try editWithRollover(db, id) {
            try db.execute(sql: "UPDATE budgets SET \(sets.joined(separator: ", ")) WHERE id = ?", arguments: StatementArguments(bind))
        }
    }

    static func updateCycle(_ db: Database, _ args: Args) throws { try updateCycle(db, args, today: localToday()) }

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
