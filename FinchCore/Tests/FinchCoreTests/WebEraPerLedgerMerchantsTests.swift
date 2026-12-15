import XCTest
import GRDB
@testable import FinchCore

/// The round-9 bug of the version-checks design
/// (plans/2026-12-15-contract-and-versions-design.md §3.2): a web ledger made
/// before 2026-07-20 still has the per-ledger `counterparties` table. Imported on
/// iOS it has no `grdb_migrations`, so every frozen step runs: the baseline's
/// today-DDL gives `entries` the two pending_kind triggers before their column
/// exists, and `2026-07-23-counterparties-global`'s RENAME, under
/// `legacy_alter_table` OFF, re-parses them and fails with
/// "no such column: NEW.pending_kind".
///
/// The fixture comes from that era's own web code
/// (frontend/scripts/make-era-fixture.ts). The web runs the same file through its
/// own engine in `era-per-ledger-merchants.test.ts`.
final class WebEraPerLedgerMerchantsTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("web-era-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// A scratch copy of the era file: the committed one is never opened in place.
    private func eraCopy() throws -> URL {
        // SwiftPM bundles `Eras` as a resource of this target; the iOS Xcode target
        // (project.yml) as a folder reference in its own bundle.
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: Self.self)
        #endif
        let src = try XCTUnwrap(bundle.url(
            forResource: "web-2026-06-14-per-ledger-merchants", withExtension: "sqlite3", subdirectory: "Eras"))
        let dst = dir.appendingPathComponent("era.sqlite3")
        try FileManager.default.copyItem(at: src, to: dst)
        return dst
    }

    private static let counted = ["ledgers", "accounts", "categories", "entries", "postings", "counterparties"]

    private func counts(_ q: DatabaseQueue) throws -> [String: Int] {
        try q.read { db in
            try Dictionary(uniqueKeysWithValues: Self.counted.map {
                ($0, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0)") ?? -1)
            })
        }
    }

    private func shape(_ q: DatabaseQueue) throws -> [String] {
        try q.read { db in
            try String.fetchAll(db, sql: """
                SELECT type || ' ' || name FROM sqlite_master
                 WHERE name NOT LIKE 'sqlite_%' ORDER BY 1
                """)
        }
    }

    /// A connection whose `legacy_alter_table` starts as `legacy`. Apple's SQLite
    /// defaults it ON, which hides the bug; an SQLite whose default is OFF (the
    /// web pins OFF, `driver.ts`) shows it. The step mustn't depend on either.
    private func queue(_ url: URL, legacy: Bool) throws -> DatabaseQueue {
        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA legacy_alter_table = \(legacy ? "ON" : "OFF")")
        }
        return try DatabaseQueue(path: url.path, configuration: config)
    }

    private func assertUpgrades(legacy: Bool, file: StaticString = #filePath, line: UInt = #line) throws {
        let url = try eraCopy()
        let before = try { () throws -> [String: Int] in
            let q = try DatabaseQueue(path: url.path)
            defer { try? q.close() }
            return try counts(q)
        }()

        let q = try queue(url, legacy: legacy)
        try Migrations.runAll(on: q)

        let fresh = try DatabaseQueue()
        try Migrations.runAll(on: fresh)

        XCTAssertEqual(try counts(q), before, "every row is kept", file: file, line: line)
        try q.read { db in
            let cols = try Row.fetchAll(db, sql: "PRAGMA table_info(counterparties)").map { $0["name"] as String }
            XCTAssertFalse(cols.contains("ledger_id"), "the merchant list is global", file: file, line: line)
            // Both ledgers' "7-Eleven" survive as their own rows in the one list.
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM counterparties WHERE name = '7-eleven'"), 2,
                           file: file, line: line)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT schema_version FROM db_metadata"), Schema.version,
                           file: file, line: line)
            XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count, 0, file: file, line: line)
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA integrity_check"), "ok", file: file, line: line)
        }
        XCTAssertEqual(try shape(q), try shape(fresh), "the shape of a fresh ledger", file: file, line: line)
        XCTAssertEqual(try Audit.run(on: q), [], file: file, line: line)
    }

    func test_eraFile_upgrades_whenTheConnectionStartsWithLegacyAlterTableOff() throws {
        try assertUpgrades(legacy: false)
    }

    func test_eraFile_upgrades_whenTheConnectionStartsWithLegacyAlterTableOn() throws {
        try assertUpgrades(legacy: true)
    }

    /// §5.4's rule: the step reads the prior value and restores it, unlike
    /// `widenEntryKind`, which forces it OFF afterwards.
    func test_counterpartiesGlobal_restoresThePriorLegacyAlterTable() throws {
        for legacy in [false, true] {
            let url = try eraCopy()
            let q = try queue(url, legacy: legacy)
            try Migrations.makeMigrator().migrate(q, upTo: "2026-07-23-counterparties-global")
            try q.read { db in
                let cols = try Row.fetchAll(db, sql: "PRAGMA table_info(counterparties)").map { $0["name"] as String }
                XCTAssertFalse(cols.contains("ledger_id"), "legacy \(legacy): the rebuild ran")
                XCTAssertEqual(try Bool.fetchOne(db, sql: "PRAGMA legacy_alter_table"), legacy,
                               "legacy \(legacy): put back as it was found")
            }
            try q.close()
            try FileManager.default.removeItem(at: url)
            for sfx in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + sfx) }
        }
    }
}
