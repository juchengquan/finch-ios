import Foundation

/// The SQL text rules the contract compares by (plans/2026-12-15-contract-and-versions-design.md
/// §6.4, §6.5). The web's `contract-sql.ts` implements the same rules character for
/// character: both engines' shape fingerprints must be byte-equal, so every rule is written
/// over ASCII only and copies any other character through unchanged. Both run the shared
/// vector in `contract/fixtures/sql-normalise.json`.
public enum ContractSQL {
    private static let ws: Set<Unicode.Scalar> = [" ", "\t", "\n", "\r", "\u{0C}", "\u{0B}"]
    private static let tight: Set<Unicode.Scalar> = ["(", ")", ",", ";"]

    private static func isSimpleIdent(_ s: [Unicode.Scalar]) -> Bool {
        guard let first = s.first, first.isASCII, first == "_" || (first.properties.isAlphabetic) else { return false }
        return s.allSatisfy { $0.isASCII && ($0 == "_" || $0.properties.isAlphabetic || ("0"..."9").contains($0)) }
    }

    private static func isIdentChar(_ c: Unicode.Scalar) -> Bool {
        c.isASCII && (c == "_" || c == "$" || c.properties.isAlphabetic || ("0"..."9").contains(c))
    }

    /// Normalise SQL for comparison: comments removed; a double-quoted identifier that needs
    /// no quotes loses them; each run of ASCII whitespace becomes one space, none kept beside
    /// `(`, `)`, `,` or `;` nor at either end; a leading `CREATE … IF NOT EXISTS` loses its
    /// `IF NOT EXISTS`. String literals are copied exactly.
    public static func normalise(_ sql: String) -> String {
        let s = Array(sql.unicodeScalars)
        var out: [Unicode.Scalar] = []
        var pendingSpace = false
        func emit(_ part: ArraySlice<Unicode.Scalar>) {
            guard let head = part.first else { return }
            if pendingSpace, let last = out.last, !tight.contains(last), !tight.contains(head) { out.append(" ") }
            pendingSpace = false
            out.append(contentsOf: part)
        }
        let n = s.count
        var i = 0
        while i < n {
            let c = s[i]
            if c == "-", i + 1 < n, s[i + 1] == "-" {
                while i < n, s[i] != "\n" { i += 1 }
                pendingSpace = true
            } else if c == "/", i + 1 < n, s[i + 1] == "*" {
                var j = i + 2
                while j + 1 < n, !(s[j] == "*" && s[j + 1] == "/") { j += 1 }
                i = j + 1 < n ? j + 2 : n
                pendingSpace = true
            } else if c == "'" {
                var j = i + 1
                while j < n {
                    if s[j] == "'" {
                        if j + 1 < n, s[j + 1] == "'" { j += 2; continue }
                        break
                    }
                    j += 1
                }
                emit(s[i..<min(j + 1, n)])
                i = j + 1
            } else if c == "\"" {
                var j = i + 1
                var name: [Unicode.Scalar] = []
                while j < n {
                    if s[j] == "\"" {
                        if j + 1 < n, s[j + 1] == "\"" { name.append("\""); j += 2; continue }
                        break
                    }
                    name.append(s[j])
                    j += 1
                }
                emit(isSimpleIdent(name) ? name[...] : s[i..<min(j + 1, n)])
                i = j + 1
            } else if ws.contains(c) {
                pendingSpace = true
                i += 1
            } else {
                emit([c][...])
                i += 1
            }
        }
        return dropIfNotExists(String(String.UnicodeScalarView(out)))
    }

    /// `CREATE (UNIQUE |VIRTUAL |TEMP |TEMPORARY )?(TABLE|INDEX|TRIGGER|VIEW) IF NOT EXISTS `,
    /// ASCII case-insensitive, as the web's regex.
    private static func dropIfNotExists(_ s: String) -> String {
        let scalars = Array(s.unicodeScalars)
        var i = 0
        func word(_ w: String) -> Bool {
            let ws = Array(w.unicodeScalars)
            guard i + ws.count <= scalars.count else { return false }
            for (k, c) in ws.enumerated() where asciiUpper(scalars[i + k]) != c { return false }
            i += ws.count
            return true
        }
        guard word("CREATE ") else { return s }
        for q in ["UNIQUE ", "VIRTUAL ", "TEMPORARY ", "TEMP "] {
            let save = i
            if word(q) { break }
            i = save
        }
        var matched = false
        for kind in ["TABLE ", "INDEX ", "TRIGGER ", "VIEW "] {
            let save = i
            if word(kind) { matched = true; break }
            i = save
        }
        guard matched else { return s }
        let prefixEnd = i
        guard word("IF NOT EXISTS ") else { return s }
        return String(String.UnicodeScalarView(scalars[..<prefixEnd] + scalars[i...]))
    }

    private static func asciiUpper(_ c: Unicode.Scalar) -> Unicode.Scalar {
        ("a"..."z").contains(c) ? Unicode.Scalar(c.value - 32)! : c
    }

    /// Every CHECK clause of a CREATE TABLE statement, normalised, as `CHECK(<expression>)`.
    /// Comments are gone before the search, so a comment quoting a CHECK never matches (§6.4).
    public static func checkClauses(_ createTableSQL: String) -> [String] {
        let s = Array(normalise(createTableSQL).unicodeScalars)
        var out: [String] = []
        var i = 0
        let check = Array("CHECK".unicodeScalars)
        while i < s.count {
            let c = s[i]
            if c == "'" { i = skipLiteral(s, i); continue }
            if i + 5 <= s.count, (0..<5).allSatisfy({ asciiUpper(s[i + $0]) == check[$0] }),
               i == 0 || !isIdentChar(s[i - 1]) {
                var j = i + 5
                if j < s.count, s[j] == " " { j += 1 }
                if j < s.count, s[j] == "(" {
                    let end = matchParen(s, j)
                    out.append("CHECK" + String(String.UnicodeScalarView(s[j...end])))
                    i = end + 1
                    continue
                }
            }
            i += 1
        }
        return out
    }

    private static func skipLiteral(_ s: [Unicode.Scalar], _ i: Int) -> Int {
        var j = i + 1
        while j < s.count {
            if s[j] == "'" {
                if j + 1 < s.count, s[j + 1] == "'" { j += 2; continue }
                return j + 1
            }
            j += 1
        }
        return s.count
    }

    private static func matchParen(_ s: [Unicode.Scalar], _ open: Int) -> Int {
        var depth = 0
        var i = open
        while i < s.count {
            let c = s[i]
            if c == "'" { i = skipLiteral(s, i); continue }
            if c == "(" { depth += 1 } else if c == ")" {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return s.count - 1
    }

    private static let constraintWords: Set<String> = ["CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN"]

    /// The parts of a CREATE TABLE's definition list, normalised: split at the top-level
    /// commas, string literals and nested parentheses respected (the web's
    /// `tableDefinitionParts`).
    public static func tableDefinitionParts(_ createTableSQL: String) -> [String] {
        let s = Array(normalise(createTableSQL).unicodeScalars)
        var open = -1
        var i = 0
        while i < s.count {
            if s[i] == "'" { i = skipLiteral(s, i); continue }
            if s[i] == "(" { open = i; break }
            i += 1
        }
        guard open >= 0 else { return [] }
        let close = matchParen(s, open)
        var parts: [String] = []
        var depth = 0
        var start = open + 1
        var j = open + 1
        func trimmed(_ a: Int, _ b: Int) -> String {
            String(String.UnicodeScalarView(s[a..<max(a, b)])).trimmingCharacters(in: CharacterSet(charactersIn: " "))
        }
        while j < close {
            let c = s[j]
            if c == "'" { j = skipLiteral(s, j); continue }
            if c == "(" { depth += 1 } else if c == ")" { depth -= 1 } else if c == ",", depth == 0 {
                parts.append(trimmed(start, j))
                start = j + 1
            }
            j += 1
        }
        parts.append(trimmed(start, close))
        return parts.filter { !$0.isEmpty }
    }

    /// A part's words outside string literals and parentheses, ASCII-uppercased.
    private static func topLevelWords(_ part: String) -> [String] {
        let s = Array(part.unicodeScalars)
        var out = String.UnicodeScalarView()
        var depth = 0
        var i = 0
        while i < s.count {
            let c = s[i]
            if c == "'" { i = skipLiteral(s, i); out.append(" "); continue }
            if c == "(" { depth += 1; out.append(" ") } else if c == ")" { depth -= 1; out.append(" ") } else { out.append(depth == 0 ? asciiUpper(c) : " ") }
            i += 1
        }
        return String(out).split(separator: " ").map(String.init)
    }

    static func lowerASCII(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.map { ("A"..."Z").contains($0) ? Unicode.Scalar($0.value + 32)! : $0 }))
    }

    /// A part's first word as a column name: quotes removed, ASCII-lowercased.
    static func partName(_ part: String) -> String {
        let s = Array(part.unicodeScalars)
        guard let first = s.first else { return "" }
        var raw = String.UnicodeScalarView()
        switch first {
        case "\"":
            var i = 1
            while i < s.count {
                if s[i] == "\"" {
                    if i + 1 < s.count, s[i + 1] == "\"" { raw.append("\""); i += 2; continue }
                    break
                }
                raw.append(s[i]); i += 1
            }
        case "`", "[":
            let end: Unicode.Scalar = first == "`" ? "`" : "]"
            for c in s.dropFirst() { if c == end { break }; raw.append(c) }
        default:
            for c in s { if c == " " || c == "(" { break }; raw.append(c) }
        }
        return lowerASCII(String(raw))
    }

    private static func isConstraint(_ part: String) -> Bool {
        constraintWords.contains(topLevelWords(part).first ?? "")
    }

    /// Each column's declared COLLATE, ASCII-uppercased, by lowercased column name; BINARY
    /// when none is declared (the web's `columnCollations`).
    public static func columnCollations(_ createTableSQL: String) -> [String: String] {
        var out: [String: String] = [:]
        for part in tableDefinitionParts(createTableSQL) where !isConstraint(part) {
            let words = topLevelWords(part)
            var coll = "BINARY"
            if let at = words.firstIndex(of: "COLLATE"), at + 1 < words.count {
                coll = words[at + 1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
            out[partName(part)] = coll
        }
        return out
    }

    /// The lowercased columns whose foreign key is DEFERRABLE INITIALLY DEFERRED (the web's
    /// `deferredForeignKeyColumns`).
    public static func deferredForeignKeyColumns(_ createTableSQL: String) -> Set<String> {
        var out: Set<String> = []
        for part in tableDefinitionParts(createTableSQL) {
            let text = " " + topLevelWords(part).joined(separator: " ") + " "
            guard text.contains(" REFERENCES "), text.contains(" DEFERRABLE INITIALLY DEFERRED "),
                  !text.contains(" NOT DEFERRABLE ") else { continue }
            if !isConstraint(part) { out.insert(partName(part)); continue }
            // FOREIGN KEY ?(cols)
            let upper = String(String.UnicodeScalarView(part.unicodeScalars.map(asciiUpper)))
            guard let fk = upper.range(of: "FOREIGN KEY") else { continue }
            let afterKey = part[part.index(part.startIndex, offsetBy: upper.distance(from: upper.startIndex, to: fk.upperBound))...]
            guard let open = afterKey.firstIndex(of: "("), let close = afterKey[open...].firstIndex(of: ")") else { continue }
            for col in afterKey[afterKey.index(after: open)..<close].split(separator: ",") {
                out.insert(partName(col.trimmingCharacters(in: CharacterSet(charactersIn: " "))))
            }
        }
        return out
    }

    /// Lowercase hex of a string's UTF-8 bytes: the one spelling both engines share (§5.3).
    public static func hexUTF8(_ s: String) -> String {
        hex(Array(s.utf8))
    }

    static func hex(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".unicodeScalars)
        var out = String.UnicodeScalarView()
        for b in bytes {
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 0x0f)])
        }
        return String(out)
    }
}
