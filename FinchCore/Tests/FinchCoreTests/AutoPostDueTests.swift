import XCTest
import GRDB
@testable import FinchCore

/// `autoPostDueScheduled` — the app's generator. Like the parity action
/// `generateDueScheduled` (GenerateDueTests) it books the status `auto_post` asks
/// for (1 confirmed, 0 pending) and never reaches below the high-water mark; unlike
/// it, it does not back-fill with no mark either, which is what makes it safe to
/// switch on for existing data.
final class AutoPostDueTests: XCTestCase {
    private func seeded() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { db in
            try db.execute(sql: "INSERT INTO ledgers (id,name,base_currency,is_default,created_at,updated_at) VALUES ('l1','L','USD',1,datetime('now'),datetime('now'))")
            for id in ["a1", "a2"] {
                try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES (?,'l1',?,'cash','USD',0,0,1,1,datetime('now'),datetime('now'))",
                               arguments: [id, id])
            }
        }
        return q
    }

    /// A monthly template on the 15th, from 2026-01-15.
    private func create(_ q: DatabaseQueue, id: String = "s1", type: String = "expense",
                        autoPost: Bool? = true, extra: [String: JSONValue] = [:]) throws {
        var args: [String: JSONValue] = [
            "id": .string(id), "ledgerId": .string("l1"), "name": .string("Rent \(id)"), "type": .string(type),
            "amount": .double(100), "frequency": .string("monthly"), "dayOfMonth": .int(15),
            "accountId": .string("a1"), "startDate": .string("2026-01-15"),
        ]
        if let autoPost { args["autoPost"] = .bool(autoPost) }
        if type == "transfer" { args["fromAccountId"] = .string("a2") }
        for (k, v) in extra { args[k] = v }
        try Apply.apply(dbQueue: q, action: "createScheduled", args: Args(args))
    }

    @discardableResult
    private func run(_ q: DatabaseQueue, _ today: String) throws -> Int {
        try Apply.applyReturningCount(dbQueue: q, action: "autoPostDueScheduled",
                                      args: Args(["today": .string(today), "time": .string("09:00")]))
    }

    private func runReporting(_ q: DatabaseQueue, _ today: String) throws -> AutoPostRun {
        try Apply.applyAutoPostDue(dbQueue: q, args: Args(["today": .string(today), "time": .string("09:00")]))
    }

    private func occurrences(_ q: DatabaseQueue, _ id: String = "s1") throws -> [String] {
        try q.read { db in
            try String.fetchAll(db, sql: "SELECT COALESCE(occurrence_date, date) FROM entries WHERE source_template_id = ? ORDER BY 1",
                                arguments: [id])
        }
    }

    private func statuses(_ q: DatabaseQueue, _ id: String = "s1") throws -> [String] {
        try q.read { db in
            try String.fetchAll(db, sql: "SELECT status FROM entries WHERE source_template_id = ? ORDER BY date",
                                arguments: [id])
        }
    }

    private func mark(_ q: DatabaseQueue) throws -> String? { try q.read { try AutoPostMark.load($0) } }

    // MARK: - What the existing data holds

    /// The rollout question: what do templates created before this shipped hold?
    /// Not the column default (1). Native `createScheduled` has always bound
    /// `autoPost ?? false` explicitly, and neither the sheet nor the demo seed ever
    /// passed it — so every natively created template holds 0. Pinned, because the
    /// rollout reasoning depends on it.
    func test_createWithoutAutoPost_stores0_notTheColumnDefault() throws {
        let q = try seeded()
        try create(q, autoPost: nil)
        XCTAssertEqual(try q.read { try Int.fetchOne($0, sql: "SELECT auto_post FROM scheduled_templates WHERE id = 's1'") }, 0)
    }

    func test_autoPost_isSetOnCreate_andChangedByUpdate() throws {
        let q = try seeded()
        try create(q, autoPost: true)
        func stored() throws -> Int? { try q.read { try Int.fetchOne($0, sql: "SELECT auto_post FROM scheduled_templates WHERE id = 's1'") } }
        XCTAssertEqual(try stored(), 1)
        try Apply.apply(dbQueue: q, action: "updateScheduled",
                        args: Args(["id": .string("s1"), "patch": .object(["autoPost": .bool(false)])]))
        XCTAssertEqual(try stored(), 0)
        try Apply.apply(dbQueue: q, action: "updateScheduled",
                        args: Args(["id": .string("s1"), "patch": .object(["autoPost": .bool(true)])]))
        XCTAssertEqual(try stored(), 1)
        // …and the projection carries it to the app.
        let t = try XCTUnwrap(try Projection.scheduledTemplates(dbQueue: q, ledgerId: "l1").first)
        XCTAssertTrue(t.postsAutomatically)
    }

    // MARK: - Rollout safety: the floor

    /// The first run generates TODAY's occurrence and nothing before it, even though
    /// January through September are all due and unposted. The parity action, with no
    /// mark yet, would have made nine rows here.
    func test_firstRun_doesNotBackfill() throws {
        let q = try seeded()
        try create(q)
        XCTAssertEqual(try run(q, "2026-10-15"), 1)
        XCTAssertEqual(try occurrences(q), ["2026-10-15"])
        XCTAssertEqual(try mark(q), "2026-10-15")
    }

    func test_firstRun_onANonDueDay_generatesNothing_butSetsTheMark() throws {
        let q = try seeded()
        try create(q)
        XCTAssertEqual(try run(q, "2026-10-17"), 0)
        XCTAssertEqual(try occurrences(q), [])
        XCTAssertEqual(try mark(q), "2026-10-17")
    }

    /// Days the app was not opened are caught up: the mark stays where the last run
    /// left it, so everything from there to today is generated.
    func test_laterRun_catchesUpFromTheMark() throws {
        let q = try seeded()
        try create(q)
        try run(q, "2026-08-01")
        XCTAssertEqual(try run(q, "2026-10-20"), 3)
        XCTAssertEqual(try occurrences(q), ["2026-08-15", "2026-09-15", "2026-10-15"])
        XCTAssertEqual(try mark(q), "2026-10-20")
    }

    /// A skipped occurrence is never auto-posted, and the occurrences around it
    /// still are: both stacks share `materializeDue`, which reads the skips.
    func test_skippedOccurrence_isNotAutoPosted() throws {
        let q = try seeded()
        try create(q)
        try run(q, "2026-08-01")
        try Apply.apply(dbQueue: q, action: "skipScheduledOccurrence",
                        args: Args(["templateId": .string("s1"), "date": .string("2026-09-15")]))
        XCTAssertEqual(try run(q, "2026-10-20"), 2)
        XCTAssertEqual(try occurrences(q), ["2026-08-15", "2026-10-15"])
    }

    /// No occurrence after the template's end date is auto-posted.
    func test_endDate_stopsAutoPost() throws {
        let q = try seeded()
        try create(q, extra: ["endDate": .string("2026-09-30")])
        try run(q, "2026-08-01")
        XCTAssertEqual(try run(q, "2026-12-20"), 2)
        XCTAssertEqual(try occurrences(q), ["2026-08-15", "2026-09-15"])
    }

    /// A template created today with a start date a year back starts from today.
    func test_newTemplateWithPastStart_doesNotBackfill() throws {
        let q = try seeded()
        try run(q, "2026-10-01")             // the app has been running
        try create(q)                        // starts 2026-01-15
        XCTAssertEqual(try run(q, "2026-10-01"), 0)
        XCTAssertEqual(try run(q, "2026-10-15"), 1)
        XCTAssertEqual(try occurrences(q), ["2026-10-15"])
    }

    /// The mark's own day is re-covered: a template created or switched on later the
    /// same day still gets that day's occurrence.
    func test_sameDay_templateCreatedAfterTheRun_stillGetsToday() throws {
        let q = try seeded()
        try run(q, "2026-10-15")             // morning: nothing to do yet
        try create(q)
        XCTAssertEqual(try run(q, "2026-10-15"), 1)
        XCTAssertEqual(try occurrences(q), ["2026-10-15"])
    }

    /// A manual template materializes from the mark too, as PENDING; switched on
    /// later, new occurrences are CONFIRMED. Neither back-fills.
    func test_switchedOnLater_startsFromThatDay() throws {
        let q = try seeded()
        try create(q, autoPost: false)
        try run(q, "2026-06-01")
        try run(q, "2026-09-30")
        XCTAssertEqual(try occurrences(q), ["2026-06-15", "2026-07-15", "2026-08-15", "2026-09-15"])
        XCTAssertEqual(try statuses(q), ["pending", "pending", "pending", "pending"])
        try Apply.apply(dbQueue: q, action: "updateScheduled",
                        args: Args(["id": .string("s1"), "patch": .object(["autoPost": .bool(true)])]))
        XCTAssertEqual(try run(q, "2026-10-16"), 1)
        XCTAssertEqual(try occurrences(q), ["2026-06-15", "2026-07-15", "2026-08-15", "2026-09-15", "2026-10-15"])
        XCTAssertEqual(try statuses(q), ["pending", "pending", "pending", "pending", "confirmed"])
    }

    /// A clock set back must not re-open old days.
    func test_markNeverMovesBackwards() throws {
        let q = try seeded()
        try create(q)
        try run(q, "2026-10-20")
        try run(q, "2026-09-01")
        XCTAssertEqual(try mark(q), "2026-10-20")
        XCTAssertEqual(try occurrences(q), [], "Sep 15 was before the first run")
    }

    /// A generated row the user deleted stays deleted once its day has passed —
    /// rather than coming back on every launch, as it would under the parity action.
    func test_deletedRow_isNotRecreatedAfterItsDay() throws {
        let q = try seeded()
        try create(q)
        try run(q, "2026-10-15")
        let id = try XCTUnwrap(try q.read { try String.fetchOne($0, sql: "SELECT id FROM entries WHERE source_template_id = 's1'") })
        try Apply.apply(dbQueue: q, action: "deleteTransaction", args: Args(["id": .string(id)]))
        XCTAssertEqual(try run(q, "2026-10-16"), 0)
        XCTAssertEqual(try occurrences(q), [])
    }

    func test_anUnreadableMark_isTreatedAsAFirstRun() throws {
        let q = try seeded()
        try create(q)
        try q.write { db in
            try db.execute(sql: "INSERT INTO app_state (key,value,created_at,updated_at) VALUES (?, 'garbage', datetime('now'), datetime('now'))",
                           arguments: [AutoPostMark.stateKey])
        }
        XCTAssertEqual(try run(q, "2026-10-15"), 1)
        XCTAssertEqual(try occurrences(q), ["2026-10-15"])
    }

    // MARK: - auto_post decides the status

    /// Both kinds materialize; `auto_post` only decides confirmed or pending.
    func test_manualTemplates_areGeneratedPending_autoOnesConfirmed() throws {
        let q = try seeded()
        try create(q, id: "manual", autoPost: false)
        try create(q, id: "auto", autoPost: true)
        try run(q, "2026-09-01")
        XCTAssertEqual(try run(q, "2026-10-20"), 4)
        XCTAssertEqual(try occurrences(q, "manual"), ["2026-09-15", "2026-10-15"])
        XCTAssertEqual(try occurrences(q, "auto"), ["2026-09-15", "2026-10-15"])
        XCTAssertEqual(try q.read { try String.fetchAll($0, sql: "SELECT status FROM entries WHERE source_template_id = 'manual'") },
                       ["pending", "pending"])
        XCTAssertEqual(try q.read { try String.fetchAll($0, sql: "SELECT status FROM entries WHERE source_template_id = 'auto'") },
                       ["confirmed", "confirmed"])
    }

    // MARK: - What gets posted

    /// auto_post = 1 lands CONFIRMED and moves the balance; stamped with the
    /// template and the occurrence it fulfils.
    func test_expense_isConfirmed_andStamped() throws {
        let q = try seeded()
        try create(q)
        try run(q, "2026-10-15")
        try q.read { db in
            let r = try XCTUnwrap(try Row.fetchOne(db, sql: "SELECT status, kind, date, occurrence_date, source_template_id, time FROM entries"))
            XCTAssertEqual(r["status"] as String, "confirmed")
            XCTAssertEqual(r["kind"] as String, "expense")
            XCTAssertEqual(r["date"] as String, "2026-10-15")
            XCTAssertEqual(r["occurrence_date"] as String?, "2026-10-15")
            XCTAssertEqual(r["source_template_id"] as String?, "s1")
            XCTAssertEqual(r["time"] as String?, "09:00")
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'a1'") ?? 0, -100, accuracy: 0.001)
        }
    }

    func test_income_isConfirmed() throws {
        let q = try seeded()
        try create(q, type: "income")
        try run(q, "2026-10-15")
        XCTAssertEqual(try q.read { try String.fetchAll($0, sql: "SELECT status FROM entries") }, ["confirmed"])
    }

    /// Transfers post CONFIRMED and move both balances — a pending transfer would
    /// leave two half-confirmed legs on two account ledgers.
    func test_transfer_isConfirmed_andMovesBalances() throws {
        let q = try seeded()
        try create(q, type: "transfer")
        try run(q, "2026-10-15")
        try q.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT status FROM entries"), ["confirmed"])
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT occurrence_date FROM entries"), "2026-10-15")
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'a1'") ?? 0, 100, accuracy: 0.001)
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'a2'") ?? 0, -100, accuracy: 0.001)
        }
    }

    // MARK: - No double posting

    func test_runningTwice_isIdempotent() throws {
        let q = try seeded()
        try create(q)
        try run(q, "2026-10-15")
        XCTAssertEqual(try run(q, "2026-10-15"), 0)
        XCTAssertEqual(try occurrences(q), ["2026-10-15"])
    }

    /// The notification's "Confirm now" posts through `postScheduled`; when it got
    /// there first, the generator sees that occurrence as done — even posted late
    /// under a different date — and does not add a second.
    func test_occurrencePostedByPostScheduled_isNotGeneratedAgain() throws {
        let q = try seeded()
        try create(q)
        try run(q, "2026-10-01")
        try Apply.apply(dbQueue: q, action: "postScheduled", args: Args([
            "templateId": .string("s1"), "date": .string("2026-10-16"), "occurrenceDate": .string("2026-10-15"),
        ]))
        XCTAssertEqual(try run(q, "2026-10-16"), 0)
        XCTAssertEqual(try occurrences(q), ["2026-10-15"])
    }

    /// The manual "Post" flow saves the prefilled Add sheet: an `addTransaction`
    /// carrying the template and occurrence. Same dedupe.
    func test_occurrencePostedFromTheSheet_isNotGeneratedAgain() throws {
        let q = try seeded()
        try create(q)
        try run(q, "2026-10-01")
        try Apply.apply(dbQueue: q, action: "addTransaction", args: Args([
            "ledgerId": .string("l1"), "accountId": .string("a1"), "amount": .double(-100), "merchant": .string("Rent"),
            "date": .string("2026-10-14"), "sourceTemplateId": .string("s1"), "occurrenceDate": .string("2026-10-15"),
            "skipRules": .bool(true),
        ]))
        XCTAssertEqual(try run(q, "2026-10-20"), 0)
        XCTAssertEqual(try occurrences(q), ["2026-10-15"])
    }

    // MARK: - Caps

    func test_installmentTotal_capsGeneration() throws {
        let q = try seeded()
        try create(q, extra: ["installmentTotal": .int(2)])
        try run(q, "2026-08-01")
        XCTAssertEqual(try run(q, "2026-12-31"), 2)
        XCTAssertEqual(try occurrences(q), ["2026-08-15", "2026-09-15"])
    }

    /// Auto-post books each occurrence, and those rows spend the plan whatever
    /// their status: Post now on a plan whose every payment is already booked is
    /// refused, rather than booking a payment beyond its total.
    func test_installmentTotal_bookedRowsSpendThePlan() throws {
        let q = try seeded()
        try create(q, extra: ["installmentTotal": .int(2)])
        try run(q, "2026-08-01")
        try run(q, "2026-12-31")
        XCTAssertEqual(try q.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM entries WHERE status = 'confirmed'") }, 2)
        XCTAssertThrowsError(try Apply.apply(dbQueue: q, action: "postScheduled",
                                             args: Args(["templateId": .string("s1"), "date": .string("2026-12-15")]))) {
            XCTAssertEqual(($0 as? I18nError)?.code, "error.scheduled.installmentDone")
        }
        XCTAssertEqual(try occurrences(q), ["2026-08-15", "2026-09-15"])
    }

    func test_variableAmountTemplate_isSkipped() throws {
        let q = try seeded()
        try create(q, extra: ["amount": .null])
        try run(q, "2026-10-01")
        XCTAssertEqual(try run(q, "2026-10-20"), 0)
    }

    func test_inactiveTemplate_isSkipped() throws {
        let q = try seeded()
        try create(q)
        try q.write { try $0.execute(sql: "UPDATE scheduled_templates SET is_active = 0") }
        try run(q, "2026-10-01")
        XCTAssertEqual(try run(q, "2026-10-20"), 0)
    }

    func test_rejectsAMalformedToday() throws {
        let q = try seeded()
        XCTAssertThrowsError(try run(q, "10/17/2026"))
        XCTAssertNil(try mark(q))
    }

    // MARK: - The parity action keeps the same mark

    private func load(_ q: DatabaseQueue, _ today: String) throws {
        try Apply.apply(dbQueue: q, action: "generateDueScheduled",
                        args: Args(["today": .string(today), "time": .string("09:00")]))
    }

    /// `generateDueScheduled`, the web's page-load generator, never books what the
    /// app has settled: it starts the day after the mark, and moves the mark on.
    func test_parityAction_startsAfterTheMark_andMovesIt() throws {
        let q = try seeded()
        try create(q)
        try run(q, "2026-10-01")
        try load(q, "2026-10-14")
        XCTAssertEqual(try occurrences(q), [])
        XCTAssertEqual(try mark(q), "2026-10-14")
        try load(q, "2026-10-20")
        XCTAssertEqual(try occurrences(q), ["2026-10-15"])
        XCTAssertEqual(try run(q, "2026-10-20"), 0, "and the app books nothing the web did")
    }

    /// The one difference from the app's generator: with no mark, it catches up from
    /// each template's start. Then it leaves a mark, so it does that once.
    func test_parityAction_withoutAMark_catchesUpFromTheStart_once() throws {
        let q = try seeded()
        try create(q, autoPost: false)
        try load(q, "2026-03-20")
        XCTAssertEqual(try occurrences(q), ["2026-01-15", "2026-02-15", "2026-03-15"])
        XCTAssertEqual(try mark(q), "2026-03-20")
        try create(q, id: "later")
        try load(q, "2026-03-21")
        XCTAssertEqual(try occurrences(q, "later"), [])
    }

    /// A changed day books none of the months already paid again.
    func test_parityAction_afterADayChange_booksNothingOld() throws {
        let q = try seeded()
        try create(q)
        try load(q, "2026-03-20")
        try Apply.apply(dbQueue: q, action: "updateScheduled",
                        args: Args(["id": .string("s1"), "patch": .object(["dayOfMonth": .int(18), "amount": .double(120)])]))
        try load(q, "2026-04-01")
        XCTAssertEqual(try occurrences(q), ["2026-01-15", "2026-02-15", "2026-03-15"])
        try load(q, "2026-04-20")
        XCTAssertEqual(try occurrences(q), ["2026-01-15", "2026-02-15", "2026-03-15", "2026-04-18"])
    }

    func test_parityAction_neverMovesTheMarkBack_norSetsItFromAnUnreadableDay() throws {
        let q = try seeded()
        try create(q)
        try load(q, "garbage")
        XCTAssertNil(try mark(q))
        try load(q, "2026-10-20")
        try load(q, "2026-09-01")
        try load(q, "garbage")
        XCTAssertEqual(try mark(q), "2026-10-20")
    }

    // MARK: - A refused occurrence

    /// A template on a KRW account with no KRW rate: auto-post skips its occurrence
    /// rather than failing the whole run (which used to roll back every OTHER
    /// template's rows and the mark, on every launch). The skipped one stays unposted,
    /// so it is still due; posting it by hand gives the reason, and once a rate exists
    /// it posts.
    func test_anOccurrenceWithNoRate_isSkipped_andTheRestStillPost() throws {
        let q = try seeded()
        try q.write { db in
            try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES ('krw','l1','Seoul','cash','KRW',0,0,1,1,datetime('now'),datetime('now'))")
        }
        try create(q)
        try create(q, id: "s2", extra: ["accountId": .string("krw")])
        try run(q, "2026-10-01")
        XCTAssertEqual(try run(q, "2026-10-20"), 1)
        XCTAssertEqual(try occurrences(q), ["2026-10-15"])
        XCTAssertEqual(try occurrences(q, "s2"), [])
        XCTAssertEqual(try mark(q), "2026-10-20")
        XCTAssertEqual(try q.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM exchange_rates WHERE currency = 'KRW'") }, 0)

        let post = { try Apply.apply(dbQueue: q, action: "postScheduled",
                                     args: Args(["templateId": .string("s2"), "date": .string("2026-10-15")])) }
        XCTAssertThrowsError(try post()) { XCTAssertEqual(($0 as? I18nError)?.code, "error.fx.noRate") }
        try Apply.apply(dbQueue: q, action: "setExchangeRate", args: Args([
            "date": .string("2026-10-01"), "currency": .string("KRW"), "rate": .double(0.00072)]))
        try post()
        XCTAssertEqual(try occurrences(q, "s2"), ["2026-10-15"])
    }

    /// The refusal comes back with the run, named and with its reason, so the app
    /// can say so: nothing else would, since the mark moves on past it.
    func test_aRefusedOccurrence_isReportedWithItsReason() throws {
        let q = try seeded()
        try q.write { db in
            try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES ('krw','l1','Seoul','cash','KRW',0,0,1,1,datetime('now'),datetime('now'))")
        }
        try create(q)
        try create(q, id: "s2", extra: ["accountId": .string("krw")])
        try run(q, "2026-10-01")
        let result = try runReporting(q, "2026-10-20")
        XCTAssertEqual(result.posted, 1)
        XCTAssertEqual(result.refused.map(\.templateId), ["s2"])
        XCTAssertEqual(result.refused.first?.name, "Rent s2")
        XCTAssertEqual(result.refused.first?.occurrence, "2026-10-15")
        XCTAssertEqual(result.refused.first?.error.code, "error.fx.noRate")
    }

    // MARK: - A template that throws

    /// A transfer from an account to itself: the sheet can't save one, an imported
    /// or synced database can. Its post throws, and that used to fail the whole run
    /// — no other template's rows, no mark, on every launch, and nothing said.
    private func insertSelfTransfer(_ q: DatabaseQueue, id: String = "bad") throws {
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO scheduled_templates (id,ledger_id,name,kind,amount,account_id,from_account_id,frequency,day_of_month,start_date,auto_post,is_active,created_at,updated_at)
                VALUES (?,'l1','Loop','transfer',50,'a1','a1','monthly',15,'2026-01-15',1,1,datetime('now'),datetime('now'))
                """, arguments: [id])
        }
    }

    func test_aTemplateThatThrows_isRefused_andTheRestStillPost() throws {
        let q = try seeded()
        try create(q)
        try insertSelfTransfer(q)
        try run(q, "2026-10-01")
        let result = try runReporting(q, "2026-10-20")
        XCTAssertEqual(result.posted, 1)
        XCTAssertEqual(try occurrences(q), ["2026-10-15"])
        XCTAssertEqual(try occurrences(q, "bad"), [])
        XCTAssertEqual(try mark(q), "2026-10-20", "the mark moves on, so fixing the template later floods nothing in")
        XCTAssertEqual(result.refused.map(\.occurrence), ["2026-10-15"])
        XCTAssertEqual(result.refused.first?.error.code, "error.transfer.sameAccount")
    }

    /// The SAVEPOINT is per template: one that fails part-way keeps none of its rows
    /// (a half-posted run would read as paid up to the failure), and the others keep
    /// theirs. The failure here is a trigger refusing the second occurrence.
    func test_aTemplateThatFailsPartWay_keepsNoneOfItsRows() throws {
        let q = try seeded()
        try create(q, id: "other", extra: ["frequency": .string("daily")])
        try create(q, id: "daily", extra: ["frequency": .string("daily")])
        try run(q, "2026-10-01")
        try q.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER boom BEFORE INSERT ON entries
                WHEN NEW.source_template_id = 'daily' AND NEW.occurrence_date = '2026-10-03'
                BEGIN SELECT RAISE(ABORT, 'boom'); END
                """)
        }
        let result = try runReporting(q, "2026-10-04")
        XCTAssertEqual(try occurrences(q, "daily"), ["2026-10-01"], "the 2nd rolled back with the 3rd")
        XCTAssertEqual(result.refused.map(\.occurrence), ["2026-10-02", "2026-10-03", "2026-10-04"])
        XCTAssertEqual(try occurrences(q, "other"), ["2026-10-01", "2026-10-02", "2026-10-03", "2026-10-04"])
        XCTAssertEqual(result.posted, 3)
        XCTAssertEqual(try mark(q), "2026-10-04")
    }

    /// The parity action (which the web runs on every load) carries on past it too.
    func test_parityAction_carriesOnPastATemplateThatThrows() throws {
        let q = try seeded()
        try create(q, autoPost: false)
        try insertSelfTransfer(q)
        try Apply.apply(dbQueue: q, action: "generateDueScheduled", args: Args(["today": .string("2026-02-20")]))
        XCTAssertEqual(try occurrences(q), ["2026-01-15", "2026-02-15"])
        XCTAssertEqual(try occurrences(q, "bad"), [])
    }

    /// The parity action skips the same way (and so does the web's), and writes the
    /// dates down until they are posted, skipped, or their template is gone.
    func test_parityAction_skipsAnOccurrenceWithNoRate() throws {
        let q = try seeded()
        try q.write { db in
            try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES ('krw','l1','Seoul','cash','KRW',0,0,1,1,datetime('now'),datetime('now'))")
        }
        try create(q, autoPost: false)
        try create(q, id: "s2", type: "transfer", autoPost: false, extra: ["accountId": .string("krw")])
        try Apply.apply(dbQueue: q, action: "generateDueScheduled", args: Args(["today": .string("2026-02-20")]))
        XCTAssertEqual(try occurrences(q), ["2026-01-15", "2026-02-15"])
        XCTAssertEqual(try occurrences(q, "s2"), [])

        func refused() throws -> [String: [String]] { try q.read { try ScheduledRefused.load($0) } }
        XCTAssertEqual(try refused(), ["s2": ["2026-01-15", "2026-02-15"]])
        try load(q, "2026-04-20")
        XCTAssertEqual(try refused(), ["s2": ["2026-01-15", "2026-02-15", "2026-03-15", "2026-04-15"]])
        try Apply.apply(dbQueue: q, action: "setExchangeRate", args: Args([
            "date": .string("2026-04-20"), "currency": .string("KRW"), "rate": .double(0.00072)]))
        try Apply.apply(dbQueue: q, action: "postScheduled",
                        args: Args(["templateId": .string("s2"), "date": .string("2026-01-15")]))
        try Apply.apply(dbQueue: q, action: "skipScheduledOccurrence",
                        args: Args(["templateId": .string("s2"), "date": .string("2026-02-15")]))
        try load(q, "2026-05-20")
        XCTAssertEqual(try occurrences(q, "s2"), ["2026-01-15", "2026-05-15"])
        XCTAssertEqual(try refused(), ["s2": ["2026-03-15", "2026-04-15"]])
        try Apply.apply(dbQueue: q, action: "deleteScheduled", args: Args(["id": .string("s2")]))
        try load(q, "2026-05-21")
        XCTAssertEqual(try refused(), [:])
    }

    /// The app's own generator tells the user instead, and writes nothing down.
    func test_theAppsGenerator_writesNoRefusedDates() throws {
        let q = try seeded()
        try q.write { db in
            try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES ('krw','l1','Seoul','cash','KRW',0,0,1,1,datetime('now'),datetime('now'))")
        }
        try create(q, extra: ["accountId": .string("krw")])
        XCTAssertEqual(try runReporting(q, "2026-10-15").refused.count, 1)
        XCTAssertNil(try q.read { try AppDomain.getAppState($0, ScheduledRefused.stateKey) })
    }
}
