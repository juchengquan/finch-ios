import CryptoKit
import GRDB
import XCTest
@testable import FinchCore

/// FinchCore's generated copy of contract/ (plans/2026-12-15-contract-and-versions-design.md
/// §4.2): a hand edit fails its hash, the baseline keeps its pin, and FinchCore builds every
/// intermediate shape the generator recorded (check 5) and the fresh shape the steps lead to
/// (check 4). The web's contract-generated.test.ts makes the same checks.
final class ContractGeneratedTests: XCTestCase {
    private func sha256(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func testAHandEditOfEitherDDLFailsItsHash() {
        XCTAssertEqual(sha256(Schema.ddl), Schema.ddlSHA256)
        XCTAssertEqual(sha256(BaselineSchema.ddl), BaselineSchema.sha256)
    }

    func testTheBaselineKeepsThePinInVersionsJSON() throws {
        let versions = try XCTUnwrap(ContractFixtures.json("versions.json") as? [String: Any])
        XCTAssertEqual(BaselineSchema.sha256, versions["baseline_sha256"] as? String)
        XCTAssertEqual(Schema.frozenVersion, versions["frozen_version"] as? String)
        XCTAssertEqual(Schema.baselineVersion, versions["baseline_version"] as? String)
    }

    func testTheGeneratedDDLIsContractSchemaSQLByteForByte() throws {
        XCTAssertEqual(Schema.ddl, try ContractFixtures.text("schema.sql"))
        XCTAssertEqual(BaselineSchema.ddl, try ContractFixtures.text("baseline.sql"))
    }

    func testTheVersionsFollowTheSteps() {
        XCTAssertEqual(Schema.version, ContractSteps.all.last?.version ?? Schema.frozenVersion)
        XCTAssertGreaterThanOrEqual(Schema.minReaderVersion, Schema.frozenVersion)
        XCTAssertEqual(Set(ContractShapes.sha256.keys), Set([Schema.frozenVersion] + ContractSteps.all.map(\.version)))
    }

    func testFinchCoreBuildsEveryRecordedShape() throws {
        for (v, want) in ContractShapes.sha256 {
            XCTAssertEqual(ContractShape.sha256(try ContractShape.shapeAt(v)), want, v)
        }
    }

    func testAFreshFileHasTheShapeTheBaselinePlusEveryStepGives() throws {
        XCTAssertEqual(ContractShape.sha256(try ContractShape.fingerprint(ofDDL: Schema.ddl)),
                       ContractShapes.sha256[Schema.version])
    }

    /// The contract has no PRAGMA (§4.1); a fresh file still enforces foreign keys, because
    /// GRDB turns them on for every connection.
    func testAFreshFileStillEnforcesForeignKeys() throws {
        let q = try DatabaseQueue()
        try q.write { db in
            try Schema.apply(to: db)
            XCTAssertThrowsError(try db.execute(sql: """
                INSERT INTO accounts (id, ledger_id, name, type, created_at, updated_at)
                VALUES ('a', 'no-such-ledger', 'A', 'cash', 'c', 'u')
                """))
        }
    }
}
