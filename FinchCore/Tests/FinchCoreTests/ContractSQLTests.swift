import XCTest
@testable import FinchCore

/// The contract's SQL text rules and canonical JSON, on the vectors the web runs too
/// (contract/fixtures/sql-normalise.json, canonical-json.json).
final class ContractSQLTests: XCTestCase {
    func testTheSharedSQLVector() throws {
        let file = try XCTUnwrap(ContractFixtures.json("fixtures/sql-normalise.json") as? [String: Any])
        let cases = try XCTUnwrap(file["cases"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty)
        for (i, c) in cases.enumerated() {
            let sql = try XCTUnwrap(c["sql"] as? String)
            XCTAssertEqual(ContractSQL.normalise(sql), c["normalised"] as? String, "case \(i)")
            XCTAssertEqual(ContractSQL.checkClauses(sql), c["checks"] as? [String], "case \(i)")
        }
    }

    func testTheSharedColumnVector() throws {
        let file = try XCTUnwrap(ContractFixtures.json("fixtures/sql-columns.json") as? [String: Any])
        let cases = try XCTUnwrap(file["cases"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty)
        for (i, c) in cases.enumerated() {
            let sql = try XCTUnwrap(c["sql"] as? String)
            XCTAssertEqual(ContractSQL.columnCollations(sql), c["collations"] as? [String: String], "case \(i)")
            XCTAssertEqual(ContractSQL.deferredForeignKeyColumns(sql), Set(c["deferred"] as? [String] ?? ["?"]), "case \(i)")
        }
    }

    func testTheSharedCanonicalJSONVector() throws {
        let file = try XCTUnwrap(ContractFixtures.json("fixtures/canonical-json.json") as? [String: Any])
        let cases = try XCTUnwrap(file["cases"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty)
        for (i, c) in cases.enumerated() {
            XCTAssertEqual(try CanonicalJSON.encode(try XCTUnwrap(c["input"])), c["output"] as? String, "case \(i)")
        }
    }

    func testCanonicalJSONRefusesANumberThatIsNotAnInteger() {
        XCTAssertThrowsError(try CanonicalJSON.encode(["x": 0.5]))
    }

    func testCanonicalJSONHoldsTheLineageSentinel_andRefusesAnythingAboveIt() throws {
        XCTAssertEqual(try CanonicalJSON.encode(["x": NSNumber(value: Int64(1) << 53)]), #"{"x":9007199254740992}"#)
        XCTAssertThrowsError(try CanonicalJSON.encode(["x": NSNumber(value: (Int64(1) << 53) + 2)]))
    }

    /// JSONEncoder is what §5.3 first named; it escapes '/' and would sort keys differently.
    func testFoundationsEncoderWouldNotDo() throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        XCTAssertEqual(String(data: try enc.encode(["p": "a/b"]), encoding: .utf8), #"{"p":"a\/b"}"#)
        XCTAssertEqual(try CanonicalJSON.encode(["p": "a/b"]), #"{"p":"a/b"}"#)
    }
}
