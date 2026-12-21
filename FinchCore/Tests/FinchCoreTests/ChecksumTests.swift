import XCTest
import GRDB
@testable import FinchCore

/// The backup checksum (#1018, contract/README.md "The backup checksum"): the
/// 18-table canonical digest, the frozen 15-table legacy digest, and the
/// accept-either verification. The web's `checksum.ts` is the other half.
final class ChecksumTests: XCTestCase {
    /// Known-answer digests computed by the web's `computeChecksum` over
    /// contract/fixtures/eras/web-2026-10-19.sqlite3 (18 tables / legacy 15).
    private let webEraCurrent = "188ca9b2317ffb6bb8dad8c63a3f117b2e1b74d790554358f7b4a85ebcd779ea"
    private let webEraLegacy = "60eb54aaa77ae7c808467ded1314f5bf80aa9b9b1b9ed334be6c26e2d9498944"

    func test_canonicalTables_areThe18_andLegacyIsTheirFrozenFirst15() {
        XCTAssertEqual(Projection.canonicalTables.count, 18)
        XCTAssertEqual(Projection.canonicalTables, [
            "ledgers", "account_groups", "accounts", "categories", "counterparties",
            "entries", "postings", "entry_tags", "entry_attachments", "budgets",
            "tags", "scheduled_templates", "scheduled_splits", "exchange_rates", "app_state",
            "holdings", "rules", "budget_groups",
        ])
        XCTAssertEqual(Checksum.legacyTables, [
            "ledgers", "account_groups", "accounts", "categories", "counterparties",
            "entries", "postings", "entry_tags", "entry_attachments", "budgets",
            "tags", "scheduled_templates", "scheduled_splits", "exchange_rates", "app_state",
        ])
        XCTAssertEqual(Checksum.legacyTables, Array(Projection.canonicalTables.prefix(15)))
    }

    /// The Swift dump and JS `JSON.stringify` must produce the same bytes: these
    /// digests were computed by the web over the synced era fixture. Opening a
    /// copy keeps the fixture untouched.
    func test_checksumMatchesTheWebsDigests_onAFixedEraFixture() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("checksum-era-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let copy = dir.appendingPathComponent("era.sqlite3")
        try FileManager.default.copyItem(at: ContractFixtures.eras.appendingPathComponent("web-2026-10-19.sqlite3"), to: copy)
        let q = try DatabaseQueue(path: copy.path)
        defer { try? q.close() }

        let current = try Checksum.compute(q)
        XCTAssertEqual(current, webEraCurrent)
        XCTAssertEqual(try Checksum.compute(q, tables: Checksum.legacyTables), webEraLegacy)
        XCTAssertNotEqual(current, webEraLegacy)
    }

    func test_aNewExportHashes18Tables_andVerificationAcceptsTheLegacyDigest() throws {
        let q = try TestSeed.base()
        let current = try Checksum.compute(q)
        let legacy = try Checksum.compute(q, tables: Checksum.legacyTables)
        XCTAssertNotEqual(current, legacy)

        try q.read { db in
            XCTAssertTrue(try Checksum.verify(db, stored: current))
            XCTAssertTrue(try Checksum.verify(db, stored: legacy))
            XCTAssertFalse(try Checksum.verify(db, stored: String(repeating: "0", count: 64)))
            XCTAssertFalse(try Checksum.verify(db, stored: "not-a-digest"))
        }
    }

    func test_addingRowsToHoldings_rules_andBudgetGroups_changesThe18TableDigest() throws {
        let q = try TestSeed.base()
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at)
                VALUES ('inv','l1','Brokerage','investment','USD',0,0,1,1,datetime('now'),datetime('now'))
                """)
        }
        let start = try Checksum.compute(q)
        let legacy = try Checksum.compute(q, tables: Checksum.legacyTables)

        try q.write { db in
            try db.execute(sql: """
                INSERT INTO holdings (id, ledger_id, account_id, symbol, name, shares, cost_basis, currency, created_at, updated_at)
                VALUES ('h1','l1','inv','VTI','Vanguard',10.5,1050.25,'USD',datetime('now'),datetime('now'))
                """)
        }
        let afterHolding = try Checksum.compute(q)
        XCTAssertNotEqual(afterHolding, start)
        XCTAssertEqual(try Checksum.compute(q, tables: Checksum.legacyTables), legacy,
                       "the legacy 15-table digest ignores holdings")

        try q.write { db in
            try db.execute(sql: """
                INSERT INTO rules (id, ledger_id, name, priority, condition, actions, is_active, run_on_edit, created_at, updated_at)
                VALUES ('r1','l1','r',100,'{}','[]',1,0,datetime('now'),datetime('now'))
                """)
        }
        let afterRule = try Checksum.compute(q)
        XCTAssertNotEqual(afterRule, afterHolding)
        XCTAssertEqual(try Checksum.compute(q, tables: Checksum.legacyTables), legacy)

        try q.write { db in
            try db.execute(sql: """
                INSERT INTO budget_groups (id, ledger_id, name, sort_order, created_at, updated_at)
                VALUES ('bg1','l1','g',0,datetime('now'),datetime('now'))
                """)
        }
        let afterGroup = try Checksum.compute(q)
        XCTAssertNotEqual(afterGroup, afterRule)
        XCTAssertEqual(try Checksum.compute(q, tables: Checksum.legacyTables), legacy)
    }

    func test_storedChecksum_acceptsEitherDigest_andRejectsAnythingElse() throws {
        let q = try TestSeed.base()
        let current = try Checksum.compute(q)
        let legacy = try Checksum.compute(q, tables: Checksum.legacyTables)

        try q.write { db in
            try db.execute(sql: "UPDATE db_metadata SET checksum = ? WHERE id = 1", arguments: [current])
            XCTAssertEqual(try Checksum.stored(in: db), current)
            XCTAssertTrue(try Checksum.verifyStored(db))

            try db.execute(sql: "UPDATE db_metadata SET checksum = ? WHERE id = 1", arguments: [legacy])
            XCTAssertTrue(try Checksum.verifyStored(db))

            try db.execute(sql: "UPDATE db_metadata SET checksum = ? WHERE id = 1", arguments: [String(repeating: "f", count: 64)])
            XCTAssertFalse(try Checksum.verifyStored(db))

            try db.execute(sql: "UPDATE db_metadata SET checksum = NULL WHERE id = 1")
            XCTAssertNil(try Checksum.stored(in: db))
            XCTAssertTrue(try Checksum.verifyStored(db), "a file with no checksum has nothing to verify")
        }
    }

    /// A is-as pack (kept copy / refused ledger) clears the checksum so it isn't
    /// refused forever after a later edit; `Checksum.stored` returns nil then.
    func test_dbsWithoutMetadataChecksum_areAccepted() throws {
        let q = try DatabaseQueue()
        try q.write { db in
            try db.execute(sql: "CREATE TABLE db_metadata (id INTEGER PRIMARY KEY, app_name TEXT)")
            try db.execute(sql: "INSERT INTO db_metadata (id, app_name) VALUES (1, 'finch')")
            XCTAssertNil(try Checksum.stored(in: db))
            XCTAssertTrue(try Checksum.verifyStored(db))
        }
    }

    func test_jsNumber_matchesJavaScriptToString() {
        let cases: [(Double, String)] = [
            (5.0, "5"),
            (12.5, "12.5"),
            (100.0, "100"),
            (0.0, "0"),
            (-0.0, "0"),
            (-42.0, "-42"),
            (1e20, "100000000000000000000"),
            (1e21, "1e+21"),
            (1e-6, "0.000001"),
            (1e-7, "1e-7"),
            (0.1 + 0.2, "0.30000000000000004"),
            (Double.nan, "null"),
            (Double.infinity, "null"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(Checksum.jsNumber(input), expected, "\(input)")
        }
    }

    func test_jsString_matchesJavaScriptJSONStringify() {
        XCTAssertEqual(Checksum.jsString("a/b"), "\"a/b\"", "JSON.stringify does not escape /")
        XCTAssertEqual(Checksum.jsString("line\n\"q\"\\\u{08}\u{0C}\r\t\u{01}"), "\"line\\n\\\"q\\\"\\\\\\b\\f\\r\\t\\u0001\"")
        XCTAssertEqual(Checksum.jsString("Café 咖啡"), "\"Café 咖啡\"")
    }
}
