import XCTest
import GRDB
import FinchCore
@testable import FinchApp

/// A transfer between two ledgers (#22): Duplicate opened an expense, and an emptied
/// note came back.
@MainActor
final class InterledgerDuplicateAndNoteTests: XCTestCase {

    /// A transfer from the active ledger to "tokyo", with a note. Returns both halves.
    private func transfer() async throws -> (store: FinchStore, sent: Tx, received: Tx) {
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
            "toAmount": .double(15000), "date": .string("2026-05-20"), "note": .string("trip float")]))
        let sent = try XCTUnwrap(store.txns.first { $0.kind == "interledger" })
        let received = try XCTUnwrap(store.txns(forLedger: "tokyo").first { $0.kind == "interledger" })
        return (store, sent, received)
    }

    /// Both halves' notes. Synchronous, so `read` is GRDB's blocking one.
    private func notes(_ store: FinchStore) throws -> [String?] {
        try XCTUnwrap(store.dbQueue).read { db in
            try Row.fetchAll(db, sql: "SELECT notes FROM entries WHERE kind = 'interledger'").map { $0["notes"] }
        }
    }

    // MARK: Duplicate

    func test_duplicateFillsBothAccountsAndTheReceivedAmount() async throws {
        let (store, sent, _) = try await transfer()
        let seed = AddTransactionSheet.interledgerPrefill(
            sent, partner: store.interledgerPartner(of: sent.id), pickable: ["tokyo-cash"])
        XCTAssertEqual(seed.from, sent.account)
        XCTAssertEqual(seed.to, "tokyo-cash")
        XCTAssertEqual(DecimalInput.parse(seed.received), 15000)
    }

    func test_anAccountThatCannotBePickedLeavesToEmpty() async throws {
        let (store, sent, _) = try await transfer()
        let seed = AddTransactionSheet.interledgerPrefill(
            sent, partner: store.interledgerPartner(of: sent.id), pickable: [])
        XCTAssertEqual(seed.from, sent.account)
        XCTAssertEqual(seed.to, "")
        XCTAssertEqual(seed.received, "")
    }

    func test_onlyTheSendingHalfOffersDuplicate() async throws {
        let (_, sent, received) = try await transfer()
        XCTAssertTrue(txnCanDuplicate(sent))
        XCTAssertFalse(txnCanDuplicate(received))

        let row = TxRowActions(duplicate: { _ in }, requestDelete: { _ in }, toggleStatus: { _ in }, edit: { _ in })
        XCTAssertEqual(row.leading(sent).actions.count, 1)
        XCTAssertEqual(row.leading(received).actions.count, 0)
        XCTAssertEqual(row.menu(sent).children.count, row.menu(received).children.count + 1)
    }

    /// Money arriving is no reason to hide it on any other kind.
    func test_otherKindsStillOfferDuplicate() {
        for kind in ["expense", "income", "transfer", "refund", "adjustment"] {
            for amount in [-10.0, 10.0] {
                XCTAssertTrue(txnCanDuplicate(Tx(id: "t", merchant: "M", category: nil, amount: amount,
                                                 account: "a", date: "2026-07-20", kind: kind)), kind)
            }
        }
    }

    // MARK: the note

    /// Save as the Edit sheet does, with only the note changed.
    private func save(_ store: FinchStore, _ half: Tx, note: String) throws {
        var args: [String: JSONValue] = ["id": .string(half.id), "fromAmount": .double(100), "toAmount": .double(15000)]
        args.merge(EditTransactionSheet.interledgerNoteArg(note, was: half.note)) { $1 }
        try store.apply(.updateInterledgerTransfer, Args(args))
    }

    func test_anEmptiedNoteIsSavedAsEmptyOnBothHalves() async throws {
        let (store, sent, _) = try await transfer()
        XCTAssertEqual(try notes(store), ["trip float", "trip float"])
        try save(store, sent, note: "")
        XCTAssertEqual(try notes(store), ["", ""])
    }

    func test_anUnchangedNoteIsKeptAndAnEditedOneSaved() async throws {
        let (store, sent, _) = try await transfer()
        XCTAssertEqual(EditTransactionSheet.interledgerNoteArg("trip float", was: "trip float"), [:])
        XCTAssertEqual(EditTransactionSheet.interledgerNoteArg("", was: nil), [:])
        try save(store, sent, note: "trip float")
        XCTAssertEqual(try notes(store), ["trip float", "trip float"])
        try save(store, sent, note: "hotel")
        XCTAssertEqual(try notes(store), ["hotel", "hotel"])
    }
}
