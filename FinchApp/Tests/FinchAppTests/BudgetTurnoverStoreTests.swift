import XCTest
import GRDB
import FinchCore
import UIKit
@testable import FinchApp

/// When the app closes budget periods (#24): on opening the ledger, after a write, on
/// the return to the foreground and at midnight. What closing one does is FinchCore's
/// `BudgetTurnoverTests`.
@MainActor
final class BudgetTurnoverStoreTests: XCTestCase {
    /// The store and the test both read the wall clock; see `MidnightGuard`.
    override func setUp() async throws { try await MidnightGuard.waitIfClose() }

    private func loaded() async throws -> FinchStore {
        let packURL = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "sample", withExtension: "finch", subdirectory: "Fixtures/roundtrip"))
        let store = FinchStore()
        try await store.loadPack(from: try Data(contentsOf: packURL), confirmOverwrite: true)
        return store
    }

    private func yesterday(_ store: FinchStore) -> String { Selectors.horizonDay(from: store.wallToday, addingDays: -1) }

    /// A daily budget from yesterday, 100 with 250 staged, written behind the store's back:
    /// what a day that ended while nobody looked leaves.
    private func plantDueBudget(_ store: FinchStore) throws {
        let start = yesterday(store), ledger = store.activeLedgerId
        try XCTUnwrap(store.dbQueue).inDatabase { db in
            try db.execute(sql: """
                INSERT INTO budgets (id,ledger_id,name,kind,amount,pending_amount,frequency,start_date,rollover,rollover_limit,created_at,updated_at)
                VALUES ('due',?,'Due','expense',100,250,'daily',?,0,NULL,datetime('now'),datetime('now'))
                """, arguments: [ledger, start])
        }
    }

    private func due(_ store: FinchStore) -> BudgetRow? { store.budgets.first { $0.id == "due" } }

    private func assertClosed(_ store: FinchStore, _ message: String = "", line: UInt = #line) {
        XCTAssertEqual(due(store)?.amount, 250, message, line: line)
        XCTAssertNil(due(store)?.pendingAmount, message, line: line)
        XCTAssertEqual(due(store)?.lastRolledPeriod, yesterday(store), message, line: line)
    }

    private func changeCount(_ store: FinchStore) throws -> Int {
        try XCTUnwrap(store.dbQueue).inDatabase { try Int.fetchOne($0, sql: "SELECT change_count FROM db_metadata")! }
    }

    func test_openingTheLedger_closesThePeriod() async throws {
        let store = try await loaded()
        try plantDueBudget(store)
        store.dbQueue = nil
        let reopened = FinchStore()
        reopened.bootstrap()
        if reopened.activeLedgerId != store.activeLedgerId { reopened.activeLedgerId = store.activeLedgerId }
        assertClosed(reopened)
        XCTAssertEqual(try changeCount(reopened), 0, "not a change of the user's")
    }

    func test_aWrite_closesThePeriod_andCountsOnce() async throws {
        let store = try await loaded()
        try plantDueBudget(store)
        let before = try changeCount(store)
        try store.apply(.setReviewed, Args(["id": .string(try XCTUnwrap(store.txns.first).id), "reviewed": .bool(true)]))
        assertClosed(store)
        XCTAssertEqual(try changeCount(store), before + 1, "the write, not the turnover")
    }

    func test_midnightWhileOpen_closesThePeriod() async throws {
        let store = try await loaded()
        store.observeDayChange()
        try plantDueBudget(store)
        NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
        for _ in 0..<100 where due(store)?.amount != 250 { try await Task.sleep(for: .milliseconds(20)) }
        assertClosed(store)
    }

    func test_returnToTheForeground_closesThePeriod() async throws {
        let store = try await loaded()
        let defaults = UserDefaults.standard
        let rates = defaults.object(forKey: RateAutoUpdater.toggleKey)
        defaults.set(false, forKey: RateAutoUpdater.toggleKey)   // off the network
        defer { defaults.set(rates, forKey: RateAutoUpdater.toggleKey) }
        try plantDueBudget(store)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first, "the test host has a scene")
        MainSceneDelegate(store: store).sceneDidBecomeActive(scene)
        assertClosed(store)
    }

    func test_nothingDue_writesNothingAndReloadsNothing() async throws {
        let store = try await loaded()
        store.closeBudgetPeriodsIfDue()
        let q = try XCTUnwrap(store.dbQueue)
        let rows = q.inDatabase { $0.totalChangesCount }
        var reloads = 0
        let watching = store.$budgets.dropFirst().sink { _ in reloads += 1 }
        defer { watching.cancel() }
        store.closeBudgetPeriodsIfDue()
        XCTAssertEqual(q.inDatabase { $0.totalChangesCount }, rows)
        XCTAssertEqual(reloads, 0)
    }

    /// The offer to undo a delete outlives the turnover, and using it doesn't bring the
    /// period that closed meanwhile back.
    func test_turnover_keepsTheUndoOffer_andUndoKeepsTheNewPeriod() async throws {
        let store = try await loaded()
        try plantDueBudget(store)
        let tx = try XCTUnwrap(store.txns.first { ($0.accountLegCount ?? 1) == 1 && $0.transferGroupId == nil && $0.entryId != nil })
        let captured = store.captureForUndo([tx.id])   // the budget is still due here
        try store.apply(.deleteTransaction, Args(["id": .string(tx.id)]))
        assertClosed(store, "after the delete")
        store.offerUndo(captured, count: 1)
        let offer = try XCTUnwrap(store.deleteUndo?.id)
        // Midnight passes while it is up: the period is open again until the turnover.
        try XCTUnwrap(store.dbQueue).inDatabase {
            try $0.execute(sql: "UPDATE budgets SET amount = 100, pending_amount = 250, last_rolled_period = NULL WHERE id = 'due'")
        }
        store.closeBudgetPeriodsIfDue()
        assertClosed(store, "while the offer is up")
        XCTAssertEqual(store.deleteUndo?.id, offer)
        try store.undoDelete()
        XCTAssertTrue(store.txns.contains { $0.id == tx.id })
        assertClosed(store, "after the undo")
    }
}
