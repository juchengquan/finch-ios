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

    /// An import staged, checked and judged (design §7.5), and not yet swapped in. The
    /// screens ask the user when `verdict` warns, then back up the current data
    /// (`AutoBackupManager.flush`) and `commitImport`, or `discardImport` it.
    public struct StagedImport: Sendable {
        let pack: StagedPack
        let sparingKeptCopy: String?
        /// The overwrite warning (§7.4): what the import would lose, against the live
        /// ledger as it was when this was staged.
        public let verdict: LedgerTimeline.Verdict
    }

    /// The overwrite warning, as an error: the import would lose changes the backup
    /// doesn't have. Nothing was backed up, swapped or changed. `count` is nil when it
    /// can't be known (a ledger from before the warning existed, or one an older finch
    /// opened since).
    public struct OverwriteWarning: LocalizedError, Equatable {
        public let count: Int64?
        public var errorDescription: String? { RestoreWording.overwriteMessage(count: count) }
    }

    /// Import pipeline, phase 1 (design §7.5): unpack, check, upgrade and audit the pack
    /// off the live database, then judge it against the live ledger. Throws `PackError`
    /// on any failure; on `auditFailed` the pack is held for Force import, with what it
    /// holds. Nothing the user has is touched.
    ///
    /// `sparingKeptCopy` names the kept copy the pack was made from, when a kept
    /// copy is being restored: replacing a file that couldn't be opened keeps a copy
    /// of it, and the cap must not remove the one being restored to make room.
    ///
    /// Steps 1–4 unzip, hash, migrate and audit the whole pack, which takes real
    /// time on a large one; they run off the main actor so the app stays
    /// responsive meanwhile.
    ///
    /// Starting it lets go of a pack held for Force import, whatever this one comes
    /// to (#897): Force import only ever offers the most recent attempt, never an
    /// older backup behind one that failed before its audit. The screens that read
    /// the bytes first let go of it before reading them (`restoreBytes(of:)`,
    /// `keptCopyRestoreBytes`, `importFileBytes(at:)`).
    ///
    /// Another import can finish while this one stages, holding its own rejected
    /// pack. If this one is then rejected, it replaces that pack and its folder goes
    /// too; if this one fails while staging, the other stays held, as the import that
    /// finished last.
    public func stageImport(from data: Data, sparingKeptCopy: String? = nil) async throws -> StagedImport {
        dropPendingRejected()
        isImporting = true
        defer { isImporting = false }
        let staged = try await Task.detached(priority: .userInitiated) {
            try Self.stage(data)
        }.value

        // 4b. AUDIT GATE — throw BEFORE the swap, but RETAIN the staged DB so
        //     forceImportCurrentPack (D7) can swap THAT in later.
        guard staged.problems.isEmpty else {
            dropPendingRejected()
            self.pendingRejected = PendingRejected(
                stagedDB: staged.dbPath,
                stagedAttachments: staged.attachmentsDir,
                problems: staged.problems,
                sparingKeptCopy: sparingKeptCopy,
                packVec: staged.packVec)
            throw PackError.auditFailed(staged.problems)
        }
        return StagedImport(pack: staged, sparingKeptCopy: sparingKeptCopy,
                            verdict: overwriteVerdict(packVec: staged.packVec))
    }

    /// Import pipeline, phase 2: the atomic swap → re-open → project. The caller has
    /// asked about `verdict` and backed the current data up first.
    public func commitImport(_ staged: StagedImport) throws {
        dropPendingRejected()
        try swapInAndProject(stagedDB: staged.pack.dbPath,
                             stagedAttachments: staged.pack.attachmentsDir,
                             problems: staged.pack.problems,
                             sparingKeptCopy: staged.sparingKeptCopy)
    }

    /// The user chose not to import it: its staging folder, a full copy of a ledger, goes.
    public func discardImport(_ staged: StagedImport) {
        Self.removeStaging(holding: staged.pack.dbPath)
    }

    /// Both phases, for a caller with no one to ask: an import that would lose changes is
    /// refused with `OverwriteWarning` (and its staging removed) unless `confirmOverwrite`.
    public func loadPack(from data: Data, sparingKeptCopy: String? = nil, confirmOverwrite: Bool = false) async throws {
        let staged = try await stageImport(from: data, sparingKeptCopy: sparingKeptCopy)
        if case .warn(let count) = staged.verdict, !confirmOverwrite {
            discardImport(staged)
            throw OverwriteWarning(count: count)
        }
        try commitImport(staged)
    }

    /// The overwrite verdict (design §7.4) for a pack holding `packVec`, against the live
    /// ledger now. A ledger this build refused or holds was never opened: a copy of it is
    /// kept on replace (`atomicSwap`), so it is OK (rule 1). Only that: a ledger that isn't
    /// open for another reason (a failed swap whose reopen failed too) gets no kept copy,
    /// so it warns without a count, as one whose timeline can't be read does.
    func overwriteVerdict(packVec: LedgerTimeline.Vec) -> LedgerTimeline.Verdict {
        if liveFileUnopened { return LedgerTimeline.verdict(live: .unopened, pack: packVec) }
        guard let q = dbQueue else { return LedgerTimeline.verdict(live: .read(.unreadable), pack: packVec) }
        let live = (try? q.read { try LedgerTimeline.read($0) }) ?? .unreadable
        return LedgerTimeline.verdict(live: .read(live), pack: packVec)
    }

    /// The overwrite verdict for the pack held for Force import, against the live ledger
    /// now; nil when none is held. Its confirmation says both: the audit problems and,
    /// when this warns, the changes it would lose.
    public var forceImportOverwriteVerdict: LedgerTimeline.Verdict? {
        pendingRejected.map { overwriteVerdict(packVec: $0.packVec) }
    }

    /// A pack unpacked into a staging directory, migrated and audited, and not yet
    /// in use.
    struct StagedPack: Sendable {
        let dbPath: URL
        let attachmentsDir: URL
        let problems: [Audit.AuditProblem]
        /// What the pack holds (design §7.4), read after every step and before the copy's
        /// own timeline was started.
        let packVec: LedgerTimeline.Vec
    }

    /// Import steps 1–4, touching nothing the store owns. Every import path comes
    /// through here: a file import, a Backups restore, a kept copy's restore, and the
    /// pack Force import swaps in later. A refused pack throws `ImportRefused` before
    /// anything opens its database for writing, and leaves nothing staged.
    nonisolated static func stage(_ data: Data) throws -> StagedPack {
        // 1. parse, then the manifest's claim: a pack that says it needs a newer
        //    finch is refused before anything is unpacked (design §2.2).
        let parsed = try Pack.parse(data)
        if case .refuse(let refusal) = manifestCheck(parsed.manifest) { throw ImportRefused(refusal: refusal) }

        // 2. extract to a staging dir, removed unless the pack is staged.
        let staging = importStagingRoot.appendingPathComponent("\(stagingRun)-\(UUID().uuidString)")
        var staged = false
        defer { if !staged { try? FileManager.default.removeItem(at: staging) } }
        let extracted = try Pack.extract(parsed, to: staging)

        // 2b. the version check on the database itself, read-only, with the
        //     manifest's claim: the stricter wins (design §1.1, §2.1).
        //     A database SQLite can't open at all fails as it always has.
        switch versionCheck(at: extracted.dbPath, purpose: .import, manifest: parsed.manifest) {
        case .failure(let error): throw PackError.migrationFailed("probe: \(error)")
        case .success(.refuse(let refusal)): throw ImportRefused(refusal: refusal)
        case .success(.admit): break
        }

        // 3. open staged DB + migrate: the import variant, which recovers a pack an
        //    older finch made from a ledger it lowered (contract design §2.6.3).
        let stagedQueue: DatabaseQueue
        do {
            stagedQueue = try DatabaseQueue(path: extracted.dbPath.path)
            // The checksum covers the file as it was exported, before any upgrade
            // changes it. Version-aware: a pre-#1018 pack carries the 15-table
            // digest, a new one the 18-table digest; either matching is accepted.
            // Then clear it so the live ledger never carries one that a later edit
            // makes stale (an as-is copy of it would be refused forever).
            if try Checksum.stored(in: stagedQueue) != nil {
                guard try stagedQueue.read({ try Checksum.verifyStored($0) }) else {
                    try? stagedQueue.close()
                    throw PackError.checksumMismatch
                }
                try stagedQueue.write { db in
                    try db.execute(sql: "UPDATE db_metadata SET checksum = NULL WHERE id = 1")
                }
            }
            try Migrations.runAll(on: stagedQueue, purpose: .import)
        } catch let tooNew as LoweredRecovery.ImportTooNew {
            // Last upgraded by a finch newer than this one: this build can't recover it.
            throw ImportRefused(refusal: .needsNewerApp(floor: tooNew.contractVersion))
        } catch let e as PackError {
            throw e
        } catch {
            throw PackError.migrationFailed("open+migrate: \(error)")
        }

        // 4. audit. The gate itself is the caller's: a rejected pack is kept. The
        //    copy records it (§2.6.2 step 4), Force import or not, with its mirror
        //    restored and lowered_pending back to 0, so it goes live recovered. What
        //    it holds is read now, for the overwrite verdict, and the copy starts a
        //    timeline of its own holding that (§7.1). Renewing before the verdict is
        //    the same as after: a refused import's staging is removed.
        let problems = try Audit.run(on: stagedQueue)
        let packVec = LedgerTimeline.vec(try stagedQueue.read { try LedgerTimeline.read($0) })
        try LoweredRecovery.finishImport(stagedQueue, now: Migrations.nowISO(),
                                         problems: problems.map(LoweredRecovery.Problem.init),
                                         instanceId: UUID().uuidString.lowercased(), packVec: packVec)
        try? stagedQueue.close()
        staged = true
        return StagedPack(dbPath: extracted.dbPath, attachmentsDir: extracted.attachmentsDir,
                          problems: problems, packVec: packVec)
    }

    /// Where `stage` unpacks each pack, in a folder of its own named
    /// `<stagingRun>-<uuid>`. A folder is removed when its pack's swap is done with
    /// it (`removeStaging(holding:)`), and any an earlier run left at launch
    /// (`removeEarlierImportStaging`).
    nonisolated static var importStagingRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("import-staging", isDirectory: true)
    }

    /// This run of the app, in the name of every folder it stages. A folder without it
    /// was staged by an earlier run.
    nonisolated static let stagingRun = UUID().uuidString

    /// Remove the staging folder `stagedDB` was unpacked into: only a folder directly
    /// in `importStagingRoot`, so a database from anywhere else leaves its folder alone.
    nonisolated static func removeStaging(holding stagedDB: URL) {
        let folder = stagedDB.deletingLastPathComponent().standardizedFileURL
        guard folder.deletingLastPathComponent().path == importStagingRoot.standardizedFileURL.path
        else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Remove the staging folders earlier runs left (#896). A pack held for Force
    /// import is held in memory, so it lasts only as long as the run that held it:
    /// nothing can still be using them. This run's own stay, since one may be held now.
    nonisolated static func removeEarlierImportStaging() {
        let fm = FileManager.default
        let root = importStagingRoot
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        where !name.hasPrefix(stagingRun + "-") {
            try? fm.removeItem(at: root.appendingPathComponent(name))
        }
    }

    /// The manifest's `min_reader_version` alone, before the pack is unpacked. Only a
    /// version counts; an absent field or `"unknown"` is no claim (design §1.5).
    nonisolated static func manifestCheck(_ manifest: PackManifest) -> VersionProbe.Admission {
        guard let claimed = manifest.minReaderVersion, VersionProbe.isISOVersion(claimed),
              claimed > Schema.version else { return .admit }
        return .refuse(.needsNewerApp(floor: claimed))
    }

    /// Let go of the pack held for Force import, and remove its staging folder: a full
    /// copy of a ledger nothing can swap in any more.
    func dropPendingRejected() {
        guard let held = pendingRejected else { return }
        pendingRejected = nil
        Self.removeStaging(holding: held.stagedDB)
    }

    // MARK: Reading an import's bytes (#897)
    //
    // A restore or an import starts before its bytes are read, and starting one lets
    // go of a held pack even when they then can't be: Force import only ever offers
    // the most recent attempt. Each screen reads through these, after Face ID.

    /// A backup's bytes, for a restore: from this device, else from the backup folder.
    func restoreBytes(of entry: BackupEntry, backups: AutoBackupManager = .shared,
                      icloud: ICloudSync = .shared) async -> Data? {
        dropPendingRejected()
        if entry.onDevice { return try? Data(contentsOf: backups.url(forName: entry.name)) }
        return await icloud.download(name: entry.name)
    }

    /// A kept copy's bytes, for a restore. Exporting a copy isn't an import, and reads
    /// `keptCopyPack` directly.
    func keptCopyRestoreBytes(_ copy: UnopenedCopies.Copy) async throws -> Data {
        dropPendingRejected()
        return try await keptCopyPack(copy)
    }

    /// A picked file's bytes, for an import, read inside its security scope.
    func importFileBytes(at url: URL) -> Data? {
        dropPendingRejected()
        let didStart = url.startAccessingSecurityScopedResource()
        defer { if didStart { url.stopAccessingSecurityScopedResource() } }
        return try? Data(contentsOf: url)
    }

    /// Force import found no pack held: a later restore or import let it go, while
    /// Force import's confirmation was open (#897).
    struct NothingToForce: LocalizedError, Equatable {
        var errorDescription: String? { RestoreWording.failure(self) }
    }

    /// D7 — iOS-only override: swap the RETAINED rejected pack's staged DB into
    /// the live location (a real import path that skips ONLY the audit gate).
    /// The rejected pack's problems are surfaced (not gated on). Throws
    /// `NothingToForce` when no pack is held.
    public func forceImportCurrentPack() throws {
        guard let pending = pendingRejected else { throw NothingToForce() }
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
    ///
    /// The pack's staging folder goes afterwards, whether the swap worked or not:
    /// both callers have already let go of the pack, so nothing can use it again,
    /// and each staging folder is a full copy of a ledger (#896).
    func swapInAndProject(stagedDB: URL, stagedAttachments: URL?,
                          problems: [Audit.AuditProblem], sparingKeptCopy: String? = nil) throws {
        defer { Self.removeStaging(holding: stagedDB) }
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
        self.liveFileRefusal = nil
        self.liveFileHold = nil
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
            // A ledger a newer finch saved is the user's newest data: its copy is
            // never removed to make room (design §2.3).
            let reason: String? = if case .needsNewerApp = liveFileRefusal { UnopenedCopies.needsNewerAppReason } else { nil }
            do {
                keptReceipts = try UnopenedCopies.keep(live, receipts: dst, sparing: sparingKeptCopy,
                                                       reason: reason).receipts
            }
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
        let rowCounts = try Projection.rowCounts(dbQueue: clone)   // 18 canonical tables
        // The versions the clone carries, never this app's constants (S6): a file a
        // newer finch stamped exports as that file.
        let versions = try clone.read { try Pack.ExportVersions.read($0) }
        let exportedAt = ISO8601DateFormatter().string(from: Date())
        let rowCountsJSON = String(
            data: try JSONSerialization.data(withJSONObject: rowCounts), encoding: .utf8) ?? "{}"
        // The checksum covers the 18 canonical tables (Checksum.swift, the web's
        // computeChecksum); it excludes db_metadata, so computing it before the
        // stamp below is the same as after.
        let checksum = try Checksum.compute(clone)
        // Stamp + checkpoint without a transaction (wal_checkpoint can't run
        // inside one); each statement auto-commits.
        try clone.writeWithoutTransaction { db in
            try db.execute(sql: """
                UPDATE db_metadata SET exported_at = ?, exported_from = ?, row_counts = ?, checksum = ?, updated_at = ?
                 WHERE id = 1
                """, arguments: [exportedAt, "ios", rowCountsJSON, checksum, exportedAt])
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
///
/// A copy of a ledger a newer finch saved is the exception: the user's newest data,
/// so no number of later restores may remove it (version-checks design §2.3, open
/// question 11). It says so in a file beside it, `<name>.reason`, holding
/// `needs-newer-app`; the cap neither counts nor removes it, and Delete still does.
enum UnopenedCopies {
    static let prefix = "finch.sqlite3.unopened-"
    static let keepCount = 3
    /// `-journal` too, so a copy of a file a crash left mid-write can still be
    /// rolled back (version-checks design §2.2.2).
    private static let sidecars = ["-wal", "-shm", "-journal"]
    static let receiptsSuffix = ".attachments"
    static let reasonSuffix = ".reason"
    /// What `<name>.reason` holds for a copy of a ledger a newer finch saved.
    static let needsNewerAppReason = "needs-newer-app"
    /// What `<name>.reason` holds for the copy "Upgrade anyway" keeps of a held ledger
    /// (contract design §2.6.2 step 5). Outside the cap too: it may hold the only record of
    /// the ledger as the older finch left it.
    static let keptBeforeUpgradeReason = "kept-before-upgrade"
    /// What is stored beside a copy under its name: its sidecars, its receipts and
    /// why it was kept.
    private static let companions = sidecars + [receiptsSuffix, reasonSuffix]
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

    /// A copy of a ledger a newer finch saved: never pruned.
    static func needsNewerApp(_ name: String, in dir: URL) -> Bool {
        reason(of: name, in: dir) == needsNewerAppReason
    }

    /// A copy outside the cap: of a ledger a newer finch saved, or the one Upgrade anyway
    /// kept. Never pruned; Delete still removes it.
    static func outsideCap(_ name: String, in dir: URL) -> Bool {
        [needsNewerAppReason, keptBeforeUpgradeReason].contains(reason(of: name, in: dir))
    }

    private static func reason(of name: String, in dir: URL) -> String? {
        guard let data = FileManager.default.contents(atPath: dir.appendingPathComponent(name + reasonSuffix).path)
        else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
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
    ///
    /// `reason`, when given, is written to `<name>.reason`; `needsNewerAppReason` and
    /// `keptBeforeUpgradeReason` take the copy out of the cap. `copyingReceipts` copies the
    /// receipts instead of moving them, for a copy of a ledger that stays live (Upgrade
    /// anyway).
    @discardableResult
    static func keep(_ live: URL, receipts: URL? = nil, now: Date = Date(),
                     sparing: String? = nil, reason: String? = nil,
                     copyingReceipts: Bool = false) throws -> (copy: URL, receipts: URL?) {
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
            if let reason {
                try Data(reason.utf8).write(to: dir.appendingPathComponent(name + reasonSuffix))
            }
            // Last: a move (a copy for Upgrade anyway), which the cleanup below can't undo.
            if let receipts, fm.fileExists(atPath: receipts.path) {
                let folder = receiptsFolder(of: name, in: dir)
                if copyingReceipts { try fm.copyItem(at: receipts, to: folder) } else { try fm.moveItem(at: receipts, to: folder) }
                keptReceipts = folder
            }
        } catch {
            remove(name, in: dir)
            throw error
        }
        // The new copy is never a candidate: with the clock moved back, older copies
        // can carry later stamps and would otherwise outrank it. Nor is the copy
        // being restored, which takes one of the places left. Nor any copy of a
        // ledger a newer finch saved, which doesn't take a place either.
        let others = names(in: dir).filter { $0 != name && !outsideCap($0, in: dir) }
        let spared = sparing.flatMap { others.contains($0) ? $0 : nil }
        let places = keepCount - (outsideCap(name, in: dir) ? 0 : 1) - (spared == nil ? 0 : 1)
        for old in toPrune(others.filter { $0 != spared }, keep: places) {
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

    /// Remove a copy's receipts, then its sidecars, then its `.reason`, then the copy
    /// itself, each step only once the one before is gone. A copy is what's listed, so
    /// one whose removal stops part-way stays listed and can be deleted again, instead
    /// of leaving a receipts folder nothing lists. Its sidecars go only after the
    /// receipts, so a copy left listed still has its `-wal`: the database it shows is
    /// complete. A copy left listed keeps its `.reason`, and with it its place outside
    /// the cap, when the removal stopped at its receipts or sidecars; when only the
    /// copy's own file couldn't be removed, the `.reason` is already gone and the copy
    /// counts against the cap again.
    private static func remove(_ name: String, in dir: URL) {
        let fm = FileManager.default
        let gone = { (url: URL) in !fm.fileExists(atPath: url.path) }
        let receiptsURL = dir.appendingPathComponent(name + receiptsSuffix)
        try? fm.removeItem(at: receiptsURL)
        guard gone(receiptsURL) else { return }
        let sidecarURLs = sidecars.map { dir.appendingPathComponent(name + $0) }
        for url in sidecarURLs { try? fm.removeItem(at: url) }
        guard sidecarURLs.allSatisfy(gone) else { return }
        // Its reason last but one: a copy left listed by an earlier step keeps it.
        let reasonURL = dir.appendingPathComponent(name + reasonSuffix)
        try? fm.removeItem(at: reasonURL)
        guard gone(reasonURL) else { return }
        try? fm.removeItem(at: dir.appendingPathComponent(name))
    }

    // MARK: The Backups screens' list (#875)

    /// One kept copy, as the Backups screens list it.
    struct Copy: Identifiable, Equatable, Sendable {
        let name: String
        let keptAt: Date
        /// The file, its sidecars and its receipts: everything Delete frees.
        let size: Int64
        /// A copy of a ledger a newer finch saved, outside the cap.
        var needsNewerApp = false
        var id: String { name }
    }

    /// The kept copies in `dir`, newest first. A name whose stamp isn't a date isn't
    /// one finch made, and isn't listed.
    static func copies(in dir: URL) -> [Copy] {
        let fm = FileManager.default
        return names(in: dir).sorted(by: >).compactMap { name in
            guard let date = stampFormatter.date(from: String(name.dropFirst(prefix.count))) else { return nil }
            let files = ([""] + sidecars + [reasonSuffix]).reduce(Int64(0)) { total, sfx in
                let attrs = try? fm.attributesOfItem(atPath: dir.appendingPathComponent(name + sfx).path)
                return total + ((attrs?[.size] as? NSNumber)?.int64Value ?? 0)
            }
            return Copy(name: name, keptAt: date, size: files + receiptsSize(of: name, in: dir),
                        needsNewerApp: needsNewerApp(name, in: dir))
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

    /// A kept copy as `.finch` bytes, so it opens as a normal import in a newer finch
    /// (`asIsPack`). Its receipts go in as a normal export's do (`receipts(of:in:)`).
    nonisolated static func pack(_ copy: Copy, in dir: URL, now: Date = Date()) throws -> Data {
        guard names(in: dir).contains(copy.name) else { throw NotAKeptCopy() }
        return try asIsPack(dir.appendingPathComponent(copy.name),
                            receipts: receipts(of: copy.name, in: dir), now: now)
    }

    /// `file` as `.finch` bytes, as it is: a kept copy, or the live file this version
    /// refused (Backups › Export a copy). Importers read only the pack's database, so
    /// the file's `-wal` is folded into it first (`folded`). When SQLite can't open
    /// the file even for that, the raw file goes in with its sidecars beside it
    /// (`Pack.BuildInput.dbSidecars`). Nothing is upgraded either way, so the
    /// manifest claims no schema version, floor or row counts: importers read them
    /// from the database itself (design §1.5). The pack format is the one the
    /// database inside calls for: "2" when its floor is above `FROZEN_VERSION` or the
    /// version check wouldn't admit it, so an older finch refuses it, and "2" when it
    /// can't be read at all. The file and its sidecars are only read.
    nonisolated static func asIsPack(_ file: URL, receipts: [Pack.BuildInput.AttachmentFile],
                                     now: Date = Date()) throws -> Data {
        let dbBytes: Data
        var sidecarBytes: [String: Data] = [:]
        let format: String
        if let folded = folded(file) {
            dbBytes = folded.bytes
            format = folded.packFormat
        } else {
            dbBytes = try Data(contentsOf: file)
            for sfx in sidecars where FileManager.default.fileExists(atPath: file.path + sfx) {
                sidecarBytes[sfx] = try Data(contentsOf: URL(fileURLWithPath: file.path + sfx))
            }
            format = "2"
        }
        return try Pack.build(Pack.BuildInput(
            dbBytes: dbBytes,
            attachmentFiles: receipts,
            dbSidecars: sidecarBytes,
            meta: Pack.BuildInput.Meta(
                appVersion: FinchCore.version, schemaVersion: "unknown",
                exportedAt: ISO8601DateFormatter().string(from: now),
                exportedFrom: PackManifest.ExportedFrom(device: "ios", deviceId: nil, deviceName: nil),
                rowCounts: [:], packFormatVersion: format))).bytes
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
        receipts(under: receiptsFolder(of: name, in: dir))
    }

    /// The receipts in `folder`, laid out as `attachments/` is, as a pack's
    /// attachments. See `receipts(of:in:)`.
    nonisolated static func receipts(under folder: URL) -> [Pack.BuildInput.AttachmentFile] {
        let fm = FileManager.default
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
    /// comes back unchanged. With it, the pack format the folded database calls for
    /// (`VersionProbe.packFormat`), from a version check of those same bytes.
    nonisolated static func folded(_ file: URL) -> (bytes: Data, packFormat: String)? {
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
            // An as-is copy describes a ledger only as it stands now: a checksum an
            // earlier export stamped vouches for other bytes, and the importer would
            // refuse it forever once the ledger has changed. Clear it when the copy
            // has the column; the checksum excludes db_metadata, so nothing else
            // changes. Mirrors the web's clearChecksum (as-is-copy.ts).
            let hasChecksum = (try? queue.read { db in
                try db.tableExists("db_metadata")
                    && db.columns(in: "db_metadata").contains(where: { $0.name == "checksum" })
            }) ?? false
            if hasChecksum {
                _ = try? queue.writeWithoutTransaction { conn in
                    try conn.execute(sql: "UPDATE db_metadata SET checksum = NULL WHERE id = 1")
                }
            }
            // (busy, log frames, checkpointed frames): busy means not every frame went in.
            let busy = try queue.writeWithoutTransaction { conn in
                try Int.fetchOne(conn, sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            }
            try queue.close()
            guard busy == 0 else { return nil }
            let bytes = try Data(contentsOf: db)
            let format = (try? VersionProbe.probe(at: db, purpose: .import)).map(VersionProbe.packFormat) ?? "2"
            return (bytes, format)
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

    /// The ledger this version refused (`liveFileRefusal`), as `.finch` bytes, as it
    /// is, with its receipts (`UnopenedCopies.asIsPack`): what Backups › Export a
    /// copy shares. Built off the main actor. Only while the ledger is refused: an
    /// open one exports the usual way.
    func refusedLedgerPack() async throws -> Data {
        guard liveFileRefusal != nil || liveFileHold != nil, dbQueue == nil else { throw NotRefused() }
        let file = liveDBURL
        let attachments = attachmentsRoot
        return try await Task.detached(priority: .userInitiated) {
            try UnopenedCopies.asIsPack(file, receipts: UnopenedCopies.receipts(under: attachments))
        }.value
    }

    /// `refusedLedgerPack` in a temporary `.finch` file, to hand to the share sheet.
    func exportRefusedLedger() async throws -> URL {
        let data = try await refusedLedgerPack()
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)
            .timeZone(separator: .omitted).dateSeparator(.omitted).timeSeparator(.omitted))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("finch-\(stamp).finch")
        try data.write(to: url, options: .atomic)
        return url
    }

    /// The ledger isn't refused, so there is no copy to export as it is.
    struct NotRefused: Error {}

    /// "Upgrade anyway" on a held ledger (contract design §2.6.2 step 5, open question 12 c):
    /// keep a copy of it first, outside the cap of 3, with a copy of its receipts (the
    /// ledger stays live, so they stay too), then record its problems, run the waiting
    /// steps and open it. A step that fails leaves it at its last completed step, with the
    /// copy kept, and the usual "couldn't upgrade" message. Does nothing unless held.
    func upgradeAnyway() async throws {
        guard liveFileHold != nil, dbQueue == nil else { return }
        let live = liveDBURL
        let receipts = attachmentsRoot
        let steps = contractSteps
        // The copy first: without it, nothing is upgraded and the ledger stays held.
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try UnopenedCopies.keep(live, receipts: receipts, reason: UnopenedCopies.keptBeforeUpgradeReason,
                                        copyingReceipts: true)
            }.value
        } catch {
            throw UnopenedCopies.CopyFailed(underlying: "\(error)")
        }
        let done = try? await Task.detached(priority: .userInitiated) { () throws -> Int in
            let q = try DatabaseQueue(path: live.path)
            defer { try? q.close() }
            return try LoweredRecovery.upgradeAnyway(q, steps: steps, now: Migrations.nowISO()).problemCount
        }.value
        liveFileHold = nil
        liveFileUnopened = false
        dataError = nil
        // Opens the upgraded ledger; after a step that failed, the recovery runs it once
        // more and, failing again, shows the usual "couldn't upgrade" message.
        bootstrap()
        guard dbQueue != nil, let done else { return }
        ledgerNotice = RestoreWording.olderVersionChecked(problems: done)
        runAuditInBackground()
    }

    func deleteKeptCopy(_ copy: UnopenedCopies.Copy) throws {
        try UnopenedCopies.delete(copy, in: keptCopiesDirectory)
    }
}

/// The version check refused a pack before anything was replaced (version-checks
/// design §2.4): `stage` throws it, the restore and import screens word it
/// (`RestoreWording.importRefusal`). `LocalizedError` covers the import button,
/// which shows `localizedDescription` for errors that aren't `PackError`.
struct ImportRefused: LocalizedError, Equatable {
    let refusal: VersionProbe.Refusal
    var errorDescription: String? { RestoreWording.importRefusal(refusal) }
}
