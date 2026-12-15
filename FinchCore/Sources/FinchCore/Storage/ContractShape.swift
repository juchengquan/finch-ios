import Foundation
import CryptoKit
import GRDB

/// A ledger's shape, compared the way the contract compares it
/// (plans/2026-12-15-contract-and-versions-design.md §6.5, §2.6.2): the fingerprint, the
/// shape check, and `shapeAt(v)`. The web's `contract-shape.ts` is the same code; the
/// serialised fingerprint must be byte-equal on both engines, which `ContractShapes.sha256`
/// (generated, §4.2 check 5) pins.
public enum ContractShape {
    public struct Column: Equatable, Sendable {
        public let name: String
        public let type: String
        public let notnull: Int
        public let dflt: String?
        public let pk: Int
        /// pragma_table_xinfo's `hidden`: 0 ordinary, 1 a virtual table's hidden column, 2/3 generated.
        public let hidden: Int
        /// The declared COLLATE, ASCII-uppercased; BINARY when none is declared.
        public let collation: String

        var described: String {
            "\(type)\(notnull != 0 ? " NOT NULL" : "")\(dflt.map { " DEFAULT \($0)" } ?? "")\(pk != 0 ? " pk\(pk)" : "")"
                + "\(hidden != 0 ? " hidden\(hidden)" : "")\(collation == "BINARY" ? "" : " COLLATE \(collation)")"
        }
    }

    public struct Table: Equatable, Sendable {
        public var virtual: Bool
        public var columns: [String: Column] = [:]
        /// Serialised foreign key -> its `from` column.
        public var foreignKeys: [String: String] = [:]
        public var checks: Set<String> = []
        /// Serialised automatic indexes (UNIQUE / PRIMARY KEY constraints): origin, unique,
        /// partial, then each key column with its collation and order. Named by content.
        public var autoIndexes: Set<String> = []
    }

    public struct Object: Equatable, Sendable {
        public let table: String
        public let sql: String
    }

    public struct Fingerprint: Equatable, Sendable {
        public var tables: [String: Table] = [:]
        public var indexes: [String: Object] = [:]
        public var triggers: [String: Object] = [:]
        public var views: [String: Object] = [:]
    }

    /// The two tables a baseline rebuild copies column by column (§6.4).
    public static let rebuiltTables: Set<String> = ["entries", "categories"]

    /// Read a file's shape. `sqlite_%` objects, and the shadow tables of every virtual
    /// table, are not part of it.
    public static func fingerprint(_ db: Database) throws -> Fingerprint {
        let master = try Row.fetchAll(db, sql: """
            SELECT type, name, tbl_name, sql FROM sqlite_master
             WHERE name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name
            """)
        func str(_ row: Row, _ col: String) -> String { (row[col] as String?) ?? "" }
        let virtuals = master
            .filter { str($0, "type") == "table" && str($0, "sql").uppercased().hasPrefix("CREATE VIRTUAL TABLE") }
            .map { str($0, "name") }
        var fp = Fingerprint()
        for r in master {
            let name = str(r, "name")
            let sql: String? = r["sql"]
            switch str(r, "type") {
            case "table":
                if virtuals.contains(where: { name.hasPrefix($0 + "_") }) { continue }
                var t = Table(virtual: virtuals.contains(name))
                if !t.virtual {
                    let collations = ContractSQL.columnCollations(sql ?? "")
                    let deferred = ContractSQL.deferredForeignKeyColumns(sql ?? "")
                    for c in try Row.fetchAll(db, sql: #"SELECT name, type, "notnull" AS nn, dflt_value, pk, hidden FROM pragma_table_xinfo(?)"#,
                                              arguments: [name]) {
                        let colName = str(c, "name")
                        let col = Column(name: colName, type: str(c, "type"), notnull: c["nn"] ?? 0,
                                         dflt: c["dflt_value"], pk: c["pk"] ?? 0, hidden: c["hidden"] ?? 0,
                                         collation: collations[ContractSQL.lowerASCII(colName)] ?? "BINARY")
                        t.columns[col.name] = col
                    }
                    for f in try Row.fetchAll(db, sql: "SELECT * FROM pragma_foreign_key_list(?)", arguments: [name]) {
                        let to: String? = f["to"]
                        let from = str(f, "from")
                        let key = [S(from), S(str(f, "table")), to.map(S) ?? "N",
                                   S(str(f, "on_update")), S(str(f, "on_delete")), S(str(f, "match")),
                                   I(deferred.contains(ContractSQL.lowerASCII(from)) ? 1 : 0)].joined(separator: " ")
                        t.foreignKeys[key] = from
                    }
                    t.checks = Set(ContractSQL.checkClauses(sql ?? ""))
                    for ix in try Row.fetchAll(db, sql: #"SELECT name, "unique" AS u, origin, partial FROM pragma_index_list(?) WHERE origin <> 'c'"#,
                                               arguments: [name]) {
                        let cols = try Row.fetchAll(db, sql: #"SELECT name, coll, "desc" AS d FROM pragma_index_xinfo(?) WHERE key = 1 ORDER BY seqno"#,
                                                    arguments: [str(ix, "name")])
                            .map { [S(str($0, "name")), S(str($0, "coll")), I($0["d"] ?? 0)].joined(separator: " ") }
                        t.autoIndexes.insert(([S(str(ix, "origin")), I(ix["u"] ?? 0), I(ix["partial"] ?? 0), I(cols.count)] + cols)
                            .joined(separator: " "))
                    }
                }
                fp.tables[name] = t
            case "index":
                guard let sql else { continue } // an automatic index: part of its table's definition
                fp.indexes[name] = Object(table: str(r, "tbl_name"), sql: ContractSQL.normalise(sql))
            case "trigger":
                fp.triggers[name] = Object(table: str(r, "tbl_name"), sql: ContractSQL.normalise(sql ?? ""))
            case "view":
                fp.views[name] = Object(table: str(r, "tbl_name"), sql: ContractSQL.normalise(sql ?? ""))
            default:
                continue
            }
        }
        return fp
    }

    private static func S(_ s: String) -> String { "S" + ContractSQL.hexUTF8(s) }
    private static func I(_ n: Int) -> String { "I\(n)" }

    /// The fingerprint as sorted lines, every string hex-encoded as in the §5.3 dump.
    public static func lines(_ fp: Fingerprint) -> [String] {
        var out: [String] = []
        for (name, t) in fp.tables {
            out.append("\(t.virtual ? "V" : "T") \(S(name))")
            for c in t.columns.values {
                out.append(["C", S(name), S(c.name), S(c.type), I(c.notnull), c.dflt.map(S) ?? "N", I(c.pk), I(c.hidden),
                            S(c.collation)].joined(separator: " "))
            }
            for a in t.autoIndexes { out.append("A \(S(name)) \(a)") }
            for f in t.foreignKeys.keys { out.append("F \(S(name)) \(f)") }
            for k in t.checks { out.append("K \(S(name)) \(S(k))") }
        }
        for (name, o) in fp.indexes { out.append("I \(S(name)) \(S(o.table)) \(S(o.sql))") }
        for (name, o) in fp.triggers { out.append("R \(S(name)) \(S(o.table)) \(S(o.sql))") }
        for (name, o) in fp.views { out.append("W \(S(name)) \(S(o.table)) \(S(o.sql))") }
        // Byte-wise, as the web sorts these all-ASCII lines.
        return out.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    public static func sha256(_ fp: Fingerprint) -> String {
        ContractSQL.hex(Array(SHA256.hash(data: Data((lines(fp).joined(separator: "\n") + "\n").utf8))))
    }

    public struct Check: Equatable, Sendable {
        /// What makes the file differ from the expected shape; empty when it matches.
        public var differences: [String] = []
        /// What the file has beyond the shape that the rules allow (§6.5).
        public var extras: [String] = []
    }

    /// Compare a file's fingerprint with an expected one (§6.5), with the same rules and
    /// messages as the web's `shapeCheck`.
    public static func check(_ actual: Fingerprint, against expected: Fingerprint,
                             knownTables: [String] = ContractKnownExtras.tables,
                             knownIndexes: [String] = ContractKnownExtras.indexes,
                             knownTriggers: [String] = ContractKnownExtras.triggers) -> Check {
        var r = Check()
        for (name, want) in expected.tables.sorted(by: { $0.key < $1.key }) {
            guard let got = actual.tables[name] else { r.differences.append("missing table \(name)"); continue }
            if got.virtual != want.virtual {
                r.differences.append("table \(name): \(want.virtual ? "expected" : "unexpected") virtual table")
                continue
            }
            var extraCols: Set<String> = []
            for (col, wc) in want.columns.sorted(by: { $0.key < $1.key }) {
                if let gc = got.columns[col] {
                    if gc.described != wc.described {
                        r.differences.append("column \(name).\(col) is \(gc.described), expected \(wc.described)")
                    }
                } else {
                    r.differences.append("missing column \(name).\(col)")
                }
            }
            for (col, gc) in got.columns.sorted(by: { $0.key < $1.key }) where want.columns[col] == nil {
                extraCols.insert(col)
                if rebuiltTables.contains(name) { r.differences.append("unknown column \(name).\(col)") }
                else if gc.notnull != 0 && gc.dflt == nil { r.differences.append("extra column \(name).\(col) is NOT NULL without a default") }
                else { r.extras.append("column \(name).\(col)") }
            }
            for fk in want.foreignKeys.keys.sorted() where got.foreignKeys[fk] == nil {
                r.differences.append("table \(name): missing foreign key \(fk)")
            }
            for (fk, from) in got.foreignKeys.sorted(by: { $0.key < $1.key }) where want.foreignKeys[fk] == nil {
                if extraCols.contains(from) && !rebuiltTables.contains(name) { r.extras.append("table \(name): foreign key on \(from)") }
                else { r.differences.append("table \(name): unexpected foreign key \(fk)") }
            }
            for a in want.autoIndexes.sorted() where !got.autoIndexes.contains(a) {
                r.differences.append("table \(name): missing automatic index \(a)")
            }
            for a in got.autoIndexes.sorted() where !want.autoIndexes.contains(a) {
                r.differences.append("table \(name): unexpected automatic index \(a)")
            }
            for k in want.checks.sorted() where !got.checks.contains(k) { r.differences.append("table \(name): missing \(k)") }
            for k in got.checks.sorted() where !want.checks.contains(k) {
                if rebuiltTables.contains(name) { r.differences.append("table \(name): unexpected \(k)") }
                else { r.extras.append("table \(name): \(k)") }
            }
        }
        for name in actual.tables.keys.sorted() where expected.tables[name] == nil {
            if knownTables.contains(name) { r.extras.append("table \(name)") }
            else { r.differences.append("unknown table \(name)") }
        }
        func objects(_ kind: String, _ want: [String: Object], _ got: [String: Object], _ known: [String]) {
            for (name, w) in want.sorted(by: { $0.key < $1.key }) {
                if let g = got[name] {
                    if g != w { r.differences.append("\(kind) \(name) differs") }
                } else {
                    r.differences.append("missing \(kind) \(name)")
                }
            }
            for name in got.keys.sorted() where want[name] == nil {
                if known.contains(name) { r.extras.append("\(kind) \(name)") }
                else { r.differences.append("unknown \(kind) \(name)") }
            }
        }
        objects("index", expected.indexes, actual.indexes, knownIndexes)
        objects("trigger", expected.triggers, actual.triggers, knownTriggers)
        objects("view", expected.views, actual.views, [])
        return r
    }

    /// The row counts a contract step must leave as they were (§6.6), unless its step.json
    /// declares them in `changes_counts`. `<table>` counts rows, `<table>.<column>` non-null
    /// values; a table or column the file doesn't have counts 0. The web's
    /// `CONTRACT_COUNT_KEYS` is the same list.
    public static let countKeys = Projection.canonicalTables + [
        "entries_fts",
        "entries.group_id", "entries.interledger_link_id", "entries.refunded_entry_id",
        "postings.category_id", "categories.parent_id", "scheduled_templates.category_id",
    ]

    public static func counts(_ db: Database) throws -> [String: Int] {
        var out: [String: Int] = [:]
        for key in countKeys {
            let parts = key.split(separator: ".").map(String.init)
            let table = parts[0]
            let column = parts.count > 1 ? parts[1] : nil
            let cols = try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info(?)", arguments: [table])
            let exists = try Int.fetchOne(db, sql: "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
                                          arguments: [table]) != nil
            guard exists, column.map(cols.contains) ?? true else { out[key] = 0; continue }
            let sql = column.map { "SELECT COUNT(\"\($0)\") FROM \"\(table)\"" } ?? "SELECT COUNT(*) FROM \"\(table)\""
            out[key] = try Int.fetchOne(db, sql: sql) ?? 0
        }
        return out
    }

    /// The fixed values every shape build and harness run uses (§5.3).
    public static let harnessNow = "2027-01-01T00:00:00Z"
    public static let harnessInstanceId = "00000000-0000-4000-8000-000000000001"

    /// The connection pragmas both apps run ledgers under.
    public static func applyPragmas(_ db: Database) throws {
        try db.execute(sql: "PRAGMA foreign_keys = ON")
        try db.execute(sql: "PRAGMA legacy_alter_table = OFF")
    }

    /// `shapeAt(v)` without the cache (§2.6.2): the baseline, then every step with version
    /// ≤ v, run by the contract runner on an empty in-memory database, read back.
    public static func build(upTo v: String, baselineDDL: String = BaselineSchema.ddl,
                             steps: [ContractStep] = ContractSteps.all,
                             paired: [String: ContractPairedStep] = ContractPairedSteps.registry) throws -> Fingerprint {
        let queue = try DatabaseQueue()
        return try queue.writeWithoutTransaction { db in
            try applyPragmas(db)
            try db.execute(sql: baselineDDL)
            try ContractRunner.run(db, steps: steps, now: harnessNow, instanceId: harnessInstanceId,
                                   appVersion: "contract", paired: paired, upTo: v)
            return try fingerprint(db)
        }
    }

    private static let cache = ContractLock<[String: Fingerprint]>([:])

    /// The shape a ledger has after contract step `v`, cached for the life of the process.
    public static func shapeAt(_ v: String) throws -> Fingerprint {
        if let hit = cache.withLock({ $0[v] }) { return hit }
        let shape = try build(upTo: v)
        cache.withLock { $0[v] = shape }
        return shape
    }

    /// A fresh database from one DDL text, fingerprinted.
    public static func fingerprint(ofDDL ddl: String) throws -> Fingerprint {
        let queue = try DatabaseQueue()
        return try queue.writeWithoutTransaction { db in
            try applyPragmas(db)
            try db.execute(sql: ddl)
            return try fingerprint(db)
        }
    }
}

/// A minimal lock around a value .
final class ContractLock<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
