import Foundation
import GRDB

/// The shared schema: the DDL of a brand-new ledger and the version constants come from
/// `contract/` (plans/2026-12-15-contract-and-versions-design.md §4), generated into
/// `Schema+Generated.swift` by `bun contract/tools/generate.ts`. `ContractGeneratedTests`
/// fails on a hand edit of the generated copy.
public enum Schema {
    /// Matches the web's `APP_NAME` (`schema.ts`).
    public static let appName = "finch"

    /// Apply the full canonical schema (`contract/schema.sql`) as ONE statement.
    public static func apply(to db: Database) throws {
        try db.execute(sql: ddl)
    }
}

extension BaselineSchema {
    /// Apply `contract/baseline.sql`, the frozen shape the frozen GRDB list and the
    /// contract steps build from (§3.2 item 2), as ONE statement.
    public static func apply(to db: Database) throws {
        try db.execute(sql: ddl)
    }
}
