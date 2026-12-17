import Foundation
import GRDB

/// The overwrite warning's model (plans/2026-12-15-contract-and-versions-design.md §7): a
/// never-reset count of the user's changes per timeline, and the lineage of how much of every
/// other timeline a ledger contains. The web's `lib/db/core/timeline.ts` is the same code;
/// `contract/fixtures/overwrite-examples.json` holds both to the same verdicts.
///
/// A *timeline* is one live file between two replacements, named by `db_metadata.instance_id`:
/// new on a fresh file, on every import or restore (on the staged copy, before the swap), and
/// when an older build's visit ends it. An export never changes it.
///
/// `vec(file)` = lineage + `[instance_id: change_count]` when that count isn't 0: what the
/// file contains. An import is safe exactly when the pack holds at least as much of every
/// timeline as the live ledger does.
public enum LedgerTimeline {
    /// A lineage count meaning "that timeline ended, and this file holds all of it" (§7.1).
    public static let sentinel: Int64 = 1 << 53

    public typealias Vec = [String: Int64]

    public struct State: Equatable, Sendable {
        public var instanceId: String
        public var changeCount: Int64
        public var lineage: Vec
        /// 1 only on a ledger that existed before the timeline step: its next import warns, once.
        public var historyUnknown: Bool
        public init(instanceId: String, changeCount: Int64, lineage: Vec, historyUnknown: Bool) {
            self.instanceId = instanceId; self.changeCount = changeCount
            self.lineage = lineage; self.historyUnknown = historyUnknown
        }
    }

    /// What `read` finds.
    public enum Read: Equatable, Sendable {
        /// A ledger from before the timeline step: no columns. A pack like that holds nothing
        /// this model can vouch for.
        case none
        /// Its columns hold something no finch writes.
        case unreadable
        case state(State)
    }

    /// The ledger the import would replace.
    public enum Live: Equatable, Sendable {
        /// This build refused or holds it: a copy of it is kept on replace.
        case unopened
        case read(Read)
    }

    public enum Verdict: Equatable, Sendable {
        case ok
        /// `count` is how many changes would be lost; nil when that can't be known.
        case warn(count: Int64?)
    }

    private static func isCount(_ n: Int64) -> Bool { n >= 0 && n <= sentinel }

    /// A lineage as stored: a JSON object of whole counts from 0 to the sentinel. Nil when it isn't one.
    public static func parseLineage(_ raw: String?) -> Vec? {
        guard let raw, let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { return nil }
        var out: Vec = [:]
        for (k, v) in obj {
            guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            let d = n.doubleValue
            guard d == d.rounded(), d >= 0, d <= Double(sentinel) else { return nil }
            if n.int64Value > 0 { out[k] = n.int64Value }
        }
        return out
    }

    public static func read(_ db: Database) throws -> Read {
        let cols = Set(try db.columns(in: "db_metadata").map(\.name))
        guard ["instance_id", "change_count", "lineage", "history_unknown"].allSatisfy(cols.contains),
              let row = try Row.fetchOne(db, sql: "SELECT instance_id, change_count, lineage, history_unknown FROM db_metadata WHERE id = 1")
        else { return .none }
        guard let id = row["instance_id"] as String?, let count = row["change_count"] as Int64?, isCount(count),
              let lineage = parseLineage(row["lineage"]) else { return .unreadable }
        return .state(State(instanceId: id, changeCount: count, lineage: lineage,
                            historyUnknown: (row["history_unknown"] as Int64?) == 1))
    }

    /// What a file contains: its lineage, plus its own timeline when it has changes.
    public static func vec(_ r: Read) -> Vec {
        guard case .state(let t) = r else { return [:] }
        guard t.changeCount > 0 else { return t.lineage }
        var v = t.lineage
        v[t.instanceId] = max(t.changeCount, t.lineage[t.instanceId] ?? 0)
        return v
    }

    /// §7.4. `pack` is `vec` of the staged copy, read after its upgrade; a pack from before
    /// the timeline step gives `[:]`.
    public static func verdict(live: Live, pack: Vec) -> Verdict {
        guard case .read(let r) = live else { return .ok }                    // 1
        guard case .state(let t) = r else { return .warn(count: nil) }
        if t.historyUnknown { return .warn(count: nil) }                       // 2
        let l = vec(r)                                                         // 3
        if l.isEmpty { return .ok }                                            // 4
        if l.contains(where: { $0.value == sentinel && (pack[$0.key] ?? 0) < sentinel }) {
            return .warn(count: nil)                                           // 5
        }
        let missing = l.reduce(Int64(0)) { $0 + max(0, $1.value - (pack[$1.key] ?? 0)) }   // 6
        return missing == 0 ? .ok : .warn(count: missing)                      // 7
    }

    private static func hasTimeline(_ db: Database) throws -> Bool {
        try db.columns(in: "db_metadata").contains { $0.name == "change_count" }
    }

    /// One user change on this timeline (§7.2). The caller decides that it was one. A ledger
    /// without the columns (only a file no finch writes: a newer one would have run this
    /// build's steps) has nowhere to count it, and its imports always warn.
    public static func noteUserChange(_ db: Database) throws {
        guard try hasTimeline(db) else { return }
        try db.execute(sql: "UPDATE db_metadata SET change_count = change_count + 1 WHERE id = 1")
    }

    private static func write(_ db: Database, instanceId: String, changeCount: Int64, lineage: Vec,
                              historyUnknown: Bool? = nil) throws {
        let json = try CanonicalJSON.encode(lineage.mapValues { NSNumber(value: $0) })
        if let h = historyUnknown {
            try db.execute(sql: "UPDATE db_metadata SET instance_id = ?, change_count = ?, lineage = ?, history_unknown = ? WHERE id = 1",
                           arguments: [instanceId, changeCount, json, h ? 1 : 0])
        } else {
            try db.execute(sql: "UPDATE db_metadata SET instance_id = ?, change_count = ?, lineage = ? WHERE id = 1",
                           arguments: [instanceId, changeCount, json])
        }
    }

    /// End the timeline, once per older build's visit (§2.6.2 step 0): its edits weren't
    /// counted, so the lineage records the current timeline at the sentinel and a new one
    /// starts at 0. A ledger without the columns has no timeline yet; the timeline step starts
    /// it with `history_unknown` anyway.
    public static func end(_ db: Database, newInstanceId: String) throws {
        switch try read(db) {
        case .none: return
        case .unreadable:
            // A lineage nobody can read can't say what this file holds: warn at its next import.
            try write(db, instanceId: newInstanceId, changeCount: 0, lineage: [:], historyUnknown: true)
        case .state(let t):
            var lineage = t.lineage
            lineage[t.instanceId] = sentinel
            try write(db, instanceId: newInstanceId, changeCount: 0, lineage: lineage)
        }
    }

    /// An import's staged copy, before the swap (§7.1): a new timeline, holding the pack's. A
    /// copy without the columns has no timeline to renew (see `noteUserChange`).
    public static func startImported(_ db: Database, newInstanceId: String, packVec: Vec) throws {
        guard try hasTimeline(db) else { return }
        try write(db, instanceId: newInstanceId, changeCount: 0, lineage: packVec, historyUnknown: false)
    }
}
