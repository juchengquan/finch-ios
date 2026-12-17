import XCTest
import Combine
import UIKit
import FinchCore
@testable import FinchApp

/// Force import swaps in the pack the audit rejected, held since that import. An
/// import that failed before the audit (a pack needing a newer finch, one that
/// couldn't be migrated, one that isn't a pack) left the earlier one held, so Force
/// import swapped in an older backup than the one just tried (#897). Starting any
/// import now lets the held pack go, and the About screen offers Force import only
/// while one is held.
@MainActor
final class ForceImportHeldPackTests: XCTestCase {

    private var live: URL { FinchStore.dataDirectory.appendingPathComponent("finch.sqlite3") }

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: name, withExtension: "finch", subdirectory: "Fixtures/roundtrip")))
    }

    /// This run's staging folders. Not the whole root: the test host's own launch
    /// removes earlier runs' folders in the background, while these tests run.
    private func staged() -> Set<String> {
        let root = FinchStore.importStagingRoot
        return Set(((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.hasPrefix(FinchStore.stagingRun + "-") })
    }

    /// A pack a newer finch exported: refused before the audit.
    private func tooNewPack() throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("too-new-\(UUID().uuidString).sqlite3")
        defer { for s in ["", "-wal", "-shm", "-journal"] { try? FileManager.default.removeItem(atPath: url.path + s) } }
        try RefusedLedgerSeed.plant(.needsNewerApp, at: url)
        return try Pack.build(.init(
            dbBytes: try Data(contentsOf: url),
            meta: .init(appVersion: "9", schemaVersion: RefusedLedgerSeed.tooNewVersion,
                        exportedAt: "2099-01-01T00:00:00Z", exportedFrom: nil, rowCounts: [:],
                        packFormatVersion: "2"))).bytes
    }

    /// A pack whose database SQLite can't open: fails as a migration failure.
    private func unmigratablePack() throws -> Data {
        try Pack.build(.init(dbBytes: Data(repeating: 0x42, count: 8192),
                             meta: .init(appVersion: "9", schemaVersion: Schema.version,
                                         exportedAt: "2099-01-01T00:00:00Z", exportedFrom: nil,
                                         rowCounts: [:]))).bytes
    }

    /// A store with the sample ledger live, then the dirty pack rejected by the audit
    /// and held. Returns the held pack's staging folder.
    private func storeHoldingARejectedPack() async throws -> (FinchStore, held: URL) {
        let store = FinchStore()
        try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true)
        do {
            try await store.loadPack(from: try fixture("dirty"), confirmOverwrite: true)
            XCTFail("expected the audit gate to stop the import")
        } catch PackError.auditFailed {}
        let held = try XCTUnwrap(store.pendingRejected, "the rejected pack is held").stagedDB
        return (store, held.deletingLastPathComponent())
    }

    /// Force import swaps nothing, and says so: the same connection, the same file.
    private func assertForceImportSwapsNothing(_ store: FinchStore,
                                               file: StaticString = #filePath, line: UInt = #line) throws {
        let q = store.dbQueue
        let before = FileManager.default.contents(atPath: live.path)
        XCTAssertThrowsError(try store.forceImportCurrentPack(), file: file, line: line) {
            XCTAssertEqual($0 as? FinchStore.NothingToForce, FinchStore.NothingToForce(), file: file, line: line)
        }
        XCTAssertTrue(store.dbQueue === q, "the live connection is the same", file: file, line: line)
        XCTAssertEqual(FileManager.default.contents(atPath: live.path), before, "the live file is untouched",
                       file: file, line: line)
    }

    // MARK: - The held pack

    func test_aRejectedPackFollowedByNothingIsStillOffered() async throws {
        let before = staged()
        let (store, held) = try await storeHoldingARejectedPack()
        XCTAssertTrue(FileManager.default.fileExists(atPath: held.path), "its staging folder is kept")
        XCTAssertEqual(staged().subtracting(before), [held.lastPathComponent])

        try store.forceImportCurrentPack()

        XCTAssertEqual(store.auditProblems.isEmpty, false, "the rejected pack was forced in, problems and all")
        XCTAssertNil(store.pendingRejected)
        XCTAssertEqual(staged(), before)
    }

    /// The issue's case: pack A rejected by the audit, then pack B refused as too new.
    func test_aPackRefusedAsTooNewLetsTheEarlierRejectedPackGo() async throws {
        let before = staged()
        let (store, held) = try await storeHoldingARejectedPack()

        do {
            try await store.loadPack(from: try tooNewPack(), confirmOverwrite: true)
            XCTFail("expected the import to be refused")
        } catch let e as ImportRefused {
            XCTAssertEqual(e.refusal, .needsNewerApp(floor: RefusedLedgerSeed.tooNewVersion))
        }

        XCTAssertNil(store.pendingRejected, "Force import is no longer offered")
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.path), "the held pack's folder is removed")
        XCTAssertEqual(staged(), before)
        try assertForceImportSwapsNothing(store)
    }

    func test_aPackThatCantBeMigratedLetsTheEarlierRejectedPackGo() async throws {
        let before = staged()
        let (store, held) = try await storeHoldingARejectedPack()

        do {
            try await store.loadPack(from: try unmigratablePack(), confirmOverwrite: true)
            XCTFail("expected the import to fail")
        } catch {
            guard case PackError.migrationFailed = error else { return XCTFail("\(error)") }
        }

        XCTAssertNil(store.pendingRejected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.path))
        XCTAssertEqual(staged(), before)
        try assertForceImportSwapsNothing(store)
    }

    func test_aFileThatIsntAPackLetsTheEarlierRejectedPackGo() async throws {
        let before = staged()
        let (store, held) = try await storeHoldingARejectedPack()

        do {
            try await store.loadPack(from: Data("not a pack".utf8), confirmOverwrite: true)
            XCTFail("expected the import to fail")
        } catch {}

        XCTAssertNil(store.pendingRejected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.path))
        XCTAssertEqual(staged(), before)
        try assertForceImportSwapsNothing(store)
    }

    /// A clean import already let the held pack go, but left its staging folder.
    func test_aCleanImportLetsTheEarlierRejectedPackGo_folderAndAll() async throws {
        let before = staged()
        let (store, held) = try await storeHoldingARejectedPack()

        try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true)

        XCTAssertNil(store.pendingRejected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.path))
        XCTAssertEqual(staged(), before)
    }

    /// A second rejected pack is the one held; the first one's folder goes.
    func test_aSecondRejectedPackIsTheOneHeld() async throws {
        let before = staged()
        let (store, first) = try await storeHoldingARejectedPack()

        do {
            try await store.loadPack(from: try fixture("dirty"), confirmOverwrite: true)
            XCTFail("expected the audit gate to stop the import")
        } catch PackError.auditFailed {}

        let second = try XCTUnwrap(store.pendingRejected).stagedDB.deletingLastPathComponent()
        XCTAssertNotEqual(second, first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertEqual(staged().subtracting(before), [second.lastPathComponent])
        try store.forceImportCurrentPack()
        XCTAssertEqual(staged(), before)
    }

    /// The held pack goes when the import starts, not when it fails: while an import
    /// runs, there is nothing to force.
    func test_theHeldPackGoesWhenAnImportStarts() async throws {
        let (store, _) = try await storeHoldingARejectedPack()
        var heldWhenStarted: [Bool] = []
        let c = store.$isImporting.sink { [unowned store] importing in
            if importing { heldWhenStarted.append(store.pendingRejected != nil) }
        }
        defer { c.cancel() }

        try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true)

        XCTAssertEqual(heldWhenStarted, [false])
    }

    // MARK: - A restore or import whose bytes can't be read

    /// Nothing held any more, and its folder gone.
    private func assertLetGo(_ store: FinchStore, _ held: URL, staged before: Set<String>,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(store.pendingRejected, "Force import is no longer offered", file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.path), "the held pack's folder is removed",
                       file: file, line: line)
        XCTAssertEqual(staged(), before, file: file, line: line)
    }

    private func missingBackup(onDevice: Bool) -> BackupEntry {
        BackupEntry(name: "finch-20000101-000000-\(UUID().uuidString).finch", date: Date(), size: 0,
                    onDevice: onDevice, inICloud: !onDevice, downloaded: onDevice)
    }

    private var missingKeptCopy: UnopenedCopies.Copy {
        UnopenedCopies.Copy(name: UnopenedCopies.prefix + "20000101T000000000Z", keptAt: Date(), size: 0)
    }

    /// The issue's "starting any import": a restore starts once Face ID passes, before
    /// its bytes are read, so one that can't read them has still started.
    func test_aBackupOnThisDeviceThatCantBeReadLetsTheHeldPackGo() async throws {
        let before = staged()
        let (store, held) = try await storeHoldingARejectedPack()
        let data = await store.restoreBytes(of: missingBackup(onDevice: true))
        XCTAssertNil(data)
        assertLetGo(store, held, staged: before)
    }

    func test_aBackupInTheFolderThatCantBeReadLetsTheHeldPackGo() async throws {
        let before = staged()
        let (store, held) = try await storeHoldingARejectedPack()
        let data = await store.restoreBytes(of: missingBackup(onDevice: false))
        XCTAssertNil(data)
        assertLetGo(store, held, staged: before)
    }

    func test_aKeptCopyThatCantBePackedLetsTheHeldPackGo() async throws {
        let before = staged()
        let (store, held) = try await storeHoldingARejectedPack()
        do {
            _ = try await store.keptCopyRestoreBytes(missingKeptCopy)
            XCTFail("expected the copy not to be found")
        } catch is UnopenedCopies.NotAKeptCopy {}
        assertLetGo(store, held, staged: before)
    }

    func test_aPickedFileThatCantBeReadLetsTheHeldPackGo() async throws {
        let before = staged()
        let (store, held) = try await storeHoldingARejectedPack()
        XCTAssertNil(store.importFileBytes(at: URL(fileURLWithPath: "/nowhere/\(UUID().uuidString).finch")))
        assertLetGo(store, held, staged: before)
    }

    /// Exporting a kept copy isn't an import: the held pack stays.
    func test_exportingAKeptCopyKeepsTheHeldPack() async throws {
        let (store, held) = try await storeHoldingARejectedPack()
        do { _ = try await store.keptCopyPack(missingKeptCopy) } catch {}
        XCTAssertNotNil(store.pendingRejected)
        XCTAssertTrue(FileManager.default.fileExists(atPath: held.path))
        try store.forceImportCurrentPack()   // and leaves nothing staged
    }

    /// The Backups screen, end to end: Face ID (none on the simulator), then the read.
    private func backupsScreen(_ store: FinchStore) -> (BackupsVC, UIWindow) {
        let vc = BackupsVC(store: store)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = vc
        window.makeKeyAndVisible()
        return (vc, window)
    }

    func test_theBackupsScreensRestoreOfABackupThatCantBeReadLetsTheHeldPackGo() async throws {
        let before = staged()
        let (store, held) = try await storeHoldingARejectedPack()
        let (vc, window) = backupsScreen(store)
        defer { vc.dismiss(animated: false); window.isHidden = true }

        await vc.restore(missingBackup(onDevice: true))

        assertLetGo(store, held, staged: before)
        XCTAssertEqual((vc.presentedViewController as? UIAlertController)?.message,
                       "Couldn't read that backup — it may still be downloading from iCloud.")
    }

    func test_theBackupsScreensRestoreOfAKeptCopyThatCantBePackedLetsTheHeldPackGo() async throws {
        let before = staged()
        let (store, held) = try await storeHoldingARejectedPack()
        let (vc, window) = backupsScreen(store)
        defer { vc.dismiss(animated: false); window.isHidden = true }

        await vc.restore(missingKeptCopy)

        assertLetGo(store, held, staged: before)
        XCTAssertEqual((vc.presentedViewController as? UIAlertController)?.title, "Restore failed")
    }

    // MARK: - Imports that overlap

    /// Waits, without blocking the main actor, until `store` is importing.
    private func untilImporting(_ store: FinchStore) async throws {
        var tries = 0
        while !store.isImporting, tries < 2000 { await Task.yield(); tries += 1 }
        XCTAssertTrue(store.isImporting, "the import started")
    }

    /// A pack staged and held as a rejected import holds it, outside any import.
    private func holdARejectedPack(_ store: FinchStore) throws -> URL {
        let pack = try FinchStore.stage(try fixture("dirty"))
        store.pendingRejected = .init(stagedDB: pack.dbPath, stagedAttachments: pack.attachmentsDir,
                                      problems: pack.problems)
        return pack.dbPath.deletingLastPathComponent()
    }

    /// Import B is staging when A's rejection lands; B then swaps in. The swap lets
    /// A's pack go, folder and all.
    func test_anImportThatSwapsInLetsGoOfARejectionThatLandedWhileItStaged() async throws {
        let store = FinchStore()
        try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true)
        let before = staged()
        let b = Task { try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true) }
        try await untilImporting(store)
        // The main actor is this test's until the next await, so B can't finish first.
        let a = try holdARejectedPack(store)

        try await b.value

        XCTAssertNil(store.pendingRejected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path), "A's folder is removed")
        XCTAssertEqual(staged(), before)
    }

    /// Import B is staging when A's rejection lands; B is rejected too. B's pack is
    /// the one held, and A's folder goes.
    func test_aRejectedImportReplacesARejectionThatLandedWhileItStaged() async throws {
        let store = FinchStore()
        try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true)
        let before = staged()
        let b = Task { try await store.loadPack(from: try fixture("dirty"), confirmOverwrite: true) }
        try await untilImporting(store)
        let a = try holdARejectedPack(store)

        do { try await b.value; XCTFail("expected the audit gate to stop B") } catch PackError.auditFailed {}

        let held = try XCTUnwrap(store.pendingRejected).stagedDB.deletingLastPathComponent()
        XCTAssertNotEqual(held, a)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path), "A's folder is removed")
        XCTAssertEqual(staged().subtracting(before), [held.lastPathComponent])
        try store.forceImportCurrentPack()
        XCTAssertEqual(staged(), before)
    }

    /// Two real imports at once, both rejected: one pack is held, and only its folder
    /// is left. The run proves they overlapped: both had started before either was held.
    func test_twoOverlappingRejectedImportsLeaveOnlyTheHeldPacksFolder() async throws {
        let store = FinchStore()
        try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true)
        let before = staged()
        var events: [String] = []
        let starts = store.$isImporting.sink { if $0 { events.append("start") } }
        let holds = store.$pendingRejected.sink { if $0 != nil { events.append("held") } }
        defer { starts.cancel(); holds.cancel() }

        let dirty = try fixture("dirty")
        async let a: Void = store.loadPack(from: dirty, confirmOverwrite: true)
        async let b: Void = store.loadPack(from: dirty, confirmOverwrite: true)
        _ = try? await a
        _ = try? await b

        XCTAssertEqual(Array(events.prefix(2)), ["start", "start"], "both started before either was held: \(events)")
        let held = try XCTUnwrap(store.pendingRejected).stagedDB.deletingLastPathComponent()
        XCTAssertEqual(staged().subtracting(before), [held.lastPathComponent])
        try store.forceImportCurrentPack()
        XCTAssertEqual(staged(), before)
    }

    // MARK: - Force import with nothing held

    private static let noLongerAvailable = "This import is no longer available. Import the file again to try it."

    func test_forceImportWithNothingHeldSaysSo() async throws {
        let (store, _) = try await storeHoldingARejectedPack()
        XCTAssertNil(store.importFileBytes(at: URL(fileURLWithPath: "/nowhere/x.finch")))   // a later import

        try assertForceImportSwapsNothing(store)
        XCTAssertEqual(RestoreWording.failure(FinchStore.NothingToForce()), Self.noLongerAvailable)
        XCTAssertEqual(FinchStore.NothingToForce().localizedDescription, Self.noLongerAvailable)
    }

    func test_theNothingHeldMessageHasChinese() throws {
        let path = try XCTUnwrap(Bundle.main.path(forResource: "zh-Hans", ofType: "lproj"))
        let bundle = try XCTUnwrap(Bundle(path: path))
        XCTAssertEqual(bundle.localizedString(forKey: Self.noLongerAvailable, value: nil, table: nil),
                       "此导入已不可用。请重新导入该文件再试。")
    }

    /// The pack went while Force import's confirmation was open: the screen says so,
    /// and nothing is replaced.
    func test_theAboutScreenSaysSoWhenThePackWentWhileItsConfirmationWasOpen() async throws {
        let (store, _) = try await storeHoldingARejectedPack()
        let vc = AboutSettingsVC(store: store)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = vc
        window.makeKeyAndVisible()
        defer { vc.dismiss(animated: false); window.isHidden = true }
        let q = store.dbQueue
        let before = FileManager.default.contents(atPath: live.path)
        XCTAssertNil(store.importFileBytes(at: URL(fileURLWithPath: "/nowhere/x.finch")))   // a later import

        await vc.forceImportConfirmed()

        let alert = try XCTUnwrap(vc.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.title, "Import failed")
        XCTAssertEqual(alert.message, Self.noLongerAvailable)
        XCTAssertTrue(store.dbQueue === q)
        XCTAssertEqual(FileManager.default.contents(atPath: live.path), before)
    }

    // MARK: - The About screen

    private func sections(_ vc: AboutSettingsVC) -> [AboutSettingsVC.SectionID] {
        vc.dataSource.snapshot().sectionIdentifiers
    }

    func test_theAboutScreenOffersForceImportOnlyWhileAPackIsHeld() async throws {
        let store = FinchStore()
        try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true)
        let vc = AboutSettingsVC(store: store)
        vc.loadViewIfNeeded()
        XCTAssertFalse(sections(vc).contains(.forceImport), "nothing is held")

        do {
            try await store.loadPack(from: try fixture("dirty"), confirmOverwrite: true)
            XCTFail("expected the audit gate to stop the import")
        } catch PackError.auditFailed {}
        try await Task.sleep(for: .milliseconds(200))   // lets the coalesced rebuild run
        XCTAssertTrue(sections(vc).contains(.forceImport), "the rejected pack is offered")
        XCTAssertEqual(vc.dataSource.snapshot().itemIdentifiers(inSection: .forceImport),
                       [AboutSettingsVC.forceImportID])

        do {
            try await store.loadPack(from: try tooNewPack(), confirmOverwrite: true)
            XCTFail("expected the import to be refused")
        } catch is ImportRefused {}
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(sections(vc).contains(.forceImport), "a later refused import took it away")
    }

    /// The screen follows the held pack itself, not whatever else an import happens
    /// to change on the way.
    func test_theScreenFollowsTheHeldPackItself() async throws {
        let store = FinchStore()
        try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true)
        let vc = AboutSettingsVC(store: store)
        vc.loadViewIfNeeded()
        defer { store.pendingRejected = nil }

        store.pendingRejected = .init(stagedDB: URL(fileURLWithPath: "/nowhere/finch.sqlite3"),
                                      stagedAttachments: nil, problems: [])
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(sections(vc).contains(.forceImport))

        store.pendingRejected = nil
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(sections(vc).contains(.forceImport))
    }

    /// Force import lets the pack go too, so the row goes with it.
    func test_theRowGoesOnceThePackIsForcedIn() async throws {
        let (store, _) = try await storeHoldingARejectedPack()
        let vc = AboutSettingsVC(store: store)
        vc.loadViewIfNeeded()
        XCTAssertTrue(sections(vc).contains(.forceImport))

        try store.forceImportCurrentPack()
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertFalse(sections(vc).contains(.forceImport))
    }
}
