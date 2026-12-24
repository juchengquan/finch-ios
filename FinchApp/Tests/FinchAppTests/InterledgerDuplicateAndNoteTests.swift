import XCTest
import GRDB
import FinchCore
@testable import FinchApp

/// A transfer between two ledgers (#22): Duplicate opened an expense, and an emptied
/// note came back.
@MainActor
final class InterledgerDuplicateAndNoteTests: XCTestCase {

    /// 100 sent from the active ledger to "tokyo", with a note. Returns both halves.
    /// `currency` is the other ledger's; nil = the active ledger's own.
    private func transfer(arriving: Double = 15000, currency: String? = "JPY") async throws -> (store: FinchStore, sent: Tx, received: Tx) {
        let packURL = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "sample", withExtension: "finch", subdirectory: "Fixtures/roundtrip"))
        let store = FinchStore()
        try await store.loadPack(from: try Data(contentsOf: packURL), confirmOverwrite: true)
        let other = currency ?? store.baseCurrency
        try store.apply(.createLedger, Args(["id": .string("tokyo"), "name": .string("Tokyo"), "base": .string(other)]))
        try store.apply(.createAccount, Args([
            "id": .string("tokyo-cash"), "ledgerId": .string("tokyo"), "name": .string("Cash"),
            "type": .string("cash"), "currency": .string(other)]))
        let from = try XCTUnwrap(store.accounts.first { $0.currency == store.baseCurrency }?.id)
        try store.apply(.createInterledgerTransfer, Args([
            "fromAccountId": .string(from), "toAccountId": .string("tokyo-cash"), "fromAmount": .double(100),
            "toAmount": .double(arriving), "date": .string("2026-05-20"), "note": .string("trip float")]))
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
        let seed = AddTransactionSheet.interledgerPrefill(sent, store: store)
        XCTAssertEqual(seed.from, sent.account)
        XCTAssertEqual(seed.to, "tokyo-cash")
        XCTAssertEqual(DecimalInput.parse(seed.received), 15000)
        XCTAssertFalse(seed.separateReceived, "two currencies already show both amounts")
    }

    /// 100 sent, 98 arrived after a fee: the copy used to record 100 arriving.
    func test_oneCurrencyWithTwoAmountsCopiesBoth() async throws {
        let (store, sent, _) = try await transfer(arriving: 98, currency: nil)
        let seed = AddTransactionSheet.interledgerPrefill(sent, store: store)
        XCTAssertEqual(seed.to, "tokyo-cash")
        let asked = AddTransactionSheet.asksReceived(crossCurrency: false, separate: seed.separateReceived, crossLedger: true)
        XCTAssertEqual(AddTransactionSheet.receivedAmount(sent: 100, typed: seed.received, asked: asked), 98)
    }

    func test_oneCurrencyWithOneAmountStaysOneRow() async throws {
        let (store, sent, _) = try await transfer(arriving: 100, currency: nil)
        XCTAssertEqual(AddTransactionSheet.interledgerPrefill(sent, store: store),
                       .init(from: sent.account, to: "tokyo-cash"))
    }

    func test_anArchivedAccountLeavesToEmpty() async throws {
        let (store, sent, _) = try await transfer()
        try store.apply(.archiveAccount, Args(["id": .string("tokyo-cash")]))
        XCTAssertEqual(AddTransactionSheet.interledgerPrefill(sent, store: store), .init(from: sent.account))
    }

    func test_whenTheSheetAsksForAReceivedAmount() {
        XCTAssertTrue(AddTransactionSheet.asksReceived(crossCurrency: false, separate: true, crossLedger: true))
        XCTAssertFalse(AddTransactionSheet.asksReceived(crossCurrency: false, separate: true, crossLedger: false))
        XCTAssertFalse(AddTransactionSheet.asksReceived(crossCurrency: false, separate: false, crossLedger: true))
        XCTAssertTrue(AddTransactionSheet.asksReceived(crossCurrency: true, separate: false, crossLedger: false))
    }

    func test_receivedAmount() {
        XCTAssertEqual(AddTransactionSheet.receivedAmount(sent: 100, typed: "98", asked: false), 100)
        XCTAssertEqual(AddTransactionSheet.receivedAmount(sent: 100, typed: "98", asked: true), 98)
        XCTAssertNil(AddTransactionSheet.receivedAmount(sent: 100, typed: "", asked: true))
        XCTAssertNil(AddTransactionSheet.receivedAmount(sent: 100, typed: "0", asked: true))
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

    private let day = AppDate.isoDay.date(from: "2026-05-20")!

    /// Save what the Edit sheet saves, with only the note changed.
    private func save(_ store: FinchStore, _ half: Tx, note: String) throws {
        let (mine, theirs) = half.account == "tokyo-cash" ? (15000.0, 100.0) : (100.0, 15000.0)
        try store.apply(.updateInterledgerTransfer, Args(
            EditTransactionSheet.interledgerArgs(half, mine: mine, theirs: theirs, date: day, note: note)))
    }

    func test_anEmptiedNoteIsSavedAsEmptyOnBothHalves() async throws {
        let (store, sent, _) = try await transfer()
        XCTAssertEqual(try notes(store), ["trip float", "trip float"])
        try save(store, sent, note: "")
        XCTAssertEqual(try notes(store), ["", ""])
    }

    func test_anUnchangedNoteIsKeptAndAnEditedOneSaved() async throws {
        let (store, sent, _) = try await transfer()
        XCTAssertNil(EditTransactionSheet.interledgerArgs(sent, mine: 100, theirs: 15000, date: day, note: "trip float")["note"])
        try save(store, sent, note: "trip float")
        XCTAssertEqual(try notes(store), ["trip float", "trip float"])
        try save(store, sent, note: "hotel")
        XCTAssertEqual(try notes(store), ["hotel", "hotel"])
    }

    /// Whichever half is open, "from" stays the side the money left.
    func test_eitherHalfSavesTheSameDirection() async throws {
        let (_, sent, received) = try await transfer()
        for args in [EditTransactionSheet.interledgerArgs(sent, mine: 100, theirs: 15000, date: day, note: ""),
                     EditTransactionSheet.interledgerArgs(received, mine: 15000, theirs: 100, date: day, note: "")] {
            XCTAssertEqual(args["fromAmount"], .double(100))
            XCTAssertEqual(args["toAmount"], .double(15000))
        }
    }
}
