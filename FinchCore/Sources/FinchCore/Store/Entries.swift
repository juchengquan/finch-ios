import Foundation
import GRDB

// The double-entry write chokepoint — port of lib/db/core/entries.ts. This is
// the single insert path for entries + postings: resolve legs → auto-balance →
// (counterparty) → FX residue → validate shape → insert + seal in a SAVEPOINT.
//
// SCOPE: the full posting path including the rules-engine branch (applyRules) on
// income/expense/refund insert, and the cross-currency `lookupRateToHub` lookup
// (on-or-before → on-or-after → static fallback, else `error.fx.noRate`, except
// that one unrated side of a transfer is valued from the other), which saves no
// rate of its own. Single-currency entries take the identity FX path.

public enum Entries {
    public enum Kind: String, Sendable { case opening, income, expense, transfer, adjustment, refund, interledger }
    public enum Status: String, Sendable { case pending, confirmed }

    /// `prefix-<ms timestamp, base36>-<random hex>`, the ID for every row this
    /// store writes.
    ///
    /// The suffix is 12 hex characters (48 bits), NOT 4 (16 bits). The
    /// timestamp does not separate anything written inside the SAME
    /// millisecond, so within one millisecond the suffix is the only defence
    /// against a duplicate PRIMARY KEY — and by the birthday bound n IDs
    /// collide at about n²/2^17 on 4 characters. A tight write loop emits
    /// ~1000 IDs per millisecond, so that is not a tail risk: measured, the old
    /// suffix produced 505 duplicates in a batch of 100_000. It reached CI as
    /// `InsightsRulesTests.test_quietest_day` failing on
    /// `UNIQUE constraint failed: postings.id` while seeding 28 transactions,
    /// and the same exposure sits on every bulk path — statement import above
    /// all. At 48 bits the same batch collides at ~2e-11.
    ///
    /// Random rather than a per-process counter, which would be strictly
    /// unique HERE and collide across devices the moment sync merges two
    /// databases. Widening is free: `id` is `TEXT PRIMARY KEY` with no length
    /// limit, nothing in the tree parses an ID, and existing IDs stay valid —
    /// this only governs IDs minted from now on.
    static func newId(_ prefix: String) -> String {
        let ts = String(Int(Date().timeIntervalSince1970 * 1000), radix: 36)
        let rand = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        return "\(prefix)-\(ts)-\(rand)"
    }
    /// Half away from zero, the same as the web's `r2` (lib/round.ts) and SQLite ROUND.
    static func r2(_ n: Double) -> Double { (n * 100).rounded() / 100 }

    /// Round to `digits` decimals, half away from zero — `r2`'s rule at any
    /// precision. For figures printed in a message, so both engines print the
    /// same digits (`%.Nf` alone rounds halves to even, the web's `toFixed`
    /// away from zero). Mirror of the web's `roundTo` (frontend/lib/round.ts).
    static func roundTo(_ n: Double, _ digits: Int) -> Double {
        var scale = 1.0
        for _ in 0..<digits { scale *= 10 }
        let v = (n * scale).rounded() / scale
        return v == 0 ? 0 : v   // no "-0": the web's twin returns +0 there too
    }

    /// JavaScript `Number.prototype.toFixed(digits)` — what the web's `dedupHash`
    /// calls on each account leg's amount. It MUST match the web byte-for-byte
    /// because the two apps share the dedup index, and `String(format: "%.Nf")`
    /// alone does not: printf rounds exact ties to even (`%.2f` of 0.125 is
    /// "0.12") while JS rounds the exact binary value with ties away from zero
    /// ("0.13"). It also differs on -0.0 ("0.00", not "-0.00") and on values just
    /// below a decimal tie (`1.005` stays "1.00" — a Decimal conversion rounds it
    /// up to a false tie). So round the Double's exact mantissa × 2^exponent
    /// value with integer arithmetic instead.
    static func jsToFixed(_ x: Double, _ digits: Int) -> String {
        if x.isNaN { return "NaN" }
        if x.isInfinite { return x < 0 ? "-Infinity" : "Infinity" }
        // JS switches to exponential notation from 1e21; never a real amount, and
        // the integer paths below assume a 64-bit scaled value.
        if abs(x) >= 1e21 { return String(x) }
        let negative = x < 0                 // false for -0.0, exactly like JS
        let magnitude = abs(x)

        var pow10: UInt64 = 1
        for _ in 0..<digits { pow10 *= 10 }

        let bits = magnitude.bitPattern
        let expBits = Int((bits >> 52) & 0x7ff)
        let fracBits = bits & ((1 << 52) - 1)

        if expBits == 0 {
            // Zero or subnormal: tiny enough that it rounds to 0 at 0–3 decimals.
            return (negative ? "-" : "") + insertPoint("0", digits)
        }

        let mantissa = fracBits | (1 << 52)   // 53-bit significand
        let exponent = expBits - 1075         // unbiased exponent - 52
        if exponent >= 0 {
            // An exact integer: printf prints its digits faithfully and the
            // fraction is zeros.
            let whole = String(format: "%.0f", magnitude)
            return (negative ? "-" : "") + insertPoint(whole + String(repeating: "0", count: digits), digits)
        }

        // magnitude = mantissa × 2^exponent, so magnitude × 10^digits = scaled / 2^k.
        // scaled < 2^53 × 1000 < 2^63, so it fits in UInt64.
        let scaled = mantissa * pow10
        let k = -exponent
        var n: UInt64 = 0
        if k < 64 {
            let q = scaled >> k
            let rem = scaled & ((1 << k) - 1)
            let half = 1 << (k - 1)
            n = q + (rem >= half ? 1 : 0)     // exact tie (rem == half) rounds up
        }
        // k >= 64: scaled < 2^63 <= 2^(k-1), so it rounds to 0.
        return (negative ? "-" : "") + insertPoint(String(n), digits)
    }

    /// Insert a decimal point `digits` from the end of an unsigned digit string,
    /// zero-padding the integer and fraction parts as JS `toFixed` does.
    private static func insertPoint(_ digits: String, _ f: Int) -> String {
        guard f > 0 else { return digits }
        var s = digits
        if s.count <= f { s = String(repeating: "0", count: f + 1 - s.count) + s }
        let idx = s.index(s.endIndex, offsetBy: -f)
        return String(s[..<idx]) + "." + String(s[idx...])
    }

    /// Counts an entry's spending-category legs: categorised, and not an equity
    /// category — not the opening, adjustment or fx rounding leg. The projection's
    /// rule for a split. Mirrors the web's `SPENDING_CATEGORY_LEGS_SQL`.
    static let spendingCategoryLegCountSQL = """
        SELECT COUNT(*) FROM postings WHERE entry_id = ? AND category_id IS NOT NULL
           AND category_id NOT IN (SELECT id FROM categories WHERE kind = 'equity')
        """

    // MARK: system (equity) categories

    public struct SystemCategoryIds: Sendable {
        public let opening: String
        public let adjustment: String
        public let fx: String
    }
    private static let systemCategories: [(system: String, name: String)] = [
        ("opening", "Opening balance"), ("adjustment", "Balance adjustment"), ("fx", "FX gain/loss"),
    ]

    /// Idempotently seed the three equity system categories for a ledger and
    /// return their ids (resolved by the `system` marker, rename-safe).
    @discardableResult
    public static func ensureSystemCategories(_ db: Database, _ ledgerId: String) throws -> SystemCategoryIds {
        var ids: [String: String] = [:]
        for (i, sc) in systemCategories.enumerated() {
            if let existing = try String.fetchOne(db, sql:
                "SELECT id FROM categories WHERE ledger_id = ? AND system = ?", arguments: [ledgerId, sc.system]) {
                ids[sc.system] = existing; continue
            }
            let id = newId("cat")
            try db.execute(sql: """
                INSERT INTO categories (id,ledger_id,parent_id,name,kind,icon,color,sort_order,system,created_at,updated_at)
                VALUES (?,?,NULL,?,'equity',NULL,NULL,?,?,datetime('now'),datetime('now'))
                """, arguments: [id, ledgerId, sc.name, 9000 + i, sc.system])
            ids[sc.system] = id
        }
        return SystemCategoryIds(opening: ids["opening"]!, adjustment: ids["adjustment"]!, fx: ids["fx"]!)
    }

    /// The 4th system category — the balancing leg of a cross-ledger transfer.
    ///
    /// Deliberately NOT part of `ensureSystemCategories` above, which stays
    /// byte-comparable with the web's: cross-ledger transfers are a native-only
    /// action, so seeding this alongside the other three made every ordinary
    /// write create a category the web oracle knows nothing about — and the
    /// write-parity gate caught exactly that. Created lazily instead, on the
    /// first cross-ledger transfer in a ledger, which also means no backfill
    /// for existing databases. See the 2026-08-12 design, D2.
    @discardableResult
    public static func ensureInterledgerCategory(_ db: Database, _ ledgerId: String) throws -> String {
        if let existing = try String.fetchOne(db, sql:
            "SELECT id FROM categories WHERE ledger_id = ? AND system = 'interledger'", arguments: [ledgerId]) {
            return existing
        }
        let id = newId("cat")
        try db.execute(sql: """
            INSERT INTO categories (id,ledger_id,parent_id,name,kind,icon,color,sort_order,system,created_at,updated_at)
            VALUES (?,?,NULL,?,'equity',NULL,NULL,9003,'interledger',datetime('now'),datetime('now'))
            """, arguments: [id, ledgerId, "Between ledgers"])
        return id
    }

    // MARK: leg inputs

    public struct AccountLeg: Sendable {
        public var accountId: String
        public var amount: Double          // signed, account currency
        public var amountBase: Double?
        public var exchangeRate: Double?
        public var memo: String?
        public var id: String?             // preserve the posting id across a rebuild
        public var origAmount: Double?     // foreign-currency entry: amount as entered
        public var origCurrency: String?   // …and the currency it was entered in
        public var clearedAt: String?      // reconcile mark — preserved across rebuilds
        public init(accountId: String, amount: Double, amountBase: Double? = nil,
                    exchangeRate: Double? = nil, memo: String? = nil, id: String? = nil,
                    origAmount: Double? = nil, origCurrency: String? = nil, clearedAt: String? = nil) {
            self.accountId = accountId; self.amount = amount; self.amountBase = amountBase
            self.exchangeRate = exchangeRate; self.memo = memo; self.id = id
            self.origAmount = origAmount; self.origCurrency = origCurrency; self.clearedAt = clearedAt
        }
    }
    public struct CategoryLeg: Sendable {
        public var categoryId: String?
        public var amountBase: Double      // signed, ledger base
        public var memo: String?
        public var id: String?
        public var origAmount: Double?     // foreign-currency entry: this cell as entered
        public var origCurrency: String?   // …and the currency it was entered in
        public init(categoryId: String?, amountBase: Double, memo: String? = nil, id: String? = nil,
                    origAmount: Double? = nil, origCurrency: String? = nil) {
            self.categoryId = categoryId; self.amountBase = amountBase; self.memo = memo; self.id = id
            self.origAmount = origAmount; self.origCurrency = origCurrency
        }
    }
    public enum Leg: Sendable { case account(AccountLeg), category(CategoryLeg) }

    struct ResolvedLeg {
        var id: String
        var accountId: String?
        var categoryId: String?
        var amount: Double
        var currency: String
        var amountBase: Double
        var exchangeRate: Double
        var memo: String?
        var origAmount: Double? = nil
        var origCurrency: String? = nil
        var clearedAt: String? = nil
    }

    /// `autoBalanceCategoryId`: `.none` = don't add; `.category(id?)` = append one
    /// category leg that exactly negates the account legs (id nil = uncategorized).
    public enum AutoBalance: Sendable { case none, category(String?) }

    public struct NewEntry: Sendable {
        public var id: String?
        public var ledgerId: String
        public var date: String
        public var time: String?
        public var description: String
        public var kind: Kind
        public var status: Status?
        public var legs: [Leg]
        public var autoBalance: AutoBalance
        public var notes: String?
        /// nil → resolve a counterparty from the description; the resolver returns
        /// nil when nothing matches (so "no counterparty" still works).
        public var counterpartyId: String?
        public var refundedEntryId: String?
        public var sourceTemplateId: String?
        /// The scheduled occurrence this entry fulfils (yyyy-MM-dd). NULL unless posted
        /// from a template. Lets the occurrence resolve even when `date` differs.
        public var occurrenceDate: String?
        /// Links this entry to the other transactions of one grid purchase — a
        /// purchase split by card AND by category, stored as one entry per card
        /// because a single entry may be split on at most one axis. NULL for
        /// everything else: an ordinary transaction is not a group of one.
        public var groupId: String?
        public var timestamp: String?
        public var skipRules: Bool
        /// Store no dedup hash for this entry, exempting it from the
        /// double-submit backstop. Set only when the user has been shown the
        /// possible-duplicate prompt and chose "Add anyway" — see `dedupHash`.
        public var allowDuplicate: Bool
        public init(id: String? = nil, ledgerId: String, date: String, time: String? = nil,
                    description: String, kind: Kind, status: Status? = nil, legs: [Leg],
                    autoBalance: AutoBalance = .none, notes: String? = nil, counterpartyId: String? = nil,
                    refundedEntryId: String? = nil, sourceTemplateId: String? = nil,
                    occurrenceDate: String? = nil, groupId: String? = nil,
                    timestamp: String? = nil, skipRules: Bool = false, allowDuplicate: Bool = false) {
            self.id = id; self.ledgerId = ledgerId; self.date = date; self.time = time
            self.description = description; self.kind = kind; self.status = status; self.legs = legs
            self.autoBalance = autoBalance; self.notes = notes; self.counterpartyId = counterpartyId
            self.refundedEntryId = refundedEntryId; self.sourceTemplateId = sourceTemplateId
            self.occurrenceDate = occurrenceDate; self.groupId = groupId
            self.timestamp = timestamp; self.skipRules = skipRules
            self.allowDuplicate = allowDuplicate
        }
    }

    // MARK: helpers

    private static func categoryLeg(_ id: String?, _ categoryId: String?, _ amountBase: Double,
                                    _ base: String, _ memo: String?,
                                    _ origAmount: Double? = nil, _ origCurrency: String? = nil) -> ResolvedLeg {
        ResolvedLeg(id: id ?? newId("p"), accountId: nil, categoryId: categoryId,
                    amount: amountBase, currency: base, amountBase: amountBase, exchangeRate: 1,
                    memo: memo, origAmount: origAmount, origCurrency: origCurrency)
    }

    private static func ledgerBase(_ db: Database, _ ledgerId: String) throws -> String {
        guard let b = try String.fetchOne(db, sql: "SELECT base_currency FROM ledgers WHERE id = ?",
                                          arguments: [ledgerId]) else {
            throw I18nError("error.notFound.ledger", [:], "Ledger not found")
        }
        return b
    }

    /// USD-hub FX (HUB_CURRENCY = "USD"). Verbatim port of the web's
    /// queries/rates.ts: cross-rate via the hub, with `lookupRateToHub` doing the
    /// on-or-before → on-or-after → static-fallback lookup. Single-currency
    /// (currency == base) returns identity. Reads only: the posting stores the rate
    /// it was booked at, so nothing needs a copy in the rates table.
    ///
    /// A side with NO rate at all refuses the write (`error.fx.noRate`) instead of
    /// converting 1:1 — that booked ₩50,000 as 50,000 USD and pinned the 1.0 for good.
    static func convertToBase(_ db: Database, _ native: Double, _ currency: String,
                              _ base: String, _ date: String) throws -> (amountBase: Double, rate: Double) {
        if currency == base { return (native, 1) }
        let c = try lookupRateToHub(db, currency, date), b = try lookupRateToHub(db, base, date)
        guard let rc = c, let rb = b else {
            let missing = c == nil ? currency : base
            throw I18nError("error.fx.noRate", ["from": currency, "to": base, "currency": missing],
                            "No exchange rate for \(currency) → \(base) yet. Enter a \(missing) rate by hand in Settings › Currencies, or turn \(missing) on there and tap Refresh now.")
        }
        let rate = rb != 0 ? rc / rb : 1
        // Rounded to the base currency's own precision (#926): whole yen, three
        // decimals of dinar. The same currency comes back as given, above.
        return (Currencies.roundToMinorUnits(native * rate, for: base), (rate * 1e6).rounded() / 1e6)
    }

    /// Static last-resort USD-per-1-unit map (web FALLBACK_USD_PER_UNIT) — used
    /// only when the rates table has no row for a currency, so a fresh/empty DB
    /// still produces a value for these few. Any other currency has no fallback.
    private static let fallbackUsdPerUnit: [String: Double] = [
        "USD": 1, "EUR": 1.087, "GBP": 1.266, "JPY": 0.0064, "SGD": 0.741, "CNY": 0.138,
    ]

    /// USD-per-1-unit of `currency` at `date`: on-or-before → on-or-after → static
    /// fallback → nil (no rate).
    ///
    /// Only rates the user typed, fetched or imported count. A `'derived'` row is a
    /// copy older versions saved under each conversion's date, and as the nearest
    /// row it outranked the rate it was copied from: correcting a mistyped rate, or
    /// adding a closer one, changed nothing for later entries. The 1.0 rows pre-#820
    /// code saved for an unrated currency are such copies too (`FallbackFxRates`), so
    /// skipping them refuses the write instead of booking ₩10,000 as $10,000.
    /// `FallbackFxRates` reads rates through this too, so the 1:1 review and a
    /// write agree on what a currency's rate on a date is.
    static func lookupRateToHub(_ db: Database, _ currency: String, _ date: String) throws -> Double? {
        if currency == "USD" { return 1 }
        if let before = try Double.fetchOne(db, sql:
            "SELECT rate FROM exchange_rates WHERE currency = ? AND date <= ? AND COALESCE(source, '') <> 'derived' ORDER BY date DESC LIMIT 1",
            arguments: [currency, date]) {
            return before
        }
        if let after = try Double.fetchOne(db, sql:
            "SELECT rate FROM exchange_rates WHERE currency = ? AND date >= ? AND COALESCE(source, '') <> 'derived' ORDER BY date ASC LIMIT 1",
            arguments: [currency, date]) {
            return after
        }
        return fallbackUsdPerUnit[currency]
    }

    static func resolveCounterpartyIdByName(_ db: Database, _ name: String) throws -> String? {
        // Merchants are global; the name column is COLLATE NOCASE so `=` matches
        // case-insensitively and the name index serves the lookup directly.
        try String.fetchOne(db, sql:
            "SELECT id FROM counterparties WHERE name = ? COLLATE NOCASE LIMIT 1",
            arguments: [name])
    }

    /// Whether `currency` can be valued in `base` at `date` without reaching
    /// FORWARD: from a rate dated on or before `date` (or the static fallback, which
    /// the lookup uses only while a currency has no rows at all). A later rate is
    /// one `lookupRateToHub` would still use; this says it isn't there yet. Like the
    /// lookup, it ignores `'derived'` rows.
    static func hasRateOnOrBefore(_ db: Database, _ currency: String, _ base: String,
                                  _ date: String) throws -> Bool {
        func has(_ c: String) throws -> Bool {
            if c == "USD" { return true }
            if try Int.fetchOne(db, sql: "SELECT 1 FROM exchange_rates WHERE currency = ? AND date <= ? AND COALESCE(source, '') <> 'derived' LIMIT 1",
                                arguments: [c, date]) != nil { return true }
            return try fallbackUsdPerUnit[c] != nil
                && Int.fetchOne(db, sql: "SELECT 1 FROM exchange_rates WHERE currency = ? AND COALESCE(source, '') <> 'derived' LIMIT 1",
                               arguments: [c]) == nil
        }
        return try currency == base || (has(currency) && has(base))
    }

    /// Which of a transfer's two legs is valued from the other, before anything is
    /// looked up: the one still to be valued with no rate on or before `date`,
    /// when its partner has one (or arrives already valued). nil when both or
    /// neither do; those legs are converted as usual below.
    ///
    /// This is what keeps a transfer valued from its partner that way after a
    /// rate dated LATER appears: the ordinary lookup would reach forward to it on
    /// the next re-valuation (a date move, a base change, a save from the sheet),
    /// add an FX leg, and save that later rate under the transfer's date. The two
    /// amounts the user typed say more about that day than a later rate does.
    private static func partnerValuedLeg(_ db: Database, _ base: String, _ date: String,
                                         _ inputs: [Leg]) throws -> Int? {
        let account = inputs.indices.compactMap { i -> (Int, AccountLeg)? in
            if case .account(let a) = inputs[i] { return (i, a) }
            return nil
        }
        guard account.count == 2 else { return nil }
        func rated(_ a: AccountLeg) throws -> Bool {
            if a.amountBase != nil && a.exchangeRate != nil { return true }
            guard let ccy = try String.fetchOne(db, sql: "SELECT currency FROM accounts WHERE id = ?",
                                                arguments: [a.accountId]) else { return true }   // refused below
            return try hasRateOnOrBefore(db, ccy, base, date)
        }
        let first = try rated(account[0].1), second = try rated(account[1].1)
        if first == second { return nil }
        return first ? account[1].0 : account[0].0
    }

    /// `kind`: a TRANSFER may value one unrated leg from the other (see below).
    ///
    /// `carriedAmounts`: the write changed no amount — every account leg is the
    /// stored one (see `sameAccountAmounts`). Such a leg keeps its stored amount
    /// exactly, cents and all: rounding it to the currency's precision would
    /// change a figure the user never touched (#936).
    private static func resolveLegs(_ db: Database, _ ledgerId: String, _ date: String,
                                    _ base: String, _ inputs: [Leg], _ kind: Kind,
                                    carriedAmounts: Bool = false) throws -> [ResolvedLeg] {
        var legs: [ResolvedLeg] = []
        // A transfer's leg with no rate to the base on or before the date, decided
        // up front; and failing that, a leg whose lookup found no rate at all.
        let partnerValued = kind == .transfer ? try partnerValuedLeg(db, base, date, inputs) : nil
        var unrated: (index: Int, error: I18nError)? = nil
        for leg in inputs {
            switch leg {
            case .account(let a):
                guard let acct = try Row.fetchOne(db, sql:
                    "SELECT currency, ledger_id FROM accounts WHERE id = ?", arguments: [a.accountId]) else {
                    throw I18nError("error.notFound.account", [:], "Account not found")
                }
                let acctLedger: String = acct["ledger_id"]
                if acctLedger != ledgerId { throw I18nError("error.account.differentLedger", [:], "Account is in a different ledger") }
                let currency: String = acct["currency"]
                var amountBase = a.amountBase
                var rate = a.exchangeRate
                if legs.count == partnerValued {
                    amountBase = 0; rate = 0                           // valued from the other leg below
                } else if amountBase == nil || rate == nil {
                    do {
                        let conv = try convertToBase(db, a.amount, currency, base, date)
                        amountBase = conv.amountBase; rate = conv.rate
                    } catch let e as I18nError where e.code == "error.fx.noRate" && kind == .transfer {
                        if let first = unrated { throw first.error }   // neither side has a rate
                        unrated = (legs.count, e)                      // valued from the other leg below
                        amountBase = 0; rate = 0
                    }
                }
                // Each figure to its own currency's precision (#926): the amount in
                // the account's, the base amount in the ledger's, the typed figure
                // in the currency it was typed in. A CARRIED leg keeps the amount
                // it was stored with (#936) — a pre-#926 yen transfer stored
                // −1000.49 / +1000.50 would be rounded to −1000 / +1001, and the
                // two sides would then differ.
                // A carried rebuild keeps the base figure it was stored with (#944):
                // a leg whose currency IS the ledger base has none to re-lock (its
                // base is its amount, rate 1 — rounding a pre-#926 yen −1000.49 to
                // −1000 breaks I9). A TRANSFER's foreign leg whose stored base the
                // caller supplied keeps it verbatim too: rounding a legacy yen-ledger
                // USD leg −1562.53 to −1563 would invent a +0.47 fx leg (#7). Only
                // transfers: other kinds' category sides are rounded by their
                // callers, so keeping only the account side exact would unbalance
                // them. The exact residue a sub-minor figure leaves is booked by
                // `appendResidue`.
                let carriedBase: Double?
                if carriedAmounts && currency == base { carriedBase = a.amount }
                else if carriedAmounts && kind == .transfer { carriedBase = a.amountBase }
                else { carriedBase = nil }
                legs.append(ResolvedLeg(id: a.id ?? newId("p"), accountId: a.accountId, categoryId: nil,
                    amount: carriedAmounts ? a.amount : Currencies.roundToMinorUnits(a.amount, for: currency),
                    currency: currency,
                    amountBase: carriedBase ?? Currencies.roundToMinorUnits(amountBase!, for: base),
                    exchangeRate: carriedAmounts && currency == base ? 1 : rate!, memo: a.memo,
                    origAmount: a.origAmount.map { Currencies.roundToMinorUnits($0, for: a.origCurrency ?? currency) },
                    origCurrency: a.origCurrency, clearedAt: a.clearedAt))
            case .category(let c):
                if let cid = c.categoryId {
                    guard let catLedger = try String.fetchOne(db, sql:
                        "SELECT ledger_id FROM categories WHERE id = ?", arguments: [cid]) else {
                        throw I18nError("error.notFound.category", [:], "Category not found")
                    }
                    if catLedger != ledgerId { throw I18nError("error.category.differentLedger", [:], "Category is in a different ledger") }
                }
                // A carried rebuild keeps a category leg's stored base figure verbatim
                // too (#944): the leg is in the ledger base, and rounding a pre-#926
                // yen expense's 1000.49 to 1000 just to book the cent as fx loses the
                // cent the user never edited.
                legs.append(categoryLeg(c.id, c.categoryId, carriedAmounts ? c.amountBase : Currencies.roundToMinorUnits(c.amountBase, for: base), base, c.memo,
                                        c.origAmount.map { Currencies.roundToMinorUnits($0, for: c.origCurrency ?? base) },
                                        c.origCurrency))
            }
        }
        // A transfer's two amounts are both what the user stated moved, so they
        // imply the rate between them. When ONE side has no rate to the base, it is
        // worth exactly what the other side is worth: the entry balances with no FX
        // leg, and nothing is invented. Only when neither side can be valued (a
        // second unrated leg rethrows the first refusal above) is it still
        // `error.fx.noRate`.
        //
        // The implied rate stays on this posting (`exchange_rate`, as applied) and is
        // NOT saved to `exchange_rates`. A transfer's figures carry its fees and
        // spread, and a saved row would be found by every later on-or-before lookup
        // for that currency — the shadowing that the 1:1 pins caused (#820/#822).
        //
        // `partnerValued` (a leg with no rate on or before the date, while its
        // partner has one) takes this path without being looked up at all, so no
        // later rate is used for it or saved under its date.
        if let i = partnerValued ?? unrated?.index {
            let accountLegs = legs.indices.filter { legs[$0].accountId != nil }
            guard accountLegs.count == 2, let other = accountLegs.first(where: { $0 != i }) else {
                throw unrated?.error ?? I18nError("error.fx.noRate", [:], "No exchange rate")   // unreachable: partnerValued implies two account legs
            }
            // A carried base-currency leg keeps its exact figure (#944): rounding the
            // partner to the base's precision would leave that leg's sub-minor amount
            // unbalanced and invent an fx leg for the difference. `other` is the
            // anchor — partnerValued is never a base-currency leg, which is always
            // rated — so roundSum pairs it with the carried base leg's exact figure.
            legs[i].amountBase = Currencies.roundSum(-legs[other].amountBase)
            legs[i].exchangeRate = legs[i].amount != 0
                ? ((legs[i].amountBase / legs[i].amount) * 1e6).rounded() / 1e6 : 0
        }
        return legs
    }

    /// Whatever Σ amount_base leaves becomes an explicit fx equity leg, so the
    /// entry balances to the base currency's smallest unit (no tolerance). Every
    /// leg is already at that precision (resolveLegs), so the residue is too: a
    /// dinar ledger's one-fils residue gets its leg (#926).
    private static func appendResidue(_ db: Database, _ ledgerId: String, _ base: String,
                                      _ legs: inout [ResolvedLeg], exact: Bool = false) throws {
        // `exact`: a carried rebuild may hold a base figure finer than the base's
        // precision (a pre-#926 yen leg, #944). Rounding the residue would drop it
        // and the seal trigger would refuse the entry, so book whatever roundSum
        // leaves, sub-minor unit or not.
        let sum = legs.reduce(0.0) { $0 + $1.amountBase }
        let residue = exact ? Currencies.roundSum(sum) : Currencies.roundToMinorUnits(sum, for: base)
        if exact ? residue != 0 : abs(residue) >= Currencies.halfMinorUnit(for: base) {
            let sys = try ensureSystemCategories(db, ledgerId)
            legs.append(categoryLeg(nil, sys.fx, exact ? -residue : Currencies.roundToMinorUnits(-residue, for: base), base, nil))
        }
    }

    private static func categoryMeta(_ db: Database, _ legs: [ResolvedLeg]) throws -> [String: (kind: String, system: String?)] {
        let ids = Array(Set(legs.compactMap { $0.categoryId }))
        if ids.isEmpty { return [:] }
        let ph = ids.map { _ in "?" }.joined(separator: ",")
        var out: [String: (kind: String, system: String?)] = [:]
        for r in try Row.fetchAll(db, sql: "SELECT id, kind, system FROM categories WHERE id IN (\(ph))",
                                  arguments: StatementArguments(ids)) {
            out[r["id"]] = (r["kind"], r["system"])
        }
        return out
    }

    /// The kind label must match the postings shape (web `validateShape`).
    /// `amountsCarried`: the account legs are the stored ones, same accounts and
    /// amounts (a rebuild that changed no amount), so the same-currency rule,
    /// which judges amounts a write sets, is not applied to them (#928).
    private static func validateShape(_ kind: Kind, _ legs: [ResolvedLeg],
                                      _ meta: [String: (kind: String, system: String?)],
                                      amountsCarried: Bool = false) throws {
        let acct = legs.filter { $0.accountId != nil }
        let cats = legs.filter { $0.accountId == nil }
        if legs.count < 2 || acct.count < 1 {
            throw I18nError("error.entry.minPostings", [:], "An entry needs at least two postings including an account leg")
        }
        func sysOf(_ l: ResolvedLeg) -> String? { l.categoryId.flatMap { meta[$0]?.system } }
        func isEquity(_ l: ResolvedLeg) -> Bool { l.categoryId != nil && meta[l.categoryId!]?.kind == "equity" }
        let equity = cats.filter(isEquity)
        let plain = cats.filter { !isEquity($0) }

        switch kind {
        case .transfer:
            if acct.count != 2 { throw I18nError("error.transfer.twoLegs", [:], "A transfer has exactly two account legs") }
            if !plain.isEmpty { throw I18nError("error.transfer.noCategory", [:], "A transfer has no category leg") }
            // These four lived in `postTransfer`, which is ONE caller. Here they
            // run on every write path — `rebuildEntry` and `saveTransaction`
            // included — so no route can post a shape the create path refuses.
            //
            // The same-account case is the one that mattered: the two checks above
            // are satisfied by a "transfer" from an account to ITSELF, so it posted
            // happily, moving money nowhere while looking real in the feed.
            if acct[0].accountId == acct[1].accountId {
                throw I18nError("error.transfer.sameAccount", [:], "Pick two different accounts")
            }
            // The zero and sign checks judge the amounts a write SETS. A rebuild
            // that only carries the stored legs through is not judged (#936): a
            // pre-#926 yen transfer stored below one yen (0.01) is a real stored
            // amount, and must never block a date edit or a base change. The
            // same-account check above still applies, and a write that sets an
            // amount still is.
            if !amountsCarried {
                // As stored, to the currency's own precision (#926): a 0.4 yen
                // leg rounds to 0 and moved nothing. `r2` here let it through,
                // because the yen has no cents to round to.
                if acct.contains(where: { Currencies.roundToMinorUnits($0.amount, for: $0.currency) == 0 }) {
                    throw I18nError("error.transfer.amountGt0", [:], "Transfer amount must be greater than 0")
                }
                // One leg out, one leg in. Subsumes postTransfer's `receivedGt0`, and
                // catches the sign errors that check could not see.
                if !(acct.contains { $0.amount < 0 } && acct.contains { $0.amount > 0 }) {
                    throw I18nError("error.transfer.receivedGt0", [:], "Received amount must be greater than 0")
                }
            }
            // Two accounts in the SAME currency must agree. Otherwise
            // `appendResidue` force-balances the difference into the FX equity
            // leg, disguising a typo as an exchange-rate difference between two
            // accounts that cannot have one. To the currency's minor unit, as
            // stored (#928): the legs are already rounded (`resolveLegs`), and a
            // sum taken at the cent let a dinar 1.234 / 1.230 through. Amounts a
            // rebuild only carries through (a date or note edit, a base change)
            // are not judged: an older transfer saved a cent apart stays as it
            // is, and is repaired only when someone edits its amounts.
            if !amountsCarried, acct[0].currency == acct[1].currency,
               !Currencies.sameStoredAmount(acct[0].amount, -acct[1].amount, for: acct[0].currency) {
                throw I18nError("error.transfer.sameCurrencyMismatch", [:],
                                "Same-currency transfer amounts must match")
            }
            if equity.contains(where: { sysOf($0) != "fx" }) { throw I18nError("error.transfer.fxOnly", [:], "Only the FX residue may balance a transfer") }
        case .interledger:
            // One half of a cross-ledger transfer: the account leg that moved, and
            // the interledger equity leg saying it left (or joined) these books.
            // Mirrors the audit's kind-shape clause exactly — "no route can post a
            // shape the create path refuses" cuts both ways.
            let ok = acct.count == 1 && plain.isEmpty
                && equity.contains(where: { sysOf($0) == "interledger" })
                && equity.allSatisfy { sysOf($0) == "interledger" || sysOf($0) == "fx" }
            if !ok {
                throw I18nError("error.entry.equityShape", ["kind": kind.rawValue],
                                "An interledger entry is one account leg against the interledger equity category")
            }
        case .opening, .adjustment:
            let want = kind == .opening ? "opening" : "adjustment"
            let ok = acct.count == 1 && plain.isEmpty
                && equity.contains(where: { sysOf($0) == want })
                && equity.allSatisfy { sysOf($0) == want || sysOf($0) == "fx" }
            if !ok { throw I18nError("error.entry.equityShape", ["kind": kind.rawValue], "An \(kind.rawValue) entry is one account leg against the \(want) equity category") }
        default: // income / expense / refund
            // One purchase may be paid from SEVERAL accounts (split tender), so the
            // count is no longer pinned at 1. `legs.count < 2 || acct.count < 1` above
            // already guarantees at least one account leg, so nothing weaker is needed
            // here. Invariant I7 never asked for exactly one — see the plan header.
            if plain.count < 1 { throw I18nError("error.entry.needCategory", ["kind": kind.rawValue], "A \(kind.rawValue) entry needs a category leg") }
            // One entry is split on at most ONE axis. Several payment legs against
            // several categories is the shape the projection double-counts — it
            // copies the entry's whole `splits` array onto every account-leg row —
            // and it is already refused by `setTransactionSplits` and unreachable
            // from the Add sheet. This is the backstop for both, so no future path
            // can reintroduce it silently.
            if acct.count > 1 && plain.count > 1 {
                throw I18nError("error.split.multiAccount", [:],
                                "Use the grid to split by both account and category")
            }
            if equity.contains(where: { sysOf($0) != "fx" }) { throw I18nError("error.entry.noDirectEquity", [:], "Equity categories cannot be booked directly") }
            // EVERY account leg must be positive, not just the first. `acct[0]` was
            // adequate while there could only be one; with split tender it would wave
            // through a refund whose second leg is negative.
            if kind == .refund && acct.contains(where: { $0.amount <= 0 }) {
                throw I18nError("error.refund.positive", [:], "A refund must be positive")
            }
        }
    }

    /// Which kind of pending a row is, given the day. The ONE definition — the insert
    /// and the refresh both call it, so a new row and a refreshed row can never
    /// disagree about the same facts.
    ///
    /// nil for a confirmed entry: `pending_kind` is only meaningful while pending, and
    /// `status = 'pending'` iff `pending_kind IS NOT NULL` is the invariant the column
    /// is worth having. SQLite cannot express that as a CHECK without rebuilding
    /// `entries`, so it is held by this function being the only writer.
    static func pendingKind(status: Status, date: String, today: String) -> String? {
        guard status == .pending else { return nil }
        return date > today ? "upcoming" : "due"
    }

    /// Bring `entries.pending_kind` in line with the calendar.
    ///
    /// `pending_kind` is a CACHE of one rule — a pending row dated after `today` is
    /// `upcoming`, otherwise it is `due` — and that rule's answer changes at midnight
    /// without anything touching the row. So this runs in BOTH directions, and runs
    /// often: at launch, on foreground, on a day change, and after each write. A row
    /// cannot sit in the impossible state "pending, dated next month".
    ///
    /// Deliberately NOT routed through `Apply`. This is derived state catching up with
    /// the date, not something the user did: pushing it through the mutation chokepoint
    /// would queue a CloudKit mutation, re-plan notifications and reload widgets for
    /// every row, every day, attributed to nobody. Each device refreshes its own copy
    /// and they all compute the same answer from the same date.
    ///
    /// `updated_at` is left alone for the same reason — this is not an edit.
    ///
    /// Returns the number of rows whose kind changed, which is what the tests assert on.
    @discardableResult
    public static func refreshPendingKind(_ db: Database, today: String) throws -> Int {
        // Confirmed rows have no kind at all; clearing them here keeps a row that was
        // confirmed from carrying a stale 'due' forever.
        var changed = 0
        // Confirmed rows have no kind; clearing keeps a row that was confirmed from
        // carrying a stale 'due' forever.
        try db.execute(sql: """
            UPDATE entries SET pending_kind = NULL
             WHERE status = 'confirmed' AND pending_kind IS NOT NULL
            """)
        changed += db.changesCount

        // `IS NOT` rather than `<>` so a NULL kind counts as needing the write. The two
        // arms are the SQL form of `pendingKind(status:date:today:)`; that function is
        // the definition, this is it applied in bulk.
        for (kind, op) in [("upcoming", ">"), ("due", "<=")] {
            try db.execute(sql: """
                UPDATE entries SET pending_kind = ?
                 WHERE status = 'pending' AND date \(op) ? AND pending_kind IS NOT ?
                """, arguments: [kind, today, kind])
            changed += db.changesCount
        }
        return changed
    }

    /// Double-submit backstop hash; nil when time is nil (parity with the web).
    ///
    /// NOT computed for template-generated entries, and that is deliberate. This
    /// guard exists for a person tapping save twice. The scheduler legitimately
    /// creates several near-identical entries for ONE payment — each half of a
    /// 50/50 split, each instalment paid the same day — which are indistinguishable
    /// by date, time, description and amount because they genuinely are alike. They
    /// have their own protections: the instalment cap, and occurrence tracking.
    ///
    /// They used to escape this by accident (no time meant no hash). Giving them a
    /// time made the accident load-bearing and broke splits, so the exemption is now
    /// stated rather than implied.
    ///
    /// Each account leg is formatted at its own currency's precision — 3 for
    /// KWD/BHD, 0 for JPY, default 2 — with JS `toFixed` rounding (`jsToFixed`),
    /// so a three-decimal ledger doesn't treat 1.001 and 1.002 as the same
    /// amount and ties hash identically on both engines. Mirrored in the web's
    /// `dedupHash` (frontend/lib/db/core/entries.ts) — the two apps share the
    /// index. Existing stored hashes are not re-migrated.
    static func dedupHash(_ date: String, _ time: String?, _ description: String, _ legs: [ResolvedLeg]) -> String? {
        guard let time else { return nil }
        let acct = legs.filter { $0.accountId != nil }
            .map { "\($0.accountId!):\(jsToFixed($0.amount, Currencies.minorUnits(for: $0.currency)))" }
            .sorted().joined(separator: ",")
        return Pack.sha256Hex(Data("\(date)|\(time)|\(description)|\(acct)".utf8))
    }

    private static func insertPostings(_ db: Database, _ entryId: String, _ legs: [ResolvedLeg]) throws {
        for (i, l) in legs.enumerated() {
            try db.execute(sql: """
                INSERT INTO postings (id,entry_id,account_id,category_id,amount,currency,amount_base,exchange_rate,orig_amount,orig_currency,memo,cleared_at,sort_order)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)
                """, arguments: [l.id, entryId, l.accountId, l.categoryId, l.amount, l.currency,
                                 l.amountBase, l.exchangeRate, l.origAmount, l.origCurrency, l.memo, l.clearedAt, i])
        }
    }

    // MARK: postEntry

    @discardableResult
    public static func postEntry(_ db: Database, _ e: NewEntry) throws -> String {
        let entryId = e.id ?? newId("e")
        let ts = e.timestamp ?? ISO8601DateFormatter().string(from: Date())
        let status = e.status ?? .confirmed
        let base = try ledgerBase(db, e.ledgerId)

        var legs = try resolveLegs(db, e.ledgerId, e.date, base, e.legs, e.kind)
        if case .category(let autoCat) = e.autoBalance {
            if let cid = autoCat {
                guard let catLedger = try String.fetchOne(db, sql:
                    "SELECT ledger_id FROM categories WHERE id = ?", arguments: [cid]) else {
                    throw I18nError("error.notFound.category", [:], "Category does not exist")
                }
                if catLedger != e.ledgerId {
                    throw I18nError("error.category.otherLedger", [:], "Category belongs to a different ledger")
                }
            }
            let acctSum = Currencies.roundToMinorUnits(legs.filter { $0.accountId != nil }.reduce(0.0) { $0 + $1.amountBase }, for: base)
            legs.append(categoryLeg(nil, autoCat, Currencies.roundToMinorUnits(-acctSum, for: base), base, nil))
        }

        // nil → resolve a counterparty from the description (resolver returns nil
        // when nothing matches).
        var description = e.description
        var notes = e.notes
        var kind = e.kind
        var counterpartyId: String? = try e.counterpartyId ?? resolveCounterpartyIdByName(db, e.description)
        var appliedRuleIds: [String]? = nil
        var tagIdsAdd: [String]? = nil
        var reviewedAt: String? = nil

        // Rules engine — income/expense/refund only, mirroring the web's hook.
        let ruled: Set<Kind> = [.income, .expense, .refund]
        if !e.skipRules && ruled.contains(kind) {
            let rules = try Rules.activeRules(db, e.ledgerId)
            // The rules engine sees ONE synthetic transaction for the whole entry.
            // Amount is the SUM of every account leg (so a rule matching ">= 100"
            // fires on a 60 + 40 split tender), and the account is the LARGEST leg
            // (an account-matching rule has to pick one, and the biggest payer is
            // the least surprising choice; on a tie the FIRST leg wins, since ties
            // never satisfy the strict `<` predicate `max(by:)` uses). Deriving
            // either from `legs.first` made a splits rule rebuild the category legs
            // against one leg's amount, leaving the entry unbalanced and aborting
            // the seal.
            let acctLegs = legs.filter { $0.accountId != nil }
            // Rule conditions match on `nativeAmount`/`currency`. Across legs in different
            // currencies their raw sum is not a quantity in any currency, so fall back to the
            // ledger base, which is comparable. When every leg shares a currency — including
            // every single-account entry — this is exactly the old value.
            let legCcys = Set(acctLegs.map(\.currency))
            let sharedCcy: String? = legCcys.count == 1 ? legCcys.first : nil
            // The native total is in the legs' shared currency; across currencies it is
            // only bookkeeping for the split fractions below, kept at the base's.
            let nativeCcy = sharedCcy ?? base
            let acctTotal = Currencies.roundToMinorUnits(acctLegs.reduce(0.0) { $0 + $1.amount }, for: nativeCcy)
            let acctTotalBase = Currencies.roundToMinorUnits(acctLegs.reduce(0.0) { $0 + $1.amountBase }, for: base)
            if !rules.isEmpty, let acctLeg = acctLegs.max(by: { abs($0.amountBase) < abs($1.amountBase) }) {
                let firstCat = legs.first(where: { $0.accountId == nil })
                let synthetic = Tx(
                    id: entryId, merchant: description, category: firstCat?.categoryId,
                    amount: acctTotalBase, account: acctLeg.accountId!, date: e.date,
                    pending: status == .pending, ledgerId: e.ledgerId,
                    currency: sharedCcy ?? base,
                    nativeAmount: sharedCcy != nil ? acctTotal : acctTotalBase, time: e.time, kind: kind.rawValue,
                    counterpartyId: counterpartyId, tags: [], note: notes,
                    sourceTemplateId: e.sourceTemplateId, refundedTransactionId: e.refundedEntryId)
                // A single transaction cannot be split by both account and category —
                // the rule `setTransactionSplits` enforces in as many words
                // (Transactions.swift:50-53) and the Add sheet enforces by making
                // the two mutually exclusive. The rules engine was the one path
                // that broke it, and the projection then copies the whole `splits`
                // array onto EVERY account-leg row, so the entry's categories are
                // summed once per payment leg: a $100 purchase reported $140 of one
                // category and $60 of another, and budgets alerted at twice the
                // real spend. The rule's other actions still apply.
                var patch = RulesEngine.applyRules(synthetic, rules, allowSplits: acctLegs.count <= 1)
                try RuleRefs.prune(db, &patch, ledgerId: e.ledgerId)
                if !patch.appliedRuleIds.isEmpty {
                    if let m = patch.merchant { description = m }
                    if let n = patch.note { notes = n }
                    if let k = patch.kind, let kk = Kind(rawValue: k), ruled.contains(kk) { kind = kk }
                    if case .set(let cp) = patch.counterpartyId { counterpartyId = cp }
                    if case .set(let cat) = patch.categoryId, let i = legs.firstIndex(where: { $0.accountId == nil }) {
                        legs[i].categoryId = cat
                    }
                    if let splits = patch.splits, splits.count >= 2 {
                        // Replace category legs with fraction-derived ones over the
                        // account leg; the last split absorbs the rounding remainder
                        // in BOTH native and base space (else rounding drift mints a
                        // phantom sys:fx residue on cross-currency entries).
                        let ratio = acctTotal != 0 ? acctTotalBase / acctTotal : 1
                        legs.removeAll { $0.accountId == nil }
                        var remaining = acctTotal
                        var remainingBase = acctTotalBase
                        for (i, s) in splits.enumerated() {
                            let isLast = i == splits.count - 1
                            let portion = Currencies.roundToMinorUnits(isLast ? remaining : acctTotal * s.fraction, for: nativeCcy)
                            remaining = Currencies.roundToMinorUnits(remaining - portion, for: nativeCcy)
                            let catBase = Currencies.roundToMinorUnits(isLast ? -remainingBase : -portion * ratio, for: base)
                            remainingBase = Currencies.roundToMinorUnits(remainingBase + catBase, for: base)
                            legs.append(categoryLeg(nil, s.categoryId, catBase, base, s.description))
                        }
                    }
                    if patch.reviewed { reviewedAt = ts }
                    if let t = patch.tagIdsAdd, !t.isEmpty { tagIdsAdd = t }
                    appliedRuleIds = patch.appliedRuleIds
                }
            }
        }

        try appendResidue(db, e.ledgerId, base, &legs)
        try validateShape(kind, legs, try categoryMeta(db, legs))

        let sp = "pe_\(newId(""))".replacingOccurrences(of: "-", with: "")
        try db.execute(sql: "SAVEPOINT \(sp)")
        do {
            let appliedJson = appliedRuleIds.flatMap { try? String(data: JSONEncoder().encode($0), encoding: .utf8) } ?? nil
            try db.execute(sql: """
                INSERT INTO entries (id,ledger_id,date,time,description,kind,status,pending_kind,confirmed_at,counterparty_id,refunded_entry_id,source_template_id,occurrence_date,group_id,notes,applied_rule_ids,reviewed_at,dedup_hash,sealed,created_at,updated_at)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,0,?,?)
                """, arguments: [entryId, e.ledgerId, e.date, e.time, description, kind.rawValue, status.rawValue,
                                 // Stamped here so `pending + NULL` is never a state the
                                 // database passes through, not even between the insert
                                 // and the reproject that follows it.
                                 pendingKind(status: status, date: e.date,
                                             today: String(ISO8601DateFormatter().string(from: Date()).prefix(10))),
                                 status == .confirmed ? ts : nil, counterpartyId, e.refundedEntryId, e.sourceTemplateId, e.occurrenceDate,
                                 e.groupId, notes, appliedJson, reviewedAt,
                                 (e.allowDuplicate || e.sourceTemplateId != nil) ? nil : dedupHash(e.date, e.time, description, legs), ts, ts])
            try insertPostings(db, entryId, legs)
            // Rule-added tags land inside the same SAVEPOINT (the entry row exists).
            for tagId in tagIdsAdd ?? [] {
                try db.execute(sql: "INSERT OR IGNORE INTO entry_tags (entry_id, tag_id) VALUES (?, ?)", arguments: [entryId, tagId])
            }
            try db.execute(sql: "UPDATE entries SET sealed = 1 WHERE id = ?", arguments: [entryId])
            try db.execute(sql: "RELEASE \(sp)")
        } catch {
            try? db.execute(sql: "ROLLBACK TO \(sp)")
            try? db.execute(sql: "RELEASE \(sp)")
            throw error
        }
        return entryId
    }

    /// An account's currency; "" (two decimals, the ISO default) when there is no
    /// such account, which the write that asked then refuses as before.
    private static func accountCurrency(_ db: Database, _ accountId: String) throws -> String {
        try String.fetchOne(db, sql: "SELECT currency FROM accounts WHERE id = ?", arguments: [accountId]) ?? ""
    }

    // MARK: postSimple

    public struct SimpleEntryInput: Sendable {
        public var ledgerId: String
        public var accountId: String
        public var amount: Double           // signed, account currency
        public var date: String
        public var description: String
        public var categoryId: String?
        public var kind: Kind?
        public var time: String?
        public var notes: String?
        public var status: Status?
        public var counterpartyId: String?
        public var skipRules: Bool
        public var id: String?
        public var sourceTemplateId: String?
        /// The scheduled occurrence this entry fulfils (yyyy-MM-dd). NULL unless posted
        /// from a template. Lets the occurrence resolve even when `date` differs.
        public var occurrenceDate: String?
        public var refundedEntryId: String?
        /// See `NewEntry.allowDuplicate`.
        public var allowDuplicate: Bool
        public init(ledgerId: String, accountId: String, amount: Double, date: String, description: String,
                    categoryId: String? = nil, kind: Kind? = nil, time: String? = nil, notes: String? = nil,
                    status: Status? = nil, counterpartyId: String? = nil, skipRules: Bool = false, id: String? = nil,
                    sourceTemplateId: String? = nil, occurrenceDate: String? = nil, refundedEntryId: String? = nil,
                    allowDuplicate: Bool = false) {
            self.ledgerId = ledgerId; self.accountId = accountId; self.amount = amount; self.date = date
            self.description = description; self.categoryId = categoryId; self.kind = kind; self.time = time
            self.notes = notes; self.status = status; self.counterpartyId = counterpartyId
            self.skipRules = skipRules; self.id = id; self.sourceTemplateId = sourceTemplateId
            self.occurrenceDate = occurrenceDate
            self.refundedEntryId = refundedEntryId
            self.allowDuplicate = allowDuplicate
        }
    }

    /// One account leg + one auto-balanced category leg — addTransaction's shape.
    /// Kind defaults to income/expense by sign.
    @discardableResult
    public static func postSimple(_ db: Database, _ s: SimpleEntryInput) throws -> String {
        let kind = s.kind ?? (s.amount > 0 ? Kind.income : Kind.expense)
        return try postEntry(db, NewEntry(
            id: s.id, ledgerId: s.ledgerId, date: s.date, time: s.time, description: s.description,
            kind: kind, status: s.status, legs: [.account(AccountLeg(accountId: s.accountId, amount: s.amount))],
            autoBalance: .category(s.categoryId), notes: s.notes, counterpartyId: s.counterpartyId,
            refundedEntryId: s.refundedEntryId, sourceTemplateId: s.sourceTemplateId,
            occurrenceDate: s.occurrenceDate, skipRules: s.skipRules,
            allowDuplicate: s.allowDuplicate))
    }

    /// Resolve a client Tx id (a posting id) — or an entry id — to its entry +
    /// primary account-leg posting. Mirrors `resolveEntryRef`.
    public struct EntryRef: Sendable { public let entryId: String; public let postingId: String?; public let accountId: String? }
    public static func resolveEntryRef(_ db: Database, _ id: String) throws -> EntryRef? {
        if let p = try Row.fetchOne(db, sql: "SELECT id, entry_id, account_id FROM postings WHERE id = ?", arguments: [id]) {
            return EntryRef(entryId: p["entry_id"], postingId: p["id"], accountId: p["account_id"])
        }
        if try Int.fetchOne(db, sql: "SELECT 1 FROM entries WHERE id = ?", arguments: [id]) == nil { return nil }
        let leg = try Row.fetchOne(db, sql:
            "SELECT id, account_id FROM postings WHERE entry_id = ? AND account_id IS NOT NULL ORDER BY sort_order LIMIT 1",
            arguments: [id])
        return EntryRef(entryId: id, postingId: leg?["id"], accountId: leg?["account_id"])
    }

    /// Two account legs (from −amount, to +amount) + any FX residue — the
    /// double-entry transfer. Same-currency requires matching magnitudes.
    @discardableResult
    public static func postTransfer(_ db: Database, ledgerId: String? = nil, fromAccountId: String,
                                    toAccountId: String, fromAmount: Double, toAmount: Double? = nil,
                                    date: String, time: String? = nil, note: String? = nil,
                                    sourceTemplateId: String? = nil, occurrenceDate: String? = nil,
                                    id: String? = nil,
                                    timestamp: String? = nil,
                                    status: Status? = nil, tagIds: [String]? = nil) throws -> String {
        let fromAmt = abs(fromAmount)
        if fromAmt == 0 { throw I18nError("error.transfer.amountGt0", [:], "Transfer amount must be greater than 0") }
        if fromAccountId == toAccountId { throw I18nError("error.transfer.sameAccount", [:], "Pick two different accounts") }
        guard let from = try Row.fetchOne(db, sql: "SELECT ledger_id, currency, name FROM accounts WHERE id = ?", arguments: [fromAccountId]),
              let to = try Row.fetchOne(db, sql: "SELECT currency, name FROM accounts WHERE id = ?", arguments: [toAccountId]) else {
            throw I18nError("error.notFound.account", [:], "Account not found")
        }
        let lid = ledgerId ?? (from["ledger_id"] as String)
        let fromCcy: String = from["currency"], toCcy: String = to["currency"]
        let typedTo = toAmount.map(abs)
        if let typedTo, !(typedTo > 0) { throw I18nError("error.transfer.receivedGt0", [:], "Received amount must be greater than 0") }
        var outAmt = fromAmt
        let toAmt: Double
        if fromCcy == toCcy {
            // Compared as stored (#928): 10.004 and 10.006 would be 10.00 and 10.01.
            if let typedTo, !Currencies.sameStoredAmount(fromAmt, typedTo, for: fromCcy) {
                throw I18nError("error.transfer.sameCurrencyMismatch", [:], "Same-currency transfer amounts must match")
            }
            // A same-currency transfer moves ONE amount, as stored: both legs take
            // the rounded figure, so they are valued alike and no fx leg appears
            // between two accounts that cannot have one (10.00 / 10.004 in dollar
            // accounts of a dinar ledger valued the sides 3.774 and 3.775).
            outAmt = Currencies.roundToMinorUnits(fromAmt, for: fromCcy)
            toAmt = outAmt
        } else if let typedTo {
            toAmt = typedTo
        } else {
            toAmt = try convertToBase(db, fromAmt, fromCcy, toCcy, date).amountBase
        }
        let fromName: String = from["name"], toName: String = to["name"]
        let eid = try postEntry(db, NewEntry(
            id: id, ledgerId: lid, date: date, time: time, description: "Transfer", kind: .transfer,
            status: status,
            legs: [.account(AccountLeg(accountId: fromAccountId, amount: -outAmt, memo: "Transfer to \(toName)")),
                   .account(AccountLeg(accountId: toAccountId, amount: toAmt, memo: "Transfer from \(fromName)"))],
            notes: note, sourceTemplateId: sourceTemplateId, occurrenceDate: occurrenceDate,
            timestamp: timestamp, skipRules: true))
        for tagId in (tagIds ?? []) {
            try db.execute(sql: "INSERT OR IGNORE INTO entry_tags (entry_id, tag_id) VALUES (?, ?)", arguments: [eid, tagId])
        }
        return eid
    }

    /// One account leg against the `adjustment` equity category — the manual
    /// balance-reconciliation entry. A delta that rounds to zero in the account's
    /// currency is a silent no-op.
    @discardableResult
    public static func postAdjustment(_ db: Database, ledgerId: String, accountId: String, delta: Double,
                                      date: String, time: String? = nil, note: String? = nil, source: String? = nil,
                                      id: String? = nil, timestamp: String? = nil) throws -> String? {
        // To the account currency's own precision (#926).
        let delta = Currencies.roundToMinorUnits(delta, for: try accountCurrency(db, accountId))
        if delta == 0 { return nil }
        let sys = try ensureSystemCategories(db, ledgerId)
        return try postEntry(db, NewEntry(
            id: id, ledgerId: ledgerId, date: date, time: time,
            description: source == "reconcile" ? "Reconciliation adjustment" : "Balance adjustment",
            kind: .adjustment, legs: [.account(AccountLeg(accountId: accountId, amount: delta))],
            autoBalance: .category(sys.adjustment), notes: note, timestamp: timestamp, skipRules: true))
    }

    /// The opening-balance entry (`open-<accountId>`), one account leg against
    /// the `opening` equity category. Idempotent; zero amount → no entry (nil).
    /// The opening leg is pre-cleared (cleared_at = ts) — it IS the reconcile
    /// anchor (web entries.ts:481).
    @discardableResult
    public static func postOpening(_ db: Database, ledgerId: String, accountId: String, amount: Double,
                                   date: String, timestamp: String? = nil) throws -> String? {
        let amount = Currencies.roundToMinorUnits(amount, for: try accountCurrency(db, accountId))
        if amount == 0 { return nil }
        let id = "open-\(accountId)"
        if try Int.fetchOne(db, sql: "SELECT 1 FROM entries WHERE id = ?", arguments: [id]) != nil { return id }
        let sys = try ensureSystemCategories(db, ledgerId)
        let ts = timestamp ?? ISO8601DateFormatter().string(from: Date())
        return try postEntry(db, NewEntry(
            id: id, ledgerId: ledgerId, date: date, description: "Opening balance", kind: .opening,
            legs: [.account(AccountLeg(accountId: accountId, amount: amount, clearedAt: ts))],
            autoBalance: .category(sys.opening), timestamp: ts, skipRules: true))
    }

    /// Delete the whole entry (postings cascade) then recompute touched accounts.
    @discardableResult
    public static func deleteEntry(_ db: Database, _ entryId: String) throws -> [String] {
        let accts = try String.fetchAll(db, sql:
            "SELECT DISTINCT account_id FROM postings WHERE entry_id = ? AND account_id IS NOT NULL",
            arguments: [entryId]).sorted()
        try db.execute(sql: "DELETE FROM entries WHERE id = ?", arguments: [entryId])
        for id in accts { try recomputeAccountFromPostings(db, id) }
        return accts
    }

    // MARK: rebuildEntry (the edit path)

    /// A patch field: `.keep` (absent) vs `.set(value)` (present, incl. null).
    public enum Field<T: Sendable>: Sendable { case keep, set(T) }

    public struct EntryPatch: Sendable {
        public var date: Field<String> = .keep
        public var time: Field<String?> = .keep
        public var description: Field<String> = .keep
        public var kind: Field<Kind> = .keep
        public var notes: Field<String?> = .keep
        public var counterpartyId: Field<String?> = .keep
        public var refundedEntryId: Field<String?> = .keep
        public var status: Field<Status> = .keep
        public var legs: Field<[Leg]> = .keep
        public init() {}
    }

    /// Whether a rebuild's account legs are the stored ones: the same accounts
    /// with the same amounts, as a multiset (#928).
    ///
    /// Compared against the amounts the write SUPPLIED, not against the ones
    /// `resolveLegs` rounds them to (#936): a rebuild that changes no amount
    /// carries the stored figures through, even where the currency's precision
    /// would round them (a pre-#926 yen transfer stored −1000.49 / +1000.50). A
    /// write that DOES set an amount is judged on what it set.
    /// Mirror of the web's `sameAccountAmounts`.
    private static func sameAccountAmounts(_ stored: [Row], _ inputs: [Leg]) -> Bool {
        let byKey: ([(String, Double)]) -> [(String, Double)] = {
            $0.sorted { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
        }
        let before = byKey(stored.compactMap { r in (r["account_id"] as String?).map { ($0, r["amount"] as Double) } })
        let after = byKey(inputs.compactMap { leg -> (String, Double)? in
            if case .account(let a) = leg { return (a.accountId, a.amount) }
            return nil
        })
        return before.count == after.count && zip(before, after).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    private static func rowToResolved(_ r: Row) -> ResolvedLeg {
        ResolvedLeg(id: r["id"], accountId: r["account_id"], categoryId: r["category_id"],
                    amount: r["amount"], currency: r["currency"], amountBase: r["amount_base"],
                    exchangeRate: (r["exchange_rate"] as Double?) ?? 1, memo: r["memo"],
                    origAmount: r["orig_amount"], origCurrency: r["orig_currency"], clearedAt: r["cleared_at"])
    }

    /// Unseal → patch header → (maybe) rewrite legs → reseal → recompute touched
    /// accounts. Mirrors the web `rebuildEntry`. Returns the touched account ids.
    ///
    /// `recompute: false` skips the per-account balance recompute and leaves it to
    /// the caller, who gets the touched accounts back. A bulk caller (the base
    /// change) recomputes each account once at the end: per entry, it summed the
    /// account's every posting each time, which made a base change quadratic.
    @discardableResult
    public static func rebuildEntry(_ db: Database, _ entryId: String, _ patch: EntryPatch, recompute: Bool = true) throws -> [String] {
        guard let cur = try Row.fetchOne(db, sql: "SELECT * FROM entries WHERE id = ?", arguments: [entryId]) else { return [] }
        let oldLegRows = try Row.fetchAll(db, sql: "SELECT * FROM postings WHERE entry_id = ? ORDER BY sort_order", arguments: [entryId])
        var touched = Set(oldLegRows.compactMap { (r: Row) -> String? in r["account_id"] })

        let ledgerId: String = cur["ledger_id"]
        let base = try ledgerBase(db, ledgerId)
        let curDate: String = cur["date"]
        let curKind: String = cur["kind"]
        let curStatus: String = cur["status"]
        var date = curDate
        if case .set(let d) = patch.date { date = d }
        var kind = Kind(rawValue: curKind) ?? .expense
        if case .set(let k) = patch.kind { kind = k }
        let ts = ISO8601DateFormatter().string(from: Date())

        let dateChanged: Bool = { if case .set(let d) = patch.date { return d != curDate }; return false }()
        let legsProvided: Bool = { if case .set = patch.legs { return true }; return false }()
        let mustRebuildLegs = legsProvided || dateChanged

        let sp = "re_" + newId("x").replacingOccurrences(of: "-", with: "")
        try db.execute(sql: "SAVEPOINT \(sp)")
        do {
            try db.execute(sql: "UPDATE entries SET sealed = 0 WHERE id = ?", arguments: [entryId])

            var sets: [String] = []
            var bind: [DatabaseValueConvertible?] = []
            if case .set(let v) = patch.date { sets.append("date = ?"); bind.append(v) }
            if case .set(let v) = patch.time { sets.append("time = ?"); bind.append(v) }
            if case .set(let v) = patch.description { sets.append("description = ?"); bind.append(v) }
            if case .set(let v) = patch.kind { sets.append("kind = ?"); bind.append(v.rawValue) }
            if case .set(let v) = patch.notes { sets.append("notes = ?"); bind.append(v) }
            if case .set(let v) = patch.counterpartyId { sets.append("counterparty_id = ?"); bind.append(v) }
            if case .set(let v) = patch.refundedEntryId { sets.append("refunded_entry_id = ?"); bind.append(v) }
            if case .set(let v) = patch.status, v.rawValue != curStatus {
                sets.append("status = ?"); bind.append(v.rawValue)
                if v == .confirmed { sets.append("confirmed_at = ?"); bind.append(ts) } else { sets.append("confirmed_at = NULL") }
            }
            sets.append("updated_at = ?"); bind.append(ts); bind.append(entryId)
            try db.execute(sql: "UPDATE entries SET \(sets.joined(separator: ", ")) WHERE id = ?", arguments: StatementArguments(bind))

            var rebuiltLegs: [ResolvedLeg]? = nil
            if mustRebuildLegs {
                var inputs: [Leg]
                if case .set(let provided) = patch.legs {
                    inputs = provided
                } else {
                    let fxId = try String.fetchOne(db, sql: "SELECT id FROM categories WHERE ledger_id = ? AND system = 'fx'", arguments: [ledgerId])
                    inputs = oldLegRows.compactMap { r -> Leg? in
                        let catId: String? = r["category_id"]
                        if catId != nil && catId == fxId { return nil }
                        if let acctId: String = r["account_id"] {
                            // Preserve the foreign-entry display fields + reconcile mark across a
                            // date-only re-lock (amount_base/rate are recomputed; these are not).
                            return .account(AccountLeg(accountId: acctId, amount: r["amount"], memo: r["memo"], id: r["id"],
                                origAmount: r["orig_amount"], origCurrency: r["orig_currency"], clearedAt: r["cleared_at"]))
                        }
                        // A split cell keeps what was typed into it: the date moves its
                        // base value, not the ¥1,200 the user entered.
                        return .category(CategoryLeg(categoryId: catId, amountBase: r["amount_base"], memo: r["memo"], id: r["id"],
                                                     origAmount: r["orig_amount"], origCurrency: r["orig_currency"]))
                    }
                }
                try db.execute(sql: "DELETE FROM postings WHERE entry_id = ?", arguments: [entryId])
                // Whether this rebuild carries the stored account legs through
                // unchanged (#936): the same accounts, with the amounts the write
                // supplied. A carried leg keeps its stored amount verbatim — the
                // currency's precision would round a pre-#926 yen figure (stored
                // −1000.49) to whole yen, and the two sides of a same-currency
                // transfer would then differ (1000 against 1001), which the
                // same-currency rule refuses.
                let carried = sameAccountAmounts(oldLegRows, inputs)
                var resolved = try resolveLegs(db, ledgerId, date, base, inputs, kind, carriedAmounts: carried)
                if !legsProvided {
                    // date-only re-lock: scale kept category legs by newSum/oldSum.
                    let oldSum = oldLegRows.filter { ($0["account_id"] as String?) != nil }.reduce(0.0) { $0 + ($1["amount_base"] as Double) }
                    let newSum = resolved.filter { $0.accountId != nil }.reduce(0.0) { $0 + $1.amountBase }
                    let scale = oldSum != 0 ? newSum / oldSum : 1
                    // scale 1 means the account side did not move: keep the category
                    // legs exactly. Rounding × 1 to the base's precision would strip a
                    // carried legacy cent (a pre-#926 yen expense's 1000.49, #944).
                    if scale != 1 {
                        for i in resolved.indices where resolved[i].accountId == nil {
                            resolved[i].amountBase = Currencies.roundToMinorUnits(resolved[i].amountBase * scale, for: base)
                            resolved[i].amount = resolved[i].amountBase
                        }
                    }
                }
                try appendResidue(db, ledgerId, base, &resolved, exact: carried)
                try validateShape(kind, resolved, try categoryMeta(db, resolved),
                                  amountsCarried: carried)
                try insertPostings(db, entryId, resolved)
                for l in resolved where l.accountId != nil { touched.insert(l.accountId!) }
                rebuiltLegs = resolved
            } else if case .set(let k) = patch.kind, k.rawValue != curKind {
                let current = oldLegRows.map(rowToResolved)
                try validateShape(kind, current, try categoryMeta(db, current))
            }

            // Re-stamp the dedup hash from the entry's EFFECTIVE content — but ONLY
            // for an entry that already has one.
            //
            // `insertEntry` deliberately withholds the hash from two kinds of entry:
            // one the user explicitly allowed as a duplicate, and one posted from a
            // scheduled template (a template legitimately produces identical rows
            // month after month). Re-stamping unconditionally invented a hash for
            // exactly those, which then collided with the entry they were allowed to
            // duplicate — the first edit of an allowed duplicate, e.g. marking it
            // pending, failed with a raw UNIQUE violation.
            //
            // A NULL hash is the only signal available: `allowDuplicate` is not
            // persisted. So the rule is "never create a hash where there wasn't one".
            // The cost is that an entry stored without a time does not gain dedup
            // cover if an edit later gives it one — which is the same carve-out the
            // insert already makes ("nil when time is nil"), and far cheaper than
            // silently revoking a duplicate the user asked for.
            if (cur["dedup_hash"] as String?) != nil {
                var effTime: String? = cur["time"]
                if case .set(let t) = patch.time { effTime = t }
                var effDesc: String = (cur["description"] as String?) ?? ""
                if case .set(let d) = patch.description { effDesc = d }
                let hashLegs = rebuiltLegs ?? oldLegRows.map(rowToResolved)
                try db.execute(sql: "UPDATE entries SET dedup_hash = ? WHERE id = ?",
                               arguments: [dedupHash(date, effTime, effDesc, hashLegs), entryId])
            }

            try db.execute(sql: "UPDATE entries SET sealed = 1 WHERE id = ?", arguments: [entryId])
            try db.execute(sql: "RELEASE \(sp)")
        } catch {
            try? db.execute(sql: "ROLLBACK TO \(sp)")
            try? db.execute(sql: "RELEASE \(sp)")
            throw error
        }

        if recompute { for id in touched.sorted() { try recomputeAccountFromPostings(db, id) } }
        return touched.sorted()
    }

    /// Rebuild a confirmed account's cached balance from its postings.
    ///
    /// Rounded to the account currency's digits, but never fewer than 2 (#926):
    /// the postings are a sum of amounts each stored at most that precise (older
    /// rows at 2 decimals, newer at the currency's own), so this only strips float
    /// dust. A dinar balance keeps its fils; a dollar or yen one is rounded as before.
    public static func recomputeAccountFromPostings(_ db: Database, _ accountId: String) throws {
        let total = try Double.fetchOne(db, sql: """
            SELECT COALESCE(SUM(p.amount), 0) FROM postings p JOIN entries e ON e.id = p.entry_id
             WHERE p.account_id = ? AND e.status = 'confirmed'
            """, arguments: [accountId]) ?? 0
        let digits = max(2, Currencies.minorUnits(for: try accountCurrency(db, accountId)))
        try db.execute(sql: "UPDATE accounts SET current_balance = ROUND(?, ?), updated_at = datetime('now') WHERE id = ?",
                       arguments: [total, digits, accountId])
    }
}
