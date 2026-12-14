import XCTest
import SwiftUI
import FinchCore
@testable import FinchApp

/// Row-level iCloud sync is hidden until it can tell app versions apart (#863).
/// A device drops for good any synced change it doesn't recognise, so two devices
/// on different builds would quietly lose data. The scaffold stays in the tree
/// behind `CloudKitSyncFeature.isOffered`; these tests pin what that flag hides.
///
/// Each check runs twice: with the flag off (what ships) and on (the positive
/// control). The "on" half proves the check can see the sync section at all, so
/// the "off" half passing means the section is gone, not that the check is blind.
@MainActor
final class SyncHiddenTests: XCTestCase {

    private var savedPreference = false

    override func setUp() {
        super.setUp()
        savedPreference = SyncPreferences.enabled
    }

    override func tearDown() {
        SyncPreferences.enabled = savedPreference
        super.tearDown()
    }

    func test_shippingBuildDoesNotOfferSync() {
        XCTAssertFalse(CloudKitSyncFeature.isOffered)
        XCTAssertFalse(CloudKitSyncCoordinator.shared.isOffered)
    }

    // MARK: - The coordinator's launch path

    /// A switch left on by an earlier build must not start sync at launch.
    func test_storedOnDoesNotStartSyncWhenNotOffered() async {
        SyncPreferences.enabled = true

        let hidden = CloudKitSyncCoordinator(isOffered: false)
        await hidden.start()
        XCTAssertFalse(hidden.enabled, "a stored 'on' started sync while sync is hidden")

        // Positive control: the same stored setting does count when sync is offered.
        let offered = CloudKitSyncCoordinator(isOffered: true)
        await offered.start()
        XCTAssertTrue(offered.enabled)
    }

    /// The stored setting itself is left alone, so it applies again if sync returns.
    func test_hidingSyncKeepsTheStoredSetting() async {
        SyncPreferences.enabled = true
        await CloudKitSyncCoordinator(isOffered: false).start()
        XCTAssertTrue(SyncPreferences.enabled)
    }

    // MARK: - iOS: Settings › Experimental Labs (UIKit)

    func test_labsScreenHasNoSyncSectionWhenNotOffered() {
        SyncPreferences.enabled = true   // the status rows would show too, if offered

        let hidden = uikitLabs(isOffered: false)
        XCTAssertEqual(hidden.texts, ["Rules"])
        XCTAssertEqual(hidden.switches, 0)

        let offered = uikitLabs(isOffered: true)
        XCTAssertTrue(offered.texts.contains("Sync across devices (iCloud)"), "\(offered.texts)")
        XCTAssertEqual(offered.switches, 1)
    }

    // MARK: - macOS: SettingsPowerToolsView (SwiftUI, hosted on iOS here)

    /// macOS has no test target, so its SwiftUI screen is checked hosted on iOS: a
    /// SwiftUI `Toggle` renders as a `UISwitch` here.
    func test_swiftUILabsScreenHasNoSyncSwitchWhenNotOffered() {
        SyncPreferences.enabled = true

        XCTAssertEqual(swiftUILabsSwitches(isOffered: false), 0)
        XCTAssertEqual(swiftUILabsSwitches(isOffered: true), 1)
    }

    // MARK: - Helpers

    private func uikitLabs(isOffered: Bool) -> (texts: [String], switches: Int) {
        let vc = PowerToolsVC(cloudSync: CloudKitSyncCoordinator(isOffered: isOffered))
        let window = show(vc)
        defer { window.isHidden = true }
        let cv = try! XCTUnwrap(vc.view.subviews.compactMap { $0 as? UICollectionView }.first)
        cv.layoutIfNeeded()

        var texts: [String] = []
        for section in 0..<cv.numberOfSections {
            for item in 0..<cv.numberOfItems(inSection: section) {
                let cell = cv.cellForItem(at: IndexPath(item: item, section: section))
                if let text = (cell?.contentConfiguration as? UIListContentConfiguration)?.text {
                    texts.append(text)
                }
            }
        }
        return (texts, countSwitches(in: cv))
    }

    private func swiftUILabsSwitches(isOffered: Bool) -> Int {
        let view = NavigationStack {
            SettingsPowerToolsView(cloudSync: CloudKitSyncCoordinator(isOffered: isOffered))
        }
        .environmentObject(FinchStore.shared)
        let host = UIHostingController(rootView: view)
        let window = show(host)
        defer { window.isHidden = true }
        // SwiftUI fills its list over a couple of run-loop turns.
        for _ in 0..<5 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            host.view.layoutIfNeeded()
        }
        return countSwitches(in: host.view)
    }

    private func show(_ vc: UIViewController) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = vc
        window.makeKeyAndVisible()
        vc.view.layoutIfNeeded()
        return window
    }

    private func countSwitches(in view: UIView) -> Int {
        (view is UISwitch ? 1 : 0) + view.subviews.reduce(0) { $0 + countSwitches(in: $1) }
    }
}
