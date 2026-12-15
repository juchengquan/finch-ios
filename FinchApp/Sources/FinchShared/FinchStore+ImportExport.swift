import Foundation
import FinchCore
import GRDB
import WidgetKit

/// The pack import/export pipeline (DESIGN §4): extract → migrate → **audit
/// gate** → atomic swap into Application Support → re-open → project, and the
/// `VACUUM INTO` export. Split out of FinchStore.swift; the shared state it
/// touches (`dbQueue`, `pendingRejected`, `reprojectActiveLedger`, `makeDBInfo`)
/// is `internal` on the core type.
extension FinchStore {

    /// Import pipeline. Throws `PackError` on any failure; on `auditFailed` the
    /// live DB is UNTOUCHED (the gate is pre-swap).
    ///
    /// `sparingKeptCopy` names the kept copy the pack was made from, when a kept
    /// copy is being restored: replacing a file that couldn't be opened keeps a copy
    /// of it, and the cap must not remove the one being restored to make room.
    ///
    /// Steps 1–4 unzip, hash, migrate and audit the whole pack, which takes real
    /// time on a large one; they run off the main actor so the app stays
    /// responsive meanwhile. Only the swap, which replaces the live database the
    /// screens read, comes back to it.
    public func loadPack(from data: Data, sparingKeptCopy: String? = nil) async throws {
        isImporting = true
        defer { isImporting = false }
        let staged = try await Task.detached(priority: .userInitiated) {
            try Self.stage(data)
        }.value

        // 4b. AUDIT GATE — throw BEFORE the swap, but RETAIN the staged DB so
        //     forceImportCurrentPack (D7) can swap THAT in later.
        guard staged.problems.isEmpty else {
            self.pendingRejected = PendingRejected(
                stagedDB: staged.dbPath,
                stagedAttachments: staged.attachmentsDir,
                problems: staged.problems,
                sparingKeptCopy: sparingKeptCopy)
            throw PackError.auditFailed(staged.problems)
        }

        // 5. atomic swap → re-open → project.
        self.pendingRejected = nil
        try swapInAndProject(stagedDB: staged.dbPath,
                             stagedAttachments: staged.attachmentsDir,
                             problems: staged.problems,
                             sparingKeptCopy: sparingKeptCopy)
    }

    /// A pack unpacked into a staging directory, migrated and audited, and not yet
    /// in use.
    struct StagedPack: Sendable {
        let dbPath: URL
        let attachmentsDir: URL
        let problems: [Audit.AuditProblem]
    }

    /// Import steps 1–4, touching nothing the store owns.
    nonisolated static func stage(_ data: Data) throws -> StagedPack {
        // 1. parse + 2. extract to a staging dir.
        let parsed = try Pack.parse(data)
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("import-staging/\(UUID().uuidString)")
        let extracted = try Pack.extract(parsed, to: staging)

        // 3. open staged DB + migrate.
        let stagedQueue: DatabaseQueue
        do {
            stagedQueue = try DatabaseQueue(path: extracted.dbPath.path)
            try Migrations.runAll(on: stagedQueue)
        } catch {
            throw PackError.migrationFailed("open+migrate: \(error)")
        }

        // 4. audit. The gate itself is the caller's: a rejected pack is kept.
        let problems = try Audit.run(on: stagedQueue)
        return StagedPack(dbPath: extracted.dbPath, attachmentsDir: extracted.attachmentsDir,
                          problems: problems)
    }

    /// D7 — iOS-only override: swap the RETAINED rejected pack's staged DB into
    /// the live location (a real import path that skips ONLY the audit gate).
    /// The rejected pack's problems are surfaced (not gated on). No-op if none.
    public func forceImportCurrentPack() throws {
        guard let pending = pendingRejected else { return }
        self.pendingRejected = nil
        // Propagate swap/reopen failures: a failed swap closes the live DB
        // (dbQueue = nil), so a swallowed error would leave the app broken with
        // no signal. The caller surfaces this and gates it behind Face ID.
        try swapInAndProject(stagedDB: pending.stagedDB,
                             stagedAttachments: pending.stagedAttachments,
                             problems: pending.problems,
                             sparingKeptCopy: pending.sparingKeptCopy)
    }

    /// Shared tail of both import paths: atomic-swap → re-open → project.
    func swapInAndProject(stagedDB: URL, stagedAttachments: URL?,
                          problems: [Audit.AuditProblem], sparingKeptCopy: String? = nil) throws {
        // The undo snapshot describes the database being replaced.
        expireDeleteUndo()
        do {
            try atomicSwap(stagedDB: stagedDB, stagedAttachments: stagedAttachments,
                           sparingKeptCopy: sparingKeptCopy)
        } catch {
            // The swap closes the live connection first and rolls the FILE back on
            // failure, but left the connection closed: the app carried on with no
            // database, every screen empty and every write refused, until relaunch.
            // Reopen what is there now — the rolled-back live database. Unless that is
            // the file that couldn't be upgraded: `bootstrap` left it closed so nothing
            // operates on a schema in an unknown state, and a failed swap mustn't
            // open it either.
            if !liveFileUnopened { self.dbQueue = try? DatabaseQueue(path: liveDBURL.path) }
            throw error
        }
        let live = try DatabaseQueue(path: liveDBURL.path)
        self.dbQueue = live
        self.liveFileUnopened = false
        self.auditProblems = problems
        self.ledgers = (try? Projection.ledgers(dbQueue: live)) ?? []
        // didSet on activeLedgerId re-projects accounts/txns/budgets.
        // The imported pack's DEFAULT ledger, not its first row: the list is ordered by
        // the user's manual order (or name), so position no longer marks the default.
        let first = defaultLedgerId
        if activeLedgerId == first { reprojectActiveLedger() } else { activeLedgerId = first }
        self.dbInfo = makeDBInfo()
        // Refresh OS surfaces for the new dataset: authoritative Spotlight
        // re-index (drops the old pack's entities) + widget snapshot.
        Task { await SpotlightIndexer.shared.indexAll(store: self) }
        WidgetSnapshotWriter.write(from: self)
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// keep a copy of a live file that couldn't be opened, moving the live receipts
    /// to it (`UnopenedCopies`); close live; rename live → finch.sqlite3.bak; move
    /// stagedDB → live; move staged attachments → Application Support/attachments/;
    /// on failure roll back from .bak, the receipts from the copy, and throw
    /// `PackError.swapFailed` (`UnopenedCopies.CopyFailed` when the copy can't be
    /// made, before anything moved).
    private func atomicSwap(stagedDB: URL, stagedAttachments: URL?, sparingKeptCopy: String?) throws {
        let fm = FileManager.default
        let live = liveDBURL
        let dst = attachmentsRoot
        try? fm.createDirectory(at: live.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        // Before the sidecars below are dropped: they may hold that file's last writes.
        // A copy that can't be made stops the swap, with nothing touched yet.
        var keptReceipts: URL?
        if liveFileUnopened, fm.fileExists(atPath: live.path) {
            do { keptReceipts = try UnopenedCopies.keep(live, receipts: dst, sparing: sparingKeptCopy).receipts }
            catch { throw UnopenedCopies.CopyFailed(underlying: "\(error)") }
        }
        // The receipts belong to the file that stays when the swap fails.
        func putReceiptsBack() {
            if let kept = keptReceipts, !fm.fileExists(atPath: dst.path) { try? fm.moveItem(at: kept, to: dst) }
        }
        self.dbQueue = nil   // close the live connection before swapping the file
        // Drop stale sidecars so the swapped-in DB isn't shadowed. A `-journal` too:
        // nothing ties a rollback journal to the file it came from, and SQLite could
        // take it for a hot journal of the new one (version-checks design §2.2.2).
        for sfx in ["-wal", "-shm", "-journal"] { try? fm.removeItem(at: URL(fileURLWithPath: live.path + sfx)) }

        var backup: URL?
        if fm.fileExists(atPath: live.path) {
            let bak = live.deletingLastPathComponent()
                .appendingPathComponent("finch.sqlite3.bak")
            try? fm.removeItem(at: bak)
            do { try fm.moveItem(at: live, to: bak); backup = bak }
            catch { putReceiptsBack(); throw PackError.swapFailed("backup live DB: \(error)") }
        }
        do {
            try fm.moveItem(at: stagedDB, to: live)
        } catch {
            if let b = backup { try? fm.moveItem(at: b, to: live) }   // roll back
            putReceiptsBack()
            throw PackError.swapFailed("move staged DB: \(error)")
        }
        // Replace the attachments dir with the imported pack's (the new DB owns
        // its own attachment set). Back the live dir up first and restore it if
        // the move fails, so a failed swap never just destroys existing receipts.
        // When a copy was kept, the live dir is already with it.
        if let src = stagedAttachments, fm.fileExists(atPath: src.path) {
            let attBak = live.deletingLastPathComponent().appendingPathComponent("attachments.bak")
            try? fm.removeItem(at: attBak)
            if fm.fileExists(atPath: dst.path) { try? fm.moveItem(at: dst, to: attBak) }
            do {
                try fm.moveItem(at: src, to: dst)
                try? fm.removeItem(at: attBak)   // success → drop the backup
            } catch {
                if fm.fileExists(atPath: attBak.path) { try? fm.moveItem(at: attBak, to: dst) }   // restore
            }
        }
    }

    // MARK: - Export (mirrors server.ts exportPackBytes → pack.ts buildPack)

    /// The `.finch` bytes of the live database and its receipts.
    ///
    /// The clone is stamped, hashed and zipped — receipts included — off the main
    /// actor, so an export or a scheduled backup doesn't freeze the app.
    public func buildPack() async throws -> Data {
        guard let live = dbQueue else { throw PackError.exportFailed("no pack loaded") }
        // 1. VACUUM INTO a temp clone — through GRDB, not the raw sqlite3 C API.
        let cloneURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-\(UUID().uuidString).sqlite3")
        // The clone is a full copy of the database, and every backup makes one.
        defer {
            for sfx in ["", "-wal", "-shm", "-journal"] {
                try? FileManager.default.removeItem(atPath: cloneURL.path + sfx)
            }
        }
        do {
            // VACUUM cannot run inside a transaction — writeWithoutTransaction.
            try await live.writeWithoutTransaction { db in
                try db.execute(sql: "VACUUM INTO ?", arguments: [cloneURL.path])
            }
            let attachments = try liveAttachmentFiles()   // bundle receipts so the pack is self-contained
            return try await Task.detached(priority: .userInitiated) {
                try Self.packClone(at: cloneURL, attachments: attachments)
            }.value
        } catch let e as PackError {
            throw e
        } catch {
            throw PackError.exportFailed("\(error)")
        }
    }

    /// Export steps 2–3 on the clone, touching nothing the store owns.
    nonisolated static func packClone(at cloneURL: URL,
                                      attachments: [Pack.BuildInput.AttachmentFile]) throws -> Data {
        // 2. open the clone, stamp export metadata + checkpoint the WAL.
        let clone = try DatabaseQueue(path: cloneURL.path)
        let rowCounts = try Projection.rowCounts(dbQueue: clone)   // 15 canonical tables
        // The versions the clone carries, never this app's constants (S6): a file a
        // newer finch stamped exports as that file.
        let versions = try clone.read { try Pack.ExportVersions.read($0) }
        let exportedAt = ISO8601DateFormatter().string(from: Date())
        let rowCountsJSON = String(
            data: try JSONSerialization.data(withJSONObject: rowCounts), encoding: .utf8) ?? "{}"
        // Stamp + checkpoint without a transaction (wal_checkpoint can't run
        // inside one); each statement auto-commits.
        try clone.writeWithoutTransaction { db in
            try db.execute(sql: """
                UPDATE db_metadata SET exported_at = ?, exported_from = ?, row_counts = ?, updated_at = ?
                 WHERE id = 1
                """, arguments: [exportedAt, "ios", rowCountsJSON, exportedAt])
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")  // self-contained single file
        }
        try clone.close()
        // 3. manifest db.sha256 = sha256 of the now-self-contained clone bytes.
        let dbBytes = try Data(contentsOf: cloneURL)
        return try Pack.build(Pack.BuildInput(
            dbBytes: dbBytes,
            attachmentFiles: attachments,
            meta: Pack.BuildInput.Meta(
                appVersion: FinchCore.version, versions: versions,
                exportedAt: exportedAt,
                exportedFrom: PackManifest.ExportedFrom(device: "ios", deviceId: nil, deviceName: nil),
                rowCounts: rowCounts))).bytes
    }

    /// Every stored receipt as a `Pack.BuildInput.AttachmentFile`, so `buildPack` can bundle
    /// them and the exported `.finch` is self-contained. `rel_path` already
    /// includes the `attachments/` prefix; the on-disk file is at
    /// `<db dir>/<rel_path>`. Files missing on disk are skipped (best-effort)
    /// rather than failing the whole export.
    private func liveAttachmentFiles() throws -> [Pack.BuildInput.AttachmentFile] {
        guard let q = dbQueue else { return [] }
        let dir = liveDBURL.deletingLastPathComponent()
        let fm = FileManager.default
        let rows = try q.read { db in
            try Row.fetchAll(db, sql: "SELECT id, rel_path FROM entry_attachments ORDER BY rel_path")
        }
        return rows.compactMap { r in
            guard let id = r["id"] as String?, let rel = r["rel_path"] as String? else { return nil }
            let abs = rel.split(separator: "/").reduce(dir) { $0.appendingPathComponent(String($1)) }
            guard fm.fileExists(atPath: abs.path) else { return nil }
            return Pack.BuildInput.AttachmentFile(id: id, relPath: rel, absPath: abs)
        }
    }
}


/// Copies of a database file that couldn't be opened or upgraded, kept when a
/// restore or import replaces it. That file has no safety backup (with nothing open
/// there is nothing to back up from) and the swap's single `finch.sqlite3.bak` is
/// overwritten by the next one, so without this a second restore, or the wrong
/// one, lost the ledger the user actually had.
///
/// Named `finch.sqlite3.unopened-<UTC stamp to the millisecond>`, beside the live
/// file, with its `-wal`/`-shm` sidecars under the same name, and the receipts that
/// file had in a folder under the same name plus `.attachments` (#878), laid out as
/// `attachments/` is. No swap removes them; `keepCount` are kept: the copy just made
/// and the newest others (owner's decision, 2026-12-14: they are full ledger copies,
/// and this state is rare). A copy's receipts go wherever the copy goes.
enum UnopenedCopies {
    static let prefix = "finch.sqlite3.unopened-"
    static let keepCount = 3
    /// `-journal` too, so a copy of a file a crash left mid-write can still be
    /// rolled back (version-checks design §2.2.2).
    private static let sidecars = ["-wal", "-shm", "-journal"]
    static let receiptsSuffix = ".attachments"
    /// What is stored beside a copy under its name: its sidecars and its receipts.
    private static let companions = sidecars + [receiptsSuffix]
    /// Everything stored under a copy's name: the file and its companions.
    private static let suffixes = [""] + companions

    /// The folder holding the receipts of the copy `name`.
    static func receiptsFolder(of name: String, in dir: URL) -> URL {
        dir.appendingPathComponent(name + receiptsSuffix, isDirectory: true)
    }

    /// Fixed width, so the names sort in the order the copies were made.
    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyyMMdd'T'HHmmssSSS'Z'"
        return f
    }()

    /// The kept copies in `dir`, without their sidecars or receipts.
    static func names(in dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { name in name.hasPrefix(prefix) && !companions.contains { name.hasSuffix($0) } }
    }

    /// The copies beyond the newest `keep`.
    static func toPrune(_ names: [String], keep: Int) -> [String] {
        Array(names.sorted(by: >).dropFirst(max(0, keep)))
    }

    /// A name for a copy made at `date` that no file in `taken` (a copy, a stray
    /// sidecar or receipts folder) already has.
    static func name(at date: Date, taken: Set<String>) -> String {
        var d = date
        var name = prefix + stampFormatter.string(from: d)
        while suffixes.contains(where: { taken.contains(name + $0) }) {
            d += 0.001
            name = prefix + stampFormatter.string(from: d)
        }
        return name
    }

    /// Copy `live` and its sidecars to a new kept copy, move the `receipts` folder
    /// (the live `attachments/`), when there is one, to the copy's
    /// (`receiptsFolder(of:in:)`), then keep it and the newest `keepCount - 1` others.
    /// The receipts are moved, not copied: on the same volume that is a rename, needing
    /// no space. Throws, leaving no partial copy and the receipts where they were, when
    /// either can't be done: the caller then doesn't replace the file. Returns where
    /// the copy and its receipts went (`receipts` nil when there were none), so the
    /// caller can put the receipts back if its swap fails.
    ///
    /// `sparing` is the copy being restored, if any: it is kept whatever its age, in
    /// place of the oldest of the others, so a failed swap can still be retried from it.
    @discardableResult
    static func keep(_ live: URL, receipts: URL? = nil, now: Date = Date(),
                     sparing: String? = nil) throws -> (copy: URL, receipts: URL?) {
        let fm = FileManager.default
        let dir = live.deletingLastPathComponent()
        let name = name(at: now, taken: Set((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []))
        let copy = dir.appendingPathComponent(name)
        var keptReceipts: URL?
        do {
            try fm.copyItem(at: live, to: copy)
            for sfx in sidecars where fm.fileExists(atPath: live.path + sfx) {
                try fm.copyItem(atPath: live.path + sfx, toPath: copy.path + sfx)
            }
            if let receipts, fm.fileExists(atPath: receipts.path) {
                let folder = receiptsFolder(of: name, in: dir)
                try fm.moveItem(at: receipts, to: folder)
                keptReceipts = folder
            }
        } catch {
            remove(name, in: dir)
            throw error
        }
        // The new copy is never a candidate: with the clock moved back, older copies
        // can carry later stamps and would otherwise outrank it. Nor is the copy
        // being restored, which takes one of the places left.
        let others = names(in: dir).filter { $0 != name }
        let spared = sparing.flatMap { others.contains($0) ? $0 : nil }
        for old in toPrune(others.filter { $0 != spared }, keep: keepCount - 1 - (spared == nil ? 0 : 1)) {
            remove(old, in: dir)
        }
        return (copy, keptReceipts)
    }

    /// The copy couldn't be made, so the swap was refused and nothing was replaced.
    /// Its own type rather than `PackError.swapFailed`, so every screen can say that
    /// in plain words (`RestoreWording.failure`); `LocalizedError` covers the import
    /// button, which shows `localizedDescription` for errors that aren't `PackError`.
    struct CopyFailed: LocalizedError, CustomStringConvertible {
        let underlying: String
        var errorDescription: String? { RestoreWording.failure(self) }
        var description: String { "UnopenedCopies.CopyFailed(\(underlying))" }
    }

    /// Remove a copy, its receipts and its sidecars, in that order, each step only once
    /// the one before is gone. A copy is what's listed, so one whose receipts couldn't
    /// be removed, or whose removal was cut short, stays listed and can be deleted
    /// again, instead of leaving a receipts folder nothing lists. Its sidecars go only
    /// after the receipts, so a copy left listed still has its `-wal`: the database it
    /// shows is complete.
    private static func remove(_ name: String, in dir: URL) {
        let fm = FileManager.default
        let gone = { (url: URL) in !fm.fileExists(atPath: url.path) }
        let receiptsURL = dir.appendingPathComponent(name + receiptsSuffix)
        try? fm.removeItem(at: receiptsURL)
        guard gone(receiptsURL) else { return }
        let sidecarURLs = sidecars.map { dir.appendingPathComponent(name + $0) }
        for url in sidecarURLs { try? fm.removeItem(at: url) }
        guard sidecarURLs.allSatisfy(gone) else { return }
        try? fm.removeItem(at: dir.appendingPathComponent(name))
    }

    // MARK: The Backups screens' list (#875)

    /// One kept copy, as the Backups screens list it.
    struct Copy: Identifiable, Equatable, Sendable {
        let name: String
        let keptAt: Date
        /// The file, its sidecars and its receipts: everything Delete frees.
        let size: Int64
        var id: String { name }
    }

    /// The kept copies in `dir`, newest first. A name whose stamp isn't a date isn't
    /// one finch made, and isn't listed.
    static func copies(in dir: URL) -> [Copy] {
        let fm = FileManager.default
        return names(in: dir).sorted(by: >).compactMap { name in
            guard let date = stampFormatter.date(from: String(name.dropFirst(prefix.count))) else { return nil }
            let files = ([""] + sidecars).reduce(Int64(0)) { total, sfx in
                let attrs = try? fm.attributesOfItem(atPath: dir.appendingPathComponent(name + sfx).path)
                return total + ((attrs?[.size] as? NSNumber)?.int64Value ?? 0)
            }
            return Copy(name: name, keptAt: date, size: files + receiptsSize(of: name, in: dir))
        }
    }

    /// Every regular file under a copy's receipts folder, hidden ones included, since
    /// Delete removes them all. A symlink's target isn't counted: Delete removes the
    /// link, not what it points at.
    private static func receiptsSize(of name: String, in dir: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let walk = FileManager.default.enumerator(
            at: receiptsFolder(of: name, in: dir), includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walk {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    /// Not a kept copy in `dir`: never packed or deleted, so no name can reach the
    /// live file or anything else beside it.
    struct NotAKeptCopy: Error {}

    /// A kept copy as `.finch` bytes, so it opens as a normal import in a newer finch.
    /// Importers read only the pack's database, so the copy's `-wal` is folded into
    /// it first (`folded`). When SQLite can't open the copy even for that, the raw
    /// file goes in with its sidecars beside it (`Pack.BuildInput.dbSidecars`).
    /// Nothing is upgraded either way, so the manifest claims no schema version or
    /// row counts: importers read both from the database itself. Its receipts go in
    /// as a normal export's do (`receipts(of:in:)`). The kept files are only read.
    nonisolated static func pack(_ copy: Copy, in dir: URL, now: Date = Date()) throws -> Data {
        guard names(in: dir).contains(copy.name) else { throw NotAKeptCopy() }
        let file = dir.appendingPathComponent(copy.name)
        let dbBytes: Data
        var sidecarBytes: [String: Data] = [:]
        if let folded = folded(file) {
            dbBytes = folded
        } else {
            dbBytes = try Data(contentsOf: file)
            for sfx in sidecars where FileManager.default.fileExists(atPath: file.path + sfx) {
                sidecarBytes[sfx] = try Data(contentsOf: URL(fileURLWithPath: file.path + sfx))
            }
        }
        return try Pack.build(Pack.BuildInput(
            dbBytes: dbBytes,
            attachmentFiles: receipts(of: copy.name, in: dir),
            dbSidecars: sidecarBytes,
            meta: Pack.BuildInput.Meta(
                appVersion: FinchCore.version, schemaVersion: "unknown",
                exportedAt: ISO8601DateFormatter().string(from: now),
                exportedFrom: PackManifest.ExportedFrom(device: "ios", deviceId: nil, deviceName: nil),
                rowCounts: [:]))).bytes
    }

    /// The receipts kept with the copy `name`, as a pack's attachments. Listed from
    /// its folder alone: the copy's database may not open, so its `entry_attachments`
    /// rows can't be asked. Each goes in under `attachments/` plus its path in the
    /// folder, which is the `rel_path` it had live, so an import puts it back where
    /// the copy's rows point. Its id is its file name without the extension, the
    /// attachment id in the name finch gives a receipt (`<entry>/<id>.<ext>`);
    /// importers use the id only to name a receipt in an error. Only regular files:
    /// no hidden file the system left, no link, and no path a reader would refuse
    /// (`..`, which `Pack.parse` rejects).
    nonisolated static func receipts(of name: String, in dir: URL) -> [Pack.BuildInput.AttachmentFile] {
        let fm = FileManager.default
        let folder = receiptsFolder(of: name, in: dir)
        guard let paths = fm.enumerator(atPath: folder.path) else { return [] }
        var files: [Pack.BuildInput.AttachmentFile] = []
        for case let rel as String in paths {
            let parts = rel.split(separator: "/").map(String.init)
            guard !rel.contains(".."), !parts.contains(where: { $0.hasPrefix(".") }) else { continue }
            let file = parts.reduce(folder) { $0.appendingPathComponent($1) }
            guard (try? fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType) == .typeRegular
            else { continue }
            files.append(Pack.BuildInput.AttachmentFile(
                id: file.deletingPathExtension().lastPathComponent,
                relPath: Pack.attachmentsPrefix + parts.joined(separator: "/"), absPath: file))
        }
        return files
    }

    /// `file` with its `-wal` folded in (owner's decision on #875), or nil when SQLite
    /// can't open or checkpoint it. Works on a copy in a temporary folder of its own,
    /// removed afterwards, opened with SQLite alone: no migration runs, so the
    /// database is as the copy left it, only self-contained. A copy not in WAL mode
    /// comes back unchanged.
    nonisolated static func folded(_ file: URL) -> Data? {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("kept-fold-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            let db = work.appendingPathComponent(Pack.dbFilename)
            try fm.copyItem(at: file, to: db)
            for sfx in sidecars where fm.fileExists(atPath: file.path + sfx) {
                try fm.copyItem(atPath: file.path + sfx, toPath: db.path + sfx)
            }
            let queue = try DatabaseQueue(path: db.path)
            // (busy, log frames, checkpointed frames): busy means not every frame went in.
            let busy = try queue.writeWithoutTransaction { conn in
                try Int.fetchOne(conn, sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            }
            try queue.close()
            guard busy == 0 else { return nil }
            return try Data(contentsOf: db)
        } catch {
            return nil
        }
    }

    /// Remove a kept copy, its sidecars and its receipts.
    static func delete(_ copy: Copy, in dir: URL) throws {
        guard names(in: dir).contains(copy.name) else { throw NotAKeptCopy() }
        remove(copy.name, in: dir)
    }
}

/// The kept copies beside the live database, for the Backups screens.
extension FinchStore {
    private var keptCopiesDirectory: URL { liveDBURL.deletingLastPathComponent() }

    /// Newest first; empty unless a restore replaced a file that couldn't be opened.
    func keptCopies() -> [UnopenedCopies.Copy] { UnopenedCopies.copies(in: keptCopiesDirectory) }

    /// A kept copy as `.finch` bytes, built off the main actor. What a restore loads.
    func keptCopyPack(_ copy: UnopenedCopies.Copy) async throws -> Data {
        let dir = keptCopiesDirectory
        return try await Task.detached(priority: .userInitiated) {
            try UnopenedCopies.pack(copy, in: dir)
        }.value
    }

    /// A kept copy packed into a temporary `.finch` file, to hand to the share sheet.
    func exportKeptCopy(_ copy: UnopenedCopies.Copy) async throws -> URL {
        let data = try await keptCopyPack(copy)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "finch-\(copy.name.dropFirst("finch.sqlite3.".count)).finch")
        try data.write(to: url, options: .atomic)
        return url
    }

    func deleteKeptCopy(_ copy: UnopenedCopies.Copy) throws {
        try UnopenedCopies.delete(copy, in: keptCopiesDirectory)
    }
}
