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

    /// The live file, its sidecars and `.bak`, the live receipts and theirs, and every
    /// kept copy with its receipts.
    nonisolated private static func removeEverything() {
        let dir = FinchStore.dataDirectory
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm", ".bak"] {
            try? fm.removeItem(atPath: dir.appendingPathComponent("finch.sqlite3").path + suffix)
        }
        for name in ["attachments", "attachments.bak"] {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        where name.hasPrefix(UnopenedCopies.prefix) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    // MARK: - Files

    /// A real SQLite file the upgrade can't finish: `accounts` is a VIEW. It has a
    /// table too: one without any is no ledger at all, and the version check refuses
    /// it as an import before the upgrade is tried (#892).
    private func unupgradableBytes() throws -> Data {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("unupgradable-\(UUID().uuidString).sqlite3")
        defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + s) } }
        let q = try DatabaseQueue(path: url.path)
        try q.write {
            try $0.execute(sql: "CREATE TABLE notes (body TEXT)")
            try $0.execute(sql: "CREATE VIEW accounts AS SELECT 1 AS id")
        }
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
            try await store.loadPack(from: try await store.keptCopyPack(copy), confirmOverwrite: true)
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

        try await store.loadPack(from: try await store.keptCopyPack(copy), confirmOverwrite: true)

        XCTAssertNotNil(store.dbQueue)
        XCTAssertFalse(store.ledgers.isEmpty)
        let kept = store.keptCopies().map(\.name)
        XCTAssertEqual(kept.count, 2, "the restored copy, and one of the file it replaced: \(kept)")
        XCTAssertTrue(kept.contains(name))

        try await store.loadPack(from: try await store.keptCopyPack(copy), confirmOverwrite: true)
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

        try await store.loadPack(from: try await store.keptCopyPack(copy), sparingKeptCopy: copy.name, confirmOverwrite: true)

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
            try await store.loadPack(from: try await store.keptCopyPack(copy), sparingKeptCopy: copy.name, confirmOverwrite: true)
            XCTFail("expected the audit gate to stop the import")
        } catch PackError.auditFailed {}

        try store.forceImportCurrentPack()

        XCTAssertTrue(exists(copies.oldest), "\(store.keptCopies().map(\.name))")
    }

    // MARK: - A kept copy keeps its receipts (#878)

    private var liveReceipts: URL { dir.appendingPathComponent("attachments") }

    /// Where a kept copy's receipts are: a folder beside it, under its name.
    private func receipts(of copy: String) -> URL { dir.appendingPathComponent(copy + ".attachments") }

    /// Write `bytes` at `rel` under `root`, as finch stores a receipt
    /// (`<entry>/<attachment id>.<ext>` under `attachments/`).
    private func plantReceipt(_ rel: String, _ bytes: Data, under root: URL) throws {
        let url = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
    }

    /// The files under `root`, by their path inside it, with their bytes.
    private func files(under root: URL) throws -> [String: Data] {
        let fm = FileManager.default
        var out: [String: Data] = [:]
        guard let paths = fm.enumerator(atPath: root.path) else { return out }
        for case let rel as String in paths {
            var isDir: ObjCBool = false
            let url = root.appendingPathComponent(rel)
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
                out[rel] = try Data(contentsOf: url)
            }
        }
        return out
    }

    private let liveReceipt = Data("the receipt the unopened file had \u{1}\u{2}\u{3}".utf8)
    private let packReceipt = Data("the receipt the backup brings".utf8)

    /// The sample database with one receipt, `attachments/e-backup/att-backup.jpg`.
    private func backupWithAReceipt() throws -> Data {
        let src = FileManager.default.temporaryDirectory.appendingPathComponent("receipt-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: src) }
        try packReceipt.write(to: src)
        return try Pack.build(.init(
            dbBytes: try openableBytes(),
            attachmentFiles: [.init(id: "att-backup", relPath: "attachments/e-backup/att-backup.jpg", absPath: src)],
            meta: .init(appVersion: "1", schemaVersion: Schema.version, exportedAt: "2026-12-14T00:00:00Z",
                        exportedFrom: nil, rowCounts: [:]))).bytes
    }

    /// The restore that keeps a copy moves the live receipts to that copy instead of
    /// deleting them; the live folder is then the backup's.
    func test_aRestoreOverAFileThatCouldNotBeOpened_keepsItsReceiptsWithTheCopy() async throws {
        let store = try storeAfterAFailedUpgrade()
        try plantReceipt("e-live/att-live.jpg", liveReceipt, under: liveReceipts)

        try await store.loadPack(from: try backupWithAReceipt(), confirmOverwrite: true)

        let copy = try XCTUnwrap(store.keptCopies().first).name
        XCTAssertEqual(store.keptCopies().count, 1, "the receipts folder isn't listed as a copy")
        XCTAssertEqual(try files(under: receipts(of: copy)), ["e-live/att-live.jpg": liveReceipt],
                       "byte for byte, where it was under attachments/")
        XCTAssertEqual(try files(under: liveReceipts), ["e-backup/att-backup.jpg": packReceipt],
                       "the live receipts are the backup's")
        XCTAssertFalse(exists("attachments.bak"))
    }

    /// With no live receipts folder there is nothing to keep, and no empty folder appears.
    func test_aCopyOfAFileWithNoReceiptsHasNoReceiptsFolder() async throws {
        let store = try storeAfterAFailedUpgrade()

        try await store.loadPack(from: try backupWithAReceipt(), confirmOverwrite: true)

        let copy = try XCTUnwrap(store.keptCopies().first).name
        XCTAssertFalse(exists(copy + ".attachments"))
    }

    /// A swap that fails after the copy was made rolls back: the receipts go back to
    /// the live folder, beside the file they belong to.
    func test_aFailedSwapPutsTheReceiptsBack() throws {
        let store = try storeAfterAFailedUpgrade()
        try plantReceipt("e-live/att-live.jpg", liveReceipt, under: liveReceipts)
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-\(UUID()).sqlite3")

        XCTAssertThrowsError(try store.swapInAndProject(stagedDB: missing, stagedAttachments: nil, problems: []))

        XCTAssertEqual(try files(under: liveReceipts), ["e-live/att-live.jpg": liveReceipt])
        let copy = try XCTUnwrap(store.keptCopies().first, "the copy already made stays").name
        XCTAssertFalse(exists(copy + ".attachments"), "and has nothing the live file still needs")
    }

    /// The other failure point: the live file can't be moved to `.bak` (here an
    /// immutable folder sits at that name). The receipts go back there too.
    func test_aSwapWhoseBackupOfTheLiveFileFailsPutsTheReceiptsBack() async throws {
        let store = try storeAfterAFailedUpgrade()
        try plantReceipt("e-live/att-live.jpg", liveReceipt, under: liveReceipts)
        let bak = dir.appendingPathComponent("finch.sqlite3.bak")
        try plantReceipt("in-the-way", Data("x".utf8), under: bak)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: bak.path)
        addTeardownBlock { [path = bak.path] in
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: path)
        }

        do {
            try await store.loadPack(from: try backupWithAReceipt(), confirmOverwrite: true)
            XCTFail("expected the swap to fail")
        } catch {
            guard case PackError.swapFailed(let why) = error, why.hasPrefix("backup live DB") else {
                return XCTFail("expected the backup of the live file to fail, got \(error)")
            }
        }

        XCTAssertEqual(try files(under: liveReceipts), ["e-live/att-live.jpg": liveReceipt])
        let copy = try XCTUnwrap(store.keptCopies().first, "the copy already made stays").name
        XCTAssertFalse(exists(copy + ".attachments"))
        XCTAssertNil(store.dbQueue, "the file that couldn't be upgraded stays closed")
    }

    /// The move is refused like the copy: when the receipts can't be moved aside, the
    /// restore stops before anything is replaced, and says so in the same words.
    func test_whenTheReceiptsCannotBeMovedNothingIsReplaced() async throws {
        let store = try storeAfterAFailedUpgrade()
        try plantReceipt("e-live/att-live.jpg", liveReceipt, under: liveReceipts)
        let fm = FileManager.default
        try fm.setAttributes([.immutable: true], ofItemAtPath: liveReceipts.path)   // can't be renamed
        addTeardownBlock { [path = liveReceipts.path] in
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: path)
        }

        do {
            try await store.loadPack(from: try backupWithAReceipt(), confirmOverwrite: true)
            XCTFail("expected the swap to stop")
        } catch {
            XCTAssertTrue(error is UnopenedCopies.CopyFailed, "\(error)")
            XCTAssertEqual(RestoreWording.failure(error),
                           "finch couldn't keep a copy of your current data, so nothing was replaced. Free up some space and try again.")
        }

        try fm.setAttributes([.immutable: false], ofItemAtPath: liveReceipts.path)
        XCTAssertEqual(try files(under: liveReceipts), ["e-live/att-live.jpg": liveReceipt])
        XCTAssertTrue(store.keptCopies().isEmpty, "no half-made copy is left")
        XCTAssertNil(store.dbQueue)
        XCTAssertFalse(exists("finch.sqlite3.bak"), "the file was never moved")
        let q = try DatabaseQueue(path: live.path)
        defer { try? q.close() }
        let accounts = try await q.read {
            try String.fetchOne($0, sql: "SELECT type FROM sqlite_master WHERE name = 'accounts'")
        }
        XCTAssertEqual(accounts, "view", "the live file is still the one that couldn't be upgraded")
    }

    /// The usual restore, over an open database, replaces the receipts as it always
    /// did: the backup's are live, the old ones are gone, and nothing is kept.
    func test_aRestoreOverAnOpenDatabaseReplacesTheReceiptsAsBefore() async throws {
        let store = store()
        store.bootstrap()
        XCTAssertFalse(store.liveFileUnopened)
        try plantReceipt("e-live/att-live.jpg", liveReceipt, under: liveReceipts)

        try await store.loadPack(from: try backupWithAReceipt(), confirmOverwrite: true)

        XCTAssertEqual(try files(under: liveReceipts), ["e-backup/att-backup.jpg": packReceipt])
        XCTAssertFalse(exists("attachments.bak"), "the replaced receipts are dropped")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix(UnopenedCopies.prefix) }
        XCTAssertEqual(leftovers, [], "no copy, and no receipts kept")
    }

    /// The cap removes a copy's receipts with it; the others keep theirs.
    func test_theCapRemovesACopysReceiptsWithIt() async throws {
        let store = try storeAfterAFailedUpgrade()
        let copies = try threeCopies(oldest: Data("old".utf8))
        for name in [copies.oldest, copies.middle, copies.newest] {
            try plantReceipt("e/\(name.suffix(4)).jpg", Data(name.utf8), under: receipts(of: name))
        }

        try await store.loadPack(from: try backupWithAReceipt(), confirmOverwrite: true)

        XCTAssertFalse(exists(copies.oldest))
        XCTAssertFalse(exists(copies.oldest + ".attachments"), "the oldest copy's receipts go with it")
        for name in [copies.middle, copies.newest] {
            XCTAssertEqual(try files(under: receipts(of: name)), ["e/\(name.suffix(4)).jpg": Data(name.utf8)])
        }
    }

    func test_deleteRemovesTheCopysReceipts_andNoOtherCopysOrTheLiveOnes() throws {
        try Data("live".utf8).write(to: live)
        try plantReceipt("e/live.jpg", liveReceipt, under: liveReceipts)
        let gone = try plantCopy("20261214T000000000Z")
        let stays = try plantCopy("20261101T000000000Z")
        for name in [gone, stays] { try plantReceipt("e/r.jpg", Data(name.utf8), under: receipts(of: name)) }
        let copy = try XCTUnwrap(store().keptCopies().first { $0.name == gone })

        try store().deleteKeptCopy(copy)

        XCTAssertFalse(exists(gone + ".attachments"))
        XCTAssertEqual(try files(under: receipts(of: stays)), ["e/r.jpg": Data(stays.utf8)])
        XCTAssertEqual(try files(under: liveReceipts), ["e/live.jpg": liveReceipt])
    }

    /// A copy whose receipts can't be removed stays listed, with them, so Delete can be
    /// tried again: removing the copy first left a receipts folder nothing lists or
    /// removes.
    func test_whenACopysReceiptsCannotBeRemoved_theCopyStaysListed() throws {
        let name = try plantCopy("20261214T000000000Z", sidecars: ["-wal": Data("w".utf8)])
        try plantReceipt("e/r.jpg", Data("receipt".utf8), under: receipts(of: name))
        let fm = FileManager.default
        let receipt = receipts(of: name).appendingPathComponent("e/r.jpg").path
        try fm.setAttributes([.immutable: true], ofItemAtPath: receipt)   // can't be removed
        addTeardownBlock { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: receipt) }
        let copy = try XCTUnwrap(store().keptCopies().first)

        try? store().deleteKeptCopy(copy)

        XCTAssertEqual(store().keptCopies().map(\.name), [name], "still listed, so Delete can be retried")
        XCTAssertTrue(exists(name + "-wal"), "the listed copy keeps its -wal, so its database is complete")
        try fm.setAttributes([.immutable: false], ofItemAtPath: receipt)
        XCTAssertEqual(try files(under: receipts(of: name)), ["e/r.jpg": Data("receipt".utf8)])

        try store().deleteKeptCopy(copy)   // the retry, now it can

        XCTAssertEqual(store().keptCopies(), [])
        XCTAssertFalse(exists(name + ".attachments"))
        XCTAssertFalse(exists(name + "-wal"))
    }

    /// A stray receipts folder (its copy gone) takes the name: a new copy never
    /// inherits receipts that aren't its own.
    func test_aNewCopyIsNeverNamedAfterAStrayReceiptsFolder() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let first = UnopenedCopies.name(at: date, taken: [])
        XCTAssertNotEqual(UnopenedCopies.name(at: date, taken: [first + ".attachments"]), first)
    }

    /// A copy's size on its row counts its receipts too, every file Delete would
    /// remove, so the number matches the space Delete frees (owner's decision, #878).
    func test_aCopysSizeCountsItsReceipts() throws {
        let name = try plantCopy("20261214T000000000Z", Data("copy".utf8), sidecars: ["-wal": Data("w".utf8)])
        try plantReceipt("e-1/att-1.jpg", Data("jpeg!".utf8), under: receipts(of: name))     // 5
        try plantReceipt("e-2/deep/att-2.pdf", Data("pdf".utf8), under: receipts(of: name))  // 3
        try plantReceipt(".hidden", Data("hh".utf8), under: receipts(of: name))              // 2: Delete removes it too

        XCTAssertEqual(store().keptCopies().first?.size, 4 + 1 + 5 + 3 + 2)
    }

    /// Two receipts on two transactions, kept with a copy.
    private func plantCopyWithReceipts(_ bytes: Data) throws -> (name: String, receipts: [String: Data]) {
        let name = try plantCopy("20261214T000000000Z", bytes)
        let kept = ["e-1/att-1.jpg": Data("jpeg bytes".utf8), "e-2/att-2.pdf": Data("%PDF bytes".utf8)]
        for (rel, data) in kept { try plantReceipt(rel, data, under: receipts(of: name)) }
        return (name, kept)
    }

    /// Exported, a kept copy carries its receipts as the pack's attachments, each
    /// under the path it has in `attachments/` and listed in the manifest as a normal
    /// export lists them. They're found from the folder alone.
    func test_anExportedCopyCarriesItsReceipts() async throws {
        let (_, kept) = try plantCopyWithReceipts(try openableBytes())
        let copy = try XCTUnwrap(store().keptCopies().first)

        let parsed = try Pack.parse(try await store().keptCopyPack(copy))

        let items = parsed.manifest.attachments.items
        XCTAssertEqual(items.map(\.relPath), ["attachments/e-1/att-1.jpg", "attachments/e-2/att-2.pdf"])
        XCTAssertEqual(items.map(\.id), ["att-1", "att-2"], "the receipt's id, from its file name")
        XCTAssertEqual(items.map(\.sha256), [kept["e-1/att-1.jpg"]!, kept["e-2/att-2.pdf"]!].map(Pack.sha256Hex))
        XCTAssertEqual(parsed.manifest.attachments.count, 2)
        XCTAssertEqual(parsed.manifest.attachments.totalBytes, kept.values.reduce(0) { $0 + $1.count })
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("kept-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dest) }
        XCTAssertEqual(try files(under: try Pack.extract(parsed, to: dest).attachmentsDir), kept)
    }

    /// A copy SQLite can't open at all still exports its receipts: the list never
    /// comes from its database.
    func test_aCopySQLiteCannotOpenStillExportsItsReceipts() async throws {
        let (_, kept) = try plantCopyWithReceipts(Data("not a database at all".utf8))
        let copy = try XCTUnwrap(store().keptCopies().first)

        let parsed = try Pack.parse(try await store().keptCopyPack(copy))

        XCTAssertEqual(Set(parsed.manifest.attachments.items.map(\.relPath)),
                       Set(kept.keys.map { "attachments/" + $0 }))
    }

    /// Only the receipts: no hidden file the system dropped there, nothing a link
    /// points at outside the folder, and no name a reader refuses (`..`), which would
    /// make the whole pack unreadable.
    func test_theExportPacksOnlyTheReceiptsFiles() async throws {
        let (name, _) = try plantCopyWithReceipts(try openableBytes())
        let folder = receipts(of: name)
        try Data("finder".utf8).write(to: folder.appendingPathComponent(".DS_Store"))
        try Data("odd".utf8).write(to: folder.appendingPathComponent("e-1/odd..jpg"))
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)")
        try Data("not a receipt".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("e-1/link.jpg"),
                                                   withDestinationURL: outside)
        let copy = try XCTUnwrap(store().keptCopies().first)

        let parsed = try Pack.parse(try await store().keptCopyPack(copy))

        XCTAssertEqual(parsed.manifest.attachments.items.map(\.relPath),
                       ["attachments/e-1/att-1.jpg", "attachments/e-2/att-2.pdf"])
    }

    /// Restoring a kept copy restores its receipts, and the copy keeps them too.
    func test_restoringACopyRestoresItsReceipts() async throws {
        let store = try storeAfterAFailedUpgrade()
        let (name, kept) = try plantCopyWithReceipts(try openableBytes())
        let copy = try XCTUnwrap(store.keptCopies().first { $0.name == name })

        try await store.loadPack(from: try await store.keptCopyPack(copy), sparingKeptCopy: name, confirmOverwrite: true)

        XCTAssertNotNil(store.dbQueue, "restored")
        XCTAssertEqual(try files(under: liveReceipts), kept)
        XCTAssertEqual(try files(under: receipts(of: name)), kept, "the copy's receipts are only read")
    }
}
