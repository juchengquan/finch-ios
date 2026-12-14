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
    private func plantUnupgradableDatabase(at url: URL) throws {
        Self.removeDatabase(at: url)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let q = try DatabaseQueue(path: url.path)
        try q.write { try $0.execute(sql: "CREATE VIEW accounts AS SELECT 1 AS id") }
        try q.close()
    }

    /// The live file, its sidecars, and the `.bak` a restore moves it to.
    nonisolated private static func removeDatabase(at url: URL) {
        for suffix in ["", "-wal", "-shm", ".bak"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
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
        try await store.loadPack(from: data)

        let q = try XCTUnwrap(store.dbQueue, "the restored backup is the open database")
        let accounts = try await q.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM accounts") }
        XCTAssertGreaterThan(accounts ?? 0, 0)
        XCTAssertFalse(store.ledgers.isEmpty)
    }
}
