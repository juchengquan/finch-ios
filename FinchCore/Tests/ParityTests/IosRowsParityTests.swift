import XCTest
import GRDB
@testable import FinchCore

/// #885 — the rows only iOS writes, read by both engines from one file: a
/// transfer between two ledgers (two `interledger` halves tied by
/// `interledger_link_id`) and a grid purchase (entries tied by `group_id`).
/// The web staged them (`frontend/lib/db/core/ios-shaped.ts`) and recorded
/// what its projection and CSV export make of them.
///
/// No `Migrations.runAll` here, unlike `ProjectionParityTests`: the file
/// already has iOS's two columns, which is all `Projection.run` reads beyond
/// the shared schema.
final class IosRowsParityTests: XCTestCase {
    private func fixture() throws -> (dir: URL, db: DatabaseQueue) {
        let dir = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures", withExtension: nil))
            .appendingPathComponent("ios-rows")
        return (dir, try DatabaseQueue(path: dir.appendingPathComponent("ios-rows.sqlite3").path))
    }

    func test_projectionMatchesWebOracle() throws {
        let (dir, db) = try fixture()
        struct Fixture: Decodable { let expected: [Tx] }
        let fixture = try JSONDecoder().decode(
            Fixture.self, from: Data(contentsOf: dir.appendingPathComponent("projection.json")))
        let actual = try Projection.run(dbQueue: db)
        XCTAssertEqual(actual, fixture.expected)
        // Both shapes are present, so the comparison is not vacuous.
        XCTAssertEqual(actual.filter { $0.kind == "interledger" }.count, 2)
        XCTAssertEqual(actual.filter { $0.groupId != nil }.count, 2)
    }

    func test_csvMatchesWebOracle() throws {
        let (dir, db) = try fixture()
        let expected = try JSONDecoder().decode(
            [String: String].self, from: Data(contentsOf: dir.appendingPathComponent("csv.json")))
        let cases: [(String, String?, String?)] = [
            ("all", nil, nil), ("l1", "l1", nil), ("l2", "l2", nil), ("l1-2026-05", "l1", "2026-05"),
        ]
        XCTAssertEqual(Set(expected.keys), Set(cases.map { $0.0 }))
        for (key, ledgerId, month) in cases {
            let csv = try db.read { try TxExport.csv($0, ledgerId: ledgerId, month: month) }
            XCTAssertEqual(csv, expected[key], key)
        }
        XCTAssertTrue(expected["all"]?.contains(",interledger,") ?? false)
    }
}
