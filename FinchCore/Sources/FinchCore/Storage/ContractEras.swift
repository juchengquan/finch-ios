import Foundation
import GRDB

/// The era corpus and the per-step shape harness, FinchCore side
/// (plans/2026-12-15-contract-and-versions-design.md §5.1.1, §5.3). The web's
/// `contract-eras.ts` is the same harness; both compare with
/// `contract/fixtures/eras/manifest.json`, which is how the engines are held equal.
///
/// Only FinchCore can make an era's iOS post-frozen state (its frozen GRDB list), so
/// `makeIOSPostFrozen` writes the committed `<era>.ios-post-frozen.sqlite3` files, through
/// `swift run contract-eras` (macOS only). Its freshness check runs post-merge on macOS and in
/// `ci-local.sh`, since pull-request checks are ubuntu-only.
public enum ContractEras {
    public static let postFrozenKinds = ["web-post-frozen", "ios-post-frozen"]

    public struct VersionHashes: Equatable, Sendable {
        public let dump: String
        public let rederive: String
    }

    public struct HarnessResult: Sendable {
        public var versions: [String: VersionHashes] = [:]
        /// The dump of R after the last step.
        public var finalDump = ""
        /// What broke a §5.1.1 rule, each naming the version; empty when all held.
        public var problems: [String] = []
    }

    /// The era names in a corpus folder: `<era>.sqlite3` with no further dot.
    public static func eraNames(in dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasSuffix(".sqlite3") && $0.dropLast(".sqlite3".count).allSatisfy { $0 != "." } }
            .map { String($0.dropLast(".sqlite3".count)) }
            .sorted()
    }

    static func withTempDir<T>(_ body: (URL) throws -> T) throws -> T {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("finch-contract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        return try body(dir)
    }

    /// Open a scratch copy of `src` with the contract's connection pragmas.
    static func copy(_ src: URL, to dst: URL) throws -> DatabaseQueue {
        try? FileManager.default.removeItem(at: dst)
        try FileManager.default.copyItem(at: src, to: dst)
        let q = try DatabaseQueue(path: dst.path)
        try q.writeWithoutTransaction { try ContractShape.applyPragmas($0) }
        return q
    }

    /// Write a self-contained copy: one file, rollback journal, no sidecars.
    static func writeSelfContained(_ q: DatabaseQueue, to out: URL) throws {
        try? FileManager.default.removeItem(at: out)
        try q.writeWithoutTransaction { try $0.execute(sql: "VACUUM INTO ?", arguments: [out.path]) }
        let copy = try DatabaseQueue(path: out.path)
        try copy.writeWithoutTransaction { _ = try String.fetchOne($0, sql: "PRAGMA journal_mode = DELETE") }
        try copy.close()
    }

    /// An era's raw post-frozen state R on iOS: FinchCore's frozen GRDB list, as `runAll`
    /// runs it on a file from before the contract, and nothing after it (§5.1.1).
    public static func makeIOSPostFrozen(era: URL, out: URL) throws {
        try withTempDir { dir in
            let file = dir.appendingPathComponent("era.sqlite3")
            try FileManager.default.copyItem(at: era, to: file)
            let q = try DatabaseQueue(path: file.path)
            try Migrations.runFrozen(on: q)
            try writeSelfContained(q, to: out)
            try q.close()
        }
    }

    /// The §5.3 dump of a database file, read on a scratch copy.
    public static func dumpFile(_ file: URL) throws -> String {
        try withTempDir { dir in
            let q = try copy(file, to: dir.appendingPathComponent("dump.sqlite3"))
            defer { try? q.close() }
            return try q.read { try ContractDump.dump($0) }
        }
    }

    /// The per-step shape harness (§5.1.1) on one post-frozen state R, as the web's
    /// `runEraHarness`: D = R + the re-derive, taken once; every step runs on R and on D;
    /// after each step v, R and D have shapeAt(v) with the known extras allowed, R keeps every
    /// §6.6 count the step doesn't declare, a copy of R
    /// re-derives without error (both dumps recorded), and re-deriving D changes nothing.
    public static func runHarness(postFrozen: URL, steps: [ContractStep] = ContractSteps.all,
                                  paired: [String: ContractPairedStep] = ContractPairedSteps.registry) throws -> HarnessResult {
        try withTempDir { dir in
            var result = HarnessResult()
            let now = ContractShape.harnessNow
            let rURL = dir.appendingPathComponent("R.sqlite3")
            let dURL = dir.appendingPathComponent("D.sqlite3")
            try FileManager.default.copyItem(at: postFrozen, to: rURL)
            do {
                let d = try copy(rURL, to: dURL)
                try d.writeWithoutTransaction { try ContractDump.rederive($0, now: now) }
                try d.close()
            }
            let r = try DatabaseQueue(path: rURL.path)
            defer { try? r.close() }
            try r.writeWithoutTransaction { try ContractShape.applyPragmas($0) }

            func record(_ v: String) throws -> String {
                let dump = try r.read { try ContractDump.dump($0) }
                var derived = ""
                do {
                    let c = try copy(rURL, to: dir.appendingPathComponent("R-rederive.sqlite3"))
                    defer { try? c.close() }
                    try c.writeWithoutTransaction { try ContractDump.rederive($0, now: now) }
                    derived = try c.read { try ContractDump.dump($0) }
                } catch {
                    result.problems.append("\(v): the re-derive failed on R: \(error)")
                }
                result.versions[v] = VersionHashes(dump: ContractDump.sha256(dump), rederive: ContractDump.sha256(derived))
                return dump
            }
            func recoveryIsNoOp(_ v: String) throws {
                let c = try copy(dURL, to: dir.appendingPathComponent("D-check.sqlite3"))
                defer { try? c.close() }
                let before = try c.read { try ContractDump.dump($0) }
                try c.writeWithoutTransaction { try ContractDump.rederive($0, now: now) }
                if try c.read({ try ContractDump.dump($0) }) != before {
                    result.problems.append("\(v): re-deriving D changed it (a step left drift a recovery would correct)")
                }
            }

            result.finalDump = try record(Schema.frozenVersion)
            try recoveryIsNoOp(Schema.frozenVersion)
            for step in steps.sorted(by: { $0.version < $1.version }) {
                let before = try r.read { try ContractShape.counts($0) }
                try ContractRunner.run(on: r, steps: steps, now: now, instanceId: ContractShape.harnessInstanceId,
                                       appVersion: "contract-harness", paired: paired, upTo: step.version)
                // §6.6, after every step (§5.1.1): only the counts the step declares may move.
                let after = try r.read { try ContractShape.counts($0) }
                for key in ContractShape.countKeys where after[key] != before[key] && !step.changesCounts.contains(key) {
                    result.problems.append("\(step.version): R: count \(key) went from \(before[key] ?? 0) to \(after[key] ?? 0), and step.json doesn't declare it in changes_counts")
                }
                // shapeAt(v) of the steps being run: cached for the contract's own steps,
                // built fresh for any other list (the harness's own tests).
                let expected = steps == ContractSteps.all
                    ? try ContractShape.shapeAt(step.version)
                    : try ContractShape.build(upTo: step.version, steps: steps, paired: paired)
                do {
                    let d = try DatabaseQueue(path: dURL.path)
                    defer { try? d.close() }
                    try d.writeWithoutTransaction { try ContractShape.applyPragmas($0) }
                    try ContractRunner.run(on: d, steps: steps, now: now, instanceId: ContractShape.harnessInstanceId,
                                           appVersion: "contract-harness", paired: paired, upTo: step.version)
                    let check = try d.read { try ContractShape.check(ContractShape.fingerprint($0), against: expected) }
                    result.problems += check.differences.map { "\(step.version): D: \($0)" }
                }
                let check = try r.read { try ContractShape.check(ContractShape.fingerprint($0), against: expected) }
                result.problems += check.differences.map { "\(step.version): R: \($0)" }
                result.finalDump = try record(step.version)
                try recoveryIsNoOp(step.version)
            }
            return result
        }
    }
}
