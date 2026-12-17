import Foundation
import GRDB

/// What finch does when it gets back a ledger an older finch opened in the meantime
/// (plans/2026-12-15-contract-and-versions-design.md §2.6.2, §2.6.3). The web's
/// `lib/db/core/lowered-recovery.ts` is the same algorithm.
///
/// A ledger is `lowered` when an older build has re-stamped its `schema_version` below its
/// `contract_version` (a fresh visit), or when a recovery from one isn't finished
/// (`db_metadata.lowered_pending = 1`). For the live ledger, `Migrations.runAll` runs:
///   0. a fresh visit is acknowledged once: the timeline ended (§7.1), the mirror restored,
///      `lowered_pending` set;
///   1. re-converge to `shapeAt(contract_version)`: triggers and indexes the shape doesn't
///      have are dropped (known extras aside), ones whose SQL differs are made again, what's
///      missing is made, and no table is ever dropped (one with rows is a
///      `brought-back-table` problem);
///   2. re-derive balances, the full-text index and `pending_kind`;
///   3. the full audit; 4. compared with `db_metadata.last_audit`;
///   5. a step waiting and new problems: HELD, nothing more written; otherwise the waiting
///      steps run, the audit is recorded and `lowered_pending` goes back to 0.
/// A ledger whose `contract_version` is above this build's is held with nothing written
/// (the skip case). An import runs steps 1–2 on its staged copy instead.
public enum LoweredRecovery {
    /// One problem as the recovery counts it: the audit's, or a table an older build brought back.
    public struct Problem: Equatable, Hashable, Sendable {
        public let code: String
        public let entryId: String?
        public let detail: String
        /// `code + ":" + (entryId ?? detail)` (§2.6.2 step 4).
        public var key: String { "\(code):\(entryId ?? detail)" }
        public init(code: String, entryId: String? = nil, detail: String) {
            self.code = code; self.entryId = entryId; self.detail = detail
        }
        public init(_ p: Audit.AuditProblem) { self.init(code: p.code.rawValue, entryId: p.entryId, detail: p.detail) }
    }

    public enum Live: Equatable, Sendable {
        /// Not lowered: nothing to recover.
        case none
        /// Its `contract_version` is above this build's: held, nothing written (Q12 d).
        case tooNew(contractVersion: String)
        /// New problems with a step waiting: held, not shown, until Upgrade anyway (Q12 c).
        case held(newProblems: [Problem], problemCount: Int)
        /// Recovered: `lowered_pending` is back to 0, and the user is told once (Q12 a, b).
        case recovered(problemCount: Int, applied: [String])
    }

    /// A lowered import whose `contract_version` is above this build's: it can't be
    /// recovered here, so it is refused like a too-new backup (§2.6.3).
    public struct ImportTooNew: Error, Equatable {
        public let contractVersion: String
    }

    /// A file whose shape couldn't be restored to its version's: what's left can only be in
    /// a table, which is never changed here. The open stops, as a failed step does.
    public struct RecoveryError: LocalizedError, Equatable {
        public let differences: [String]
        public var errorDescription: String? {
            "The ledger's structure can't be restored to its version's: \(differences.joined(separator: "; "))"
        }
    }

    public struct Reconverged: Equatable, Sendable {
        public var dropped: [String] = []
        public var recreated: [String] = []
        public var created: [String] = []
        public var broughtBack: [String: Int] = [:]
    }

    struct ShapeObject { let type: String; let name: String; let sql: String }

    // MARK: - The ledger's own row

    /// What `db_metadata` says: lowered or not, and at which contract version.
    public static func state(_ db: Database) throws -> (lowered: Bool, freshVisit: Bool, contract: String?) {
        let row = try db.tableExists("db_metadata") ? Row.fetchOne(db, sql: "SELECT * FROM db_metadata WHERE id = 1") : nil
        guard case let .file(_, contract?, _, freshVisit, lowered) = VersionProbe.fromMetadata(row) else {
            return (false, false, nil)
        }
        return (lowered, freshVisit, contract)
    }

    // MARK: - Shapes

    private static let objectCache = ContractLock<[String: [ShapeObject]]>([:])

    /// Every object of `shapeAt(v)` with its CREATE statement, as SQLite stored it. FTS
    /// shadow tables, `sqlite_%` objects and automatic indexes are left out.
    static func shapeObjects(upTo v: String, steps: [ContractStep], paired: [String: ContractPairedStep]) throws -> [ShapeObject] {
        let isContract = steps == ContractSteps.all
        if isContract, let hit = objectCache.withLock({ $0[v] }) { return hit }
        let queue = try DatabaseQueue()
        let objects = try queue.writeWithoutTransaction { db -> [ShapeObject] in
            try ContractShape.applyPragmas(db)
            try db.execute(sql: BaselineSchema.ddl)
            try ContractRunner.run(db, steps: steps, now: ContractShape.harnessNow, instanceId: ContractShape.harnessInstanceId,
                                   appVersion: "contract", paired: paired, upTo: v)
            let rows = try Row.fetchAll(db, sql: """
                SELECT type, name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite\\_%' ESCAPE '\\' AND sql IS NOT NULL
                """)
            let virtuals = rows.filter { ($0["type"] as String) == "table" && ($0["sql"] as String).uppercased().hasPrefix("CREATE VIRTUAL TABLE") }
                .map { $0["name"] as String }
            return rows.map { ShapeObject(type: $0["type"], name: $0["name"], sql: $0["sql"]) }
                .filter { o in !virtuals.contains { o.name.hasPrefix($0 + "_") } }
        }
        if isContract { objectCache.withLock { $0[v] = objects } }
        return objects
    }

    private static func shape(upTo v: String, steps: [ContractStep], paired: [String: ContractPairedStep]) throws -> ContractShape.Fingerprint {
        steps == ContractSteps.all ? try ContractShape.shapeAt(v) : try ContractShape.build(upTo: v, steps: steps, paired: paired)
    }

    // MARK: - Step 1: re-converge

    private static func quote(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    /// §2.6.2 step 1, in one transaction with foreign keys off before BEGIN and both pragmas
    /// put back as they were (the runner's rule, §5.4).
    public static func reconverge(_ queue: DatabaseQueue, to v: String, steps: [ContractStep] = ContractSteps.all,
                                  paired: [String: ContractPairedStep] = ContractPairedSteps.registry) throws -> Reconverged {
        let expected = try shape(upTo: v, steps: steps, paired: paired)
        let objects = try shapeObjects(upTo: v, steps: steps, paired: paired)
        return try queue.writeWithoutTransaction { db in
            let priorFK = (try Int.fetchOne(db, sql: "PRAGMA foreign_keys") ?? 0) != 0
            let priorLegacy = (try Int.fetchOne(db, sql: "PRAGMA legacy_alter_table") ?? 0) != 0
            defer {
                try? db.execute(sql: "PRAGMA legacy_alter_table = \(priorLegacy ? "ON" : "OFF")")
                try? db.execute(sql: "PRAGMA foreign_keys = \(priorFK ? "ON" : "OFF")")
            }
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            var out = Reconverged()
            try db.inTransaction(.immediate) {
                let actual = try ContractShape.fingerprint(db)
                for (kind, want, got, known) in [
                    ("INDEX", expected.indexes, actual.indexes, ContractKnownExtras.indexes),
                    ("TRIGGER", expected.triggers, actual.triggers, ContractKnownExtras.triggers),
                ] {
                    for (name, g) in got.sorted(by: { $0.key < $1.key }) {
                        if let w = want[name] {
                            guard w != g else { continue }
                            try db.execute(sql: "DROP \(kind) \(quote(name))")
                            out.recreated.append(name)
                        } else if !known.contains(name) {
                            try db.execute(sql: "DROP \(kind) \(quote(name))")
                            out.dropped.append(name)
                        }
                    }
                }
                for name in actual.tables.keys.sorted()
                where expected.tables[name] == nil && !ContractKnownExtras.tables.contains(name) {
                    out.broughtBack[name] = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(quote(name))") ?? 0
                }
                // Everything the shape has and the file now lacks, tables first: the
                // recreated objects come back here too, from the shape's own statements.
                let present = Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master"))
                let rank = ["table": 0, "index": 1, "trigger": 2, "view": 3]
                for o in objects.sorted(by: { a, b in
                    let (ra, rb) = (rank[a.type] ?? 9, rank[b.type] ?? 9)
                    return ra != rb ? ra < rb : a.name.utf8.lexicographicallyPrecedes(b.name.utf8)
                }) where !present.contains(o.name) {
                    try db.execute(sql: o.sql)
                    if !out.recreated.contains(o.name) { out.created.append(o.name) }
                }
                let left = ContractShape.check(try ContractShape.fingerprint(db), against: expected).differences
                    .filter { d in !out.broughtBack.keys.contains { d == "unknown table \($0)" } }
                if !left.isEmpty { throw RecoveryError(differences: left) }
                return .commit
            }
            return out
        }
    }

    // MARK: - Steps 3–4: the audit, and the one on record

    /// The full audit, which lists the tables an older build brought back with rows.
    private static func fullAudit(_ queue: DatabaseQueue, steps: [ContractStep]) throws -> [Problem] {
        try Audit.run(on: queue, steps: steps).map(Problem.init)
    }

    /// The keys recorded at the last full audit, or nil when the ledger has none on record.
    public static func lastAuditKeys(_ db: Database) throws -> [String]? {
        guard try db.columns(in: "db_metadata").contains(where: { $0.name == "last_audit" }),
              let raw = try String.fetchOne(db, sql: "SELECT last_audit FROM db_metadata WHERE id = 1"),
              let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let keys = obj["keys"] as? [Any] else { return nil }
        return keys.map { "\($0)" }
    }

    /// `last_audit` as canonical JSON (§2.6.2 step 4, §5.3).
    public static func lastAuditJSON(now: String, contractVersion: String, problems: [Problem]) throws -> String {
        try CanonicalJSON.encode(["at": now, "contract_version": contractVersion,
                                  "keys": Array(Set(problems.map(\.key))).sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }] as [String: Any])
    }

    /// Record an audit as the ledger's last one. A ledger without the column (from before
    /// the baseline upgrade) has nowhere to record it.
    public static func recordAudit(_ db: Database, now: String, problems: [Problem]) throws {
        guard try db.columns(in: "db_metadata").contains(where: { $0.name == "last_audit" }) else { return }
        let cv = try String.fetchOne(db, sql: "SELECT contract_version FROM db_metadata WHERE id = 1") ?? ""
        try db.execute(sql: "UPDATE db_metadata SET last_audit = ? WHERE id = 1",
                       arguments: [try lastAuditJSON(now: now, contractVersion: cv, problems: problems)])
    }

    /// The last write of a recovery: the audit on record, the mirror back at
    /// `contract_version`, and `lowered_pending` back to 0, in one transaction.
    public static func finish(_ queue: DatabaseQueue, now: String, problems: [Problem]) throws {
        try finish(queue, now: now, problems: problems, renew: nil)
    }

    /// The staged copy's last write before the swap (§2.6.2 step 4, §2.6.3): `finish`, and
    /// the copy's new timeline holding what the pack held (§7.1), in the same transaction.
    /// Every import does it.
    public static func finishImport(_ queue: DatabaseQueue, now: String, problems: [Problem],
                                    instanceId: String, packVec: LedgerTimeline.Vec) throws {
        try finish(queue, now: now, problems: problems, renew: (instanceId, packVec))
    }

    private static func finish(_ queue: DatabaseQueue, now: String, problems: [Problem],
                               renew: (instanceId: String, packVec: LedgerTimeline.Vec)?) throws {
        try queue.write { db in
            try recordAudit(db, now: now, problems: problems)
            if let renew { try LedgerTimeline.startImported(db, newInstanceId: renew.instanceId, packVec: renew.packVec) }
            try db.execute(sql: """
                UPDATE db_metadata SET schema_version = MAX(COALESCE(schema_version, ''), contract_version), lowered_pending = 0
                 WHERE id = 1 AND contract_version IS NOT NULL
                """)
        }
    }

    // MARK: - The live ledger, the import, Upgrade anyway

    /// §2.6.2 for the live ledger, before first paint. `steps` is what this build runs.
    public static func recoverLive(_ queue: DatabaseQueue, steps: [ContractStep] = ContractSteps.all,
                                   paired: [String: ContractPairedStep] = ContractPairedSteps.registry,
                                   now: String, instanceId: String = UUID().uuidString.lowercased()) throws -> Live {
        let buildVersion = steps.last?.version ?? Schema.version
        let st = try queue.read { try state($0) }
        guard st.lowered, let cv = st.contract else { return .none }
        // The skip case: this build can't build that shape. Write nothing.
        if cv > buildVersion { return .tooNew(contractVersion: cv) }
        // 0. Acknowledge a fresh visit, once. The older build's edits weren't counted, so the
        //    timeline ends (§7.1): only a pack made from this file after its return holds it.
        if st.freshVisit {
            try queue.write {
                try LedgerTimeline.end($0, newInstanceId: instanceId)
                try $0.execute(sql: "UPDATE db_metadata SET schema_version = contract_version, lowered_pending = 1 WHERE id = 1")
            }
        }
        // 1–2.
        _ = try reconverge(queue, to: cv, steps: steps, paired: paired)
        try queue.writeWithoutTransaction { try ContractDump.rederive($0, now: now) }
        // 3–4.
        let problems = try fullAudit(queue, steps: steps)
        let onRecord = try queue.read { try lastAuditKeys($0) }
        let newProblems = onRecord.map { keys in problems.filter { !keys.contains($0.key) } } ?? []
        // 5. Hold only on new problems with a step waiting.
        if steps.contains(where: { $0.version > cv }) && !newProblems.isEmpty {
            return .held(newProblems: newProblems, problemCount: problems.count)
        }
        let applied = try ContractRunner.run(on: queue, steps: steps, now: now, instanceId: instanceId, paired: paired)
        try finish(queue, now: now, problems: problems)
        return .recovered(problemCount: problems.count, applied: applied)
    }

    /// "Upgrade anyway" (§2.6.2 step 5), on a held ledger, after the caller kept a copy: the
    /// re-converge and re-derive again (a second time changes nothing), the current audit
    /// recorded so its problems are no longer new, the waiting steps, then `lowered_pending`
    /// back to 0. A failed step leaves the ledger at its last completed step, audit on record.
    @discardableResult
    public static func upgradeAnyway(_ queue: DatabaseQueue, steps: [ContractStep] = ContractSteps.all,
                                     paired: [String: ContractPairedStep] = ContractPairedSteps.registry,
                                     now: String) throws -> (problemCount: Int, applied: [String]) {
        let st = try queue.read { try state($0) }
        guard st.lowered, let cv = st.contract else { return (0, []) }
        _ = try reconverge(queue, to: cv, steps: steps, paired: paired)
        try queue.writeWithoutTransaction { try ContractDump.rederive($0, now: now) }
        let problems = try fullAudit(queue, steps: steps)
        try queue.write { try recordAudit($0, now: now, problems: problems) }
        let applied = try ContractRunner.run(on: queue, steps: steps, now: now, instanceId: UUID().uuidString, paired: paired)
        try finish(queue, now: now, problems: problems)
        return (problems.count, applied)
    }

    /// §2.6.3 step 1 on an import's staged copy: re-converge and re-derive before its waiting
    /// steps. A table an older build brought back is kept; the import's audit lists it like any
    /// other problem. Throws `ImportTooNew` for the skip case, before writing.
    public static func recoverImported(_ queue: DatabaseQueue, steps: [ContractStep] = ContractSteps.all,
                                       paired: [String: ContractPairedStep] = ContractPairedSteps.registry,
                                       now: String) throws {
        let st = try queue.read { try state($0) }
        guard st.lowered, let cv = st.contract else { return }
        if cv > (steps.last?.version ?? Schema.version) { throw ImportTooNew(contractVersion: cv) }
        _ = try reconverge(queue, to: cv, steps: steps, paired: paired)
        try queue.writeWithoutTransaction { try ContractDump.rederive($0, now: now) }
    }
}
