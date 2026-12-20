import Foundation

// Phase 1.5 batch 3b — forecast selectors (mirror of lib/select.ts +
// lib/recurrence.ts::occurrencesUpTo). These walk scheduled templates forward.

/// A scheduled template (mirror of lib/store/scheduled/state.ts). Only the
/// fields the forecast selectors read; extra JSON keys are ignored on decode.
public struct ScheduledTemplate: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let name: String
    public let description: String?
    public let type: String
    public let amount: Double?
    public let frequency: String
    public let dayOfMonth: Int
    public let weekDay: Int?
    public let accountId: String
    public let fromAccountId: String?
    public let categoryId: String?
    public let startDate: String?
    /// Intended time-of-day for postings, "HH:mm". NULL = unspecified; posting then
    /// stamps the firing moment.
    public let startTime: String?
    public let endDate: String?
    public let nextRun: String
    public let maxExecutions: Int?
    public let installmentTotal: Int?
    public let installmentPaid: Int?
    public let color: String?
    /// `auto_post`, 0/1 — an `Int`, as the web's `autoPost: number` is, so the web's
    /// fixtures (which carry `"autoPost": 0`) still decode; optional because most of
    /// them never carry it. nil and 0 both mean "posted by hand". Read it through
    /// `postsAutomatically`.
    public let autoPost: Int?

    /// Occurrences (`yyyy-MM-dd`) the user chose to skip — native-first, stored in
    /// `app_state.scheduledSkips` (see `ScheduledSkips`). Optional so the web's
    /// fixtures, which never carry the key, still decode; nil and empty mean the same.
    public let skippedDates: [String]?

    /// The first day auto-post covered this template (`app_state.scheduledAutoPostSince`,
    /// see `AutoPostSince`) — nil when it never ran with "Add automatically" on.
    /// Occurrences before it were never auto-post's to add, so they are not missed
    /// (`missedFloor`). Native-only and optional, like `skippedDates`.
    public let autoPostSince: String?

    /// Where a split-income template pays, one share per account
    /// (`scheduled_splits`). Posting books one leg per share and nothing to
    /// `accountId`. Native-only and optional; nil and empty mean "not split".
    public let incomeSplits: [ScheduledIncomeSplit]?

    public init(id: String, name: String, description: String? = nil, type: String,
                amount: Double? = nil, frequency: String, dayOfMonth: Int, weekDay: Int? = nil,
                accountId: String, fromAccountId: String? = nil, categoryId: String? = nil,
                startDate: String? = nil, startTime: String? = nil, endDate: String? = nil, nextRun: String, maxExecutions: Int? = nil,
                installmentTotal: Int? = nil, installmentPaid: Int? = nil, color: String? = nil,
                autoPost: Int? = nil, skippedDates: [String]? = nil, autoPostSince: String? = nil,
                incomeSplits: [ScheduledIncomeSplit]? = nil) {
        self.id = id; self.name = name; self.description = description; self.type = type
        self.amount = amount; self.frequency = frequency; self.dayOfMonth = dayOfMonth
        self.weekDay = weekDay; self.accountId = accountId; self.fromAccountId = fromAccountId
        self.categoryId = categoryId
        self.startDate = startDate; self.startTime = startTime; self.endDate = endDate; self.nextRun = nextRun
        self.maxExecutions = maxExecutions; self.installmentTotal = installmentTotal
        self.installmentPaid = installmentPaid
        self.color = color
        self.autoPost = autoPost
        self.skippedDates = skippedDates
        self.autoPostSince = autoPostSince
        self.incomeSplits = incomeSplits
    }

    /// Whether due occurrences are added for the user (`autoPostDueScheduled`)
    /// rather than waiting to be posted by hand.
    public var postsAutomatically: Bool { (autoPost ?? 0) != 0 }

    /// The template's split shares, when it is split income — what posting reads.
    var splitShares: [ScheduledIncomeSplit]? {
        guard type == "income", let s = incomeSplits, !s.isEmpty else { return nil }
        return s
    }

    /// Whether the user skipped the occurrence on `date` (`yyyy-MM-dd`).
    public func isSkipped(_ date: String) -> Bool { skippedDates?.contains(date) ?? false }
}

/// One account's share of a split-income template: `amountAbs` when set, else
/// `amountPct` percent of the template's amount — as `Scheduled.post` books it.
public struct ScheduledIncomeSplit: Equatable, Sendable, Codable {
    public let accountId: String
    public let amountPct: Double?
    public let amountAbs: Double?

    public init(accountId: String, amountPct: Double? = nil, amountAbs: Double? = nil) {
        self.accountId = accountId; self.amountPct = amountPct; self.amountAbs = amountAbs
    }

    func portion(of amount: Double) -> Double { amountAbs ?? amount * (amountPct ?? 0) / 100 }
}

public struct MonthForecast: Equatable, Sendable, Codable {
    public let mtdSpent: Double
    public let unscheduledRest: Double
    public let scheduledRest: Double
    public let projected: Double
    public let daysElapsed: Int
    public let daysRemaining: Int
    public let daysInMonth: Int
    public let dailyRunRate: Double
}

public struct ForecastEvent: Equatable, Sendable, Codable {
    public let date: String
    public let amount: Double
    public let description: String
    public let templateId: String
}
public struct ForecastSeriesPoint: Equatable, Sendable, Codable {
    public let date: String
    public let balance: Double
}
public struct ForecastTrough: Equatable, Sendable, Codable {
    public let date: String
    public let balance: Double
}
/// What the template walk alone cannot see, for `Selectors.accountForecast`.
/// Native-only: the web's `accountForecast` has no such input (see there).
public struct ForecastActivity {
    /// The ledger's projected rows — what was already posted, and what is pending.
    public let txns: [Tx]
    /// Account id → its currency, for the far side of a scheduled transfer.
    public let accountCurrencies: [String: String]
    /// `amount` in `from`, as `to`, on the day `date` — the engine's rate lookup
    /// (`FxConvert`). nil when there is no rate, where posting would refuse.
    public let convert: (_ amount: Double, _ from: String, _ to: String, _ date: String) -> Double?
    /// The ledger's base currency, for `monthForecast`, whose figures are in base.
    public let baseCurrency: String?

    public init(txns: [Tx], accountCurrencies: [String: String] = [:], baseCurrency: String? = nil,
                convert: @escaping (_ amount: Double, _ from: String, _ to: String, _ date: String) -> Double? = { _, _, _, _ in nil }) {
        self.txns = txns; self.accountCurrencies = accountCurrencies; self.baseCurrency = baseCurrency
        self.convert = convert
    }
}

public struct AccountForecast: Equatable, Sendable, Codable {
    public let today: String
    public let horizonDays: Int
    public let currency: String
    public let startingBalance: Double
    public let endingBalance: Double
    public let trough: ForecastTrough
    public let events: [ForecastEvent]
    public let series: [ForecastSeriesPoint]
}

extension Selectors {

    // MARK: UTC component helpers (for occurrencesUpTo)
    private static func isISO(_ s: String) -> Bool {
        guard s.count == 10 else { return false }
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2 else { return false }
        return parts.allSatisfy { $0.allSatisfy(\.isNumber) }
    }
    private static func utcDay(_ d: Date) -> Int { cal.component(.weekday, from: d) - 1 }   // Sun=0…Sat=6
    private static func daysInMonth(_ y: Int, _ m0: Int) -> Int {
        cal.range(of: .day, in: .month, for: makeUTC(y, m0, 1))!.count
    }
    private static func makeUTC(_ y: Int, _ m0: Int, _ day: Int) -> Date {
        var dc = DateComponents(); dc.year = y; dc.month = m0 + 1; dc.day = day
        return cal.date(from: dc)!
    }

    /// Every occurrence that will actually happen: the recurrence below, minus the
    /// ones the user skipped. This is what posting, generation, forecasts and
    /// reminders all read, so a skip is honoured everywhere by default — only a
    /// screen that SHOWS a skipped occurrence (to offer un-skipping it) passes
    /// `includeSkipped`.
    ///
    /// A skip is not an execution. It removes one date and nothing else, so the
    /// `installment_total` / `max_executions` caps, which count what was posted,
    /// carry on to the next date: a 12-payment plan with one month skipped still
    /// makes 12 payments, one period later. The end date stays a hard stop.
    static func occurrencesUpTo(_ t: ScheduledTemplate, _ throughInclusive: String,
                                includeSkipped: Bool = false) -> [String] {
        let all = recurrenceUpTo(t, throughInclusive)
        guard !includeSkipped, let skipped = t.skippedDates, !skipped.isEmpty else { return all }
        let set = Set(skipped)
        return all.filter { !set.contains($0) }
    }

    /// Mirror of lib/recurrence.ts::occurrencesUpTo — all occurrence dates from
    /// the template's anchor through `throughInclusive`, bounded by endDate.
    /// Skips are NOT applied here; `occurrencesUpTo` above applies them.
    static func recurrenceUpTo(_ t: ScheduledTemplate, _ throughInclusive: String) -> [String] {
        let anchorIso = String((t.startDate ?? t.nextRun).prefix(10))
        guard isISO(anchorIso), isISO(throughInclusive) else { return [] }
        let start = date(anchorIso)
        let endIso = t.endDate.map { String($0.prefix(10)) }
        let throughIso = (endIso != nil && isISO(endIso!) && endIso! < throughInclusive) ? endIso! : throughInclusive
        let limit = date(throughIso)
        if start > limit { return [] }
        let freq = t.frequency
        if freq == "once" { return [ymd(start)] }

        var out: [String] = []
        if freq == "daily" || freq == "weekly" || freq == "biweekly" {
            let step = freq == "daily" ? 1 : (freq == "weekly" ? 7 : 14)
            var cur = start
            if (freq == "weekly" || freq == "biweekly"), let wd = t.weekDay {
                var guardI = 0
                while utcDay(cur) != wd && guardI < 7 { cur = addDays(cur, 1); guardI += 1 }
            }
            var guardI = 0
            while cur <= limit && guardI < 4000 { out.append(ymd(cur)); cur = addDays(cur, step); guardI += 1 }
            return out
        }

        // monthly / quarterly / yearly: step whole months. Monthly lands on its
        // dayOfMonth; quarterly and yearly land on the start date's day — the start
        // already picks their month, and the sheet offers no day of month for them
        // (a row saved without one stores 1, which would skip the start itself).
        let stepMonths = freq == "quarterly" ? 3 : (freq == "yearly" ? 12 : 1)
        let startDay = cal.component(.day, from: start)
        let day = (freq == "quarterly" || freq == "yearly" || t.dayOfMonth == 0) ? startDay : t.dayOfMonth
        var y = cal.component(.year, from: start)
        var m = cal.component(.month, from: start) - 1   // 0-based
        var guardI = 0
        while guardI < 1200 {
            guardI += 1
            let ms = makeUTC(y, m, Swift.min(day, daysInMonth(y, m)))
            if ms > limit { break }
            if ms >= start { out.append(ymd(ms)) }
            m += stepMonths
            while m > 11 { m -= 12; y += 1 }
        }
        return out
    }

    // MARK: monthForecast

    /// This month's spending: confirmed so far, the run rate over the days left, and
    /// the scheduled bills still to come. Every figure is in the ledger's base.
    ///
    /// `activity` (the app passes it) values a bill on a foreign-currency account in
    /// base, at the rate posting would use; one with no rate is left out. Without it
    /// a ¥15,000 bill on a yen card counted as $15,000.
    public static func monthForecast(_ txns: [Tx], _ scheduled: [ScheduledTemplate],
                                     _ ledgerId: String, _ month: String, _ today: String,
                                     activity: ForecastActivity? = nil,
                                     currency: String = "USD") -> MonthForecast? {
        if month.isEmpty { return nil }
        let p = month.split(separator: "-").map { Int($0) ?? 0 }
        let y = p.count > 0 ? p[0] : 0, m = p.count > 1 ? p[1] : 1
        let daysInMo = daysInMonth(y, m - 1)
        let inMonth = String(today.prefix(7)) == month
        let dayOfMonth = inMonth ? Swift.min(Int(today.dropFirst(8).prefix(2)) ?? 0, daysInMo) : daysInMo
        let daysElapsed = dayOfMonth
        let daysRemaining = Swift.max(0, daysInMo - dayOfMonth)

        var mtdSpent = 0.0
        for t in txns {
            if ledgerOf(t) != ledgerId { continue }
            if (t.pending ?? false) || !isSpend(t) { continue }
            if String(t.date.prefix(7)) != month { continue }
            if inMonth && t.date > today { continue }
            mtdSpent += -t.amount
        }

        var scheduledRest = 0.0
        if inMonth {
            let posted = scheduledPostedMap(txns)
            let monthEnd = month + "-" + String(format: "%02d", daysInMo)
            for rt in scheduled {
                if rt.type != "expense" { continue }
                guard let amt = rt.amount else { continue }
                // The rest of this month's occurrences, whatever the frequency: the
                // recurrence clamps a day-31 bill to the 30th, and leaves out skipped
                // ones and any after the end date. One already posted is not owed
                // again: confirmed it is in `mtdSpent`, pending it is counted below.
                let left = occurrencesUpTo(rt, monthEnd)
                    .filter { $0 > today && $0.hasPrefix(month) && posted["\(rt.id)|\($0)"] == nil }
                var cap = left.count
                for limit in [rt.installmentTotal, rt.maxExecutions].compactMap({ $0 }) {
                    cap = Swift.min(cap, Swift.max(0, limit - occurrencesBooked(template: rt, posted: posted)))
                }
                for d in left.prefix(cap) {
                    guard let value = baseAmount(abs(amt), accountId: rt.accountId, on: d, activity) else { continue }
                    scheduledRest += value
                }
            }
            // A scheduled bill already booked but waiting in To confirm: owed, and in
            // neither figure above (`mtdSpent` counts confirmed rows only). Auto-post
            // books a bill pending on its day, so without this every one of them
            // dropped out of the forecast the day it fell due.
            for t in txns where (t.pending ?? false) && t.sourceTemplateId != nil {
                if ledgerOf(t) != ledgerId || !isSpend(t) || !t.date.hasPrefix(month) { continue }
                scheduledRest += -t.amount
            }
        }

        let dailyRunRate = daysElapsed > 0 ? mtdSpent / Double(daysElapsed) : 0
        let unscheduledRest = inMonth ? Currencies.roundToMinorUnits(dailyRunRate * Double(daysRemaining), for: currency) : 0
        let projected = Currencies.roundToMinorUnits(mtdSpent + unscheduledRest + scheduledRest, for: currency)
        return MonthForecast(
            mtdSpent: Currencies.roundSum(mtdSpent), unscheduledRest: unscheduledRest,
            scheduledRest: Currencies.roundToMinorUnits(scheduledRest, for: currency),
            projected: projected, daysElapsed: daysElapsed, daysRemaining: daysRemaining,
            daysInMonth: daysInMo, dailyRunRate: Currencies.roundToMinorUnits(dailyRunRate, for: currency))
    }

    /// A template amount, in its account's currency, in the ledger's base on `date`.
    /// Nominal without activity, or when the account's currency or the base is
    /// unknown; nil when there is no rate.
    private static func baseAmount(_ amount: Double, accountId: String, on date: String,
                                   _ activity: ForecastActivity?) -> Double? {
        guard let activity, let base = activity.baseCurrency,
              let ccy = activity.accountCurrencies[accountId], ccy != base else { return amount }
        return activity.convert(amount, ccy, base, date).map(abs)
    }

    // MARK: accountForecast

    /// The account's balance walked forward `horizonDays` from `today` over the
    /// fixed-amount scheduled items that touch it. Mirror of the web's
    /// `accountForecast` (lib/select.ts), which the parity fixtures pin — when
    /// `activity` is nil it is exactly that: every occurrence after today, a
    /// transfer credited at its nominal amount.
    ///
    /// With `activity` (the app always passes it; native-only) it also counts what
    /// the template walk cannot see. Without it, three things went wrong:
    ///
    /// - **Posted occurrences are left out** (A2). A bill paid early is already in
    ///   the balance; counting it again on its due day forecast an overdraft that
    ///   would never happen. Confirmed rows are in the balance; pending ones are
    ///   counted as rows, below.
    /// - **Pending rows and occurrences due by today land today** (A3). A pending
    ///   row is not in the stored balance, and the occurrence is not after today,
    ///   so on a bill's due day it was in neither — the card and its warning
    ///   vanished. Pending rows a scheduled item posted, unposted occurrences due
    ///   today and MISSED ones (`isMissed`, the rule the overdue caption and Post
    ///   use) all leave the balance on day 0 — missed ones only as far back as the
    ///   window looks ahead, so a backlog nobody is going to post is not money
    ///   moving today.
    /// - **Split income lands in each share's account**, as posting books it, and
    ///   not in the template's own. Their events keep their own date,
    ///   so an event dated on or before `today` means "owed now".
    /// - **A transfer between currencies is converted** (A4). The template's
    ///   amount is in the SENDING account's currency; the receiving side is
    ///   valued with `activity.convert` on the occurrence's day, the lookup posting
    ///   uses. With no rate it is left out: posting would be refused, and guessing
    ///   1:1 is what turned $100 into ¥100, or ¥150,000 into $150,000.
    public static func accountForecast(_ account: AccountRow, _ scheduled: [ScheduledTemplate],
                                       _ today: String, _ horizonDays: Int,
                                       activity: ForecastActivity? = nil) -> AccountForecast {
        let start = account.balance
        let end = addDaysIso(today, horizonDays)
        let posted = activity.map { scheduledPostedMap($0.txns) }

        var events: [ForecastEvent] = []
        for t in scheduled {
            guard var amt = t.amount else { continue }                  // variable — manual only
            var isToHere = t.accountId == account.id
            // Split income pays each share's account and not `accountId`, as posting
            // books it. Without activity this is the web's walk, which has no splits.
            if activity != nil, let shares = t.splitShares {
                let here = shares.filter { $0.accountId == account.id }.reduce(0.0) { $0 + $1.portion(of: amt) }
                isToHere = here != 0
                amt = here
            }
            let isFromHere = t.type == "transfer" && t.fromAccountId == account.id
            if !isToHere && !isFromHere { continue }
            var sign = 0
            if t.type == "income" && isToHere { sign = 1 }
            else if t.type == "expense" && isToHere { sign = -1 }
            else if t.type == "transfer" && isToHere { sign = 1 }
            else if t.type == "transfer" && isFromHere { sign = -1 }
            if sign == 0 { continue }

            let dates: [String]
            var cap: Int
            if let posted {
                // Unposted only, oldest first — posting catches up in this order, so
                // the caps below spend themselves the same way.
                let unposted = occurrencesUpTo(t, end).filter { posted["\(t.id)|\($0)"] == nil }
                let missed = missedPredicate(template: t, posted: posted, today: today)
                // Missed ones count only as far back as the window looks ahead. A
                // template whose occurrences have long gone unposted (a salary the
                // user records by hand, say) is not money arriving today: its whole
                // backlog landed on day 0, +$55k from one monthly salary. The row's
                // "overdue" caption still names the oldest.
                let owedSince = addDaysIso(today, -horizonDays)
                dates = unposted.filter { $0 >= today || ($0 >= owedSince && missed($0)) }
                // Everything posted counts against a cap, pending rows too: they are
                // counted below as rows, not as occurrences still to come.
                let postedCount = occurrencesBooked(template: t, posted: posted)
                cap = dates.count
                if let total = t.installmentTotal { cap = Swift.min(cap, Swift.max(0, total - postedCount)) }
                if let maxEx = t.maxExecutions { cap = Swift.min(cap, Swift.max(0, maxEx - postedCount)) }
            } else {
                dates = occurrencesUpTo(t, end).filter { $0 > today }
                cap = dates.count
                if let total = t.installmentTotal {
                    cap = Swift.min(cap, Swift.max(0, total - (t.installmentPaid ?? 0)))
                }
                if let maxEx = t.maxExecutions { cap = Swift.min(cap, maxEx) }
            }
            for d in dates.prefix(cap) {
                guard let value = scheduledAmount(t, amt, onto: account, isToHere: isToHere, on: d,
                                                  activity: activity) else { continue }
                events.append(ForecastEvent(date: d, amount: Double(sign) * value,
                                            description: t.description ?? t.name, templateId: t.id))
            }
        }
        if let activity {
            // A pending row a scheduled item posted: owed, and not in the balance yet.
            // On its own date when that is still ahead, else today.
            for tx in activity.txns where tx.account == account.id && (tx.pending ?? false) {
                guard let templateId = tx.sourceTemplateId, tx.date <= end,
                      let value = amountInAccountCurrency(tx, account, activity) else { continue }
                events.append(ForecastEvent(date: tx.date, amount: value, description: tx.merchant,
                                            templateId: templateId))
            }
        }
        events.sort { $0.date != $1.date ? $0.date < $1.date : $0.templateId < $1.templateId }   // tie-break: deterministic across templates

        // Anything dated on or before today is owed now: it lands on the first day.
        var eventsByDate: [String: Double] = [:]
        for e in events { eventsByDate[Swift.max(e.date, today), default: 0] += e.amount }
        var series: [ForecastSeriesPoint] = []
        var balance = start
        var troughDate = today
        var troughBalance = start
        for i in 0...horizonDays {
            let d = addDaysIso(today, i)
            balance = Currencies.roundToMinorUnits(balance + (eventsByDate[d] ?? 0), for: account.currency ?? "")
            series.append(ForecastSeriesPoint(date: d, balance: balance))
            if balance < troughBalance { troughBalance = balance; troughDate = d }
        }

        return AccountForecast(
            today: today, horizonDays: horizonDays, currency: account.currency ?? "",
            startingBalance: Currencies.roundToMinorUnits(start, for: account.currency ?? ""),
            endingBalance: Currencies.roundToMinorUnits(balance, for: account.currency ?? ""),
            trough: ForecastTrough(date: troughDate, balance: Currencies.roundToMinorUnits(troughBalance, for: account.currency ?? "")),
            events: events, series: series)
    }

    /// One occurrence's size on `account`, unsigned. The template's amount is in its
    /// `fromAccountId`'s currency for a transfer, its account's otherwise — so only
    /// the receiving side of a transfer can need converting. nil leaves it out: no
    /// rate, where posting would refuse. A sending account the activity does not know
    /// (another ledger's) keeps the nominal amount, as without activity.
    private static func scheduledAmount(_ t: ScheduledTemplate, _ amount: Double, onto account: AccountRow,
                                        isToHere: Bool, on date: String,
                                        activity: ForecastActivity?) -> Double? {
        let value = abs(amount)
        guard let activity, t.type == "transfer", isToHere,
              let here = account.currency, let from = t.fromAccountId.flatMap({ activity.accountCurrencies[$0] }),
              from != here else { return value }
        return activity.convert(value, from, here, date).map(abs)
    }

    /// A row's posting in its account's currency, signed. `nativeAmount` is what was
    /// typed, in `currency`, which is the account's unless the row was entered in
    /// another — then it is converted the way the posting was, on the row's date.
    private static func amountInAccountCurrency(_ tx: Tx, _ account: AccountRow,
                                                _ activity: ForecastActivity) -> Double? {
        if let booked = tx.accountAmount { return booked }
        let native = tx.nativeAmount ?? tx.amount
        guard let ccy = tx.currency, let here = account.currency, ccy != here else { return native }
        return activity.convert(native, ccy, here, tx.date)
    }

    /// All occurrences of `templates` within [from, through] inclusive, each paired
    /// with its template, sorted by date. Reuses `occurrencesUpTo`, so skipped
    /// occurrences are left out unless `includeSkipped` — the calendar passes it,
    /// to draw a skipped day and offer un-skipping it.
    public static func occurrencesInRange(_ templates: [ScheduledTemplate], from: String, through: String,
                                          includeSkipped: Bool = false)
        -> [(date: String, template: ScheduledTemplate)] {
        var out: [(date: String, template: ScheduledTemplate)] = []
        for t in templates {
            for d in occurrencesUpTo(t, through, includeSkipped: includeSkipped) where d >= from { out.append((d, t)) }
        }
        return out.sorted { $0.date < $1.date }
    }

    /// The first occurrence on or after `today` that will happen — skipped ones
    /// excluded, the end date honoured — within the ~400-day horizon; nil when there
    /// is none (the template has ended). Blind to what was posted — the list's
    /// "next" is `resumeOccurrence`, the date Post opens.
    public static func nextOccurrence(_ t: ScheduledTemplate, onOrAfter today: String) -> String? {
        occurrencesInRange([t], from: today, through: horizonDay(from: today, addingDays: 400)).first?.date
    }

    /// Whether `date` is an occurrence of `t` at all, skipped or not — the guard on
    /// skipping, so a stray date can't be written into the skip list.
    public static func isOccurrence(_ t: ScheduledTemplate, _ date: String) -> Bool {
        recurrenceUpTo(t, date).last == date
    }

    /// The occurrence a bare "Skip" (no occurrence already in hand) acts on: the
    /// first still-open one from the CURRENT occurrence on (`currentOccurrence`).
    /// So it is this cycle's while that is open, and repeated skips walk forward —
    /// never back to an older missed one.
    ///
    /// Deliberately not `resumeOccurrence` (oldest unresolved first). That is right
    /// for posting, which catches up a backlog in order, but "no gym fee this month"
    /// means this month's: with two old missed occurrences, a Skip that took the
    /// oldest changed nothing the user could see. Older missed occurrences are still
    /// skippable one by one from their day on the calendar.
    public static func skipTarget(template: ScheduledTemplate, posted: [String: Bool], today: String) -> String? {
        guard let current = currentOccurrence(template, today: today) else { return nil }
        let horizon = horizonDay(from: today, addingDays: 400)
        return occurrencesUpTo(template, horizon).first { $0 >= current && posted["\(template.id)|\($0)"] == nil }
    }

    /// The occurrence the present belongs to: of the latest one before today and the
    /// first on or after it — skipped or posted ones included — whichever is nearer
    /// to today, the upcoming one on a tie. Nil when the template has no occurrence
    /// on either side within the horizon.
    public static func currentOccurrence(_ t: ScheduledTemplate, today: String) -> String? {
        let previous = previousOccurrence(t, before: today)
        let next = occurrencesUpTo(t, horizonDay(from: today, addingDays: 400), includeSkipped: true)
            .first { $0 >= today }
        guard let previous else { return next }
        guard let next else { return previous }
        return daysBetween(previous, today) < daysBetween(today, next) ? previous : next
    }

    /// The latest occurrence strictly before `today`, skipped or not — where the
    /// current cycle starts.
    public static func previousOccurrence(_ t: ScheduledTemplate, before today: String) -> String? {
        recurrenceUpTo(t, horizonDay(from: today, addingDays: -1)).last
    }

    private static func daysBetween(_ a: String, _ b: String) -> Int {
        Int((date(b).timeIntervalSince(date(a)) / 86_400).rounded())
    }

    /// Skipped occurrences still in effect, oldest first: those nobody posted since.
    /// A posted occurrence wins over its skip — the money moved, so it is not
    /// "skipped" any more, whatever the list says.
    public static func activeSkips(template: ScheduledTemplate, posted: [String: Bool]) -> [String] {
        (template.skippedDates ?? []).filter { posted["\(template.id)|\($0)"] == nil }.sorted()
    }

    /// The skip a bare "Unskip" undoes: the LATEST active one. Skipping always takes
    /// the oldest unresolved occurrence, so repeated skips walk forward and repeated
    /// unskips walk back — the last skip is the first undone.
    public static func unskipTarget(template: ScheduledTemplate, posted: [String: Bool]) -> String? {
        activeSkips(template: template, posted: posted).last
    }

    /// `today` (`yyyy-MM-dd`) advanced by `days` calendar days, computed inside
    /// ONE calendar (UTC) — parsed and formatted within that same calendar, so
    /// the timezone is unobservable; do not "fix" it to local (ios/CLAUDE.md,
    /// civil-date convention). Single source of truth for the ~400-day
    /// lookahead horizon shared by `resumeOccurrence` below (which the app's
    /// `scheduledNextRun` and row captions print) and `nextOccurrence` — both
    /// need a horizon long enough that a yearly template still resolves.
    public static func horizonDay(from today: String, addingDays days: Int) -> String {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let base = utc.date(from: DateComponents(
            year: Int(today.prefix(4)), month: Int(today.dropFirst(5).prefix(2)),
            day: Int(today.dropFirst(8).prefix(2)))) ?? Date()
        let h = utc.dateComponents([.year, .month, .day],
                                   from: utc.date(byAdding: .day, value: days, to: base) ?? base)
        return String(format: "%04d-%02d-%02d", h.year ?? 0, h.month ?? 1, h.day ?? 1)
    }

    /// The occurrence a bare "Post now" (no occurrence already in hand) should
    /// act on: catch up oldest-first — the same order `generateDue` uses — then
    /// fall forward to the next due occurrence once nothing is missed. It is also
    /// the date a scheduled row prints (overdue while it is behind today), so the
    /// row and the Post form cannot disagree. Scans from
    /// the template's anchor (so an old unposted occurrence is still caught) up to a
    /// ~400-day forward horizon, enough that a yearly template still resolves.
    ///
    /// "Missed" is `isMissed`: an occurrence below `missedFloor` is passed over, so
    /// the backlog never reaches back past the template's real history.
    public static func resumeOccurrence(template: ScheduledTemplate, posted: [String: Bool],
                                        today: String) -> String? {
        // A finished plan has nothing left to post, and its later occurrences are
        // not overdue: they were never going to be paid.
        if planComplete(template: template, posted: posted) { return nil }
        let horizon = horizonDay(from: today, addingDays: 400)
        let all = occurrencesUpTo(template, horizon)
        let unposted = { (d: String) in posted["\(template.id)|\(d)"] == nil }
        // The floor scans the posted map, so it is only worked out when there is a
        // past unposted occurrence for it to rule on — not for a caught-up template.
        if all.contains(where: { $0 < today && unposted($0) }) {
            let floor = missedFloor(template: template, posted: posted, today: today) ?? ""
            if let missed = all.first(where: { $0 >= floor && $0 < today && unposted($0) }) { return missed }
        }
        return all.first { $0 >= today && unposted($0) }
    }

    /// Whether the occurrence on `date` is MISSED: behind `today`, not posted, not
    /// skipped, and not below `missedFloor`. The row's "overdue" caption, Post and
    /// the reminders all reach it through `resumeOccurrence`; the calendar's badge
    /// asks this directly, so the two agree.
    public static func isMissed(template: ScheduledTemplate, date: String, posted: [String: Bool],
                                today: String) -> Bool {
        missedPredicate(template: template, posted: posted, today: today)(date)
    }

    /// `isMissed` for many dates of one template: the floor is worked out once,
    /// not once per date. The rule itself lives here, so the two cannot differ.
    static func missedPredicate(template: ScheduledTemplate, posted: [String: Bool],
                                today: String) -> (String) -> Bool {
        var floor: String??    // worked out on first need: most dates fail the cheap checks
        if planComplete(template: template, posted: posted) { return { _ in false } }
        return { date in
            guard date < today, posted["\(template.id)|\(date)"] == nil, !template.isSkipped(date) else { return false }
            if floor == nil { floor = .some(missedFloor(template: template, posted: posted, today: today)) }
            guard let f = floor! else { return true }
            return date >= f
        }
    }

    /// The earliest day an unposted occurrence can count as missed; nil when the
    /// template's whole recurrence still can. Without it, "missed" was read off the
    /// template alone, so occurrences came back that nobody owed:
    ///
    /// - **The latest occurrence posted or skipped, on or before `today`.** History
    ///   ends there, so nothing older is missed. A paid monthly item whose day of
    ///   month, start date or frequency changed has a new recurrence that its old
    ///   postings do not land on — its whole history read "overdue" from January.
    ///   Keyed on the posted map's occurrence dates, not the recurrence, for that
    ///   reason. Only the past counts: posting next month's early, or skipping it in
    ///   advance, does not forgive this month's.
    /// - **For an "Add automatically" template, the day auto-post started covering
    ///   it** (`autoPostSince`). It never back-fills, by design, so a new one with a
    ///   past start date otherwise read "overdue <start>" for good. Occurrences from
    ///   that day on are still missed when auto-post could not add them (no exchange
    ///   rate, a split template).
    public static func missedFloor(template: ScheduledTemplate, posted: [String: Bool], today: String) -> String? {
        let prefix = "\(template.id)|"
        var floor: String?
        for key in posted.keys where key.hasPrefix(prefix) {
            let d = String(key.dropFirst(prefix.count))
            if d <= today, floor.map({ d > $0 }) ?? true { floor = d }
        }
        for d in template.skippedDates ?? [] where d <= today {
            if floor.map({ d > $0 }) ?? true { floor = d }
        }
        if template.postsAutomatically, let since = template.autoPostSince, floor.map({ since > $0 }) ?? true {
            floor = since
        }
        return floor
    }

    /// How many occurrences of `template` have a row, pending or confirmed — what an
    /// installment plan or an execution cap has spent. The engine's cap counts the
    /// same way (`Scheduled.installmentsBooked`): a payment waiting in To confirm is
    /// a payment. `installmentPaid` is the confirmed count, for "3 of 12 paid".
    public static func occurrencesBooked(template: ScheduledTemplate, posted: [String: Bool]) -> Int {
        let prefix = "\(template.id)|"
        return posted.keys.reduce(0) { $0 + ($1.hasPrefix(prefix) ? 1 : 0) }
    }

    /// Whether every occurrence the template's plan allows is booked — its
    /// `installmentTotal` or `maxExecutions` is used up. Nothing more is owed, so
    /// nothing is missed, and Post has nothing to post.
    public static func planComplete(template: ScheduledTemplate, posted: [String: Bool]) -> Bool {
        let caps = [template.installmentTotal, template.maxExecutions].compactMap { $0 }
        guard let cap = caps.min() else { return false }
        return occurrencesBooked(template: template, posted: posted) >= cap
    }

    /// "templateId|occurrenceDate" → isPending, for every posted occurrence (txns
    /// whose sourceTemplateId is set). true ⇒ pending; false ⇒ done. An absent key
    /// means only **not posted** — callers must compare the date against today to
    /// tell `upcoming` (still ahead) from `missed` (past, and nobody posted it).
    public static func scheduledPostedMap(_ txns: [Tx]) -> [String: Bool] {
        var out: [String: Bool] = [:]
        // Key on the occurrence the entry FULFILS, not the day it was recorded —
        // they differ when the user posts a missed item on a later date. NULL
        // falls back to `date`, which is the pre-2026-07-22 behaviour, so
        // historical generateDue postings still resolve with no backfill.
        for t in txns { if let s = t.sourceTemplateId { out["\(s)|\(t.occurrenceDate ?? t.date)"] = (t.pending ?? false) } }
        return out
    }
}
