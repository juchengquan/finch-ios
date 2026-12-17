#if os(iOS)
import UIKit
import SwiftUI
import Combine
import FinchCore

/// Phase 2, screen 16: `SettingsNotificationsView` converted to UIKit.
///
/// One section: a per-kind toggle for each `NotificationKind`, preceded by a nudge
/// block that appears only when the system permission has been DENIED.
///
/// `kind.title` is already `String(localized:)` on the enum — deliberately, because
/// passing a plain String to `Toggle(_:isOn:)` selects SwiftUI's StringProtocol
/// overload, which does no lookup and rendered these toggles in English in every
/// language. Nothing to fix here; just do not "simplify" it back to a literal.
final class NotificationsSettingsVC: UIViewController {

    private let notifications = NotificationService.shared
    private var cancellables = Set<AnyCancellable>()

    private enum SectionID: Hashable { case kinds, timing }
    static let deniedID = "__denied__"

    private var collectionView: UICollectionView!
    static let quietStartID = "__quiet_start__"
    static let quietEndID = "__quiet_end__"
    static let deliveryHourID = "__delivery_hour__"

    private var dataSource: UICollectionViewDiffableDataSource<SectionID, String>!
    typealias CellRegistration = UICollectionView.CellRegistration<UICollectionViewListCell, String>
    /// The cell registration's handler, kept so a test can hand it a cell that last
    /// showed another row, the way the list reuses cells (`SettingsSwitchReuseTests`).
    private(set) var configureCell: CellRegistration.Handler?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Notifications")
        navigationItem.largeTitleDisplayMode = .always
        configureCollectionView()
        configureDataSource()
        applySnapshot()

        // `authorizationDenied` decides whether the nudge block exists at all, and it
        // can flip while the screen is open (the user leaves for iOS Settings and
        // comes back).
        notifications.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applySnapshot() }
            .store(in: &cancellables)
    }

    // MARK: Collection view

    private func configureCollectionView() {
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
    }

    private func configureDataSource() {
        // `[weak self]`: the registration is held by the data source, which this
        // screen holds, and the hour picker's action lives in the cell. A strong
        // capture kept every closed copy alive (`ScreenLeakTests`).
        let configure: CellRegistration.Handler = { [weak self] cell, _, id in
            guard let self else { return }
            // Clear what the cell carries over from its last row, keeping the switch
            // only for a kind row: removing it from the hierarchy is what destroyed the
            // glass and swallowed taps, and leaving it on any other row shows a switch
            // that row doesn't have (#924). See ToggleAccessory.
            ToggleAccessory.resetAccessories(of: cell, keepingSwitch: NotificationKind(rawValue: id) != nil)

            if id == Self.deniedID {
                // Hosted verbatim: it is a leaf, and the `Link` opens iOS Settings
                // without any UIKit plumbing. The cell is not selectable, so the link
                // keeps its own touches.
                cell.contentConfiguration = UIHostingConfiguration {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Notifications are turned off", systemImage: "bell.slash")
                            .foregroundStyle(.orange)
                        Text("Enable them in iOS Settings to receive budget and scheduled alerts.")
                            .font(.caption).foregroundStyle(.secondary)
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            Link("Open Settings", destination: url)
                        }
                    }
                }
                return
            }

            if id == Self.quietStartID || id == Self.quietEndID || id == Self.deliveryHourID {
                var cfg = cell.defaultContentConfiguration()
                let quiet = NotificationPrefs.quietHours
                let hour: Int
                switch id {
                case Self.quietStartID:
                    cfg.text = String(localized: "Quiet from"); hour = quiet.startHour
                case Self.quietEndID:
                    cfg.text = String(localized: "Quiet until"); hour = quiet.endHour
                default:
                    cfg.text = String(localized: "Delivery time"); hour = NotificationPrefs.deliveryHour
                }
                cell.contentConfiguration = cfg
                cell.accessories = [self.hourAccessory(hour: hour) { [weak self] picked in
                    switch id {
                    case Self.quietStartID:
                        NotificationPrefs.quietHours = QuietHours(startHour: picked, endHour: quiet.endHour)
                    case Self.quietEndID:
                        NotificationPrefs.quietHours = QuietHours(startHour: quiet.startHour, endHour: picked)
                    default:
                        NotificationPrefs.deliveryHour = picked
                    }
                    self?.applySnapshot()
                    // The preference alone changes nothing already scheduled — only a
                    // refresh re-triggers what is pending, same as the toggles above.
                    Task { await NotificationService.shared.refresh() }
                }]
                return
            }

            guard let kind = NotificationKind(rawValue: id) else { return }
            var cfg = cell.defaultContentConfiguration()
            cfg.text = kind.title      // already localized on the enum
            cell.contentConfiguration = cfg

            ToggleAccessory.install(on: cell, isOn: NotificationPrefs.isOn(kind)) { on in
                NotificationPrefs.set(kind, on: on)
                // Rescheduling is what actually adds or removes the pending
                // notifications; the preference alone changes nothing.
                Task { await NotificationService.shared.refresh() }
            }
        }
        configureCell = configure
        let cell = CellRegistration(handler: configure)

        dataSource = UICollectionViewDiffableDataSource<SectionID, String>(collectionView: collectionView) {
            cv, indexPath, id in cv.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
        }
    }

    /// A real time picker, not a 24-item pull-down.
    ///
    /// The first version listed the hours in a `UIMenu`, which is the wrong control for a
    /// time: a long list to scroll for something a wheel picks in one gesture, and it
    /// reads as a set of options rather than a clock.
    ///
    /// **Minutes snap back to :00.** `UIDatePicker.minuteInterval` accepts no value above
    /// 30, so the minute wheel cannot be hidden or made a no-op. Rather than accept a
    /// minute the app then ignores — a control that lies about what it does — the value
    /// is written back on the hour, so the wheel visibly returns to zero.
    private func hourAccessory(hour: Int, onPick: @escaping (Int) -> Void) -> UICellAccessory {
        let picker = UIDatePicker()
        picker.datePickerMode = .time
        picker.preferredDatePickerStyle = .compact
        picker.date = Self.date(forHour: hour)
        picker.addAction(UIAction { [weak picker] _ in
            guard let picker else { return }
            let h = Calendar.current.component(.hour, from: picker.date)
            picker.date = Self.date(forHour: h)   // snap the minutes back, visibly
            onPick(h)
        }, for: .valueChanged)
        return .customView(configuration: .init(customView: picker, placement: .trailing()))
    }

    /// Shared with the SwiftUI screen — two builders is how the two drift.
    static func date(forHour hour: Int) -> Date { NotificationsSettingsHour.date(forHour: hour) }

    /// Shared with the SwiftUI screen — two formatters is how the two drift apart.
    static func hourLabel(_ hour: Int) -> String { NotificationsSettingsHour.label(hour) }

    private func applySnapshot() {
        var snap = NSDiffableDataSourceSnapshot<SectionID, String>()
        snap.appendSections([.kinds])
        var items: [String] = []
        if notifications.authorizationDenied { items.append(Self.deniedID) }
        items += NotificationKind.allCases.map(\.rawValue)
        snap.appendItems(items, toSection: .kinds)

        snap.appendSections([.timing])
        snap.appendItems([Self.quietStartID, Self.quietEndID, Self.deliveryHourID], toSection: .timing)

        // Each toggle reads its preference under a fixed identifier.
        let carried = Set(dataSource.snapshot().itemIdentifiers)
        snap.reconfigureItems(snap.itemIdentifiers.filter(carried.contains))

        dataSource.apply(snap, animatingDifferences: false)
    }
}

extension NotificationsSettingsVC: UICollectionViewDelegate {
    /// A tap anywhere on a kind row flips its switch, matching SwiftUI's `Toggle`.
    /// The denied-permission nudge is not selectable — its `Link` owns its touches.
    /// NOTHING here is row-selectable. Switch rows are flipped by their SWITCH only —
    /// Settings.app behaviour, see `ToggleAccessory` — and the other controls own their
    /// own touches. This must stay rather than be deleted: list rows are selectable by
    /// default, and returning false is also what suppresses the grey selection flash.
    func collectionView(_ cv: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        false
    }
}
#endif
