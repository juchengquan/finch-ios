import XCTest
import GRDB
import ZIPFoundation
@testable import FinchCore

final class PackTests: XCTestCase {
    func test_parseRejectsNonZip() {
        let junk = Data("not a zip file".utf8)
        XCTAssertThrowsError(try Pack.parse(junk)) { error in
            guard case PackError.notAZip = error else {
                return XCTFail("Expected .notAZip, got \(error)")
            }
        }
    }

    func test_detectFileKind() {
        XCTAssertEqual(Pack.detectFileKind(Data([0x50, 0x4b, 0x03, 0x04, 0x00])), .zip)
        XCTAssertEqual(Pack.detectFileKind(Data("SQLite format 3\u{0}extra".utf8)), .sqlite)
        XCTAssertEqual(Pack.detectFileKind(Data("hello world not a db".utf8)), .unknown)
    }

    /// Build a pack from a real migrated DB, parse it back, extract it, and verify
    /// the round-tripped DB bytes hash to the same sha256 (wire-format self-consistency).
    func test_buildParseExtractRoundTrip() throws {
        // A real DB snapshot via VACUUM INTO.
        let dbQueue = try DatabaseQueue()
        try Migrations.runAll(on: dbQueue)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rt-\(UUID().uuidString).sqlite3")
        try dbQueue.writeWithoutTransaction { db in
            try db.execute(sql: "VACUUM INTO ?", arguments: [tmp.path])
        }
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dbBytes = try Data(contentsOf: tmp)

        let input = Pack.BuildInput(
            dbBytes: dbBytes,
            meta: .init(appVersion: FinchCore.version, schemaVersion: Schema.version,
                        exportedAt: "2026-06-13T00:00:00Z",
                        exportedFrom: .init(device: "ios"), rowCounts: ["entries": 0, "postings": 0]))

        let built = try Pack.build(input)
        XCTAssertEqual(Pack.detectFileKind(built.bytes), .zip)
        XCTAssertEqual(built.manifest.db.sha256, Pack.sha256Hex(dbBytes))
        XCTAssertEqual(built.manifest.exportedFrom?.device, "ios")

        let parsed = try Pack.parse(built.bytes)
        XCTAssertEqual(parsed.manifest.db.sha256, Pack.sha256Hex(dbBytes))
        XCTAssertEqual(parsed.manifest.appName, "finch")
        XCTAssertEqual(parsed.manifest.db.rowCounts["entries"], 0)

        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("ext-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dest) }
        let extracted = try Pack.extract(parsed, to: dest)
        let extractedBytes = try Data(contentsOf: extracted.dbPath)
        XCTAssertEqual(Pack.sha256Hex(extractedBytes), Pack.sha256Hex(dbBytes),
                       "round-tripped DB bytes must hash identically")
        // The extracted DB opens and is the canonical schema.
        let reopened = try DatabaseQueue(path: extracted.dbPath.path)
        try reopened.read { db in XCTAssertTrue(try db.tableExists("entries")) }
    }

    // MARK: - The database's sidecars

    private static let meta = Pack.BuildInput.Meta(
        appVersion: FinchCore.version, schemaVersion: "unknown", exportedAt: "2026-12-14T00:00:00Z",
        exportedFrom: .init(device: "ios"), rowCounts: [:])

    /// A kept copy of a file finch couldn't open travels with its `-wal`/`-shm`, stored
    /// under the database's own name so an unzipped pack is a folder SQLite reads as one
    /// database. No importer reads them: the pack still parses and extracts as before.
    func test_aPackCarriesTheDatabasesSidecarsUnderItsName() throws {
        let db = Data("SQLite format 3\u{0}not really".utf8)
        let wal = Data("wal bytes".utf8), shm = Data("shm bytes".utf8)

        let built = try Pack.build(.init(dbBytes: db, dbSidecars: ["-wal": wal, "-shm": shm], meta: Self.meta))

        let archive = try Archive(data: built.bytes, accessMode: .read)
        XCTAssertEqual(try Self.entry(archive, "finch.sqlite3-wal"), wal)
        XCTAssertEqual(try Self.entry(archive, "finch.sqlite3-shm"), shm)
        XCTAssertEqual(archive.map { (e: Entry) in e.path }.last, Pack.manifestFilename, "the manifest is still last")
        XCTAssertEqual(built.manifest.db.sha256, Pack.sha256Hex(db), "the manifest describes the database alone")

        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("ext-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dest) }
        let extracted = try Pack.extract(try Pack.parse(built.bytes), to: dest)
        XCTAssertEqual(try Data(contentsOf: extracted.dbPath), db)
    }

    /// A `-journal` travels too (version-checks design §2.2.2): a kept copy of a file
    /// a crash left mid-write can then still be rolled back.
    func test_aPackCarriesTheDatabasesJournal() throws {
        let journal = Data("journal bytes".utf8)
        let built = try Pack.build(.init(dbBytes: Data(), dbSidecars: ["-journal": journal], meta: Self.meta))
        let archive = try Archive(data: built.bytes, accessMode: .read)
        XCTAssertEqual(try Self.entry(archive, "finch.sqlite3-journal"), journal)
    }

    /// Only SQLite's own sidecars: anything else would be an unlisted file a reader
    /// might take for part of the pack.
    func test_aSidecarThatIsNotSQLitesOwnIsRefused() {
        for suffix in ["-wal2", "/../evil", ""] {
            XCTAssertThrowsError(try Pack.build(.init(dbBytes: Data(), dbSidecars: [suffix: Data()],
                                                      meta: Self.meta)), suffix) { error in
                guard case PackError.manifestInvalid = error else { return XCTFail("\(error)") }
            }
        }
    }

    // MARK: - Pack format "2" (version-checks design §1.6)

    /// A bare pack: a 3-byte database and this manifest over the stock fields.
    private static func manifestPack(_ fields: [String: Any?]) throws -> Data {
        let db = Data([1, 2, 3])
        var manifest: [String: Any] = [
            "pack_format_version": "1", "app_name": "finch", "app_version": "0",
            "schema_version": "2026-10-19T00:00:00Z", "exported_at": "",
            "db": ["filename": Pack.dbFilename, "byte_size": 3, "sha256": Pack.sha256Hex(db), "row_counts": [String: Int]()],
            "attachments": ["count": 0, "total_bytes": 0, "items": [Any]()],
        ]
        for (k, v) in fields { manifest[k] = v ?? nil }
        let archive = try Archive(accessMode: .create)
        for (name, data) in [(Pack.dbFilename, db), (Pack.manifestFilename, try JSONSerialization.data(withJSONObject: manifest))] {
            try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count)) { pos, size in
                data.subdata(in: Int(pos) ..< min(Int(pos) + size, data.count))
            }
        }
        return try XCTUnwrap(archive.data)
    }

    func test_parse_readsFormat2_withItsOptionalMinReaderVersion() throws {
        let parsed = try Pack.parse(try Self.manifestPack([
            "pack_format_version": "2", "schema_version": "2027-01-10T00:00:00Z",
            "min_reader_version": "2027-01-10T00:00:00Z"]))
        XCTAssertEqual(parsed.manifest.packFormatVersion, "2")
        XCTAssertEqual(parsed.manifest.minReaderVersion, "2027-01-10T00:00:00Z")
    }

    func test_parse_bothVersionFieldsAreOptionalToAReader() throws {
        let parsed = try Pack.parse(try Self.manifestPack(["schema_version": nil]))
        XCTAssertNil(parsed.manifest.schemaVersion)
        XCTAssertNil(parsed.manifest.minReaderVersion)
    }

    func test_parse_stillRefusesAFormatItDoesNotKnow_namingTheOnesItDoes() throws {
        XCTAssertThrowsError(try Pack.parse(try Self.manifestPack(["pack_format_version": "3"]))) { error in
            XCTAssertEqual(error as? PackError,
                           .unsupportedVersion("Unsupported pack format version 3 (this app understands 1, 2)"))
        }
    }

    func test_build_a1PackWithoutAFloorIsUnchanged_aFloorAndAFormatAreWrittenWhenGiven() throws {
        let meta = Pack.BuildInput.Meta(appVersion: "0", schemaVersion: "2026-10-19T00:00:00Z",
                                        exportedAt: "", exportedFrom: nil, rowCounts: [:])
        let one = try Pack.build(.init(dbBytes: Data([1]), meta: meta))
        XCTAssertEqual(one.manifest.packFormatVersion, "1")
        let json = try XCTUnwrap(String(data: try Self.entry(try Archive(data: one.bytes, accessMode: .read),
                                                             Pack.manifestFilename), encoding: .utf8))
        XCTAssertFalse(json.contains("min_reader_version"), json)

        var twoMeta = meta
        twoMeta.minReaderVersion = "2027-01-10T00:00:00Z"
        twoMeta.packFormatVersion = "2"
        let parsed = try Pack.parse(try Pack.build(.init(dbBytes: Data([1]), meta: twoMeta)).bytes)
        XCTAssertEqual(parsed.manifest.packFormatVersion, "2")
        XCTAssertEqual(parsed.manifest.minReaderVersion, "2027-01-10T00:00:00Z")
    }

    private static func entry(_ archive: Archive, _ name: String) throws -> Data {
        let entry = try XCTUnwrap(archive[name], name)
        var out = Data()
        _ = try archive.extract(entry) { out.append($0) }
        return out
    }
}
