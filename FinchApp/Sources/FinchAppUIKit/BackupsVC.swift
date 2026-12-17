#if os(iOS)
import UIKit
import SwiftUI
import Combine
import UniformTypeIdentifiers
import FinchCore

/// Phase 2, screen 21: `SettingsBackupsView` converted to UIKit.
///
/// The merged on-device + folder backup history. This was the LAST hosted SwiftUI
/// scroll view sitting in a pushed page — reproducer B — so with it converted no
/// pushed page in the app hosts one.
///
/// THE RESTORE PATH IS THE DANGEROUS PART and its ORDER is load-bearing, so it is
/// reproduced step for step from the SwiftUI original:
///
///   confirm → biometric gate → READ THE TARGET'S BYTES → stageImport → (the overwrite
///   warning, when it would lose changes) → flush() → commitImport
///
/// The bytes must be read BEFORE the safety flush, because `flush()` refreshes the
/// single on-device latest (pruning the previous copy) and re-prunes the folder to
/// its retention — either of which can evict the very snapshot being restored.
/// Reading first makes the restore safe against its own safety net. Do not reorder
/// these for tidiness.
final class BackupsVC: UIViewController {

    private let store: FinchStore
    init(store: FinchStore = .shared) { self.store = store; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    private let gate = BiometricGate.shared
    private let backups = AutoBackupManager.shared
    private let icloud = ICloudSync.shared
    private var cancellables = Set<AnyCancellable>()

    /// The snapshot currently being restored, if any — drives the row spinner and
    /// disables every destructive action while in flight.
    private var restoring: BackupEntry?
    /// The kept copy being restored or exported, if any: its row spins and every
    /// destructive action waits, as for `restoring`.
    private var busyCopy: String?
    /// Export a copy is building the refused ledger's pack.
    private var exportingRefused = false
    private var upgrading = false
    private var isBusy: Bool { restoring != nil || busyCopy != nil || exportingRefused || upgrading }

    /// `refused` comes first and only while the version check refuses the ledger on
    /// this device (#892); `keptCopies` comes last and only when a copy exists. The
    /// screen is otherwise as it was.
    enum SectionID: Hashable { case refused, device, folder, history, keptCopies }
    /// Export a copy: the refused ledger as it is.
    static let exportRefusedID = "__export_refused__"
    static let upgradeAnywayID = "__upgrade_anyway__"

    static let latestID = "__latest__"
    static let backUpNowID = "__back_up_now__"
    static let backupErrorID = "__backup_error__"
    static let folderToggleID = "__folder_toggle__"
    static let mirrorFailingID = "__mirror_failing__"
    static let folderNameID = "__folder_name__"
    static let retentionID = "__retention__"
    static let retentionWheelID = "__retention_wheel__"
    static let frequencyID = "__frequency__"
    static let emptyHistoryID = "__empty_history__"
    private static let entryPrefix = "__entry__"
    static let keptCopyPrefix = "__kept__"

    private var collectionView: UICollectionView!
    private(set) var dataSource: UICollectionViewDiffableDataSource<SectionID, String>!
    typealias CellRegistration = UICollectionView.CellRegistration<UICollectionViewListCell, String>
    /// The cell registration's handler, kept so a test can hand it a cell that last
    /// showed another row, the way the list reuses cells (`SettingsSwitchReuseTests`).
    private(set) var configureCell: CellRegistration.Handler?
    private var sectionIDs: [SectionID] = []
    private var entryByID: [String: BackupEntry] = [:]
    private var keptCopyByID: [String: UnopenedCopies.Copy] = [:]
    private var latestEntryID: String?
    /// The count wheel is collapsed until you are actually changing it — open it is
    /// ~180pt, which would dwarf the section.
    private var retentionExpanded = false

    private var retention: Int {
        UserDefaults.standard.object(forKey: AutoBackupManager.retentionKey) as? Int
            ?? AutoBackupManager.defaultRetention
    }
    private var frequencyRaw: String {
        UserDefaults.standard.string(forKey: AutoBackupManager.frequencyKey) ?? BackupFrequency.daily.rawValue
    }
    private var entries: [BackupEntry] {
        BackupHistory.merge(local: backups.localBackups(), iCloud: icloud.remoteBackups)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Backups")
        navigationItem.largeTitleDisplayMode = .always
        // Older builds allowed counts up to 50 — snap a stored value into range, as
        // the SwiftUI screen did on appear.
        let clamped = min(max(retention, AutoBackupManager.retentionRange.lowerBound),
                          AutoBackupManager.retentionRange.upperBound)
        if clamped != retention { UserDefaults.standard.set(clamped, forKey: AutoBackupManager.retentionKey) }

        configureCollectionView()
        configureDataSource()
        applySnapshot()

        Publishers.Merge(backups.objectWillChange, icloud.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applySnapshot() }
            .store(in: &cancellables)
        // The history footer says whether the current data is backed up first, which
        // changes once a restore replaces a file that couldn't be opened. Footers
        // aren't reconfigured with the items, so reload that section's.
        store.$liveFileUnopened
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reloadHistoryFooter() }
            .store(in: &cancellables)
        // Export a copy shows only while the ledger is refused, which a restore ends.
        store.$liveFileRefusal
            .map { $0 != nil }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applySnapshot() }
            .store(in: &cancellables)
        // Upgrade anyway shows only while the ledger is held, which it or a restore ends.
        store.$liveFileHold
            .map { $0 != nil }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applySnapshot() }
            .store(in: &cancellables)
    }

    // MARK: Collection view

    private func configureCollectionView() {
        let layout = UICollectionViewCompositionalLayout { [weak self] index, env in
            var config = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
            config.headerMode = .supplementary
            config.footerMode = .supplementary
            config.leadingSwipeActionsConfigurationProvider = { [weak self] ip in
                self?.restoreSwipe(at: ip)
            }
            config.trailingSwipeActionsConfigurationProvider = { [weak self] ip in
                self?.deleteSwipe(at: ip)
            }
            _ = index
            return NSCollectionLayoutSection.list(using: config, layoutEnvironment: env)
        }
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.delegate = self
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func configureDataSource() {
        let configure: CellRegistration.Handler = { [weak self] cell, _, id in
            guard let self else { return }
            // Clear what the cell carries over from its last row, keeping the switch
            // only for the folder row: removing it from the hierarchy is what destroyed the
            // glass and swallowed taps, and leaving it on any other row shows a switch
            // that row doesn't have (#924). See ToggleAccessory.
            ToggleAccessory.resetAccessories(of: cell, keepingSwitch: id == Self.folderToggleID)
            var cfg = cell.defaultContentConfiguration()

            switch id {
            case Self.upgradeAnywayID:
                cfg.text = RestoreWording.upgradeAnyway
                cfg.image = UIImage(systemName: "arrow.up.circle")
                cfg.textProperties.color = self.isBusy ? .tertiaryLabel : .tintColor
                cell.contentConfiguration = cfg
                if self.upgrading {
                    let spinner = UIActivityIndicatorView(style: .medium)
                    spinner.startAnimating()
                    cell.accessories = [.customView(configuration: .init(customView: spinner,
                                                                         placement: .trailing()))]
                }

            case Self.exportRefusedID:
                cfg.text = RestoreWording.exportRefusedRow
                cfg.image = UIImage(systemName: "square.and.arrow.up")
                cfg.textProperties.color = self.isBusy ? .tertiaryLabel : .tintColor
                cell.contentConfiguration = cfg
                if self.exportingRefused {
                    let spinner = UIActivityIndicatorView(style: .medium)
                    spinner.startAnimating()
                    cell.accessories = [.customView(configuration: .init(customView: spinner,
                                                                         placement: .trailing()))]
                }

            case Self.latestID:
                self.configureValueRow(cell, String(localized: "Latest on this device"),
                                       self.backups.lastBackupAt.map(Self.full)
                                        ?? String(localized: "None yet"))

            case Self.backUpNowID:
                cfg.text = String(localized: "Back up now")
                cfg.textProperties.color = self.store.ledgers.isEmpty ? .tertiaryLabel : .tintColor
                cell.contentConfiguration = cfg

            case Self.backupErrorID:
                cfg.text = self.backups.lastError
                cfg.textProperties.color = .systemRed
                cfg.textProperties.font = .preferredFont(forTextStyle: .caption1)
                cell.contentConfiguration = cfg

            case Self.folderToggleID:
                cfg.text = String(localized: "Back up to a folder")
                cell.contentConfiguration = cfg
                ToggleAccessory.install(on: cell,
                                        isOn: self.icloud.designatedFolderName != nil) { [weak self] on in
                    guard let self else { return }
                    if on { self.pickFolder() } else { self.icloud.clearFolder() }
                }

            case Self.mirrorFailingID:
                cfg.text = String(localized: "Backup folder unavailable — re-select it. Your latest backup is still saved on this device.")
                cfg.textProperties.color = .systemOrange
                cfg.textProperties.font = .preferredFont(forTextStyle: .caption1)
                cfg.image = UIImage(systemName: "exclamationmark.icloud")
                cell.contentConfiguration = cfg

            case Self.folderNameID:
                self.configureValueRow(cell, String(localized: "Folder"),
                                       self.icloud.designatedFolderName ?? "")
                cell.accessories.append(.disclosureIndicator())

            case Self.retentionID:
                cfg.text = String(localized: "Number of backups")
                cell.contentConfiguration = cfg
                let value = UILabel()
                // Through the catalog: the SwiftUI screen's `Text("\(retention)")`
                // already contributes the key "%lld", so this reuses it.
                value.text = String(localized: "\(self.retention)")
                value.font = .preferredFont(forTextStyle: .body)
                // Tinted while the wheel is open, as in SwiftUI.
                value.textColor = self.retentionExpanded ? .tintColor : .secondaryLabel
                cell.accessories = [.customView(configuration: .init(customView: value,
                                                                     placement: .trailing()))]

            case Self.retentionWheelID:
                cell.contentConfiguration = UIHostingConfiguration {
                    // The Binding is stored in the cell, which the screen owns: weak.
                    Picker("", selection: Binding(
                        get: { [weak self] in self?.retention ?? AutoBackupManager.defaultRetention },
                        set: { [weak self] in
                            UserDefaults.standard.set($0, forKey: AutoBackupManager.retentionKey)
                            self?.backups.pruneNow()      // the SwiftUI onChange
                            self?.applySnapshot()
                        })) {
                        ForEach(AutoBackupManager.retentionRange, id: \.self) { Text(verbatim: "\($0)").tag($0) }
                    }
                    .pickerStyle(.wheel)
                    .labelsHidden()
                }

            case Self.frequencyID:
                let current = BackupFrequency(rawValue: self.frequencyRaw) ?? .daily
                cfg.text = String(localized: "Frequency")
                cell.contentConfiguration = cfg
                cell.accessories = [MenuValueButton.accessory(
                    value: current.title,
                    options: BackupFrequency.allCases.map { ($0.title, $0.rawValue) },
                    onPick: { [weak self] raw in
                        UserDefaults.standard.set(raw, forKey: AutoBackupManager.frequencyKey)
                        self?.applySnapshot()
                    })]

            case Self.emptyHistoryID:
                cfg.text = String(localized: "No backups yet.")
                cfg.textProperties.color = .secondaryLabel
                cfg.textProperties.font = .preferredFont(forTextStyle: .callout)
                cell.contentConfiguration = cfg

            default:
                if let copy = self.keptCopyByID[id] {
                    cfg.text = RestoreWording.keptCopyRow(copy, keptOn: Self.full(copy.keptAt))
                    cfg.secondaryText = Self.size(copy.size)
                    cfg.secondaryTextProperties.color = .secondaryLabel
                    cell.contentConfiguration = cfg
                    if self.busyCopy == copy.name {
                        let spinner = UIActivityIndicatorView(style: .medium)
                        spinner.startAnimating()
                        cell.accessories = [.customView(configuration: .init(customView: spinner,
                                                                             placement: .trailing()))]
                    }
                    return
                }
                guard let entry = self.entryByID[id] else { return }
                cell.contentConfiguration = UIHostingConfiguration {
                    BackupRowVisual(date: Self.full(entry.date),
                                    size: Self.size(entry.size),
                                    isLatest: id == self.latestEntryID,
                                    onDevice: entry.onDevice,
                                    inICloud: entry.inICloud,
                                    downloaded: entry.downloaded,
                                    restoring: self.restoring?.id == entry.id)
                }
            }
        }
        configureCell = configure
        let cell = CellRegistration(handler: configure)

        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] view, _, indexPath in
            guard let self, self.sectionIDs.indices.contains(indexPath.section) else { return }
            var cfg = view.defaultContentConfiguration()
            switch self.sectionIDs[indexPath.section] {
            case .device: cfg.text = String(localized: "On this device")
            case .folder: cfg.text = String(localized: "Folder backup")
            case .history: cfg.text = String(localized: "History")
            case .keptCopies: cfg.text = RestoreWording.keptCopiesHeader
            case .refused: cfg.text = nil
            }
            view.contentConfiguration = cfg
        }

        let footer = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionFooter
        ) { [weak self] view, _, indexPath in
            guard let self, self.sectionIDs.indices.contains(indexPath.section) else { return }
            var cfg = view.defaultContentConfiguration()
            switch self.sectionIDs[indexPath.section] {
            case .device:
                cfg.text = String(localized: "finch keeps its latest backup on this device, refreshed at most once a day — a quick, offline restore point. “Back up now” always writes a fresh one. Turn on a backup folder to keep a browsable history off-device.")
            case .folder:
                cfg.text = self.icloud.designatedFolderName != nil
                    ? String(localized: "Keeps this device's newest \(self.retention) backups in the folder. Frequency is a minimum interval — at most once per that period, the next time you make a change. “Back up now” always writes.")
                    : String(localized: "Pick an iCloud Drive folder to keep a browsable history off-device and share it across your devices.")
            case .history:
                cfg.text = self.entryByID.isEmpty ? nil
                    : RestoreWording.historyFooter(liveFileUnopened: self.store.liveFileUnopened)
            case .keptCopies:
                cfg.text = RestoreWording.keptCopiesFooter
            case .refused:
                cfg.text = self.store.liveFileHold.map { RestoreWording.olderVersionHeld(newProblems: $0.newProblems) }
                    ?? RestoreWording.exportRefusedFooter
            }
            view.contentConfiguration = cfg
        }

        dataSource = UICollectionViewDiffableDataSource<SectionID, String>(collectionView: collectionView) {
            cv, indexPath, id in cv.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
        }
        dataSource.supplementaryViewProvider = { cv, kind, indexPath in
            kind == UICollectionView.elementKindSectionFooter
                ? cv.dequeueConfiguredReusableSupplementary(using: footer, for: indexPath)
                : cv.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
        }
    }

    private func configureValueRow(_ cell: UICollectionViewListCell, _ label: String, _ value: String) {
        var cfg = cell.defaultContentConfiguration()
        cfg.text = label
        cell.contentConfiguration = cfg
        let trailing = UILabel()
        trailing.text = value
        trailing.font = .preferredFont(forTextStyle: .body)
        trailing.textColor = .secondaryLabel
        cell.accessories = [.customView(configuration: .init(customView: trailing, placement: .trailing()))]
    }


    private func applySnapshot() {
        let list = entries
        entryByID = Dictionary(uniqueKeysWithValues: list.map { (Self.entryPrefix + $0.id, $0) })
        latestEntryID = list.first.map { Self.entryPrefix + $0.id }

        var snap = NSDiffableDataSourceSnapshot<SectionID, String>()

        if store.liveFileHold != nil {
            // Held after an older finch changed it (Q12 c): upgrade anyway, or keep a copy.
            snap.appendSections([.refused])
            snap.appendItems([Self.upgradeAnywayID, Self.exportRefusedID], toSection: .refused)
        } else if store.liveFileRefusal != nil {
            snap.appendSections([.refused])
            snap.appendItems([Self.exportRefusedID], toSection: .refused)
        }

        snap.appendSections([.device])
        var deviceItems = [Self.latestID, Self.backUpNowID]
        if backups.lastError != nil { deviceItems.append(Self.backupErrorID) }
        snap.appendItems(deviceItems, toSection: .device)

        snap.appendSections([.folder])
        var folderItems = [Self.folderToggleID]
        if icloud.mirrorFailing { folderItems.append(Self.mirrorFailingID) }
        if icloud.designatedFolderName != nil {
            folderItems.append(Self.folderNameID)
            folderItems.append(Self.retentionID)
            if retentionExpanded { folderItems.append(Self.retentionWheelID) }
            folderItems.append(Self.frequencyID)
        }
        snap.appendItems(folderItems, toSection: .folder)

        snap.appendSections([.history])
        snap.appendItems(list.isEmpty ? [Self.emptyHistoryID]
                                      : list.map { Self.entryPrefix + $0.id }, toSection: .history)

        let copies = store.keptCopies()
        keptCopyByID = Dictionary(uniqueKeysWithValues: copies.map { (Self.keptCopyPrefix + $0.name, $0) })
        if !copies.isEmpty {
            snap.appendSections([.keptCopies])
            snap.appendItems(copies.map { Self.keptCopyPrefix + $0.name }, toSection: .keptCopies)
        }

        // The stamp, the count, the folder name, the badges and the in-flight spinner
        // all live under fixed identifiers.
        let carried = Set(dataSource.snapshot().itemIdentifiers)
        snap.reconfigureItems(snap.itemIdentifiers.filter(carried.contains))

        sectionIDs = snap.sectionIdentifiers
        dataSource.apply(snap, animatingDifferences: false)
    }

    private func reloadHistoryFooter() {
        var snap = dataSource.snapshot()
        guard snap.sectionIdentifiers.contains(.history) else { return }
        snap.reloadSections([.history])
        dataSource.apply(snap, animatingDifferences: false)
    }

    // MARK: Folder picking

    /// SwiftUI's `.fileImporter(allowedContentTypes: [.folder])`.
    private func pickFolder() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    // MARK: Row actions

    private func entry(at indexPath: IndexPath) -> BackupEntry? {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return entryByID[id]
    }

    private func keptCopy(at indexPath: IndexPath) -> UnopenedCopies.Copy? {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return keptCopyByID[id]
    }

    /// Swipe RIGHT to restore, matching the SwiftUI leading edge.
    private func restoreSwipe(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !isBusy else { return nil }
        if let copy = keptCopy(at: indexPath) {
            let restore = SwipeAction.make(String(localized: "Restore"),
                                           systemImage: "arrow.counterclockwise",
                                           tint: .systemBlue) { [weak self] done in
                self?.confirmRestore(copy); done(false)
            }
            return UISwipeActionsConfiguration(actions: [restore])
        }
        guard let entry = entry(at: indexPath) else { return nil }
        let restore = SwipeAction.make(String(localized: "Restore"),
                                       systemImage: "arrow.counterclockwise",
                                       tint: .systemBlue) { [weak self] done in
            self?.confirmRestore(entry); done(false)
        }
        return UISwipeActionsConfiguration(actions: [restore])
    }

    private func deleteSwipe(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !isBusy else { return nil }
        if let copy = keptCopy(at: indexPath) {
            // Outer-first: Delete at the edge, Export inside it.
            let delete = SwipeAction.make(String(localized: "Delete"),
                                          systemImage: "trash",
                                          tint: .systemRed) { [weak self] done in
                self?.confirmDelete(copy); done(false)
            }
            let export = SwipeAction.make(String(localized: "Export"),
                                          systemImage: "square.and.arrow.up",
                                          tint: .systemGray) { [weak self] done in
                Task { await self?.export(copy) }; done(false)
            }
            return UISwipeActionsConfiguration(actions: [delete, export])
        }
        guard let entry = entry(at: indexPath) else { return nil }
        let delete = SwipeAction.make(String(localized: "Delete"),
                                      systemImage: "trash",
                                      tint: .systemRed) { [weak self] done in
            self?.confirmDelete(entry); done(false)
        }
        return UISwipeActionsConfiguration(actions: [delete])
    }

    // MARK: Destructive flows

    private func confirmRestore(_ entry: BackupEntry) {
        let sheet = UIAlertController(
            title: String(localized: "Restore the backup from \(Self.full(entry.date))?"),
            message: RestoreWording.confirmation(liveFileUnopened: store.liveFileUnopened),
            preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: String(localized: "Restore"), style: .destructive) { [weak self] _ in
            Task { await self?.restore(entry) }
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        sheet.popoverPresentationController?.sourceView = collectionView
        present(sheet, animated: true)
    }

    /// Order is load-bearing — see the note at the top of this file.
    @MainActor func restore(_ entry: BackupEntry) async {
        guard await gate.confirmSensitive() else { return }
        restoring = entry
        applySnapshot()
        defer { restoring = nil; applySnapshot() }

        // Read the target's bytes BEFORE snapshotting the current state: flush()
        // refreshes the on-device latest and re-prunes the folder, either of which
        // could evict this very snapshot. Reading starts the restore, so it lets go
        // of a pack held for Force import, even when the bytes can't be read (#897).
        guard let data = await store.restoreBytes(of: entry, backups: backups, icloud: icloud) else {
            presentError(String(localized: "Couldn't read that backup — it may still be downloading from iCloud."),
                         title: String(localized: "Restore failed"))
            return
        }
        await load(data)
    }

    /// The tail every restore shares, once the target's bytes are in hand: stage and
    /// judge it, ask when it would lose changes the backup doesn't have (contract design
    /// §7.5), and only then back up the current state and swap.
    @MainActor private func load(_ data: Data, sparingKeptCopy: String? = nil) async {
        do {
            let staged = try await store.stageImport(from: data, sparingKeptCopy: sparingKeptCopy)
            if case .warn(let count) = staged.verdict, !(await confirmOverwrite(count: count)) {
                store.discardImport(staged)
                return
            }
            await backups.flush()   // reversible: the current state becomes the new Latest
            try store.commitImport(staged)
            Haptics.success()
        } catch PackError.auditFailed(let problems) {
            presentError(String(localized: "\(problems.count) integrity problem(s). Use Settings › About › Force import to override (iOS only)."),
                         title: String(localized: "Backup failed its integrity check"))
        } catch {
            presentError(RestoreWording.failure(error), title: String(localized: "Restore failed"))
            Haptics.warning()
        }
    }

    /// The overwrite warning: true when the user chooses to replace the ledger anyway.
    @MainActor private func confirmOverwrite(count: Int64?) async -> Bool {
        await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            let alert = UIAlertController(title: RestoreWording.overwriteTitle,
                                          message: RestoreWording.overwriteMessage(count: count),
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in done.resume(returning: false) })
            alert.addAction(UIAlertAction(title: RestoreWording.overwriteConfirm, style: .destructive) { _ in done.resume(returning: true) })
            present(alert, animated: true)
        }
    }

    // MARK: Kept copies

    private func confirmRestore(_ copy: UnopenedCopies.Copy) {
        let sheet = UIAlertController(
            title: RestoreWording.keptCopyRestoreTitle(keptOn: Self.full(copy.keptAt)),
            message: RestoreWording.confirmation(liveFileUnopened: store.liveFileUnopened),
            preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: String(localized: "Restore"), style: .destructive) { [weak self] _ in
            Task { await self?.restore(copy) }
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        sheet.popoverPresentationController?.sourceView = collectionView
        present(sheet, animated: true)
    }

    /// The normal restore, the copy packed first: when this version still can't open
    /// it, the restore fails saying to update finch (`RestoreWording.failure`).
    @MainActor func restore(_ copy: UnopenedCopies.Copy) async {
        guard await gate.confirmSensitive() else { return }
        busyCopy = copy.name
        applySnapshot()
        defer { busyCopy = nil; applySnapshot() }
        let data: Data
        do {
            data = try await store.keptCopyRestoreBytes(copy)
        } catch {
            presentError(RestoreWording.failure(error), title: String(localized: "Restore failed"))
            return
        }
        await load(data, sparingKeptCopy: copy.name)
    }

    /// Gated like the Export button: the pack holds the whole ledger.
    @MainActor private func export(_ copy: UnopenedCopies.Copy) async {
        guard await gate.confirmSensitive() else { return }
        busyCopy = copy.name
        applySnapshot()
        defer { busyCopy = nil; applySnapshot() }
        do {
            let url = try await store.exportKeptCopy(copy)
            let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            share.popoverPresentationController?.sourceView = collectionView
            present(share, animated: true)
        } catch {
            presentError(error.localizedDescription, title: String(localized: "Export failed"))
        }
    }

    // MARK: Upgrade anyway (contract design §2.6.2 step 5)

    /// Keep a copy of the held ledger, then upgrade and open it. The ledger opens with its
    /// one-time notice; a copy that can't be made leaves it held, and says why.
    @MainActor private func upgradeAnyway() async {
        guard !isBusy else { return }
        upgrading = true
        applySnapshot()
        defer { upgrading = false; applySnapshot() }
        do {
            try await store.upgradeAnyway()
        } catch {
            presentError(error.localizedDescription, title: String(localized: "Data problem"))
        }
    }

    // MARK: Export a copy (#892)

    /// The refused ledger as it is, gated like the Export button: the pack holds the
    /// whole ledger.
    @MainActor private func exportRefused() async {
        guard !isBusy, await gate.confirmSensitive() else { return }
        exportingRefused = true
        applySnapshot()
        defer { exportingRefused = false; applySnapshot() }
        do {
            let url = try await store.exportRefusedLedger()
            let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            share.popoverPresentationController?.sourceView = collectionView
            present(share, animated: true)
        } catch {
            presentError(error.localizedDescription, title: String(localized: "Export failed"))
        }
    }

    private func confirmDelete(_ copy: UnopenedCopies.Copy) {
        let alert = UIAlertController(
            title: RestoreWording.keptCopyDeleteTitle,
            message: RestoreWording.keptCopyDeleteMessage(keptOn: Self.full(copy.keptAt)),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Delete"), style: .destructive) { [weak self] _ in
            // Already gone (it isn't a kept copy any more) is what Delete wanted.
            try? self?.store.deleteKeptCopy(copy)
            self?.applySnapshot()
        })
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        present(alert, animated: true)
    }

    private func confirmDelete(_ entry: BackupEntry) {
        let alert = UIAlertController(
            title: String(localized: "Delete this backup?"),
            message: String(localized: "The backup from \(Self.full(entry.date)) will be removed everywhere it’s saved. This can’t be undone."),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Delete"), style: .destructive) { [weak self] _ in
            guard let self else { return }
            // Remove it from EVERY store it lives in. A manual delete is explicit
            // intent; only automatic pruning is device-scoped.
            if entry.onDevice { self.backups.deleteLocal(name: entry.name) }
            if entry.inICloud { self.icloud.delete(name: entry.name) }
            self.applySnapshot()
        })
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        present(alert, animated: true)
    }

    private func presentError(_ message: String, title: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .cancel))
        present(alert, animated: true)
    }

    // MARK: Formatting — the SwiftUI screen's private statics

    private static func full(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(AppDate.h24Locale))
    }
    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

extension BackupsVC: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        icloud.setFolder(url)
        applySnapshot()
    }

    /// Cancelling leaves the toggle showing ON until the snapshot puts it back.
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        applySnapshot()
    }
}

extension BackupsVC: UICollectionViewDelegate {
    func collectionView(_ cv: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return false }
        // Backup rows are INERT — restore and delete are swipe/long-press only, so a
        // stray tap can never start a destructive flow.
        if id == Self.backUpNowID { return !store.ledgers.isEmpty }
        if id == Self.exportRefusedID || id == Self.upgradeAnywayID { return !isBusy }
        // The folder row is NOT here: its switch is flipped by the switch only, as in
        // Settings.app (see `ToggleAccessory`).
        return id == Self.folderNameID || id == Self.retentionID
    }

    func collectionView(_ cv: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        cv.deselectItem(at: indexPath, animated: true)
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return }
        switch id {
        case Self.backUpNowID:
            Task { await backups.flush() }
        case Self.exportRefusedID:
            Task { await exportRefused() }
        case Self.upgradeAnywayID:
            Task { await upgradeAnyway() }
        case Self.folderNameID:
            pickFolder()
        case Self.retentionID:
            retentionExpanded.toggle()
            applySnapshot()
        default:
            break
        }
    }

    func collectionView(_ cv: UICollectionView,
                        contextMenuConfigurationForItemAt indexPath: IndexPath,
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard !isBusy else { return nil }
        if let copy = keptCopy(at: indexPath) {
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                UIMenu(children: [
                    UIAction(title: String(localized: "Restore"),
                             image: UIImage(systemName: "arrow.counterclockwise")) { _ in
                        self?.confirmRestore(copy)
                    },
                    UIAction(title: String(localized: "Export"),
                             image: UIImage(systemName: "square.and.arrow.up")) { _ in
                        Task { await self?.export(copy) }
                    },
                    UIAction(title: String(localized: "Delete"),
                             image: UIImage(systemName: "trash"),
                             attributes: .destructive) { _ in
                        self?.confirmDelete(copy)
                    },
                ])
            }
        }
        guard let entry = entry(at: indexPath) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            var items: [UIMenuElement] = [
                UIAction(title: String(localized: "Restore"),
                         image: UIImage(systemName: "arrow.counterclockwise")) { _ in
                    self?.confirmRestore(entry)
                },
            ]
            // iCloud-only snapshots already live in Files › iCloud Drive › finch, so
            // in-app Share only needs to cover on-device packs.
            if entry.onDevice {
                items.append(UIAction(title: String(localized: "Share"),
                                      image: UIImage(systemName: "square.and.arrow.up")) { _ in
                    self?.share(entry)
                })
            }
            items.append(UIAction(title: String(localized: "Delete"),
                                  image: UIImage(systemName: "trash"),
                                  attributes: .destructive) { _ in
                self?.confirmDelete(entry)
            })
            return UIMenu(children: items)
        }
    }

    /// SwiftUI's `ShareLink`.
    private func share(_ entry: BackupEntry) {
        let share = UIActivityViewController(activityItems: [backups.url(forName: entry.name)],
                                             applicationActivities: nil)
        share.popoverPresentationController?.sourceView = collectionView
        present(share, animated: true)
    }
}

/// The history row: date over size, a "Latest" pill, the location badges, and an
/// in-flight spinner. Hosted because the pill and badge cluster are pure layout.
private struct BackupRowVisual: View {
    let date: String
    let size: String
    let isLatest: Bool
    let onDevice: Bool
    let inICloud: Bool
    let downloaded: Bool
    let restoring: Bool

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: date).foregroundStyle(.primary)
                Text(verbatim: size).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if isLatest {
                Text("Latest").font(.caption2).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.secondary.opacity(0.15), in: Capsule())
            }
            // 📱 on device · folder / download arrow for the folder copy.
            HStack(spacing: 4) {
                if onDevice { Image(systemName: "iphone").foregroundStyle(.secondary) }
                if inICloud {
                    Image(systemName: downloaded ? "folder" : "icloud.and.arrow.down")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
            .accessibilityLabel(onDevice && inICloud ? "On device and in backup folder"
                                : onDevice ? "On device" : "In backup folder")
            if restoring { ProgressView() }
        }
    }
}
#endif
