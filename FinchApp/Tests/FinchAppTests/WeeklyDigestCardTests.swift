import XCTest
import FinchCore
@testable import FinchApp

/// The weekly card's comparison with the average: the digest gives a fraction, and the
/// card printed it as if it were already a percentage, so it nearly always read 0% (#21).
@MainActor
final class WeeklyDigestCardTests: XCTestCase {

    /// "Last week" is the week before the real today, whatever the newest row's date.
    func test_lastWeekIsCountedFromTodayNotTheNewestRow() async throws {
        let packURL = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "sample", withExtension: "finch", subdirectory: "Fixtures/roundtrip"))
        let store = FinchStore()
        try await store.loadPack(from: try Data(contentsOf: packURL), confirmOverwrite: true)
        let account = try XCTUnwrap(store.accounts.first { $0.currency == store.baseCurrency })
        let now = try XCTUnwrap(AppDate.isoDay.date(from: store.wallToday))
        // Seven days back is always in the last full Monday-to-Sunday week.
        func day(_ offset: Int) throws -> String {
            AppDate.isoDay.string(from: try XCTUnwrap(AppDate.civil.date(byAdding: .day, value: offset, to: now)))
        }
        let (lastWeek, ahead) = (try day(-7), try day(21))
        let before = WeeklyDigestCard.digest(store)?.spent ?? 0
        for (date, amount) in [(lastWeek, -40.0), (ahead, -500.0)] {
            try store.apply(.addTransaction, Args([
                "ledgerId": .string(store.activeLedgerId), "accountId": .string(account.id),
                "amount": .double(amount), "merchant": .string("Digest \(date)"),
                "date": .string(date), "skipRules": .bool(true)]))
        }
        XCTAssertEqual(store.today, ahead, "the newest row is in the future, or this proves nothing")

        let digest = try XCTUnwrap(WeeklyDigestCard.digest(store))
        XCTAssertLessThanOrEqual(digest.weekStart, lastWeek)
        XCTAssertGreaterThanOrEqual(digest.weekEnd, lastWeek)
        XCTAssertLessThan(digest.weekEnd, store.wallToday)
        XCTAssertEqual(digest.spent - before, 40, accuracy: 0.001)
    }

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
