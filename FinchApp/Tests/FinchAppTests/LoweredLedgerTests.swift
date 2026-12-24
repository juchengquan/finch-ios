import XCTest
import GRDB
import FinchCore
@testable import FinchApp

/// The app's side of finch getting back a ledger an older version opened (contract design
/// §2.6.2, open question 12): the one-time notice, the hold with Upgrade anyway (which keeps
/// a copy first, outside the cap), the skip case, and a lowered import.
@MainActor
final class LoweredLedgerTests: XCTestCase {
    private var dir: URL { FinchStore.dataDirectory }
    private var live: URL { dir.appendingPathComponent("finch.sqlite3") }
    private let next = "2027-01-01T00:00:00Z"
    /// A step waiting above B: what makes a hold possible.
    private var withWaiting: [ContractStep] {
        ContractSteps.all + [ContractStep(version: next, minReaderVersion: next, foreignKeysOff: false, legacyAlterTable: false,
                                          summary: "a test step after B",
                                          body: .sql("CREATE INDEX IF NOT EXISTS idx_waiting_test ON tags(color);"))]
    }

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Self.removeEverything()
        addTeardownBlock { Self.removeEverything() }
    }

    nonisolated private static func removeEverything() {
        let dir = FinchStore.dataDirectory
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm", "-journal", ".bak"] {
            try? fm.removeItem(atPath: dir.appendingPathComponent("finch.sqlite3").path + suffix)
        }
        for name in ["attachments", "attachments.bak", "widget_snapshot.stale.json"] {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasPrefix(UnopenedCopies.prefix) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// A ledger this build made, then visited by an older build: the re-stamp, and `damage`.
    private func visited(lastAudit: [String]? = nil, _ damage: (Database) throws -> Void = { _ in }) throws {
        let store = FinchStore()
        store.bootstrap()
        let q = try XCTUnwrap(store.dbQueue)
        try q.write { db in
            if let keys = lastAudit {
                try db.execute(sql: "UPDATE db_metadata SET last_audit = ?", arguments: [try CanonicalJSON.encode(["keys": keys])])
            }
            try db.execute(sql: "UPDATE db_metadata SET schema_version = ?", arguments: [Schema.frozenVersion])
            try damage(db)
        }
        try q.close()
    }

    private static func unsealOne(_ db: Database) throws {
        try db.execute(sql: "UPDATE entries SET sealed = 0 WHERE id = (SELECT id FROM entries ORDER BY id LIMIT 1)")
    }

    private func meta() throws -> Row {
        try DatabaseQueue(path: live.path).read { try Row.fetchOne($0, sql: "SELECT * FROM db_metadata")! }
    }

    func test_aVisitWithNothingWaiting_opens_withTheOneTimeNotice() throws {
        try visited { try $0.execute(sql: "CREATE INDEX idx_old_build ON entries(date)") }
        let store = FinchStore()
        store.bootstrap()
        XCTAssertNotNil(store.dbQueue)
        XCTAssertNil(store.liveFileHold)
        XCTAssertNil(store.dataError)
        XCTAssertEqual(store.ledgerNotice, RestoreWording.olderVersionChecked(problems: 0))
        XCTAssertEqual(store.ledgerNotice,
                       "An older version of finch opened this ledger. finch has checked it and found no problems.")
        // A second launch says nothing.
        let again = FinchStore()
        again.bootstrap()
        XCTAssertNil(again.ledgerNotice)
    }

    func test_aNewProblemWithAStepWaiting_isHeld_notShown_andUpgradeAnywayKeepsACopyThenOpens() async throws {
        try visited(lastAudit: [], Self.unsealOne)
        let store = FinchStore()
        store.contractSteps = withWaiting
        store.bootstrap()
        XCTAssertNil(store.dbQueue, "a held ledger is not shown")
        XCTAssertEqual(store.liveFileHold, LiveFileHold(newProblems: 1))
        XCTAssertTrue(store.liveFileUnopened)
        XCTAssertEqual(store.dataError, RestoreWording.olderVersionHeld(newProblems: 1))
        XCTAssertEqual(RestoreWording.dataErrorTitle(store), "Ledger not opened")
        // Still exportable as it is.
        _ = try await store.refusedLedgerPack()

        try await store.upgradeAnyway()
        XCTAssertNotNil(store.dbQueue)
        XCTAssertNil(store.liveFileHold)
        XCTAssertEqual(store.ledgerNotice, RestoreWording.olderVersionChecked(problems: 1))
        XCTAssertEqual(try meta()["contract_version"], next)
        // The copy kept first, outside the cap of 3.
        let copies = store.keptCopies()
        XCTAssertEqual(copies.count, 1)
        XCTAssertTrue(UnopenedCopies.outsideCap(copies[0].name, in: dir))
    }

    func test_aHeldLedgerStaysHeldAtTheNextLaunch() throws {
        try visited(lastAudit: [], Self.unsealOne)
        for _ in 0..<2 {
            let store = FinchStore()
            store.contractSteps = withWaiting
            store.bootstrap()
            XCTAssertEqual(store.liveFileHold, LiveFileHold(newProblems: 1))
        }
    }

    func test_lastUpgradedByANewerFinch_isRefusedAsTooNew_andNothingIsWritten() throws {
        try visited { db in
            try db.execute(sql: "UPDATE db_metadata SET contract_version = '2999-01-01T00:00:00Z', min_reader_version = ?",
                           arguments: [Schema.frozenVersion])
        }
        let before = try Data(contentsOf: live)
        let store = FinchStore()
        store.bootstrap()
        XCTAssertNil(store.dbQueue)
        XCTAssertEqual(store.liveFileRefusal, .needsNewerApp(floor: "2999-01-01T00:00:00Z"))
        XCTAssertEqual(store.dataError, RestoreWording.launchRefusal(.needsNewerApp(floor: "2999-01-01T00:00:00Z")))
        XCTAssertEqual(try Data(contentsOf: live), before)
    }

    /// Finding 2a: the notice points to Settings › About › Database, and the list there shows the
    /// table an older finch left behind, in plain words.
    func test_aBroughtBackTable_isInTheSettingsList_afterTheNotice() async throws {
        try visited(lastAudit: []) { try $0.execute(sql: "CREATE TABLE goals (id TEXT); INSERT INTO goals VALUES ('g1')") }
        let store = FinchStore()
        store.bootstrap()
        XCTAssertEqual(store.ledgerNotice,
                       "An older version of finch opened this ledger. finch found 1 problem: see Settings › About › Database.")
        store.runAuditInBackground()
        for _ in 0..<100 where store.auditProblems.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(store.auditProblems, [Audit.AuditProblem(code: .broughtBackTable, detail: "goals: 1 row")])
        XCTAssertEqual(RestoreWording.auditProblemTitle(.broughtBackTable), "Data an older finch left behind")
    }

    func test_theLaunchAuditIsRecorded() async throws {
        let store = FinchStore()
        store.bootstrap()
        let q = try XCTUnwrap(store.dbQueue)
        store.runAuditInBackground()
        // Through the store's own queue, which waits its turn. A second connection
        // (`meta()`) polled while the audit was writing threw "database is locked" (#32).
        func recorded() async throws -> String? {
            try await q.read { try String.fetchOne($0, sql: "SELECT last_audit FROM db_metadata") }
        }
        for _ in 0..<100 {
            if try await recorded() != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let audit = try await recorded()
        XCTAssertNotNil(audit)
    }
}
