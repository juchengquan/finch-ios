import XCTest
@testable import FinchCore

final class SchemaTests: XCTestCase {
    func test_schemaVersionIsSet() {
        XCTAssertFalse(Schema.version.isEmpty)
        // The current web `SCHEMA_VERSION` (lib/db/core/schema.ts:435). Phase 1.0
        // ships the post-DE schema; the version string is shared cross-app.
        // 2026-07-21: budgets gain tag_ids/counterparty_ids (income-goal matching).
        // 2026-07-22: entries gain occurrence_date (scheduled occurrence link).
        // 2026-08-12: accounts gain icon / notes / statement_day / due_day / credit_limit.
        // 2026-08-12T01: entries gain pending_kind (upcoming vs due).
        // 2026-10-19: data only — quarterly/yearly items move onto the day they ran.
        // That is FROZEN_VERSION, the last before the contract; from then on the version is
        // the newest contract step's (contract/steps/), the first being the baseline upgrade.
        XCTAssertEqual(Schema.frozenVersion, "2026-10-19T00:00:00Z")
        XCTAssertEqual(Schema.baselineVersion, "2026-12-16T00:00:00Z")
        XCTAssertEqual(Schema.version, ContractSteps.all.last?.version)
        XCTAssertEqual(Schema.appName, "finch")
    }
}
