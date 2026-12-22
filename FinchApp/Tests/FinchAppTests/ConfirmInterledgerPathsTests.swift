import XCTest
import GRDB
import FinchCore
@testable import FinchApp

/// The app's ways to confirm a row, on half of a transfer between two ledgers
/// (finch#1044): each must confirm the other half too, in the ledger that is not on
/// screen. The rule itself is FinchCore's (`ConfirmInterledgerTests`); this pins that
/// no screen confirms around it.
@MainActor
final class ConfirmInterledgerPathsTests: XCTestCase {

    /// The active ledger, a second one, and a pending transfer between them. Returns
    /// the half the active ledger shows.
    private func pendingHalf() async throws -> (store: FinchStore, half: Tx) {
        let packURL = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "sample", withExtension: "finch", subdirectory: "Fixtures/roundtrip"))
        let store = FinchStore()
        try await store.loadPack(from: try Data(contentsOf: packURL), confirmOverwrite: true)
        try store.apply(.createLedger, Args(["id": .string("tokyo"), "name": .string("Tokyo"), "base": .string("JPY")]))
        try store.apply(.createAccount, Args([
            "id": .string("tokyo-cash"), "ledgerId": .string("tokyo"), "name": .string("Cash"),
            "type": .string("cash"), "currency": .string("JPY")]))
        let from = try XCTUnwrap(store.accounts.first { $0.currency == store.baseCurrency }?.id)
        try store.apply(.createInterledgerTransfer, Args([
            "fromAccountId": .string(from), "toAccountId": .string("tokyo-cash"), "fromAmount": .double(100),
            "toAmount": .double(15000), "date": .string("2026-05-20"), "status": .string("pending")]))
        let half = try XCTUnwrap(store.txns.first { $0.kind == "interledger" })
        XCTAssertEqual(half.pending, true)
        return (store, half)
    }

    /// Both halves' statuses, and the balance of the account in the ledger not on screen.
    private func otherLedger(_ store: FinchStore) throws -> (statuses: [String], arrived: Double?) {
        try XCTUnwrap(store.dbQueue).read { db in
            (try String.fetchAll(db, sql: "SELECT status FROM entries WHERE kind = 'interledger'"),
             try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'tokyo-cash'"))
        }
    }

    private func assertBothConfirmed(_ store: FinchStore, _ half: Tx,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(store.txns.first { $0.id == half.id }?.pending ?? false, false, file: file, line: line)
        let (statuses, arrived) = try otherLedger(store)
        XCTAssertEqual(statuses, ["confirmed", "confirmed"], file: file, line: line)
        XCTAssertEqual(arrived, 15000, "the money arrives in the other ledger", file: file, line: line)
    }

    /// The transfer's cleared account legs. Synchronous, so `read` is GRDB's blocking one.
    private func clearedPostings(_ store: FinchStore) throws -> [String] {
        try XCTUnwrap(store.dbQueue).read { db in
            try String.fetchAll(db, sql: """
                SELECT p.id FROM postings p JOIN entries e ON e.id = p.entry_id
                 WHERE e.kind = 'interledger' AND p.cleared_at IS NOT NULL
                """)
        }
    }

    func test_swipeAndContextMenu() async throws {
        let (store, half) = try await pendingHalf()
        try txnToggleStatus(half, store: store)
        try assertBothConfirmed(store, half)
    }

    /// The same control the other way: "Set pending" takes the money back out of both.
    func test_setPendingUndoesIt() async throws {
        let (store, half) = try await pendingHalf()
        let before = store.accounts.first { $0.id == half.account }?.balance
        try txnToggleStatus(half, store: store)
        try assertBothConfirmed(store, half)
        let confirmed = try XCTUnwrap(store.txns.first { $0.id == half.id })
        try txnToggleStatus(confirmed, store: store)
        XCTAssertEqual(store.txns.first { $0.id == half.id }?.pending, true)
        XCTAssertEqual(store.accounts.first { $0.id == half.account }?.balance, before)
        let (statuses, arrived) = try otherLedger(store)
        XCTAssertEqual(statuses, ["pending", "pending"])
        XCTAssertEqual(arrived, 0)
    }

    func test_bulkConfirm() async throws {
        let (store, half) = try await pendingHalf()
        XCTAssertEqual(store.confirmTransactions([half.id]), 1)
        try assertBothConfirmed(store, half)
    }

    /// Reconcile confirms and clears in one batch. Only the reconciled account's leg is
    /// cleared: a statement says nothing about the other ledger's account.
    func test_reconcileBatch() async throws {
        let (store, half) = try await pendingHalf()
        XCTAssertEqual(store.applyBatch([
            (.confirmTransaction, Args(["id": .string(half.id)])),
            (.setCleared, Args(["id": .string(half.id), "cleared": .bool(true)])),
        ]), 2)
        try assertBothConfirmed(store, half)
        XCTAssertEqual(try clearedPostings(store), [half.id])
    }
}
