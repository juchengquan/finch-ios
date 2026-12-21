import XCTest
import GRDB
@testable import FinchCore

/// Cross-ledger ids refused with I18nError (#1018), mirroring the web:
/// auto-balance category, category parent / merge, setTransactionTags, tag merge.
final class CrossLedgerGuardTests: XCTestCase {
    /// l1 (TestSeed: a1, c1) plus l2 with its own category, and tags in both ledgers.
    private func twoLedgers() throws -> DatabaseQueue {
        let q = try TestSeed.base()
        try q.write { db in
            try db.execute(sql: "INSERT INTO ledgers (id,name,base_currency,is_default,created_at,updated_at) VALUES ('l2','L2','USD',0,datetime('now'),datetime('now'))")
            for (id, ledger) in [("food", "l1"), ("f-grocery", "l2"), ("food-groceries", "l1")] {
                try db.execute(sql: "INSERT INTO categories (id,ledger_id,parent_id,name,kind,sort_order,created_at,updated_at) VALUES (?,?,NULL,?,'expense',0,datetime('now'),datetime('now'))",
                               arguments: [id, ledger, id])
            }
            try db.execute(sql: "INSERT INTO tags (id,ledger_id,name,created_at,updated_at) VALUES ('t1','l1','work',datetime('now'),datetime('now'))")
            try db.execute(sql: "INSERT INTO tags (id,ledger_id,name,created_at,updated_at) VALUES ('t-other','l2','family',datetime('now'),datetime('now'))")
        }
        return q
    }

    private func assertI18n(_ code: String, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Void) {
        XCTAssertThrowsError(try body(), file: file, line: line) { err in
            guard let e = err as? I18nError else {
                return XCTFail("expected I18nError, got \(err)", file: file, line: line)
            }
            XCTAssertEqual(e.code, code, file: file, line: line)
        }
    }

    // MARK: - postEntry auto-balance

    func test_postEntry_refusesAnAutoBalanceCategoryFromAnotherLedger() throws {
        let q = try twoLedgers()
        let before = try q.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM entries") }
        assertI18n("error.category.otherLedger") {
            try q.write { db in
                _ = try Entries.postEntry(db, Entries.NewEntry(
                    ledgerId: "l1", date: "2026-06-02", description: "Cross ledger", kind: .expense,
                    legs: [.account(Entries.AccountLeg(accountId: "a1", amount: -10))],
                    autoBalance: .category("f-grocery"), skipRules: true))
            }
        }
        try q.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM entries"), before)
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT current_balance FROM accounts WHERE id = 'a1'") ?? -1, 0, accuracy: 0.001)
        }
    }

    func test_postEntry_refusesAnAutoBalanceCategoryThatDoesNotExist() throws {
        let q = try twoLedgers()
        assertI18n("error.notFound.category") {
            try q.write { db in
                _ = try Entries.postEntry(db, Entries.NewEntry(
                    ledgerId: "l1", date: "2026-06-02", description: "Missing", kind: .expense,
                    legs: [.account(Entries.AccountLeg(accountId: "a1", amount: -10))],
                    autoBalance: .category("no-such-category"), skipRules: true))
            }
        }
    }

    // MARK: - categories

    func test_categoryMutations_refuseAParentOrMergePartnerFromAnotherLedger() throws {
        let q = try twoLedgers()

        assertI18n("error.category.otherLedger") {
            try Apply.apply(dbQueue: q, action: "createCategory",
                            args: Args(["ledgerId": .string("l1"), "name": .string("Cross parent"), "parentId": .string("f-grocery")]))
        }
        XCTAssertEqual(try q.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM categories WHERE name = 'Cross parent'") }, 0)

        assertI18n("error.category.otherLedger") {
            try Apply.apply(dbQueue: q, action: "updateCategory",
                            args: Args(["id": .string("food"), "patch": .object(["parentId": .string("f-grocery")])]))
        }
        XCTAssertNil(try q.read { try String.fetchOne($0, sql: "SELECT parent_id FROM categories WHERE id = 'food'") })

        assertI18n("error.category.otherLedger") {
            try Apply.apply(dbQueue: q, action: "mergeCategory",
                            args: Args(["sourceId": .string("food"), "targetId": .string("f-grocery")]))
        }
        assertI18n("error.category.otherLedger") {
            try Apply.apply(dbQueue: q, action: "mergeCategories",
                            args: Args(["sourceIds": .array([.string("food"), .string("food-groceries")]), "targetId": .string("f-grocery")]))
        }
        try q.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT id FROM categories WHERE id IN ('food','food-groceries','f-grocery') ORDER BY id"),
                           ["f-grocery", "food", "food-groceries"])
        }
    }

    // MARK: - setTransactionTags

    func test_setTransactionTags_refusesCrossLedgerAndUnknownIds_leavingTagsUnchanged() throws {
        let q = try twoLedgers()
        try Apply.apply(dbQueue: q, action: "addTransaction", args: Args([
            "ledgerId": .string("l1"), "accountId": .string("a1"), "amount": .double(-10),
            "merchant": .string("Shop"), "categoryId": .string("c1"), "date": .string("2026-05-01"), "skipRules": .bool(true)]))
        let entryId = try q.read { try String.fetchOne($0, sql: "SELECT id FROM entries LIMIT 1")! }
        try Apply.apply(dbQueue: q, action: "setTransactionTags",
                        args: Args(["id": .string(entryId), "tagIds": .array([.string("t1")])]))
        let before = try q.read { try String.fetchAll($0, sql: "SELECT tag_id FROM entry_tags WHERE entry_id = ?", arguments: [entryId]) }
        XCTAssertEqual(before, ["t1"])

        assertI18n("error.tag.otherLedger") {
            try Apply.apply(dbQueue: q, action: "setTransactionTags",
                            args: Args(["id": .string(entryId), "tagIds": .array([.string("t-other")])]))
        }
        assertI18n("error.notFound.transaction") {
            try Apply.apply(dbQueue: q, action: "setTransactionTags",
                            args: Args(["id": .string("no-such-entry"), "tagIds": .array([.string("t1")])]))
        }
        assertI18n("error.notFound.tag") {
            try Apply.apply(dbQueue: q, action: "setTransactionTags",
                            args: Args(["id": .string(entryId), "tagIds": .array([.string("tag-missing")])]))
        }
        try q.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT tag_id FROM entry_tags WHERE entry_id = ? ORDER BY tag_id", arguments: [entryId]),
                           before)
        }
    }

    // MARK: - tag merge

    func test_tagMerges_refuseSourceAndTargetFromDifferentLedgers() throws {
        let q = try twoLedgers()
        assertI18n("error.tag.otherLedger") {
            try Apply.apply(dbQueue: q, action: "mergeTag",
                            args: Args(["sourceId": .string("t1"), "targetId": .string("t-other")]))
        }
        assertI18n("error.tag.otherLedger") {
            try Apply.apply(dbQueue: q, action: "mergeTags",
                            args: Args(["sourceIds": .array([.string("t1")]), "targetId": .string("t-other")]))
        }
        try q.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT id FROM tags ORDER BY id"), ["t-other", "t1"])
        }
    }
}
