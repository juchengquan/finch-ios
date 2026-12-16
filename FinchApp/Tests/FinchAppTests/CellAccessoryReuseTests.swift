import XCTest
import UIKit
@testable import FinchApp

/// A reused list cell gets every accessory its new row asks for (#917).
///
/// The Currencies screen clears a reused cell's accessories when the new row wants
/// a different set, then installs a trailing label and a switch. The installers used
/// to look for an existing view with `viewWithTag`, which also finds the view that
/// was just cleared: it stays in the cell until the next layout pass. So a currency
/// row reusing the "Last updated" cell kept only its switch, and its rate never
/// showed; reusing the auto-update cell, it kept only its label. A UI test tapping
/// that row landed on the lone switch and turned the currency off instead of
/// opening its history.
@MainActor
final class CellAccessoryReuseTests: XCTestCase {

    private var window: UIWindow!

    override func tearDown() {
        window?.isHidden = true
        window = nil
        super.tearDown()
    }

    /// A list cell on screen, so its accessory views are really in the hierarchy.
    private func cellOnScreen() -> UICollectionViewListCell {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let cell = UICollectionViewListCell(frame: CGRect(x: 16, y: 100, width: 370, height: 52))
        window.addSubview(cell)
        window.makeKeyAndVisible()
        return cell
    }

    /// What `CurrenciesVC` does for a currency row: clear the carried-over
    /// accessories when they are not this row's pair, then install both.
    private func configureAsCurrencyRow(_ cell: UICollectionViewListCell, rate: String) {
        if !ToggleAccessory.isInstalled(on: cell) || !TrailingLabel.isInstalled(on: cell) {
            cell.accessories = []
        }
        TrailingLabel.install(on: cell, text: rate)
        ToggleAccessory.install(on: cell, isOn: true) { _ in }
    }

    private func accessoryViews(_ cell: UICollectionViewListCell) -> [UIView] {
        cell.accessories.compactMap {
            if case .customView(let view) = $0.accessoryType { return view }
            return nil
        }
    }

    func test_aRowReusingALabelOnlyCell_getsItsSwitchAndItsOwnLabel() {
        let cell = cellOnScreen()
        // The "Last updated" row: a trailing label, no switch.
        TrailingLabel.install(on: cell, text: "Dec 17, 2026 at 01:20")
        cell.layoutIfNeeded()

        configureAsCurrencyRow(cell, rate: "1 USD = 1,369.86 KRW")
        cell.layoutIfNeeded()

        let views = accessoryViews(cell)
        let label = views.compactMap { $0 as? UILabel }.first
        XCTAssertEqual(label?.text, "1 USD = 1,369.86 KRW", "the row's rate is not among its accessories: \(views)")
        XCTAssertEqual(views.filter { $0 is UISwitch }.count, 1, "\(views)")
        XCTAssertTrue(label?.superview != nil, "the rate label is not on screen")
    }

    func test_aRowReusingASwitchOnlyCell_getsItsLabelAndASwitch() {
        let cell = cellOnScreen()
        // The auto-update row: a switch, no label.
        ToggleAccessory.install(on: cell, isOn: true) { _ in }
        cell.layoutIfNeeded()

        configureAsCurrencyRow(cell, rate: "1 USD = 1,369.86 KRW")
        cell.layoutIfNeeded()

        let views = accessoryViews(cell)
        XCTAssertEqual(views.compactMap { ($0 as? UILabel)?.text }, ["1 USD = 1,369.86 KRW"], "\(views)")
        let toggle = views.compactMap { $0 as? UISwitch }.first
        XCTAssertNotNil(toggle, "the row has no switch: \(views)")
        XCTAssertTrue(toggle?.superview != nil, "the switch is not on screen")
    }

    /// The reuse the installers exist for still holds: reconfiguring a row that
    /// already has both keeps the very same views (a replaced switch swallows taps).
    func test_reconfiguringTheSameRow_keepsTheSameViews() {
        let cell = cellOnScreen()
        configureAsCurrencyRow(cell, rate: "—")
        cell.layoutIfNeeded()
        let before = accessoryViews(cell).map(ObjectIdentifier.init)

        configureAsCurrencyRow(cell, rate: "1 USD = 1,369.86 KRW")
        cell.layoutIfNeeded()

        XCTAssertEqual(accessoryViews(cell).map(ObjectIdentifier.init), before)
        XCTAssertEqual(accessoryViews(cell).compactMap { ($0 as? UILabel)?.text }, ["1 USD = 1,369.86 KRW"])
    }
}
