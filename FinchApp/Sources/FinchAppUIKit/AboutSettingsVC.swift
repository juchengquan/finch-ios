#if os(iOS)
import UIKit
import SwiftUI
import Combine
import FinchCore

/// Phase 2, screens 19–20: `SettingsAboutView` and `AuditDetailView` converted.
///
/// Versions, the database summary (including a row-count list that grows with the
/// schema), the audit state, and the force-import escape hatch.
///
/// The audit detail is converted alongside it — fifteen lines in SwiftUI — so the
/// About chain stays native rather than pushing a hosted screen for a list of
/// three-line problem records.
///
/// FORCE IMPORT IS THE DANGEROUS ONE. It is a deliberate iOS-only divergence (D7):
/// the web has no audit-skip path. It replaces the live database with a pack the
/// audit REJECTED, and cannot be undone. The order here matches SwiftUI exactly —
/// confirm, then `gate.confirmSensitive()`, then the write — because the biometric
/// prompt is the last line of defence and must not be skipped when the confirmation
/// alert is dismissed some other way.
final class AboutSettingsVC: UIViewController {

    private let store: FinchStore
    private let gate = BiometricGate.shared
    private var cancellables = Set<AnyCancellable>()

    init(store: FinchStore = .shared) { self.store = store; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    enum SectionID: Hashable { case versions, database, audit, forceImport }

    private static let appVersionID = "__app_version__"
    private static let packVersionID = "__pack_version__"
    private static let gitHashID = "__git_hash__"
    private static let filenameID = "__filename__"
    private static let sizeID = "__size__"
    private static let schemaID = "__schema__"
    private static let lastImportID = "__last_import__"
    /// The newest ledger version this build reads (#892).
    static let readsUpToID = "__reads_up_to__"
    static var readsUpToValue: String { Schema.version }
    private static let auditID = "__audit__"
    static let forceImportID = "__force_import__"
    /// Row counts are data-driven, so their identifiers are too.
    private static let rowCountPrefix = "__rows__"

    private var collectionView: UICollectionView!
    private(set) var dataSource: UICollectionViewDiffableDataSource<SectionID, String>!
    private var sectionIDs: [SectionID] = []
    private var rowCounts: [String: Int] = [:]

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "About")
        navigationItem.largeTitleDisplayMode = .always
        configureCollectionView()
        configureDataSource()
        applySnapshot()

        // dbInfo and auditProblems are both rewritten by a reprojection or an import,
        // and an import holds or lets go of the pack Force import offers.
        store.objectWillChange
            .coalescedOnMain()   // one rebuild per write, after it lands
            .sink { [weak self] in self?.applySnapshot() }
            .store(in: &cancellables)
    }

    private func configureCollectionView() {
        let layout = UICollectionViewCompositionalLayout { [weak self] index, env in
            var config = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
            let kind: SectionID? = self?.sectionIDs.indices.contains(index) == true
                ? self?.sectionIDs[index] : nil
            // Only Database and Audit carry headers, as in SwiftUI.
            config.headerMode = (kind == .database || kind == .audit) ? .supplementary : .none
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
        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, String> { [weak self] cell, _, id in
            guard let self else { return }
            cell.accessories = []
            let info = self.store.dbInfo

            switch id {
            case Self.appVersionID:
                self.configureValueRow(cell, String(localized: "App version"), FinchCore.version)
            case Self.packVersionID:
                self.configureValueRow(cell, String(localized: "Pack format"), FinchCore.packFormatVersion)
            case Self.gitHashID:
                // DEBUG-only developer diagnostic, so the label is deliberately not
                // localized — a zh-Hans reader never sees this row, and a localized
                // key here would force a catalog regeneration for nobody's benefit.
                self.configureValueRow(cell, "Hash", BuildInfo.gitHash ?? "—")  // i18n-ignore
            case Self.filenameID:
                self.configureValueRow(cell, String(localized: "Filename"), info.filename)
            case Self.sizeID:
                self.configureValueRow(cell, String(localized: "Size"), info.formattedSize)
            case Self.schemaID:
                self.configureValueRow(cell, String(localized: "Schema version"), info.schemaVersion)
            case Self.lastImportID:
                self.configureValueRow(cell, String(localized: "Last imported"), info.lastImportedAtDisplay)
            case Self.readsUpToID:
                self.configureValueRow(cell, RestoreWording.readsUpToLabel, Self.readsUpToValue)

            case Self.auditID:
                var cfg = cell.defaultContentConfiguration()
                let problems = self.store.auditProblems.count
                if problems == 0 {
                    cfg.text = String(localized: "Clean")
                    cfg.image = UIImage(systemName: "checkmark.seal")
                    cell.contentConfiguration = cfg
                } else {
                    cfg.text = String(localized: "\(problems) problems")
                    cfg.image = UIImage(systemName: "exclamationmark.triangle")
                    cell.contentConfiguration = cfg
                    cell.accessories = [.disclosureIndicator()]
                }

            case Self.forceImportID:
                var cfg = cell.defaultContentConfiguration()
                cfg.text = String(localized: "Force import (skip audit — iOS only)")
                cfg.textProperties.color = .systemRed
                cell.contentConfiguration = cfg

            default:
                guard id.hasPrefix(Self.rowCountPrefix) else { return }
                let name = String(id.dropFirst(Self.rowCountPrefix.count))
                self.configureValueRow(cell, name, "\(self.rowCounts[name] ?? 0)")
            }
        }

        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] view, _, indexPath in
            guard let self, self.sectionIDs.indices.contains(indexPath.section) else { return }
            var cfg = view.defaultContentConfiguration()
            switch self.sectionIDs[indexPath.section] {
            case .database: cfg.text = String(localized: "Database")
            case .audit: cfg.text = String(localized: "Audit")
            default: cfg.text = nil
            }
            view.contentConfiguration = cfg
        }

        dataSource = UICollectionViewDiffableDataSource<SectionID, String>(collectionView: collectionView) {
            cv, indexPath, id in cv.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
        }
        dataSource.supplementaryViewProvider = { cv, _, indexPath in
            cv.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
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
        trailing.textAlignment = .right
        cell.accessories = [.customView(configuration: .init(customView: trailing, placement: .trailing()))]
    }

    private func applySnapshot() {
        let ordered = store.dbInfo.rowCountsOrdered
        rowCounts = Dictionary(uniqueKeysWithValues: ordered)

        var snap = NSDiffableDataSourceSnapshot<SectionID, String>()
        snap.appendSections([.versions])
        var versions = [Self.appVersionID, Self.packVersionID]
        // Which commit this build came from — Debug builds only, and only when the
        // build phase actually stamped it. See `BuildInfo`.
        #if DEBUG
        if BuildInfo.gitHash != nil { versions.append(Self.gitHashID) }
        #endif
        snap.appendItems(versions, toSection: .versions)

        snap.appendSections([.database])
        snap.appendItems([Self.filenameID, Self.sizeID, Self.schemaID, Self.readsUpToID, Self.lastImportID]
                         + ordered.map { Self.rowCountPrefix + $0.0 }, toSection: .database)

        snap.appendSections([.audit])
        snap.appendItems([Self.auditID], toSection: .audit)

        // Only while the most recent import's rejected pack is held (#897).
        if store.pendingRejected != nil {
            snap.appendSections([.forceImport])
            snap.appendItems([Self.forceImportID], toSection: .forceImport)
        }

        // Size, row counts and the audit state all change under fixed identifiers.
        let carried = Set(dataSource.snapshot().itemIdentifiers)
        snap.reconfigureItems(snap.itemIdentifiers.filter(carried.contains))

        sectionIDs = snap.sectionIdentifiers
        dataSource.apply(snap, animatingDifferences: false)
    }

    // MARK: Force import

    /// Confirm FIRST, then the biometric gate, then the write — the SwiftUI order.
    /// The gate is what stops a passer-by replacing the database, so it must sit
    /// between the confirmation and the destructive call, never after it.
    private func confirmForceImport() {
        let alert = UIAlertController(
            title: String(localized: "Force import?"),
            message: String(localized: "This replaces your live database with the audit-rejected pack and cannot be undone."),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Replace data"), style: .destructive) { [weak self] _ in
            Task { @MainActor in await self?.forceImportConfirmed() }
        })
        present(alert, animated: true)
    }

    /// After the confirmation. A restore or import started while it was open lets the
    /// held pack go (#897): say so, before Face ID and the backup, which would guard
    /// nothing.
    func forceImportConfirmed() async {
        guard store.pendingRejected != nil else {
            return presentImportError(RestoreWording.failure(FinchStore.NothingToForce()))
        }
        guard await gate.confirmSensitive() else { return }
        await AutoBackupManager.shared.flush()   // the data being replaced, kept as Latest
        do { try store.forceImportCurrentPack() }
        catch { presentImportError(RestoreWording.failure(error)) }
    }

    private func presentImportError(_ message: String) {
        let alert = UIAlertController(title: String(localized: "Import failed"),
                                      message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .cancel))
        present(alert, animated: true)
    }
}

extension AboutSettingsVC: UICollectionViewDelegate {
    func collectionView(_ cv: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return false }
        if id == Self.forceImportID { return true }
        // The audit row only navigates when there is something to show.
        if id == Self.auditID { return !store.auditProblems.isEmpty }
        return false
    }

    func collectionView(_ cv: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        cv.deselectItem(at: indexPath, animated: true)
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return }
        if id == Self.forceImportID { confirmForceImport(); return }
        if id == Self.auditID, !store.auditProblems.isEmpty {
            navigationController?.pushViewController(
                AuditProblemsVC(problems: store.auditProblems), animated: true)
        }
    }
}

/// `AuditDetailView` converted — a read-only list of problem records.
final class AuditProblemsVC: UIViewController {

    private let problems: [Audit.AuditProblem]
    private enum SectionID: Hashable { case problems }

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<SectionID, Int>!

    init(problems: [Audit.AuditProblem]) {
        self.problems = problems
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Audit problems")
        navigationItem.largeTitleDisplayMode = .always

        var config = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        config.headerMode = .none
        collectionView = UICollectionView(
            frame: .zero,
            collectionViewLayout: UICollectionViewCompositionalLayout.list(using: config))
        collectionView.delegate = self
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        // Indices as identifiers: two problems can be genuinely identical (same code,
        // no entry id, same detail), and duplicate item identifiers are fatal.
        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, Int> { [weak self] cell, _, index in
            guard let self, self.problems.indices.contains(index) else { return }
            let problem = self.problems[index]
            cell.contentConfiguration = UIHostingConfiguration {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: RestoreWording.auditProblemTitle(problem.code)).font(.headline)
                    if let entryId = problem.entryId {
                        Text("entry: \(entryId)").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(verbatim: problem.detail).font(.callout)
                }
            }
        }
        dataSource = UICollectionViewDiffableDataSource<SectionID, Int>(collectionView: collectionView) {
            cv, indexPath, index in cv.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: index)
        }
        var snap = NSDiffableDataSourceSnapshot<SectionID, Int>()
        snap.appendSections([.problems])
        snap.appendItems(Array(problems.indices), toSection: .problems)
        dataSource.apply(snap, animatingDifferences: false)
    }
}

extension AuditProblemsVC: UICollectionViewDelegate {
    func collectionView(_ cv: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool { false }
}
#endif
