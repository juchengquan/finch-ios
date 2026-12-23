import XCTest
import FinchCore
@testable import FinchApp

/// A new budget starts at local midnight of today unless the user picks a time, and an
/// existing one keeps the time it has (#24). It used to store the moment it was made, so
/// its period went on showing until that time of day.
@MainActor
final class NewBudgetStartTests: XCTestCase {
    /// The store and the test both read the wall clock; see `MidnightGuard`.
    override func setUp() async throws { try await MidnightGuard.waitIfClose() }

    private func makeStore() async throws -> FinchStore {
        let packURL = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "sample", withExtension: "finch", subdirectory: "Fixtures/roundtrip"))
        let store = FinchStore()
        try await store.loadPack(from: try Data(contentsOf: packURL), confirmOverwrite: true)
        return store
    }

    /// Save a new budget the way the sheet does, with the Start picker at `start`.
    @discardableResult
    private func create(_ store: FinchStore, start: Date) throws -> BudgetRow {
        let args: [String: JSONValue] = ["id": .string("new"), "ledgerId": .string(store.activeLedgerId), "name": .string("New"),
                                         "type": .string("expense"), "amount": .double(100)]
        try store.apply(.createBudget, Args(args.merging(BudgetSheet.cycleFields(frequency: "monthly", start: start)) { a, _ in a }))
        return try row(store)
    }

    private func row(_ store: FinchStore) throws -> BudgetRow { try XCTUnwrap(store.budgets.first { $0.id == "new" }) }

    func test_newBudget_pickerUntouched_startsAtMidnightToday() async throws {
        let store = try await makeStore()
        let b = try create(store, start: BudgetSheet().startDate)
        XCTAssertEqual(b.startTime, "00:00")
        XCTAssertEqual(b.startDate, store.wallToday)
    }

    /// Whatever the time the sheet is opened at, up to the last minute of the day.
    func test_newBudget_opensAtMidnight_atAnyTimeOfTheDay() throws {
        for time in ["00:00", "09:41", "23:59"] {
            let now = try XCTUnwrap(AppDate.isoDateTime.date(from: "2026-12-23 \(time)"))
            XCTAssertEqual(AppDate.isoDateTime.string(from: BudgetSheet.initialStart(of: nil, now: now)), "2026-12-23 00:00")
        }
    }

    func test_newBudget_withAPickedTime_storesIt() async throws {
        let store = try await makeStore()
        let picked = try XCTUnwrap(AppDate.isoDateTime.date(from: "\(store.wallToday) 09:30"))
        let b = try create(store, start: picked)
        XCTAssertEqual(b.startTime, "09:30")
        XCTAssertEqual(b.startDate, store.wallToday)
    }

    /// Opened, renamed and saved: the picker shows the stored start, which is no cycle change.
    func test_renamingABudget_keepsItsTime() async throws {
        for time in ["09:30", "00:00", nil] {
            let store = try await makeStore()
            var args: [String: JSONValue] = ["id": .string("new"), "ledgerId": .string(store.activeLedgerId), "name": .string("New"),
                "type": .string("expense"), "amount": .double(100), "frequency": .string("monthly"), "startDate": .string("2026-01-15")]
            if let time { args["startTime"] = .string(time) }
            try store.apply(.createBudget, Args(args))
            let before = try row(store)
            let start = BudgetSheet(budget: before).startDate
            XCTAssertEqual(AppDate.isoDateTime.string(from: start), "2026-01-15 \(time ?? "00:00")")
            XCTAssertFalse(BudgetSheet.changesCycle(of: before, frequency: before.frequency, start: start), "\(time ?? "none")")
            try store.apply(.updateBudget, Args(["id": .string("new"), "patch": .object(["name": .string("Renamed"), "type": .string("expense")])]))
            let after = try row(store)
            XCTAssertEqual(after.name, "Renamed")
            XCTAssertEqual(after.startTime, time)
            XCTAssertEqual(after.startDate, "2026-01-15")
        }
    }

    /// A time picked for an existing budget is a cycle change, or it would be dropped.
    func test_changingOnlyTheTime_isACycleChange() async throws {
        let store = try await makeStore()
        let b = try create(store, start: BudgetSheet().startDate)
        let picked = try XCTUnwrap(AppDate.isoDateTime.date(from: "\(b.startDate) 09:30"))
        XCTAssertTrue(BudgetSheet.changesCycle(of: b, frequency: b.frequency, start: picked))
    }

    /// Siri's budget starts today where the user is. In one of these two zones it is always
    /// another day than in UTC, whatever the time.
    func test_siriBudget_startsOnTheLocalDay_withNoTime() async throws {
        let store = try await SharedStoreFixture.load()
        let saved = NSTimeZone.default
        defer { NSTimeZone.default = saved }
        for zone in ["Pacific/Kiritimati", "Pacific/Pago_Pago"] {
            NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: zone))
            var intent = CreateBudgetIntent()
            intent.name = "Siri \(zone)"; intent.amount = 300; intent.category = nil
            _ = try await intent.perform()
            let b = try XCTUnwrap(store.budgets.first { $0.name == "Siri \(zone)" })
            XCTAssertEqual(b.startDate, Budgets.localToday(), zone)
            XCTAssertNil(b.startTime)
        }
    }
}
