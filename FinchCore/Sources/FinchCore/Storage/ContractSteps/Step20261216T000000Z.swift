import Foundation
import GRDB

/// Contract step B, the baseline upgrade (plans/2026-12-15-contract-and-versions-design.md §6;
/// `contract/steps/20261216T000000Z/README.md` is the spec both halves follow). The web's
/// `frontend/lib/db/contract-steps/20261216T000000Z.ts` is the other half: the era harness
/// proves the two give byte-equal dumps on every era.
///
/// It brings any ledger from before the contract to exactly the baseline shape
/// (`BaselineSchema.ddl` plus the four `db_metadata` columns), checks the result and every
/// §6.6 count, and leaves the stamp to the runner. The runner turns foreign keys OFF before
/// BEGIN and `legacy_alter_table` ON (step.json); under any other setting the two table
/// rebuilds lose or orphan rows (§6.3).
enum Step20261216T000000Z {
    static let version = "2026-12-16T00:00:00Z"

    /// Step 1: the columns B adds, in this order, each only where it is missing.
    static let addedColumns: [(table: String, column: String, decl: String)] = [
        ("entries", "group_id", "TEXT"),
        ("entries", "interledger_link_id", "TEXT"),
        ("scheduled_templates", "start_time", "TEXT"),
        ("db_metadata", "contract_version", "TEXT"),
        ("db_metadata", "min_reader_version", "TEXT"),
        ("db_metadata", "last_audit", "TEXT"),
        ("db_metadata", "lowered_pending", "INTEGER NOT NULL DEFAULT 0"),
    ]

    /// The two tables whose CHECK B widens by a rebuild, and the CHECK it looks at.
    static let rebuilds: [(table: String, checkColumn: String)] = [("entries", "kind"), ("categories", "system")]

    private static func stripComments(_ sql: String) -> String {
        sql.replacingOccurrences(of: "--[^\n]*", with: "", options: .regularExpression)
            .replacingOccurrences(of: "/\\*[\\s\\S]*?\\*/", with: "", options: .regularExpression)
    }

    /// §6.4: the items of the first `CHECK (<col> IN (…))` in a table's comment-stripped DDL.
    static func checkList(_ createSQL: String, column: String) -> [String] {
        let text = stripComments(createSQL)
        guard let re = try? NSRegularExpression(pattern: "CHECK\\s*\\(\\s*\(column)\\s+IN\\s*\\(([^)]*)\\)",
                                                options: [.caseInsensitive]),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let group = Range(m.range(at: 1), in: text) else { return [] }
        let items = String(text[group])
        let lit = try! NSRegularExpression(pattern: "'([^']*)'")
        return lit.matches(in: items, range: NSRange(items.startIndex..., in: items)).compactMap {
            Range($0.range(at: 1), in: items).map { String(items[$0]) }
        }
    }

    /// The baseline's `CREATE TABLE IF NOT EXISTS <table> (` statement, renamed to
    /// `<table>_new`. Only the name changes: the self-references inside it stay as written,
    /// and the legacy RENAME leaves them pointing at the final name (§6.2).
    static func baselineCreateRenamed(_ baselineDDL: String, table: String) throws -> String {
        let head = "CREATE TABLE IF NOT EXISTS \(table) ("
        guard let start = baselineDDL.range(of: head),
              let end = baselineDDL.range(of: "\n);", range: start.upperBound..<baselineDDL.endIndex) else {
            throw fail("the baseline has no \(head)")
        }
        return "CREATE TABLE \(table)_new (" + baselineDDL[start.upperBound..<end.upperBound]
    }

    struct Reference {
        /// Each rebuilt table's baseline columns, in declaration order.
        var columns: [String: [String]] = [:]
        /// Every baseline object, tables first, then indexes, triggers and views, by name.
        var objects: [(type: String, name: String, sql: String)] = []
        /// The shape B must leave: the baseline plus the step-1 columns (shapeAt(B)).
        var expected = ContractShape.Fingerprint()
    }

    /// Build the baseline in memory and read off what B needs from it.
    static func reference(baselineDDL: String) throws -> Reference {
        let queue = try DatabaseQueue()
        return try queue.writeWithoutTransaction { ref in
            try ContractShape.applyPragmas(ref)
            try ref.execute(sql: baselineDDL)
            var out = Reference()
            for (table, _) in rebuilds {
                out.columns[table] = try String.fetchAll(ref, sql: "SELECT name FROM pragma_table_info(?) ORDER BY cid",
                                                         arguments: [table])
            }
            let master = try Row.fetchAll(ref, sql: """
                SELECT type, name, sql FROM sqlite_master
                 WHERE name NOT LIKE 'sqlite\\_%' ESCAPE '\\' AND sql IS NOT NULL
                """)
            let virtuals = master.filter {
                ($0["type"] as String) == "table" && ($0["sql"] as String).uppercased().hasPrefix("CREATE VIRTUAL TABLE")
            }.map { $0["name"] as String }
            let rank = ["table": 0, "index": 1, "trigger": 2, "view": 3]
            out.objects = master
                .map { (type: $0["type"] as String, name: $0["name"] as String, sql: $0["sql"] as String) }
                .filter { o in !virtuals.contains { o.name.hasPrefix($0 + "_") } }
                .sorted { a, b in
                    let (ra, rb) = (rank[a.type] ?? 9, rank[b.type] ?? 9)
                    return ra != rb ? ra < rb : a.name.utf8.lexicographicallyPrecedes(b.name.utf8)
                }
            for c in addedColumns { _ = try addColumnIfMissing(ref, c.table, c.column, c.decl) }
            out.expected = try ContractShape.fingerprint(ref)
            return out
        }
    }

    private static func columns(_ db: Database, _ table: String) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info(?)", arguments: [table])
    }

    /// Add a column where the table has it not. A table the file lacks altogether is left
    /// to the convergence (step 4), which creates it whole from the baseline.
    private static func addColumnIfMissing(_ db: Database, _ table: String, _ column: String, _ decl: String) throws -> Bool {
        let cols = try columns(db, table)
        if cols.isEmpty || cols.contains(column) { return false }
        try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN \(column) \(decl)")
        return true
    }

    private static func tableSQL(_ db: Database, _ table: String) throws -> String {
        try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?",
                            arguments: [table]) ?? ""
    }

    private static func fail(_ detail: String) -> ContractStepError {
        ContractStepError(version: version, sqliteCode: nil, detail: detail)
    }

    static func run(_ db: Database, now: String, instanceId: String) throws {
        try run(db, now: now, baselineDDL: BaselineSchema.ddl, knownTables: ContractKnownExtras.tables,
                knownIndexes: ContractKnownExtras.indexes, knownTriggers: ContractKnownExtras.triggers)
    }

    static func run(_ db: Database, now: String, baselineDDL: String, knownTables: [String],
                    knownIndexes: [String], knownTriggers: [String]) throws {
        let ref = try reference(baselineDDL: baselineDDL)

        // 0. Counts first (§6.6). Then no unknown column in a table the rebuild copies
        //    column by column, because the copy would silently drop it (§6.4).
        let before = try ContractShape.counts(db)
        for (table, _) in rebuilds {
            let allowed = Set(ref.columns[table]! + addedColumns.filter { $0.table == table }.map(\.column))
            for c in try columns(db, table) where !allowed.contains(c) { throw fail("unknown column \(table).\(c)") }
        }

        // 1. Additive columns, each guarded by table_info, never by catching an error.
        for c in addedColumns { _ = try addColumnIfMissing(db, c.table, c.column, c.decl) }

        // 2–3. Rebuild entries, then categories, where the CHECK lacks 'interledger': create
        //      from the baseline text under a new name, copy every baseline column, drop the
        //      old table (which takes its indexes and triggers), rename.
        var rebuilt = Set<String>()
        for (table, checkColumn) in rebuilds {
            let sql = try tableSQL(db, table)
            if sql.isEmpty || checkList(sql, column: checkColumn).contains("interledger") { continue }
            let cols = ref.columns[table]!.joined(separator: ", ")
            try db.execute(sql: try baselineCreateRenamed(baselineDDL, table: table))
            try db.execute(sql: "INSERT INTO \(table)_new (\(cols)) SELECT \(cols) FROM \(table)")
            try db.execute(sql: "DROP TABLE \(table)")
            try db.execute(sql: "ALTER TABLE \(table)_new RENAME TO \(table)")
            rebuilt.insert(table)
        }

        // 4. Converge: every baseline object the file lacks, by name, from its baseline
        //    statement. This puts back the indexes and triggers the rebuilds dropped, and
        //    anything an older file never got.
        let present = Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master"))
        var created = Set<String>()
        for o in ref.objects where !present.contains(o.name) {
            try db.execute(sql: o.sql)
            created.insert(o.name)
        }

        // 5. The full-text index, when the entries rebuild ran (or the index was just made).
        let ftsRebuilt = rebuilt.contains("entries") || created.contains("entries_fts")
        if ftsRebuilt {
            try db.execute(sql: "DELETE FROM entries_fts")
            try db.execute(sql: """
                INSERT INTO entries_fts (id, description, notes)
                SELECT id, COALESCE(description, ''), COALESCE(notes, '') FROM entries
                """)
        }

        // 6. pending_kind consistency, with today taken from `now`, never from the clock.
        try db.execute(sql: "UPDATE entries SET pending_kind = NULL WHERE status <> 'pending' AND pending_kind IS NOT NULL")
        try db.execute(sql: """
            UPDATE entries SET pending_kind = CASE WHEN date > ? THEN 'upcoming' ELSE 'due' END
             WHERE status = 'pending' AND pending_kind IS NULL
            """, arguments: [String(now.prefix(10))])

        // 7. The shape check (§6.5): exactly the baseline, plus only the known extras.
        let shape = ContractShape.check(try ContractShape.fingerprint(db), against: ref.expected,
                                        knownTables: knownTables, knownIndexes: knownIndexes,
                                        knownTriggers: knownTriggers)
        if !shape.differences.isEmpty {
            throw fail("the result is not the baseline shape: \(shape.differences.joined(separator: "; "))")
        }

        // 8. The count check (§6.6): nothing appeared or disappeared. The full-text index,
        //    when rebuilt, holds exactly one row per entry.
        let after = try ContractShape.counts(db)
        for key in ContractShape.countKeys {
            let n = after[key] ?? 0
            let want = key == "entries_fts" && ftsRebuilt ? (after["entries"] ?? 0) : (before[key] ?? 0)
            if n != want { throw fail("count \(key) went from \(before[key] ?? 0) to \(n)") }
        }
    }
}
