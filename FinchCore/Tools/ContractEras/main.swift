// swift run contract-eras [--check]  (from ios/; macOS only)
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

let repo = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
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

do {
    exit(try run())
} catch {
    FileHandle.standardError.write(Data("contract-eras: \(error)\n".utf8))
    exit(1)
}
