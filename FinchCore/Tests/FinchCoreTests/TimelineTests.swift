import XCTest
import GRDB
@testable import FinchCore

/// The overwrite warning's model (plans/2026-12-15-contract-and-versions-design.md §7.1,
/// §7.4). The examples are `contract/fixtures/overwrite-examples.json`, which the web's
/// `timeline.test.ts` runs with its own code: both must give the same verdicts.
final class TimelineTests: XCTestCase {
    private static let timelineColumns = """
        ALTER TABLE db_metadata ADD COLUMN instance_id TEXT NOT NULL DEFAULT '';
        ALTER TABLE db_metadata ADD COLUMN change_count INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE db_metadata ADD COLUMN lineage TEXT NOT NULL DEFAULT '{}';
        ALTER TABLE db_metadata ADD COLUMN history_unknown INTEGER NOT NULL DEFAULT 0;
        """

    /// A ledger's db_metadata row, in memory.
    private func file(_ kind: String) throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try q.write { db in
            try db.execute(sql: "CREATE TABLE db_metadata (id INTEGER PRIMARY KEY CHECK (id = 1), app_name TEXT NOT NULL)")
            try db.execute(sql: "INSERT INTO db_metadata (id, app_name) VALUES (1, 'finch')")
            switch kind {
            case "new":
                try db.execute(sql: Self.timelineColumns)
                try db.execute(sql: "UPDATE db_metadata SET instance_id = ?", arguments: [UUID().uuidString])
            case "existing":
                // The step itself, as it runs on a ledger from before it.
                try Step20261217T000000Z.run(db, now: "2027-01-01T00:00:00Z", instanceId: UUID().uuidString)
            default: break
            }
        }
        return q
    }

    /// A copy of a file's row: an export (the pack's database is the live file's clone).
    private func copy(of src: DatabaseQueue) throws -> DatabaseQueue {
        let row = try src.read { try Row.fetchOne($0, sql: "SELECT instance_id, change_count, lineage, history_unknown FROM db_metadata")! }
        let q = try file("new")
        try q.write {
            try $0.execute(sql: "UPDATE db_metadata SET instance_id = ?, change_count = ?, lineage = ?, history_unknown = ?",
                           arguments: [row["instance_id"], row["change_count"], row["lineage"], row["history_unknown"]])
        }
        return q
    }

    private func label(_ v: LedgerTimeline.Verdict) -> String {
        switch v {
        case .ok: return "ok"
        case .warn(nil): return "warn"
        case .warn(let n?): return String(n)
        }
    }

    private func expected(_ e: Any?) -> String {
        if let s = e as? String { return s }
        if let n = e as? NSNumber { return n.stringValue }
        return "?"
    }

    private func run(_ ops: [[String: Any]], files: inout [String: DatabaseQueue], packs: inout [String: DatabaseQueue],
                     verdicts: inout [String], name: String) throws {
        for o in ops {
            let f = o["file"] as? String ?? ""
            switch o["op"] as? String {
            case "new", "existing":
                files[f] = try file(o["op"] as! String)
            case "edit":
                for _ in 0..<(o["n"] as! Int) { try files[f]!.write { try LedgerTimeline.noteUserChange($0) } }
            case "export":
                packs[o["pack"] as! String] = try copy(of: files[f]!)
            case "legacyPack":
                packs[o["pack"] as! String] = try file("existing")
            case "import":
                let pack = packs[o["pack"] as! String]!
                let live = try files[f]!.read { try LedgerTimeline.read($0) }
                let packVec = LedgerTimeline.vec(try pack.read { try LedgerTimeline.read($0) })
                let v = label(LedgerTimeline.verdict(live: .read(live), pack: packVec))
                verdicts.append(v)
                XCTAssertEqual(v, expected(o["expect"]), "\(name): import \(o["pack"]!) into \(f)")
                // Confirmed: the staged copy gets a new timeline holding the pack's, and goes live.
                let staged = try copy(of: pack)
                try staged.write { try LedgerTimeline.startImported($0, newInstanceId: UUID().uuidString, packVec: packVec) }
                files[f] = staged
            case "visit":
                try files[f]!.write { try LedgerTimeline.end($0, newInstanceId: UUID().uuidString) }
            case "lineageEntries":
                guard case .state(let t) = try files[f]!.read({ try LedgerTimeline.read($0) }) else { return XCTFail("\(name): unreadable") }
                XCTAssertEqual(t.lineage.count, o["n"] as? Int, name)
            case "repeat":
                for _ in 0..<(o["times"] as! Int) {
                    try run(o["ops"] as! [[String: Any]], files: &files, packs: &packs, verdicts: &verdicts, name: name)
                }
            default:
                XCTFail("unknown op \(o)")
            }
        }
    }

    func test_theSharedExamples_giveTheirVerdicts() throws {
        let doc = try XCTUnwrap(ContractFixtures.json("fixtures/overwrite-examples.json") as? [String: Any])
        let examples = try XCTUnwrap(doc["examples"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(examples.count, 15)
        for e in examples {
            var files: [String: DatabaseQueue] = [:], packs: [String: DatabaseQueue] = [:], verdicts: [String] = []
            let name = e["name"] as! String
            try run(e["ops"] as! [[String: Any]], files: &files, packs: &packs, verdicts: &verdicts, name: name)
            if name == "400 round trips" {
                XCTAssertEqual(verdicts.count, 800)
                XCTAssertEqual(verdicts.filter { $0 != "ok" }, [])
            }
        }
    }

    // MARK: - The rules

    private func state(_ over: (inout LedgerTimeline.State) -> Void = { _ in }) -> LedgerTimeline.Live {
        var t = LedgerTimeline.State(instanceId: "live", changeCount: 0, lineage: [:], historyUnknown: false)
        over(&t)
        return .read(.state(t))
    }

    func test_rule1_aLedgerNeverOpened_isOK() {
        XCTAssertEqual(LedgerTimeline.verdict(live: .unopened, pack: [:]), .ok)
    }
    func test_rule2_aLedgerFromBeforeTheStep_warnsWithoutACount() {
        XCTAssertEqual(LedgerTimeline.verdict(live: state { $0.historyUnknown = true }, pack: ["live": 99]), .warn(count: nil))
    }
    func test_rule4_nothingOnTheLedger_isOK() {
        XCTAssertEqual(LedgerTimeline.verdict(live: state(), pack: [:]), .ok)
    }
    func test_rule5_anEndedTimelineThePackDoesNotFullyHold_warns() {
        XCTAssertEqual(LedgerTimeline.verdict(live: state { $0.lineage = ["p1": LedgerTimeline.sentinel] }, pack: ["p1": 5]), .warn(count: nil))
        XCTAssertEqual(LedgerTimeline.verdict(live: state { $0.lineage = ["p1": LedgerTimeline.sentinel] }, pack: ["p1": LedgerTimeline.sentinel]), .ok)
    }
    func test_rules6and7_theCountIsWhatThePackLacks() {
        XCTAssertEqual(LedgerTimeline.verdict(live: state { $0.changeCount = 3; $0.lineage = ["a": 2, "b": 5] }, pack: ["a": 1, "b": 9]),
                       .warn(count: 4))
    }
    func test_anUnreadableLedger_warnsWithoutACount() {
        XCTAssertEqual(LedgerTimeline.verdict(live: .read(.unreadable), pack: [:]), .warn(count: nil))
        XCTAssertEqual(LedgerTimeline.verdict(live: .read(.none), pack: [:]), .warn(count: nil))
    }

    // MARK: - Reading, ending, renewing

    func test_aPackFromBeforeTheStep_holdsNothing() throws {
        let q = try file("bare")
        XCTAssertEqual(try q.read { try LedgerTimeline.read($0) }, .none)
        XCTAssertEqual(LedgerTimeline.vec(.none), [:])
    }

    func test_aLedgerWithoutTheColumns_countsAndRenewsNothing_withoutFailingTheWrite() throws {
        let q = try file("bare")
        try q.write { db in
            try LedgerTimeline.noteUserChange(db)
            try LedgerTimeline.startImported(db, newInstanceId: "x", packVec: ["a": 1])
            try LedgerTimeline.end(db, newInstanceId: "y")
        }
        XCTAssertEqual(try q.read { try LedgerTimeline.read($0) }, LedgerTimeline.Read.none)
    }

    func test_aLineageThatIsNotAnObjectOfWholeCounts_isUnreadable() throws {
        for bad in ["nope", "[]", #"{"a":-1}"#, #"{"a":1.5}"#, #"{"a":"1"}"#, #"{"a":true}"#, #"{"a":9007199254740994}"#] {
            let q = try file("new")
            try q.write { try $0.execute(sql: "UPDATE db_metadata SET lineage = ?", arguments: [bad]) }
            XCTAssertEqual(try q.read { try LedgerTimeline.read($0) }, .unreadable, bad)
        }
    }

    func test_ending_recordsTheOldTimelineAtTheSentinel_andStartsANewOneAtZero() throws {
        let q = try file("new")
        try q.write { try LedgerTimeline.noteUserChange($0) }
        guard case .state(let before) = try q.read({ try LedgerTimeline.read($0) }) else { return XCTFail() }
        try q.write { try LedgerTimeline.end($0, newInstanceId: "next") }
        XCTAssertEqual(try q.read { try LedgerTimeline.read($0) },
                       .state(.init(instanceId: "next", changeCount: 0, lineage: [before.instanceId: LedgerTimeline.sentinel], historyUnknown: false)))
        XCTAssertEqual(try q.read { try String.fetchOne($0, sql: "SELECT lineage FROM db_metadata") },
                       "{\"\(before.instanceId)\":9007199254740992}")
    }

    /// The staged copy's last write before the swap (§2.6.3, §7.1): its audit on record, the
    /// mirror restored, and a new timeline holding what the pack held, together.
    func test_finishImport_recordsTheAudit_andStartsTheCopysOwnTimeline() throws {
        let q = try DatabaseQueue()
        try Migrations.runAll(on: q)
        try q.write { try $0.execute(sql: "UPDATE db_metadata SET history_unknown = 1, change_count = 4") }
        let packVec = LedgerTimeline.vec(try q.read { try LedgerTimeline.read($0) })
        let id = try q.read { try String.fetchOne($0, sql: "SELECT instance_id FROM db_metadata")! }
        XCTAssertEqual(packVec, [id: 4])
        try LoweredRecovery.finishImport(q, now: "2027-01-01T00:00:00Z", problems: [], instanceId: "staged", packVec: packVec)
        XCTAssertEqual(try q.read { try LedgerTimeline.read($0) },
                       .state(.init(instanceId: "staged", changeCount: 0, lineage: [id: 4], historyUnknown: false)))
        XCTAssertNotNil(try q.read { try String.fetchOne($0, sql: "SELECT last_audit FROM db_metadata") })
    }

    func test_anImport_givesTheStagedCopyANewTimelineHoldingThePacks() throws {
        let q = try file("existing")
        try q.write { try LedgerTimeline.startImported($0, newInstanceId: "fresh-id", packVec: ["b": 2, "a": 1]) }
        XCTAssertEqual(try q.read { try LedgerTimeline.read($0) },
                       .state(.init(instanceId: "fresh-id", changeCount: 0, lineage: ["a": 1, "b": 2], historyUnknown: false)))
        XCTAssertEqual(try q.read { try String.fetchOne($0, sql: "SELECT lineage FROM db_metadata") }, #"{"a":1,"b":2}"#)
    }
}
