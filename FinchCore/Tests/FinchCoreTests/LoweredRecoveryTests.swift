import XCTest
import GRDB
@testable import FinchCore

/// What finch does when it gets back a ledger an older finch opened in the meantime
/// (plans/2026-12-15-contract-and-versions-design.md §2.6.2, §2.6.3), through
/// `Migrations.runAll` and `LoweredRecovery.upgradeAnyway`. Each "visit" is what an older
/// build leaves: `schema_version` re-stamped to 2026-10-19 below the ledger's
/// `contract_version`, and the damage its old code can do. The web's
/// `lowered-recovery.test.ts` runs the same cases.
final class LoweredRecoveryTests: XCTestCase {
    private let b = Schema.baselineVersion!
    private let next = "2027-01-01T00:00:00Z"
    /// A step waiting above B: what makes a hold possible (§2.6.2 step 5).
    private var withWaiting: [ContractStep] {
        ContractSteps.all + [ContractStep(version: next, minReaderVersion: next, foreignKeysOff: false, legacyAlterTable: false,
                                          summary: "a test step after B",
                                          body: .sql("CREATE INDEX IF NOT EXISTS idx_waiting_test ON tags(color);"))]
    }

    /// A ledger this build made, with a few rows, then visited by an older build.
    private func visited(lastAudit: [String]? = nil, _ damage: (Database) throws -> Void = { _ in }) throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO ledgers (id, name, base_currency, is_default, created_at, updated_at) VALUES ('l1', 'L', 'USD', 1, 'x', 'x');
                INSERT INTO accounts (id, ledger_id, name, type, currency, current_balance, created_at, updated_at)
                  VALUES ('a1', 'l1', 'Checking', 'savings', 'USD', 0, 'x', 'x');
                INSERT INTO categories (id, ledger_id, name, kind, created_at, updated_at) VALUES ('c1', 'l1', 'Food', 'expense', 'x', 'x');
                """)
            for (id, amount) in [("e1", 12.5), ("e2", 7.25)] {
                try db.execute(sql: """
                    INSERT INTO entries (id, ledger_id, date, description, kind, status, sealed, created_at, updated_at)
                      VALUES (?, 'l1', '2026-01-05', 'Lunch', 'expense', 'confirmed', 0, 'x', 'x');
                    INSERT INTO postings (id, entry_id, account_id, amount, currency, amount_base, exchange_rate, sort_order)
                      VALUES (? || 'a', ?, 'a1', ?, 'USD', ?, 1, 0);
                    INSERT INTO postings (id, entry_id, category_id, amount, currency, amount_base, exchange_rate, sort_order)
                      VALUES (? || 'c', ?, 'c1', ?, 'USD', ?, 1, 1);
                    UPDATE entries SET sealed = 1 WHERE id = ?;
                    """, arguments: [id, id, id, -amount, -amount, id, id, amount, amount, id])
            }
            // The balance trigger stamped the wall clock: pin it, so two ledgers made a
            // second apart compare equal.
            try db.execute(sql: "UPDATE accounts SET updated_at = 'x'")
            if let keys = lastAudit {
                try db.execute(sql: "UPDATE db_metadata SET last_audit = ?",
                               arguments: [try CanonicalJSON.encode(["keys": keys])])
            }
            try db.execute(sql: "UPDATE db_metadata SET schema_version = ?", arguments: [Schema.frozenVersion])
            try damage(db)
        }
        return q
    }

    /// §2.6.2 step 0 with the timeline (§7.1): an older build's edits weren't counted, so
    /// the return ends the timeline at the sentinel, once per visit; a later launch doesn't
    /// end it again, and a second visit gets its own ending.
    func test_aVisit_endsTheTimelineOnce_andASecondVisitEndsItAgain() throws {
        let q = try visited()
        let first = try XCTUnwrap(try meta(q)["instance_id"] as String?)
        try Migrations.runAll(on: q)
        guard case .state(let t1) = try q.read({ try LedgerTimeline.read($0) }) else { return XCTFail("no timeline") }
        XCTAssertEqual(t1.lineage, [first: LedgerTimeline.sentinel])
        XCTAssertNotEqual(t1.instanceId, first)
        XCTAssertEqual(t1.changeCount, 0)
        try Migrations.runAll(on: q)
        XCTAssertEqual(try q.read { try LedgerTimeline.read($0) }, .state(t1), "the next launch ends nothing")
        try q.write { try $0.execute(sql: "UPDATE db_metadata SET schema_version = ?", arguments: [Schema.frozenVersion]) }
        try Migrations.runAll(on: q)
        guard case .state(let t2) = try q.read({ try LedgerTimeline.read($0) }) else { return XCTFail("no timeline") }
        XCTAssertEqual(t2.lineage, [first: LedgerTimeline.sentinel, t1.instanceId: LedgerTimeline.sentinel])
    }

    /// What an older build's DDL and code can leave behind (§2.6, §12.10).
    private static func oldBuildDamage(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TRIGGER tr_post_balance_old AFTER INSERT ON postings BEGIN
              UPDATE accounts SET current_balance = current_balance + NEW.amount WHERE id = NEW.account_id; END;
            DROP TRIGGER tr_entry_fts_update;
            CREATE TRIGGER tr_entry_fts_update AFTER UPDATE OF description ON entries BEGIN
              UPDATE entries_fts SET description = NEW.description WHERE id = NEW.id; END;
            CREATE INDEX idx_old_build ON entries(date);
            DELETE FROM entries_fts WHERE id = 'e1';
            UPDATE accounts SET current_balance = current_balance + 1;
            """)
    }

    /// A problem the audit will find: an entry left unsealed.
    private static func newProblem(_ db: Database) throws {
        try db.execute(sql: "UPDATE entries SET sealed = 0 WHERE id = 'e1'")
    }

    private func meta(_ q: DatabaseQueue) throws -> Row {
        try q.read { try Row.fetchOne($0, sql: "SELECT * FROM db_metadata")! }
    }

    private func rows(_ q: DatabaseQueue) throws -> String {
        // The shared rows (§5.3), db_metadata and the fingerprint left out.
        var out: [String] = []
        var skip = false
        for l in try q.read({ try ContractDump.dump($0) }).split(separator: "\n") {
            if l.hasPrefix("T ") || l.hasPrefix("A ") || l.hasPrefix("FP ") { skip = l == "T db_metadata" }
            if !skip && !l.hasPrefix("FP ") { out.append(String(l)) }
        }
        return out.joined(separator: "\n")
    }

    private func names(_ q: DatabaseQueue, _ list: [String]) throws -> [String] {
        try q.read { db in try list.filter { try String.fetchOne(db, sql: "SELECT name FROM sqlite_master WHERE name = ?", arguments: [$0]) != nil } }
    }

    // MARK: - Nothing waiting

    func test_withNothingWaiting_itIsReconvergedAndRederived_opens_andIsCheckedClean() throws {
        let clean = try visited()
        let before = try rows(clean)
        let q = try visited(Self.oldBuildDamage)
        XCTAssertEqual(try meta(q)["schema_version"], Schema.frozenVersion)
        XCTAssertEqual(try Migrations.runAll(on: q).recovery, .recovered(problemCount: 0, applied: []))
        XCTAssertEqual(try rows(q), before, "every row as it was, the stale ones re-derived")
        XCTAssertEqual(try names(q, ["tr_post_balance_old", "idx_old_build"]), [])
        try q.read { db in
            XCTAssertEqual(ContractShape.check(try ContractShape.fingerprint(db), against: try ContractShape.shapeAt(Schema.version)).differences, [])
        }
        let m = try meta(q)
        XCTAssertEqual([m["schema_version"], m["contract_version"]] as [String?], [Schema.version, Schema.version])
        XCTAssertEqual(m["lowered_pending"] as Int?, 0)
        let record = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data((m["last_audit"] as String).utf8)) as? [String: Any])
        XCTAssertEqual(record["contract_version"] as? String, Schema.version)
        XCTAssertEqual(record["keys"] as? [String], [])
        // A second launch has nothing to recover.
        XCTAssertEqual(try Migrations.runAll(on: q).recovery, LoweredRecovery.Live.none)
    }

    func test_theKnownExtrasStay_theLegacyTableAndTheIndexNamedOnTheList() throws {
        let q = try visited { db in
            try db.execute(sql: """
                CREATE TABLE transactions (id TEXT PRIMARY KEY, account_id TEXT, date TEXT);
                CREATE INDEX idx_txn_account_date ON transactions(account_id, date);
                CREATE INDEX idx_txn_not_on_the_list ON transactions(date);
                """)
        }
        guard case .recovered = try Migrations.runAll(on: q).recovery else { return XCTFail("not recovered") }
        XCTAssertEqual(try names(q, ["transactions", "idx_txn_account_date", "idx_txn_not_on_the_list"]),
                       ["transactions", "idx_txn_account_date"])
    }

    func test_withProblems_itStillOpens_andTheyAreCounted() throws {
        let q = try visited(lastAudit: [], Self.newProblem)
        XCTAssertEqual(try Migrations.runAll(on: q).recovery, .recovered(problemCount: 1, applied: []))
        XCTAssertEqual(try q.read { try LoweredRecovery.lastAuditKeys($0) }, ["unsealed:e1"])
    }

    func test_aBroughtBackTableIsNeverDropped_andWithRowsIsAProblem() throws {
        let q = try visited(lastAudit: []) { try $0.execute(sql: "CREATE TABLE goals (id TEXT); INSERT INTO goals VALUES ('g1')") }
        XCTAssertEqual(try Migrations.runAll(on: q).recovery, .recovered(problemCount: 1, applied: []))
        XCTAssertEqual(try q.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM goals") }, 1)
        XCTAssertEqual(try q.read { try LoweredRecovery.lastAuditKeys($0) }, ["brought-back-table:goals: 1 row"])
    }

    /// Finding 2a: the table is in the regular audit too, so Settings lists it, and the launch
    /// audit's record keeps it.
    func test_theBroughtBackTableIsInTheRegularAudit_andStaysOnRecord() throws {
        let q = try visited(lastAudit: []) { try $0.execute(sql: "CREATE TABLE goals (id TEXT); INSERT INTO goals VALUES ('g1')") }
        try Migrations.runAll(on: q)
        let problems = try Audit.run(on: q)
        XCTAssertEqual(problems, [Audit.AuditProblem(code: .broughtBackTable, detail: "goals: 1 row")])
        // What FinchStore.runAuditInBackground records after first paint.
        try q.write { try LoweredRecovery.recordAudit($0, now: Migrations.nowISO(), problems: problems.map(LoweredRecovery.Problem.init)) }
        XCTAssertEqual(try q.read { try LoweredRecovery.lastAuditKeys($0) }, ["brought-back-table:goals: 1 row"])
        // A ledger-scoped audit is about the books only.
        XCTAssertEqual(try Audit.run(on: q, ledgerId: "l1"), [])
    }

    /// Finding 2b: a second visit, now with a step waiting, doesn't hold over the table already on
    /// record.
    func test_aSecondVisitWithAStepWaiting_doesNotHoldOverTheTableOnRecord() throws {
        let q = try visited(lastAudit: []) { try $0.execute(sql: "CREATE TABLE goals (id TEXT); INSERT INTO goals VALUES ('g1')") }
        try Migrations.runAll(on: q)
        let problems = try Audit.run(on: q)
        try q.write { try LoweredRecovery.recordAudit($0, now: Migrations.nowISO(), problems: problems.map(LoweredRecovery.Problem.init)) }
        try q.write { try $0.execute(sql: "UPDATE db_metadata SET schema_version = ?", arguments: [Schema.frozenVersion]) }
        guard case .recovered(let count, let applied) = try Migrations.runAll(on: q, steps: withWaiting).recovery
        else { return XCTFail("held over a problem already on record") }
        XCTAssertEqual(count, 1)
        XCTAssertEqual(applied, [next])
    }

    // MARK: - A step waiting

    func test_onlyProblemsOnRecord_theStepRuns() throws {
        let q = try visited(lastAudit: ["unsealed:e1"], Self.newProblem)
        guard case .recovered = try Migrations.runAll(on: q, steps: withWaiting).recovery else { return XCTFail("not recovered") }
        XCTAssertEqual(try meta(q)["contract_version"], next)
    }

    func test_noAuditOnRecord_everyProblemCountsAsOld() throws {
        let q = try visited(Self.newProblem)
        guard case .recovered = try Migrations.runAll(on: q, steps: withWaiting).recovery else { return XCTFail("not recovered") }
    }

    func test_aNewProblem_isHeld_writtenNoFurther_andHeldAgainNextLaunch() throws {
        let q = try visited(lastAudit: []) { db in
            try Self.oldBuildDamage(db)
            try Self.newProblem(db)
        }
        for _ in 0..<2 {
            guard case let .held(newProblems, count) = try Migrations.runAll(on: q, steps: withWaiting).recovery
            else { return XCTFail("not held") }
            XCTAssertEqual(newProblems.map(\.key), ["unsealed:e1"])
            XCTAssertEqual(count, 1)
            let m = try meta(q)
            XCTAssertEqual([m["schema_version"], m["contract_version"]] as [String?], [Schema.version, Schema.version])
            XCTAssertEqual(m["lowered_pending"] as Int?, 1)
            XCTAssertEqual(try q.read { try LoweredRecovery.lastAuditKeys($0) }, [], "a hold records nothing")
            XCTAssertEqual(try names(q, ["tr_post_balance_old", "idx_old_build", "idx_waiting_test"]), [])
        }
    }

    func test_upgradeAnyway_recordsTheProblems_runsTheStep_andFinishes() throws {
        let q = try visited(lastAudit: [], Self.newProblem)
        guard case .held = try Migrations.runAll(on: q, steps: withWaiting).recovery else { return XCTFail("not held") }
        let done = try LoweredRecovery.upgradeAnyway(q, steps: withWaiting, now: Migrations.nowISO())
        XCTAssertEqual(done.problemCount, 1)
        XCTAssertEqual(done.applied, [next])
        let m = try meta(q)
        XCTAssertEqual([m["schema_version"], m["contract_version"]] as [String?], [next, next])
        XCTAssertEqual(m["lowered_pending"] as Int?, 0)
        XCTAssertEqual(try q.read { try LoweredRecovery.lastAuditKeys($0) }, ["unsealed:e1"])
        XCTAssertEqual(try Migrations.runAll(on: q, steps: withWaiting).recovery, LoweredRecovery.Live.none)
    }

    func test_aSecondVisitAfterAHold_isAcknowledgedAgain_andStillHeld() throws {
        let q = try visited(lastAudit: [], Self.newProblem)
        guard case .held = try Migrations.runAll(on: q, steps: withWaiting).recovery else { return XCTFail("not held") }
        try q.write { try $0.execute(sql: "UPDATE db_metadata SET schema_version = ?", arguments: [Schema.frozenVersion]) }
        guard case .held = try Migrations.runAll(on: q, steps: withWaiting).recovery else { return XCTFail("not held") }
        XCTAssertEqual(try meta(q)["schema_version"], Schema.version)
    }

    // MARK: - The skip case (Example 4b, Q12 d)

    func test_lastUpgradedByANewerFinch_isHeldAsTooNew_withNothingWritten() throws {
        let q = try visited { db in
            try db.execute(sql: "UPDATE db_metadata SET contract_version = '2999-01-01T00:00:00Z', min_reader_version = ?",
                           arguments: [Schema.frozenVersion])
            try db.execute(sql: "CREATE TRIGGER tr_post_balance_old AFTER INSERT ON postings BEGIN SELECT 1; END")
        }
        let before = try q.read { try ContractDump.dump($0) }
        for _ in 0..<2 {
            XCTAssertEqual(try Migrations.runAll(on: q).recovery, .tooNew(contractVersion: "2999-01-01T00:00:00Z"))
            XCTAssertEqual(try q.read { try ContractDump.dump($0) }, before)
        }
        XCTAssertThrowsError(try Migrations.runAll(on: q, purpose: .import)) {
            XCTAssertEqual($0 as? LoweredRecovery.ImportTooNew, .init(contractVersion: "2999-01-01T00:00:00Z"))
        }
        XCTAssertEqual(try q.read { try ContractDump.dump($0) }, before, "the import variant refuses before writing")
    }

    // MARK: - A lowered import (§2.6.3)

    func test_aLoweredImport_isReconvergedAndRederived_thenTheWaitingStepRuns() throws {
        let clean = try visited()
        let before = try rows(clean)
        let q = try visited(Self.oldBuildDamage)
        let result = try Migrations.runAll(on: q, purpose: .import, steps: withWaiting)
        XCTAssertEqual(result.recovery, LoweredRecovery.Live.none, "an import never holds")
        try LoweredRecovery.finish(q, now: Migrations.nowISO(), problems: [])
        XCTAssertEqual(try rows(q), before)
        let m = try meta(q)
        XCTAssertEqual([m["schema_version"], m["contract_version"]] as [String?], [next, next])
        XCTAssertEqual(m["lowered_pending"] as Int?, 0)
        XCTAssertEqual(try names(q, ["tr_post_balance_old", "idx_old_build", "idx_waiting_test"]), ["idx_waiting_test"])
    }

    func test_aLoweredImportWithABroughtBackTable_isInTheImportsAudit() throws {
        let q = try visited { try $0.execute(sql: "CREATE TABLE goals (id TEXT); INSERT INTO goals VALUES ('g1')") }
        try Migrations.runAll(on: q, purpose: .import)
        XCTAssertEqual(try Audit.run(on: q).map(\.code), [.broughtBackTable])
    }

    // MARK: - Cross-engine

    /// B's own fixture, an older build's visit (contract/fixtures/lowered/visit.sql), the live
    /// recovery with the harness's fixed now: byte-equal to the web's visit.after.dump.
    func test_theVisitFixture_recovers_toTheWebsDump_byteForByte() throws {
        let stepDir = ContractFixtures.contract.appendingPathComponent("steps/\(b.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: ":", with: ""))/fixture")
        let q = try DatabaseQueue()
        try q.writeWithoutTransaction { db in
            try db.execute(sql: try String(contentsOf: stepDir.appendingPathComponent("before.sql"), encoding: .utf8))
            try ContractShape.applyPragmas(db)
        }
        try ContractRunner.run(on: q, now: ContractShape.harnessNow, instanceId: ContractShape.harnessInstanceId,
                               appVersion: "contract-harness", upTo: b)
        try q.writeWithoutTransaction { try $0.execute(sql: try ContractFixtures.text("fixtures/lowered/visit.sql")) }
        guard case .recovered = try LoweredRecovery.recoverLive(q, now: ContractShape.harnessNow,
                                                                instanceId: ContractShape.harnessInstanceId)
        else { return XCTFail("not recovered") }
        let want = try ContractFixtures.text("fixtures/lowered/visit.after.dump")
        XCTAssertTrue(try q.read { try ContractDump.dump($0) } == want, "the recovery differs from the web's visit.after.dump")
    }

    // MARK: - The record

    func test_lastAudit_isCanonicalJSON_withSortedKeys() throws {
        let json = try LoweredRecovery.lastAuditJSON(
            now: "2027-01-01T00:00:00Z", contractVersion: b,
            problems: [.init(code: "unsealed", entryId: "e2", detail: "x"), .init(code: "trial-balance", detail: "l1 off by 1"),
                       .init(code: "unsealed", entryId: "e2", detail: "x")])
        XCTAssertEqual(json, #"{"at":"2027-01-01T00:00:00Z","contract_version":"2026-12-16T00:00:00Z","keys":["trial-balance:l1 off by 1","unsealed:e2"]}"#)
    }
}
