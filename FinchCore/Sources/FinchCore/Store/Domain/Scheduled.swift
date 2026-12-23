import Foundation
import GRDB

/// Scheduled-templates domain — port of lib/db/domain/scheduled/mutations.ts
/// (the CRUD + split actions). DEFERRED: postScheduled + generateDueScheduled
/// (the template→transaction posting actions) and postSingle/split posting.
public enum Scheduled {
    public static let handlers: [ActionName: Apply.Handler] = [
        .createScheduled: create,
        .updateScheduled: update,
        .deleteScheduled: delete,
        .addScheduledSplit: addSplit,
        .updateScheduledSplit: updateSplit,
        .removeScheduledSplit: removeSplit,
        .generateDueScheduled: generateDue,
        .autoPostDueScheduled: autoPostDue,
        .postScheduled: post,
        .skipScheduledOccurrence: skip,
        .unskipScheduledOccurrence: unskip,
        .deleteTransactionSkippingOccurrence: deleteSkippingOccurrence,
    ]

    /// The time a posting carries: an explicitly requested one, else the template's
    /// intended time-of-day, else the moment it fires.
    ///
    /// Never nil, and that is the point. An entry with a NULL time sinks to the
    /// BOTTOM of its day — the feed orders by `date DESC, time DESC` and SQLite sorts
    /// NULLs last — which is exactly what `AddTransactionSheet` avoids when it
    /// prefills an occurrence. The automatic path used to cause it.
    ///
    /// The `explicit` argument is what keeps this deterministic: the app omits it and
    /// gets the firing moment, while the parity fixture pins it — the same shape the
    /// action's `date` already uses ("postScheduled with a PINNED date").
    static func postingTime(_ template: Row, explicit: String?) -> String {
        if let e = explicit, !e.isEmpty { return e }
        if let t = template["start_time"] as String?, !t.isEmpty { return t }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f.string(from: Date())
    }

    private static func postSingle(_ db: Database, ledgerId: String, accountId: String, amount: Double,
                                   description: String, date: String, time: String?, sourceTemplateId: String,
                                   categoryId: String?, occurrenceDate: String? = nil) throws -> String {
        try Entries.postSimple(db, .init(ledgerId: ledgerId, accountId: accountId, amount: amount, date: date,
            description: description, categoryId: categoryId, kind: amount > 0 ? .income : .expense,
            time: time, sourceTemplateId: sourceTemplateId, occurrenceDate: occurrenceDate))
    }

    /// Post one transaction/transfer NOW from a template (confirmed). Honours the
    /// installment cap and income splits.
    static func post(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let templateId: String; let date: String?; let time: String?; let occurrenceDate: String? }
        let a = try args.to(A.self)
        let templateId = a.templateId
        guard let t = try Row.fetchOne(db, sql: "SELECT * FROM scheduled_templates WHERE id = ?", arguments: [templateId]) else {
            throw I18nError("error.notFound.template", [:], "Template not found")
        }
        let ledgerId: String = t["ledger_id"]
        let name = (t["name"] as String?) ?? ""
        if let total = t["installment_total"] as Int? {
            // Every occurrence already booked spends the plan, pending ones too: an
            // auto-posted payment waiting in To confirm is a payment. Counting
            // confirmed rows only let a plan of 3 with 3 pending rows take a fourth.
            let paid = try installmentsBooked(db, templateId: templateId)
            if paid >= total { throw I18nError("error.scheduled.installmentDone", ["name": name, "total": String(total)], "\"\(name)\" has finished its \(total)-payment plan") }
        }
        // Explicit date wins; otherwise today (unchanged legacy behaviour). The
        // occurrence defaults to the posting date, so a plain post still resolves
        // its own cell.
        let date = a.date ?? String(ISO8601DateFormatter().string(from: Date()).prefix(10))
        let occurrenceDate = a.occurrenceDate ?? date
        let desc = (t["description"] as String?) ?? name
        let postTime = postingTime(t, explicit: a.time)
        let type: String = t["kind"]
        let accountId: String = t["account_id"]

        if type == "transfer" {
            guard let from = t["from_account_id"] as String? else { throw I18nError("error.scheduled.missingAccount", ["name": name], "\"\(name)\" is missing an account") }
            try Entries.postTransfer(db, fromAccountId: from, toAccountId: accountId, fromAmount: abs((t["amount"] as Double?) ?? 0),
                                     date: date, time: postTime, note: desc, sourceTemplateId: templateId, occurrenceDate: occurrenceDate)
            return
        }
        guard let amount = t["amount"] as Double? else { throw I18nError("error.scheduled.variableAmount", ["name": name], "\"\(name)\" has a variable amount — add it manually") }
        let categoryId = t["category_id"] as String?

        if type == "income" {
            let splits = try Row.fetchAll(db, sql: "SELECT account_id, amount_pct, amount_abs, description FROM scheduled_splits WHERE template_id = ? ORDER BY sort_order", arguments: [templateId])
            if !splits.isEmpty {
                // ONE transaction with an account leg per split — the same shape the Add
                // sheet produces for a split payment. This used to call postSingle once
                // per split, so a salary paid into two accounts became two unrelated
                // transactions while the identical split entered by hand became one.
                //
                // A single entry has a single `description`, so each split's own
                // `description` (e.g. "main" / "savings") has no row of its own to sit
                // on any more. It is carried onto that leg's `memo` instead of being
                // dropped — reproducing EXACTLY the string the old per-split loop used
                // to stamp as that row's own `description` ("\(desc) · \(label)"), so an
                // existing split template looks unchanged in the feed after this ships.
                // `memo ?? description` is what the projection shows, so a split with no
                // label gets no memo at all (falls through to the entry's own
                // description) rather than a dangling " · " or a redundant duplicate.
                let legs: [Entries.Leg] = splits.compactMap { sp -> Entries.Leg? in
                    let portion = (sp["amount_abs"] as Double?) ?? (amount * ((sp["amount_pct"] as Double?) ?? 0) / 100)
                    guard portion != 0, let acct = sp["account_id"] as String? else { return nil }
                    let label = sp["description"] as String?
                    let memo = (label?.isEmpty ?? true) ? nil : "\(desc) · \(label!)"
                    return .account(Entries.AccountLeg(accountId: acct, amount: portion, memo: memo))
                }
                if legs.isEmpty {
                    throw I18nError("error.scheduled.noSplits", ["name": name], "No split amounts to post for \"\(name)\"")
                }
                _ = try Entries.postEntry(db, Entries.NewEntry(
                    ledgerId: ledgerId, date: date, time: postTime, description: desc, kind: .income,
                    legs: legs, autoBalance: .category(categoryId),
                    sourceTemplateId: templateId, occurrenceDate: occurrenceDate))
                return
            }
        }
        let entryId = try postSingle(db, ledgerId: ledgerId, accountId: accountId, amount: (type == "income" ? 1 : -1) * amount,
                                     description: desc, date: date, time: postTime, sourceTemplateId: templateId,
                                     categoryId: categoryId, occurrenceDate: occurrenceDate)
        try Budgets.invalidateForEntries(db, [entryId])
    }

    /// How many rows a template has booked, pending or confirmed — what an
    /// installment plan has spent. Rows, not distinct occurrences: two posts on the
    /// same day are two payments. Mirrors the web's `installmentsBooked`.
    static func installmentsBooked(_ db: Database, templateId: String) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM entries WHERE source_template_id = ?",
                         arguments: [templateId]) ?? 0
    }

    /// Post every due (not-yet-generated) occurrence of each active template, with
    /// the status `auto_post` asks for (1 confirmed, 0 pending). DEFERRED:
    /// split-enabled templates are skipped (as on the web), and the rules engine
    /// isn't applied.
    ///
    /// The PARITY action: the web's page-load generator. It keeps the same mark and
    /// the same `AutoPostSince` as the app's own `autoPostDueScheduled` below (so
    /// neither app books what the other settled, finch#1058), with two differences:
    /// with no mark yet, it catches up from each template's start date; and it writes
    /// down the dates it had no exchange rate for (`ScheduledRefused`), where the app
    /// sends a notification. The app never calls it.
    static func generateDue(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let today: String?; let time: String? }
        let parsed = try? args.to(A.self)
        let today = (parsed?.today).flatMap { $0 } ?? String(ISO8601DateFormatter().string(from: Date()).prefix(10))
        let explicitTime = (parsed?.time).flatMap { $0 }
        let mark = try AutoPostMark.load(db)
        let since = mark.map { floor(after: $0, today: today) }
        let run = try materializeDue(db, today: today, explicitTime: explicitTime, since: since)
        guard isYMD(today) else { return }
        if mark.map({ $0 < today }) ?? true { try AutoPostMark.save(db, today) }
        try recordAutoPostSince(db, from: since, today: today)
        try recordRefused(db, run.refused.filter { $0.error.code == "error.fx.noRate" })
    }

    /// Add a run's refused dates to the ones before, less those posted or skipped
    /// since and those of a deleted template. Mirrors the web's `recordRefused`.
    private static func recordRefused(_ db: Database, _ refused: [AutoPostRefusal]) throws {
        let before = try ScheduledRefused.load(db)
        let skips = try ScheduledSkips.load(db)
        var after = before
        for r in refused { after[r.templateId, default: []].append(r.occurrence) }
        for (id, dates) in after {
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM scheduled_templates WHERE id = ?)", arguments: [id]) == true else {
                after[id] = nil
                continue
            }
            let posted = try String.fetchAll(db, sql: "SELECT COALESCE(occurrence_date, date) FROM entries WHERE source_template_id = ?", arguments: [id])
            let left = Set(dates).subtracting(posted).subtracting(skips[id] ?? [])
            after[id] = left.isEmpty ? nil : left.sorted()
        }
        if after != before { try ScheduledRefused.save(db, after) }
    }

    /// The first day a run on `today` covers, after a last run on `mark`: the day
    /// after it, or `today` again on the mark's own day (or with a clock set back).
    private static func floor(after mark: String, today: String) -> String {
        mark < today ? Selectors.horizonDay(from: mark, addingDays: 1) : today
    }

    /// Materialize what `occurrencesUpTo(template, today)` says is due and nothing
    /// has posted yet. `since` drops every occurrence dated before it. Returns how
    /// many occurrences it posted, and every one it could not.
    ///
    /// Each template runs inside its own SAVEPOINT. Nobody is looking at a generator
    /// run, so a template that throws must not fail the whole sweep: that rolled back
    /// every OTHER template's rows and the auto-post mark with them, on every launch,
    /// with nothing said — and once the bad template was fixed, the stalled days all
    /// arrived at once. Now its own rows roll back, its occurrences come back as
    /// refused, and the rest post. Only imported or synced data can hold such a
    /// template (a transfer between one account and itself, say); the sheet cannot
    /// save one. Mirrors the web's `generateDueScheduled`.
    static func materializeDue(_ db: Database, today: String, explicitTime: String?,
                               since: String?) throws -> AutoPostRun {
        var run = AutoPostRun(posted: 0, refused: [])
        let ts = ISO8601DateFormatter().string(from: Date())
        let skips = try ScheduledSkips.load(db)
        var booked: [String] = []
        for r in try Row.fetchAll(db, sql: "SELECT * FROM scheduled_templates WHERE is_active = 1") {
            let templateId: String = r["id"]
            let name = (r["name"] as String?) ?? ""
            var dates: [String] = []
            var posted = 0
            var confirmed: [String] = []
            var refused: [AutoPostRefusal] = []
            let sp = "md_\(Entries.newId(""))".replacingOccurrences(of: "-", with: "")
            try db.execute(sql: "SAVEPOINT \(sp)")
            do {
                dates = try dueOccurrences(db, r, today: today, since: since, skips: skips)
                for date in dates {
                    if let refusal = try refusedForNoRate({
                        if let id = try postOccurrence(db, r, date: date, explicitTime: explicitTime, timestamp: ts) { confirmed.append(id) }
                    }) {
                        refused.append(AutoPostRefusal(templateId: templateId, name: name, occurrence: date, error: refusal))
                    } else {
                        posted += 1
                    }
                }
                try db.execute(sql: "RELEASE \(sp)")
            } catch {
                try? db.execute(sql: "ROLLBACK TO \(sp)")
                try? db.execute(sql: "RELEASE \(sp)")
                let reason = (error as? I18nError) ?? I18nError("error.unknown", [:], "\(error)")
                posted = 0
                confirmed = []
                refused = dates.map { AutoPostRefusal(templateId: templateId, name: name, occurrence: $0, error: reason) }
            }
            run.posted += posted
            run.refused += refused
            booked += confirmed
        }
        // What this run booked may fall in a budget period that has closed (finch#1063).
        // A pending row counts once it is confirmed, which does this itself.
        try Budgets.invalidateForEntries(db, booked)
        return run
    }

    /// The occurrences of one template row still owed: due by `today`, on or after
    /// `since`, not skipped, not already posted, within its caps. Empty for a template
    /// the generator never posts (no fixed amount, splits, a transfer with no source).
    private static func dueOccurrences(_ db: Database, _ r: Row, today: String, since: String?,
                                       skips: [String: [String]]) throws -> [String] {
        let type: String = r["kind"]
        guard let amount = r["amount"] as Double? else { return [] }
        if (r["splits_enabled"] as Int? ?? 0) != 0 { return [] }
        if type == "transfer" && (r["from_account_id"] as String?) == nil { return [] }

        let template = ScheduledTemplate(
            id: r["id"], name: (r["name"] as String?) ?? "", description: nil, type: type,
            amount: amount, frequency: r["frequency"], dayOfMonth: (r["day_of_month"] as Int?) ?? 1,
            weekDay: r["day_of_week"], accountId: r["account_id"], fromAccountId: r["from_account_id"],
            startDate: r["start_date"], startTime: r["start_time"], endDate: r["end_date"], nextRun: (r["next_run"] as String?) ?? "",
            maxExecutions: nil, installmentTotal: nil, installmentPaid: nil,
            skippedDates: skips[r["id"] as String])
        // Skipped occurrences are already gone from this list, so the caps below
        // spend nothing on them — a skip is not an execution (`occurrencesUpTo`).
        var dates = Selectors.occurrencesUpTo(template, today)
        if let since { dates = dates.filter { $0 >= since } }
        if dates.isEmpty { return [] }
        // Resolution keys on occurrenceDate ?? date (see Selectors), so
        // "already posted" must key on the same coalesce — not the raw
        // posting date — or an occurrence posted under a different
        // transaction date (e.g. paid late) is not recognised and gets
        // regenerated as a duplicate.
        let have = Set(try String.fetchAll(db, sql: "SELECT COALESCE(occurrence_date, date) FROM entries WHERE source_template_id = ?", arguments: [r["id"] as String]))
        dates = dates.filter { !have.contains($0) }
        if let maxEx = r["max_executions"] as Int? { dates = Array(dates.prefix(Swift.max(0, maxEx - have.count))) }
        if let instTotal = r["installment_total"] as Int? { dates = Array(dates.prefix(Swift.max(0, instTotal - have.count))) }
        return dates
    }

    /// Post one occurrence of a template row with the status `auto_post` asks for:
    /// 1 books it CONFIRMED (balances move at once), 0 materializes it PENDING for
    /// the user to confirm. Simple entries and transfers alike. Mirrors the web's
    /// `generateDueScheduled` (#1015). Returns the entry's id when it booked it confirmed.
    private static func postOccurrence(_ db: Database, _ r: Row, date: String, explicitTime: String?,
                                       timestamp ts: String) throws -> String? {
        let type: String = r["kind"]
        let amount: Double = r["amount"]
        let ledgerId: String = r["ledger_id"]
        let acctId: String = r["account_id"]
        let description = (r["description"] as String?) ?? (r["name"] as String?) ?? ""
        let status: Entries.Status = ((r["auto_post"] as Int?) ?? 0) != 0 ? .confirmed : .pending
        if type == "transfer" {
            _ = try Entries.postTransfer(db, fromAccountId: r["from_account_id"], toAccountId: acctId, fromAmount: abs(amount),
                                         date: date, time: postingTime(r, explicit: explicitTime), note: description.isEmpty ? nil : description,
                                         sourceTemplateId: r["id"], occurrenceDate: date, timestamp: ts, status: status)
            return nil   // no budget counts a transfer
        }
        let signed = (type == "income" ? 1.0 : -1.0) * amount
        let cpId = try Entries.resolveCounterpartyIdByName(db, description)
        let id = try Entries.postSimple(db, .init(ledgerId: ledgerId, accountId: acctId, amount: signed, date: date,
            description: description, categoryId: r["category_id"], kind: type == "income" ? .income : .expense,
            time: postingTime(r, explicit: explicitTime), status: status, counterpartyId: cpId, id: nil,
            sourceTemplateId: r["id"], occurrenceDate: date))
        return status == .confirmed ? id : nil
    }

    /// Run one occurrence's post; the refusal when it was refused for want of an
    /// exchange rate, else nil. Skipped, not thrown: rates are per day, so the rest of
    /// the template may still post, and the occurrence stays unposted and so still
    /// due — posting it by hand says why. The refusal comes from the leg conversion,
    /// before anything is written. Mirrors the web's `generateDueScheduled`.
    private static func refusedForNoRate(_ post: () throws -> Void) throws -> I18nError? {
        do { try post(); return nil }
        catch let e as I18nError where e.code == "error.fx.noRate" { return e }
    }

    /// The app's generator (native-only): materialize the due occurrences of every
    /// active template with the status `auto_post` asks for (1 CONFIRMED, 0 PENDING,
    /// simple entries and transfers alike), then advance the high-water mark.
    ///
    /// The mark (`AutoPostMark`) is what makes this safe to ship. The parity action
    /// above, with no mark, catches up from each template's START DATE, so run as-is it
    /// would turn every unposted past occurrence into a row the first time it ran:
    /// months of pending rows from one launch. Here occurrences dated before the mark are never
    /// generated, and the first run sets the mark to `today`. So auto-post covers the
    /// occurrences that fall due while it is on, and nothing earlier:
    ///   - after an update, no backlog, whatever `auto_post` holds;
    ///   - a new template with a start date in the past does not back-fill;
    ///   - a template switched on later starts from that day;
    ///   - days the app was not opened ARE caught up, because the mark stays put;
    ///   - a generated row the user deleted is not re-created once its day has passed —
    ///     nor on its own day, when the app deleted it (`deleteSkippingOccurrence`
    ///     skips the occurrence).
    ///
    /// A run on a later day starts the day AFTER the mark; a run on the mark's own
    /// day re-covers it, so a template created or switched on after that morning's
    /// run still gets its occurrence today (the app also runs this straight after
    /// the sheet saves). The `COALESCE(occurrence_date, date)` dedupe makes the
    /// overlap harmless. The mark never moves backwards, so a clock set back cannot
    /// re-open old days.
    ///
    /// A refused occurrence does not hold the mark back. The mark is one day for
    /// every template, so holding it would re-open those days for all of them, and a
    /// refusal for want of a rate lasts until someone adds the rate. Instead the run
    /// returns what it refused and why, and the app tells the user
    /// (`FinchStore.autoPostDueScheduled`); the occurrence stays unposted, so it reads
    /// overdue, and posting it by hand books it once the cause is fixed.
    ///
    /// Returns how many occurrences it posted, so the app can skip the write
    /// side-effects on the usual run that finds nothing.
    static func autoPostDue(_ db: Database, _ args: Args) throws {
        _ = try autoPostDueRun(db, args)
    }

    static func autoPostDueReturningCount(_ db: Database, _ args: Args) throws -> Int {
        try autoPostDueRun(db, args).posted
    }

    static func autoPostDueRun(_ db: Database, _ args: Args) throws -> AutoPostRun {
        struct A: Decodable { let today: String; let time: String? }
        let a = try args.to(A.self)
        guard isYMD(a.today) else { throw I18nError("error.invalidArgs", [:], "autoPostDueScheduled requires today as YYYY-MM-DD") }
        let mark = try AutoPostMark.load(db)
        let since = mark.map { floor(after: $0, today: a.today) } ?? a.today
        let run = try materializeDue(db, today: a.today, explicitTime: a.time, since: since)
        if mark.map({ $0 < a.today }) ?? true { try AutoPostMark.save(db, a.today) }
        try recordAutoPostSince(db, from: since, today: a.today)
        return run
    }

    /// Keep `AutoPostSince` in step with the templates this run covered: one newly
    /// covered (created or switched on since the last run, or there before this was
    /// recorded) starts from this run's floor — its own start date when the run had
    /// none (the parity action's first catch-up); one no longer covered (switched off,
    /// paused, deleted) is dropped, so switching it on again starts afresh. Written by
    /// both generators; the web's `recordRun` does the same.
    private static func recordAutoPostSince(_ db: Database, from since: String?, today: String) throws {
        let before = try AutoPostSince.load(db)
        var map: [String: String] = [:]
        for r in try Row.fetchAll(db, sql: "SELECT id, start_date FROM scheduled_templates WHERE is_active = 1 AND auto_post = 1") {
            let id: String = r["id"]
            let start = String(((r["start_date"] as String?) ?? "").prefix(10))
            map[id] = before[id] ?? since ?? (isYMD(start) ? start : today)
        }
        if map != before { try AutoPostSince.save(db, map) }
    }

    /// null/empty → nil; otherwise a positive whole number (else throws).
    private static func parseInstallmentTotal(_ v: JSONValue?) throws -> Int? {
        guard let v, !(v == .null) else { return nil }
        if case .string(let s) = v, s.isEmpty { return nil }
        guard let d = v.asDouble, d > 0, d.truncatingRemainder(dividingBy: 1) == 0 else {
            throw I18nError("error.scheduled.installmentTotal", [:], "Installment total must be a positive whole number")
        }
        return Int(d)
    }

    static func create(_ db: Database, _ args: Args) throws {
        struct A: Decodable {
            let id: String?; let ledgerId: String?; let name: String; let description: String?; let type: String?
            let amount: Double?; let frequency: String?; let dayOfMonth: Double?; let weekDay: Double?
            let accountId: String?; let fromAccountId: String?; let color: String?; let category: String?
            let startDate: String?; let startTime: String?; let endDate: String?; let maxExecutions: Double?
        }
        let a = try args.to(A.self)
        let name = a.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { throw I18nError("error.required.templateName", [:], "Template name is required") }
        let type = a.type ?? "expense"
        if !["income", "expense", "transfer"].contains(type) { throw I18nError("error.account.splitTypeUnknown", ["type": type], "Unknown type \"\(type)\"") }
        let frequency = a.frequency ?? "monthly"
        if !["once", "daily", "weekly", "biweekly", "monthly", "quarterly", "yearly"].contains(frequency) {
            throw I18nError("error.account.splitFreqUnknown", ["freq": frequency], "Unknown frequency \"\(frequency)\"")
        }
        let accountId = (a.accountId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if accountId.isEmpty { throw I18nError("error.required.account", [:], "An account is required") }
        let installmentTotal = try parseInstallmentTotal(args.values["installmentTotal"])
        let fromAccountId = (type == "transfer") ? a.fromAccountId?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let startDate = a.startDate ?? String(ISO8601DateFormatter().string(from: Date()).prefix(10))
        try db.execute(sql: """
            INSERT INTO scheduled_templates
              (id,ledger_id,name,description,kind,amount,amount_varies,splits_enabled,account_id,
               from_account_id,category_id,frequency,day_of_month,day_of_week,start_date,start_time,
               end_date,max_executions,installment_total,next_run,last_run,auto_post,color,is_active,created_at,updated_at)
            VALUES (?,?,?,?,?,?,0,0,?,?,?,?,?,?,?,?,?,?,?,NULL,NULL,?,?,1,datetime('now'),datetime('now'))
            """, arguments: [a.id ?? Entries.newId("sch"), a.ledgerId ?? "personal", name,
                             a.description?.trimmingCharacters(in: .whitespacesAndNewlines), type, a.amount,
                             accountId, fromAccountId, a.category, frequency, Int(a.dayOfMonth ?? 1) == 0 ? 1 : Int(a.dayOfMonth ?? 1),
                             a.weekDay.map { Int($0) }, startDate, a.startTime, a.endDate, a.maxExecutions.map { Int($0) }, installmentTotal,
                             (args.values["autoPost"]?.isTruthy ?? false) ? 1 : 0, a.color])
    }

    private static let cols: [String: String] = [
        "name": "name", "description": "description", "amount": "amount", "frequency": "frequency",
        "dayOfMonth": "day_of_month", "weekDay": "day_of_week", "autoPost": "auto_post", "color": "color",
        "type": "kind", "category": "category_id", "endDate": "end_date", "maxExecutions": "max_executions",
        "installmentTotal": "installment_total",
        // Editable: occurrences are DERIVED from start_date (`Forecast.occurrencesUpTo`
        // anchors on it), and `next_run` is never written — inserted NULL and left
        // there. So moving the start moves the whole schedule, with nothing stored to
        // recompute. It was omitted here, which is the only reason the sheet showed it
        // read-only.
        "startDate": "start_date",
        // The intended time-of-day for postings. NULL keeps today's behaviour.
        "startTime": "start_time",
    ]

    static func update(_ db: Database, _ args: Args) throws {
        guard let id = args.idString else { throw I18nError("error.invalidArgs", [:], "updateScheduled requires an id") }
        var patch = args.patchObject
        if let n = patch["name"], !n.isNonEmptyTrimmedString { throw I18nError("error.required.templateName", [:], "Template name is required") }
        if patch.keys.contains("installmentTotal") {
            patch["installmentTotal"] = try parseInstallmentTotal(patch["installmentTotal"]).map { JSONValue.int($0) } ?? .null
        }
        var sets: [String] = []
        var bind: [DatabaseValueConvertible?] = []
        for (key, col) in cols where patch.keys.contains(key) {
            sets.append("\(col) = ?"); bind.append(patch[key]!.sqlBind)
        }
        if sets.isEmpty { return }
        sets.append("updated_at = datetime('now')")
        bind.append(id)
        try db.execute(sql: "UPDATE scheduled_templates SET \(sets.joined(separator: ", ")) WHERE id = ?", arguments: StatementArguments(bind))
    }

    static func delete(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let id: String }
        let id = try args.to(A.self).id
        try db.execute(sql: "DELETE FROM scheduled_templates WHERE id = ?", arguments: [id])
        // The template's skips go with it. Left behind they would be harmless — no
        // template reads them — but they would sit in every export forever.
        var skips = try ScheduledSkips.load(db)
        if skips.removeValue(forKey: id) != nil { try ScheduledSkips.save(db, skips) }
    }

    // MARK: skipping one occurrence (native-first)

    /// Skip ONE occurrence: it stops being due, is not generated, forecast or
    /// reminded about, and the caps do not count it (see `Selectors.occurrencesUpTo`).
    ///
    /// Refuses a date that is not an occurrence of this template, and one already
    /// posted — that money has moved; skipping it would only hide the record of it.
    /// Skipping twice is a no-op.
    static func skip(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let templateId: String; let date: String }
        let a = try args.to(A.self)
        guard let t = try Row.fetchOne(db, sql: "SELECT * FROM scheduled_templates WHERE id = ?", arguments: [a.templateId]) else {
            throw I18nError("error.notFound.template", [:], "Template not found")
        }
        let name = (t["name"] as String?) ?? ""
        let recurrence = ScheduledTemplate(
            id: t["id"], name: name, type: t["kind"], frequency: t["frequency"],
            dayOfMonth: (t["day_of_month"] as Int?) ?? 1, weekDay: t["day_of_week"], accountId: t["account_id"],
            startDate: t["start_date"], endDate: t["end_date"], nextRun: (t["next_run"] as String?) ?? "")
        guard isYMD(a.date), Selectors.isOccurrence(recurrence, a.date) else {
            throw I18nError("error.scheduled.notAnOccurrence", ["name": name, "date": a.date],
                            "\(a.date) is not an occurrence of \"\(name)\"")
        }
        let posted = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM entries
             WHERE source_template_id = ? AND COALESCE(occurrence_date, date) = ?
            """, arguments: [a.templateId, a.date]) ?? 0
        if posted > 0 {
            throw I18nError("error.scheduled.skipAlreadyPosted", ["name": name, "date": a.date],
                            "\"\(name)\" was already posted for \(a.date)")
        }
        var skips = try ScheduledSkips.load(db)
        var dates = Set(skips[a.templateId] ?? [])
        guard dates.insert(a.date).inserted else { return }
        skips[a.templateId] = dates.sorted()
        try ScheduledSkips.save(db, skips)
    }

    /// Undo a skip: the occurrence is due again. Un-skipping one that isn't skipped
    /// is a no-op, so a stale button can't fail.
    static func unskip(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let templateId: String; let date: String }
        let a = try args.to(A.self)
        var skips = try ScheduledSkips.load(db)
        guard var dates = skips[a.templateId], let i = dates.firstIndex(of: a.date) else { return }
        dates.remove(at: i)
        skips[a.templateId] = dates.isEmpty ? nil : dates
        try ScheduledSkips.save(db, skips)
    }

    // MARK: deleting a posted occurrence (native-only)

    /// The app's transaction delete: `deleteTransaction`, and then the occurrence a
    /// deleted row fulfilled counts as SKIPPED. A deleted row used to leave no trace,
    /// so "missed" came back for it: auto-post re-covers its mark's own day and
    /// re-posted a row deleted that day on the next foreground (for a transfer, the
    /// money moved twice), and one deleted on a later day read "overdue" instead.
    /// Undo (`restoreTransactions`) un-skips it again.
    ///
    /// Only an occurrence dated on or before `today`, still a real occurrence of an
    /// existing template, and fulfilled by nothing else — `skip`'s own refusals,
    /// which here mean "nothing to record". A row posted early and deleted puts its
    /// occurrence back to upcoming rather than skipping it: it is not missed, and
    /// Skip is right there if that is what the user meant.
    ///
    /// The web has the same action (its Pending screen's cancel), and its
    /// generator honours the skip list; the plain `deleteTransaction` stays as it was.
    static func deleteSkippingOccurrence(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let id: String; let today: String }
        let a = try args.to(A.self)
        guard isYMD(a.today) else {
            throw I18nError("error.invalidArgs", [:], "deleteTransactionSkippingOccurrence requires today as YYYY-MM-DD")
        }
        guard let ref = try Entries.resolveEntryRef(db, a.id) else { return }
        // Read before the delete takes them: the entry, plus the other half of a
        // cross-ledger transfer, which `deleteTransaction` deletes too.
        let fulfilled = try Row.fetchAll(db, sql: """
            SELECT DISTINCT source_template_id AS t, COALESCE(occurrence_date, date) AS d FROM entries
             WHERE source_template_id IS NOT NULL
               AND (id = ? OR interledger_link_id = (SELECT interledger_link_id FROM entries WHERE id = ?))
            """, arguments: [ref.entryId, ref.entryId]).map { (template: $0["t"] as String, date: $0["d"] as String) }
        try Transactions.deleteTransaction(db, Args(["id": .string(a.id)]))
        for o in fulfilled where o.date <= a.today {
            do { try skip(db, Args(["templateId": .string(o.template), "date": .string(o.date)])) }
            catch let e as I18nError where Self.nothingToSkip.contains(e.code) { continue }
        }
    }

    /// `skip`'s refusals that mean there is no occurrence to record a skip for.
    private static let nothingToSkip: Set<String> = [
        "error.notFound.template", "error.scheduled.notAnOccurrence", "error.scheduled.skipAlreadyPosted",
    ]

    static func addSplit(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let templateId: String; let accountId: String; let pct: Double? }
        let a = try args.to(A.self)
        let accountId = a.accountId.trimmingCharacters(in: .whitespacesAndNewlines)
        if accountId.isEmpty { throw I18nError("error.required.splitAccount", [:], "A split needs an account") }
        let sort = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(sort_order), -1) + 1 FROM scheduled_splits WHERE template_id = ?", arguments: [a.templateId]) ?? 0
        let id = "\(a.templateId)-s\(sort)-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6).lowercased())"
        try db.execute(sql: "INSERT INTO scheduled_splits (id,template_id,account_id,amount_pct,amount_abs,category_id,description,sort_order) VALUES (?,?,?,?,NULL,NULL,NULL,?)",
                       arguments: [id, a.templateId, accountId, a.pct ?? 0, sort])
        try db.execute(sql: "UPDATE scheduled_templates SET splits_enabled = 1, updated_at = datetime('now') WHERE id = ?", arguments: [a.templateId])
    }

    static func updateSplit(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let templateId: String; let index: Int; let pct: Double }
        let a = try args.to(A.self)
        try db.execute(sql: """
            UPDATE scheduled_splits SET amount_pct = ?
             WHERE id = (SELECT id FROM scheduled_splits WHERE template_id = ? ORDER BY sort_order LIMIT 1 OFFSET ?)
            """, arguments: [a.pct, a.templateId, a.index])
    }

    static func removeSplit(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let templateId: String; let index: Int }
        let a = try args.to(A.self)
        try db.execute(sql: """
            DELETE FROM scheduled_splits
             WHERE id = (SELECT id FROM scheduled_splits WHERE template_id = ? ORDER BY sort_order LIMIT 1 OFFSET ?)
            """, arguments: [a.templateId, a.index])
        let n = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM scheduled_splits WHERE template_id = ?", arguments: [a.templateId]) ?? 0
        if n == 0 {
            try db.execute(sql: "UPDATE scheduled_templates SET splits_enabled = 0, updated_at = datetime('now') WHERE id = ?", arguments: [a.templateId])
        }
    }
}

/// What one generator run did: how many occurrences it posted, and each one it
/// could not post, with the reason.
public struct AutoPostRun: Equatable, Sendable {
    public var posted: Int
    public var refused: [AutoPostRefusal]
}

/// An occurrence the generator could not post. `name` is the template's, so the app
/// can say which item without looking it up: the run covers every ledger, not only
/// the one on screen.
public struct AutoPostRefusal: Equatable, Sendable {
    public let templateId: String
    public let name: String
    public let occurrence: String
    public let error: I18nError

    public init(templateId: String, name: String, occurrence: String, error: I18nError) {
        self.templateId = templateId; self.name = name; self.occurrence = occurrence; self.error = error
    }
}

/// The last day a generator ran, this app's `autoPostDueScheduled` or the web's
/// `generateDueScheduled` (`app_state.scheduledAutoPostThrough`, `yyyy-MM-dd`) — the
/// floor below which neither generates.
///
/// Native-first, like `LedgerOrder`: a value in app_state, so no schema change, no
/// `SCHEMA_VERSION` bump. The web reads and moves the same key since finch#1058
/// (`auto-post-mark.ts`). It travels with the database — a `.finch` export clones
/// app_state whole — so restoring an older backup restores its mark too, and the
/// days since are caught up. A pack without one (from before either app kept it)
/// starts here from the day it is first run; the web catches it up from each start.
public enum AutoPostMark {
    /// The app_state key holding the day.
    public static let stateKey = "scheduledAutoPostThrough"

    /// The stored day; nil when auto-post has never run, or when the value is not a
    /// `yyyy-MM-dd` — an unreadable mark falls back to "first run", the safe side.
    public static func load(_ db: Database) throws -> String? {
        guard let raw = try AppDomain.getAppState(db, stateKey),
              let day = try? JSONDecoder().decode(String.self, from: Data(raw.utf8)), isYMD(day) else { return nil }
        return day
    }

    static func save(_ db: Database, _ day: String) throws {
        try AppDomain.setAppState(db, stateKey, String(data: try JSONEncoder().encode(day), encoding: .utf8) ?? "null")
    }
}

/// The first day auto-post covered each "Add automatically" template
/// (`app_state.scheduledAutoPostSince`): `{ templateId: "yyyy-MM-dd" }`. The floor
/// below which none of its occurrences counts as missed (`Selectors.missedFloor`),
/// since auto-post never back-fills: a template created with a past start date, or
/// switched on later, would otherwise read "overdue" for occurrences nobody owed.
///
/// Per template, not the global `AutoPostMark`: an occurrence auto-post could not
/// add after that day (no exchange rate) is still really missed, and the mark — the
/// latest run — would hide it. Kept by `autoPostDueScheduled` (`recordAutoPostSince`),
/// which the app runs straight after the sheet saves. Native-first app_state, like
/// the mark: the web keeps it too since finch#1058, and an export carries it.
public enum AutoPostSince {
    /// The app_state key holding the map.
    public static let stateKey = "scheduledAutoPostSince"

    /// The whole map; `[:]` when absent or unreadable — an unreadable one only means
    /// the next run re-records every template from its own floor.
    public static func load(_ db: Database) throws -> [String: String] {
        guard let raw = try AppDomain.getAppState(db, stateKey), let data = raw.data(using: .utf8),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return map.filter { isYMD($0.value) }
    }

    static func save(_ db: Database, _ map: [String: String]) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        try AppDomain.setAppState(db, stateKey, String(data: try enc.encode(map), encoding: .utf8) ?? "{}")
    }
}

/// The dates the web's generator had no exchange rate for (`app_state.scheduledRefused`):
/// `{ templateId: ["yyyy-MM-dd", …] }`, each list sorted. The web's Scheduled page names
/// them until they are posted or skipped. Only the parity action writes it here; the app
/// neither reads nor writes it, and an export carries it.
public enum ScheduledRefused {
    /// The app_state key holding the map.
    public static let stateKey = "scheduledRefused"

    /// The whole map; `[:]` when absent or unreadable.
    public static func load(_ db: Database) throws -> [String: [String]] {
        guard let raw = try AppDomain.getAppState(db, stateKey), let data = raw.data(using: .utf8),
              let map = try? JSONDecoder().decode([String: [String]].self, from: data) else { return [:] }
        return map.mapValues { $0.filter(isYMD) }.filter { !$0.value.isEmpty }
    }

    static func save(_ db: Database, _ map: [String: [String]]) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        try AppDomain.setAppState(db, stateKey, String(data: try enc.encode(map), encoding: .utf8) ?? "{}")
    }
}

/// The skipped occurrences of every template (`app_state.scheduledSkips`):
/// `{ templateId: ["yyyy-MM-dd", …] }`, each list sorted.
///
/// Native-first, the same way `LedgerOrder` is: a JSON value in app_state rather
/// than a new table, so it needs no schema change, no `SCHEMA_VERSION` bump and no
/// fixture regeneration — and the web (which has no skip UI) ignores the key.
/// One global map, because template ids are a global key. It travels with the
/// database: a `.finch` export clones app_state whole.
public enum ScheduledSkips {
    /// The app_state key holding the map.
    public static let stateKey = "scheduledSkips"

    /// The whole map; `[:]` when nothing was ever skipped, or when the value is
    /// unreadable — a malformed blob must not stop the Scheduled tab from loading.
    public static func load(_ db: Database) throws -> [String: [String]] {
        guard let raw = try AppDomain.getAppState(db, stateKey), let data = raw.data(using: .utf8),
              let map = try? JSONDecoder().decode([String: [String]].self, from: data) else { return [:] }
        return map
    }

    static func save(_ db: Database, _ map: [String: [String]]) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys   // stable bytes: an unchanged map diffs clean
        try AppDomain.setAppState(db, stateKey, String(data: try enc.encode(map), encoding: .utf8) ?? "{}")
    }
}
