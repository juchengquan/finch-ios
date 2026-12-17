import XCTest
import GRDB
import FinchCore
@testable import FinchApp

/// When the database on disk can't be upgraded at launch, `bootstrap()` leaves
/// `dbQueue` nil and says so in `dataError`. The message told people to "restore a
/// backup or reinstall" — and reinstalling deletes the app's data folder, which is
/// where the ledger lives. It now points only at what is safe: a restore, through
/// the screen it names, or an update.
@MainActor
final class MigrationFailedTests: XCTestCase {

    /// A real SQLite file the upgrade can't finish: `accounts` is a VIEW, so the
    /// schema's indexes on that table can't be built and `Migrations.runAll` throws.
    /// It has a table too: one without any is no ledger at all, and the version check
    /// refuses it as an import before the upgrade is tried (#892).
    private func plantUnupgradableDatabase(at url: URL) throws {
        Self.removeDatabase(at: url)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let q = try DatabaseQueue(path: url.path)
        try q.write {
            try $0.execute(sql: "CREATE TABLE notes (body TEXT)")
            try $0.execute(sql: "CREATE VIEW accounts AS SELECT 1 AS id")
        }
        try q.close()
    }

    /// The live file, its sidecars, the `.bak` a restore moves it to, and every copy
    /// a restore kept of a file that couldn't be opened.
    nonisolated private static func removeDatabase(at url: URL) {
        for suffix in ["", "-wal", "-shm", "-journal", ".bak"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
        let dir = url.deletingLastPathComponent()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        where name.hasPrefix(UnopenedCopies.prefix) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// A store whose launch hit the failed upgrade. Cleans up the planted file
    /// whatever the test does.
    private func storeAfterAFailedUpgrade() throws -> FinchStore {
        let store = FinchStore()
        try plantUnupgradableDatabase(at: store.liveDBURL)
        addTeardownBlock { [url = store.liveDBURL] in Self.removeDatabase(at: url) }
        store.bootstrap()
        XCTAssertNil(store.dbQueue, "the upgrade failed, so nothing is opened")
        return store
    }

    func test_aFailedUpgradeSaysRestoreOrUpdate_neverReinstall() throws {
        let store = try storeAfterAFailedUpgrade()
        let message = try XCTUnwrap(store.dataError)

        XCTAssertFalse(message.localizedCaseInsensitiveContains("reinstall"), message)
        // GRDB commits each migration on its own, so a failed upgrade can leave
        // earlier steps applied: the message must not promise the data is untouched.
        for promise in ["unchanged", "untouched", "not been changed", "hasn't changed"] {
            XCTAssertFalse(message.localizedCaseInsensitiveContains(promise), message)
        }
        XCTAssertTrue(message.contains("Don't delete the app"), message)
        XCTAssertTrue(message.contains("Settings › Backup & Sync › Backups"), message)
        XCTAssertTrue(message.contains("update finch"), message)
    }

    /// The restore the message names, step for step as `BackupsVC.restore` runs it:
    /// list the on-device backups, read the chosen one's bytes, take the safety
    /// backup, load the pack. None of it may need the database that failed to open.
    func test_theRestoreItNamesWorksWithNoDatabaseOpen() async throws {
        let store = try storeAfterAFailedUpgrade()
        let backups = AutoBackupManager.shared
        backups.configure(store: store)

        let packURL = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "sample", withExtension: "finch", subdirectory: "Fixtures/roundtrip"))
        let name = "finch-20261214T000000Z-migtst.finch"
        try FileManager.default.createDirectory(at: backups.backupsDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: packURL, to: backups.url(forName: name))
        addTeardownBlock { [url = backups.url(forName: name)] in
            try? FileManager.default.removeItem(at: url)
        }

        XCTAssertTrue(backups.localBackups().contains { $0.name == name },
                      "the Backups screen lists the on-device backup")
        let data = try Data(contentsOf: backups.url(forName: name))
        await backups.flush()   // nothing to back up: it must step aside, not block
        try await store.loadPack(from: data, confirmOverwrite: true)

        let q = try XCTUnwrap(store.dbQueue, "the restored backup is the open database")
        let accounts = try await q.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM accounts") }
        XCTAssertGreaterThan(accounts ?? 0, 0)
        XCTAssertFalse(store.ledgers.isEmpty)
    }

    // MARK: - A restore keeps the file it replaces (#870)

    private func sampleBackup() throws -> Data {
        try Data(contentsOf: try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "sample", withExtension: "finch", subdirectory: "Fixtures/roundtrip")))
    }

    /// A backup whose database the upgrade can't finish either, as when the upgrade
    /// code itself is what's broken.
    private func unupgradableBackup() throws -> Data {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("unupgradable-\(UUID().uuidString).sqlite3")
        defer { Self.removeDatabase(at: url) }
        try plantUnupgradableDatabase(at: url)
        return try Pack.build(.init(
            dbBytes: try Data(contentsOf: url),
            meta: .init(appVersion: "1", schemaVersion: Schema.version, exportedAt: "2026-12-14T00:00:00Z",
                        exportedFrom: nil, rowCounts: [:]))).bytes
    }

    private func keptCopies(beside store: FinchStore) -> [String] {
        UnopenedCopies.names(in: store.liveDBURL.deletingLastPathComponent())
    }

    /// The planted file's tell: the upgrade fails on its `accounts` VIEW.
    private func isTheFileThatFailed(_ url: URL) throws -> Bool {
        let q = try DatabaseQueue(path: url.path)
        defer { try? q.close() }
        return try q.read {
            try String.fetchOne($0, sql: "SELECT type FROM sqlite_master WHERE name = 'accounts'")
        } == "view"
    }

    func test_launchRecordsThatTheFileCouldNotBeOpened() throws {
        let store = try storeAfterAFailedUpgrade()
        XCTAssertTrue(store.liveFileUnopened)
    }

    /// `bootstrap` runs again while nothing is open (App Intents call it on the shared
    /// store). When the file opens that time, the record must go with it: otherwise
    /// the screens keep saying the data couldn't be opened, and a failed swap leaves
    /// the good file closed.
    func test_aLaterBootstrapThatOpensTheFileClearsTheRecord() throws {
        let store = try storeAfterAFailedUpgrade()
        Self.removeDatabase(at: store.liveDBURL)   // a good file in its place: a fresh one

        store.bootstrap()

        XCTAssertNotNil(store.dbQueue)
        XCTAssertFalse(store.liveFileUnopened)
    }

    /// The safety backup has nothing to write with no database open, and the `.bak`
    /// is overwritten by the next swap: the uniquely named copy is the only thing that
    /// still holds the ledger the user actually had.
    func test_aRestoreKeepsACopyOfTheFileThatCouldNotBeOpened_andASecondRestoreKeepsIt() async throws {
        let store = try storeAfterAFailedUpgrade()
        let dir = store.liveDBURL.deletingLastPathComponent()

        try await store.loadPack(from: try sampleBackup(), confirmOverwrite: true)
        let kept = keptCopies(beside: store)
        XCTAssertEqual(kept.count, 1, "one copy of the file that couldn't be opened: \(kept)")
        let copy = dir.appendingPathComponent(try XCTUnwrap(kept.first))
        XCTAssertTrue(try isTheFileThatFailed(copy), "the copy is the original file, not the restored one")
        XCTAssertFalse(store.liveFileUnopened, "the restored backup opened")

        // The second restore replaces an open database: the usual path, no new copy,
        // and the first copy is still there.
        try await store.loadPack(from: try sampleBackup(), confirmOverwrite: true)
        XCTAssertEqual(keptCopies(beside: store), kept)
        XCTAssertTrue(try isTheFileThatFailed(copy))
    }

    func test_theCopyTakesTheFilesSidecarsWithIt() async throws {
        let store = try storeAfterAFailedUpgrade()
        let live = store.liveDBURL
        let wal = Data("wal bytes".utf8), shm = Data("shm bytes".utf8)
        try wal.write(to: URL(fileURLWithPath: live.path + "-wal"))
        try shm.write(to: URL(fileURLWithPath: live.path + "-shm"))

        try await store.loadPack(from: try sampleBackup(), confirmOverwrite: true)

        let copy = live.deletingLastPathComponent().appendingPathComponent(
            try XCTUnwrap(keptCopies(beside: store).first)).path
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copy + "-wal")), wal)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copy + "-shm")), shm)
    }

    /// A rollback journal whose header is zeroed: SQLite doesn't take it for a hot
    /// journal, so opening the restored file leaves it where it is, and only the swap
    /// can be what removes it. (One with a header SQLite would try to play back, and
    /// delete itself, hiding whether the swap did.)
    private static let staleJournal = Data(repeating: 0, count: 512)

    /// A `-journal` is a sidecar too (version-checks design §2.2.2): the copy takes
    /// it, so a file a crash left mid-write can still be rolled back, and the swap
    /// removes it from beside the live file, where SQLite could take it for a hot
    /// journal of the restored one.
    func test_theCopyTakesTheFilesJournal_andTheSwapLeavesNoneBesideTheLiveFile() async throws {
        let store = try storeAfterAFailedUpgrade()
        let live = store.liveDBURL
        let journal = Self.staleJournal
        try journal.write(to: URL(fileURLWithPath: live.path + "-journal"))

        try await store.loadPack(from: try sampleBackup(), confirmOverwrite: true)

        let copy = live.deletingLastPathComponent().appendingPathComponent(
            try XCTUnwrap(keptCopies(beside: store).first)).path
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copy + "-journal")), journal)
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path + "-journal"))
    }

    /// The same on the usual path, over a database that is open.
    func test_aRestoreRemovesAStaleJournalBesideTheLiveFile() async throws {
        let store = FinchStore()
        addTeardownBlock { [url = store.liveDBURL] in Self.removeDatabase(at: url) }
        Self.removeDatabase(at: store.liveDBURL)
        store.bootstrap()
        XCTAssertNotNil(store.dbQueue)
        try Self.staleJournal.write(to: URL(fileURLWithPath: store.liveDBURL.path + "-journal"))

        try await store.loadPack(from: try sampleBackup(), confirmOverwrite: true)

        XCTAssertFalse(FileManager.default.fileExists(atPath: store.liveDBURL.path + "-journal"))
    }

    /// Owner's decision (2026-12-14): the newest 3 are kept, each with its sidecars.
    func test_onlyTheNewestThreeCopiesAreKept() async throws {
        let store = try storeAfterAFailedUpgrade()
        let dir = store.liveDBURL.deletingLastPathComponent()
        let older = ["20240101T000000000Z", "20250101T000000000Z", "20260101T000000000Z"]
            .map { UnopenedCopies.prefix + $0 }
        for name in older {
            try Data("old".utf8).write(to: dir.appendingPathComponent(name))
        }
        try Data("old wal".utf8).write(to: dir.appendingPathComponent(older[0] + "-wal"))

        try await store.loadPack(from: try sampleBackup(), confirmOverwrite: true)

        let kept = keptCopies(beside: store)
        XCTAssertEqual(kept.count, 3, "\(kept)")
        XCTAssertFalse(kept.contains(older[0]), "the oldest copy goes")
        XCTAssertTrue(kept.contains(older[1]) && kept.contains(older[2]), "\(kept)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(older[0] + "-wal").path),
                       "and its sidecar with it")
        let newest = dir.appendingPathComponent(try XCTUnwrap(kept.max()))
        XCTAssertTrue(try isTheFileThatFailed(newest))
    }

    /// Copies stamped after now (the clock was moved back) still sort as newest; the
    /// copy just made must not be the one the cap removes.
    func test_theCapNeverRemovesTheCopyJustMade() async throws {
        let store = try storeAfterAFailedUpgrade()
        let dir = store.liveDBURL.deletingLastPathComponent()
        let future = ["20300101T000000000Z", "20300102T000000000Z", "20300103T000000000Z"]
            .map { UnopenedCopies.prefix + $0 }
        for name in future {
            try Data("future".utf8).write(to: dir.appendingPathComponent(name))
        }

        try await store.loadPack(from: try sampleBackup(), confirmOverwrite: true)

        let kept = keptCopies(beside: store)
        XCTAssertEqual(kept.count, 3, "\(kept)")
        let new = try XCTUnwrap(kept.first { !future.contains($0) }, "the new copy is kept: \(kept)")
        XCTAssertTrue(try isTheFileThatFailed(dir.appendingPathComponent(new)))
        XCTAssertFalse(kept.contains(future[0]), "the oldest of the others goes")
    }

    /// Force import swaps through the same step, so it keeps the copy too.
    func test_aForceImportKeepsACopyOfTheFileThatCouldNotBeOpened() async throws {
        let store = try storeAfterAFailedUpgrade()
        let dirty = try Data(contentsOf: try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "dirty", withExtension: "finch", subdirectory: "Fixtures/roundtrip")))
        do {
            try await store.loadPack(from: dirty, confirmOverwrite: true)
            XCTFail("expected the audit gate to stop the import")
        } catch PackError.auditFailed {}
        XCTAssertTrue(keptCopies(beside: store).isEmpty, "nothing was swapped yet")

        try store.forceImportCurrentPack()

        let kept = keptCopies(beside: store)
        XCTAssertEqual(kept.count, 1, "\(kept)")
        XCTAssertTrue(try isTheFileThatFailed(
            store.liveDBURL.deletingLastPathComponent().appendingPathComponent(try XCTUnwrap(kept.first))))
    }

    /// A swap that fails rolls the file back. The rolled-back file is the one that
    /// couldn't be upgraded, so it stays closed — and the copy already made stays.
    func test_aFailedSwapLeavesTheFileThatCouldNotBeOpenedClosed() throws {
        let store = try storeAfterAFailedUpgrade()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-\(UUID()).sqlite3")

        XCTAssertThrowsError(try store.swapInAndProject(stagedDB: missing, stagedAttachments: nil, problems: []))

        XCTAssertNil(store.dbQueue, "an un-upgraded schema is never operated on")
        XCTAssertTrue(store.liveFileUnopened)
        XCTAssertTrue(try isTheFileThatFailed(store.liveDBURL), "the file is rolled back")
        XCTAssertEqual(keptCopies(beside: store).count, 1)
    }

    /// If the copy can't be made, the file isn't replaced: losing it is what the copy
    /// is for. An unreadable file can't be copied, though it could still be moved.
    func test_whenTheCopyCannotBeMadeTheFileIsNotReplaced() async throws {
        let store = try storeAfterAFailedUpgrade()
        let live = store.liveDBURL
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: live.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: live.path) }

        do {
            try await store.loadPack(from: try sampleBackup(), confirmOverwrite: true)
            XCTFail("expected the swap to stop")
        } catch {
            // Owner's decision (2026-12-14): still refused, said in plain words. The
            // restore and Force import screens show `failure`; the import button shows
            // `localizedDescription`.
            for message in [RestoreWording.failure(error), error.localizedDescription] {
                XCTAssertEqual(message, "finch couldn't keep a copy of your current data, so nothing was replaced. Free up some space and try again.")
                XCTAssertFalse(message.contains("swapFailed"), message)
                XCTAssertFalse(message.contains("Error Domain"), message)
            }
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path + ".bak"), "the file was never moved")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: live.path)
        XCTAssertTrue(try isTheFileThatFailed(live))
        XCTAssertTrue(keptCopies(beside: store).isEmpty, "no half-made copy is left")
        XCTAssertNil(store.dbQueue)
    }

    /// The usual restore is untouched: the safety backup is written, the replaced
    /// file goes to the one `.bak`, and no copy is kept.
    func test_aRestoreOverAnOpenDatabaseBehavesAsBefore() async throws {
        let store = FinchStore()
        Self.removeDatabase(at: store.liveDBURL)
        addTeardownBlock { [url = store.liveDBURL] in Self.removeDatabase(at: url) }
        store.bootstrap()
        XCTAssertNotNil(store.dbQueue)
        XCTAssertFalse(store.liveFileUnopened)
        let backups = AutoBackupManager.shared
        backups.configure(store: store)
        let before = Set(backups.localBackups().map(\.name))

        await backups.flush()
        let written = Set(backups.localBackups().map(\.name)).subtracting(before)
        XCTAssertEqual(written.count, 1, "the safety backup is written")
        addTeardownBlock { [dir = backups.backupsDir] in
            for name in written { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
        }
        // Marks the database being replaced, so the `.bak` can be told from the backup.
        try await XCTUnwrap(store.dbQueue).write { try $0.execute(sql: "CREATE TABLE replaced_marker (x)") }
        try await store.loadPack(from: try sampleBackup(), confirmOverwrite: true)

        let bak = URL(fileURLWithPath: store.liveDBURL.path + ".bak")
        XCTAssertTrue(try Self.hasMarker(bak), "the .bak holds the database that was replaced")
        XCTAssertFalse(try Self.hasMarker(store.liveDBURL), "and the live file is the backup")
        XCTAssertTrue(keptCopies(beside: store).isEmpty)
    }

    nonisolated private static func hasMarker(_ url: URL) throws -> Bool {
        let q = try DatabaseQueue(path: url.path)
        defer { try? q.close() }
        return try q.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sqlite_master WHERE name = 'replaced_marker'")
        } == 1
    }

    // MARK: - What the restore says

    func test_theConfirmationNeverPromisesABackupItCannotMake() throws {
        let store = try storeAfterAFailedUpgrade()
        for text in [RestoreWording.confirmation(liveFileUnopened: store.liveFileUnopened),
                     RestoreWording.historyFooter(liveFileUnopened: store.liveFileUnopened)] {
            XCTAssertFalse(text.contains("backed up first"), text)
            XCTAssertTrue(text.contains("couldn't be opened"), text)
            XCTAssertTrue(text.contains("copy"), text)
        }
    }

    func test_theUsualConfirmationIsUnchanged() {
        XCTAssertEqual(RestoreWording.confirmation(liveFileUnopened: false),
                       "This replaces all current data. Your current data is backed up first, so you can restore it back.")
        XCTAssertEqual(RestoreWording.historyFooter(liveFileUnopened: false),
                       "Swipe right on a backup to restore it, left to delete it. Restoring replaces all current data — your current data is backed up first.")
    }

    /// The upgrade every backup goes through is the same one that failed at launch.
    /// When it fails on the backup too, only an update helps: say so, and don't send
    /// people from one backup to the next.
    func test_aRestoreWhoseUpgradeFailsSaysToUpdateFinch() async throws {
        let store = try storeAfterAFailedUpgrade()
        do {
            try await store.loadPack(from: try unupgradableBackup(), confirmOverwrite: true)
            XCTFail("expected the staged upgrade to fail")
        } catch {
            guard case PackError.migrationFailed = error else { return XCTFail("\(error)") }
            let message = RestoreWording.failure(error)
            XCTAssertTrue(message.contains("Update finch"), message)
            XCTAssertFalse(message.localizedCaseInsensitiveContains("another backup"), message)
        }
        XCTAssertTrue(try isTheFileThatFailed(store.liveDBURL), "the live file is untouched")
        XCTAssertTrue(keptCopies(beside: store).isEmpty, "nothing was swapped")
    }

    func test_otherFailuresKeepTheirMessage() {
        let e = PackError.shaMismatch("db")
        XCTAssertEqual(RestoreWording.failure(e), i18nMessage(e))
    }
}
