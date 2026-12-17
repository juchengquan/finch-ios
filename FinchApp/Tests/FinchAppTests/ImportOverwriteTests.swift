import XCTest
import GRDB
import FinchCore
@testable import FinchApp

/// The overwrite warning through FinchStore (plans/2026-12-15-contract-and-versions-design.md
/// §7.2, §7.4, §7.5): an import or restore is staged and judged before anything is backed up
/// or swapped; one that would lose the user's changes asks, and is refused without an answer.
/// Ambient writes (the rate updater, the starter and demo seeds) never make it ask.
@MainActor
final class ImportOverwriteTests: XCTestCase {

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: name, withExtension: "finch", subdirectory: "Fixtures/roundtrip")))
    }

    /// This run's staging folders (as ForceImportHeldPackTests reads them).
    private func staged() -> Set<String> {
        let root = FinchStore.importStagingRoot
        return Set(((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.hasPrefix(FinchStore.stagingRun + "-") })
    }

    private func count(_ store: FinchStore) throws -> Int {
        try XCTUnwrap(store.dbQueue).read { try Int.fetchOne($0, sql: "SELECT change_count FROM db_metadata")! }
    }

    private func tags(_ store: FinchStore, named name: String) throws -> Int {
        try XCTUnwrap(store.dbQueue).read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tags WHERE name = ?", arguments: [name])! }
    }

    /// The sample ledger live, on a timeline of its own with nothing counted yet.
    private func sampleLive() async throws -> FinchStore {
        let store = FinchStore()
        try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true)
        XCTAssertEqual(try count(store), 0)
        return store
    }

    private func userChange(_ store: FinchStore, _ name: String = "kept") throws {
        try store.apply(.createTag, Args(["ledgerId": .string(store.activeLedgerId), "name": .string(name)]))
    }

    func test_anImportThatWouldLoseChanges_isRefused_andNothingIsChangedOrLeftStaged() async throws {
        let store = try await sampleLive()
        try userChange(store)
        XCTAssertEqual(try count(store), 1)
        let before = staged()
        do {
            try await store.loadPack(from: try fixture("sample"))
            XCTFail("expected the overwrite warning")
        } catch let warning as FinchStore.OverwriteWarning {
            XCTAssertEqual(warning.count, 1)
            XCTAssertEqual(warning.errorDescription, "You'll lose 1 change made since this backup.")
        }
        XCTAssertEqual(try tags(store, named: "kept"), 1)
        XCTAssertEqual(try count(store), 1)
        XCTAssertEqual(staged(), before)
    }

    func test_stageImport_judgesItFirst_andDiscardLetsItGo() async throws {
        let store = try await sampleLive()
        try userChange(store, "one")
        try userChange(store, "two")
        let before = staged()
        let s = try await store.stageImport(from: try fixture("sample"))
        XCTAssertEqual(s.verdict, .warn(count: 2))
        XCTAssertEqual(staged().count, before.count + 1, "staged, not swapped")
        XCTAssertEqual(try tags(store, named: "one"), 1)
        store.discardImport(s)
        XCTAssertEqual(staged(), before)
    }

    func test_confirmed_goesLive_onANewTimelineHoldingThePacks() async throws {
        let store = try await sampleLive()
        let first = try await XCTUnwrap(store.dbQueue).read { try String.fetchOne($0, sql: "SELECT instance_id FROM db_metadata")! }
        try userChange(store)
        try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true)
        XCTAssertEqual(try tags(store, named: "kept"), 0)
        let row = try await XCTUnwrap(store.dbQueue).read { try Row.fetchOne($0, sql: "SELECT instance_id, change_count, history_unknown FROM db_metadata")! }
        XCTAssertNotEqual(row["instance_id"] as String?, first)
        XCTAssertEqual(row["change_count"] as Int?, 0)
        XCTAssertEqual(row["history_unknown"] as Int?, 0)
        // Holding nothing the pack lacks, the same import no longer asks.
        try await store.loadPack(from: try fixture("sample"))
    }

    func test_anAmbientBatch_isNotCounted_andTheImportDoesNotAsk() async throws {
        let store = try await sampleLive()
        let written = store.applyBatch([(.setExchangeRate, Args([
            "date": .string("2026-06-01"), "currency": .string("EUR"), "rate": .double(0.9), "source": .string("ECB")]))],
                                       origin: .ambient)
        XCTAssertEqual(written, 1)
        XCTAssertEqual(try count(store), 0)
        try await store.loadPack(from: try fixture("sample"))
    }

    func test_theRateUpdater_writesAsAmbient() async throws {
        let stamp = UserDefaults.standard.object(forKey: RateAutoUpdater.stampKey)
        defer { UserDefaults.standard.set(stamp, forKey: RateAutoUpdater.stampKey) }
        let store = try await sampleLive()
        try store.apply(.setTrackedCurrencies, Args(["codes": .array([.string("EUR"), .string("JPY")])]))
        let before = try count(store)
        let day = "2026-06-01"
        let provider: RateAutoUpdater.Transport = { req in
            guard req.url?.host?.contains("frankfurter") == true else { return nil }
            return (Data(#"[{"date":"\#(day)","base":"USD","quote":"EUR","rate":0.8},{"date":"\#(day)","base":"USD","quote":"JPY","rate":160}]"#.utf8), 200)
        }
        let outcome = await RateAutoUpdater.refresh(store: store, transport: provider)
        XCTAssertEqual(outcome, .updated(written: 2, kept: 0))
        XCTAssertEqual(try count(store), before)
    }

    func test_forceImport_oneConfirmationSaysBothWarnings() async throws {
        let store = try await sampleLive()
        XCTAssertNil(store.forceImportOverwriteVerdict, "nothing held")
        try userChange(store)
        do {
            try await store.loadPack(from: try fixture("dirty"))
            XCTFail("expected the audit gate")
        } catch PackError.auditFailed {}
        XCTAssertEqual(store.forceImportOverwriteVerdict, .warn(count: 1))
        XCTAssertEqual(RestoreWording.forceImportMessage(overwrite: store.forceImportOverwriteVerdict),
                       "This replaces your live database with the audit-rejected pack and cannot be undone. You'll lose 1 change made since this backup.")
        XCTAssertEqual(RestoreWording.forceImportMessage(overwrite: .ok),
                       "This replaces your live database with the audit-rejected pack and cannot be undone.")
        store.dropPendingRejected()
    }

    func test_theStarterAndDemoSeeds_areNotTheUsersChanges() throws {
        for seed in ["starter", "demo"] {
            let q = try DatabaseQueue()
            try Migrations.runAll(on: q)
            if seed == "starter" { try FinchStore().seedMinimalStarter(q) } else { try SimulatorDemoSeed.seed(q) }
            XCTAssertGreaterThan(try q.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM accounts")! }, 0, seed)
            XCTAssertEqual(try q.read { try Int.fetchOne($0, sql: "SELECT change_count FROM db_metadata")! }, 0, seed)
        }
    }

    /// A ledger that isn't open for another reason (a failed swap whose reopen failed too)
    /// is not one this build refused or holds: no copy of it would be kept on replace, so
    /// the import must ask, without a count, never go ahead as rule 1.
    func test_noOpenDatabase_thatWasNotRefused_warnsWithoutACount() async throws {
        let store = try await sampleLive()
        store.dbQueue = nil
        XCTAssertFalse(store.liveFileUnopened)
        let s = try await store.stageImport(from: try fixture("sample"))
        XCTAssertEqual(s.verdict, .warn(count: nil))
        store.discardImport(s)
    }

    /// A ledger this build refused or holds is replaced without asking: a copy is kept (rule 1).
    func test_aRefusedLedger_isReplacedWithoutAsking() async throws {
        let store = try await sampleLive()
        try userChange(store)
        store.liveFileUnopened = true
        let s = try await store.stageImport(from: try fixture("sample"))
        XCTAssertEqual(s.verdict, .ok)
        store.discardImport(s)
        store.liveFileUnopened = false
    }

    func test_theWarningsWords() {
        XCTAssertEqual(RestoreWording.overwriteMessage(count: 4), "You'll lose 4 changes made since this backup.")
        XCTAssertEqual(RestoreWording.overwriteMessage(count: nil),
                       "This ledger may have changes this backup doesn't have, and you'd lose them.")
        XCTAssertEqual(RestoreWording.failure(FinchStore.OverwriteWarning(count: 2)), "You'll lose 2 changes made since this backup.")
    }
}
