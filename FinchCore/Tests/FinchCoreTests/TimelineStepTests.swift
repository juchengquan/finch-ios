import XCTest
import GRDB
@testable import FinchCore

/// The contract step that gives every ledger its timeline
/// (plans/2026-12-15-contract-and-versions-design.md §7.1, §7.6). The web's
/// `timeline-step.test.ts` runs the same cases.
final class TimelineStepTests: XCTestCase {
    private let step = Step20261217T000000Z.version

    private var fixtureDir: URL {
        ContractFixtures.contract.appendingPathComponent("steps/20261217T000000Z/fixture")
    }

    private func before() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        let sql = try String(contentsOf: fixtureDir.appendingPathComponent("before.sql"), encoding: .utf8)
        try q.writeWithoutTransaction { db in
            try db.execute(sql: sql)
            try ContractShape.applyPragmas(db)
        }
        return q
    }

    private func meta(_ q: DatabaseQueue) throws -> Row {
        try q.read { try Row.fetchOne($0, sql: "SELECT * FROM db_metadata WHERE id = 1")! }
    }

    func test_raisesTheFloorToItself() {
        // A later step may raise the build's floor further; never below this one.
        XCTAssertGreaterThanOrEqual(Schema.version, step)
        XCTAssertGreaterThanOrEqual(Schema.minReaderVersion, step)
        XCTAssertEqual(ContractSteps.all.first { $0.version == step }?.minReaderVersion, step)
    }

    func test_onItsFixture_givesTheWebsAfterDump_byteForByte() throws {
        let q = try before()
        try ContractRunner.run(on: q, now: ContractShape.harnessNow,
                               instanceId: ContractShape.harnessInstanceId, appVersion: "test",
                               upTo: step)
        let want = try String(contentsOf: fixtureDir.appendingPathComponent("after.dump"), encoding: .utf8)
        XCTAssertTrue(try q.read { try ContractDump.dump($0) } == want,
                      "the step on fixture/before.sql must give fixture/after.dump (the web writes it)")
    }

    func test_aLedgerFromBeforeIt_startsANewTimeline_thatWarnsOnce() throws {
        let q = try before()
        XCTAssertEqual(try ContractRunner.run(on: q, now: ContractShape.harnessNow,
                                              instanceId: ContractShape.harnessInstanceId, appVersion: "test",
                                              upTo: step), [step])
        let m = try meta(q)
        XCTAssertEqual(m["instance_id"] as String?, ContractShape.harnessInstanceId)
        XCTAssertEqual(m["change_count"] as Int?, 0)
        XCTAssertEqual(m["lineage"] as String?, "{}")
        XCTAssertEqual(m["history_unknown"] as Int?, 1)
        XCTAssertEqual(m["min_reader_version"] as String?, step)
    }

    func test_aBrandNewLedger_getsItsOwnTimeline_withNoHistoryToWarnAbout() throws {
        let a = try DatabaseQueue(), b = try DatabaseQueue()
        try Migrations.runAll(on: a)
        try Migrations.runAll(on: b)
        let ma = try meta(a)
        let id = try XCTUnwrap(ma["instance_id"] as String?)
        XCTAssertNotNil(UUID(uuidString: id), "a UUID: \(id)")
        XCTAssertEqual(ma["change_count"] as Int?, 0)
        XCTAssertEqual(ma["lineage"] as String?, "{}")
        XCTAssertEqual(ma["history_unknown"] as Int?, 0)
        XCTAssertNotEqual(try meta(b)["instance_id"] as String?, id)
    }
}
