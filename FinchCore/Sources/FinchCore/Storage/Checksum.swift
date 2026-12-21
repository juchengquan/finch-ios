import Foundation
import CryptoKit
import GRDB

/// The backup checksum (contract/README.md, "The backup checksum"): SHA-256 over a
/// deterministic row dump of the canonical tables, stamped into `db_metadata.checksum`
/// on export and verified on import. Mirrors the web's `lib/db/core/checksum.ts`.
///
/// Version-aware (#1018): new exports cover all 18 `Projection.canonicalTables`. Packs
/// exported before `holdings`, `rules` and `budget_groups` were added carry a digest
/// over the frozen 15-table list (`legacyTables`), so verification accepts either
/// digest. A new table is always appended after `app_state`; never insert or reorder.
///
/// The dump excludes `db_metadata` itself, otherwise the checksum would depend on its
/// own value. Per table: `"<table>\n"`, then one line per row sorted by `id` (when the
/// table has one; else by every column), each a JSON object with its keys sorted and
/// the values as the SQLite driver returns them, then `"\n"`. A missing table (or one
/// whose rows cannot be read) hashes as `"<table>\n[]\n"`.
public enum Checksum {
    /// The canonical tables as they stood before #1018, in their original order: the
    /// exact input old packs' `db_metadata.checksum` was computed over. Frozen; never
    /// add to or reorder this list.
    public static let legacyTables: [String] = [
        "ledgers",
        "account_groups",
        "accounts",
        "categories",
        "counterparties",
        "entries",
        "postings",
        "entry_tags",
        "entry_attachments",
        "budgets",
        "tags",
        "scheduled_templates",
        "scheduled_splits",
        "exchange_rates",
        "app_state",
    ]

    /// Deterministically dump the given tables and hash them. Defaults to the current
    /// 18-table `Projection.canonicalTables`.
    public static func compute(_ db: Database, tables: [String] = Projection.canonicalTables) throws -> String {
        var hash = SHA256()
        func feed(_ s: String) { hash.update(data: Data(s.utf8)) }

        for table in tables {
            let info: [Row]
            do {
                info = try Row.fetchAll(db, sql: "PRAGMA table_info(\(quote(table)))")
            } catch {
                feed("\(table)\n[]\n")
                continue
            }
            if info.isEmpty {
                feed("\(table)\n[]\n")
                continue
            }
            let columns = info.compactMap { $0["name"] as String? }
            let hasId = columns.contains("id")
            let orderBy = hasId ? quote("id") : columns.map(quote).joined(separator: ", ")
            let rows: [Row]
            do {
                rows = try Row.fetchAll(db, sql: "SELECT * FROM \(quote(table)) ORDER BY \(orderBy)")
            } catch {
                feed("\(table)\n[]\n")
                continue
            }
            feed("\(table)\n")
            for row in rows {
                feed(jsJSONObject(row))
                feed("\n")
            }
        }
        return ContractSQL.hex(Array(hash.finalize()))
    }

    public static func compute(_ queue: DatabaseQueue, tables: [String] = Projection.canonicalTables) throws -> String {
        try queue.read { try compute($0, tables: tables) }
    }

    /// Verify a stored checksum against the current 18-table dump, else the frozen
    /// 15-table one (packs exported before #1018). A digest matching neither is a
    /// mismatch.
    public static func verify(_ db: Database, stored: String) throws -> Bool {
        if stored == (try compute(db)) { return true }
        return stored == (try compute(db, tables: legacyTables))
    }

    /// The checksum recorded in `db_metadata`, or nil when the file carries none (or
    /// has no metadata row / column).
    public static func stored(in db: Database) throws -> String? {
        guard try db.tableExists("db_metadata") else { return nil }
        let columns = try db.columns(in: "db_metadata").map(\.name)
        guard columns.contains("checksum"),
              let row = try Row.fetchOne(db, sql: "SELECT checksum FROM db_metadata WHERE id = 1"),
              let value = row["checksum"] as String?, !value.isEmpty else { return nil }
        return value
    }

    public static func stored(in queue: DatabaseQueue) throws -> String? {
        try queue.read { try stored(in: $0) }
    }

    /// True when the file carries no checksum, or the stored one matches either the
    /// current 18-table digest or the legacy 15-table digest.
    public static func verifyStored(_ db: Database) throws -> Bool {
        guard let stored = try stored(in: db) else { return true }
        return try verify(db, stored: stored)
    }

    // MARK: - JavaScript JSON.stringify compatibility

    private static func quote(_ ident: String) -> String {
        "\"" + ident.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// One row as `JSON.stringify` writes the driver's object: keys sorted by UTF-16
    /// code unit (JavaScript's default `.sort()`), values with JS number and string
    /// formatting. The web's `checksum.ts` hashes exactly this text.
    private static func jsJSONObject(_ row: Row) -> String {
        var out = "{"
        let names = row.columnNames.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
        for (i, name) in names.enumerated() {
            if i > 0 { out += "," }
            out += jsString(name)
            out += ":"
            out += jsValue(row[name] as DatabaseValue)
        }
        out += "}"
        return out
    }

    private static func jsValue(_ value: DatabaseValue) -> String {
        switch value.storage {
        case .null: return "null"
        case .int64(let i): return jsNumber(Double(i))
        case .double(let d): return jsNumber(d)
        case .string(let s): return jsString(s)
        case .blob:
            // No canonical table has a BLOB column; keep the output deterministic if
            // one ever appears without crashing the dump.
            return "[]"
        }
    }

    /// JavaScript `JSON.stringify` string encoding: escape `"`, `\` and C0 controls
    /// (`\b \f \n \r \t`, else `\u00xx`); leave everything else, including `/` and
    /// non-ASCII, as raw UTF-8.
    static func jsString(_ s: String) -> String {
        var out = "\""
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
        return out
    }

    /// JavaScript `Number::toString` (as `JSON.stringify` uses): shortest round-trip
    /// decimal, no `.0` on integers, fixed notation for `1e-6 <= |x| < 1e21`, and an
    /// exponent with no leading zero (`1e-7`, `1e+21`). Non-finite numbers serialize
    /// as `null`; `-0` as `0`.
    static func jsNumber(_ d: Double) -> String {
        if d.isNaN || d.isInfinite { return "null" }
        if d == 0 { return "0" }
        let negative = d < 0
        let source = String(abs(d))

        var mantissa = source
        var exponent = 0
        if let ei = source.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            mantissa = String(source[..<ei])
            exponent = Int(source[source.index(after: ei)...]) ?? 0
        }
        var digits = mantissa
        var dotPos = digits.count
        if let di = digits.firstIndex(of: ".") {
            dotPos = digits.distance(from: digits.startIndex, to: di)
            digits.remove(at: di)
        }
        // value = int(digits) * 10^(exponent + dotPos - digits.count)
        let chars = Array(digits)
        var first = 0
        while first < chars.count && chars[first] == "0" { first += 1 }
        guard first < chars.count else { return "0" }
        let significant = Array(chars[first...])
        let baseExp = exponent + dotPos - chars.count

        // Strip trailing zeros into the exponent: D * 10^E with D k digits.
        var trimmed = significant
        while trimmed.count > 1 && trimmed.last == "0" { trimmed.removeLast() }
        let k = trimmed.count
        let e = baseExp + (significant.count - k)
        // ECMAScript: value = digits * 10^(n-k).
        let n = e + k
        let text = String(trimmed)

        let body: String
        if k <= n && n <= 21 {
            body = text + String(repeating: "0", count: n - k)
        } else if 0 < n && n <= 21 {
            let split = text.index(text.startIndex, offsetBy: n)
            body = String(text[..<split]) + "." + String(text[split...])
        } else if -6 < n && n <= 0 {
            body = "0." + String(repeating: "0", count: -n) + text
        } else {
            let head = k == 1 ? text : String(text.prefix(1)) + "." + String(text.dropFirst())
            let exp = n - 1
            body = head + "e" + (exp >= 0 ? "+" : "-") + String(abs(exp))
        }
        return (negative ? "-" : "") + body
    }
}
