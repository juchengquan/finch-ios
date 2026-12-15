import XCTest
import GRDB
@testable import FinchCore

/// Stamping (plans/2026-12-15-contract-and-versions-design.md §3.1-§3.2): versions
/// only ever go up. No frozen GRDB step stamps a version; `runAll` stamps
/// `MAX(…, Schema.frozenVersion)` once, after the whole list, so a half-migrated
/// file never claims it. An export copies the versions from the database (S6).
final class StampingTests: XCTestCase {
    private static let newer = "2027-02-01T00:00:00Z"
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stamping-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func metadata(_ q: DatabaseQueue) throws -> Row? {
        try q.read { try Row.fetchOne($0, sql: "SELECT * FROM db_metadata WHERE id = 1") }
    }

    /// A ledger as the web leaves one: no `grdb_migrations`, so every frozen step
    /// runs when iOS opens it.
    private func webMade(_ q: DatabaseQueue) throws {
        try q.write { try $0.execute(sql: "DROP TABLE grdb_migrations") }
    }

    // MARK: - No frozen step stamps (§3.2 item 1)

    func test_theFrozenList_writesNoVersion_onAFreshFile() throws {
        let q = try DatabaseQueue()
        try Migrations.makeMigrator().migrate(q)
        XCTAssertEqual(try q.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM db_metadata") }, 0,
                       "no frozen step inserts or stamps the metadata row")
    }

    func test_theFrozenList_writesNoVersion_onAnExistingFile() throws {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { try $0.execute(sql: "UPDATE db_metadata SET schema_version = '2026-07-01T00:00:00Z'") }
        try webMade(q)
        try Migrations.makeMigrator().migrate(q)
        XCTAssertEqual(try metadata(q)?["schema_version"], "2026-07-01T00:00:00Z",
                       "every frozen step ran, and none of them stamped")
        // runAll's one stamp, after the list.
        try Migrations.runAll(on: q)
        XCTAssertEqual(try metadata(q)?["schema_version"], Schema.frozenVersion)
    }

    func test_runAll_raisesAFileBelowFrozenVersion() throws {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { try $0.execute(sql: "UPDATE db_metadata SET schema_version = '2026-08-12T01:00:00Z'") }
        try webMade(q)
        try Migrations.runAll(on: q)
        XCTAssertEqual(try metadata(q)?["schema_version"], Schema.frozenVersion)
    }

    /// The column has TEXT affinity, so the only value that stays non-text is a blob.
    /// Reading one can't trap the launch, and the stamp is SQLite's MAX, which sorts
    /// a blob above any text: it stays.
    func test_runAll_aVersionThatIsABlob_isLeftAsSQLiteOrdersIt() throws {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { try $0.execute(sql: "UPDATE db_metadata SET schema_version = X'FF00'") }
        try Migrations.runAll(on: q)
        let stored = try q.read { try String.fetchOne($0, sql: "SELECT typeof(schema_version) FROM db_metadata") }
        XCTAssertEqual(stored, "blob")
    }

    /// A text version that doesn't sort as a date is left as SQLite's MAX leaves it
    /// (`MAX('7', '2026-…')` is '7', design §12.4); the probe calls it malformed.
    func test_runAll_aTextVersionThatSortsHigh_isNotLowered() throws {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { try $0.execute(sql: "UPDATE db_metadata SET schema_version = '7'") }
        try webMade(q)
        try Migrations.runAll(on: q)
        XCTAssertEqual(try metadata(q)?["schema_version"], "7")
    }

    func test_runAll_insertsAMissingRow_atFrozenVersion() throws {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { try $0.execute(sql: "DELETE FROM db_metadata") }
        try webMade(q)
        try Migrations.runAll(on: q)
        let row = try XCTUnwrap(try metadata(q))
        XCTAssertEqual(row["schema_version"], Schema.frozenVersion)
        XCTAssertEqual(row["app_name"], "finch")
    }

    // MARK: - Never lower (S3)

    func test_runAll_neverLowersAFileANewerFinchStamped() throws {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { db in
            try db.execute(sql: "ALTER TABLE db_metadata ADD COLUMN contract_version TEXT")
            try db.execute(sql: "ALTER TABLE db_metadata ADD COLUMN min_reader_version TEXT")
            try db.execute(sql: """
                UPDATE db_metadata SET schema_version = ?, contract_version = ?, min_reader_version = ?,
                       app_version = 'old', updated_at = 'old'
                """, arguments: [Self.newer, Self.newer, Schema.frozenVersion])
        }
        try webMade(q)   // so every frozen step runs over it
        try Migrations.runAll(on: q)
        let row = try XCTUnwrap(try metadata(q))
        XCTAssertEqual(row["schema_version"], Self.newer)
        XCTAssertEqual(row["contract_version"], Self.newer)
        XCTAssertEqual(row["min_reader_version"], Schema.frozenVersion)
        // It still records which app last upgraded the file.
        XCTAssertNotEqual(row["app_version"], "old")
        XCTAssertNotEqual(row["updated_at"], "old")
    }

    /// A launch with nothing to migrate writes nothing, as before: the stamp runs
    /// only when the list did, or when it would raise the version.
    func test_runAll_withNothingToDo_leavesTheFileByteForByte() throws {
        let file = dir.appendingPathComponent("live.sqlite3")
        do {
            let q = try DatabaseQueue(path: file.path)
            try Migrations.runAll(on: q)
            try q.close()
        }
        // An updated_at a stamp would change: SQLite skips a write whose bytes are
        // the same, so without this two launches in one second would hide one.
        do {
            let q = try DatabaseQueue(path: file.path)
            try q.write { try $0.execute(sql: "UPDATE db_metadata SET updated_at = 'before'") }
            try q.close()
        }
        let before = try Data(contentsOf: file)
        do {
            let q = try DatabaseQueue(path: file.path)
            try Migrations.runAll(on: q)
            try q.close()
        }
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    // MARK: - Exports copy the versions from the database (S6, S7)

    /// Open a file stamped above this build with an admitting floor, write, export:
    /// all three columns and the manifest are unchanged.
    func test_aFileAboveThisBuild_openedWrittenAndExported_isNotLowered() throws {
        let file = dir.appendingPathComponent("live.sqlite3")
        let q = try DatabaseQueue(path: file.path)
        try Migrations.runAll(on: q)
        try q.write { db in
            try db.execute(sql: "ALTER TABLE db_metadata ADD COLUMN contract_version TEXT")
            try db.execute(sql: "ALTER TABLE db_metadata ADD COLUMN min_reader_version TEXT")
            try db.execute(sql: "UPDATE db_metadata SET schema_version = ?, contract_version = ?, min_reader_version = ?",
                           arguments: [Self.newer, Self.newer, Schema.frozenVersion])
        }
        try webMade(q)
        try Migrations.runAll(on: q)   // the open
        try q.write { try $0.execute(sql: "UPDATE app_state SET value = value WHERE key = 'none'") }   // a write

        let clone = dir.appendingPathComponent("clone.sqlite3")
        try q.writeWithoutTransaction { try $0.execute(sql: "VACUUM INTO ?", arguments: [clone.path]) }
        let live = try XCTUnwrap(try metadata(q))
        XCTAssertEqual([live["schema_version"], live["contract_version"], live["min_reader_version"]] as [String?],
                       [Self.newer, Self.newer, Schema.frozenVersion])

        let versions = try DatabaseQueue(path: clone.path).read { try Pack.ExportVersions.read($0) }
        XCTAssertEqual(versions, Pack.ExportVersions(schemaVersion: Self.newer, minReaderVersion: Schema.frozenVersion,
                                                    packFormatVersion: "1"))
        let built = try Pack.build(.init(dbBytes: try Data(contentsOf: clone), meta: .init(
            appVersion: FinchCore.version, versions: versions, exportedAt: "2026-12-15T00:00:00Z",
            exportedFrom: .init(device: "ios"), rowCounts: [:])))
        let manifest = try Pack.parse(built.bytes).manifest
        XCTAssertEqual(manifest.schemaVersion, Self.newer)
        XCTAssertEqual(manifest.minReaderVersion, Schema.frozenVersion)
        XCTAssertEqual(manifest.packFormatVersion, "1")
    }

    func test_exportVersions_aFileFromBeforeTheContract() throws {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        XCTAssertEqual(try q.read { try Pack.ExportVersions.read($0) },
                       Pack.ExportVersions(schemaVersion: Schema.frozenVersion, minReaderVersion: nil, packFormatVersion: "1"))
        // The file's own version, not the app's.
        try q.write { try $0.execute(sql: "UPDATE db_metadata SET schema_version = '2026-08-12T01:00:00Z'") }
        XCTAssertEqual(try q.read { try Pack.ExportVersions.read($0) }.schemaVersion, "2026-08-12T01:00:00Z")
    }

    /// A lowered file (an older build put the mirror back): the manifest carries the
    /// contract version, the step the file has really reached.
    func test_exportVersions_aLoweredFile_carriesItsContractVersion() throws {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { db in
            try db.execute(sql: "ALTER TABLE db_metadata ADD COLUMN contract_version TEXT")
            try db.execute(sql: "ALTER TABLE db_metadata ADD COLUMN min_reader_version TEXT")
            try db.execute(sql: "UPDATE db_metadata SET schema_version = ?, contract_version = ?, min_reader_version = ?",
                           arguments: [Schema.frozenVersion, Self.newer, Schema.frozenVersion])
        }
        XCTAssertEqual(try q.read { try Pack.ExportVersions.read($0) },
                       Pack.ExportVersions(schemaVersion: Self.newer, minReaderVersion: Schema.frozenVersion,
                                           packFormatVersion: "1"))
    }

    func test_exportVersions_aFloorAboveFrozenVersion_isFormat2() throws {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { db in
            try db.execute(sql: "ALTER TABLE db_metadata ADD COLUMN contract_version TEXT")
            try db.execute(sql: "ALTER TABLE db_metadata ADD COLUMN min_reader_version TEXT")
            try db.execute(sql: "UPDATE db_metadata SET schema_version = ?, contract_version = ?, min_reader_version = ?",
                           arguments: [Self.newer, Self.newer, Self.newer])
        }
        XCTAssertEqual(try q.read { try Pack.ExportVersions.read($0) },
                       Pack.ExportVersions(schemaVersion: Self.newer, minReaderVersion: Self.newer, packFormatVersion: "2"))
    }
}
