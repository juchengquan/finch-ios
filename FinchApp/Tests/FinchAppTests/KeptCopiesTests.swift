import XCTest
import GRDB
import ZIPFoundation
import FinchCore
@testable import FinchApp

/// The copies a restore keeps of a file finch couldn't open (`UnopenedCopies`, #870)
/// are listed on the Backups screen, where each can be exported, restored or
/// deleted (#875).
@MainActor
final class KeptCopiesTests: XCTestCase {

    private var dir: URL { FinchStore.dataDirectory }
    private var live: URL { dir.appendingPathComponent("finch.sqlite3") }

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: FinchStore.dataDirectory, withIntermediateDirectories: true)
        Self.removeEverything()
        addTeardownBlock { Self.removeEverything() }
    }

    /// The live file, its sidecars and `.bak`, and every kept copy.
    nonisolated private static func removeEverything() {
        let dir = FinchStore.dataDirectory
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm", ".bak"] {
            try? fm.removeItem(atPath: dir.appendingPathComponent("finch.sqlite3").path + suffix)
        }
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        where name.hasPrefix(UnopenedCopies.prefix) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    // MARK: - Files

    /// A real SQLite file the upgrade can't finish: `accounts` is a VIEW.
    private func unupgradableBytes() throws -> Data {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("unupgradable-\(UUID().uuidString).sqlite3")
        defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + s) } }
        let q = try DatabaseQueue(path: url.path)
        try q.write { try $0.execute(sql: "CREATE VIEW accounts AS SELECT 1 AS id") }
        try q.close()
        return try Data(contentsOf: url)
    }

    /// The sample backup's database: a file this version opens.
    private func openableBytes() throws -> Data { try fixtureBytes("sample") }

    /// The database of a pack in `Fixtures/roundtrip`.
    private func fixtureBytes(_ fixture: String) throws -> Data {
        let pack = try Data(contentsOf: try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: fixture, withExtension: "finch", subdirectory: "Fixtures/roundtrip")))
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("sample-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dest) }
        return try Data(contentsOf: try Pack.extract(try Pack.parse(pack), to: dest).dbPath)
    }

    @discardableResult
    private func plantCopy(_ stamp: String, _ bytes: Data = Data("copy".utf8),
                           sidecars: [String: Data] = [:]) throws -> String {
        let name = UnopenedCopies.prefix + stamp
        try bytes.write(to: dir.appendingPathComponent(name))
        for (suffix, data) in sidecars { try data.write(to: dir.appendingPathComponent(name + suffix)) }
        return name
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path)
    }

    /// Every `FinchStore` reads the same data directory.
    private func store() -> FinchStore { FinchStore() }

    /// A store whose launch couldn't upgrade the live file.
    private func storeAfterAFailedUpgrade() throws -> FinchStore {
        try unupgradableBytes().write(to: live)
        let store = FinchStore()
        store.bootstrap()
        XCTAssertTrue(store.liveFileUnopened)
        return store
    }

    // MARK: - The list

    private func backupsScreen() -> BackupsVC {
        let vc = BackupsVC()
        vc.loadViewIfNeeded()
        return vc
    }

    func test_withNoKeptCopies_theBackupsScreenIsUnchanged() {
        let vc = backupsScreen()
        XCTAssertEqual(vc.dataSource.snapshot().sectionIdentifiers, [.device, .folder, .history])
    }

    func test_withKeptCopies_theScreenListsEachNewestFirst() throws {
        let middle = try plantCopy("20261101T080000000Z", sidecars: ["-wal": Data("w".utf8)])
        let newest = try plantCopy("20261214T101500123Z")
        let oldest = try plantCopy("20250101T000000000Z")
        try plantCopy("not-a-stamp")   // not one finch made

        let copies = store().keptCopies()
        XCTAssertEqual(copies.map(\.name), [newest, middle, oldest],
                       "newest first; sidecars and names without a stamp aren't listed")
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        let stamped = try XCTUnwrap(utc.date(from: DateComponents(
            year: 2026, month: 12, day: 14, hour: 10, minute: 15, second: 0, nanosecond: 123_000_000)))
        XCTAssertEqual(copies[0].keptAt.timeIntervalSince1970, stamped.timeIntervalSince1970, accuracy: 0.0005,
                       "the date in the name, in UTC")
        XCTAssertEqual(copies[1].size, 5, "the file and its sidecars")

        let snapshot = backupsScreen().dataSource.snapshot()
        XCTAssertEqual(snapshot.sectionIdentifiers, [.device, .folder, .history, .keptCopies],
                       "the other sections are as they were")
        XCTAssertEqual(snapshot.itemIdentifiers(inSection: .keptCopies),
                       [newest, middle, oldest].map { BackupsVC.keptCopyPrefix + $0 })
    }

    // MARK: - Export

    /// A copy with nothing to fold (not in WAL mode) is packed byte for byte: a newer
    /// finch imports it as it would any backup. Nothing is upgraded, so the manifest
    /// claims no schema version.
    func test_exportPacksACopyWithNothingToFoldByteForByte() async throws {
        let db = try unupgradableBytes()
        try plantCopy("20261214T000000000Z", db)
        let copy = try XCTUnwrap(store().keptCopies().first)

        let parsed = try Pack.parse(try await store().keptCopyPack(copy))

        XCTAssertEqual(parsed.manifest.db.sha256, Pack.sha256Hex(db))
        XCTAssertEqual(parsed.manifest.db.byteSize, db.count)
        XCTAssertEqual(parsed.manifest.schemaVersion, "unknown")
        XCTAssertEqual(parsed.manifest.db.rowCounts, [:])
        XCTAssertEqual(parsed.manifest.attachments.count, 0)
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("kept-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dest) }
        XCTAssertEqual(try Data(contentsOf: try Pack.extract(parsed, to: dest).dbPath), db)
    }

    /// A copy whose last writes are still in its `-wal` (owner's decision on #875):
    /// export folds them into a temporary copy, opened with SQLite alone, so the
    /// write survives an import, which reads only the database. The kept files
    /// aren't touched.
    func test_exportFoldsTheCopysWal_soAnImportHasItsLastWrite() async throws {
        let src = FileManager.default.temporaryDirectory.appendingPathComponent("wal-src-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: src) }
        let srcDB = src.appendingPathComponent("finch.sqlite3")
        try openableBytes().write(to: srcDB)
        // A connection left open, its last write only in the -wal: what a crash leaves.
        let writer = try DatabaseQueue(path: srcDB.path)
        try await writer.writeWithoutTransaction { db in
            _ = try String.fetchOne(db, sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA wal_autocheckpoint = 0")
            try db.execute(sql: "UPDATE ledgers SET name = 'Written after the last checkpoint'")
        }
        let name = UnopenedCopies.prefix + "20261214T000000000Z"
        var kept: [String: Data] = [:]
        for sfx in ["", "-wal", "-shm"] {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: srcDB.path + sfx))
            try bytes.write(to: dir.appendingPathComponent(name + sfx))
            kept[sfx] = bytes
        }
        try writer.close()
        XCTAssertFalse(try Self.ledgerNames(inMainFileOnly: kept[""]!).contains("Written after the last checkpoint"),
                       "the write is only in the -wal")
        let copy = try XCTUnwrap(store().keptCopies().first)

        let bytes = try await store().keptCopyPack(copy)

        let staged = try FinchStore.stage(bytes)   // the iOS import steps
        defer { try? FileManager.default.removeItem(at: staged.dbPath.deletingLastPathComponent()) }
        let stagedQueue = try DatabaseQueue(path: staged.dbPath.path)
        let names = try await stagedQueue.read { try String.fetchAll($0, sql: "SELECT name FROM ledgers") }
        try stagedQueue.close()
        XCTAssertTrue(names.contains("Written after the last checkpoint"), "\(names)")
        let archive = try Archive(data: bytes, accessMode: .read)
        XCTAssertNil(archive["finch.sqlite3-wal"], "folded, so no sidecars")
        XCTAssertNil(archive["finch.sqlite3-shm"])
        XCTAssertEqual(try Pack.parse(bytes).manifest.schemaVersion, "unknown", "folded, not upgraded")
        for (sfx, before) in kept {
            XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(name + sfx)), before,
                           "the kept \(sfx.isEmpty ? "file" : sfx) is untouched")
        }
    }

    /// The ledger names SQLite sees in `bytes` with no `-wal` beside them.
    private static func ledgerNames(inMainFileOnly bytes: Data) throws -> [String] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("main-only-\(UUID().uuidString).sqlite3")
        defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + s) } }
        try bytes.write(to: url)
        let q = try DatabaseQueue(path: url.path)
        defer { try? q.close() }
        return try q.read { try String.fetchAll($0, sql: "SELECT name FROM ledgers") }
    }

    /// When SQLite can't open the copy even to fold it, the pack carries the raw
    /// file with its sidecars beside it, for whatever can read them.
    func test_exportOfACopySQLiteCannotOpen_packsTheRawFileAndItsSidecars() async throws {
        let db = Data("not a database at all".utf8)
        let wal = Data("wal bytes".utf8), shm = Data("shm bytes".utf8)
        let name = try plantCopy("20261214T000000000Z", db, sidecars: ["-wal": wal, "-shm": shm])
        let copy = try XCTUnwrap(store().keptCopies().first)

        let bytes = try await store().keptCopyPack(copy)

        let parsed = try Pack.parse(bytes)
        XCTAssertEqual(parsed.manifest.db.sha256, Pack.sha256Hex(db))
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("kept-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dest) }
        XCTAssertEqual(try Data(contentsOf: try Pack.extract(parsed, to: dest).dbPath), db)
        let archive = try Archive(data: bytes, accessMode: .read)
        XCTAssertEqual(try Self.entry(archive, "finch.sqlite3-wal"), wal)
        XCTAssertEqual(try Self.entry(archive, "finch.sqlite3-shm"), shm)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(name)), db, "the copy is untouched")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(name + "-wal")), wal)
    }

    /// The fold works in a temporary folder of its own, removed afterwards whether
    /// or not the fold worked.
    func test_exportLeavesNoFoldingFolderBehind() async throws {
        try plantCopy("20261214T000000000Z", try unupgradableBytes())
        try plantCopy("20261213T000000000Z", Data("not a database".utf8))
        let tmp = FileManager.default.temporaryDirectory
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: tmp.path))

        for copy in store().keptCopies() { _ = try await store().keptCopyPack(copy) }

        let added = Set(try FileManager.default.contentsOfDirectory(atPath: tmp.path)).subtracting(before)
        XCTAssertEqual(added, [], "\(added)")
    }

    func test_exportWritesAFinchFileToShare() async throws {
        let db = try unupgradableBytes()
        try plantCopy("20261214T000000000Z", db)
        let copy = try XCTUnwrap(store().keptCopies().first)

        let url = try await store().exportKeptCopy(copy)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertEqual(url.pathExtension, "finch")
        XCTAssertEqual(try Pack.parse(try Data(contentsOf: url)).manifest.db.sha256, Pack.sha256Hex(db))
    }

    private static func entry(_ archive: Archive, _ name: String) throws -> Data {
        let entry = try XCTUnwrap(archive[name], name)
        var out = Data()
        _ = try archive.extract(entry) { out.append($0) }
        return out
    }

    // MARK: - Restore

    /// The normal restore path: the copy's upgrade fails as it did at launch, and says
    /// to update finch. Nothing was swapped, so no further copy is kept.
    func test_restoringACopyThisVersionCannotOpen_saysToUpdateFinch() async throws {
        let store = try storeAfterAFailedUpgrade()
        let name = try plantCopy("20261214T000000000Z", try unupgradableBytes())
        let copy = try XCTUnwrap(store.keptCopies().first)

        do {
            try await store.loadPack(from: try await store.keptCopyPack(copy))
            XCTFail("expected the staged upgrade to fail")
        } catch {
            guard case PackError.migrationFailed = error else { return XCTFail("\(error)") }
            XCTAssertTrue(RestoreWording.failure(error).contains("Update finch"))
        }
        XCTAssertEqual(store.keptCopies().map(\.name), [name])
        XCTAssertNil(store.dbQueue)
    }

    /// A copy this version can open restores like any backup. Replacing the unopened
    /// live file keeps one copy of it; after that the live file is open, so restoring
    /// the same copy again keeps none: the cap doesn't cycle.
    func test_restoringACopyThisVersionCanOpen_restoresIt_andTheCopiesDontCycle() async throws {
        let store = try storeAfterAFailedUpgrade()
        let name = try plantCopy("20200101T000000000Z", try openableBytes())
        let copy = try XCTUnwrap(store.keptCopies().first)

        try await store.loadPack(from: try await store.keptCopyPack(copy))

        XCTAssertNotNil(store.dbQueue)
        XCTAssertFalse(store.ledgers.isEmpty)
        let kept = store.keptCopies().map(\.name)
        XCTAssertEqual(kept.count, 2, "the restored copy, and one of the file it replaced: \(kept)")
        XCTAssertTrue(kept.contains(name))

        try await store.loadPack(from: try await store.keptCopyPack(copy))
        XCTAssertEqual(store.keptCopies().map(\.name), kept)
    }

    // MARK: - Delete

    func test_deleteRemovesTheCopyAndItsSidecars_andNothingElse() throws {
        try Data("live".utf8).write(to: live)
        let side = ["-wal": Data("w".utf8), "-shm": Data("s".utf8)]
        let gone = try plantCopy("20261214T000000000Z", sidecars: side)
        let stays = try plantCopy("20261101T000000000Z", sidecars: side)
        let copy = try XCTUnwrap(store().keptCopies().first { $0.name == gone })

        try store().deleteKeptCopy(copy)

        for suffix in ["", "-wal", "-shm"] {
            XCTAssertFalse(exists(gone + suffix), gone + suffix)
            XCTAssertTrue(exists(stays + suffix), stays + suffix)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
        XCTAssertEqual(store().keptCopies().map(\.name), [stays])
    }

    /// Only a kept copy: a name from anywhere else never reaches the live file.
    func test_aNameThatIsNotAKeptCopyIsNeitherDeletedNorPacked() async throws {
        try Data("live".utf8).write(to: live)
        let notACopy = UnopenedCopies.Copy(name: "finch.sqlite3", keptAt: Date(), size: 4)

        XCTAssertThrowsError(try store().deleteKeptCopy(notACopy)) { error in
            XCTAssertTrue(error is UnopenedCopies.NotAKeptCopy, "\(error)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))

        do {
            _ = try await store().keptCopyPack(notACopy)
            XCTFail("expected a refusal")
        } catch is UnopenedCopies.NotAKeptCopy {
        } catch {
            XCTFail("expected NotAKeptCopy, got \(error)")
        }
    }

    // MARK: - The cap spares the copy being restored (#877 review)

    /// Three copies kept, the oldest the one this version can open.
    private func threeCopies(oldest: Data) throws -> (oldest: String, middle: String, newest: String) {
        (try plantCopy("20240101T000000000Z", oldest),
         try plantCopy("20250101T000000000Z"),
         try plantCopy("20260101T000000000Z"))
    }

    /// Replacing the unopened live file keeps a copy of it, and the cap then removes
    /// the oldest other copy, which was the one being restored. The cap removes
    /// another instead.
    func test_restoringTheOldestOfThreeCopiesKeepsIt() async throws {
        let store = try storeAfterAFailedUpgrade()
        let copies = try threeCopies(oldest: try openableBytes())
        let copy = try XCTUnwrap(store.keptCopies().first { $0.name == copies.oldest })

        try await store.loadPack(from: try await store.keptCopyPack(copy), sparingKeptCopy: copy.name)

        XCTAssertNotNil(store.dbQueue, "restored")
        let kept = store.keptCopies().map(\.name)
        XCTAssertEqual(kept.count, 3, "\(kept)")
        XCTAssertTrue(kept.contains(copies.oldest), "the restored copy stays: \(kept)")
        XCTAssertFalse(kept.contains(copies.middle), "the cap removes the next oldest: \(kept)")
    }

    /// The copy of the live file is made before the staged file moves in. When that
    /// move fails, the restored copy must still be there to try again.
    func test_aRestoreWhoseSwapFailsStillLeavesTheRestoredCopy() throws {
        let store = try storeAfterAFailedUpgrade()
        let copies = try threeCopies(oldest: try openableBytes())
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-\(UUID()).sqlite3")

        XCTAssertThrowsError(try store.swapInAndProject(stagedDB: missing, stagedAttachments: nil, problems: [],
                                                        sparingKeptCopy: copies.oldest))

        XCTAssertTrue(exists(copies.oldest), "the restored copy survives the failed swap")
        XCTAssertEqual(store.keptCopies().count, 3, "the copy of the live file was made")
    }

    /// A copy that fails the audit can still be forced in (Settings › About ›
    /// Force import), which swaps the same way: it spares the copy too.
    func test_forceImportingARejectedCopyKeepsIt() async throws {
        let store = try storeAfterAFailedUpgrade()
        let copies = try threeCopies(oldest: try fixtureBytes("dirty"))
        let copy = try XCTUnwrap(store.keptCopies().first { $0.name == copies.oldest })
        do {
            try await store.loadPack(from: try await store.keptCopyPack(copy), sparingKeptCopy: copy.name)
            XCTFail("expected the audit gate to stop the import")
        } catch PackError.auditFailed {}

        try store.forceImportCurrentPack()

        XCTAssertTrue(exists(copies.oldest), "\(store.keptCopies().map(\.name))")
    }
}
