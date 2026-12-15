import XCTest
@testable import FinchCore

/// The mark the app leaves beside the widget snapshot while it can't open the ledger
/// (#898, version-checks design §2.3): the widget keeps its last figures and shows
/// them as out of date.
final class WidgetStaleMarkTests: XCTestCase {
    private var url: URL!

    override func setUpWithError() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("widget-stale-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        url = dir.appendingPathComponent("widget_snapshot.stale.json")
    }

    func test_noMarkMeansTheFiguresAreCurrent() {
        XCTAssertNil(AppGroup.readWidgetStaleMark(at: url))
    }

    func test_aWrittenMarkReadsBack_andRemovingItClearsIt() {
        let mark = WidgetStaleMark(note: "Out of date · open finch")
        XCTAssertTrue(AppGroup.setWidgetStaleMark(mark, at: url), "writing it is a change")
        XCTAssertEqual(AppGroup.readWidgetStaleMark(at: url), mark)

        XCTAssertTrue(AppGroup.setWidgetStaleMark(nil, at: url), "removing it is a change")
        XCTAssertNil(AppGroup.readWidgetStaleMark(at: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// The caller reloads the widget only on a change, so a launch that finds things
    /// as they were doesn't ask WidgetKit for a redraw.
    func test_settingWhatIsAlreadyThereIsNoChange() {
        XCTAssertFalse(AppGroup.setWidgetStaleMark(nil, at: url), "nothing to remove")
        let mark = WidgetStaleMark(note: "Out of date · open finch")
        AppGroup.setWidgetStaleMark(mark, at: url)
        XCTAssertFalse(AppGroup.setWidgetStaleMark(mark, at: url), "the same mark again")
        XCTAssertTrue(AppGroup.setWidgetStaleMark(WidgetStaleMark(note: "数据已过时 · 打开 finch 查看"), at: url),
                      "a new language is a change")
    }

    /// The mark holds the note and nothing else: no figure, name or id from the ledger.
    func test_theMarkHoldsOnlyTheNote() throws {
        AppGroup.setWidgetStaleMark(WidgetStaleMark(note: "Out of date · open finch"), at: url)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        XCTAssertEqual(json?.keys.sorted(), ["note"])
    }

    // MARK: - What a widget reads

    private var snapshotURL: URL { url.deletingLastPathComponent().appendingPathComponent("widget_snapshot.json") }

    private func writeSnapshot() throws {
        let snap = WidgetSnapshot(
            netWorth: 100, currency: "USD", budgetUsedPct: 50, weeklySpent: 20, generatedAt: "t",
            accounts: [AccountSnapshotItem(id: "a1", name: "Checking", balance: 1240, currency: "USD")],
            budgets: [BudgetSnapshotItem(id: "b1", name: "Food", usedPct: 75)])
        try JSONEncoder().encode(snap).write(to: snapshotURL)
    }

    private func read() -> WidgetReading { AppGroup.readWidget(snapshotAt: snapshotURL, staleAt: url) }

    func test_figuresAndTheirMarkAreReadTogether() throws {
        try writeSnapshot()
        let mark = WidgetStaleMark(note: "Out of date · open finch")
        AppGroup.setWidgetStaleMark(mark, at: url)
        let reading = read()
        XCTAssertEqual(reading.snapshot?.netWorth, 100)
        XCTAssertEqual(reading.stale, mark)
    }

    func test_unmarkedFiguresAreCurrent() throws {
        try writeSnapshot()
        XCTAssertNotNil(read().snapshot)
        XCTAssertNil(read().stale)
    }

    /// No snapshot yet: there are no figures to show as old, so no note either.
    func test_aMarkWithNoFiguresChangesNothing() {
        AppGroup.setWidgetStaleMark(WidgetStaleMark(note: "Out of date · open finch"), at: url)
        XCTAssertNil(read().snapshot)
        XCTAssertNil(read().stale)
    }

    /// The account and budget widgets show an item from the snapshot. With none to
    /// show ("Pick an account"), there are no figures to mark.
    func test_aWidgetWithNoItemToShowGetsNoNote() throws {
        try writeSnapshot()
        let mark = WidgetStaleMark(note: "Out of date · open finch")
        AppGroup.setWidgetStaleMark(mark, at: url)
        let reading = read()
        let none: AccountSnapshotItem? = nil
        XCTAssertNil(reading.stale(for: none))
        XCTAssertEqual(reading.stale(for: reading.snapshot?.accounts?.first), mark)
        XCTAssertEqual(reading.stale(for: reading.snapshot?.budgets?.first), mark)
    }

    // MARK: - The tap (owner, 2026-12-15)

    /// While stale the widget opens finch itself (no URL), not the Add sheet or an
    /// account: the ledger can't take a new transaction until it opens.
    func test_aStaleWidgetsTapOpensFinchItself() throws {
        let add = try XCTUnwrap(URL(string: "finch://add?account=a1"))
        XCTAssertNil(WidgetStaleMark.tapURL(add, stale: WidgetStaleMark(note: "Out of date · open finch")))
    }

    func test_aCurrentWidgetsTapIsUnchanged() throws {
        let add = try XCTUnwrap(URL(string: "finch://add"))
        XCTAssertEqual(WidgetStaleMark.tapURL(add, stale: nil), add)
        XCTAssertNil(WidgetStaleMark.tapURL(nil, stale: nil))
    }

    /// A mark the widget can't decode still says the figures are out of date.
    func test_anUnreadableMarkStillMarksTheFiguresStale() throws {
        try Data("not json".utf8).write(to: url)
        XCTAssertEqual(AppGroup.readWidgetStaleMark(at: url)?.note, "Out of date · open finch", "the app's English note")
    }
}
