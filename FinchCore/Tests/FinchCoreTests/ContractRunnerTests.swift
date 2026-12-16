import GRDB
import XCTest
@testable import FinchCore

/// The contract runner (plans/2026-12-15-contract-and-versions-design.md §5.4), on
/// hand-made steps: there is no real step until the baseline upgrade. The web's
/// contract-runner.test.ts runs the same cases.
final class ContractRunnerTests: XCTestCase {
    private let now = "2027-01-01T00:00:00Z"
    private let v1 = "2027-01-10T00:00:00Z"
    private let v2 = "2027-02-01T00:00:00Z"

    /// A ledger already at the contract: db_metadata has the version columns.
    private func ledger(_ contractVersion: String? = nil) throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try q.writeWithoutTransaction { db in
            try db.execute(sql: """
                PRAGMA foreign_keys = ON;
                PRAGMA legacy_alter_table = OFF;
                CREATE TABLE db_metadata (id INTEGER PRIMARY KEY CHECK (id = 1), schema_version TEXT NOT NULL,
                  contract_version TEXT, min_reader_version TEXT, app_version TEXT, updated_at TEXT);
                CREATE TABLE parent (id TEXT PRIMARY KEY);
                CREATE TABLE child (id TEXT PRIMARY KEY, parent_id TEXT REFERENCES parent(id) ON DELETE CASCADE);
                INSERT INTO parent VALUES ('p1');
                INSERT INTO child VALUES ('c1', 'p1');
                """)
            try db.execute(sql: "INSERT INTO db_metadata VALUES (1, ?, ?, ?, 'old', 'old')",
                           arguments: [contractVersion ?? "2026-10-19T00:00:00Z", contractVersion, contractVersion])
        }
        return q
    }

    private func step(_ version: String, _ sql: String, minReader: String? = nil, fkOff: Bool = false,
                      legacy: Bool = false, paired: Bool = false) -> ContractStep {
        ContractStep(version: version, minReaderVersion: minReader ?? version, foreignKeysOff: fkOff,
                     legacyAlterTable: legacy, summary: "test", body: paired ? .paired : .sql(sql))
    }

    @discardableResult
    private func run(_ q: DatabaseQueue, _ steps: [ContractStep],
                     paired: [String: ContractPairedStep] = [:]) throws -> [String] {
        try ContractRunner.run(on: q, steps: steps, now: now, instanceId: "i", appVersion: "9.9", paired: paired)
    }

    private func meta(_ q: DatabaseQueue) throws -> Row {
        try q.read { try XCTUnwrap(Row.fetchOne($0, sql: "SELECT * FROM db_metadata")) }
    }

    private func tables(_ q: DatabaseQueue) throws -> [String] {
        try q.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name") }
    }

    private func pragma(_ q: DatabaseQueue, _ p: String) throws -> Int {
        try q.writeWithoutTransaction { try Int.fetchOne($0, sql: "PRAGMA \(p)") ?? -1 }
    }

    func testShipsWithTheBaselineUpgradeFirst_andLeavesALedgerAtTheNewestStepAsItWas() throws {
        XCTAssertEqual(ContractSteps.all.first?.version, Schema.baselineVersion)
        let q = try ledger(Schema.version)
        let before = try meta(q)
        XCTAssertEqual(try ContractRunner.run(on: q, now: now, instanceId: "i"), [])
        XCTAssertEqual(try meta(q), before)
    }

    func testRunsTheStepsAboveContractVersionInOrderAndStampsEach() throws {
        let q = try ledger()
        XCTAssertEqual(try run(q, [step(v2, "CREATE TABLE b (x)"),
                                   step(v1, "CREATE TABLE a (x)", minReader: "2026-12-01T00:00:00Z")]), [v1, v2])
        XCTAssertTrue(try tables(q).contains("a"))
        XCTAssertTrue(try tables(q).contains("b"))
        let m = try meta(q)
        XCTAssertEqual(m["contract_version"] as String?, v2)
        XCTAssertEqual(m["schema_version"] as String?, v2)
        XCTAssertEqual(m["min_reader_version"] as String?, v2)
        XCTAssertEqual(m["app_version"] as String?, "9.9")
        XCTAssertEqual(m["updated_at"] as String?, now)
        XCTAssertEqual(try run(q, [step(v1, "CREATE TABLE a (x)"), step(v2, "CREATE TABLE b (x)")]), [])
    }

    func testSkipsStepsAtOrBelowContractVersionAndNeverLowersAStamp() throws {
        let q = try ledger(v1)
        try q.write { try $0.execute(sql: "UPDATE db_metadata SET min_reader_version = ?", arguments: [self.v2]) }
        XCTAssertEqual(try run(q, [step(v1, "CREATE TABLE a (x)"), step(v2, "CREATE TABLE b (x)", minReader: v1)]), [v2])
        XCTAssertFalse(try tables(q).contains("a"))
        XCTAssertEqual(try meta(q)["min_reader_version"] as String?, v2)
    }

    func testAFailingStepRollsBackNamesItsVersionAndKeepsTheLastCompletedStep() throws {
        let q = try ledger()
        XCTAssertThrowsError(try run(q, [step(v1, "CREATE TABLE a (x)"),
                                         step(v2, "CREATE TABLE b (x); INSERT INTO nowhere VALUES (1)"),
                                         step("2027-03-01T00:00:00Z", "CREATE TABLE c (x)")])) { e in
            let err = e as? ContractStepError
            XCTAssertEqual(err?.version, self.v2)
            XCTAssertTrue(err?.detail.contains("no such table: nowhere") ?? false, "\(e)")
        }
        XCTAssertTrue(try tables(q).contains("a"))
        XCTAssertFalse(try tables(q).contains("b"))
        XCTAssertFalse(try tables(q).contains("c"))
        XCTAssertEqual(try meta(q)["contract_version"] as String?, v1)
    }

    func testSwallowsNoErrorNotEvenAnAlreadyAppliedOne() throws {
        let q = try ledger()
        XCTAssertThrowsError(try run(q, [step(v1, "ALTER TABLE parent ADD COLUMN id TEXT")])) { e in
            XCTAssertTrue("\(e)".contains("duplicate column name"), "\(e)")
        }
        XCTAssertNil(try meta(q)["contract_version"] as String?)
    }

    func testForeignKeysGoOffBeforeBeginSoADeclaredRebuildKeepsTheChildren() throws {
        let rebuild = """
            CREATE TABLE parent_new (id TEXT PRIMARY KEY, extra TEXT);
            INSERT INTO parent_new (id) SELECT id FROM parent;
            DROP TABLE parent;
            ALTER TABLE parent_new RENAME TO parent;
            """
        let q = try ledger()
        try run(q, [step(v1, rebuild, fkOff: true, legacy: true)])
        XCTAssertEqual(try q.read { try String.fetchAll($0, sql: "SELECT id FROM child") }, ["c1"])
        let q2 = try ledger()
        try run(q2, [step(v1, rebuild, legacy: true)])
        XCTAssertEqual(try q2.read { try String.fetchAll($0, sql: "SELECT id FROM child") }, [])
    }

    func testFailsAStepThatBreaksAForeignKeyCountingOnlyNewBreakage() throws {
        let q = try ledger()
        try q.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF; INSERT INTO child VALUES ('old-orphan', 'gone'); PRAGMA foreign_keys = ON;")
        }
        XCTAssertEqual(try run(q, [step(v1, "CREATE TABLE a (x)", fkOff: true)]), [v1])
        XCTAssertThrowsError(try run(q, [step(v2, "INSERT INTO child VALUES ('new-orphan', 'missing')", fkOff: true)])) { e in
            XCTAssertTrue("\(e)".contains("broke 1 foreign key reference"), "\(e)")
        }
        XCTAssertEqual(try q.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM child WHERE id = 'new-orphan'") }, 0)
    }

    func testPutsBothPragmasBackToTheirPriorValues() throws {
        for prior in [0, 1] {
            let q = try ledger()
            try q.writeWithoutTransaction { try $0.execute(sql: "PRAGMA foreign_keys = \(prior); PRAGMA legacy_alter_table = \(prior);") }
            try run(q, [step(v1, "CREATE TABLE a (x)", fkOff: true, legacy: true)])
            XCTAssertEqual([try pragma(q, "foreign_keys"), try pragma(q, "legacy_alter_table")], [prior, prior], "after success, prior \(prior)")
            _ = try? run(q, [step(v2, "SELECT * FROM nowhere", fkOff: true, legacy: true)])
            XCTAssertEqual([try pragma(q, "foreign_keys"), try pragma(q, "legacy_alter_table")], [prior, prior], "after failure, prior \(prior)")
        }
    }

    func testAStepThatNeedsForeignKeysOffRefusesToRunInsideAnOpenTransaction() throws {
        let q = try ledger()
        try q.writeWithoutTransaction { db in
            try db.execute(sql: "BEGIN")
            XCTAssertThrowsError(try ContractRunner.run(db, steps: [self.step(self.v1, "CREATE TABLE a (x)", fkOff: true)],
                                                        now: self.now, instanceId: "i", appVersion: "9", paired: [:])) { e in
                XCTAssertTrue("\(e)".contains("transaction was already open"), "\(e)")
            }
            try db.execute(sql: "ROLLBACK")
        }
    }

    func testAPairedStepRunsItsRegisteredHalfWithTheInjectedNowAndInstanceId() throws {
        let q = try ledger()
        var seen: [String] = []
        let impl: ContractPairedStep = { db, now, instanceId in
            seen = [now, instanceId]
            try db.execute(sql: "CREATE TABLE a (x)")
        }
        try run(q, [step(v1, "", paired: true)], paired: [v1: impl])
        XCTAssertEqual(seen, [now, "i"])
        XCTAssertTrue(try tables(q).contains("a"))
        XCTAssertThrowsError(try run(q, [step(v2, "", paired: true)]))
    }

    func testALedgerFromBeforeTheContractHasEveryStepDue() throws {
        let q = try DatabaseQueue()
        try q.write { try $0.execute(sql: "CREATE TABLE db_metadata (id INTEGER PRIMARY KEY, schema_version TEXT NOT NULL); INSERT INTO db_metadata VALUES (1, '2026-10-19T00:00:00Z');") }
        XCTAssertThrowsError(try run(q, [step(v1, "CREATE TABLE a (x)")]))
        XCTAssertFalse(try tables(q).contains("a"))
        try run(q, [step(v1, "ALTER TABLE db_metadata ADD COLUMN contract_version TEXT; ALTER TABLE db_metadata ADD COLUMN min_reader_version TEXT; ALTER TABLE db_metadata ADD COLUMN app_version TEXT; ALTER TABLE db_metadata ADD COLUMN updated_at TEXT;")])
        let m = try meta(q)
        XCTAssertEqual(m["contract_version"] as String?, v1)
        XCTAssertEqual(m["schema_version"] as String?, v1)
        XCTAssertEqual(m["min_reader_version"] as String?, v1)
    }
}
