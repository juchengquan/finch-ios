import Foundation
import GRDB

// Transactions domain handlers — port of lib/db/domain/transactions/mutations.ts.
// Full posting-engine coverage: add/update/delete, splits, adjust/reconcile,
// bulk-recategorize, confirm, tags, attachments — all wired to the engine, with
// budget-rollover invalidation (Budgets.invalidateRollover) on the money paths.
// addTransaction and updateTransaction are wrapped in Dedup.wrap so a UNIQUE dedup_hash collision
// surfaces as a friendly I18nError (web parity: _shared/with-dedup-message.ts).
public enum Transactions {

    /// The handlers this domain currently contributes to the chokepoint registry.
    public static let handlers: [ActionName: Apply.Handler] = [
        .addTransaction: addTransaction,
        .adjustAccountBalance: adjustAccountBalance,
        .updateTransaction: { db, args in try Dedup.wrap { try updateTransaction(db, args) } },
        .deleteTransaction: deleteTransaction,
        .setCleared: setCleared,
        .setReviewed: setReviewed,
        .markAllReviewed: markAllReviewed,
        .confirmAllPending: confirmAllPending,
        .setTransactionTags: setTransactionTags,
        .bulkRecategorize: bulkRecategorize,
        .confirmTransaction: confirmTransaction,
        .confirmPendingWithMerchant: confirmPendingWithMerchant,
        .removeAttachment: removeAttachment,
        .setEntryAttachment: setEntryAttachment,
        .reconcileAccount: reconcileAccount,
        .setTransactionSplits: setTransactionSplits,
    ]

    // MARK: setTransactionSplits — verbatim port of the web's per-split base
    // allocation (sign × ratio, last leg absorbs the signed remainder); any
    // residue lands on the fx leg via appendResidue, exactly like the web. The
    // write-parity oracle confirms the match.
    static func setTransactionSplits(_ db: Database, _ args: Args) throws {
        struct Split: Decodable { let categoryId: String?; let amount: Double; let description: String? }
        struct A: Decodable { let id: String; let splits: [Split]? }
        let a = try args.to(A.self)
        let splits = a.splits ?? []
        guard let ref = try Entries.resolveEntryRef(db, a.id) else { return }
        let entryId = ref.entryId
        // A purchase paid from several accounts carries one category leg by design, and
        // the rebuild below reads a single account leg (LIMIT 1) — running it here would
        // drop every other payment silently, leaving a balanced entry that no trigger and
        // no audit rule flags. Refuse instead.
        let acctLegCount = try Int.fetchOne(db, sql:
            "SELECT COUNT(*) FROM postings WHERE entry_id = ? AND account_id IS NOT NULL",
            arguments: [entryId]) ?? 0
        //
        // The message points at the grid, which is the thing the user actually
        // wants. It used to read "a purchase paid from several accounts takes a
        // single category" — true when written, false once the grid shipped, and
        // shown on the very screen where someone is doing what it calls
        // impossible. The GUARD stays: this action rebuilds from one account leg
        // and cannot express a grid. Only the wording was wrong.
        //
        // The web keeps the old sentence deliberately: it has no grid, so there
        // the original wording is still true and pointing at one would be a lie.
        if acctLegCount > 1 {
            throw I18nError("error.split.multiAccount", [:],
                            "Use the grid to split by both account and category")
        }
        guard let acct = try Row.fetchOne(db, sql: "SELECT id, account_id, amount, amount_base, exchange_rate, memo, orig_amount, orig_currency, cleared_at FROM postings WHERE entry_id = ? AND account_id IS NOT NULL LIMIT 1", arguments: [entryId]) else { return }
        let acctBase: Double = acct["amount_base"]
        var legs: [Entries.Leg] = [.account(Entries.AccountLeg(
            accountId: acct["account_id"], amount: acct["amount"], amountBase: acctBase,
            exchangeRate: (acct["exchange_rate"] as Double?) ?? 1, memo: acct["memo"], id: acct["id"],
            origAmount: acct["orig_amount"], origCurrency: acct["orig_currency"], clearedAt: acct["cleared_at"]))]
        if splits.isEmpty {
            legs.append(.category(Entries.CategoryLeg(categoryId: nil, amountBase: -acctBase)))
        } else {
            if splits.count == 1 { throw I18nError("error.split.minTwo", [:], "Splits require at least two rows") }
            let totalBase = abs(acctBase)
            let splitTotal = splits.reduce(0.0) { $0 + abs($1.amount) }
            // Half the ledger base's smallest unit per split (#758) — the splits
            // and the total are base amounts.
            let base = try String.fetchOne(db, sql: "SELECT l.base_currency FROM ledgers l JOIN entries e ON e.ledger_id = l.id WHERE e.id = ?",
                                           arguments: [entryId]) ?? "USD"
            let tolerance = Currencies.halfMinorUnit(for: base)
            if splitTotal > 0 && abs(splitTotal - totalBase) > tolerance * Double(splits.count) {
                throw I18nError("error.split.sumMismatch", [:], "Split amounts must sum to the transaction total")
            }
            let baseRatio = splitTotal > 0 ? totalBase / splitTotal : 1
            let sign: Double = acctBase > 0 ? 1 : (acctBase < 0 ? -1 : 0)
            var usedBase = 0.0
            for (i, sp) in splits.enumerated() {
                let isLast = i == splits.count - 1
                // Last leg absorbs the remainder so the category legs sum to
                // -acctBase (zero fx residue). It must be -(acctBase + usedBase),
                // NOT acctBase + usedBase — the latter flips the sign and leaves a
                // phantom residue (bug shared with the web; fixed in both, 2026-06-14).
                // Taken exactly, not rounded: the account leg keeps its stored base
                // verbatim (#42), and rounding the remainder would leave a legacy
                // row's sub-yen difference to be booked as a new fx leg.
                let spBase = isLast ? Currencies.roundSum(-(acctBase + usedBase))
                                    : Currencies.roundToMinorUnits(-abs(sp.amount) * baseRatio * sign, for: base)
                if !isLast { usedBase += spBase }
                legs.append(.category(Entries.CategoryLeg(categoryId: sp.categoryId, amountBase: spBase, memo: sp.description)))
            }
        }
        var ep = Entries.EntryPatch()
        ep.legs = .set(legs)
        let before = try Budgets.touches(db, [entryId])
        try Entries.rebuildEntry(db, entryId, ep)
        try Budgets.invalidateRollover(db, before + Budgets.touches(db, [entryId]))
    }

    // MARK: reconcileAccount

    /// Stamp the reconcile checkpoint; optionally post a reconcile adjustment for
    /// the gap between the statement balance and the cleared (confirmed + cleared)
    /// posting sum, marking that adjustment cleared.
    static func reconcileAccount(_ db: Database, _ args: Args) throws {
        struct A: Decodable {
            let accountId: String; let statementBalance: Double
            let statementDate: String?; let statementTime: String?; let postAdjustment: Bool?
        }
        let a = try args.to(A.self)
        if !a.statementBalance.isFinite { throw I18nError("error.reconcile.statementBalance", [:], "Statement balance is required") }
        let statementDate = a.statementDate ?? String(ISO8601DateFormatter().string(from: Date()).prefix(10))
        // The moment the statement was cut. "00:00" is midnight, which is what a
        // date-only checkpoint already means — normalised to nil so the stored
        // value stays byte-identical for everyone who never sets a time.
        let statementTime: String? = {
            guard let t = a.statementTime, !t.isEmpty, t != "00:00" else { return nil }
            return t
        }()
        if let t = statementTime, !isHM(t) {
            throw I18nError("error.reconcile.timeFormat", [:], "statementTime must be HH:mm")
        }
        if a.postAdjustment == true {
            guard let acct = try Row.fetchOne(db, sql: "SELECT ledger_id, currency FROM accounts WHERE id = ?", arguments: [a.accountId]) else {
                throw I18nError("error.notFound.account", [:], "Account not found")
            }
            let ledgerId: String = acct["ledger_id"]
            let accountCurrency: String = acct["currency"]
            // The gap is stored, so it is rounded to the account currency's own
            // precision (#926); the cleared sum only loses its float dust.
            let cleared = Currencies.roundSum(try Double.fetchOne(db, sql: """
                SELECT COALESCE(SUM(p.amount), 0) FROM postings p JOIN entries e ON e.id = p.entry_id
                 WHERE p.account_id = ? AND e.status = 'confirmed' AND p.cleared_at IS NOT NULL
                """, arguments: [a.accountId]) ?? 0)
            let delta = Currencies.roundToMinorUnits(a.statementBalance - cleared, for: accountCurrency)
            // The adjustment is dated to the statement, so it is timed to it too —
            // without a time it sinks to the bottom of that day's feed, below
            // transactions it was posted to account for. The gap is in the account's
            // currency, so it counts once it reaches half that currency's smallest
            // unit (#758): a yen account carrying a sub-yen remainder from a
            // converted purchase is not off its statement.
            if abs(delta) >= Currencies.halfMinorUnit(for: accountCurrency), let adjEntryId = try Entries.postAdjustment(db, ledgerId: ledgerId, accountId: a.accountId, delta: delta, date: statementDate, time: statementTime, source: "reconcile") {
                try db.execute(sql: "UPDATE postings SET cleared_at = datetime('now') WHERE entry_id = ? AND account_id IS NOT NULL", arguments: [adjEntryId])
            }
        }
        // The column is `_at`, a moment: it carries the time when there is one. Every
        // reader already takes `prefix(10)`, so a date-only checkpoint is unchanged
        // and a timed one degrades to the same date everywhere it is read as a day.
        let checkpoint = statementTime.map { "\(statementDate) \($0)" } ?? statementDate
        try db.execute(sql: "UPDATE accounts SET last_reconciled_at = ?, last_reconciled_balance = ?, updated_at = datetime('now') WHERE id = ?",
                       arguments: [checkpoint, a.statementBalance, a.accountId])
    }

    // MARK: removeAttachment

    /// Drop an attachment row. The on-disk file unlink is the app's job
    /// (FinchStore.removeAttachment) — the engine owns only the row, mirroring
    /// the web split where the route handler deletes the file.
    static func removeAttachment(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let id: String }
        try db.execute(sql: "DELETE FROM entry_attachments WHERE id = ?", arguments: [try args.to(A.self).id])
    }

    // MARK: setEntryAttachment (Phase 6.5 — the 75th action, native-only)

    /// Record an attachment row for an entry. NATIVE-ONLY: the web adds
    /// attachments via the multipart `POST /api/attachments` route (file write +
    /// row insert server-side); the native app has no HTTP server, so it stages
    /// the file (Share Extension / PhotosPicker) and then dispatches this to
    /// record the row. Arg names echo the `entry_attachments` columns. The
    /// ledger is derived from the entry when omitted.
    static func setEntryAttachment(_ db: Database, _ args: Args) throws {
        struct A: Decodable {
            let id: String?; let ledgerId: String?; let entryId: String; let kind: String
            let relPath: String; let mimeType: String; let byteSize: Double
            let sha256: String; let originalFilename: String?
        }
        let a = try args.to(A.self)
        if !["image", "pdf"].contains(a.kind) {
            throw I18nError("error.attachment.kind", [:], "Attachment kind must be image or pdf")
        }
        // entryId may be an entries.id OR a client Tx id (account-posting id) —
        // resolveEntryRef handles both (like deleteTransaction / setCleared).
        guard let entryId = try Entries.resolveEntryRef(db, a.entryId)?.entryId else {
            throw I18nError("error.notFound.entry", [:], "Entry not found")
        }
        guard let ledgerId = try a.ledgerId ?? String.fetchOne(db,
            sql: "SELECT ledger_id FROM entries WHERE id = ?", arguments: [entryId]) else {
            throw I18nError("error.notFound.entry", [:], "Entry not found")
        }
        let id = a.id ?? Entries.newId("att")
        try db.execute(sql: """
            INSERT INTO entry_attachments (id, ledger_id, entry_id, kind, rel_path, mime_type,
                byte_size, sha256, original_filename, created_at, updated_at)
            VALUES (?,?,?,?,?,?,?,?,?,datetime('now'),datetime('now'))
            """, arguments: [id, ledgerId, entryId, a.kind, a.relPath, a.mimeType,
                             Int(a.byteSize), a.sha256, a.originalFilename])
    }

    // MARK: confirm

    private static func recomputeEntryAccounts(_ db: Database, _ entryId: String) throws {
        for acct in try String.fetchAll(db, sql: "SELECT DISTINCT account_id FROM postings WHERE entry_id = ? AND account_id IS NOT NULL", arguments: [entryId]) {
            try Entries.recomputeAccountFromPostings(db, acct)
        }
    }

    /// Confirm an entry and, when it is half of a transfer between ledgers, the other
    /// half too (finch#1044): confirming one alone takes the money out of one ledger
    /// without it arriving in the other. Only pending halves change: one already
    /// confirmed keeps its `confirmed_at`, and a missing one is no error. The accounts of
    /// both ledgers are recomputed. Here, at the chokepoint, so every path that confirms
    /// a row (swipe, bulk bar, reconcile, a notification) gets it. Mirrors the web's
    /// `confirmWithLinkedHalf`.
    private static func confirmWithLinkedHalf(_ db: Database, _ entryId: String, at confirmedAt: String) throws {
        let pair = try Interledger.pair(db, entryId)
        for id in pair.isEmpty ? [entryId] : pair {
            try db.execute(sql: "UPDATE entries SET status = 'confirmed', confirmed_at = ?, updated_at = datetime('now') WHERE id = ? AND status = 'pending'",
                           arguments: [confirmedAt, id])
            try recomputeEntryAccounts(db, id)
        }
    }

    static func confirmTransaction(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let id: String }
        guard let ref = try Entries.resolveEntryRef(db, try args.to(A.self).id) else { return }
        try confirmWithLinkedHalf(db, ref.entryId, at: ISO8601DateFormatter().string(from: Date()))
        // A budget period that closed without this transaction counts it from now on.
        try Budgets.invalidateForEntries(db, [ref.entryId])
    }

    /// Half of a transfer between ledgers confirms with its other half; the merchant
    /// goes on this entry only.
    static func confirmPendingWithMerchant(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let id: String; let counterpartyId: String?; let newCounterpartyName: String? }
        let a = try args.to(A.self)
        guard let ref = try Entries.resolveEntryRef(db, a.id) else { return }
        guard let row = try Row.fetchOne(db, sql: "SELECT description FROM entries WHERE id = ?", arguments: [ref.entryId]) else { return }
        var counterpartyId: String?
        var description: String = row["description"] ?? ""
        if let cpId = a.counterpartyId {
            if let cp = try Row.fetchOne(db, sql: "SELECT name FROM counterparties WHERE id = ?", arguments: [cpId]) {
                counterpartyId = cpId
                description = cp["name"]
            }
        } else if let newName = a.newCounterpartyName?.trimmingCharacters(in: .whitespacesAndNewlines), !newName.isEmpty {
            let newCpId = Entries.newId("cp")
            try db.execute(sql: "INSERT INTO counterparties (id,name,is_verified,created_at,updated_at) VALUES (?,?,0,datetime('now'),datetime('now'))",
                           arguments: [newCpId, newName])
            counterpartyId = newCpId
            description = newName
        }
        let confirmedAt = ISO8601DateFormatter().string(from: Date())
        // COALESCE: with no merchant chosen the row keeps the link it has, as on the web.
        try db.execute(sql: "UPDATE entries SET status = 'confirmed', confirmed_at = ?, counterparty_id = COALESCE(?, counterparty_id), description = ?, updated_at = datetime('now') WHERE id = ? AND status = 'pending'",
                       arguments: [confirmedAt, counterpartyId, description, ref.entryId])
        // The other half, and the balances of both.
        try confirmWithLinkedHalf(db, ref.entryId, at: confirmedAt)
        try Budgets.invalidateForEntries(db, [ref.entryId])
    }


    // MARK: addTransaction (same-currency path → postSimple)

    struct AddInput: Decodable {
        let ledgerId: String
        /// Single-account form. Optional only because `accounts` may carry the
        /// payment sources instead; exactly one of the two must be present.
        let accountId: String?
        /// Split tender: the same purchase paid from several accounts. Each share's
        /// `amount` is in that account's own currency and they must total `amount`.
        let accounts: [AccountShare]?
        let amount: Double
        let amountBase: Double?
        let currency: String?
        let merchant: String
        let categoryId: String?
        let date: String
        let time: String?
        let note: String?
        let status: String?
        let kind: String?
        let refundedTransactionId: String?
        let counterpartyId: String?
        let skipRules: Bool?
        let tagIds: [String]?
        let sourceTemplateId: String?
        let occurrenceDate: String?
        /// The user saw the possible-duplicate prompt and chose "Add anyway".
        /// Absent/false everywhere else, so the double-submit backstop is
        /// unchanged for ordinary saves — see `Entries.NewEntry.allowDuplicate`.
        let allowDuplicate: Bool?

        struct AccountShare: Decodable {
            let accountId: String
            let amount: Double
        }
    }

    /// Write ONE transaction from a single programmatic caller — a CSV import row,
    /// a Siri intent, the Watch, the share extension, a seed. Create-only.
    ///
    /// **Not the command a screen should use.** `saveTransaction` carries a whole
    /// purchase (header, legs, tags, merchant) in one write, so a part-way failure
    /// cannot leave the ledger half-updated; use that wherever one confirm spans
    /// several things. Both exist deliberately and neither is deprecated.
    ///
    /// **The two read amounts differently, which is why neither wraps the other.**
    /// Here a split's shares are each in THEIR OWN account's currency;
    /// `saveTransaction`'s cells are in the purchase's. Converting between them
    /// round-trips through base and can miss cent equality — see the tolerance
    /// note in the split-tender branch below. What they DO share is `postEntry`,
    /// which owns balancing, the FX residue, rules and shape validation.
    static func addTransaction(_ db: Database, _ args: Args) throws {
        _ = try addTransactionReturningId(db, args)
    }

    /// `cleared: true` marks the new row's account leg(s) cleared in the same
    /// write (the web's reconcile "add a missing transaction"). Mirrors the web.
    private struct ClearedFlag: Decodable { let cleared: Bool? }
    private static func markClearedIfAsked(_ db: Database, _ args: Args, entryId: String) throws {
        guard (try? args.to(ClearedFlag.self))?.cleared == true else { return }
        try db.execute(sql: "UPDATE postings SET cleared_at = datetime('now') WHERE entry_id = ? AND account_id IS NOT NULL",
                       arguments: [entryId])
    }

    /// Like `addTransaction` but returns the new entry id (so callers can attach
    /// a receipt). Tags in `tagIds` are written in the same transaction.
    @discardableResult
    static func addTransactionReturningId(_ db: Database, _ args: Args) throws -> String {
        let entryId = try addTransactionUnmarked(db, args)
        try markClearedIfAsked(db, args, entryId: entryId)
        return entryId
    }

    /// The entry of the purchase a refund is for, named by a `Tx.id` (an account
    /// posting) or an entry id; nil means no link. A purchase that isn't there any
    /// more is refused, or the refund would be saved without its link; so is one of
    /// `refund`, the entries being saved. The web's `purchaseEntryId`.
    static func purchaseEntryId(_ db: Database, _ id: String?, refund: [String] = []) throws -> String? {
        guard let id else { return nil }
        guard let entryId = try Entries.resolveEntryRef(db, id)?.entryId else {
            throw I18nError("error.refund.purchaseGone", [:], "The purchase this refunds is not there any more")
        }
        if refund.contains(entryId) {
            throw I18nError("error.refund.ofItself", [:], "A transaction can't be the refund of itself")
        }
        return entryId
    }

    private static func addTransactionUnmarked(_ db: Database, _ args: Args) throws -> String {
      try Dedup.wrap {
        let a = try args.to(AddInput.self)
        let refundedEntryId = try purchaseEntryId(db, a.refundedTransactionId)
        // Merchants are global — no cross-ledger counterparty guard.
        let counterpartyId = a.counterpartyId
        let kind = a.kind.flatMap(Entries.Kind.init(rawValue:)) ?? (a.amount > 0 ? Entries.Kind.income : .expense)

        // Split tender: one purchase, several payment sources -> ONE entry with an
        // account leg per source plus a single auto-balanced category leg. Rejected
        // if the shares don't total the stated amount, so a typo cannot silently
        // post a different purchase than the one on screen.
        if let shares = a.accounts, shares.count >= 2 {
            // Each share is in ITS OWN account's currency, so the shares and the stated
            // amount only become comparable in the ledger base. A raw sum would add
            // incomparable units the moment two accounts hold different currencies —
            // which is supported. A same-currency split converts at one rate and still
            // reconciles exactly, within the tolerance the double rounding needs.
            let base = try String.fetchOne(db, sql: "SELECT base_currency FROM ledgers WHERE id = ?", arguments: [a.ledgerId]) ?? "USD"
            var totalBase = 0.0
            for s in shares {
                guard let ccy = try String.fetchOne(db, sql: "SELECT currency FROM accounts WHERE id = ?", arguments: [s.accountId]) else {
                    throw I18nError("error.notFound.account", [:], "Account not found")
                }
                totalBase += try Entries.convertToBase(db, s.amount, ccy, base, a.date).amountBase
            }
            // With no single account there is no account currency to default to, so an
            // omitted `currency` means the amount is already in the ledger base. The Add
            // sheet sends `currency` explicitly for a split.
            let statedCurrency = a.currency ?? base
            let statedBase = try Entries.convertToBase(db, a.amount, statedCurrency, base, a.date).amountBase
            // totalBase and statedBase are N+1 figures (N shares + the stated total), each
            // allowed half the base currency's smallest unit (#758). That holds for a
            // converted figure too: convertToBase rounds it to the base currency's own
            // precision (#926), so it is at most half that unit out. (It used to round to
            // the cent whatever the base, and a converted figure kept a half-cent
            // allowance even in a dinar ledger: #758's decision 1, no longer needed.)
            let perFigure = Currencies.halfMinorUnit(for: base)
            guard abs(totalBase - statedBase) < perFigure * Double(shares.count + 1) else {
                // Rounded with the engine's rule first, so both engines print the same digits.
                let digits = Currencies.minorUnits(for: base)
                let total = String(format: "%.\(digits)f", Entries.roundTo(totalBase, digits))
                let stated = String(format: "%.\(digits)f", Entries.roundTo(statedBase, digits))
                throw I18nError("error.split.accountsMismatch", ["total": total, "amount": stated],
                                "The account amounts add up to \(total), not \(stated)")
            }
            let eid = try Entries.postEntry(db, Entries.NewEntry(
                ledgerId: a.ledgerId, date: a.date, time: a.time, description: a.merchant, kind: kind,
                status: a.status.flatMap(Entries.Status.init(rawValue:)),
                legs: shares.map { .account(Entries.AccountLeg(accountId: $0.accountId, amount: $0.amount)) },
                autoBalance: .category(a.categoryId),
                notes: (a.note?.isEmpty ?? true) ? nil : a.note,
                counterpartyId: counterpartyId, refundedEntryId: refundedEntryId,
                sourceTemplateId: a.sourceTemplateId, occurrenceDate: a.occurrenceDate,
                skipRules: a.skipRules ?? false, allowDuplicate: a.allowDuplicate ?? false))
            try Budgets.invalidateForEntries(db, [eid])
            try insertTags(db, entryId: eid, tagIds: a.tagIds)
            return eid
        }

        guard let singleAccountId = a.accountId else {
            throw I18nError("error.split.noAccount", [:], "A transaction needs an account")
        }

        let acctCcy = try String.fetchOne(db, sql: "SELECT currency FROM accounts WHERE id = ?", arguments: [singleAccountId]) ?? "USD"
        let inputCcy = a.currency ?? acctCcy
        if inputCcy != acctCcy {
            // Foreign-currency entry (web qAddTransaction §5.2): convert the
            // entered amount native → account currency → ledger base, carrying
            // orig_amount/orig_currency for display. One account leg + auto-balance.
            let base = try String.fetchOne(db, sql: "SELECT base_currency FROM ledgers WHERE id = ?", arguments: [a.ledgerId]) ?? acctCcy
            let toAcct = try Entries.convertToBase(db, a.amount, inputCcy, acctCcy, a.date)
            let toBase = try Entries.convertToBase(db, toAcct.amountBase, acctCcy, base, a.date)
            let eid = try Entries.postEntry(db, Entries.NewEntry(
                ledgerId: a.ledgerId, date: a.date, time: a.time, description: a.merchant, kind: kind,
                status: a.status.flatMap(Entries.Status.init(rawValue:)),
                legs: [.account(Entries.AccountLeg(accountId: singleAccountId, amount: toAcct.amountBase,
                    amountBase: toBase.amountBase, exchangeRate: toBase.rate,
                    origAmount: a.amount, origCurrency: inputCcy))],
                autoBalance: .category(a.categoryId),
                notes: (a.note?.isEmpty ?? true) ? nil : a.note,
                counterpartyId: counterpartyId, refundedEntryId: refundedEntryId,
                sourceTemplateId: a.sourceTemplateId, occurrenceDate: a.occurrenceDate,
                skipRules: a.skipRules ?? false, allowDuplicate: a.allowDuplicate ?? false))
            try Budgets.invalidateForEntries(db, [eid])
            try insertTags(db, entryId: eid, tagIds: a.tagIds)
            return eid
        }

        let eid = try Entries.postSimple(db, .init(
            ledgerId: a.ledgerId, accountId: singleAccountId, amount: a.amount, date: a.date,
            description: a.merchant, categoryId: a.categoryId, kind: kind, time: a.time,
            notes: (a.note?.isEmpty ?? true) ? nil : a.note,
            status: a.status.flatMap(Entries.Status.init(rawValue:)),
            counterpartyId: counterpartyId, skipRules: a.skipRules ?? false,
            sourceTemplateId: a.sourceTemplateId, occurrenceDate: a.occurrenceDate,
            refundedEntryId: refundedEntryId, allowDuplicate: a.allowDuplicate ?? false))
        try Budgets.invalidateForEntries(db, [eid])
        try insertTags(db, entryId: eid, tagIds: a.tagIds)
        return eid
      }
    }

    private static func insertTags(_ db: Database, entryId: String, tagIds: [String]?) throws {
        for tagId in (tagIds ?? []) {
            try db.execute(sql: "INSERT OR IGNORE INTO entry_tags (entry_id, tag_id) VALUES (?, ?)", arguments: [entryId, tagId])
        }
    }

    // MARK: adjustAccountBalance (→ postAdjustment)

    struct AdjustArgs: Decodable { let accountId: String; let targetBalance: Double; let date: String?; let time: String?; let note: String?; let source: String? }
    static func adjustAccountBalance(_ db: Database, _ args: Args) throws {
        let a = try args.to(AdjustArgs.self)
        guard a.targetBalance.isFinite else { throw I18nError("error.adjust.targetRequired", [:], "Enter a target balance") }
        guard let acct = try Row.fetchOne(db, sql: "SELECT ledger_id, currency, current_balance FROM accounts WHERE id = ?", arguments: [a.accountId]) else {
            throw I18nError("error.notFound.account", [:], "Account not found")
        }
        let ledgerId: String = acct["ledger_id"]
        let current: Double = acct["current_balance"]
        // In the account's currency, to its own precision (#926).
        let delta = Currencies.roundToMinorUnits(a.targetBalance - current, for: acct["currency"] as String)
        let date = a.date ?? String(ISO8601DateFormatter().string(from: Date()).prefix(10))
        try Entries.postAdjustment(db, ledgerId: ledgerId, accountId: a.accountId, delta: delta,
                                   date: date, time: a.time, note: a.note, source: a.source == "reconcile" ? "reconcile" : "manual")
    }

    // MARK: deleteTransaction (→ resolveEntryRef + deleteEntry)

    struct IdArg: Decodable { let id: String }
    static func deleteTransaction(_ db: Database, _ args: Args) throws {
        let a = try args.to(IdArg.self)
        guard let ref = try Entries.resolveEntryRef(db, a.id) else { return }
        // A cross-ledger half is never independently valid: the survivor would
        // claim money arrived from — or vanished into — nowhere, and its book
        // would stop being true. Guard it HERE, at the chokepoint, so that every
        // delete path (swipe, context menu, edit sheet, bulk bar) is safe rather
        // than each one remembering. The same rule makes `Ledgers.delete` refuse a
        // ledger that holds a half: that delete would take one half and leave the
        // other. Note the contrast with a grid's rows two lines down: those ARE
        // independently valid, so they survive on purpose.
        if let link = try String.fetchOne(db, sql:
            "SELECT interledger_link_id FROM entries WHERE id = ?", arguments: [ref.entryId]) {
            for half in try String.fetchAll(db, sql:
                "SELECT id FROM entries WHERE interledger_link_id = ?", arguments: [link]) {
                try Entries.deleteEntry(db, half)
            }
            return
        }
        // Deleting takes what you pointed at (Decision 19) — a grid's rows are
        // independently valid transactions, so the others survive. What must NOT
        // survive is a lone transaction still claiming to be part of a group, so
        // note the group now and clear it below if only one member is left.
        let groupId = try String.fetchOne(db, sql: "SELECT group_id FROM entries WHERE id = ?",
                                          arguments: [ref.entryId])
        defer { try? Self.clearGroupIfAlone(db, groupId) }
        let touched = try Budgets.touches(db, [ref.entryId])   // read before the cascade delete
        try Entries.deleteEntry(db, ref.entryId)
        try Budgets.invalidateRollover(db, touched)
        // Attachment on-disk file cleanup is handled app-side (the engine is
        // filesystem-agnostic): FinchStore unlinks files for deleted entries.
    }

    /// A group of one is not a group (Decision 20). Enforced at write time rather
    /// than by the audit: `Audit.Code` is documented as the web's exact ten-code
    /// union, so an eleventh would be a wire-format change.
    static func clearGroupIfAlone(_ db: Database, _ groupId: String?) throws {
        guard let groupId else { return }
        let remaining = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM entries WHERE group_id = ?",
                                         arguments: [groupId]) ?? 0
        if remaining <= 1 {
            try db.execute(sql: "UPDATE entries SET group_id = NULL WHERE group_id = ?", arguments: [groupId])
        }
    }

    // MARK: updateTransaction (header-only path → rebuildEntry)

    /// Reads the patch via JSONValue to honor key-presence (present-null = clear,
    /// absent = keep). Header-only edits go straight to rebuildEntry; money edits
    /// (amount/currency/account/category) reconstruct the legs with re-locked
    /// conversion (incl. the §5.2 foreign-currency two-step), preserving orig_*,
    /// cleared_at and memo — a verbatim port of the web's qUpdateTransaction.
    ///
    /// A `status` on half of a transfer between ledgers goes to the other half too
    /// (finch#1044), so "Set pending" undoes "Confirm" in both ledgers. Every other
    /// field changes only the entry named. Native-only: the web refuses this edit of a
    /// half (`error.interledger.editAsPair`).
    static func updateTransaction(_ db: Database, _ args: Args) throws {
        // Resolved before the edit, which may rebuild the posting the id names.
        var entryId: String?
        if case .string(let id)? = args.values["id"] { entryId = try Entries.resolveEntryRef(db, id)?.entryId }
        let half = try entryId.flatMap { id in
            try String.fetchOne(db, sql: "SELECT kind FROM entries WHERE id = ?", arguments: [id]) == "interledger" ? id : nil
        }
        // The budgets it counted in before the edit as well as after: moved off a
        // category, or to another date, it leaves the old budget's carry-over wrong
        // otherwise.
        let edited = entryId.map { [$0] } ?? []
        let before = try Budgets.touches(db, edited)
        try updateEntry(db, args)
        try Budgets.invalidateRollover(db, before + Budgets.touches(db, edited))
        guard let half, case .object(let patch)? = args.values["patch"], case .string(let status)? = patch["status"] else { return }
        switch Entries.Status(rawValue: status) {
        case .confirmed?:
            try confirmWithLinkedHalf(db, half, at: ISO8601DateFormatter().string(from: Date()))
        case .pending?:
            for id in try Interledger.pair(db, half) {
                try db.execute(sql: "UPDATE entries SET status = 'pending', confirmed_at = NULL, updated_at = datetime('now') WHERE id = ? AND status = 'confirmed'",
                               arguments: [id])
                try recomputeEntryAccounts(db, id)
            }
        case nil: break
        }
    }

    private static func updateEntry(_ db: Database, _ args: Args) throws {
        guard case .string(let id)? = args.values["id"] else {
            throw I18nError("error.invalidArgs", [:], "updateTransaction requires an id")
        }
        guard case .object(let patch)? = args.values["patch"] else { return }
        guard let ref = try Entries.resolveEntryRef(db, id) else { return }
        let entryId = ref.entryId
        func strOrNil(_ v: JSONValue?) -> String? { if case .string(let s)? = v { return s }; return nil }
        func has(_ k: String) -> Bool { patch.keys.contains(k) }

        let oldLegs = try Row.fetchAll(db, sql: "SELECT * FROM postings WHERE entry_id = ? ORDER BY sort_order", arguments: [entryId])
        let acctLegs = oldLegs.filter { ($0["account_id"] as String?) != nil }
        let touchesMoney = has("amount") || has("category") || has("account") || has("currency") || has("kind")
        // More than one account leg no longer means "transfer" — a purchase paid from
        // several accounts has them too. Both still take header-only patches, because a
        // money patch carries ONE account and ONE amount and cannot say which leg it
        // means. They get different messages: sending someone who split a purchase to
        // the Transfers screen is nonsense.
        if acctLegs.count > 1 && touchesMoney {
            let entryKind = try String.fetchOne(db, sql: "SELECT kind FROM entries WHERE id = ?", arguments: [entryId]) ?? ""
            if entryKind == "transfer" {
                throw I18nError("error.tx.transferLegEdit", [:], "Edit transfers from the Transfers screen")
            }
            throw I18nError("error.tx.splitLegEdit", [:],
                            "Delete and re-add this purchase to change how it was paid")
        }
        let ledgerId = try String.fetchOne(db, sql: "SELECT ledger_id FROM entries WHERE id = ?", arguments: [entryId]) ?? ""

        // Header fields (shared by both paths).
        var ep = Entries.EntryPatch()
        if case .string(let s)? = patch["date"] { ep.date = .set(s) }
        if has("time") { ep.time = .set(strOrNil(patch["time"])) }
        if case .string(let s)? = patch["merchant"] {
            ep.description = .set(s)
            ep.counterpartyId = .set(try Entries.resolveCounterpartyIdByName(db, s))
        }
        if has("note") { ep.notes = .set(strOrNil(patch["note"])) }
        if case .string(let s)? = patch["kind"], let k = Entries.Kind(rawValue: s) { ep.kind = .set(k) }
        if has("refundedTransactionId") {
            ep.refundedEntryId = .set(try purchaseEntryId(db, strOrNil(patch["refundedTransactionId"]), refund: [entryId]))
        }
        if case .string(let s)? = patch["status"], let st = Entries.Status(rawValue: s) { ep.status = .set(st) }

        let rebuildLegs = has("amount") || has("currency") || has("account") || has("category")
        guard rebuildLegs, let oldAcct = acctLegs.first else {
            try Entries.rebuildEntry(db, entryId, ep); return
        }

        // --- Legs rebuild with re-locked conversion (web §5.2). ---
        let base = try String.fetchOne(db, sql: "SELECT base_currency FROM ledgers WHERE id = ?", arguments: [ledgerId]) ?? "USD"
        let oldAcctCcy: String = oldAcct["currency"]
        let newAccountId = strOrNil(patch["account"]) ?? (oldAcct["account_id"] as String)
        let newAcctCcy = try String.fetchOne(db, sql: "SELECT currency FROM accounts WHERE id = ?", arguments: [newAccountId]) ?? oldAcctCcy
        let curDate = try String.fetchOne(db, sql: "SELECT date FROM entries WHERE id = ?", arguments: [entryId]) ?? ""
        let nativeTyped: Double = patch["amount"]?.asDouble ?? (oldAcct["amount"] as Double)
        let patchCcy = strOrNil(patch["currency"]) ?? (has("account") ? newAcctCcy : oldAcctCcy)
        let willRelock = has("amount") || has("currency") || has("date") || has("account")
        let effectiveDate = strOrNil(patch["date"]) ?? curDate

        var nativeAmount: Double, amountBase: Double, rate: Double
        var origAmount: Double?, origCurrency: String?
        if willRelock && patchCcy != newAcctCcy {
            let toAcct = try Entries.convertToBase(db, nativeTyped, patchCcy, newAcctCcy, effectiveDate)
            let toBase = try Entries.convertToBase(db, toAcct.amountBase, newAcctCcy, base, effectiveDate)
            nativeAmount = toAcct.amountBase; amountBase = toBase.amountBase; rate = toBase.rate
            origAmount = nativeTyped; origCurrency = patchCcy
        } else if willRelock {
            let conv = try Entries.convertToBase(db, nativeTyped, patchCcy, base, effectiveDate)
            nativeAmount = nativeTyped; amountBase = conv.amountBase; rate = conv.rate
            // An edited amount or currency is now in the account's currency: the
            // old orig_* pair described the replaced figure, so clear it rather
            // than carrying stale data over. A date-only re-lock (or an account
            // move without a money patch) keeps the typed figure, which is still
            // what was entered. Mirrors the web's updateTransaction.
            if has("amount") || has("currency") {
                origAmount = nil; origCurrency = nil
            } else {
                origAmount = oldAcct["orig_amount"]; origCurrency = oldAcct["orig_currency"]
            }
        } else {
            nativeAmount = nativeTyped; amountBase = oldAcct["amount_base"]; rate = oldAcct["exchange_rate"]
            origAmount = oldAcct["orig_amount"]; origCurrency = oldAcct["orig_currency"]
        }

        // The category legs, less the fx rounding leg a base change can leave: that is
        // a residue, not a category. Counted, it made a plain purchase read as a split,
        // and a split ignores a category patch — so the edit did nothing.
        let fxCat = try String.fetchOne(db, sql: "SELECT id FROM categories WHERE ledger_id = ? AND system = 'fx'", arguments: [ledgerId])
        let plainCatLegs = oldLegs.filter {
            ($0["account_id"] as String?) == nil && (fxCat == nil || ($0["category_id"] as String?) != fxCat)
        }
        let acctLeg = Entries.AccountLeg(accountId: newAccountId, amount: nativeAmount, amountBase: amountBase,
            exchangeRate: rate, memo: oldAcct["memo"], id: oldAcct["id"],
            origAmount: origAmount, origCurrency: origCurrency, clearedAt: oldAcct["cleared_at"])

        // A split (≥2 category legs) keeps its categories through any money patch:
        // a category patch is ignored, as before, and a new amount, currency,
        // account or date re-scales every category leg in proportion. An
        // amount-only patch used to rebuild it as ONE category leg (food 60 + rent
        // 40, edited to 120, became food 120). Mirrors the web's updateTransaction.
        //
        // What was typed into each cell is re-scaled the same way (native-only: the
        // web's category legs carry no typed figure). It used to be dropped, so a
        // €70 / €30 split edited to €120 reopened in dollars.
        if plainCatLegs.count >= 2 {
            let catLegs = plainCatLegs
            // No money field changed: keep the stored split bases exactly (#42).
            // Rounding them would leave a legacy yen-ledger cent to book as an fx leg.
            let scaled: [Double] = willRelock
                ? scaleSplitLegs(catLegs.map { $0["amount_base"] as Double }, -amountBase, currency: base)
                : catLegs.map { $0["amount_base"] as Double }
            let typedCcy = origCurrency ?? newAcctCcy
            let typed = typedSplitCells(catLegs, typedTotal: origAmount ?? nativeAmount, typedCcy: typedCcy, base: base)
            ep.legs = .set([.account(acctLeg)] + catLegs.indices.map { i in
                .category(Entries.CategoryLeg(categoryId: catLegs[i]["category_id"], amountBase: scaled[i],
                    memo: catLegs[i]["memo"], id: catLegs[i]["id"],
                    origAmount: typed?[i], origCurrency: typed == nil ? nil : typedCcy))
            })
            try Entries.rebuildEntry(db, entryId, ep)
            return
        }
        let existingCat = plainCatLegs.first
        let newCategoryId: String? = has("category") ? strOrNil(patch["category"]) : (existingCat?["category_id"] as String?)

        ep.legs = .set([
            .account(acctLeg),
            // Not rounded here: a carried account leg keeps its stored base (#42), and
            // when the money did change `resolveLegs` rounds this side anyway.
            .category(Entries.CategoryLeg(categoryId: newCategoryId, amountBase: -amountBase,
                memo: existingCat?["memo"], id: existingCat?["id"])),
        ])
        try Entries.rebuildEntry(db, entryId, ep)
    }

    /// What each split cell was typed as, scaled so the cells add up to the
    /// purchase's typed total (`typedTotal`, signed like its account leg, in
    /// `typedCcy`). `nil` when the purchase is typed in the ledger base: a
    /// cell's base figure is then what was typed, and the grid save keeps no
    /// separate copy (SaveTransaction's category legs).
    ///
    /// The proportions come from the typed figures when every cell has one in
    /// that currency, so an unchanged total keeps them exactly; otherwise from
    /// the base figures.
    static func typedSplitCells(_ catLegs: [Row], typedTotal: Double, typedCcy: String, base: String) -> [Double]? {
        guard typedCcy != base else { return nil }
        let allTyped = catLegs.allSatisfy {
            ($0["orig_currency"] as String?) == typedCcy && ($0["orig_amount"] as Double?) != nil
        }
        let weights = allTyped ? catLegs.map { $0["orig_amount"] as Double } : catLegs.map { $0["amount_base"] as Double }
        return scaleSplitLegs(weights, -typedTotal, currency: typedCcy)
    }

    /// Scale split leg amounts so they sum to `target`, keeping their proportions.
    /// `target` and each leg are rounded to `currency`'s precision (#926) and the
    /// remainder goes to the largest leg, so the sum is exact; with no proportions
    /// (legs sum to 0) the first leg takes it all. Mirrors the web's `scaleSplitLegs`.
    static func scaleSplitLegs(_ legs: [Double], _ target: Double, currency: String) -> [Double] {
        let round = { (n: Double) in Currencies.roundToMinorUnits(n, for: currency) }
        let target = round(target)
        guard !legs.isEmpty else { return [] }
        let sum = legs.reduce(0, +)
        // Not a tolerance: the legs are stored amounts, and any non-zero sum gives
        // usable proportions. Only a sum of zero has none.
        if abs(sum) < 0.005 { return legs.indices.map { $0 == 0 ? target : 0 } }
        var out = legs.map { round($0 * target / sum) }
        var largest = 0
        for i in out.indices.dropFirst() where abs(out[i]) > abs(out[largest]) { largest = i }
        out[largest] = round(out[largest] + target - out.reduce(0, +))
        return out
    }

    // MARK: setCleared / setReviewed / markAllReviewed

    struct IdCleared: Decodable { let id: String; let cleared: Bool }
    static func setCleared(_ db: Database, _ args: Args) throws {
        let a = try args.to(IdCleared.self)
        let postingId = try Entries.resolveEntryRef(db, a.id)?.postingId ?? a.id
        try db.execute(sql: a.cleared
            ? "UPDATE postings SET cleared_at = datetime('now') WHERE id = ?"
            : "UPDATE postings SET cleared_at = NULL WHERE id = ?", arguments: [postingId])
    }

    struct IdReviewed: Decodable { let id: String; let reviewed: Bool }
    static func setReviewed(_ db: Database, _ args: Args) throws {
        let a = try args.to(IdReviewed.self)
        let entryId = try Entries.resolveEntryRef(db, a.id)?.entryId ?? a.id
        try db.execute(sql: a.reviewed
            ? "UPDATE entries SET reviewed_at = datetime('now') WHERE id = ?"
            : "UPDATE entries SET reviewed_at = NULL WHERE id = ?", arguments: [entryId])
    }

    struct MarkAll: Decodable { let ledgerId: String?; let accountId: String? }
    static func markAllReviewed(_ db: Database, _ args: Args) throws {
        let a = try args.to(MarkAll.self)
        let ledgerId = a.ledgerId ?? "personal"
        if let accountId = a.accountId {
            try db.execute(sql: """
                UPDATE entries SET reviewed_at = datetime('now')
                 WHERE ledger_id = ? AND reviewed_at IS NULL
                   AND EXISTS (SELECT 1 FROM postings p WHERE p.entry_id = entries.id AND p.account_id = ?)
                """, arguments: [ledgerId, accountId])
        } else {
            try db.execute(sql: "UPDATE entries SET reviewed_at = datetime('now') WHERE ledger_id = ? AND reviewed_at IS NULL",
                           arguments: [ledgerId])
        }
    }

    // MARK: setTransactionTags

    static func setTransactionTags(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let id: String; let tagIds: [String] }
        let a = try args.to(A.self)
        // Resolve account-posting id → entry id.
        guard let ref = try Entries.resolveEntryRef(db, a.id) else {
            throw I18nError("error.notFound.transaction", [:], "Transaction not found")
        }
        let entryId = ref.entryId
        guard let ledgerId = try String.fetchOne(db, sql: "SELECT ledger_id FROM entries WHERE id = ?",
                                                 arguments: [entryId]) else {
            throw I18nError("error.notFound.transaction", [:], "Transaction not found")
        }
        // Validate every tag before touching the entry's tags: a cross-ledger or
        // unknown tag used to be written, and the audit then refused the entry's
        // own backup on import.
        var seen = Set<String>()
        for tagId in a.tagIds where seen.insert(tagId).inserted {
            guard let tagLedger = try String.fetchOne(db, sql: "SELECT ledger_id FROM tags WHERE id = ?",
                                                      arguments: [tagId]) else {
                throw I18nError("error.notFound.tag", [:], "Tag does not exist")
            }
            if tagLedger != ledgerId {
                throw I18nError("error.tag.otherLedger", [:], "Tag belongs to a different ledger")
            }
        }
        try db.execute(sql: "DELETE FROM entry_tags WHERE entry_id = ?", arguments: [entryId])
        for tagId in a.tagIds {
            try db.execute(sql: "INSERT OR IGNORE INTO entry_tags (entry_id, tag_id) VALUES (?, ?)", arguments: [entryId, tagId])
        }
    }

    // MARK: bulkRecategorize (→ rebuildEntry with [acctLeg, new category leg])

    /// Single-category entries only; splits (≥2 category legs) are skipped, like
    /// the web. The account leg is forwarded with its reconcile mark + foreign-
    /// entry display fields preserved (web mutations.ts:200,215), so re-categorizing
    /// a cleared or FX transaction keeps cleared_at / orig_amount / orig_currency.
    static func bulkRecategorize(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let ids: [String]; let categoryId: String? }
        let a = try args.to(A.self)
        if a.ids.isEmpty { return }
        var touched: [Budgets.Touched] = []
        for id in a.ids {
            guard let ref = try Entries.resolveEntryRef(db, id) else { continue }
            let entryId = ref.entryId
            // An opening balance or adjustment books against the ledger's own equity
            // category and has no spending category to change. Skip it, like a split:
            // the rebuild below would refuse the shape and abort the whole batch.
            let kind = try String.fetchOne(db, sql: "SELECT kind FROM entries WHERE id = ?", arguments: [entryId])
            if kind == "opening" || kind == "adjustment" { continue }
            let catCount = try Int.fetchOne(db, sql: Entries.spendingCategoryLegCountSQL, arguments: [entryId]) ?? 0
            if catCount >= 2 { continue }
            // A purchase paid from several accounts carries exactly one category leg by
            // design, so catCount stays < 2 and the check above does not skip it — but the
            // rebuild below still reads a single account leg (LIMIT 1) and would silently
            // drop every other payment. Skip it instead: a bulk operation should skip what
            // it cannot safely do, not abort the whole batch (mirrors setTransactionSplits'
            // refusal, minus the throw — there is no single caller here to surface it to).
            let acctLegCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM postings WHERE entry_id = ? AND account_id IS NOT NULL", arguments: [entryId]) ?? 0
            if acctLegCount > 1 { continue }
            guard let acct = try Row.fetchOne(db, sql:
                "SELECT id, account_id, amount, amount_base, exchange_rate, memo, orig_amount, orig_currency, cleared_at FROM postings WHERE entry_id = ? AND account_id IS NOT NULL LIMIT 1",
                arguments: [entryId]) else { continue }
            // The category it leaves, as well as the one it joins (after the rebuild).
            touched += try Budgets.touches(db, [entryId])
            let amountBase: Double = acct["amount_base"]
            var ep = Entries.EntryPatch()
            ep.legs = .set([
                .account(Entries.AccountLeg(accountId: acct["account_id"], amount: acct["amount"],
                    amountBase: acct["amount_base"], exchangeRate: (acct["exchange_rate"] as Double?) ?? 1,
                    memo: acct["memo"], id: acct["id"],
                    origAmount: acct["orig_amount"], origCurrency: acct["orig_currency"], clearedAt: acct["cleared_at"])),
                .category(Entries.CategoryLeg(categoryId: a.categoryId, amountBase: -amountBase)),
            ])
            try Entries.rebuildEntry(db, entryId, ep)
            touched += try Budgets.touches(db, [entryId])
        }
        try Budgets.invalidateRollover(db, touched)
    }

    // MARK: confirmAllPending

    /// One ledger's pending rows (`ledgerId`, default "personal"), as on the web.
    /// It used to confirm every ledger's at once. The one thing it reaches in another
    /// ledger is the other half of a transfer between ledgers that it confirms here
    /// (finch#1044).
    ///
    /// `dueAsOf` (YYYY-MM-DD), as on the web, leaves out rows dated after that day. A
    /// linked half is due when the row being confirmed is, whatever date it carries.
    /// Anything that is not a real day is refused rather than read as "no day", which
    /// would confirm every row.
    static func confirmAllPending(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let ledgerId: String?; let dueAsOf: String? }
        // A `dueAsOf` of the wrong type is refused like one that is not a real day.
        guard let a = try? args.to(A.self) else {
            throw I18nError("error.invalidArgs", [:], "confirmAllPending requires ledgerId as text and dueAsOf as a real YYYY-MM-DD date")
        }
        let ledgerId = a.ledgerId ?? "personal"
        if let day = a.dueAsOf, !isCalendarDate(day) {
            throw I18nError("error.invalidArgs", [:], "confirmAllPending requires dueAsOf as a real YYYY-MM-DD date")
        }
        let due = "ledger_id = ?" + (a.dueAsOf == nil ? "" : " AND date <= ?")
        let dueArgs = StatementArguments([ledgerId] + (a.dueAsOf.map { [$0] } ?? []))
        let confirming = """
            status = 'pending' AND ((\(due)) OR interledger_link_id IN (
                SELECT interledger_link_id FROM entries
                 WHERE status = 'pending' AND \(due) AND interledger_link_id IS NOT NULL))
            """
        let accts = try String.fetchAll(db, sql: """
            SELECT DISTINCT account_id FROM postings
             WHERE account_id IS NOT NULL AND entry_id IN (SELECT id FROM entries WHERE \(confirming))
            """, arguments: dueArgs + dueArgs)
        let confirmed = try String.fetchAll(db, sql: "SELECT id FROM entries WHERE \(confirming)", arguments: dueArgs + dueArgs)
        try db.execute(sql: "UPDATE entries SET status = 'confirmed', confirmed_at = ?, updated_at = datetime('now') WHERE \(confirming)",
                       arguments: [ISO8601DateFormatter().string(from: Date())] + dueArgs + dueArgs)
        // Pending postings weren't in the cached balance (the trigger only fires
        // on confirmed inserts) — recompute each touched account.
        for acct in accts { try Entries.recomputeAccountFromPostings(db, acct) }
        try Budgets.invalidateForEntries(db, confirmed)   // once for all of them
    }
}
