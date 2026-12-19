// swift run contract-eras [--check]  (from ios/; macOS only)
// swift run contract-eras --upgrade-copy <ledger or pack> [...]
//
// --upgrade-copy runs FinchCore's open path on a COPY of each file (a .sqlite3
// ledger or a .finch pack; the original is only read) and prints the §6.6 counts
// as it is, after the frozen list and after the contract steps, the checks, and
// how long the steps took: the iOS engine's half of the real-backup run (design
// §6.7 item 2), and its timing on this Mac. The web's is
// `cd frontend && bun scripts/upgrade-copy.ts`.
//
// Writes, for every era in contract/fixtures/eras/, its iOS post-frozen state
// `<era>.ios-post-frozen.sqlite3`: the era run through FinchCore's frozen GRDB list
// (plans/2026-12-15-contract-and-versions-design.md §5.3). Only Swift can make these, so
// they are committed, and the web side of the era harness reads the committed copies.
//
// --check regenerates each into a temp folder and compares its §5.3 dump with the
// committed copy's, so a stale copy fails. It runs post-merge on macOS (the `ios` CI job)
// and in ios/scripts/ci-local.sh: pull-request checks are ubuntu-only. After writing, run
//   cd frontend && bun scripts/write-contract-fixtures.ts
// to refresh the manifest.
import Foundation
import FinchCore
import GRDB

// The tool sits at FinchCore/Tools/ContractEras/, four levels below the repository root.
let repo = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
let erasDir = repo.appendingPathComponent("contract/fixtures/eras")
let check = CommandLine.arguments.contains("--check")

func run() throws -> Int32 {
    let eras = try ContractEras.eraNames(in: erasDir)
    guard !eras.isEmpty else {
        FileHandle.standardError.write(Data("contract-eras: no era in \(erasDir.path)\n".utf8))
        return 1
    }
    var stale: [String] = []
    for era in eras {
        let src = erasDir.appendingPathComponent("\(era).sqlite3")
        let out = erasDir.appendingPathComponent("\(era).ios-post-frozen.sqlite3")
        if check {
            let fresh = FileManager.default.temporaryDirectory
                .appendingPathComponent("finch-contract-eras-\(UUID().uuidString).sqlite3")
            defer { try? FileManager.default.removeItem(at: fresh) }
            try ContractEras.makeIOSPostFrozen(era: src, out: fresh)
            let committed = FileManager.default.fileExists(atPath: out.path) ? try ContractEras.dumpFile(out) : ""
            if try ContractEras.dumpFile(fresh) != committed { stale.append(out.lastPathComponent) }
        } else {
            try ContractEras.makeIOSPostFrozen(era: src, out: out)
            print("contract-eras: wrote contract/fixtures/eras/\(out.lastPathComponent)")
        }
    }
    if check {
        if stale.isEmpty {
            print("contract-eras --check: the \(eras.count) iOS post-frozen era databases are current.")
            return 0
        }
        for f in stale { FileHandle.standardError.write(Data("contract-eras --check: \(f) is stale\n".utf8)) }
        FileHandle.standardError.write(Data("Regenerate: cd ios && swift run contract-eras; then cd frontend && bun scripts/write-contract-fixtures.ts\n".utf8))
        return 1
    }
    return 0
}

/// The §6.6 counts in a column per stage, marking a row that changed.
func countTable(_ stages: [(String, [String: Int])]) -> String {
    let w = ContractShape.countKeys.map(\.count).max() ?? 0
    var lines = ["".padding(toLength: w, withPad: " ", startingAt: 0) + "  "
        + stages.map { String(repeating: " ", count: max(0, 14 - $0.0.count)) + $0.0 }.joined()]
    for key in ContractShape.countKeys {
        let vals = stages.map { $0.1[key] ?? 0 }
        lines.append(key.padding(toLength: w, withPad: " ", startingAt: 0) + "  "
            + vals.map { String(repeating: " ", count: max(0, 14 - String($0).count)) + String($0) }.joined()
            + (Set(vals).count == 1 ? "" : "   <- changed"))
    }
    return lines.joined(separator: "\n")
}

func upgradeCopy(_ path: String) -> Bool {
    print("\n== \(path)")
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("finch-upgrade-copy-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: dir) }
    do {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        let file: URL
        if bytes.starts(with: [0x50, 0x4B]) {
            file = try Pack.extract(try Pack.parse(bytes), to: dir.appendingPathComponent("pack")).dbPath
        } else {
            file = dir.appendingPathComponent("finch.sqlite3")
            try bytes.write(to: file)
        }
        let found = try VersionProbe.probe(at: file, purpose: .import)
        let admission = VersionProbe.admit(found)
        print("probe: \(found)  admit: \(admission)")
        guard admission == .admit else { return false }
        let q = try DatabaseQueue(path: file.path)
        defer { try? q.close() }
        let asIs = try q.read { try ContractShape.counts($0) }
        if try q.read({ try ContractRunner.contractVersion($0) }).isEmpty { try Migrations.runFrozen(on: q) }
        let frozen = try q.read { try ContractShape.counts($0) }
        let t0 = Date()
        let applied = try ContractRunner.run(on: q, now: Migrations.nowISO(), instanceId: "upgrade-copy")
        let ms = Date().timeIntervalSince(t0) * 1000
        let after = try q.read { try ContractShape.counts($0) }
        print(countTable([("as it is", asIs), ("frozen list", frozen), ("contract", after)]))
        print("contract steps applied: \(applied.isEmpty ? "none" : applied.joined(separator: ", ")) in \(Int(ms)) ms")
        var ok = true
        let changed = ContractShape.countKeys.filter { $0 != "entries_fts" && after[$0] != frozen[$0] }
        if !changed.isEmpty { print("FAIL: the contract steps changed \(changed.joined(separator: ", "))"); ok = false }
        let (integrity, fk, shape) = try q.read { db in
            (try String.fetchOne(db, sql: "PRAGMA integrity_check") ?? "",
             try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count,
             ContractShape.check(try ContractShape.fingerprint(db), against: try ContractShape.shapeAt(Schema.version)))
        }
        let problems = try Audit.run(on: q)
        print("integrity_check: \(integrity)")
        print("foreign_key_check: \(fk) row(s)")
        print("shape vs shapeAt(\(Schema.version)): \(shape.differences.isEmpty ? "same" : shape.differences.joined(separator: "; "))"
              + (shape.extras.isEmpty ? "" : "  (allowed extras: \(shape.extras.joined(separator: ", ")))"))
        print("audit: \(problems.count) problem(s)")
        if integrity != "ok" || !shape.differences.isEmpty { ok = false }
        print(ok ? "OK" : "FAILED")
        return ok
    } catch {
        print("FAILED: \(error)")
        return false
    }
}

if let at = CommandLine.arguments.firstIndex(of: "--upgrade-copy") {
    let files = Array(CommandLine.arguments[(at + 1)...])
    guard !files.isEmpty else {
        FileHandle.standardError.write(Data("usage: swift run contract-eras --upgrade-copy <ledger or pack> [...]\n".utf8))
        exit(2)
    }
    var allOk = true
    for f in files { allOk = upgradeCopy(f) && allOk }
    exit(allOk ? 0 : 1)
}

do {
    exit(try run())
} catch {
    FileHandle.standardError.write(Data("contract-eras: \(error)\n".utf8))
    exit(1)
}
