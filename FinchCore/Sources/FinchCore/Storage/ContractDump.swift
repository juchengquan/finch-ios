import Foundation
import CryptoKit
import GRDB

/// The cross-engine dump (plans/2026-12-15-contract-and-versions-design.md §5.3), the
/// re-derive statements (§2.6.2 step 2) and canonical JSON. The web's `contract-dump.ts`
/// writes the same bytes; the era harness compares the two through sha256s of these dumps.
///
/// Lines: `T <table>`, then `R <cells>` per row ordered by primary key (else every column),
/// columns in name order; `A <table>` for a dumped table the file doesn't have; then
/// `FP <line>` per shape-fingerprint line. Cells: `N`, `I<int64>`, `F<16 hex of the
/// IEEE-754 bits>`, `S<hex of the stored UTF-8>`, `B<hex>`.
public enum ContractDump {
    /// The db_metadata columns that are shared data (§5.3); the later ones arrive with step 6.
    public static let metadataColumns = [
        "contract_version", "schema_version", "min_reader_version", "lowered_pending", "last_audit",
        "instance_id", "change_count", "lineage", "history_unknown",
    ]

    private static func quote(_ ident: String) -> String { "\"" + ident.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    private static func cell(_ type: String, _ value: DatabaseValue) throws -> String {
        switch (type, value.storage) {
        case ("null", _): return "N"
        case ("integer", .int64(let i)): return "I\(i)"
        case ("real", .double(let d)): return "F" + String(format: "%016llx", d.bitPattern)
        case ("text", .string(let s)): return "S" + s
        case ("blob", .string(let s)): return "B" + s
        default: throw DatabaseError(message: "contract dump: unexpected cell \(type) \(value)")
        }
    }

    private static func dumpTable(_ db: Database, _ table: String, columns: [String], orderBy: [String]) throws -> [String] {
        let cols = columns.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let select = cols.enumerated().map { i, c in
            "typeof(\(quote(c))) AS t\(i), CASE WHEN typeof(\(quote(c))) IN ('text','blob') THEN lower(hex(\(quote(c)))) ELSE \(quote(c)) END AS v\(i)"
        }.joined(separator: ", ")
        let order = (orderBy.isEmpty ? cols : orderBy).map(quote).joined(separator: ", ")
        var out = ["T " + table]
        for row in try Row.fetchAll(db, sql: "SELECT \(select) FROM \(quote(table)) ORDER BY \(order)") {
            out.append("R " + (try cols.indices.map { i in try cell(row["t\(i)"] ?? "", row["v\(i)"]) }).joined(separator: " "))
        }
        return out
    }

    /// The §5.3 dump of a ledger.
    public static func dump(_ db: Database) throws -> String {
        var lines: [String] = []
        let dumped = (Projection.canonicalTables + ["db_metadata", "entries_fts"])
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        for table in dumped {
            guard try db.tableExists(table) else { lines.append("A " + table); continue }
            let columns = try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info(?)", arguments: [table])
            switch table {
            case "entries_fts":
                lines += try dumpTable(db, table, columns: ["id", "description", "notes"], orderBy: [])
            case "db_metadata":
                lines += try dumpTable(db, table, columns: metadataColumns.filter(columns.contains), orderBy: ["id"])
            default:
                let pk = try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info(?) WHERE pk > 0 ORDER BY pk",
                                             arguments: [table])
                lines += try dumpTable(db, table, columns: columns, orderBy: pk)
            }
        }
        lines += try ContractShape.lines(ContractShape.fingerprint(db)).map { "FP " + $0 }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func sha256(_ text: String) -> String {
        ContractSQL.hex(Array(SHA256.hash(data: Data(text.utf8))))
    }

    /// Re-derive what old code may have left wrong (§2.6.2 step 2): cached balances, the
    /// full-text index, and `pending_kind` with `:today` from `now`. The web runs the same
    /// statements (`REDERIVE_SQL`).
    /// The balance goes to the precision the cache keeps: 3 decimals for a
    /// 3-decimal currency, 2 otherwise (#926), so a recovered dinar balance keeps
    /// its fils.
    public static let rederiveSQL = [
        """
        UPDATE accounts SET current_balance = ROUND(COALESCE((
           SELECT SUM(p.amount) FROM postings p JOIN entries e ON e.id = p.entry_id
            WHERE p.account_id = accounts.id AND e.status = 'confirmed'), 0), \(Currencies.balanceDigitsSQL("accounts.currency")))
        """,
        "DELETE FROM entries_fts",
        """
        INSERT INTO entries_fts (id, description, notes)
           SELECT id, COALESCE(description, ''), COALESCE(notes, '') FROM entries
        """,
        "UPDATE entries SET pending_kind = NULL WHERE status <> 'pending' AND pending_kind IS NOT NULL",
        """
        UPDATE entries SET pending_kind = CASE WHEN date > ? THEN 'upcoming' ELSE 'due' END
          WHERE status = 'pending' AND pending_kind IS NULL
        """,
    ]

    /// One transaction, on a connection outside any transaction.
    public static func rederive(_ db: Database, now: String) throws {
        let today = String(now.prefix(10))
        try db.inTransaction(.immediate) {
            for sql in rederiveSQL {
                try db.execute(sql: sql, arguments: sql.contains("?") ? [today] : [])
            }
            return .commit
        }
    }
}

/// Canonical JSON (§5.3) for every JSON value written into a shared column: object keys
/// sorted by UTF-16 code unit, no whitespace, integers only, `/` not escaped. Strings are
/// escaped exactly as JavaScript's `JSON.stringify` does. The web's `canonicalJson` matches
/// it on `contract/fixtures/canonical-json.json`.
public enum CanonicalJSON {
    public struct NotCanonical: Error, CustomStringConvertible {
        public let description: String
    }

    /// Encode a value as `JSONSerialization` gives it (dictionaries, arrays, strings,
    /// NSNumber integers and booleans, NSNull).
    public static func encode(_ value: Any) throws -> String {
        var out = ""
        try write(value, into: &out)
        return out
    }

    private static func write(_ value: Any, into out: inout String) throws {
        switch value {
        case is NSNull:
            out += "null"
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { out += n.boolValue ? "true" : "false"; return }
            let d = n.doubleValue
            // Up to 2^53 inclusive: every such integer is exact, and 2^53 is the lineage's
            // sentinel (§7.1). Above it two integers can share one number.
            guard d == d.rounded(), abs(d) <= 9_007_199_254_740_992 else {
                throw NotCanonical(description: "canonical JSON holds integers up to 2^53 only, got \(n)")
            }
            out += String(n.int64Value)
        case let s as String:
            string(s, into: &out)
        case let a as [Any]:
            out += "["
            for (i, v) in a.enumerated() {
                if i > 0 { out += "," }
                try write(v, into: &out)
            }
            out += "]"
        case let o as [String: Any]:
            out += "{"
            for (i, k) in o.keys.sorted(by: { $0.utf16.lexicographicallyPrecedes($1.utf16) }).enumerated() {
                if i > 0 { out += "," }
                string(k, into: &out)
                out += ":"
                try write(o[k]!, into: &out)
            }
            out += "}"
        default:
            throw NotCanonical(description: "canonical JSON can't hold \(type(of: value))")
        }
    }

    private static func string(_ s: String, into out: inout String) {
        out += "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        out += "\""
    }
}
