import XCTest
import GRDB
import FinchCore
@testable import FinchApp

/// Backup checksum verification on import (#1018): a new 18-table digest verifies
/// (and is cleared after import), an old 15-table pack still verifies, and a
/// tampered file is refused.
final class ImportChecksumTests: XCTestCase {

    /// A valid current-schema ledger file, with `db_metadata.checksum` set through
    /// `checksum` before the bytes are snapshotted.
    private func ledgerBytes(checksum: (Database) throws -> String?) throws -> Data {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("checksum-ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let work = dir.appendingPathComponent("work.sqlite3")
        let out = dir.appendingPathComponent("out.sqlite3")
        let q = try DatabaseQueue(path: work.path)
        try Migrations.runAll(on: q)
        try q.write { db in
            try db.execute(sql: "INSERT INTO ledgers (id,name,base_currency,is_default,created_at,updated_at) VALUES ('l1','L','USD',1,datetime('now'),datetime('now'))")
            try db.execute(sql: "INSERT INTO categories (id,ledger_id,parent_id,name,kind,sort_order,created_at,updated_at) VALUES ('c1','l1',NULL,'Food','expense',0,datetime('now'),datetime('now'))")
            if let value = try checksum(db) {
                try db.execute(sql: "UPDATE db_metadata SET checksum = ? WHERE id = 1", arguments: [value])
            }
        }
        try q.writeWithoutTransaction { db in
            try db.execute(sql: "VACUUM INTO ?", arguments: [out.path])
        }
        try q.close()
        return try Data(contentsOf: out)
    }

    private func pack(_ dbBytes: Data) throws -> Data {
        try Pack.build(.init(
            dbBytes: dbBytes,
            meta: .init(appVersion: FinchCore.version, schemaVersion: Schema.version,
                        exportedAt: "2026-12-21T00:00:00Z", exportedFrom: .init(device: "ios"),
                        rowCounts: [:]))).bytes
    }

    func test_anOld15TableChecksumStillVerifies_andIsClearedAfterImport() throws {
        let bytes = try ledgerBytes { db in try Checksum.compute(db, tables: Checksum.legacyTables) }
        let staged = try FinchStore.stage(try pack(bytes))
        let q = try DatabaseQueue(path: staged.dbPath.path)
        defer { try? q.close() }
        try q.read { db in
            XCTAssertNil(try Checksum.stored(in: db), "import clears the checksum that vouched for the exported bytes")
        }
    }

    func test_aNew18TableChecksumVerifies() throws {
        let bytes = try ledgerBytes { db in try Checksum.compute(db) }
        XCTAssertNoThrow(try FinchStore.stage(try pack(bytes)))
    }

    func test_aTamperedFileWithAMismatchedChecksumIsRefused() throws {
        let bytes = try ledgerBytes { db in try Checksum.compute(db) }
        // Change a canonical row after the checksum was stamped: the digest no longer matches.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("checksum-tamper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("tampered.sqlite3")
        try bytes.write(to: file)
        let q = try DatabaseQueue(path: file.path)
        try q.write { db in
            try db.execute(sql: "UPDATE categories SET name = 'Tampered' WHERE id = 'c1'")
        }
        try q.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
        try q.close()
        let tampered = try Data(contentsOf: file)
        XCTAssertThrowsError(try FinchStore.stage(try pack(tampered))) { error in
            XCTAssertEqual(error as? PackError, .checksumMismatch)
        }
    }
}
