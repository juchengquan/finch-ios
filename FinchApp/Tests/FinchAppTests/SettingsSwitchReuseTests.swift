import XCTest
import UIKit
@testable import FinchApp

/// A settings row without a switch never shows one left over from a switch row (#924).
///
/// Each of these screens configures every row through ONE cell registration, so a
/// list cell that last showed the screen's switch row can be handed to any other
/// row: when the cell scrolls off and back, or when a row is inserted. The
/// registration keeps a carried-over switch on purpose (rebuilding it loses iOS 26's
/// glass and swallows taps, see `ToggleAccessory`), so a row that never assigns
/// `cell.accessories` itself, such as "Back up now", a hosted picker or the
/// notifications-denied nudge, used to keep that switch. It still flipped the
/// setting of the row it came from.
///
/// Every case replays the reuse through the screen's real configure path
/// (`configureCell`, the registration's own handler) on a list cell hosted in a
/// window, so the accessory views really are in the view tree, in the style of
/// `CellAccessoryReuseTests`.
@MainActor
final class SettingsSwitchReuseTests: XCTestCase {

    private typealias Configure = (UICollectionViewListCell, IndexPath, String) -> Void

    private var window: UIWindow!
    private var screens: [UIViewController] = []

    override func setUp() {
        super.setUp()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.makeKeyAndVisible()
    }

    override func tearDown() {
        window?.isHidden = true
        window = nil
        screens = []
        super.tearDown()
    }

    // MARK: - The screens

    func test_backups_noRowKeepsTheFolderSwitch() throws {
        let vc = BackupsVC()
        let configure = try handler(of: vc, vc.configureCell)
        // The history rows the screen lists right now: "No backups yet." or real backups.
        let history = vc.dataSource.snapshot().itemIdentifiers(inSection: .history)
        assertNoSwitchCarriesOver(configure, from: BackupsVC.folderToggleID, to: [
            BackupsVC.upgradeAnywayID, BackupsVC.exportRefusedID,
            BackupsVC.latestID, BackupsVC.backUpNowID, BackupsVC.backupErrorID,
            BackupsVC.mirrorFailingID, BackupsVC.folderNameID, BackupsVC.retentionID,
            BackupsVC.retentionWheelID, BackupsVC.frequencyID, BackupsVC.emptyHistoryID,
        ] + history)
        assertSwitchRowKeepsItsSwitch(configure, BackupsVC.folderToggleID)
    }

    func test_notifications_noRowKeepsAKindSwitch() throws {
        let vc = NotificationsSettingsVC()
        let configure = try handler(of: vc, vc.configureCell)
        let kinds = NotificationKind.allCases.map(\.rawValue)
        assertNoSwitchCarriesOver(configure, from: try XCTUnwrap(kinds.first), to: [
            NotificationsSettingsVC.deniedID, NotificationsSettingsVC.quietStartID,
            NotificationsSettingsVC.quietEndID, NotificationsSettingsVC.deliveryHourID,
        ])
        kinds.forEach { assertSwitchRowKeepsItsSwitch(configure, $0) }
    }

    func test_powerTools_noRowKeepsTheSyncSwitch() throws {
        let vc = PowerToolsVC(cloudSync: CloudKitSyncCoordinator(isOffered: true))
        let configure = try handler(of: vc, vc.configureCell)
        assertNoSwitchCarriesOver(configure, from: PowerToolsVC.toggleID, to: [
            PowerToolsVC.rulesID, PowerToolsVC.progressID, PowerToolsVC.statusID,
            PowerToolsVC.pendingID, PowerToolsVC.lastSyncID, PowerToolsVC.errorID,
            PowerToolsVC.resyncID,
        ])
        assertSwitchRowKeepsItsSwitch(configure, PowerToolsVC.toggleID)
    }

    func test_appearance_noRowKeepsASwitch() throws {
        let vc = AppearanceSettingsVC()
        let configure = try handler(of: vc, vc.configureCell)
        assertNoSwitchCarriesOver(configure, from: AppearanceSettingsVC.groupByMonthID, to: [
            AppearanceSettingsVC.appearancePickerID, AppearanceSettingsVC.sliderID,
            AppearanceSettingsVC.sampleID, AppearanceSettingsVC.languageID,
            AppearanceSettingsVC.reconcileID, AppearanceSettingsVC.fabPositionID,
        ])
        // Every switch row, named here rather than read from the screen, so a row
        // missing from `switchRowIDs` fails.
        [AppearanceSettingsVC.groupByMonthID, AppearanceSettingsVC.relativeDatesID,
         AppearanceSettingsVC.hapticsID, AppearanceSettingsVC.adjustID, AppearanceSettingsVC.fabID]
            .forEach { assertSwitchRowKeepsItsSwitch(configure, $0) }
    }

    func test_security_noRowKeepsTheFaceIDSwitch() throws {
        let vc = SecuritySettingsVC()
        let configure = try handler(of: vc, vc.configureCell)
        assertNoSwitchCarriesOver(configure, from: SecuritySettingsVC.sensitiveID, to: [
            SecuritySettingsVC.policyID, SecuritySettingsVC.timeoutID,
        ])
        assertSwitchRowKeepsItsSwitch(configure, SecuritySettingsVC.sensitiveID)
    }

    // MARK: - Helpers

    /// The screen's registration handler, once its view has loaded.
    private func handler(of vc: UIViewController,
                         _ configure: @autoclosure () -> Configure?) throws -> Configure {
        screens.append(vc)   // the handler holds the screen weakly
        vc.loadViewIfNeeded()
        return try XCTUnwrap(configure(), "\(type(of: vc)) has no cell handler")
    }

    /// A list cell on screen, so its accessory views are really in the hierarchy.
    private func cellOnScreen() -> UICollectionViewListCell {
        let cell = UICollectionViewListCell(frame: CGRect(x: 16, y: 100, width: 370, height: 52))
        window.addSubview(cell)
        addTeardownBlock { cell.removeFromSuperview() }
        return cell
    }

    private func switches(on cell: UICollectionViewListCell) -> [UISwitch] {
        cell.accessories.compactMap {
            if case .customView(let view) = $0.accessoryType { return view as? UISwitch }
            return nil
        }
    }

    /// Show the switch row on a cell, hand the same cell to each other row, then back.
    private func assertNoSwitchCarriesOver(_ configure: Configure, from switchRow: String,
                                           to rows: [String],
                                           file: StaticString = #filePath, line: UInt = #line) {
        let at = IndexPath(item: 0, section: 0)
        for row in rows {
            let cell = cellOnScreen()
            configure(cell, at, switchRow)
            cell.layoutIfNeeded()
            XCTAssertEqual(switches(on: cell).count, 1, "the switch row \(switchRow) shows no switch",
                           file: file, line: line)

            configure(cell, at, row)
            cell.layoutIfNeeded()
            XCTAssertEqual(switches(on: cell), [], "\(row) kept the switch of \(switchRow)",
                           file: file, line: line)

            // And back: the switch row gets its switch again.
            configure(cell, at, switchRow)
            cell.layoutIfNeeded()
            XCTAssertEqual(switches(on: cell).count, 1, "\(switchRow) lost its switch after \(row)",
                           file: file, line: line)
        }
    }

    /// The reuse the screens keep a switch for: a switch row reconfigured on its own
    /// cell keeps the very same switch (a replaced one loses its glass and swallows
    /// taps).
    private func assertSwitchRowKeepsItsSwitch(_ configure: Configure, _ switchRow: String,
                                               file: StaticString = #filePath, line: UInt = #line) {
        let at = IndexPath(item: 0, section: 0)
        let cell = cellOnScreen()
        configure(cell, at, switchRow)
        cell.layoutIfNeeded()
        let first = switches(on: cell)
        configure(cell, at, switchRow)
        cell.layoutIfNeeded()
        XCTAssertEqual(first.count, 1, file: file, line: line)
        XCTAssertEqual(switches(on: cell).map(ObjectIdentifier.init), first.map(ObjectIdentifier.init),
                       "reconfiguring \(switchRow) replaced its switch", file: file, line: line)
    }
}
