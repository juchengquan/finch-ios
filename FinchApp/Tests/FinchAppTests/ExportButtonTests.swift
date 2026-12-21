import XCTest
import CryptoKit
import GRDB
@testable import FinchApp
import FinchCore

/// Task 11 — export produces a valid, parseable pack stamped `device = "ios"`.
final class ExportButtonTests: XCTestCase {
    @MainActor
    func test_buildPackProducesValidBytes() async throws {
        let packURL = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "sample", withExtension: "finch", subdirectory: "Fixtures/roundtrip"))
        let store = FinchStore()
        try await store.loadPack(from: try Data(contentsOf: packURL), confirmOverwrite: true)

        let exportedData = try await store.buildPack()
        let parsed = try Pack.parse(exportedData)
        // Every ledger this build opens is at least at the baseline upgrade: format "2",
        // which a finch from before the version checks refuses (contract design §1.6).
        XCTAssertEqual(parsed.manifest.packFormatVersion, "2")
        XCTAssertEqual(parsed.manifest.exportedFrom?.device, "ios")
    }

    /// Regression: a `.finch` export must bundle stored receipts so the pack is
    /// self-contained (was `attachmentFiles: []` — receipts were dropped).
    @MainActor
    func test_buildPackIncludesAttachments() async throws {
        let packURL = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "sample", withExtension: "finch", subdirectory: "Fixtures/roundtrip"))
        let store = FinchStore()
        try await store.loadPack(from: try Data(contentsOf: packURL), confirmOverwrite: true)

        // Attach a receipt to the first transaction (mirrors the in-app flow).
        let entryId = try XCTUnwrap(store.txns.first?.id, "fixture has no transactions to attach to")
        let bytes = Data("receipt-bytes".utf8)
        let rel = "attachments/\(entryId)/att-export-test.jpg"
        let abs = store.attachmentsRoot.deletingLastPathComponent().appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: abs.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: abs)
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        try store.apply(.setEntryAttachment, Args([
            "entryId": .string(entryId), "kind": .string("image"), "relPath": .string(rel),
            "mimeType": .string("image/jpeg"), "byteSize": .double(Double(bytes.count)), "sha256": .string(sha)]))

        let parsed = try Pack.parse(try await store.buildPack())
        XCTAssertEqual(parsed.manifest.attachments.count, 1, "export must bundle the receipt")
        XCTAssertEqual(parsed.manifest.attachments.items.first?.relPath, rel)
        XCTAssertEqual(parsed.manifest.attachments.items.first?.sha256, sha)

        try? FileManager.default.removeItem(at: abs)   // tidy the shared attachments dir
    }

    /// #1018: a new export stamps the 18-table checksum and includes the three
    /// newly covered tables in `db.row_counts`; the digest matches the database.
    @MainActor
    func test_buildPackStampsThe18TableChecksum() async throws {
        let packURL = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "sample", withExtension: "finch", subdirectory: "Fixtures/roundtrip"))
        let store = FinchStore()
        try await store.loadPack(from: try Data(contentsOf: packURL), confirmOverwrite: true)

        let parsed = try Pack.parse(try await store.buildPack())
        XCTAssertEqual(parsed.manifest.db.rowCounts.count, 18)
        for table in ["holdings", "rules", "budget_groups"] {
            XCTAssertNotNil(parsed.manifest.db.rowCounts[table], "row_counts missing \(table)")
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("export-checksum-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let extracted = try Pack.extract(parsed, to: dir)
        let q = try DatabaseQueue(path: extracted.dbPath.path)
        defer { try? q.close() }
        try await q.read { db in
            let stored = try Checksum.stored(in: db)
            XCTAssertNotNil(stored, "a new export must stamp db_metadata.checksum")
            XCTAssertEqual(stored, try Checksum.compute(db))
            XCTAssertNotEqual(stored, try Checksum.compute(db, tables: Checksum.legacyTables))
            XCTAssertTrue(try Checksum.verifyStored(db))
        }
    }

    /// S6 of the version-checks design (§3.1): the manifest copies the versions from
    /// the exported database, never this app's constants. A file a newer finch
    /// stamped, with a floor this build admits, exports as that file.
    func test_packCloneCopiesTheDatabasesVersions() throws {
        let newer = "2027-02-01T00:00:00Z"
        let clone = FileManager.default.temporaryDirectory.appendingPathComponent("s6-\(UUID().uuidString).sqlite3")
        defer { for sfx in ["", "-wal", "-shm", "-journal"] { try? FileManager.default.removeItem(atPath: clone.path + sfx) } }
        let q = try DatabaseQueue(path: clone.path)
        try Migrations.runAll(on: q)
        try q.write { db in
            try db.execute(sql: "UPDATE db_metadata SET schema_version = ?, contract_version = ?, min_reader_version = ?",
                           arguments: [newer, newer, Schema.frozenVersion])
        }
        try q.close()

        let manifest = try Pack.parse(try FinchStore.packClone(at: clone, attachments: [])).manifest
        XCTAssertEqual(manifest.schemaVersion, newer)
        XCTAssertEqual(manifest.minReaderVersion, Schema.frozenVersion)
        XCTAssertEqual(manifest.packFormatVersion, "1")
    }
}
