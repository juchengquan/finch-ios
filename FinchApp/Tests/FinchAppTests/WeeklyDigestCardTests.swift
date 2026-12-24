import XCTest
@testable import FinchApp

/// The weekly card's comparison with the average: the digest gives a fraction, and the
/// card printed it as if it were already a percentage, so it nearly always read 0% (#21).
@MainActor
final class WeeklyDigestCardTests: XCTestCase {
    func test_theFractionIsShownAsAPercentage() {
        XCTAssertEqual(WeeklyDigestCard.percentText(0.25), "+25%")
        XCTAssertEqual(WeeklyDigestCard.percentText(-0.4), "-40%")
        XCTAssertEqual(WeeklyDigestCard.percentText(0), "0%")
        XCTAssertEqual(WeeklyDigestCard.percentText(1.5), "+150%")
    }

    /// 0.29 * 100 is 28.999…, so truncating would lose a point.
    func test_itRoundsRatherThanTruncates() {
        XCTAssertEqual(WeeklyDigestCard.percentText(0.29), "+29%")
        XCTAssertEqual(WeeklyDigestCard.percentText(-0.29), "-29%")
    }
}
