import XCTest
import GRDB
@testable import FinchCore

final class RefundLinkTests: XCTestCase {
    private func addExpense(_ q: DatabaseQueue) throws -> String {
        try Apply.applyReturningId(dbQueue: q, action: "addTransaction", args: Args([
            "ledgerId": .string("l1"), "accountId": .string("a1"), "amount": .double(-80),
            "merchant": .string("Store"), "categoryId": .string("c1"), "date": .string("2026-06-01")]))!
    }
    private func refundedEntryId(_ q: DatabaseQueue, _ eid: String) throws -> String? {
        try q.read { db in try String.fetchOne(db, sql: "SELECT refunded_entry_id FROM entries WHERE id = ?", arguments: [eid]) }
    }

    func test_refund_linkedByEntryId_stored() throws {
        let q = try TestSeed.base()
        let expense = try addExpense(q)   // entry id (applyReturningId returns the entry id)
        let refund = try Apply.applyReturningId(dbQueue: q, action: "addTransaction", args: Args([
            "ledgerId": .string("l1"), "accountId": .string("a1"), "amount": .double(30),
            "merchant": .string("Store"), "categoryId": .string("c1"), "date": .string("2026-06-05"),
            "kind": .string("refund"), "refundedTransactionId": .string(expense)]))!
        XCTAssertEqual(try refundedEntryId(q, refund), expense)
    }

    func test_refund_linkedByPostingId_resolvesToEntry() throws {
        let q = try TestSeed.base()
        let expense = try addExpense(q)
        let postingId = try q.read { db in
            try String.fetchOne(db, sql: "SELECT id FROM postings WHERE entry_id = ? AND account_id IS NOT NULL ORDER BY sort_order LIMIT 1", arguments: [expense]) }!
        let refund = try Apply.applyReturningId(dbQueue: q, action: "addTransaction", args: Args([
            "ledgerId": .string("l1"), "accountId": .string("a1"), "amount": .double(30),
            "merchant": .string("Store"), "categoryId": .string("c1"), "date": .string("2026-06-05"),
            "kind": .string("refund"), "refundedTransactionId": .string(postingId)]))!
        XCTAssertEqual(try refundedEntryId(q, refund), expense)   // posting id normalized to entry id
    }

    // MARK: a purchase that is gone, and a refund of itself (finch#1038)

    private func simple(_ over: [String: JSONValue] = [:]) -> Args {
        Args(["ledgerId": .string("l1"), "accountId": .string("a1"), "amount": .double(30),
              "merchant": .string("Shop"), "categoryId": .string("c1"), "date": .string("2026-06-05"),
              "kind": .string("refund")].merging(over) { $1 })
    }

    /// The payload the Add and Edit sheets send.
    private func whole(_ cells: [(String, String, Double)] = [("a1", "c1", 30)],
                       _ over: [String: JSONValue] = [:]) -> Args {
        Args(["ledgerId": .string("l1"), "date": .string("2026-06-05"), "time": .string("12:00"),
              "merchant": .string("New shop"), "kind": .string("refund"), "currency": .string("USD"),
              "cells": .array(cells.map { .object([
                  "accountId": .string($0.0), "categoryId": .string($0.1), "amount": .double($0.2)]) })]
            .merging(over) { $1 })
    }

    private func patch(_ id: String, _ fields: [String: JSONValue]) -> Args {
        Args(["id": .string(id), "patch": .object(fields)])
    }

    private func posting(_ q: DatabaseQueue, _ entryId: String) throws -> String {
        try q.read { db in
            try XCTUnwrap(try String.fetchOne(db, sql: "SELECT id FROM postings WHERE entry_id = ? AND account_id IS NOT NULL",
                                              arguments: [entryId]))
        }
    }

    /// Refused with `code`, and nothing written: no entry, posting or merchant.
    private func assertRefused(_ q: DatabaseQueue, _ action: String, _ args: Args, _ code: String,
                               line: UInt = #line) throws {
        func everything() throws -> [Row] {
            try q.read { db in
                try Row.fetchAll(db, sql: "SELECT * FROM entries ORDER BY id")
                    + Row.fetchAll(db, sql: "SELECT * FROM postings ORDER BY id")
                    + Row.fetchAll(db, sql: "SELECT * FROM counterparties ORDER BY id")
            }
        }
        let before = try everything()
        XCTAssertThrowsError(try Apply.apply(dbQueue: q, action: action, args: args), line: line) {
            XCTAssertEqual(($0 as? I18nError)?.code, code, "\($0)", line: line)
        }
        XCTAssertEqual(try everything(), before, line: line)
    }

    func test_purchaseDeletedMeanwhile_isRefusedOnEveryPath() throws {
        let q = try TestSeed.base()
        let purchase = try addExpense(q)
        let row = try posting(q, purchase)
        let refund = try Apply.applyReturningId(dbQueue: q, action: "addTransaction", args: simple())!
        try Apply.apply(dbQueue: q, action: "deleteTransaction", args: Args(["id": .string(purchase)]))

        for gone in [purchase, row] {
            let link: [String: JSONValue] = ["refundedTransactionId": .string(gone)]
            let code = "error.refund.purchaseGone"
            try assertRefused(q, "addTransaction", simple(link), code)
            try assertRefused(q, "updateTransaction", patch(refund, link), code)
            try assertRefused(q, "saveTransaction", whole([("a1", "c1", 30)], link), code)
            try assertRefused(q, "saveTransaction", whole([("a1", "c1", 30)], link.merging(["id": .string(refund)]) { $1 }), code)
        }
    }

    func test_refundOfItself_isRefusedOnUpdateAndSave() throws {
        let q = try TestSeed.base()
        let refund = try Apply.applyReturningId(dbQueue: q, action: "addTransaction", args: simple())!
        let row = try posting(q, refund)
        for id in [refund, row] {
            for itself in [refund, row] {
                let link: [String: JSONValue] = ["refundedTransactionId": .string(itself)]
                try assertRefused(q, "updateTransaction", patch(id, link), "error.refund.ofItself")
                try assertRefused(q, "saveTransaction", whole([("a1", "c1", 30)], link.merging(["id": .string(id)]) { $1 }),
                                  "error.refund.ofItself")
            }
        }
    }

    /// A grid is one transaction per card, saved under the group's id: none of them
    /// can be the purchase it refunds.
    func test_gridRefundOfOneOfItsOwnCards_isRefused() throws {
        let q = try TestSeed.base()
        try q.write { db in
            try db.execute(sql: "INSERT INTO accounts (id,ledger_id,name,type,currency,current_balance,sort_order,include_in_net_worth,is_active,created_at,updated_at) VALUES ('a2','l1','Card','credit_card','USD',0,1,1,1,datetime('now'),datetime('now'))")
            try db.execute(sql: "INSERT INTO categories (id,ledger_id,parent_id,name,kind,sort_order,created_at,updated_at) VALUES ('c2','l1',NULL,'Household','expense',1,datetime('now'),datetime('now'))")
        }
        let cells = [("a1", "c1", 10.0), ("a1", "c2", 20.0), ("a2", "c1", 30.0), ("a2", "c2", 40.0)]
        try Apply.apply(dbQueue: q, action: "saveTransaction", args: whole(cells))
        let grid = try q.read { try Row.fetchAll($0, sql: "SELECT id, group_id FROM entries ORDER BY id") }
        XCTAssertEqual(grid.count, 2)
        let group: String = try XCTUnwrap(grid[0]["group_id"])
        for card in grid {
            try assertRefused(q, "saveTransaction",
                              whole(cells, ["id": .string(group), "refundedTransactionId": .string(card["id"])]),
                              "error.refund.ofItself")
        }
        let purchase = try addExpense(q)
        try Apply.apply(dbQueue: q, action: "saveTransaction",
                        args: whole(cells, ["id": .string(group), "refundedTransactionId": .string(purchase)]))
        for card in grid { XCTAssertEqual(try refundedEntryId(q, card["id"]), purchase) }
    }

    func test_validRefund_isLinkedAndUnlinkedByUpdateAndSave() throws {
        let q = try TestSeed.base()
        let purchase = try addExpense(q)
        for named in [purchase, try posting(q, purchase)] {
            let link: [String: JSONValue] = ["refundedTransactionId": .string(named)]
            let refund = try Apply.applyReturningId(dbQueue: q, action: "saveTransaction", args: whole([("a1", "c1", 30)], link))!
            XCTAssertEqual(try refundedEntryId(q, refund), purchase)
            try Apply.apply(dbQueue: q, action: "updateTransaction", args: patch(refund, ["refundedTransactionId": .null]))
            XCTAssertNil(try refundedEntryId(q, refund))
            try Apply.apply(dbQueue: q, action: "updateTransaction", args: patch(refund, link))
            XCTAssertEqual(try refundedEntryId(q, refund), purchase)
            // Absent keeps the link in a patch, and clears it in a whole save.
            try Apply.apply(dbQueue: q, action: "updateTransaction", args: patch(refund, ["note": .string("n")]))
            XCTAssertEqual(try refundedEntryId(q, refund), purchase)
            try Apply.apply(dbQueue: q, action: "saveTransaction", args: whole([("a1", "c1", 30)], ["id": .string(refund)]))
            XCTAssertNil(try refundedEntryId(q, refund))
            try Apply.apply(dbQueue: q, action: "saveTransaction",
                            args: whole([("a1", "c1", 30)], link.merging(["id": .string(refund)]) { $1 }))
            XCTAssertEqual(try refundedEntryId(q, refund), purchase)
            try Apply.apply(dbQueue: q, action: "deleteTransaction", args: Args(["id": .string(refund)]))
        }
    }
}
