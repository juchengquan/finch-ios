import Foundation
import GRDB
import SQLite3

/// The version probe: before a ledger is opened for real or imported, a read-only
/// look decides whether this build can safely read it
/// (plans/2026-12-15-contract-and-versions-design.md §2.1, §2.1.1).
///
/// `probe` runs before any pragma write, migration or seed. It opens read-only;
/// when SQLite can't read the file that way because a crash left it half-written
/// (a hot journal, a WAL needing recovery or its sidecars), it does ONE recovery
/// open (read-write, no pragmas, one read, close) and tries again. `admit` then
/// turns what it found into admit or refuse.
///
/// The web's `lib/db/core/version-probe.ts` is the same check; the fixtures in
/// `FinchCoreTests/VersionProbe` hold both engines to the same answers.
///
/// Library only: nothing calls it yet. Wiring it into `bootstrap` and `stage` is
/// a later step.
public enum VersionProbe {
    /// `live`: the app's own ledger file. `import`: a file about to replace it.
    public enum Purpose: Sendable { case live, `import` }

    public enum MalformedReason: String, Equatable, Sendable {
        case cannotOpen, unreadableVersion, inconsistent
    }

    public enum Probe: Equatable, Sendable {
        /// No ledger yet: this build makes a new one. Live files only.
        case fresh
        /// Nothing to import: a missing or empty file would replace the ledger with nothing.
        case noLedger
        /// Another connection held the file past the busy timeout. Not malformed.
        case busy
        /// `categories` has no `system` column: a file from before double-entry.
        case preDoubleEntry
        case malformed(MalformedReason)
        /// `schema`: `db_metadata.schema_version`, `""` without a metadata row.
        /// `contract`: `contract_version`, nil on every file from before the contract.
        /// `floor`: the oldest reader that can read it (design §1.4).
        /// `freshVisit`: an older build wrote it since a newer one did (§2.6).
        /// `lowered`: `freshVisit`, or a recovery from one that hasn't finished.
        /// It never refuses on its own.
        case file(schema: String, contract: String?, floor: String, freshVisit: Bool, lowered: Bool)
    }

    public enum Refusal: Equatable, Sendable {
        case noLedger, busy, predatesDoubleEntry, unreadableVersion
        case needsNewerApp(floor: String)

        /// The reason's name, as the web spells it.
        public var name: String {
            switch self {
            case .noLedger: return "noLedger"
            case .busy: return "busy"
            case .predatesDoubleEntry: return "predatesDoubleEntry"
            case .unreadableVersion: return "unreadableVersion"
            case .needsNewerApp: return "needsNewerApp"
            }
        }
    }

    public enum Admission: Equatable, Sendable {
        case admit
        case refuse(Refusal)
    }

    /// How long the probe waits on another connection's lock (design §2.1.1). The
    /// lock may be the widget, the share extension or an App Intent.
    public static let busyTimeout: TimeInterval = 5

    /// A version field is `YYYY-MM-DDTHH:MM:SSZ` in ASCII digits, compared
    /// byte-wise (design §1.2).
    public static func isISOVersion(_ s: String) -> Bool {
        let b = Array(s.utf8)
        guard b.count == 20 else { return false }
        let fixed: [Int: UInt8] = [4: 0x2D, 7: 0x2D, 10: 0x54, 13: 0x3A, 16: 0x3A, 19: 0x5A]   // - - T : : Z
        for (i, c) in b.enumerated() {
            if let want = fixed[i] { guard c == want else { return false } }
            else { guard (0x30...0x39).contains(c) else { return false } }
        }
        return true
    }

    /// SQLITE_READONLY_ROLLBACK (776), SQLITE_READONLY_RECOVERY (264) and
    /// SQLITE_CANTOPEN (14): a read-only connection can't read the file until
    /// something rolls back or recovers it, or makes its WAL sidecars.
    static func needsRecoveryOpen(_ error: Error) -> Bool {
        guard let e = error as? DatabaseError else { return false }
        return e.extendedResultCode.rawValue == 776 || e.extendedResultCode.rawValue == 264
            || e.resultCode == .SQLITE_CANTOPEN
    }

    private static func isBusy(_ error: Error) -> Bool {
        (error as? DatabaseError)?.resultCode == .SQLITE_BUSY
    }

    /// Look at the ledger at `url` without changing it. Errors other than the three
    /// the recovery open answers, and busy, are not the probe's to classify: they
    /// propagate, as any open failure does today.
    public static func probe(at url: URL, purpose: Purpose,
                             busyTimeout: TimeInterval = VersionProbe.busyTimeout) throws -> Probe {
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            guard errno == ENOENT || errno == ENOTDIR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return purpose == .live ? .fresh : .noLedger
        }
        // A folder (or anything else that isn't a file) where the ledger should be:
        // nothing to open. Opened anyway it fails differently by driver (the web
        // server's better-sqlite3 throws SQLITE_IOERR_READ), so both engines
        // classify it before any open.
        guard (st.st_mode & S_IFMT) == S_IFREG else { return .malformed(.cannotOpen) }
        do {
            return try readOnly(url, purpose: purpose, busyTimeout: busyTimeout)
        } catch {
            if isBusy(error) { return .busy }
            guard needsRecoveryOpen(error) else { throw error }
        }
        // At most once per probe; a second failure is the file's, not the crash's.
        do {
            try recoveryOpen(url, busyTimeout: busyTimeout)
            return try readOnly(url, purpose: purpose, busyTimeout: busyTimeout)
        } catch {
            return isBusy(error) ? .busy : .malformed(.cannotOpen)
        }
    }

    /// Design §2.1.1: read-write with no pragmas, `SELECT count(*) FROM
    /// sqlite_master`, close. SQLite itself rolls back a hot journal, recovers a
    /// WAL, and (as the last connection) checkpoints it; each leaves only committed
    /// content. No finch SQL.
    ///
    /// SQLite's own C API rather than GRDB, whose read-write open always passes
    /// SQLITE_OPEN_CREATE: without it, a ledger removed between the probe's check
    /// and this open fails here instead of coming back as an empty file. It is the
    /// same system SQLite GRDB uses.
    static func recoveryOpen(_ url: URL, busyTimeout: TimeInterval) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close_v2(handle) }
        func failure(_ code: Int32) -> DatabaseError {
            DatabaseError(resultCode: ResultCode(rawValue: code),
                          message: handle.map { String(cString: sqlite3_errmsg($0)) })
        }
        guard rc == SQLITE_OK, let db = handle else { throw failure(handle.map { sqlite3_extended_errcode($0) } ?? rc) }
        sqlite3_extended_result_codes(db, 1)
        sqlite3_busy_timeout(db, Int32(busyTimeout * 1000))
        let read = sqlite3_exec(db, "SELECT count(*) FROM sqlite_master", nil, nil, nil)
        guard read == SQLITE_OK else { throw failure(sqlite3_extended_errcode(db)) }
    }

    private static func readOnly(_ url: URL, purpose: Purpose, busyTimeout: TimeInterval) throws -> Probe {
        var config = Configuration()
        config.readonly = true
        config.foreignKeysEnabled = false
        config.busyMode = .timeout(busyTimeout)
        let queue = try DatabaseQueue(path: url.path, configuration: config)
        defer { try? queue.close() }
        return try queue.inDatabase { db in try classify(db, purpose: purpose) }
    }

    private static func classify(_ db: Database, purpose: Purpose) throws -> Probe {
        let tables = Set(try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\'
            """))
        // An empty file is not a backup.
        if tables.isEmpty { return purpose == .live ? .fresh : .noLedger }

        if tables.contains("categories") {
            let cols = try Row.fetchAll(db, sql: "PRAGMA table_info(categories)").map { $0["name"] as String? }
            if !cols.contains("system") { return .preDoubleEntry }
        }

        let meta = tables.contains("db_metadata")
            ? try Row.fetchOne(db, sql: "SELECT * FROM db_metadata WHERE id = 1") : nil
        return fromMetadata(meta)
    }

    /// Design §2.1, from `SELECT * FROM db_metadata WHERE id = 1`: no table or no
    /// row reads as schema `""` and the rest NULL. Also what an export reads its
    /// versions with.
    static func fromMetadata(_ meta: Row?) -> Probe {
        func value(_ column: String) -> DatabaseValue {
            guard let meta, meta.hasColumn(column) else { return .null }
            return meta[column] as DatabaseValue
        }
        /// nil for NULL; the text for TEXT; `.some(nil)` for anything else, which no
        /// version can be.
        func text(_ column: String) -> String?? {
            switch value(column).storage {
            case .null: return .none
            case .string(let s): return .some(s)
            default: return .some(nil)
            }
        }
        let unreadable = Probe.malformed(.unreadableVersion)
        let s: String
        switch text("schema_version") {
        case .none: s = ""
        case .some(.some(let v)) where v.isEmpty || isISOVersion(v): s = v
        default: return unreadable
        }
        var c: String?
        switch text("contract_version") {
        case .none: c = nil
        case .some(.some(let v)) where isISOVersion(v): c = v
        default: return unreadable
        }
        var m: String?
        switch text("min_reader_version") {
        case .none: m = nil
        case .some(.some(let v)) where isISOVersion(v): m = v
        default: return unreadable
        }

        // A new build writes all three in one transaction; only tampering splits them.
        if (c == nil) != (m == nil) { return .malformed(.inconsistent) }
        if let c, let m, m > c { return .malformed(.inconsistent) }

        let freshVisit = c.map { s < $0 } ?? false
        let pending: Bool
        switch value("lowered_pending").storage {
        case .int64(let n): pending = n == 1
        case .double(let d): pending = d == 1
        default: pending = false
        }
        // `m` is set exactly when `c` is (checked above): a contract file's floor
        // is its min_reader_version, any other file's its schema_version.
        return .file(schema: s, contract: c, floor: m ?? s,
                     freshVisit: freshVisit, lowered: freshVisit || pending)
    }

    /// The pack format for a database this build exports (design §1.6): "2" when
    /// its floor is above `Schema.frozenVersion`, and for any database the probe
    /// wouldn't admit, so a build that can't check floors refuses it; otherwise
    /// "1", which every build reads.
    public static func packFormat(for p: Probe) -> String {
        if case let .file(_, _, floor, _, _) = p { return floor > Schema.frozenVersion ? "2" : "1" }
        return "2"
    }

    /// Turn a probe into admit or refuse, with the manifest's `min_reader_version`
    /// when there is one. It counts only when it is a version; the stricter of it
    /// and the database's floor wins (design §1.1).
    public static func admit(_ p: Probe, manifest: PackManifest? = nil,
                             readerVersion: String = Schema.version) -> Admission {
        admit(p, manifestMinReaderVersion: manifest?.minReaderVersion, readerVersion: readerVersion)
    }

    public static func admit(_ p: Probe, manifestMinReaderVersion claimed: String?,
                             readerVersion: String = Schema.version) -> Admission {
        switch p {
        case .fresh: return .admit
        case .noLedger: return .refuse(.noLedger)
        case .busy: return .refuse(.busy)
        case .preDoubleEntry: return .refuse(.predatesDoubleEntry)
        case .malformed: return .refuse(.unreadableVersion)
        case let .file(_, _, floor, _, _):
            var f = floor
            if let claimed, isISOVersion(claimed), claimed > f { f = claimed }
            return f > readerVersion ? .refuse(.needsNewerApp(floor: f)) : .admit
        }
    }
}
