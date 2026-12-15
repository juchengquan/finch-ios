import GRDB
import XCTest
@testable import FinchCore

/// The per-step shape harness on every committed era, FinchCore side
/// (plans/2026-12-15-contract-and-versions-design.md §5.1.1, §5.3). It runs on BOTH
/// post-frozen states of each era (the web's and FinchCore's) and compares with the
/// manifest the web wrote, so the steps, the dump and the re-derive are equal across the
/// engines. The freshness of the committed iOS post-frozen files is `swift run contract-eras --check`.
final class ContractErasTests: XCTestCase {
    private let regenerate = "cd ios && swift run contract-eras; cd frontend && bun scripts/write-contract-fixtures.ts"

    func testEveryCommittedEraKeepsTheRulesAndMatchesTheManifest() throws {
        let manifest = try XCTUnwrap(ContractFixtures.json("fixtures/eras/manifest.json") as? [String: Any])
        let eras = try XCTUnwrap(manifest["eras"] as? [String: Any])
        let names = try ContractEras.eraNames(in: ContractFixtures.eras)
        XCTAssertGreaterThanOrEqual(names.count, 9)
        XCTAssertEqual(Set(eras.keys), Set(names))
        XCTAssertEqual(manifest["now"] as? String, ContractShape.harnessNow)
        XCTAssertEqual(manifest["instance_id"] as? String, ContractShape.harnessInstanceId)
        for era in names {
            for kind in ContractEras.postFrozenKinds {
                let file = ContractFixtures.eras.appendingPathComponent("\(era).\(kind).sqlite3")
                let result = try ContractEras.runHarness(postFrozen: file)
                XCTAssertEqual(result.problems, [], "\(era) \(kind)")
                let want = try XCTUnwrap((eras[era] as? [String: Any])?[kind] as? [String: [String: String]], "\(era) \(kind)")
                XCTAssertEqual(Set(result.versions.keys), Set([Schema.frozenVersion] + ContractSteps.all.map(\.version)))
                for (v, h) in result.versions {
                    XCTAssertEqual(h.dump, want[v]?["dump"], "\(era) \(kind) \(v) dump; \(regenerate)")
                    XCTAssertEqual(h.rederive, want[v]?["rederive"], "\(era) \(kind) \(v) re-derive; \(regenerate)")
                }
                let committed = try ContractFixtures.text("fixtures/eras/\(era).\(kind).after.dump")
                XCTAssertTrue(result.finalDump == committed, "\(era).\(kind).after.dump differs from FinchCore's dump; \(regenerate)")
            }
        }
    }

    /// A pending row's pending_kind depends on "today"; dated before 2000 or after 2090 it
    /// is the same whatever day the tests run (§5.3).
    func testEveryPendingRowIsDatedOutsideTheTestWindow() throws {
        for era in try ContractEras.eraNames(in: ContractFixtures.eras) {
            for suffix in ["", ".web-post-frozen", ".ios-post-frozen"] {
                let file = ContractFixtures.eras.appendingPathComponent("\(era)\(suffix).sqlite3")
                var config = Configuration()
                config.readonly = true
                let q = try DatabaseQueue(path: file.path, configuration: config)
                let inside = try q.read {
                    try String.fetchAll($0, sql: """
                        SELECT id || ' ' || date FROM entries
                         WHERE status = 'pending' AND date >= '2000-01-01' AND date <= '2090-12-31'
                        """)
                }
                try q.close()
                XCTAssertEqual(inside, [], file.lastPathComponent)
            }
        }
    }

    // The harness itself, on hand-made steps (the contract has none yet), as the web's
    // contract-eras.test.ts does.
    private let v1 = "2027-01-10T00:00:00Z"
    private let v2 = "2027-02-01T00:00:00Z"
    /// A first step must give db_metadata the columns the stamp writes, as `B` will.
    private let meta = "ALTER TABLE db_metadata ADD COLUMN contract_version TEXT; ALTER TABLE db_metadata ADD COLUMN min_reader_version TEXT;"
    private func sqlStep(_ v: String, _ sql: String) -> ContractStep {
        ContractStep(version: v, minReaderVersion: v, foreignKeysOff: false, legacyAlterTable: false, summary: "test", body: .sql(sql))
    }
    private func eraR(_ kind: String) -> URL { ContractFixtures.eras.appendingPathComponent("web-2026-10-19.\(kind).sqlite3") }

    func testHarnessPassesStepsThatKeepTheRules() throws {
        let r = try ContractEras.runHarness(postFrozen: eraR("ios-post-frozen"), steps: [
            sqlStep(v1, "\(meta) ALTER TABLE budgets ADD COLUMN contract_test TEXT;"),
            sqlStep(v2, "CREATE INDEX idx_contract_test ON budgets(contract_test)"),
        ], paired: [:])
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(Set(r.versions.keys), [Schema.frozenVersion, v1, v2])
        XCTAssertNotEqual(r.versions[v1]?.dump, r.versions[Schema.frozenVersion]?.dump)
    }

    func testHarnessFailsAStepThatLeavesDrift() throws {
        let r = try ContractEras.runHarness(postFrozen: eraR("ios-post-frozen"), steps: [
            sqlStep(v1, "\(meta) UPDATE accounts SET current_balance = current_balance + 1;"),
        ], paired: [:])
        XCTAssertEqual(r.problems, ["\(v1): re-deriving D changed it (a step left drift a recovery would correct)"])
    }

    func testHarnessFailsAStepWhoseShapeDependsOnTheData() throws {
        let meta = self.meta
        let branchy: ContractPairedStep = { db, _, _ in
            try db.execute(sql: meta)
            if try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM entries") ?? 0 > 0 {
                try db.execute(sql: "CREATE INDEX idx_contract_test ON tags(name)")
            }
        }
        let step = ContractStep(version: v1, minReaderVersion: v1, foreignKeysOff: false, legacyAlterTable: false,
                                summary: "test", body: .paired)
        let r = try ContractEras.runHarness(postFrozen: eraR("ios-post-frozen"), steps: [step], paired: [v1: branchy])
        XCTAssertEqual(r.problems.sorted(), ["\(v1): D: unknown index idx_contract_test", "\(v1): R: unknown index idx_contract_test"])
    }

    func testBeforeTheBaselineUpgradeTheWebPostFrozenStateIsNotYetAtTheBaselineShape() throws {
        let r = try ContractEras.runHarness(postFrozen: eraR("web-post-frozen"), steps: [sqlStep(v1, meta)], paired: [:])
        XCTAssertTrue(r.problems.contains("\(v1): R: missing column entries.group_id"), "\(r.problems)")
    }

    func testHarnessFailsAStepThatChangesACountItDoesNotDeclare() throws {
        let sql = "\(meta) DELETE FROM exchange_rates WHERE currency = 'XTS';"
        let r = try ContractEras.runHarness(postFrozen: eraR("ios-post-frozen"), steps: [sqlStep(v1, sql)], paired: [:])
        XCTAssertEqual(r.problems.count, 1, "\(r.problems)")
        XCTAssertTrue(r.problems.first?.hasPrefix("\(v1): R: count exchange_rates went from ") ?? false, "\(r.problems)")
        let declared = ContractStep(version: v1, minReaderVersion: v1, foreignKeysOff: false, legacyAlterTable: false,
                                    summary: "test", changesCounts: ["exchange_rates"], body: .sql(sql))
        XCTAssertEqual(try ContractEras.runHarness(postFrozen: eraR("ios-post-frozen"), steps: [declared], paired: [:]).problems, [])
    }
}

