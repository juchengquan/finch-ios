import Foundation
import GRDB

/// Contract step 6, the timeline (plans/2026-12-15-contract-and-versions-design.md §7.1, §7.6;
/// `contract/steps/20261217T000000Z/README.md` is the spec both halves follow). The web's
/// `frontend/lib/db/contract-steps/20261217T000000Z.ts` is the other half: the era harness
/// proves the two give byte-equal dumps on every era.
///
/// It gives `db_metadata` the four columns the overwrite warning reads, and starts the ledger
/// on a new timeline whose history before this step can't be known: its own next import warns
/// once (`history_unknown = 1`). A brand-new ledger never runs it; it is created with these
/// columns and `history_unknown = 0` (S2).
enum Step20261217T000000Z {
    static let version = "2026-12-17T00:00:00Z"

    /// The columns the step adds, in this order.
    static let addedColumns: [(column: String, decl: String)] = [
        ("instance_id", "TEXT NOT NULL DEFAULT ''"),
        ("change_count", "INTEGER NOT NULL DEFAULT 0"),
        ("lineage", "TEXT NOT NULL DEFAULT '{}'"),
        ("history_unknown", "INTEGER NOT NULL DEFAULT 0"),
    ]

    static func run(_ db: Database, now: String, instanceId: String) throws {
        // Each only where it is missing, as B adds its columns: a ledger made by this build
        // and then marked as from before the contract (tests do) already has them.
        let have = Set(try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('db_metadata')"))
        for (column, decl) in addedColumns where !have.contains(column) {
            try db.execute(sql: "ALTER TABLE db_metadata ADD COLUMN \(column) \(decl)")
        }
        try db.execute(sql: """
            UPDATE db_metadata SET instance_id = ?, change_count = 0, lineage = '{}', history_unknown = 1 WHERE id = 1
            """, arguments: [instanceId])
    }
}
