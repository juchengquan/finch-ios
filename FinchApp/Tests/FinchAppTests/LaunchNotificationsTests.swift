import XCTest
@testable import FinchApp

/// The app that hosts these tests must not ask for notification permission: the prompt
/// outlived them and was answered by accident in the first UI test (#32).
@MainActor
final class LaunchNotificationsTests: XCTestCase {
    func test_hostingUnitTestsDoesNotAsk() {
        XCTAssertTrue(FinchStore.isRunningTests)
        XCTAssertFalse(LaunchSequence.asksForNotifications(disabled: false, hostingUnitTests: FinchStore.isRunningTests))
    }

    func test_anOrdinaryLaunchAsks_andTheUITestFlagDoesNot() {
        XCTAssertTrue(LaunchSequence.asksForNotifications(disabled: false, hostingUnitTests: false))
        XCTAssertFalse(LaunchSequence.asksForNotifications(disabled: true, hostingUnitTests: false))
    }
}
