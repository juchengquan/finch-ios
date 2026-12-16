import XCTest
import GRDB
@testable import FinchCore

/// The version probe (plans/2026-12-15-contract-and-versions-design.md §2.1): a
/// read-only look at a ledger before anything opens it for real.
///
/// The fixtures are shared with the web (`frontend/scripts/make-probe-fixtures.ts`
/// writes them), and `expected.json` beside them is what BOTH engines must answer
/// for each one; the web's `version-probe.test.ts` reads the same file.
final class VersionProbeTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("version-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Fixtures

    private static var fixtures: URL {
        get throws {
            // SwiftPM bundles `VersionProbe` as a resource of this target; the iOS
            // Xcode target (project.yml) as a folder reference in its own bundle.
            #if SWIFT_PACKAGE
            let bundle = Bundle.module
            #else
            let bundle = Bundle(for: VersionProbeTests.self)
            #endif
            return try XCTUnwrap(bundle.url(forResource: "VersionProbe", withExtension: nil))
        }
    }

    private static func expected() throws -> [String: Any] {
        let data = try Data(contentsOf: try fixtures.appendingPathComponent("expected.json"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// A fixture and its sidecars, copied into this test's own folder: a probe may
    /// recover a file, so the committed copy is never probed in place.
    private func copyFixture(_ name: String) throws -> URL {
        let fm = FileManager.default
        let to = dir.appendingPathComponent(name)
        for sfx in ["", "-journal", "-wal", "-shm"] {
            let from = try Self.fixtures.appendingPathComponent(name + sfx)
            if fm.fileExists(atPath: from.path) {
                try? fm.removeItem(atPath: to.path + sfx)
                try fm.copyItem(at: from, to: URL(fileURLWithPath: to.path + sfx))
            }
        }
        return to
    }

    /// The probe as the JSON shape `expected.json` uses.
    private func json(_ p: VersionProbe.Probe) -> NSDictionary {
        switch p {
        case .fresh: return ["kind": "fresh"]
        case .noLedger: return ["kind": "noLedger"]
        case .busy: return ["kind": "busy"]
        case .preDoubleEntry: return ["kind": "preDoubleEntry"]
        case .malformed(let reason): return ["kind": "malformed", "reason": reason.rawValue]
        case let .file(schema, contract, floor, freshVisit, lowered):
            return ["kind": "file", "schema": schema, "contract": contract ?? NSNull(),
                    "floor": floor, "freshVisit": freshVisit, "lowered": lowered]
        }
    }

    private func json(_ a: VersionProbe.Admission) -> NSDictionary {
        switch a {
        case .admit: return ["admit": true]
        case .refuse(.needsNewerApp(let floor)): return ["refuse": "needsNewerApp", "floor": floor]
        case .refuse(let r): return ["refuse": r.name]
        }
    }

    /// expected.json's answers hold for any reader from `readersFrom` up to, not including,
    /// `readersBelow` (the too-new fixtures are stamped at a version no build reads).
    func test_theFixturesAnswersHoldForThisBuild() throws {
        let from = try XCTUnwrap(try Self.expected()["readersFrom"] as? String)
        let below = try XCTUnwrap(try Self.expected()["readersBelow"] as? String)
        XCTAssertEqual(from, Schema.frozenVersion)
        XCTAssertTrue(Schema.version >= from && Schema.version < below)
    }

    func test_eachFixtureDatabase_theSameProbeAndAdmissionAsTheWeb() throws {
        let databases = try XCTUnwrap(try Self.expected()["databases"] as? [String: [String: Any]])
        // Every fixture database has an answer, and every answer a fixture.
        let onDisk = try FileManager.default.contentsOfDirectory(atPath: try Self.fixtures.path)
            .filter { $0.hasSuffix(".sqlite3") }
        XCTAssertEqual(Set(databases.keys), Set(onDisk))
        for (name, want) in databases.sorted(by: { $0.key < $1.key }) {
            for purpose in [VersionProbe.Purpose.live, .import] {
                let file = try copyFixture(name)
                let got = try VersionProbe.probe(at: file, purpose: purpose)
                XCTAssertEqual(json(got), want["probe"] as? NSDictionary, "\(name), \(purpose)")
                XCTAssertEqual(json(VersionProbe.admit(got)), want["admit"] as? NSDictionary, "\(name), \(purpose)")
                for sfx in ["", "-journal", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + sfx) }
            }
        }
    }

    func test_eachFixturePack_parsesAndItsDatabaseProbesAsAnImport() throws {
        let packs = try XCTUnwrap(try Self.expected()["packs"] as? [String: [String: Any]])
        let onDisk = try FileManager.default.contentsOfDirectory(atPath: try Self.fixtures.path)
            .filter { $0.hasSuffix(".finch") }
        XCTAssertEqual(Set(packs.keys), Set(onDisk))
        for (name, want) in packs.sorted(by: { $0.key < $1.key }) {
            let parsed = try Pack.parse(try Data(contentsOf: try Self.fixtures.appendingPathComponent(name)))
            XCTAssertEqual(parsed.manifest.packFormatVersion, want["packFormatVersion"] as? String, name)
            XCTAssertEqual(parsed.manifest.minReaderVersion, want["minReaderVersion"] as? String, name)
            let extracted = try Pack.extract(parsed, to: dir.appendingPathComponent("staged-\(name)"))
            let got = try VersionProbe.probe(at: extracted.dbPath, purpose: .import)
            XCTAssertEqual(json(got), want["probeImport"] as? NSDictionary, name)
            XCTAssertEqual(json(VersionProbe.admit(got, manifest: parsed.manifest)),
                           want["admitWithManifest"] as? NSDictionary, name)
        }
    }

    // MARK: - A hot journal

    func test_hotJournal_isTheCrashCase_unreadableReadOnly() throws {
        let file = try copyFixture("hot-journal.sqlite3")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path + "-journal"))
        var config = Configuration()
        config.readonly = true
        XCTAssertThrowsError(try DatabaseQueue(path: file.path, configuration: config).read {
            try String.fetchOne($0, sql: "SELECT schema_version FROM db_metadata")
        }) { error in
            XCTAssertEqual((error as? DatabaseError)?.extendedResultCode.rawValue, 776, "\(error)")
        }
    }

    func test_hotJournal_isRecoveredThenProbed_onlyCommittedRowsRemain() throws {
        let file = try copyFixture("hot-journal.sqlite3")
        let got = try VersionProbe.probe(at: file, purpose: .live)
        XCTAssertEqual(got, .file(schema: Schema.frozenVersion, contract: nil, floor: Schema.frozenVersion,
                                  freshVisit: false, lowered: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + "-journal"))
        var config = Configuration()
        config.readonly = true
        let rows = try DatabaseQueue(path: file.path, configuration: config).read {
            try String.fetchAll($0, sql: "SELECT v FROM committed_rows ORDER BY id")
        }
        XCTAssertEqual(rows.count, 2000)
        XCTAssertTrue(rows.allSatisfy { $0.hasPrefix("committed-") && !$0.hasSuffix("-twice") })
    }

    func test_hotJournal_theRecoveryOpenRunsNoPragmaAndNoMigration() throws {
        let file = try copyFixture("hot-journal.sqlite3")
        _ = try VersionProbe.probe(at: file, purpose: .live)
        var config = Configuration()
        config.readonly = true
        try DatabaseQueue(path: file.path, configuration: config).read { db in
            // Still a rollback-journal file: nothing switched it to WAL.
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA journal_mode"), "delete")
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA user_version"), 0)
            // The writer's two tables, and nothing a migration or seed adds
            // (no grdb_migrations, no schema).
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master ORDER BY name"),
                           ["committed_rows", "db_metadata"])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + "-wal"))
    }

    // MARK: - Files that are not ledgers yet

    func test_missingFile_isFreshWhenLive_noLedgerWhenImported() throws {
        let file = dir.appendingPathComponent("missing.sqlite3")
        XCTAssertEqual(try VersionProbe.probe(at: file, purpose: .live), .fresh)
        XCTAssertEqual(try VersionProbe.probe(at: file, purpose: .import), .noLedger)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(VersionProbe.admit(.fresh), .admit)
        XCTAssertEqual(VersionProbe.admit(.noLedger), .refuse(.noLedger))
    }

    func test_emptyFile_isTheSame() throws {
        let file = dir.appendingPathComponent("empty.sqlite3")
        try Data().write(to: file)
        XCTAssertEqual(try VersionProbe.probe(at: file, purpose: .live), .fresh)
        XCTAssertEqual(try VersionProbe.probe(at: file, purpose: .import), .noLedger)
    }

    // MARK: - Reading without writing

    func test_aProbeLeavesALedgerByteForByteAsItWas() throws {
        let file = try copyFixture("frozen.sqlite3")
        let before = try Data(contentsOf: file)
        _ = try VersionProbe.probe(at: file, purpose: .live)
        XCTAssertEqual(try Data(contentsOf: file), before)
        for sfx in ["-journal", "-wal"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + sfx), sfx)
        }
    }

    // MARK: - Busy

    func test_aLedgerAnotherConnectionHolds_isBusyNotMalformed_andRefused() throws {
        let file = try copyFixture("frozen.sqlite3")
        // The holder keeps its transaction open across accesses, which GRDB refuses
        // unless told it is on purpose.
        var holding = Configuration()
        holding.allowsUnsafeTransactions = true
        let holder = try DatabaseQueue(path: file.path, configuration: holding)
        try holder.writeWithoutTransaction { db in
            try db.execute(sql: "BEGIN EXCLUSIVE")
            try db.execute(sql: "UPDATE db_metadata SET app_version = 'held'")
        }
        defer { try? holder.writeWithoutTransaction { try $0.execute(sql: "ROLLBACK") } }
        let got = try VersionProbe.probe(at: file, purpose: .live, busyTimeout: 0.05)
        XCTAssertEqual(got, .busy)
        XCTAssertEqual(VersionProbe.admit(got), .refuse(.busy))
    }

    func test_theDefaultWaitIsFiveSeconds() {
        XCTAssertEqual(VersionProbe.busyTimeout, 5)
    }

    // MARK: - The recovery open

    func test_recoveryOpen_runsOn776_264_and14Only() {
        for code: Int32 in [776, 264, 14] {
            XCTAssertTrue(VersionProbe.needsRecoveryOpen(DatabaseError(resultCode: ResultCode(rawValue: code))), "\(code)")
        }
        // SQLITE_BUSY, SQLITE_NOTADB, SQLITE_CORRUPT, SQLITE_READONLY.
        for code: Int32 in [5, 26, 11, 8] {
            XCTAssertFalse(VersionProbe.needsRecoveryOpen(DatabaseError(resultCode: ResultCode(rawValue: code))), "\(code)")
        }
        XCTAssertFalse(VersionProbe.needsRecoveryOpen(CocoaError(.fileReadUnknown)))
    }

    func test_aSecondFailure_isMalformedCannotOpen() throws {
        // A hot journal in a folder nothing can write to: read-only it fails with
        // 776, and the recovery open can't remove the journal (SQLITE_IOERR_DELETE).
        // The same on GRDB, bun:sqlite and better-sqlite3.
        let fm = FileManager.default
        let ro = dir.appendingPathComponent("read-only")
        try fm.createDirectory(at: ro, withIntermediateDirectories: true)
        for sfx in ["", "-journal"] {
            try fm.copyItem(at: try Self.fixtures.appendingPathComponent("hot-journal.sqlite3" + sfx),
                            to: ro.appendingPathComponent("hot.sqlite3" + sfx))
        }
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ro.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ro.path) }
        let got = try VersionProbe.probe(at: ro.appendingPathComponent("hot.sqlite3"), purpose: .live)
        XCTAssertEqual(got, .malformed(.cannotOpen))
        XCTAssertEqual(VersionProbe.admit(got), .refuse(.unreadableVersion))
    }

    func test_aPathThatIsNotAFile_isCannotOpen_beforeAnythingOpensIt() throws {
        let file = dir.appendingPathComponent("a-folder.sqlite3")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        for purpose in [VersionProbe.Purpose.live, .import] {
            XCTAssertEqual(try VersionProbe.probe(at: file, purpose: purpose), .malformed(.cannotOpen))
        }
    }

    /// The recovery open opens an existing file and never makes one: a ledger
    /// removed between the probe's check and this open must not come back empty.
    func test_theRecoveryOpen_neverCreatesAMissingFile() {
        let file = dir.appendingPathComponent("gone.sqlite3")
        XCTAssertThrowsError(try VersionProbe.recoveryOpen(file, busyTimeout: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func test_anyOtherFailure_propagates() throws {
        let file = dir.appendingPathComponent("not-sqlite.sqlite3")
        try Data("this is not a database, just text long enough to have a header".utf8).write(to: file)
        XCTAssertThrowsError(try VersionProbe.probe(at: file, purpose: .import))
    }

    // MARK: - admit

    private func file(_ floor: String) -> VersionProbe.Probe {
        .file(schema: floor, contract: nil, floor: floor, freshVisit: false, lowered: false)
    }

    func test_admit_aFloorAtOrBelowTheReaderVersion_refusesOneAbove() {
        XCTAssertEqual(VersionProbe.admit(file(Schema.frozenVersion)), .admit)
        XCTAssertEqual(VersionProbe.admit(file(Schema.version)), .admit)
        XCTAssertEqual(VersionProbe.admit(file("2026-10-19T00:00:01Z"), readerVersion: Schema.frozenVersion),
                       .refuse(.needsNewerApp(floor: "2026-10-19T00:00:01Z")))
        XCTAssertEqual(VersionProbe.admit(file("2026-10-19T00:00:01Z"), readerVersion: "2026-10-19T00:00:01Z"), .admit)
        XCTAssertEqual(VersionProbe.admit(file("2999-01-01T00:00:00Z")),
                       .refuse(.needsNewerApp(floor: "2999-01-01T00:00:00Z")))
    }

    func test_admit_theStricterOfTheDatabaseAndTheManifestWins() {
        XCTAssertEqual(VersionProbe.admit(file(Schema.frozenVersion), manifestMinReaderVersion: "2999-01-01T00:00:00Z"),
                       .refuse(.needsNewerApp(floor: "2999-01-01T00:00:00Z")))
        XCTAssertEqual(VersionProbe.admit(file("2999-01-01T00:00:00Z"), manifestMinReaderVersion: Schema.frozenVersion),
                       .refuse(.needsNewerApp(floor: "2999-01-01T00:00:00Z")))
    }

    func test_admit_aManifestFieldAbsentUnknownOrNotAVersion_makesNoClaim() {
        for m in [nil, "unknown", "7", "2027-01-10"] as [String?] {
            XCTAssertEqual(VersionProbe.admit(file(Schema.frozenVersion), manifestMinReaderVersion: m), .admit, "\(m ?? "nil")")
        }
    }

    func test_admit_loweredNeverRefusesOnItsOwn() {
        XCTAssertEqual(VersionProbe.admit(.file(schema: Schema.frozenVersion, contract: "2026-10-19T00:00:01Z",
                                                floor: Schema.frozenVersion, freshVisit: true, lowered: true)), .admit)
    }

    func test_admit_theOtherKinds() {
        XCTAssertEqual(VersionProbe.admit(.preDoubleEntry), .refuse(.predatesDoubleEntry))
        for reason in [VersionProbe.MalformedReason.cannotOpen, .unreadableVersion, .inconsistent] {
            XCTAssertEqual(VersionProbe.admit(.malformed(reason)), .refuse(.unreadableVersion))
        }
    }

    // MARK: - The pack format (§1.6)

    func test_packFormat_followsTheFloor() {
        XCTAssertEqual(VersionProbe.packFormat(for: file(Schema.frozenVersion)), "1")
        XCTAssertEqual(VersionProbe.packFormat(for: file("")), "1")
        XCTAssertEqual(VersionProbe.packFormat(for: file("2026-10-19T00:00:01Z")), "2")
        XCTAssertEqual(VersionProbe.packFormat(for: .malformed(.unreadableVersion)), "2")
        XCTAssertEqual(VersionProbe.packFormat(for: .preDoubleEntry), "2")
    }

    func test_isoVersion_isExactlyTheTimestampShape() {
        XCTAssertTrue(VersionProbe.isISOVersion("2026-10-19T00:00:00Z"))
        for bad in ["", "7", "2026-10-19", "2026-10-19T00:00:00", "2026-10-19T00:00:00.000Z",
                    "2026-10-19 00:00:00Z", "٢٠٢٦-10-19T00:00:00Z", " 2026-10-19T00:00:00Z"] {
            XCTAssertFalse(VersionProbe.isISOVersion(bad), bad)
        }
    }
}
