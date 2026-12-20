import XCTest
import GRDB
@testable import FinchCore

/// Contract step B, the baseline upgrade (plans/2026-12-15-contract-and-versions-design.md §6),
/// on iOS: its own fixture (byte-equal to the web's `fixture/after.dump`), its guards, the
/// pragmas it needs, and every era of the corpus through the whole open path, as the live file
/// and as an imported pack (§6.7). The web's `baseline-upgrade.test.ts` runs the same cases.
final class BaselineUpgradeTests: XCTestCase {
    private let b = Schema.baselineVersion!
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("baseline-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private var fixtureDir: URL {
        ContractFixtures.contract.appendingPathComponent("steps/\(b.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: ":", with: ""))/fixture")
    }

    /// The step's before.sql in memory, with the contract's connection pragmas.
    private func before() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        let sql = try String(contentsOf: fixtureDir.appendingPathComponent("before.sql"), encoding: .utf8)
        try q.writeWithoutTransaction { db in
            try db.execute(sql: sql)
            try ContractShape.applyPragmas(db)
        }
        return q
    }

    @discardableResult
    private func runB(_ q: DatabaseQueue, steps: [ContractStep] = ContractSteps.all) throws -> [String] {
        try ContractRunner.run(on: q, steps: steps, now: ContractShape.harnessNow,
                               instanceId: ContractShape.harnessInstanceId, appVersion: "test", upTo: b)
    }

    /// B with one of its declared pragmas the wrong way round.
    private func bWith(foreignKeysOff: Bool? = nil, legacyAlterTable: Bool? = nil) -> [ContractStep] {
        let s = ContractSteps.all.first { $0.version == b }!
        return [ContractStep(version: s.version, minReaderVersion: s.minReaderVersion,
                             foreignKeysOff: foreignKeysOff ?? s.foreignKeysOff,
                             legacyAlterTable: legacyAlterTable ?? s.legacyAlterTable,
                             summary: s.summary, changesCounts: s.changesCounts, body: s.body)]
    }

    private func dump(_ q: DatabaseQueue) throws -> String { try q.read { try ContractDump.dump($0) } }

    // MARK: - Its own fixture

    func test_onItsFixture_givesTheWebsAfterDump_byteForByte() throws {
        let q = try before()
        try runB(q)
        let want = try String(contentsOf: fixtureDir.appendingPathComponent("after.dump"), encoding: .utf8)
        XCTAssertTrue(try dump(q) == want, "B on fixture/before.sql must give fixture/after.dump (the web writes it)")
    }

    func test_keepsEveryRowAndLink_andWidensTheChecks() throws {
        let q = try before()
        let counts = try q.read { try ContractShape.counts($0) }
        XCTAssertEqual(try runB(q), [b])
        try q.read { db in
            var after = try ContractShape.counts(db)
            XCTAssertEqual(after["entries_fts"], after["entries"])
            var want = counts
            after["entries_fts"] = 0; want["entries_fts"] = 0
            XCTAssertEqual(after, want)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT refunded_entry_id FROM entries WHERE id = 'e2'"), "e1")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT parent_id FROM categories WHERE id = 'groceries'"), "food")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT pending_kind FROM entries WHERE id = 'e4'"), "due")
            let entriesSQL = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = 'entries'") ?? ""
            XCTAssertTrue(Step20261216T000000Z.checkList(entriesSQL, column: "kind").contains("interledger"))
            XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count, 0)
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA integrity_check"), "ok")
            XCTAssertEqual(ContractShape.check(try ContractShape.fingerprint(db), against: try ContractShape.shapeAt(b)).differences, [])
        }
    }

    func test_aSecondRunDoesNothing() throws {
        let q = try before()
        try runB(q)
        let d = try dump(q)
        XCTAssertEqual(try runB(q), [])
        XCTAssertEqual(try dump(q), d)
    }

    // MARK: - The guards: each refusal rolls back and leaves the ledger as it was

    private func assertRefused(_ prepare: (Database) throws -> Void, _ message: String,
                               steps: [ContractStep] = ContractSteps.all,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let q = try before()
        try q.writeWithoutTransaction { try prepare($0) }
        let d = try dump(q)
        XCTAssertThrowsError(try runB(q, steps: steps), file: file, line: line) { error in
            let e = error as? ContractStepError
            XCTAssertEqual(e?.version, self.b, file: file, line: line)
            XCTAssertTrue((e?.detail ?? "\(error)").contains(message), "\(error)", file: file, line: line)
        }
        XCTAssertEqual(try dump(q), d, "rolled back", file: file, line: line)
    }

    func test_refusesAnUnknownColumnInEntries() throws {
        try assertRefused({ try $0.execute(sql: "ALTER TABLE entries ADD COLUMN mystery TEXT DEFAULT 'kept'") },
                          "unknown column entries.mystery")
    }

    func test_refusesAnUnknownColumnInCategories() throws {
        try assertRefused({ try $0.execute(sql: "ALTER TABLE categories ADD COLUMN mystery TEXT") },
                          "unknown column categories.mystery")
    }

    func test_refusesAnUnknownTable() throws {
        try assertRefused({ try $0.execute(sql: "CREATE TABLE mystery (x)") }, "unknown table mystery")
    }

    func test_foreignKeysLeftOn_onALedgerNothingProtects_theCountCheckRefuses() throws {
        try assertRefused({ db in
            try db.execute(sql: "DELETE FROM scheduled_splits")
            try db.execute(sql: "DROP TRIGGER tr_post_sealed_delete")
        }, "count postings went from 10 to 0", steps: bWith(foreignKeysOff: false))
    }

    func test_legacyAlterLeftOff_theRenameFails() throws {
        try assertRefused({ _ in }, "no such table: main.entries", steps: bWith(legacyAlterTable: false))
    }

    /// §4.4: the new-ledger DDL never runs on an existing ledger, so an object a contract
    /// ledger lacks isn't quietly made on open; only a contract step changes a ledger.
    func test_runAll_neverAppliesTheNewLedgerDDL_toAnExistingLedger() throws {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { try $0.execute(sql: "DROP INDEX idx_cat_parent") }
        try Migrations.runAll(on: q)
        XCTAssertNil(try q.read { try String.fetchOne($0, sql: "SELECT name FROM sqlite_master WHERE name = 'idx_cat_parent'") })
    }

    // MARK: - Every era through the whole open path (§6.7)

    private func assertAtTheBaseline(_ q: DatabaseQueue, era: String, file: StaticString = #filePath, line: UInt = #line) throws {
        try q.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA integrity_check"), "ok", file: file, line: line)
            XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count, 0, file: file, line: line)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT contract_version FROM db_metadata"), Schema.version,
                           file: file, line: line)
            XCTAssertEqual(ContractShape.check(try ContractShape.fingerprint(db), against: try ContractShape.shapeAt(Schema.version)).differences,
                           [], file: file, line: line)
            // Option B: an older iOS build installed over this one finds nothing to run.
            XCTAssertTrue(try Migrations.makeMigrator().hasCompletedMigrations(db), file: file, line: line)
        }
        // No count changed from iOS's post-frozen state (the full-text index aside), and the
        // rows are exactly what the per-step harness committed for it.
        let rFile = ContractFixtures.eras.appendingPathComponent("\(era).ios-post-frozen.sqlite3")
        var want = try DatabaseQueue(path: rFile.path, configuration: { var c = Configuration(); c.readonly = true; return c }())
            .read { try ContractShape.counts($0) }
        var got = try q.read { try ContractShape.counts($0) }
        want["entries_fts"] = 0; got["entries_fts"] = 0
        XCTAssertEqual(got, want, file: file, line: line)
        // The open path starts the ledger on a timeline of its own (§7.1); the harness's
        // dump has its fixed id there.
        let id = try q.read { try String.fetchOne($0, sql: "SELECT instance_id FROM db_metadata") }
        XCTAssertNotNil(id.flatMap(UUID.init(uuidString:)), "\(era): a new timeline", file: file, line: line)
        XCTAssertNotEqual(id, ContractShape.harnessInstanceId, file: file, line: line)
        try q.write { try $0.execute(sql: "UPDATE db_metadata SET instance_id = ?", arguments: [ContractShape.harnessInstanceId]) }
        let committed = try String(contentsOf: ContractFixtures.eras.appendingPathComponent("\(era).ios-post-frozen.after.dump"),
                                   encoding: .utf8)
        XCTAssertTrue(try dump(q) == committed, "\(era): the open path's result differs from its after.dump",
                      file: file, line: line)
    }

    func test_everyEra_asTheLiveLedger_reachesTheBaseline() throws {
        for era in try ContractEras.eraNames(in: ContractFixtures.eras) {
            let file = dir.appendingPathComponent("\(era).live.sqlite3")
            try FileManager.default.copyItem(at: ContractFixtures.eras.appendingPathComponent("\(era).sqlite3"), to: file)
            XCTAssertEqual(VersionProbe.admit(try VersionProbe.probe(at: file, purpose: .live)), .admit, era)
            let q = try DatabaseQueue(path: file.path)
            try Migrations.runAll(on: q)
            try assertAtTheBaseline(q, era: era)
            try q.close()
        }
    }

    func test_everyEra_importedAsAPack_reachesTheBaseline() throws {
        for era in try ContractEras.eraNames(in: ContractFixtures.eras) {
            let bytes = try Data(contentsOf: ContractFixtures.eras.appendingPathComponent("\(era).sqlite3"))
            let built = try Pack.build(.init(dbBytes: bytes, meta: .init(
                appVersion: "web", schemaVersion: Schema.frozenVersion, exportedAt: "2026-10-19T00:00:00Z",
                exportedFrom: .init(device: "web"), rowCounts: [:])))
            let parsed = try Pack.parse(built.bytes)
            let extracted = try Pack.extract(parsed, to: dir.appendingPathComponent("\(era)-import"))
            XCTAssertEqual(VersionProbe.admit(try VersionProbe.probe(at: extracted.dbPath, purpose: .import),
                                              manifest: parsed.manifest), .admit, era)
            let q = try DatabaseQueue(path: extracted.dbPath.path)
            try Migrations.runAll(on: q)
            try assertAtTheBaseline(q, era: era)
            try q.close()
        }
    }
}
