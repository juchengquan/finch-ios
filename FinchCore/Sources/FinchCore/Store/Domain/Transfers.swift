import Foundation
import GRDB

/// Transfers domain — port of lib/db/domain/transfers/mutations.ts.
public enum Transfers {
    public static let handlers: [ActionName: Apply.Handler] = [
        .createTransfer: create,
        .updateTransfer: update,
        .deleteTransfer: delete,
    ]

    /// Re-amount a transfer's two account legs (ratio-scaling the other side when
    /// only one is given), preserving pinned rates, then rebuild.
    ///
    /// **This action carries each leg's reconcile mark through an amount change.
    /// `saveTransaction` deliberately does NOT** (Decision 30): a tick asserts "I
    /// checked this against my statement", and `clearedBalance` is simply the sum
    /// of ticked legs, so keeping a tick across an amount change silently moves a
    /// finished reconciliation while the screen still reports it square.
    ///
    /// The difference is deliberate and temporary. This action stays for the
    /// cross-stack `WRITE_SEQUENCE`, which replays it; the sheets move to
    /// `saveTransaction`, which is where the corrected behaviour lives. Do not
    /// "fix" this one to match without changing the web too — the oracle compares
    /// the resulting database state.
    static func update(_ db: Database, _ args: Args) throws {
        guard let id = args.idString else { throw I18nError("error.invalidArgs", [:], "updateTransfer requires an id") }
        let patch = args.patchObject
        guard let ref = try Entries.resolveEntryRef(db, id) else { return }
        let entryId = ref.entryId
        // A split purchase now legally carries ≥2 account legs too (the invariant
        // this handler was built on — "≥2 account legs means transfer" — no longer
        // holds). Refuse rather than silently rebuilding the entry down to two
        // legs, which would drop every category leg and any account leg beyond two
        // (mirrors updateTransaction's guard in Transactions.swift).
        let entryKind = try String.fetchOne(db, sql: "SELECT kind FROM entries WHERE id = ?", arguments: [entryId]) ?? ""
        if entryKind != "transfer" {
            throw I18nError("error.tx.splitLegEdit", [:],
                            "Delete and re-add this purchase to change how it was paid")
        }
        let legs = try Row.fetchAll(db, sql: "SELECT id, account_id, amount, amount_base, exchange_rate, currency, memo, cleared_at FROM postings WHERE entry_id = ? AND account_id IS NOT NULL ORDER BY sort_order", arguments: [entryId])
        if legs.count < 2 { return }
        let fromLeg = legs.first { ($0["amount"] as Double) < 0 } ?? legs[0]
        let toLeg = legs.first { ($0["amount"] as Double) > 0 } ?? legs[legs.count - 1]
        let fromCurrency: String = fromLeg["currency"], toCurrency: String = toLeg["currency"]
        let sameCurrency = fromCurrency == toCurrency
        let base = try String.fetchOne(db, sql: "SELECT l.base_currency FROM ledgers l JOIN entries e ON e.ledger_id = l.id WHERE e.id = ?",
                                       arguments: [entryId]) ?? "USD"
        let hasFrom = patch.keys.contains("fromAmount"), hasTo = patch.keys.contains("toAmount")

        var newFromNative = abs(fromLeg["amount"] as Double)
        var newToNative = abs(toLeg["amount"] as Double)
        if hasFrom || hasTo {
            let oldFrom = abs(fromLeg["amount"] as Double), oldTo = abs(toLeg["amount"] as Double)
            if hasFrom { newFromNative = abs(patch["fromAmount"]?.asDouble ?? 0) }
            if hasTo { newToNative = abs(patch["toAmount"]?.asDouble ?? 0) }
            if !(newFromNative > 0) || !(newToNative > 0) { throw I18nError("error.transfer.amountGt0", [:], "Transfer amount must be greater than 0") }
            if sameCurrency {
                // A same-currency transfer moves ONE amount, as stored (#928). Both
                // sides given: they must be the same once rounded (10.004 and
                // 10.006 would be 10.00 and 10.01). One side given: the other is
                // that amount, not a ratio-scaled copy, which could round a minor
                // unit away (3.00 → 0.105 scales to 0.10499999999999998: 0.10
                // against 0.11). Both sides take the rounded figure, and one base
                // value (below), so no fx leg appears between two accounts that
                // cannot have one.
                if hasFrom && hasTo && !Currencies.sameStoredAmount(newFromNative, newToNative, for: fromCurrency) {
                    throw I18nError("error.transfer.sameCurrencyMismatch", [:], "Same-currency transfer amounts must match")
                }
                let amount = Currencies.roundToMinorUnits(hasFrom ? newFromNative : newToNative, for: fromCurrency)
                newFromNative = amount
                newToNative = amount
            }
            // Each side to its own currency's precision (#926).
            else if hasFrom && !hasTo { newToNative = Currencies.roundToMinorUnits(oldTo * (oldFrom > 0 ? newFromNative / oldFrom : 1), for: toCurrency) }
            else if hasTo && !hasFrom { newFromNative = Currencies.roundToMinorUnits(oldFrom * (oldTo > 0 ? newToNative / oldTo : 1), for: fromCurrency) }
        }
        let oldFromBase = abs(fromLeg["amount_base"] as Double), oldToBase = abs(toLeg["amount_base"] as Double)
        let oldFrom2 = abs(fromLeg["amount"] as Double), oldTo2 = abs(toLeg["amount"] as Double)
        var newFromBase = Currencies.roundToMinorUnits(oldFromBase * (oldFrom2 > 0 ? newFromNative / oldFrom2 : 1), for: base)
        var newToBase = Currencies.roundToMinorUnits(oldToBase * (oldTo2 > 0 ? newToNative / oldTo2 : 1), for: base)
        // A side with no rate on or before the transfer's date was valued from its
        // partner (`Entries.resolveLegs`), so it has no pinned rate of its own to
        // preserve: it stays worth what the other side is worth. Scaling it by its
        // own ratio instead left an FX leg ($100 → ₩137,000 edited to ₩140,000
        // booked a $2.19 one).
        if hasFrom || hasTo, sameCurrency {
            // One amount is worth one value (#928): the in side takes the out
            // side's. Scaling each side by its own pinned rate kept, or grew, an
            // fx leg an older transfer was saved with ($10.00 / $10.004 in a dinar
            // ledger, 3.774 against 3.775, edited to $20 booked 7.548 against 7.55).
            newToBase = newFromBase
        } else if hasFrom || hasTo {
            let date = try String.fetchOne(db, sql: "SELECT date FROM entries WHERE id = ?", arguments: [entryId]) ?? ""
            let fromRated = try Entries.hasRateOnOrBefore(db, fromLeg["currency"], base, date)
            let toRated = try Entries.hasRateOnOrBefore(db, toLeg["currency"], base, date)
            if fromRated && !toRated { newToBase = newFromBase }
            else if toRated && !fromRated { newFromBase = newToBase }
        }
        let newFromRate = newFromNative != 0 ? ((newFromBase / newFromNative) * 1e6).rounded() / 1e6 : (fromLeg["exchange_rate"] as Double)
        let newToRate = newToNative != 0 ? ((newToBase / newToNative) * 1e6).rounded() / 1e6 : (toLeg["exchange_rate"] as Double)

        var ep = Entries.EntryPatch()
        ep.legs = .set([
            .account(Entries.AccountLeg(accountId: fromLeg["account_id"], amount: -newFromNative, amountBase: -newFromBase, exchangeRate: newFromRate, memo: fromLeg["memo"], id: fromLeg["id"], clearedAt: fromLeg["cleared_at"])),
            .account(Entries.AccountLeg(accountId: toLeg["account_id"], amount: newToNative, amountBase: newToBase, exchangeRate: newToRate, memo: toLeg["memo"], id: toLeg["id"], clearedAt: toLeg["cleared_at"])),
        ])
        if let d = patch["date"]?.asString { ep.date = .set(d) }
        if patch.keys.contains("time") { ep.time = .set(patch["time"]?.asString) }
        if patch.keys.contains("note") { ep.notes = .set(patch["note"]?.asString) }
        try Entries.rebuildEntry(db, entryId, ep)
    }

    static func create(_ db: Database, _ args: Args) throws {
        struct A: Decodable {
            let fromAccountId: String; let toAccountId: String; let fromAmount: Double
            let toAmount: Double?; let date: String; let time: String?; let note: String?; let sourceTemplateId: String?
            let occurrenceDate: String?
            // iOS-ahead-of-web divergence: transfers can carry tags/status (the web
            // Transfer model has neither). Optional → web parity sequence is unaffected.
            let status: String?; let tagIds: [String]?
        }
        let a = try args.to(A.self)
        try Entries.postTransfer(db, fromAccountId: a.fromAccountId, toAccountId: a.toAccountId,
                                 fromAmount: a.fromAmount, toAmount: a.toAmount, date: a.date,
                                 time: a.time, note: a.note, sourceTemplateId: a.sourceTemplateId,
                                 occurrenceDate: a.occurrenceDate,
                                 status: a.status.flatMap(Entries.Status.init(rawValue:)), tagIds: a.tagIds)
    }

    static func delete(_ db: Database, _ args: Args) throws {
        struct A: Decodable { let id: String }
        guard let ref = try Entries.resolveEntryRef(db, try args.to(A.self).id) else { return }
        try Entries.deleteEntry(db, ref.entryId)
    }
}
