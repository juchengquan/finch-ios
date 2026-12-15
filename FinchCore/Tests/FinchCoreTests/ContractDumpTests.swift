import GRDB
import XCTest
@testable import FinchCore

/// The §5.3 dump, byte for byte against the web's (contract/fixtures/dump-vector.dump), and
/// the re-derive (plans/2026-12-15-contract-and-versions-design.md §2.6.2 step 2).
final class ContractDumpTests: XCTestCase {
    func testTheDumpVectorIsByteEqualToTheWebs() throws {
        let q = try DatabaseQueue()
        let sql = try ContractFixtures.text("fixtures/dump-vector.sql")
        let got = try q.writeWithoutTransaction { db -> String in
            try db.execute(sql: sql)
            return try ContractDump.dump(db)
        }
        let want = try ContractFixtures.text("fixtures/dump-vector.dump")
        if got != want {
            let a = want.split(separator: "\n", omittingEmptySubsequences: false)
            let b = got.split(separator: "\n", omittingEmptySubsequences: false)
            let i = (0..<min(a.count, b.count)).first { a[$0] != b[$0] } ?? min(a.count, b.count)
            XCTFail("line \(i + 1): web \(i < a.count ? String(a[i]) : "<end>"), FinchCore \(i < b.count ? String(b[i]) : "<end>")")
        }
    }

    func testRederiveRecomputesBalancesTheFullTextIndexAndPendingKind() throws {
        let q = try DatabaseQueue()
        try q.writeWithoutTransaction { db in
            try Schema.apply(to: db)
            try db.execute(sql: """
                INSERT INTO ledgers (id, name, created_at, updated_at) VALUES ('l', 'L', 'c', 'u');
                INSERT INTO accounts (id, ledger_id, name, type, current_balance, created_at, updated_at) VALUES ('a', 'l', 'A', 'cash', 999, 'c', 'u');
                INSERT INTO categories (id, ledger_id, name, kind, created_at, updated_at) VALUES ('c', 'l', 'C', 'expense', 'c', 'u');
                INSERT INTO entries (id, ledger_id, date, kind, status, created_at, updated_at, description) VALUES
                  ('e1', 'l', '2026-01-01', 'expense', 'confirmed', 'c', 'u', 'one'),
                  ('e2', 'l', '2026-12-31', 'expense', 'pending', 'c', 'u', 'two'),
                  ('e3', 'l', '2027-02-01', 'expense', 'pending', 'c', 'u', 'three');
                INSERT INTO postings (id, entry_id, account_id, amount, currency, amount_base, exchange_rate) VALUES ('p1', 'e1', 'a', -10.5, 'SGD', -10.5, 1);
                INSERT INTO postings (id, entry_id, category_id, amount, currency, amount_base, exchange_rate) VALUES ('p2', 'e1', 'c', 10.5, 'SGD', 10.5, 1);
                UPDATE entries SET pending_kind = NULL;
                UPDATE entries SET pending_kind = 'due' WHERE id = 'e1';
                DELETE FROM entries_fts;
                """)
            try ContractDump.rederive(db, now: "2027-01-01T00:00:00Z")
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts"), -10.5)
            let kinds = try Row.fetchAll(db, sql: "SELECT id, pending_kind FROM entries ORDER BY id")
                .map { "\($0["id"] as String):\(($0["pending_kind"] as String?) ?? "nil")" }
            XCTAssertEqual(kinds, ["e1:nil", "e2:due", "e3:upcoming"])
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT id FROM entries_fts ORDER BY id"), ["e1", "e2", "e3"])
            let once = try ContractDump.dump(db)
            try ContractDump.rederive(db, now: "2027-01-01T00:00:00Z")
            XCTAssertEqual(try ContractDump.dump(db), once)
        }
    }

    /// The re-derive is the same SQL, in the same order, on both engines: the web's
    /// `REDERIVE_SQL` list is read out of its source and compared statement by statement.
    func testTheRederiveSQLIsTheWebs() throws {
        let web = try String(contentsOf: ContractFixtures.repo.appendingPathComponent("frontend/lib/db/core/contract-dump.ts"),
                             encoding: .utf8)
        let start = try XCTUnwrap(web.range(of: "export const REDERIVE_SQL: readonly string[] = ["))
        let end = try XCTUnwrap(web.range(of: "];", range: start.upperBound..<web.endIndex))
        let statements = web[start.upperBound..<end.lowerBound]
            .split(separator: "`", omittingEmptySubsequences: false)
            .enumerated().filter { $0.offset % 2 == 1 }.map { String($0.element) }
        XCTAssertEqual(statements.map(ContractSQL.normalise), ContractDump.rederiveSQL.map(ContractSQL.normalise))
    }
}
