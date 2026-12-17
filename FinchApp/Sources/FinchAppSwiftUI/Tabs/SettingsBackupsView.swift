import SwiftUI
import FinchCore
import UniformTypeIdentifiers

/// Settings › Backup & Sync › Backups — the merged on-device + iCloud Drive
/// backup history. Swipe a snapshot right to restore it: **replaces all current
/// data**, so it's gated (destructive confirm → Face-ID → auto-backup the current
/// state first, so the restore is reversible → loadPack + audit gate). Swipe left
/// to delete it everywhere it's saved; long-press for the same actions + Share.
struct SettingsBackupsView: View {
    @EnvironmentObject private var store: FinchStore
    @EnvironmentObject private var gate: BiometricGate
    @StateObject private var backups = AutoBackupManager.shared
    @StateObject private var icloud = ICloudSync.shared

    @AppStorage(AutoBackupManager.retentionKey) private var retention = AutoBackupManager.defaultRetention
    @AppStorage(AutoBackupManager.frequencyKey) private var frequencyRaw = BackupFrequency.daily.rawValue
    @State private var pickingFolder = false
    @State private var retentionExpanded = false   // collapsible count wheel (iOS)
    @State private var pendingRestore: BackupEntry?
    @State private var pendingDelete: BackupEntry?
    @State private var restoring: BackupEntry?     // in-flight (download + loadPack)
    @State private var errorMessage: String?
    @State private var auditMessage: String?
    @State private var pendingOverwrite: FinchStore.StagedImport?   // the overwrite warning (§7.5)
    // The copies a restore kept of a file that couldn't be opened (#875). Read from
    // disk on appear and after anything that can add or remove one.
    @State private var keptCopies: [UnopenedCopies.Copy] = []
    @State private var pendingCopyRestore: UnopenedCopies.Copy?
    @State private var pendingCopyDelete: UnopenedCopies.Copy?
    @State private var busyCopy: String?           // in-flight restore or export
    @State private var exportedCopy: ExportedFile?
    @State private var exportError: String?
    @State private var exportingRefused = false    // Export a copy in flight (#892)
    @State private var upgrading = false           // Upgrade anyway in flight (§2.6.2)

    private var isBusy: Bool { restoring != nil || busyCopy != nil || exportingRefused || upgrading }

    private var entries: [BackupEntry] {
        BackupHistory.merge(local: backups.localBackups(), iCloud: icloud.remoteBackups)
    }

    var body: some View { withKeptCopyDialogs(backupsList) }

    private var backupsList: some View {
        List {
            // First, and only while the version check refuses the ledger on this
            // device (#892): that ledger as it is, so it can be kept or opened in a
            // newer finch.
            if let hold = store.liveFileHold {
                // Held after an older finch changed the ledger (Q12 c): upgrade it anyway
                // (finch keeps a copy first), or keep a copy of it as it is.
                Section {
                    Button { Task { await upgradeAnyway() } } label: {
                        HStack {
                            Label(RestoreWording.upgradeAnyway, systemImage: "arrow.up.circle")
                            Spacer()
                            if upgrading { ProgressView() }
                        }
                    }
                    .disabled(isBusy)
                    Button { Task { await exportRefused() } } label: {
                        HStack {
                            Label(RestoreWording.exportRefusedRow, systemImage: "square.and.arrow.up")
                            Spacer()
                            if exportingRefused { ProgressView() }
                        }
                    }
                    .disabled(isBusy)
                } footer: {
                    Text(RestoreWording.olderVersionHeld(newProblems: hold.newProblems))
                }
            } else if store.liveFileRefusal != nil {
                Section {
                    Button { Task { await exportRefused() } } label: {
                        HStack {
                            Label(RestoreWording.exportRefusedRow, systemImage: "square.and.arrow.up")
                            Spacer()
                            if exportingRefused { ProgressView() }
                        }
                    }
                    .disabled(isBusy)
                } footer: {
                    Text(RestoreWording.exportRefusedFooter)
                }
            }

            // On this device — the always-on single latest snapshot: a quick,
            // offline restore point, refreshed at most once a day (forced writes
            // — "Back up now" and the pre-restore safety copy — always refresh it).
            Section {
                LabeledContent("Latest on this device",
                               value: backups.lastBackupAt.map(Self.full) ?? String(localized: "None yet"))
                Button("Back up now") { Task { await backups.flush() } }
                    .disabled(store.ledgers.isEmpty)
                if let err = backups.lastError {
                    Text(err).foregroundStyle(.red).font(.caption)
                }
            } header: {
                Text("On this device")
            } footer: {
                Text("finch keeps its latest backup on this device, refreshed at most once a day — a quick, offline restore point. “Back up now” always writes a fresh one. Turn on a backup folder to keep a browsable history off-device.")
            }

            // Folder backup — opt-in browsable history in an iCloud Drive folder,
            // synced across devices. Count + frequency scope this folder only.
            Section {
                Toggle("Back up to a folder", isOn: Binding(
                    get: { icloud.designatedFolderName != nil },
                    set: { on in if on { pickingFolder = true } else { icloud.clearFolder() } })).switchOnlyToggles()
                .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
                    if case .success(let url) = result { icloud.setFolder(url) }
                }
                if icloud.mirrorFailing {
                    Label("Backup folder unavailable — re-select it. Your latest backup is still saved on this device.", systemImage: "exclamationmark.icloud")
                        .font(.caption).foregroundStyle(.orange)
                }
                if icloud.designatedFolderName != nil {
                    Button { pickingFolder = true } label: {
                        LabeledContent("Folder", value: icloud.designatedFolderName ?? "")
                    }
                    // Count: a collapsible wheel row (the inline date-picker pattern —
                    // ~180pt when open, so it stays collapsed until you're changing it).
                    // macOS has no wheel style; a menu picker is the native equivalent.
                    #if os(macOS)
                    Picker("Number of backups", selection: $retention) {
                        ForEach(AutoBackupManager.retentionRange, id: \.self) { Text("\($0)").tag($0) }
                    }
                    #else
                    // Concrete Colors, not .primary/.secondary: inside a Button the
                    // hierarchical styles resolve against the accent tint, turning
                    // the whole row blue.
                    Button { withAnimation { retentionExpanded.toggle() } } label: {
                        LabeledContent("Number of backups") {
                            Text("\(retention)")
                                .foregroundStyle(retentionExpanded ? Color.accentColor : Color.secondary)
                        }
                        .foregroundStyle(Color.primary)
                    }
                    if retentionExpanded {
                        Picker("Number of backups", selection: $retention) {
                            ForEach(AutoBackupManager.retentionRange, id: \.self) { Text("\($0)").tag($0) }
                        }
                        .pickerStyle(.wheel)
                        .labelsHidden()
                    }
                    #endif
                    Picker("Frequency", selection: $frequencyRaw) {
                        ForEach(BackupFrequency.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                }
            } header: {
                Text("Folder backup")
            } footer: {
                Text(icloud.designatedFolderName != nil
                     ? "Keeps this device's newest \(retention) backups in the folder. Frequency is a minimum interval — at most once per that period, the next time you make a change. “Back up now” always writes."
                     : "Pick an iCloud Drive folder to keep a browsable history off-device and share it across your devices.")
            }

            if entries.isEmpty {
                Section("History") {
                    Text("No backups yet.").foregroundStyle(.secondary).font(.callout)
                }
            } else {
                Section {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { idx, e in
                        row(e, isLatest: idx == 0)
                    }
                } header: {
                    Text("History")
                } footer: {
                    Text(RestoreWording.historyFooter(liveFileUnopened: store.liveFileUnopened))
                }
            }

            // Last, and only when there is one, so the screen is otherwise unchanged.
            if !keptCopies.isEmpty {
                Section {
                    ForEach(keptCopies) { keptCopyRow($0) }
                } header: {
                    Text(RestoreWording.keptCopiesHeader)
                } footer: {
                    Text(RestoreWording.keptCopiesFooter)
                }
            }
        }
        // Older builds allowed counts up to 50 — snap a stored value into the wheel's range.
        .onAppear { retention = min(max(retention, AutoBackupManager.retentionRange.lowerBound), AutoBackupManager.retentionRange.upperBound) }
        .onChange(of: retention) { _, _ in backups.pruneNow() }
        .navigationTitle("Backups")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .errorAlert($errorMessage, title: "Restore failed")
        .confirmationDialog(
            pendingRestore.map { "Restore the backup from \(Self.full($0.date))?" } ?? "",
            isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
            titleVisibility: .visible, presenting: pendingRestore) { e in
            Button("Restore", role: .destructive) { Task { await restore(e) } }
        } message: { _ in
            Text(RestoreWording.confirmation(liveFileUnopened: store.liveFileUnopened))
        }
        .alert("Backup failed its integrity check", isPresented: Binding(
            get: { auditMessage != nil }, set: { if !$0 { auditMessage = nil } }),
            presenting: auditMessage) { _ in Button("OK", role: .cancel) {} } message: { Text($0) }
        .alert("Delete this backup?", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete) { e in
            Button("Delete", role: .destructive) { delete(e) }
            Button("Cancel", role: .cancel) {}
        } message: { e in
            Text("The backup from \(Self.full(e.date)) will be removed everywhere it’s saved. This can’t be undone.")
        }
    }

    /// The kept copies' list refresh, dialogs and share sheet: split from the list so
    /// each half type-checks in reasonable time.
    private func withKeptCopyDialogs(_ content: some View) -> some View {
        content
        .onAppear { keptCopies = store.keptCopies() }
        .onChange(of: store.liveFileUnopened) { _, _ in keptCopies = store.keptCopies() }
        .confirmationDialog(
            pendingCopyRestore.map { RestoreWording.keptCopyRestoreTitle(keptOn: Self.full($0.keptAt)) } ?? "",
            isPresented: Binding(get: { pendingCopyRestore != nil }, set: { if !$0 { pendingCopyRestore = nil } }),
            titleVisibility: .visible, presenting: pendingCopyRestore) { c in
            Button("Restore", role: .destructive) { Task { await restore(c) } }
        } message: { _ in
            Text(RestoreWording.confirmation(liveFileUnopened: store.liveFileUnopened))
        }
        .alert(RestoreWording.keptCopyDeleteTitle, isPresented: Binding(
            get: { pendingCopyDelete != nil }, set: { if !$0 { pendingCopyDelete = nil } }),
            presenting: pendingCopyDelete) { c in
            Button("Delete", role: .destructive) {
                // Already gone (it isn't a kept copy any more) is what Delete wanted.
                try? store.deleteKeptCopy(c)
                keptCopies = store.keptCopies()
            }
            Button("Cancel", role: .cancel) {}
        } message: { c in
            Text(RestoreWording.keptCopyDeleteMessage(keptOn: Self.full(c.keptAt)))
        }
        .errorAlert($exportError, title: "Export failed")
        .overwriteAlert($pendingOverwrite, store: store) { await commit($0) }
        .sheet(item: $exportedCopy) { file in
            ShareLink(item: file.url, preview: SharePreview("finch pack"))
        }
    }

    /// Swipe right to restore, left to export or delete; long-press for the same.
    @ViewBuilder private func keptCopyRow(_ c: UnopenedCopies.Copy) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(RestoreWording.keptCopyRow(c, keptOn: Self.full(c.keptAt))).foregroundStyle(.primary)
                Text(Self.size(c.size)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if busyCopy == c.name { ProgressView() }
        }
        .swipeActions(edge: .leading) {
            SwipeButton("Restore", systemImage: "arrow.counterclockwise") { pendingCopyRestore = c }
                .tint(.blue)
                .disabled(isBusy)
        }
        .swipeActions(edge: .trailing) {
            SwipeButton("Delete", systemImage: "trash") { pendingCopyDelete = c }
                .tint(.red)
                .disabled(isBusy)
            SwipeButton("Export", systemImage: "square.and.arrow.up") { Task { await export(c) } }
                .tint(.gray)
                .disabled(isBusy)
        }
        .contextMenu {
            Button { pendingCopyRestore = c } label: { Label("Restore", systemImage: "arrow.counterclockwise") }
                .disabled(isBusy)
            Button { Task { await export(c) } } label: { Label("Export", systemImage: "square.and.arrow.up") }
                .disabled(isBusy)
            Button(role: .destructive) { pendingCopyDelete = c } label: { Label("Delete", systemImage: "trash") }
                .disabled(isBusy)
        }
    }

    /// The normal restore, the copy packed first: when this version still can't open
    /// it, the restore fails saying to update finch.
    private func restore(_ c: UnopenedCopies.Copy) async {
        pendingCopyRestore = nil
        guard await gate.confirmSensitive() else { return }
        busyCopy = c.name
        defer { busyCopy = nil; keptCopies = store.keptCopies() }
        let data: Data
        do { data = try await store.keptCopyRestoreBytes(c) }
        catch { errorMessage = RestoreWording.failure(error); return }
        await load(data, sparingKeptCopy: c.name)
    }

    /// Gated like the Export button: the pack holds the whole ledger.
    private func export(_ c: UnopenedCopies.Copy) async {
        guard await gate.confirmSensitive() else { return }
        busyCopy = c.name
        defer { busyCopy = nil }
        do { exportedCopy = ExportedFile(url: try await store.exportKeptCopy(c)) }
        catch { exportError = error.localizedDescription }
    }

    /// The refused ledger as it is, gated like the Export button: the pack holds the
    /// whole ledger.
    /// Keep a copy of the held ledger, then upgrade and open it (§2.6.2 step 5).
    private func upgradeAnyway() async {
        guard !isBusy else { return }
        upgrading = true
        defer { upgrading = false }
        do { try await store.upgradeAnyway() }
        catch { store.dataError = error.localizedDescription }
    }

    private func exportRefused() async {
        guard !isBusy, await gate.confirmSensitive() else { return }
        exportingRefused = true
        defer { exportingRefused = false }
        do { exportedCopy = ExportedFile(url: try await store.exportRefusedLedger()) }
        catch { exportError = error.localizedDescription }
    }

    /// Remove a snapshot from every store it lives in — the on-device copy and/or
    /// the folder copy (including folder backups made by another device: manual
    /// delete is explicit intent; only AUTOMATIC pruning is device-scoped).
    private func delete(_ e: BackupEntry) {
        if e.onDevice { backups.deleteLocal(name: e.name) }
        if e.inICloud { icloud.delete(name: e.name) }
    }

    /// An inert row (no tap action): swipe right to restore, left to delete;
    /// long-press for the same actions + Share.
    @ViewBuilder private func row(_ e: BackupEntry, isLatest: Bool) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.full(e.date)).foregroundStyle(.primary)
                Text(Self.size(e.size)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if isLatest {
                Text("Latest").font(.caption2).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.secondary.opacity(0.15), in: Capsule())
            }
            locationBadges(e)
            if restoring?.id == e.id { ProgressView() }
        }
        .swipeActions(edge: .leading) {
            SwipeButton("Restore", systemImage: "arrow.counterclockwise") { pendingRestore = e }
                .tint(.blue)
                .disabled(isBusy)
        }
        .swipeActions(edge: .trailing) {
            SwipeButton("Delete", systemImage: "trash") { pendingDelete = e }
                .tint(.red)
                .disabled(isBusy)
        }
        .contextMenu {
            Button { pendingRestore = e } label: { Label("Restore", systemImage: "arrow.counterclockwise") }
                .disabled(isBusy)
            // iCloud-only snapshots are already in Files › iCloud Drive › finch, so
            // in-app Share only needs to cover on-device packs.
            if e.onDevice {
                ShareLink(item: backups.url(forName: e.name)) { Label("Share", systemImage: "square.and.arrow.up") }
            }
            Button(role: .destructive) { pendingDelete = e } label: { Label("Delete", systemImage: "trash") }
                .disabled(isBusy)
        }
    }

    /// 📱 on-device · ☁︎ in iCloud (down-arrow = not yet downloaded).
    @ViewBuilder private func locationBadges(_ e: BackupEntry) -> some View {
        HStack(spacing: 4) {
            if e.onDevice { Image(systemName: "iphone").foregroundStyle(.secondary) }
            if e.inICloud { Image(systemName: e.downloaded ? "folder" : "icloud.and.arrow.down").foregroundStyle(.secondary) }
        }
        .font(.subheadline)
        .accessibilityLabel(e.onDevice && e.inICloud ? "On device and in backup folder" : e.onDevice ? "On device" : "In backup folder")
    }

    /// Restore: confirm (done) → Face-ID → fetch bytes → stage → (the overwrite warning)
    /// → auto-backup current → swap. On a successful restore the pre-restore state is the
    /// new Latest.
    private func restore(_ e: BackupEntry) async {
        pendingRestore = nil
        guard await gate.confirmSensitive() else { return }
        restoring = e
        // A restore over a file that couldn't be opened keeps a copy of it.
        defer { restoring = nil; keptCopies = store.keptCopies() }
        // Read the target's bytes BEFORE snapshotting the current state — flush()
        // refreshes the single local latest (pruning the previous on-device copy)
        // and re-prunes the folder to its retention, either of which could evict
        // this very snapshot. Read first, then flush. Reading starts the restore, so
        // it lets go of a pack held for Force import, even when it fails (#897).
        guard let data = await store.restoreBytes(of: e, backups: backups, icloud: icloud) else { errorMessage = String(localized: "Couldn't read that backup — it may still be downloading from iCloud."); return }
        await load(data)
    }

    /// The tail every restore shares, once the target's bytes are in hand: stage and judge
    /// it; when it would lose changes the backup doesn't have, ask first (contract design
    /// §7.5); then back up the current state and swap.
    private func load(_ data: Data, sparingKeptCopy: String? = nil) async {
        do {
            let staged = try await store.stageImport(from: data, sparingKeptCopy: sparingKeptCopy)
            if case .warn = staged.verdict { pendingOverwrite = staged; return }
            await commit(staged)
        } catch PackError.auditFailed(let problems) {
            auditMessage = String(localized: "\(problems.count) integrity problem(s). Use Settings › About › Force import to override (iOS only).")
        } catch {
            errorMessage = RestoreWording.failure(error)
            Haptics.warning()
        }
    }

    /// Back up the current state, then swap the staged backup in.
    private func commit(_ staged: FinchStore.StagedImport) async {
        await backups.flush()   // reversible: snapshot the current state (now safe — bytes are in hand)
        do {
            try store.commitImport(staged)
            Haptics.success()
        } catch {
            errorMessage = RestoreWording.failure(error)
            Haptics.warning()
        }
    }

    // MARK: formatting
    private static func full(_ d: Date) -> String {
        d.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(AppDate.h24Locale))
    }
    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
