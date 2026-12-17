import XCTest
import FinchCore
@testable import FinchApp

/// `ledgerDeleteRefusal` is what the four ledger delete screens ask before offering
/// "Delete this ledger?" (#874). It must give the same answer the delete does, so a
/// ledger linked to another by a transfer shows the refusal instead of a
/// confirmation that would only fail.
@MainActor
final class LedgerDeleteRefusalTests: XCTestCase {

    private func storeWithASecondLedger() async throws -> (FinchStore, String) {
        let packURL = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "sample", withExtension: "finch", subdirectory: "Fixtures/roundtrip"))
        let store = FinchStore()
        try await store.loadPack(from: try Data(contentsOf: packURL), confirmOverwrite: true)
        let ledgerId = "tokyo-\(UUID().uuidString.prefix(6))"
        try store.apply(.createLedger, Args(["id": .string(ledgerId), "name": .string("Tokyo"), "base": .string("JPY")]))
        try store.apply(.createAccount, Args([
            "id": .string("\(ledgerId)-cash"), "ledgerId": .string(ledgerId), "name": .string("Cash"),
            "type": .string("cash"), "currency": .string("JPY")]))
        return (store, ledgerId)
    }

    func test_aLedgerWithoutTransfersToOthersIsNotRefused() async throws {
        let (store, tokyo) = try await storeWithASecondLedger()
        XCTAssertNil(store.ledgerDeleteRefusal(tokyo))
    }

    func test_aLedgerLinkedByATransferIsRefusedOnBothSides() async throws {
        let (store, tokyo) = try await storeWithASecondLedger()
        let active = store.activeLedgerId
        let from = try XCTUnwrap(store.accounts.first { $0.currency == store.baseCurrency }?.id)
        try store.apply(.createInterledgerTransfer, Args([
            "fromAccountId": .string(from), "toAccountId": .string("\(tokyo)-cash"),
            "fromAmount": .double(100), "toAmount": .double(15000), "date": .string("2026-05-20")]))

        for id in [tokyo, active] {
            let refusal = try XCTUnwrap(store.ledgerDeleteRefusal(id), "ledger \(id) must be refused")
            XCTAssertEqual(refusal.code, "error.ledger.hasInterledgerTransfers")
            XCTAssertEqual(refusal.params["count"], "1")
            XCTAssertThrowsError(try store.apply(.deleteLedger, Args(["id": .string(id)]))) {
                XCTAssertEqual($0 as? I18nError, refusal, "the screen and the delete say the same thing")
            }
        }
        XCTAssertTrue(store.ledgers.contains { $0.id == tokyo })
    }
}
