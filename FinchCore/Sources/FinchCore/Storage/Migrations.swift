import Foundation
import GRDB

/// The iOS port's mirror of the web's migration runner `migrate(exec, { fresh })`
/// (`schema.ts:688`). Phase 1.0 is fresh-DB-only: apply the canonical `SCHEMA`
/// (already the post-cutover DE shape) and stamp the metadata row. The web's
/// `2026-06-14` DE data-move is intentionally absent from `MIGRATIONS` (dead
/// code in git history only) — there is no `cutover.ts` to port (D1).
public enum Migrations {
    /// `clearsReviewBacklog`: whether the database being migrated was already an
    /// iOS one before this pass — see `clearReviewBacklog` for why a web-made one
    /// keeps its queue. `runAll` works it out; nothing else builds a migrator.
    public static func makeMigrator(clearsReviewBacklog: Bool = false) -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        // The single baseline migration: apply the full canonical schema. No
        // frozen step stamps a version: GRDB commits each step on its own, so a
        // per-step stamp could mark a half-migrated file as done. `runAll` stamps
        // once, after the list (plans/2026-12-15-contract-and-versions-design.md
        // §3.2 item 1).
        // Its DDL is the contract's frozen baseline (contract/baseline.sql), not the
        // newest schema: a frozen step's result must not move when the schema does
        // (design §3.2 item 2).
        migrator.registerMigration("baseline-2026-06-14") { db in
            try BaselineSchema.apply(to: db)
        }

        // First post-baseline migration: group colors (web migration
        // 2026-07-17). Tolerant of duplicate columns — imported web packs may
        // already carry them while lacking GRDB's bookkeeping table.
        migrator.registerMigration("2026-07-17-group-color") { db in
            for table in ["budget_groups", "account_groups"] {
                do { try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN color TEXT") }
                catch { if !"\(error)".contains("duplicate column") { throw error } }
            }
        }

        // Budget match columns (web migration 2026-07-21): income budgets (goals)
        // track real transactions by tag/merchant. Additive + nullable; tolerant
        // of duplicate columns (imported web packs may already carry them).
        migrator.registerMigration("2026-07-21-budget-match-columns") { db in
            for col in ["tag_ids", "counterparty_ids"] {
                do { try db.execute(sql: "ALTER TABLE budgets ADD COLUMN \(col) TEXT") }
                catch { if !"\(error)".contains("duplicate column") { throw error } }
            }
        }

        // Scheduled occurrence link (web migration 2026-07-22). Additive +
        // nullable; tolerant of duplicate columns (imported web packs may already
        // carry it).
        migrator.registerMigration("2026-07-22-entry-occurrence-date") { db in
            do { try db.execute(sql: "ALTER TABLE entries ADD COLUMN occurrence_date TEXT") }
            catch { if !"\(error)".contains("duplicate column") { throw error } }
        }

        // Global merchants, healed (web migration 2026-07-23). #533 (schema
        // 2026-07-20) dropped counterparties.ledger_id from the baseline DDL but
        // shipped NO migration — databases created before it still carry the
        // per-ledger table, and every NEW-merchant insert fails its NOT NULL
        // constraint ("SQLite error 19"). Guarded rebuild via the standard
        // recreation dance; a no-op when the table is already global. GRDB runs
        // this with deferred foreign-key checks, so the parent-table swap is safe
        // (entries.counterparty_id re-resolves after the RENAME) and integrity is
        // verified at the end of the migration.
        migrator.registerMigration("2026-07-23-counterparties-global") { db in
            let hasLedgerId = try Row.fetchAll(db, sql: "PRAGMA table_info(counterparties)")
                .contains { ($0["name"] as? String) == "ledger_id" }
            if hasLedgerId {
                try db.execute(sql: "DROP TABLE IF EXISTS counterparties_new")
                try db.execute(sql: """
                    CREATE TABLE counterparties_new (
                      id                TEXT PRIMARY KEY,
                      name              TEXT NOT NULL COLLATE NOCASE,
                      is_verified       INTEGER NOT NULL DEFAULT 0,
                      created_at        TEXT NOT NULL,
                      updated_at        TEXT NOT NULL
                    )
                    """)
                try db.execute(sql: """
                    INSERT INTO counterparties_new (id,name,is_verified,created_at,updated_at)
                      SELECT id,name,is_verified,created_at,updated_at FROM counterparties
                    """)
                try db.execute(sql: "DROP TABLE counterparties")
                // Legacy rename semantics for the RENAME alone (round-9 fix, the
                // version-checks design §3.2 edit 4). On a web-made file this runs
                // after the baseline's today-DDL gave `entries` the pending_kind
                // triggers, whose column only arrives with 2026-08-12-pending-kind;
                // a modern RENAME re-parses every trigger and fails on them. The
                // prior value is read and put back, not forced OFF (§5.4's rule).
                let legacyBefore = try Bool.fetchOne(db, sql: "PRAGMA legacy_alter_table") ?? false
                try db.execute(sql: "PRAGMA legacy_alter_table = ON")
                do {
                    try db.execute(sql: "ALTER TABLE counterparties_new RENAME TO counterparties")
                } catch {
                    try? db.execute(sql: "PRAGMA legacy_alter_table = \(legacyBefore ? "ON" : "OFF")")
                    throw error
                }
                try db.execute(sql: "PRAGMA legacy_alter_table = \(legacyBefore ? "ON" : "OFF")")
                try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_counterparty_name ON counterparties(name)")
            }
        }

        // A scheduled template's intended time-of-day. Additive + nullable: existing
        // templates keep NULL and post at the firing moment, exactly as before.
        migrator.registerMigration("2026-08-01-scheduled-start-time") { db in
            do { try db.execute(sql: "ALTER TABLE scheduled_templates ADD COLUMN start_time TEXT") }
            catch { if !"\(error)".contains("duplicate column") { throw error } }
        }

        // A budget cycle's turnover time. Additive + nullable: NULL means midnight,
        // which is exactly what every existing budget already does.
        migrator.registerMigration("2026-08-01-budget-cycle-time") { db in
            for col in ["start_time", "end_time"] {
                do { try db.execute(sql: "ALTER TABLE budgets ADD COLUMN \(col) TEXT") }
                catch { if !"\(error)".contains("duplicate column") { throw error } }
            }
        }

        // A purchase paid from several accounts takes a single category. The rules
        // engine used to break that (its `split` action ignored the account leg
        // count), and the projection copies an entry's whole `splits` array onto
        // every account-leg row — so such an entry had its categories summed once
        // per payment leg and budgets alerted at twice the real spend.
        //
        // The shape is now refused at write time, which strands any row already in
        // it. `rebuildEntry` rebuilds legs when `legsProvided || dateChanged`
        // (:682) and validates the result, so **changing the date** carries the
        // forbidden shape forward and throws — an ordinary edit, failing with an
        // error about leg shapes that never hints deleting is the only way out.
        // A header-only edit still works; the doubled totals persist either way.
        migrator.registerMigration("2026-08-03-collapse-both-axes-entries") { db in
            try Self.collapseBothAxesEntries(db)
        }

        // Links the transactions of one grid purchase (see Schema's `group_id`).
        // Additive + nullable; tolerant of a duplicate column, since an imported
        // web pack may already carry it while lacking GRDB's bookkeeping table.
        migrator.registerMigration("2026-08-03-entry-group-id") { db in
            try Self.addEntryGroupId(db)
        }

        // Account detail fields + budgets.notes (web migration 2026-08-12).
        // Purely additive and all nullable, so existing rows read as "unset" and
        // nothing is backfilled.
        migrator.registerMigration("2026-08-12-detail-fields") { db in
            try Self.addDetailFields(db)
        }

        // entries.pending_kind (web migration 2026-08-12T01). Additive and nullable;
        // the refresh backfills it from the date, so nothing is migrated in place.
        migrator.registerMigration("2026-08-12-pending-kind") { db in
            try Self.addPendingKind(db)
        }

        // Cross-ledger transfers (plans/ios-macos/2026-08-12-cross-ledger-transfers-design.md).
        // Both changes are iOS-ONLY, following entries.group_id: the web has no
        // action that writes either, so nothing that is compared diverges.
        migrator.registerMigration("2026-08-12-entries-interledger-link") { db in
            do { try db.execute(sql: "ALTER TABLE entries ADD COLUMN interledger_link_id TEXT") }
            catch { if !"\(error)".contains("duplicate column") { throw error } }
        }

        // Widen entries.kind to admit the interledger half. GRDB runs migrations
        // with `foreignKeyChecks: .deferred` by DEFAULT, which is what makes
        // dropping `entries` safe: postings/entry_attachments cascade from it, and
        // with checks live the DROP would take every posting with it.
        migrator.registerMigration("2026-08-12-entries-interledger-kind") { db in
            try Self.widenEntryKind(db)
        }

        // Widen categories.system to admit the 4th marker. SQLite cannot ALTER a
        // CHECK, so this is a table rebuild — the same shape as the
        // 2026-07-23-counterparties-global migration above, including leaving the
        // foreign_keys pragma alone: the FK text in postings/budgets still reads
        // "REFERENCES categories(id)" and becomes valid again the moment the
        // rebuilt table is renamed into place.
        migrator.registerMigration("2026-08-12-categories-interledger-system") { db in
            let ddl = try String.fetchOne(db, sql:
                "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'categories'") ?? ""
            if !ddl.contains("interledger") {
                try db.execute(sql: "DROP TABLE IF EXISTS categories_new")
                try db.execute(sql: """
                    CREATE TABLE categories_new (
                      id         TEXT PRIMARY KEY,
                      ledger_id  TEXT NOT NULL REFERENCES ledgers(id) ON DELETE CASCADE,
                      parent_id  TEXT REFERENCES categories(id) ON DELETE SET NULL,
                      name       TEXT NOT NULL,
                      kind       TEXT NOT NULL CHECK(kind IN ('expense','income','equity')),
                      icon       TEXT,
                      color      TEXT,
                      sort_order INTEGER NOT NULL DEFAULT 0,
                      system     TEXT CHECK(system IN ('opening','adjustment','fx','interledger')),
                      created_at TEXT NOT NULL,
                      updated_at TEXT NOT NULL
                    )
                    """)
                try db.execute(sql: """
                    INSERT INTO categories_new (id,ledger_id,parent_id,name,kind,icon,color,sort_order,system,created_at,updated_at)
                      SELECT id,ledger_id,parent_id,name,kind,icon,color,sort_order,system,created_at,updated_at FROM categories
                    """)
                try db.execute(sql: "DROP TABLE categories")
                try db.execute(sql: "ALTER TABLE categories_new RENAME TO categories")
                try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_cat_parent ON categories(parent_id) WHERE parent_id IS NOT NULL")
                try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS idx_cat_system ON categories(ledger_id, system) WHERE system IS NOT NULL")
                try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_cat_ledger ON categories(ledger_id)")
            }
        }

        // Quarterly and yearly items carry on from the day they actually ran (web
        // migration 2026-10-19): #817 moved their recurrence onto the start date's
        // day, which strands the history of every item the sheet had saved with
        // day_of_month = 1. Data only; see `repairQuarterlyStartDays`.
        migrator.registerMigration("2026-10-19-quarterly-start-day") { db in
            try Self.repairQuarterlyStartDays(db)
        }

        // The review queue (#809) arrived on iOS long after `reviewed_at`, so an
        // existing install's whole history read "needs review". Mark what was
        // already settled reviewed, once. iOS-only and data-only: no shape change,
        // so the shared SCHEMA_VERSION stays. See `clearReviewBacklog`.
        migrator.registerMigration("2026-11-02-review-backlog") { db in
            if clearsReviewBacklog { try Self.clearReviewBacklog(db) }
        }

        // The entries rebuild above (2026-08-12-entries-interledger-kind) dropped the
        // two pending_kind triggers on every database it ran on: 6 triggers became 4.
        // Put them back, and repair the rows written without them. iOS-only, and no
        // shape change: the triggers are already in the shared schema.
        migrator.registerMigration("2026-11-24-pending-kind-triggers") { db in
            try Self.restorePendingKindTriggers(db)
        }

        return migrator
    }

    /// Add the account detail columns and `budgets.notes`, tolerating a database
    /// that already has them. Exposed for the same reason as `addEntryGroupId`:
    /// on a fresh database the migration is recorded as applied before a test
    /// could run it.
    static func addDetailFields(_ db: Database) throws {
        for ddl in [
            "ALTER TABLE accounts ADD COLUMN icon TEXT",
            "ALTER TABLE accounts ADD COLUMN notes TEXT",
            "ALTER TABLE accounts ADD COLUMN statement_day INTEGER",
            "ALTER TABLE accounts ADD COLUMN due_day INTEGER",
            "ALTER TABLE accounts ADD COLUMN credit_limit REAL",
            "ALTER TABLE accounts ADD COLUMN institution TEXT",
            "ALTER TABLE accounts ADD COLUMN account_last4 TEXT",
            "ALTER TABLE budgets ADD COLUMN notes TEXT",
            "ALTER TABLE budgets ADD COLUMN icon TEXT",
            "ALTER TABLE budgets ADD COLUMN color TEXT",
        ] {
            do { try db.execute(sql: ddl) }
            catch { if !"\(error)".contains("duplicate column") { throw error } }
        }
    }

    /// Add `entries.pending_kind` and BACKFILL it, tolerating a database that already
    /// has the column. Exposed for the same reason as `addEntryGroupId`: on a fresh
    /// database the migration is recorded as applied before a test could run it, so a
    /// test must be able to call the real thing rather than a copy of its SQL.
    ///
    /// The backfill is not optional. Without it every existing pending row sits at
    /// "pending + NULL" until the first refresh — a state indistinguishable from a bug,
    /// which would force every reader back onto the date and defeat the column.
    ///
    /// `date('now')` is UTC and can be a day off for a user far from it. Harmless: the
    /// first refresh runs on the device's own wall day and corrects any row it got wrong.
    static func addPendingKind(_ db: Database) throws {
        do { try db.execute(sql: "ALTER TABLE entries ADD COLUMN pending_kind TEXT") }
        catch { if !"\(error)".contains("duplicate column") { throw error } }
        try db.execute(sql: """
            UPDATE entries
               SET pending_kind = CASE WHEN date > date('now') THEN 'upcoming' ELSE 'due' END
             WHERE status = 'pending'
            """)
        // The triggers that keep it correct from here on. Additive, which is the whole
        // reason the rule is a trigger and not a CHECK — CREATE TRIGGER can be applied
        // to an existing table, ALTER ... CHECK cannot.
        for ddl in [Self.pendingKindInsertTrigger, Self.pendingKindUpdateTrigger] {
            try db.execute(sql: ddl)
        }
    }

    /// Recreate the pending_kind triggers if missing, then repair what was written
    /// while they were: a confirmed row still holding a kind, and a pending row with
    /// none. A pending row that has a kind is left to the refresh, which keeps
    /// upcoming/due on the device's own day — `date('now')` here is UTC.
    static func restorePendingKindTriggers(_ db: Database) throws {
        for ddl in [Self.pendingKindInsertTrigger, Self.pendingKindUpdateTrigger] {
            try db.execute(sql: ddl)
        }
        try db.execute(sql: "UPDATE entries SET pending_kind = NULL WHERE status <> 'pending' AND pending_kind IS NOT NULL")
        try db.execute(sql: """
            UPDATE entries
               SET pending_kind = CASE WHEN date > date('now') THEN 'upcoming' ELSE 'due' END
             WHERE status = 'pending' AND pending_kind IS NULL
            """)
    }

    /// Kept in Swift beside the migration AND in `Schema.ddl` for fresh databases; the
    /// two must stay identical, which `SchemaTests` asserts.
    static let pendingKindInsertTrigger = """
CREATE TRIGGER IF NOT EXISTS tr_entry_pending_kind_insert AFTER INSERT ON entries
FOR EACH ROW WHEN NEW.pending_kind IS NOT (
  CASE WHEN NEW.status <> 'pending' THEN NULL
       WHEN NEW.date > date('now')  THEN 'upcoming'
       ELSE 'due' END)
BEGIN
  UPDATE entries SET pending_kind =
    CASE WHEN NEW.status <> 'pending' THEN NULL
         WHEN NEW.date > date('now')  THEN 'upcoming'
         ELSE 'due' END
   WHERE id = NEW.id;
END
"""

    static let pendingKindUpdateTrigger = """
CREATE TRIGGER IF NOT EXISTS tr_entry_pending_kind_update AFTER UPDATE OF status, date ON entries
FOR EACH ROW WHEN NEW.pending_kind IS NOT (
  CASE WHEN NEW.status <> 'pending' THEN NULL
       WHEN NEW.date > date('now')  THEN 'upcoming'
       ELSE 'due' END)
BEGIN
  UPDATE entries SET pending_kind =
    CASE WHEN NEW.status <> 'pending' THEN NULL
         WHEN NEW.date > date('now')  THEN 'upcoming'
         ELSE 'due' END
   WHERE id = NEW.id;
END
"""

    /// Add `entries.group_id`, tolerating a database that already has it.
    /// Exposed so it can be tested directly — a migration is recorded as applied
    /// on a fresh database before any test could exercise it.
    static func addEntryGroupId(_ db: Database) throws {
        do { try db.execute(sql: "ALTER TABLE entries ADD COLUMN group_id TEXT") }
        catch { if !"\(error)".contains("duplicate column") { throw error } }
    }

    /// Merge every plain category leg of a both-axes entry into its dominant one
    /// (largest `abs(amount_base)`), preserving the total so the entry re-seals.
    ///
    /// The dominant category is already the single one the projection displays for
    /// such an entry (`Projection.enrichLegTxs`), so this preserves what the user
    /// currently sees while removing what they cannot. Equity legs — the `sys:fx`
    /// residue — are left alone: they are not part of the split.
    ///
    /// Exposed rather than inlined so it can be tested directly. A migration is
    /// recorded as applied on a fresh database before any test could insert a row
    /// for it to find.
    static func collapseBothAxesEntries(_ db: Database) throws {
        let entryIds = try String.fetchAll(db, sql: """
            SELECT e.id FROM entries e
             WHERE (SELECT COUNT(*) FROM postings p
                     WHERE p.entry_id = e.id AND p.account_id IS NOT NULL) > 1
               AND (SELECT COUNT(*) FROM postings p JOIN categories c ON c.id = p.category_id
                     WHERE p.entry_id = e.id AND c.kind != 'equity') > 1
            """)
        for entryId in entryIds {
            let legs = try Row.fetchAll(db, sql: """
                SELECT p.id AS pid, p.amount_base FROM postings p JOIN categories c ON c.id = p.category_id
                 WHERE p.entry_id = ? AND c.kind != 'equity'
                 ORDER BY ABS(p.amount_base) DESC, p.sort_order
                """, arguments: [entryId])
            guard let dominant = legs.first else { continue }
            let total = legs.reduce(0.0) { $0 + ($1["amount_base"] as Double) }
            let keepId: String = dominant["pid"]

            // Postings on a sealed entry are immutable, so unseal, merge, reseal.
            // The total is unchanged, so the seal's balance check still passes.
            try db.execute(sql: "UPDATE entries SET sealed = 0 WHERE id = ?", arguments: [entryId])
            for leg in legs.dropFirst() {
                try db.execute(sql: "DELETE FROM postings WHERE id = ?", arguments: [leg["pid"] as String])
            }
            // A category leg is always in ledger base, so `amount` mirrors it.
            try db.execute(sql: "UPDATE postings SET amount = ?, amount_base = ? WHERE id = ?",
                           arguments: [total, total, keepId])
            try db.execute(sql: "UPDATE entries SET sealed = 1 WHERE id = ?", arguments: [entryId])
        }
    }

    /// Port of `ensureMetadataRow` (schema.ts): INSERT the id=1 metadata row, stamped
    /// `Schema.frozenVersion`, when it is missing; on an existing row, record only which
    /// app last upgraded the file. It never writes a version there: a file a newer
    /// finch stamped keeps its stamp, and a version only ever goes up (S3, design §3.1).
    /// Only the frozen list's stamp calls it, so a row it inserts is at the version the
    /// frozen list brings a file to; the contract steps take it on from there.
    static func ensureMetadataRow(_ db: Database) throws {
        let now = ISO8601DateFormatter().string(from: Date())
        try db.execute(sql: """
            INSERT INTO db_metadata (id, app_name, schema_version, app_version, created_at, updated_at)
            VALUES (1, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
              app_version = excluded.app_version,
              updated_at = excluded.updated_at
            """, arguments: [Schema.appName, Schema.frozenVersion, FinchCore.version, now, now])
    }

    /// The frozen list's one stamp, after `migrate` returns (design §3.2 item 1):
    /// `Schema.frozenVersion`, as a MAX, inserting the row if it is missing. It runs
    /// only when a step did or the stamp would raise the version, so a launch with
    /// nothing to do still writes nothing.
    static func stampFrozenOnce(_ db: Database, stepsRan: Bool) throws {
        let current: DatabaseValue? = try db.tableExists("db_metadata")
            ? Row.fetchOne(db, sql: "SELECT schema_version FROM db_metadata WHERE id = 1")?["schema_version"] : nil
        // Whether the MAX below would change it, decided as SQLite does: no row, NULL
        // or any non-text value sorts below the version; text compares byte-wise.
        let raises: Bool
        if case .string(let s)? = current?.storage {
            raises = s.utf8.lexicographicallyPrecedes(Schema.frozenVersion.utf8)
        } else {
            raises = true
        }
        guard stepsRan || raises else { return }
        try ensureMetadataRow(db)
        try db.execute(sql: "UPDATE db_metadata SET schema_version = MAX(COALESCE(schema_version, ''), ?) WHERE id = 1",
                       arguments: [Schema.frozenVersion])
    }

    /// Rebuild `entries` so its `kind` CHECK admits `interledger`. SQLite cannot
    /// alter a CHECK, and this table is the spine — 7 indexes, 4 triggers, an FTS
    /// shadow and three tables cascading from it — so rather than transcribe the
    /// DDL (which drifts the moment Schema.swift changes) it renames the old table
    /// aside and lets the baseline schema recreate the real one.
    ///
    /// Exposed for the same reason as `addEntryGroupId`: on a fresh database the
    /// baseline already creates the widened table, so the migration records itself
    /// as applied and a test could never exercise this path through `runAll`.
    static func widenEntryKind(_ db: Database) throws {
        // Match the KIND LIST specifically, not the word anywhere in the table:
        // `interledger_link_id` is a column on this same table, so a substring
        // check for "interledger" is true before the widening ever happens — the
        // migration then skips silently and its tests pass vacuously. (It did.)
        let ddl = try String.fetchOne(db, sql:
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'entries'") ?? ""
        guard !ddl.contains("'refund','interledger'") else { return }

        // Indexes and triggers TRAVEL with a rename, so their names would still be
        // taken and `BaselineSchema.apply`'s CREATE … IF NOT EXISTS would silently skip
        // them — leaving the rebuilt table without its seal check or its search
        // sync. Drop them first; the canonical schema puts them back.
        // All SIX: the two pending_kind triggers were missing from this list, so
        // they followed the rename, the schema skipped them as existing, and the
        // DROP of entries_old took them away (`restorePendingKindTriggers`).
        for t in ["tr_entry_seal", "tr_entry_fts_insert", "tr_entry_fts_delete", "tr_entry_fts_update",
                  "tr_entry_pending_kind_insert", "tr_entry_pending_kind_update"] {
            try db.execute(sql: "DROP TRIGGER IF EXISTS \(t)")
        }
        for i in ["idx_entry_ledger_date", "idx_entry_pending", "idx_entry_source",
                  "idx_entry_refunded", "idx_entry_counterparty", "idx_entry_unsealed",
                  "idx_entry_dedup"] {
            try db.execute(sql: "DROP INDEX IF EXISTS \(i)")
        }
        // THE load-bearing pragma. Without it, ALTER TABLE … RENAME rewrites every
        // OTHER table's foreign keys to follow the rename — so postings would start
        // cascading from `entries_old`, and the DROP at the end would delete every
        // money line in the database (observed: the sealed-entry trigger aborted the
        // migration, which is the only reason it surfaced loudly rather than
        // silently). GRDB's deferred foreign-key checks do NOT prevent this:
        // deferring postpones constraint VIOLATIONS, while ON DELETE CASCADE is an
        // action that still runs. With legacy mode on, the FKs keep pointing at the
        // name `entries`, which the canonical schema recreates a moment later.
        // This is SQLite's documented procedure for a table rebuild.
        try db.execute(sql: "PRAGMA legacy_alter_table = ON")
        try db.execute(sql: "ALTER TABLE entries RENAME TO entries_old")
        // Every other statement in the DDL is CREATE … IF NOT EXISTS, so applying
        // the whole schema recreates exactly the one table that is missing, plus
        // its indexes and triggers, and no-ops for everything else. The frozen
        // baseline, not the newest schema (design §3.2 item 2).
        try BaselineSchema.apply(to: db)
        // The copy below fires tr_entry_fts_insert per row, and the shadow still
        // holds the pre-rebuild rows — clear it so the triggers repopulate it once.
        try db.execute(sql: "DELETE FROM entries_fts")
        let cols = """
            id,ledger_id,date,time,description,kind,status,pending_kind,confirmed_at,\
            counterparty_id,refunded_entry_id,source_template_id,occurrence_date,group_id,\
            interledger_link_id,notes,applied_rule_ids,reviewed_at,dedup_hash,sealed,\
            created_at,updated_at
            """.replacingOccurrences(of: "\n", with: "")
        try db.execute(sql: "INSERT INTO entries (\(cols)) SELECT \(cols) FROM entries_old")
        try db.execute(sql: "DROP TABLE entries_old")
        try db.execute(sql: "PRAGMA legacy_alter_table = OFF")
    }

    /// Which file `runAll` is opening: the live ledger runs the full recovery when an older
    /// finch has opened it (and may hold it); an import's staged copy runs its variant
    /// (design §2.6.3), never the live one: a hold or a notice means nothing on a staged file.
    public enum Purpose: Sendable { case live, `import` }

    /// What `runAll` did.
    public struct OpenResult: Equatable, Sendable {
        /// The live ledger's recovery: `.none` unless an older finch had opened it.
        public var recovery: LoweredRecovery.Live = .none
        public init(recovery: LoweredRecovery.Live = .none) { self.recovery = recovery }
    }

    /// Bring an admitted ledger up to this build (design §3.2, §4.4, §5.4, §2.6), the same
    /// order as the web's `upgradeLedger`:
    /// - **a brand-new, empty file:** `Schema.ddl` and the S2 stamp, so it never runs the
    ///   frozen list;
    /// - **a file from before the contract** (`contract_version` NULL): the frozen GRDB list,
    ///   then its one `FROZEN_VERSION` stamp;
    /// - **a ledger an older finch opened** (`lowered`): the recovery (`LoweredRecovery`);
    ///   a held one, or one too new to recover, gets no further write;
    /// - then the contract runner: every step above `contract_version` (the baseline
    ///   upgrade first);
    /// - then the bookkeeping for older iOS builds (Option B, §2.6.1).
    ///
    /// On a file at or past the baseline the migrator is never built: GRDB creates
    /// `grdb_migrations` even when nothing is due, so building it "just in case" would write.
    /// Idempotent. A failed contract step throws `ContractStepError` and leaves the file at
    /// its last completed step. `steps` is what this build runs (tests pass others).
    @discardableResult
    public static func runAll(on dbQueue: DatabaseQueue, purpose: Purpose = .live,
                              steps: [ContractStep] = ContractSteps.all,
                              now: String = Migrations.nowISO()) throws -> OpenResult {
        if try dbQueue.read({ try isEmpty($0) }) {
            try dbQueue.write { db in
                try Schema.apply(to: db)
                try stampFresh(db)
            }
        } else if try dbQueue.read({ try ContractRunner.contractVersion($0) }).isEmpty {
            try runFrozen(on: dbQueue)
        }
        var result = OpenResult()
        switch purpose {
        case .import:
            try LoweredRecovery.recoverImported(dbQueue, steps: steps, now: now)
        case .live:
            result.recovery = try LoweredRecovery.recoverLive(dbQueue, steps: steps, now: now)
            switch result.recovery {
            case .held, .tooNew: return result   // nothing else writes a held ledger
            case .recovered, .none: break
            }
        }
        try ContractRunner.run(on: dbQueue, steps: steps, now: now, instanceId: UUID().uuidString)
        try fillFrozenBookkeeping(dbQueue)
        return result
    }

    /// The frozen GRDB list and its one stamp, as every build before the contract ran it on
    /// open. Only `runAll` (for a file without `contract_version`) and the era corpus's iOS
    /// post-frozen state (`ContractEras.makeIOSPostFrozen`) call it.
    public static func runFrozen(on dbQueue: DatabaseQueue) throws {
        let migrator = makeMigrator(clearsReviewBacklog: try wasOpenedByIOS(dbQueue))
        let stepsRan = try dbQueue.read { try !migrator.hasCompletedMigrations($0) }
        try migrator.migrate(dbQueue)
        try dbQueue.write { try stampFrozenOnce($0, stepsRan: stepsRan) }
    }

    /// `now` as the contract wants it: ISO-8601 UTC, whole seconds.
    public static func nowISO() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: Date())
    }

    /// No table of its own yet: a file `bootstrap` just created (the probe said Fresh).
    static func isEmpty(_ db: Database) throws -> Bool {
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\'") == 0
    }

    /// S2 (design §3.1): a brand-new ledger is stamped with this build's versions, all three.
    /// Its `contract_version` keeps the frozen list off it for good. It starts its own timeline
    /// (§7.1): a new `instance_id`, nothing counted, and no history to warn about.
    static func stampFresh(_ db: Database) throws {
        let now = nowISO()
        try db.execute(sql: """
            INSERT INTO db_metadata (id, app_name, schema_version, contract_version, min_reader_version,
                                     app_version, created_at, updated_at,
                                     instance_id, change_count, lineage, history_unknown)
            VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?, 0, '{}', 0)
            ON CONFLICT(id) DO UPDATE SET
              schema_version     = MAX(COALESCE(schema_version, ''), excluded.schema_version),
              contract_version   = MAX(COALESCE(contract_version, ''), excluded.contract_version),
              min_reader_version = MAX(COALESCE(min_reader_version, ''), excluded.min_reader_version),
              instance_id        = CASE WHEN instance_id = '' THEN excluded.instance_id ELSE instance_id END,
              app_version = excluded.app_version, updated_at = excluded.updated_at
            """, arguments: [Schema.appName, Schema.version, Schema.version, Schema.minReaderVersion,
                             FinchCore.version, now, now, UUID().uuidString.lowercased()])
    }

    /// Every frozen GRDB identifier, in registration order.
    public static var frozenIdentifiers: [String] { makeMigrator().migrations }

    /// Option B (owner, open question 13; design §2.6.1): on a file with `contract_version`
    /// set, `grdb_migrations` exists and holds **every** frozen identifier, so an older iOS
    /// build installed over this one runs no frozen step on it: no old DDL re-run, nothing
    /// brought back, no failure it could force. Writes only when an identifier is missing.
    static func fillFrozenBookkeeping(_ dbQueue: DatabaseQueue) throws {
        let ids = frozenIdentifiers
        let complete = try dbQueue.read { db -> Bool in
            guard try !ContractRunner.contractVersion(db).isEmpty else { return true }   // not a contract file
            guard try db.tableExists("grdb_migrations") else { return false }
            return try Set(String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations")).isSuperset(of: ids)
        }
        if complete { return }
        try dbQueue.write { db in
            // GRDB's own DDL (DatabaseMigrator.swift), so an older GRDB reads it as its own.
            try db.execute(sql: "CREATE TABLE IF NOT EXISTS grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")
            for id in ids {
                try db.execute(sql: "INSERT OR IGNORE INTO grdb_migrations (identifier) VALUES (?)", arguments: [id])
            }
        }
    }
}
