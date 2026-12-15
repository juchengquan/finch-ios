import GRDB
import XCTest
@testable import FinchCore

/// The shape check (plans/2026-12-15-contract-and-versions-design.md §6.5), the same cases as
/// the web's contract-shape.test.ts.
final class ContractShapeTests: XCTestCase {
    private func check(_ sql: String) throws -> ContractShape.Check {
        let q = try DatabaseQueue()
        let fp = try q.writeWithoutTransaction { db -> ContractShape.Fingerprint in
            try ContractShape.applyPragmas(db)
            try BaselineSchema.apply(to: db)
            if !sql.isEmpty { try db.execute(sql: sql) }
            return try ContractShape.fingerprint(db)
        }
        return ContractShape.check(fp, against: try ContractShape.shapeAt(Schema.frozenVersion))
    }

    func testAFreshBaselineFileMatchesWithNothingExtra() throws {
        XCTAssertEqual(try check(""), ContractShape.Check())
    }

    func testCommentsAndSpacingNeverCount() throws {
        XCTAssertEqual(try check("""
            DROP INDEX idx_tags_ledger;
            CREATE INDEX idx_tags_ledger   ON tags( ledger_id ) -- a different comment
            ;
            """).differences, [])
    }

    func testNamesEachMissingChangedOrUnknownObject() throws {
        XCTAssertEqual(try check("""
            DROP TRIGGER tr_entry_pending_kind_insert;
            DROP INDEX idx_rules_ledger_active; CREATE INDEX idx_rules_ledger_active ON rules(ledger_id);
            CREATE INDEX idx_mystery ON tags(name);
            CREATE TABLE mystery (x);
            """).differences.sorted(), [
            "index idx_rules_ledger_active differs",
            "missing trigger tr_entry_pending_kind_insert",
            "unknown index idx_mystery",
            "unknown table mystery",
        ])
    }

    func testRefusesUnknownColumnsInEntriesAndCategoriesOnly() throws {
        let r = try check("""
            ALTER TABLE entries ADD COLUMN foo TEXT;
            ALTER TABLE categories ADD COLUMN bar INTEGER DEFAULT 0;
            ALTER TABLE accounts ADD COLUMN opening_balance_base REAL NOT NULL DEFAULT 0;
            ALTER TABLE budgets ADD COLUMN note2 TEXT;
            """)
        XCTAssertEqual(r.differences.sorted(), ["unknown column categories.bar", "unknown column entries.foo"])
        XCTAssertEqual(r.extras.sorted(), ["column accounts.opening_balance_base", "column budgets.note2"])
    }

    func testAllowsTheKnownExtrasByNameOnly() throws {
        let r = try check("""
            CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
            CREATE TABLE transactions (id TEXT PRIMARY KEY, account_id TEXT, date TEXT);
            CREATE INDEX idx_txn_account_date ON transactions(account_id, date);
            CREATE INDEX idx_txn_not_listed ON transactions(date);
            CREATE VIRTUAL TABLE transactions_fts USING fts5(id UNINDEXED, description);
            """)
        XCTAssertEqual(r.differences, ["unknown index idx_txn_not_listed"])
        XCTAssertEqual(r.extras.sorted(), ["index idx_txn_account_date", "table grdb_migrations",
                                           "table transactions", "table transactions_fts"])
    }

    /// What no column pragma shows (review round 1 of #913): each drift of the baseline text
    /// must surface as a difference naming the object.
    private func drifted(_ from: String, _ to: String) throws -> [String] {
        let ddl = BaselineSchema.ddl.replacingOccurrences(of: from, with: to)
        XCTAssertNotEqual(ddl, BaselineSchema.ddl, from)
        return ContractShape.check(try ContractShape.fingerprint(ofDDL: ddl), against: try ContractShape.shapeAt(Schema.frozenVersion))
            .differences.sorted()
    }

    func testADroppedCollateIsADifference() throws {
        XCTAssertEqual(try drifted("  name              TEXT NOT NULL COLLATE NOCASE,\n", "  name              TEXT NOT NULL,\n"),
                       ["column counterparties.name is TEXT NOT NULL, expected TEXT NOT NULL COLLATE NOCASE"])
    }

    func testAnInlineUniqueIsADifference() throws {
        let d = try drifted("  tagline       TEXT,\n", "  tagline       TEXT UNIQUE,\n")
        XCTAssertEqual(d.count, 1)
        XCTAssertTrue(d.first?.hasPrefix("table ledgers: unexpected automatic index ") ?? false, "\(d)")
    }

    func testAGeneratedColumnIsADifference() throws {
        XCTAssertEqual(try drifted("  tagline       TEXT,\n", "  tagline       TEXT GENERATED ALWAYS AS (name) VIRTUAL,\n"),
                       ["column ledgers.tagline is TEXT hidden2, expected TEXT"])
    }

    func testADeferrableForeignKeyIsADifference() throws {
        let d = try drifted("""
            CREATE TABLE IF NOT EXISTS tags (
              id         TEXT PRIMARY KEY,
              ledger_id  TEXT NOT NULL REFERENCES ledgers(id) ON DELETE CASCADE,
            """, """
            CREATE TABLE IF NOT EXISTS tags (
              id         TEXT PRIMARY KEY,
              ledger_id  TEXT NOT NULL REFERENCES ledgers(id) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED,
            """)
        XCTAssertEqual(d.count, 2, "\(d)")
        XCTAssertTrue(d.allSatisfy { $0.hasPrefix("table tags: ") && $0.contains("foreign key") }, "\(d)")
    }

    /// The count keys are the web's CONTRACT_COUNT_KEYS, in order.
    func testTheCountKeysAreTheWebs() throws {
        let web = try String(contentsOf: ContractFixtures.repo.appendingPathComponent("frontend/lib/db/core/contract-shape.ts"),
                             encoding: .utf8)
        let start = try XCTUnwrap(web.range(of: "export const CONTRACT_COUNT_KEYS: readonly string[] = ["))
        let end = try XCTUnwrap(web.range(of: "];", range: start.upperBound..<web.endIndex))
        let keys = web[start.upperBound..<end.lowerBound].split(separator: "'", omittingEmptySubsequences: false)
            .enumerated().filter { $0.offset % 2 == 1 }.map { String($0.element) }
        XCTAssertEqual(keys, ContractShape.countKeys)
    }
}

