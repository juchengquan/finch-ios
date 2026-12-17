import Foundation
import GRDB

/// Ledgers domain — port of lib/db/domain/ledgers/mutations.ts.
public enum Ledgers {
    public static let handlers: [ActionName: Apply.Handler] = [
        .createLedger: create,
        .updateLedger: update,
        .setDefaultLedger: setDefault,
        .deleteLedger: delete,
        .changeLedgerBase: changeBase,
    ]

    /// Re-derive every entry's amount_base at the new base: account legs re-lock
    /// (omit amountBase) via the full rateToHub path, category legs reconvert
    /// old→new base at the entry date, fx residue legs are dropped (rebuildEntry
    /// re-derives them); the foreign-entry display fields + reconcile marks are
    /// preserved per leg. After the rebuild it runs the auditLedger safety sweep
    /// (scoped to this ledger) and throws on any problem — web parity
    /// (queries/ledgers.ts:259); the sweep runs on `db` inside the write txn so a
    /// failure rolls the whole base change back.
    static func changeBase(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let ledgerId: String; let newBase: String }
        let a = try args.to(A.self)
        let ledgerId = a.ledgerId
        let newBase = a.newBase.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if ledgerId.isEmpty { throw I18nError("error.required.ledgerId", [:], "ledgerId is required") }
        if !isISO3(newBase) { throw I18nError("error.ledger.newBaseISO", [:], "newBase must be a 3-letter ISO code") }
        guard let oldBase = try String.fetchOne(db, sql: "SELECT base_currency FROM ledgers WHERE id = ?", arguments: [ledgerId]) else {
            throw I18nError("error.notFound.ledger", [:], "Ledger not found")
        }
        if oldBase == newBase { return }

        try Entries.ensureSystemCategories(db, ledgerId)
        try db.execute(sql: "UPDATE ledgers SET base_currency = ?, updated_at = datetime('now') WHERE id = ?", arguments: [newBase, ledgerId])
        let fxCatId = try String.fetchOne(db, sql: "SELECT id FROM categories WHERE ledger_id = ? AND system = 'fx'", arguments: [ledgerId])
        var touched = Set<String>()   // balances recomputed once per account, after the loop
        for e in try Row.fetchAll(db, sql: "SELECT id, date FROM entries WHERE ledger_id = ? ORDER BY date, id", arguments: [ledgerId]) {
            let entryId: String = e["id"], entryDate: String = e["date"]
            var legs: [Entries.Leg] = []
            for p in try Row.fetchAll(db, sql: "SELECT id, account_id, category_id, amount, amount_base, memo, orig_amount, orig_currency, cleared_at FROM postings WHERE entry_id = ? ORDER BY sort_order", arguments: [entryId]) {
                if let acctId = p["account_id"] as String? {
                    // omit amountBase → re-lock at the new base; preserve the foreign-entry
                    // display fields + reconcile mark (web queries/ledgers.ts:230-238).
                    legs.append(.account(Entries.AccountLeg(accountId: acctId, amount: p["amount"], memo: p["memo"], id: p["id"],
                        origAmount: p["orig_amount"], origCurrency: p["orig_currency"], clearedAt: p["cleared_at"])))
                } else {
                    let catId = p["category_id"] as String?
                    if let fx = fxCatId, catId == fx { continue }   // drop fx residue
                    let conv = try Entries.convertToBase(db, p["amount_base"], oldBase, newBase, entryDate)
                    // A split cell keeps what was typed into it; only its base value moves.
                    legs.append(.category(Entries.CategoryLeg(categoryId: catId, amountBase: Currencies.roundToMinorUnits(conv.amountBase, for: newBase), memo: p["memo"], id: p["id"],
                                                              origAmount: p["orig_amount"], origCurrency: p["orig_currency"])))
                }
            }
            var ep = Entries.EntryPatch()
            ep.legs = .set(legs)
            touched.formUnion(try Entries.rebuildEntry(db, entryId, ep, recompute: false))
        }
        for id in touched.sorted() { try Entries.recomputeAccountFromPostings(db, id) }

        try convertBudgets(db, ledgerId, oldBase, newBase)

        // Safety sweep after the recompute (web parity): any audit problem means
        // the rebuild produced an inconsistent ledger — throw to roll it back.
        let problems = try Audit.run(on: db, ledgerId: ledgerId, checkBalances: true)
        if let first = problems.first {
            throw I18nError("error.ledger.recomputeFailed", ["count": String(problems.count)],
                "recomputeAmountBases audit failed: \(first.code.rawValue) \(first.detail)")
        }
    }

    /// Budgets hold base-currency figures too; they used to keep their numbers, so
    /// a 10,000 USD budget became 10,000 JPY. A budget is a standing limit, not a
    /// dated record, so it converts at the newest rate on file (the far-future
    /// date makes the lookup take it) — deterministic for a given database.
    /// Mirrors the web's `convertBudgetsToBase`.
    static func convertBudgets(_ db: Database, _ ledgerId: String, _ oldBase: String, _ newBase: String) throws {
        if oldBase == newBase { return }
        // Per value, not one rounded rate: convertToBase applies the unrounded rate.
        func conv(_ v: Double?) throws -> Double? { try v.map { try Entries.convertToBase(db, $0, oldBase, newBase, "9999-12-31").amountBase } }
        for b in try Row.fetchAll(db, sql: "SELECT id, amount, saved, carry_forward, rollover_limit, pending_amount FROM budgets WHERE ledger_id = ?",
                                  arguments: [ledgerId]) {
            try db.execute(sql: """
                UPDATE budgets SET amount = ?, saved = ?, carry_forward = ?, rollover_limit = ?, pending_amount = ?,
                       updated_at = datetime('now') WHERE id = ?
                """, arguments: [try conv(b["amount"]), try conv(b["saved"]), try conv(b["carry_forward"]),
                                 try conv(b["rollover_limit"]), try conv(b["pending_amount"]), b["id"] as String])
        }
    }

    private static func isISO3(_ s: String) -> Bool { s.count == 3 && s.allSatisfy { $0.isLetter && $0.isUppercase } }

    static func create(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let id: String; let name: String; let base: String; let color: String?; let tagline: String? }
        let a = try args.to(A.self)
        let id = a.id
        let name = a.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = a.base.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if id.isEmpty { throw I18nError("error.required.id", [:], "id is required") }
        if name.isEmpty { throw I18nError("error.required.name", [:], "Name is required") }
        if !isISO3(base) { throw I18nError("error.ledger.baseISO", [:], "base must be a 3-letter ISO code") }
        if try Int.fetchOne(db, sql: "SELECT 1 FROM ledgers WHERE id = ?", arguments: [id]) != nil {
            throw I18nError("error.ledger.duplicateId", [:], "Ledger id already exists")
        }
        try db.execute(sql: "INSERT INTO ledgers (id, name, base_currency, is_default, color, tagline, created_at, updated_at) VALUES (?, ?, ?, 0, ?, ?, datetime('now'), datetime('now'))",
                       arguments: [id, name, base, a.color, a.tagline])
        try Entries.ensureSystemCategories(db, id)
    }

    static func update(_ db: Database, _ args: Args) throws {
        guard let id = args.idString, !id.isEmpty else { throw I18nError("error.required.id", [:], "id is required") }
        let patch = args.patchObject
        if let nameV = patch["name"], !nameV.isNonEmptyTrimmedString { throw I18nError("error.ledger.nameEmpty", [:], "Name cannot be empty") }
        var sets: [String] = []
        var bind: [DatabaseValueConvertible?] = []
        if let v = patch["name"] { sets.append("name = ?"); bind.append(v.asString?.trimmingCharacters(in: .whitespacesAndNewlines)) }
        if patch.keys.contains("color") { sets.append("color = ?"); bind.append(patch["color"]!.sqlBind) }
        if patch.keys.contains("tagline") { sets.append("tagline = ?"); bind.append(patch["tagline"]!.sqlBind) }
        if sets.isEmpty { return }
        sets.append("updated_at = datetime('now')")
        bind.append(id)
        try db.execute(sql: "UPDATE ledgers SET \(sets.joined(separator: ", ")) WHERE id = ?", arguments: StatementArguments(bind))
    }

    static func setDefault(_ db: Database, _ args: Args) throws {
        guard let id = args.idString, !id.isEmpty else { throw I18nError("error.required.id", [:], "id is required") }
        if try Int.fetchOne(db, sql: "SELECT 1 FROM ledgers WHERE id = ?", arguments: [id]) == nil {
            throw I18nError("error.notFound.ledger", [:], "Ledger not found")
        }
        try db.execute(sql: "UPDATE ledgers SET is_default = 0, updated_at = datetime('now')")
        try db.execute(sql: "UPDATE ledgers SET is_default = 1, updated_at = datetime('now') WHERE id = ?", arguments: [id])
    }

    /// Why this ledger can't be deleted, or nil when it can. A ledger that holds its
    /// half of a transfer to or from another ledger is refused (#874): deleting it
    /// would take its half and leave the other ledger's half naming a partner that
    /// is gone. The way out is to delete each transfer, which removes both halves
    /// (`Transactions.deleteTransaction`). The web refuses the same ledgers
    /// (`assertLedgerDeletable` in frontend/lib/db/core/locked-entries.ts).
    ///
    /// Public so the delete screens can ask before offering the confirmation; the
    /// delete itself asks again, so a screen that doesn't ask is still refused.
    public static func deleteRefusal(_ db: Database, ledgerId: String) throws -> I18nError? {
        // One transfer is one link id; this ledger holds one half of each.
        let count = try Int.fetchOne(db, sql: """
            SELECT COUNT(DISTINCT COALESCE(interledger_link_id, id)) FROM entries
             WHERE ledger_id = ? AND (kind = 'interledger' OR interledger_link_id IS NOT NULL)
            """, arguments: [ledgerId]) ?? 0
        if count == 0 { return nil }
        let name = try String.fetchOne(db, sql: "SELECT name FROM ledgers WHERE id = ?", arguments: [ledgerId]) ?? ledgerId
        let english = count == 1
            ? "\(name) can't be deleted: 1 transfer links it to another ledger. Delete that transfer first. "
              + "Deleting a transfer removes it from both ledgers."
            : "\(name) can't be deleted: \(count) transfers link it to other ledgers. Delete those transfers first. "
              + "Deleting a transfer removes it from both ledgers."
        return I18nError("error.ledger.hasInterledgerTransfers", ["name": name, "count": String(count)], english)
    }

    static func delete(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let id: String }
        let id = try args.to(A.self).id
        if id.isEmpty { throw I18nError("error.required.id", [:], "id is required") }
        guard let wasDefaultInt = try Int.fetchOne(db, sql: "SELECT is_default FROM ledgers WHERE id = ?", arguments: [id]) else {
            throw I18nError("error.notFound.ledger", [:], "Ledger not found")
        }
        let remaining = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ledgers WHERE id != ?", arguments: [id]) ?? 0
        if remaining == 0 { throw I18nError("error.ledger.lastLedger", [:], "Cannot delete the last ledger") }
        if let refusal = try deleteRefusal(db, ledgerId: id) { throw refusal }

        // Explicit child deletes (the web's order; postings/entry_tags cascade off entries).
        for sql in [
            "DELETE FROM entry_attachments WHERE ledger_id = ?", "DELETE FROM entries WHERE ledger_id = ?",
            "DELETE FROM scheduled_templates WHERE ledger_id = ?", "DELETE FROM rules WHERE ledger_id = ?",
            "DELETE FROM holdings WHERE ledger_id = ?", "DELETE FROM budgets WHERE ledger_id = ?",
            "DELETE FROM budget_groups WHERE ledger_id = ?", "DELETE FROM accounts WHERE ledger_id = ?",
            "DELETE FROM account_groups WHERE ledger_id = ?", "DELETE FROM categories WHERE ledger_id = ?",
            "DELETE FROM tags WHERE ledger_id = ?",
        ] { try db.execute(sql: sql, arguments: [id]) }

        if wasDefaultInt == 1 {
            if let next = try String.fetchOne(db, sql: "SELECT id FROM ledgers WHERE id != ? ORDER BY name LIMIT 1", arguments: [id]) {
                try db.execute(sql: "UPDATE ledgers SET is_default = 1, updated_at = datetime('now') WHERE id = ?", arguments: [next])
            }
        }
        try db.execute(sql: "DELETE FROM ledgers WHERE id = ?", arguments: [id])

        // Drop this ledger from the per-ledger display-currency map.
        if let raw = try AppDomain.getAppState(db, "displayCurrencyByLedger"), let data = raw.data(using: .utf8),
           var map = try? JSONDecoder().decode([String: String].self, from: data), map[id] != nil {
            map.removeValue(forKey: id)
            try AppDomain.setAppState(db, "displayCurrencyByLedger", String(data: try JSONEncoder().encode(map), encoding: .utf8) ?? "{}")
        }
        // DEFERRED: attachment-file unlink.
    }
}
