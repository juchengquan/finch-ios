import XCTest
import UIKit
import GRDB
import SQLite3
import ZIPFoundation
import FinchCore
@testable import FinchApp

/// The version checks, wired in (#892, design §2.2–§2.4): a ledger this build can't
/// safely read is refused at launch and on every import path before anything opens
/// it for writing, and stays protected and exportable.
@MainActor
final class VersionRefusalTests: XCTestCase {

    private var dir: URL { FinchStore.dataDirectory }
    private var live: URL { dir.appendingPathComponent("finch.sqlite3") }

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Self.removeEverything()
        addTeardownBlock { Self.removeEverything() }
    }

    nonisolated private static func removeEverything() {
        let dir = FinchStore.dataDirectory
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm", "-journal", ".bak"] {
            try? fm.removeItem(atPath: dir.appendingPathComponent("finch.sqlite3").path + suffix)
        }
        // The widget mark a refused launch leaves (`FinchStore.widgetStaleURL` under XCTest).
        for name in ["attachments", "attachments.bak", "widget_snapshot.stale.json"] {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        where name.hasPrefix(UnopenedCopies.prefix) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    // MARK: - Files

    private static let sidecars = ["-wal", "-shm", "-journal"]

    /// Every file beside the live one that a write would create or change.
    private func liveFiles() -> [String: Data] {
        var files: [String: Data] = [:]
        for sfx in [""] + Self.sidecars {
            if let d = FileManager.default.contents(atPath: live.path + sfx) { files[sfx] = d }
        }
        return files
    }

    private func sampleBackup() throws -> Data {
        try Data(contentsOf: try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "sample", withExtension: "finch", subdirectory: "Fixtures/roundtrip")))
    }

    /// A refused ledger of `kind`, as a pack, the way a newer finch would export it.
    private func refusedPack(_ kind: RefusedLedgerSeed.Kind, manifestFloor: String? = nil) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("refused-\(UUID().uuidString).sqlite3")
        defer { for s in [""] + Self.sidecars { try? FileManager.default.removeItem(atPath: url.path + s) } }
        try RefusedLedgerSeed.plant(kind, at: url)
        return try Pack.build(.init(
            dbBytes: try Data(contentsOf: url),
            meta: .init(appVersion: "9", schemaVersion: RefusedLedgerSeed.tooNewVersion,
                        exportedAt: "2099-01-01T00:00:00Z", exportedFrom: nil, rowCounts: [:],
                        minReaderVersion: manifestFloor, packFormatVersion: "2"))).bytes
    }

    /// The sample backup's database in a pack whose manifest claims a floor above
    /// this build: the stricter of the two wins (design §1.1).
    private func sampleWithManifestFloor(_ floor: String) throws -> Data {
        let parsed = try Pack.parse(try sampleBackup())
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("floor-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        let extracted = try Pack.extract(parsed, to: staging)
        return try Pack.build(.init(
            dbBytes: try Data(contentsOf: extracted.dbPath),
            meta: .init(appVersion: "9", schemaVersion: Schema.version, exportedAt: "2099-01-01T00:00:00Z",
                        exportedFrom: nil, rowCounts: [:], minReaderVersion: floor, packFormatVersion: "2"))).bytes
    }

    /// A pack whose database has no tables: nothing to import.
    private func emptyPack() throws -> Data {
        try Pack.build(.init(dbBytes: Data(),
                             meta: .init(appVersion: "9", schemaVersion: Schema.version,
                                         exportedAt: "2099-01-01T00:00:00Z", exportedFrom: nil, rowCounts: [:]))).bytes
    }

    /// This run's staging folders. Not the whole root: the test host's own launch
    /// removes earlier runs' folders in the background, while these tests run.
    private func stagingDirs() -> Set<String> {
        let root = FinchStore.importStagingRoot
        return Set(((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.hasPrefix(FinchStore.stagingRun + "-") })
    }

    private static func entry(_ archive: Archive, _ name: String) throws -> Data {
        guard let e = archive[name] else { throw CocoaError(.fileNoSuchFile) }
        var out = Data()
        _ = try archive.extract(e, skipCRC32: false) { out.append($0) }
        return out
    }

    // MARK: - Launch

    private static let newerAppMessage =
        "This ledger was saved by a newer version of finch. Update finch to open it. Nothing in it has been changed."

    func test_aTooNewLiveFileIsNeverWrittenAtLaunch_andNothingOfItIsShown() throws {
        try RefusedLedgerSeed.plant(.needsNewerApp, at: live)
        let before = liveFiles()
        XCTAssertEqual(Set(before.keys), [""], "the planted file has no sidecars")

        let store = FinchStore()
        store.bootstrap()

        XCTAssertNil(store.dbQueue, "nothing is opened")
        XCTAssertEqual(store.liveFileRefusal, .needsNewerApp(floor: RefusedLedgerSeed.tooNewVersion))
        XCTAssertTrue(store.liveFileUnopened, "a restore keeps a copy of it")
        XCTAssertEqual(store.dataError, Self.newerAppMessage)
        XCTAssertTrue(store.ledgers.isEmpty && store.accounts.isEmpty && store.txns.isEmpty, "nothing is shown")
        XCTAssertEqual(liveFiles(), before, "not a byte written, and no sidecar made")

        // Everything that runs after launch leaves it alone too.
        store.reprojectActiveLedger()
        store.runAuditInBackground()
        _ = store.reopenAfterBusyLaunch()
        store.bootstrap()   // App Intents call it again
        XCTAssertNil(store.dbQueue)
        XCTAssertEqual(liveFiles(), before)
    }

    func test_everyRefusalAtLaunchSaysNothingInItHasBeenChanged() throws {
        let expected: [RefusedLedgerSeed.Kind: String] = [
            .needsNewerApp: Self.newerAppMessage,
            .unreadableVersion: "finch can't tell which version this ledger needs, so it hasn't opened it. Update finch, or restore a backup. Nothing in it has been changed.",
            .predatesDoubleEntry: "This ledger is from an early version of finch that this version can't open. Restore a backup to carry on. Nothing in it has been changed.",
        ]
        for (kind, message) in expected {
            try RefusedLedgerSeed.plant(kind, at: live)
            let before = liveFiles()
            let store = FinchStore()
            store.bootstrap()
            XCTAssertNil(store.dbQueue, "\(kind)")
            XCTAssertNotNil(store.liveFileRefusal, "\(kind)")
            XCTAssertEqual(store.dataError, message, "\(kind)")
            XCTAssertEqual(liveFiles(), before, "\(kind)")
        }
    }

    /// Owner, 2026-12-15: a ledger SQLite opens but whose version can't be read (a
    /// corrupted `db_metadata`) is refused as an unreadable version, so it gets the
    /// plain refusal and Export a copy.
    func test_aLedgerThatOpensButWhoseVersionCantBeRead_isRefusedAsUnreadable() throws {
        try RefusedLedgerSeed.plant(.corruptMetadata, at: live)
        var config = Configuration(); config.readonly = true
        XCTAssertNoThrow(try DatabaseQueue(path: live.path, configuration: config).close(), "GRDB still opens it")
        XCTAssertThrowsError(try VersionProbe.probe(at: live, purpose: .live), "the version can't be read")
        let before = liveFiles()

        let store = FinchStore()
        store.bootstrap()

        XCTAssertNil(store.dbQueue)
        XCTAssertEqual(store.liveFileRefusal, .unreadableVersion)
        XCTAssertEqual(store.dataError, RestoreWording.launchRefusal(.unreadableVersion))
        XCTAssertEqual(liveFiles(), before)
        let backups = BackupsVC(store: store)
        backups.loadViewIfNeeded()
        XCTAssertTrue(backups.dataSource.snapshot().itemIdentifiers.contains(BackupsVC.exportRefusedID))
    }

    /// A file SQLite can't open at all keeps the existing message, and isn't refused.
    func test_aFileThatIsntADatabaseStillSaysCouldNotOpen() throws {
        try Data(repeating: 0x42, count: 8192).write(to: live)
        let store = FinchStore()
        store.bootstrap()
        XCTAssertNil(store.dbQueue)
        XCTAssertNil(store.liveFileRefusal)
        XCTAssertEqual(store.dataError, "Couldn't open the finch database.")
    }

    /// Owner, 2026-12-15: the alert for a ledger a newer finch saved is titled
    /// "Update finch"; every other data error keeps "Data problem".
    func test_theAlertForANewerLedgerIsTitledUpdateFinch() throws {
        try RefusedLedgerSeed.plant(.needsNewerApp, at: live)
        let newer = FinchStore()
        newer.bootstrap()
        XCTAssertEqual(RestoreWording.dataErrorTitle(newer), "Update finch")

        try RefusedLedgerSeed.plant(.unreadableVersion, at: live)
        let unreadable = FinchStore()
        unreadable.bootstrap()
        XCTAssertEqual(RestoreWording.dataErrorTitle(unreadable), "Data problem")

        // Another message while refused (a receipt that couldn't be attached) is a
        // data problem, not the refusal.
        newer.dataError = "Something else."
        XCTAssertEqual(RestoreWording.dataErrorTitle(newer), "Data problem")
    }

    func test_aFileThisBuildReadsOpensAsBefore() throws {
        let store = FinchStore()
        store.bootstrap()
        XCTAssertNotNil(store.dbQueue)
        XCTAssertNil(store.liveFileRefusal)
        XCTAssertFalse(store.liveFileUnopened)
    }

    /// Design §2.1.1: busy is not a refusal. The existing "couldn't open" state shows,
    /// and the next return to the foreground tries again.
    /// A store whose launch found a ledger this build reads locked by another
    /// process, and `release` for that process's lock. The lock is held through
    /// SQLite itself: GRDB won't leave a transaction open between accesses.
    private func storeAfterABusyLaunch() throws -> (store: FinchStore, release: () -> Void) {
        let setup = try DatabaseQueue(path: live.path)
        try Migrations.runAll(on: setup)
        try setup.close()
        var holder: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(live.path, &holder, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(holder, "BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK)
        var released = false
        let release = {
            guard !released else { return }
            released = true
            sqlite3_exec(holder, "ROLLBACK", nil, nil, nil)
            sqlite3_close_v2(holder)
        }
        addTeardownBlock { release() }

        let store = FinchStore()
        store.liveProbeBusyTimeout = 0.05
        store.bootstrap()
        XCTAssertNil(store.dbQueue)
        XCTAssertNil(store.liveFileRefusal, "busy is not a refusal")
        XCTAssertEqual(store.dataError, "Couldn't open the finch database.")
        return (store, release)
    }

    func test_aBusyLiveFileShowsCouldNotOpen_andTheNextForegroundOpensIt() throws {
        let (store, release) = try storeAfterABusyLaunch()
        XCTAssertFalse(store.reopenAfterBusyLaunch(), "still busy")
        XCTAssertNil(store.dbQueue)
        XCTAssertEqual(store.dataError, "Couldn't open the finch database.", "still the same state")

        release()

        XCTAssertTrue(store.reopenAfterBusyLaunch())
        XCTAssertNotNil(store.dbQueue)
        XCTAssertFalse(store.liveFileUnopened)
        XCTAssertFalse(store.ledgers.isEmpty)
        XCTAssertNil(store.dataError, "the message goes once the ledger opens")
        XCTAssertFalse(store.reopenAfterBusyLaunch(), "nothing left to retry")
    }

    /// A ledger that opens on the retry but whose data can't be loaded keeps the
    /// "Couldn't load your data" message the load set: the retry must not clear it
    /// (review round 2 of #895), as a plain launch of the same ledger shows it.
    func test_aBusyRetryThatOpensKeepsTheLoadError() throws {
        let setup = try DatabaseQueue(path: live.path)
        try Migrations.runAll(on: setup)
        try setup.write { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "DROP TABLE tags")
        }
        try setup.close()

        var holder: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(live.path, &holder, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(holder, "BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK)
        let store = FinchStore()
        store.liveProbeBusyTimeout = 0.05
        store.bootstrap()
        XCTAssertNil(store.dbQueue)
        sqlite3_exec(holder, "ROLLBACK", nil, nil, nil)
        sqlite3_close_v2(holder)

        XCTAssertTrue(store.reopenAfterBusyLaunch())
        XCTAssertTrue(store.dataError?.hasPrefix("Couldn't load your data") ?? false,
                      "the retry kept the load error: \(String(describing: store.dataError))")
    }

    /// The iPhone's return to the foreground is what retries: the scene delegate's
    /// `sceneDidBecomeActive`, as iOS calls it. (The Mac's `.active` handler is in
    /// `FinchApp.swift`, which only FinchMac compiles and no test target builds; it
    /// calls the same `FinchStore.retryBusyLaunchOnForeground`, tested here.)
    func test_theIPhonesReturnToTheForegroundRetriesABusyLaunch() throws {
        let (store, release) = try storeAfterABusyLaunch()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first, "the test host has a scene")
        // The same handler refreshes exchange rates when they are due: keep it off
        // the network.
        let defaults = UserDefaults.standard
        let rates = defaults.object(forKey: RateAutoUpdater.toggleKey)
        defaults.set(false, forKey: RateAutoUpdater.toggleKey)
        defer { defaults.set(rates, forKey: RateAutoUpdater.toggleKey) }
        let shell = MainSceneDelegate(store: store)

        shell.sceneDidBecomeActive(scene)
        XCTAssertNil(store.dbQueue, "still busy")

        release()
        shell.sceneDidBecomeActive(scene)
        XCTAssertNotNil(store.dbQueue, "the return to the foreground opened it")
        XCTAssertFalse(store.liveFileUnopened)
        XCTAssertNil(store.dataError)
    }

    // MARK: - The widget (#898)

    /// A store whose widget mark goes to this test's own directory, not the App Group.
    private func storeMarkingWidget() throws -> (store: FinchStore, mark: URL) {
        let markDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("widget-mark-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: markDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: markDir) }
        let store = FinchStore()
        store.widgetStaleURL = markDir.appendingPathComponent("widget_snapshot.stale.json")
        return (store, store.widgetStaleURL)
    }

    /// Design §2.3: while the ledger is refused the widget keeps its last snapshot,
    /// marked out of date; a restore that opens a ledger clears the mark.
    func test_aRefusedLedgerMarksTheWidgetOutOfDate_andARestoreThatOpensClearsIt() async throws {
        try RefusedLedgerSeed.plant(.needsNewerApp, at: live)
        let (store, mark) = try storeMarkingWidget()
        store.bootstrap()

        XCTAssertNil(store.dbQueue)
        XCTAssertEqual(AppGroup.readWidgetStaleMark(at: mark), WidgetStaleMark(note: "Out of date · open finch"))

        try await store.loadPack(from: try sampleBackup(), confirmOverwrite: true)
        XCTAssertNotNil(store.dbQueue, "the restored ledger is open")
        XCTAssertNil(AppGroup.readWidgetStaleMark(at: mark), "its figures are current again")
    }

    func test_everyRefusalMarksTheWidget() throws {
        for kind: RefusedLedgerSeed.Kind in [.needsNewerApp, .unreadableVersion, .predatesDoubleEntry, .corruptMetadata] {
            try RefusedLedgerSeed.plant(kind, at: live)
            let (store, mark) = try storeMarkingWidget()
            store.bootstrap()
            XCTAssertNotNil(store.liveFileRefusal, "\(kind)")
            XCTAssertNotNil(AppGroup.readWidgetStaleMark(at: mark), "\(kind)")
        }
    }

    /// The mark outlives the launch that wrote it: the next launch that opens the
    /// ledger (after an update, say) is what clears it.
    func test_aLaunchThatOpensTheLedgerClearsAnEarlierLaunchsMark() throws {
        let (store, mark) = try storeMarkingWidget()
        AppGroup.setWidgetStaleMark(WidgetStaleMark(note: "Out of date · open finch"), at: mark)
        store.bootstrap()
        XCTAssertNotNil(store.dbQueue)
        XCTAssertNil(AppGroup.readWidgetStaleMark(at: mark))
    }

    /// The version check admits a file before the upgrade runs; an upgrade that then
    /// fails opens nothing, so an earlier launch's mark stays (`liveFileRefusal`'s
    /// note: the mark follows the open, not the refusal being cleared).
    func test_aLaunchWhoseUpgradeFailsLeavesTheMark() throws {
        // `MigrationFailedTests`' file: `accounts` is a view, so the upgrade throws.
        let q = try DatabaseQueue(path: live.path)
        try q.write {
            try $0.execute(sql: "CREATE TABLE notes (body TEXT)")
            try $0.execute(sql: "CREATE VIEW accounts AS SELECT 1 AS id")
        }
        try q.close()
        let (store, mark) = try storeMarkingWidget()
        AppGroup.setWidgetStaleMark(WidgetStaleMark(note: "Out of date · open finch"), at: mark)
        store.bootstrap()
        XCTAssertNil(store.dbQueue, "the upgrade failed")
        XCTAssertNil(store.liveFileRefusal, "it was admitted")
        XCTAssertNotNil(AppGroup.readWidgetStaleMark(at: mark))
    }

    /// Busy is not a refusal (§2.1.1): the launch neither marks the widget nor
    /// clears a mark, and the retry that opens the ledger clears it.
    func test_aBusyLaunchLeavesTheMark_andTheRetryThatOpensClearsIt() throws {
        let (busy, release) = try storeAfterABusyLaunch()
        XCTAssertNil(AppGroup.readWidgetStaleMark(at: busy.widgetStaleURL), "a busy launch doesn't mark it")

        let (store, mark) = try storeMarkingWidget()
        AppGroup.setWidgetStaleMark(WidgetStaleMark(note: "Out of date · open finch"), at: mark)
        store.liveProbeBusyTimeout = 0.05
        store.bootstrap()
        XCTAssertNil(store.dbQueue)
        XCTAssertNotNil(AppGroup.readWidgetStaleMark(at: mark), "nor clears one")

        release()
        XCTAssertTrue(store.reopenAfterBusyLaunch())
        XCTAssertNil(AppGroup.readWidgetStaleMark(at: mark))
    }

    /// A refused IMPORT leaves the open ledger as it was, so its widget is current.
    func test_aRefusedImportDoesNotMarkTheWidget() async throws {
        let (store, mark) = try storeMarkingWidget()
        store.bootstrap()
        XCTAssertNotNil(store.dbQueue)
        do {
            try await store.loadPack(from: try refusedPack(.needsNewerApp), confirmOverwrite: true)
            XCTFail("expected the import to be refused")
        } catch is ImportRefused {}
        XCTAssertNil(AppGroup.readWidgetStaleMark(at: mark))
    }

    // MARK: - Import

    private func openStore() -> FinchStore {
        let store = FinchStore()
        store.bootstrap()
        XCTAssertNotNil(store.dbQueue)
        return store
    }

    private func assertRefused(_ store: FinchStore, _ pack: Data, as refusal: VersionProbe.Refusal,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        let q = store.dbQueue
        let before = liveFiles()
        let staged = stagingDirs()
        do {
            try await store.loadPack(from: pack, confirmOverwrite: true)
            XCTFail("expected the import to be refused", file: file, line: line)
        } catch let e as ImportRefused {
            XCTAssertEqual(e.refusal, refusal, file: file, line: line)
        }
        XCTAssertTrue(store.dbQueue === q, "the live connection is the same", file: file, line: line)
        XCTAssertEqual(liveFiles().keys.sorted(), before.keys.sorted(), file: file, line: line)
        XCTAssertEqual(liveFiles()[""], before[""], "the live file is untouched", file: file, line: line)
        XCTAssertNil(store.pendingRejected, "nothing is kept for Force import", file: file, line: line)
        XCTAssertEqual(stagingDirs(), staged, "the staged copy is deleted", file: file, line: line)
        XCTAssertTrue(UnopenedCopies.names(in: dir).isEmpty, "nothing was swapped", file: file, line: line)
    }

    func test_aTooNewPackIsRefusedBeforeAnythingIsReplaced() async throws {
        let store = openStore()
        try await assertRefused(store, try refusedPack(.needsNewerApp),
                                as: .needsNewerApp(floor: RefusedLedgerSeed.tooNewVersion))
    }

    func test_aPackWhoseManifestClaimsANewerFloorIsRefused_theStricterWins() async throws {
        let store = openStore()
        try await assertRefused(store, try sampleWithManifestFloor(RefusedLedgerSeed.tooNewVersion),
                                as: .needsNewerApp(floor: RefusedLedgerSeed.tooNewVersion))
    }

    /// The manifest's claim alone refuses a pack before it is unpacked (design §2.2);
    /// only a version is a claim (§1.5).
    func test_theManifestCheckRefusesBeforeUnpacking_andOnlyAVersionIsAClaim() throws {
        func manifest(_ floor: String?) throws -> PackManifest {
            try Pack.parse(try Pack.build(.init(
                dbBytes: Data("x".utf8),
                meta: .init(appVersion: "9", schemaVersion: "unknown", exportedAt: "2099-01-01T00:00:00Z",
                            exportedFrom: nil, rowCounts: [:], minReaderVersion: floor,
                            packFormatVersion: "2"))).bytes).manifest
        }
        XCTAssertEqual(FinchStore.manifestCheck(try manifest(RefusedLedgerSeed.tooNewVersion)),
                       .refuse(.needsNewerApp(floor: RefusedLedgerSeed.tooNewVersion)))
        for noClaim in [nil, "unknown", Schema.version, "2099-01-01"] {
            XCTAssertEqual(FinchStore.manifestCheck(try manifest(noClaim)), .admit, "\(String(describing: noClaim))")
        }
    }

    /// The claim is acted on before unpacking: a pack that says it needs a newer
    /// finch is refused even when its database couldn't be unpacked (its hash is
    /// wrong), which only a check ahead of `Pack.extract` can do.
    func test_aPackClaimingANewerFloorIsRefusedBeforeItIsUnpacked() async throws {
        let store = openStore()
        let good = try Pack.build(.init(
            dbBytes: Data("not unpacked".utf8),
            meta: .init(appVersion: "9", schemaVersion: "unknown", exportedAt: "2099-01-01T00:00:00Z",
                        exportedFrom: nil, rowCounts: [:], minReaderVersion: RefusedLedgerSeed.tooNewVersion,
                        packFormatVersion: "2"))).bytes
        // Rebuild it with a manifest whose db hash doesn't match the bytes.
        let archive = try Archive(data: good, accessMode: .read)
        var manifest = try JSONSerialization.jsonObject(with: try Self.entry(archive, Pack.manifestFilename)) as! [String: Any]
        var db = manifest["db"] as! [String: Any]
        db["sha256"] = String(repeating: "0", count: 64)
        manifest["db"] = db
        let bad = try Archive(accessMode: .create)
        let dbBytes = try Self.entry(archive, Pack.dbFilename)
        try bad.addEntry(with: Pack.dbFilename, type: .file, uncompressedSize: Int64(dbBytes.count),
                         provider: { pos, size in dbBytes.subdata(in: Int(pos)..<Int(pos) + size) })
        let mBytes = try JSONSerialization.data(withJSONObject: manifest)
        try bad.addEntry(with: Pack.manifestFilename, type: .file, uncompressedSize: Int64(mBytes.count),
                         provider: { pos, size in mBytes.subdata(in: Int(pos)..<Int(pos) + size) })
        try await assertRefused(store, try XCTUnwrap(bad.data),
                                as: .needsNewerApp(floor: RefusedLedgerSeed.tooNewVersion))
    }

    func test_otherRefusedPacksAreRefusedToo() async throws {
        let store = openStore()
        try await assertRefused(store, try refusedPack(.unreadableVersion), as: .unreadableVersion)
        try await assertRefused(store, try refusedPack(.predatesDoubleEntry), as: .predatesDoubleEntry)
        try await assertRefused(store, try emptyPack(), as: .noLedger)
        try await assertRefused(store, try refusedPack(.corruptMetadata), as: .unreadableVersion)
    }

    /// A pack whose database SQLite can't open at all fails as before.
    func test_aPackWhoseDatabaseIsntOneFailsAsBefore() async throws {
        let store = openStore()
        let pack = try Pack.build(.init(dbBytes: Data(repeating: 0x42, count: 8192),
                                        meta: .init(appVersion: "9", schemaVersion: Schema.version,
                                                    exportedAt: "2099-01-01T00:00:00Z", exportedFrom: nil, rowCounts: [:]))).bytes
        do {
            try await store.loadPack(from: pack, confirmOverwrite: true)
            XCTFail("expected the import to fail")
        } catch {
            guard case PackError.migrationFailed = error else { return XCTFail("\(error)") }
        }
    }

    /// Force import swaps only a pack the audit rejected, and a refused pack never
    /// reaches the audit: there is nothing for it to force.
    func test_forceImportHasNothingToForceAfterARefusal() async throws {
        let store = openStore()
        try await assertRefused(store, try refusedPack(.needsNewerApp),
                                as: .needsNewerApp(floor: RefusedLedgerSeed.tooNewVersion))
        let before = liveFiles()
        XCTAssertThrowsError(try store.forceImportCurrentPack()) { XCTAssertTrue($0 is FinchStore.NothingToForce) }
        XCTAssertEqual(liveFiles()[""], before[""])
    }

    /// A kept copy of a too-new ledger, restored: refused like any import, and the
    /// copy stays listed (design §1.5).
    func test_restoringAKeptCopyThatIsTooNewIsRefused_andTheCopyStays() async throws {
        try RefusedLedgerSeed.plant(.needsNewerApp, at: live)
        let store = FinchStore()
        store.bootstrap()
        try await store.loadPack(from: try sampleBackup(), confirmOverwrite: true)   // keeps a copy of the refused file
        let copy = try XCTUnwrap(store.keptCopies().first)
        let before = liveFiles()

        do {
            try await store.loadPack(from: try await store.keptCopyPack(copy), sparingKeptCopy: copy.name, confirmOverwrite: true)
            XCTFail("expected the restore to be refused")
        } catch let e as ImportRefused {
            XCTAssertEqual(e.refusal, .needsNewerApp(floor: RefusedLedgerSeed.tooNewVersion))
        }
        XCTAssertEqual(liveFiles()[""], before[""])
        XCTAssertEqual(store.keptCopies().map(\.name), [copy.name])
    }

    func test_whatARefusedImportSays() {
        let expected: [(VersionProbe.Refusal, String)] = [
            (.needsNewerApp(floor: RefusedLedgerSeed.tooNewVersion),
             "This backup was saved by a newer version of finch. Update finch to import it. Your ledger wasn't replaced, and nothing in it has been changed."),
            (.noLedger,
             "This file has no ledger in it. Your ledger wasn't replaced, and nothing in it has been changed."),
            (.busy,
             "finch is busy with this ledger. Try again in a moment. Your ledger wasn't replaced, and nothing in it has been changed."),
            (.predatesDoubleEntry,
             "This backup is from an early version of finch that this version can't import. Your ledger wasn't replaced, and nothing in it has been changed."),
            (.unreadableVersion,
             "finch can't tell which version this backup needs, so it hasn't imported it. Your ledger wasn't replaced, and nothing in it has been changed."),
        ]
        for (refusal, message) in expected {
            let e = ImportRefused(refusal: refusal)
            // The restore screens show `failure`; the import button `localizedDescription`.
            XCTAssertEqual(RestoreWording.failure(e), message)
            XCTAssertEqual(e.localizedDescription, message)
        }
    }

    // MARK: - The copy a restore keeps of a refused ledger

    private func plantCopy(_ stamp: String) throws -> String {
        let name = UnopenedCopies.prefix + stamp
        try Data("copy".utf8).write(to: dir.appendingPathComponent(name))
        return name
    }

    /// Design §2.3, open question 11: the user's newest data, so no number of later
    /// restores may prune it. It says why it was kept, and can still be deleted.
    func test_theCopyOfATooNewLedgerIsExemptFromTheCap() async throws {
        try RefusedLedgerSeed.plant(.needsNewerApp, at: live)
        let refusedBytes = try Data(contentsOf: live)
        let store = FinchStore()
        store.bootstrap()
        try await store.loadPack(from: try sampleBackup(), confirmOverwrite: true)

        let kept = try XCTUnwrap(UnopenedCopies.names(in: dir).first)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent(kept + ".reason"), encoding: .utf8),
                       "needs-newer-app")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(kept)), refusedBytes)
        XCTAssertNil(store.liveFileRefusal, "the restored backup opened")
        let keptCopy = try XCTUnwrap(store.keptCopies().first)
        XCTAssertTrue(keptCopy.needsNewerApp)
        XCTAssertEqual(RestoreWording.keptCopyRow(keptCopy, keptOn: "1 Jan"), "Saved by a newer finch, kept on 1 Jan")

        // Three copies newer than it, then a restore over a refused file that isn't
        // too new: four ordinary copies against the cap of 3.
        let others = try ["20990101T000000000Z", "20990102T000000000Z", "20990103T000000000Z"].map(plantCopy)
        try RefusedLedgerSeed.plant(.unreadableVersion, at: live)
        let again = FinchStore()
        again.bootstrap()
        XCTAssertEqual(again.liveFileRefusal, .unreadableVersion)
        try await again.loadPack(from: try sampleBackup(), confirmOverwrite: true)

        let names = UnopenedCopies.names(in: dir)
        XCTAssertTrue(names.contains(kept), "the exempt copy is never pruned: \(names)")
        XCTAssertEqual(names.filter { $0 != kept }.count, 3, "the others keep the cap of 3: \(names)")
        XCTAssertFalse(names.contains(others[0]), "the oldest of the others goes")
        XCTAssertEqual(names.filter { FileManager.default.fileExists(
            atPath: dir.appendingPathComponent($0 + ".reason").path) }, [kept],
                       "only a too-new file's copy carries the reason")
        XCTAssertFalse(names.contains(kept + ".reason"), "the reason file isn't listed as a copy")

        let copy = try XCTUnwrap(again.keptCopies().first { $0.name == kept })
        try again.deleteKeptCopy(copy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(kept).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(kept + ".reason").path))
    }

    // MARK: - Export a copy

    func test_exportACopyPacksTheRefusedFilesExactBytes_inFormat2() async throws {
        try RefusedLedgerSeed.plant(.needsNewerApp, at: live)
        let receipt = dir.appendingPathComponent("attachments/e1/a1.jpg")
        try FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("jpg".utf8).write(to: receipt)
        let before = liveFiles()
        let store = FinchStore()
        store.bootstrap()

        let url = try await store.exportRefusedLedger()
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(url.pathExtension, "finch")
        let data = try Data(contentsOf: url)
        let archive = try Archive(data: data, accessMode: .read)
        XCTAssertEqual(try Self.entry(archive, Pack.dbFilename), before[""], "the file's exact bytes")
        XCTAssertEqual(try Self.entry(archive, "attachments/e1/a1.jpg"), Data("jpg".utf8), "with its receipts")
        let manifest = try Pack.parse(data).manifest
        XCTAssertEqual(manifest.packFormatVersion, "2", "an older finch refuses it")
        XCTAssertEqual(manifest.schemaVersion, "unknown", "nothing upgraded it")
        XCTAssertNil(manifest.minReaderVersion)
        XCTAssertEqual(liveFiles(), before, "exporting writes nothing to it")
        XCTAssertNil(store.dbQueue)
    }

    func test_thereIsNoCopyToExportWhenTheLedgerIsNotRefused() async throws {
        let store = openStore()
        do {
            _ = try await store.exportRefusedLedger()
            XCTFail("expected no export")
        } catch {}
    }

    /// Design §1.5: an as-is pack's format comes from the database inside.
    func test_aKeptCopyOfATooNewLedgerExportsInFormat2_andAnOlderOneIn1() async throws {
        try RefusedLedgerSeed.plant(.needsNewerApp, at: live)
        let store = FinchStore()
        store.bootstrap()
        try await store.loadPack(from: try sampleBackup(), confirmOverwrite: true)
        let tooNew = try XCTUnwrap(store.keptCopies().first)
        let tooNewPack = try await store.keptCopyPack(tooNew)
        XCTAssertEqual(try Pack.parse(tooNewPack).manifest.packFormatVersion, "2")

        // A copy of a file this build reads, as one made when an upgrade failed.
        let older = UnopenedCopies.prefix + "20200101T000000000Z"
        let parsed = try Pack.parse(try sampleBackup())
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("older-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: try Pack.extract(parsed, to: staging).dbPath,
                                         to: dir.appendingPathComponent(older))
        // A failed upgrade leaves a file from before the contract: no contract_version.
        try Self.makePreContract(dir.appendingPathComponent(older))
        let copy = try XCTUnwrap(store.keptCopies().first { $0.name == older })
        let olderPack = try await store.keptCopyPack(copy)
        XCTAssertEqual(try Pack.parse(olderPack).manifest.packFormatVersion, "1")
    }

    /// Clear a ledger's contract versions, as on every file from before the contract.
    /// Synchronous on purpose: inside an async test GRDB's `write` resolves to its async
    /// overload.
    private static func makePreContract(_ url: URL) throws {
        let q = try DatabaseQueue(path: url.path)
        try q.write {
            try $0.execute(sql: "UPDATE db_metadata SET contract_version = NULL, min_reader_version = NULL, schema_version = ?",
                           arguments: [Schema.frozenVersion])
        }
        try q.close()
    }

    /// A file SQLite can't read at all goes in raw, and in format "2": an older
    /// finch, which can't check it, refuses it (design §1.5, fail-closed).
    func test_anAsIsPackOfAFileSQLiteCannotReadIsFormat2() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("garbage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("not a database at all".utf8).write(to: file)
        let pack = try UnopenedCopies.asIsPack(file, receipts: [])
        XCTAssertEqual(try Pack.parse(pack).manifest.packFormatVersion, "2")
        XCTAssertEqual(try Self.entry(try Archive(data: pack, accessMode: .read), Pack.dbFilename),
                       Data("not a database at all".utf8), "as it is")
    }

    // MARK: - The screens

    func test_theExportRowShowsOnlyWhileTheLedgerIsRefused() throws {
        let open = BackupsVC(store: openStore())
        open.loadViewIfNeeded()
        XCTAssertFalse(open.dataSource.snapshot().itemIdentifiers.contains(BackupsVC.exportRefusedID))

        Self.removeEverything()
        try RefusedLedgerSeed.plant(.needsNewerApp, at: live)
        let store = FinchStore()
        store.bootstrap()
        let refused = BackupsVC(store: store)
        refused.loadViewIfNeeded()
        let snap = refused.dataSource.snapshot()
        XCTAssertEqual(snap.sectionIdentifiers.first, .refused, "first, where it is seen")
        XCTAssertEqual(snap.itemIdentifiers(inSection: .refused), [BackupsVC.exportRefusedID])
    }

    /// What the row shows, read from the cell on screen: its label and its value.
    func test_databaseInfoSaysWhichVersionThisBuildReadsUpTo() throws {
        // A ledger stamped differently from this build, so the row can't pass by
        // showing the file's version (the screen reads the shared store).
        let shared = FinchStore.shared
        let info = shared.dbInfo
        shared.dbInfo = DatabaseInfo(filename: "finch.sqlite3", sizeBytes: 1, schemaVersion: "2020-01-01T00:00:00Z",
                                     lastImportedAt: nil, rowCounts: [:])
        defer { shared.dbInfo = info }
        let vc = AboutSettingsVC()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = vc
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let cv = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? UICollectionView }.first)
        let path = try XCTUnwrap(vc.dataSource.indexPath(for: AboutSettingsVC.readsUpToID), "no Reads up to row")
        cv.scrollToItem(at: path, at: .centeredVertically, animated: false)
        cv.layoutIfNeeded()
        let cell = try XCTUnwrap(cv.cellForItem(at: path))

        XCTAssertEqual((cell.contentConfiguration as? UIListContentConfiguration)?.text, "Reads up to")
        func labels(_ v: UIView) -> [String] {
            var found = v.subviews.flatMap(labels)
            if let text = (v as? UILabel)?.text { found.append(text) }
            return found
        }
        XCTAssertTrue(labels(cell).contains(Schema.version), "the value shown: \(labels(cell))")
    }
}
