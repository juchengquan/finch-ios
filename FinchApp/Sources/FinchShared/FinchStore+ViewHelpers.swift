import Foundation
import FinchCore
import GRDB

/// The read / format surface the views call: money formatting (all via Money +
/// the rate map), the active-ledger display-currency, account & budget grouping,
/// attachments, the anomaly check, and UTC day math. Split out of
/// FinchStore.swift; no published state here — these read the core's projected
/// slices. One definition each.
extension FinchStore {

    public var baseCurrency: String {
        ledgers.first { $0.id == activeLedgerId }?.base ?? Money.hubCurrency
    }

    /// The ledger to fall back on when the active one goes away (deleted, or gone
    /// after an import) — the one the DB marks `is_default`.
    ///
    /// **Not `ledgers.first`.** The list is ordered by the user's manual order, then
    /// name; it stopped sorting `is_default` to the top so that activating a ledger
    /// leaves its row where it is. Position therefore no longer means "default", and
    /// `deleteLedger` promotes a new default in SQL — reading `.first` here would
    /// activate a different ledger than the one the DB just promoted.
    public var defaultLedgerId: String {
        (ledgers.first(where: \.isDefault) ?? ledgers.first)?.id ?? ""
    }
    /// Per-ledger display currency (DB-backed via app_state.displayCurrencyByLedger);
    /// defaults to the active ledger's base until the user picks one.
    public var displayCurrency: String { displayCurrencyByLedger[activeLedgerId] ?? baseCurrency }

    /// Currencies offerable as a display currency: the ledger base + any currency
    /// with an exchange rate (so the conversion actually resolves). A `'derived'`
    /// copy is not one — `rateMap` skips it, as the engine's lookup does.
    public var availableDisplayCurrencies: [String] {
        [baseCurrency] + ratedCurrencies.subtracting([baseCurrency]).sorted()
    }
    private var ratedCurrencies: Set<String> {
        Set(exchangeRates.filter { !$0.isDerived }.map(\.currency))
    }

    /// Set the active ledger's display currency (per-ledger).
    public func setDisplayCurrency(_ currency: String) {
        try? apply(.setDisplayCurrency, Args(["ledgerId": .string(activeLedgerId), "currency": .string(currency)]))
    }

    /// The DATA-anchored "today" = the max tx date (falls back to the wall
    /// clock only when there are no transactions). The web anchors the Insights
    /// forecast/digest on the data (demo determinism, no hydration mismatch) — use
    /// this ONLY for those surfaces, minus the weekly digest and the month forecast,
    /// which name a real week or month (`wallToday`). BUDGET CYCLES no longer use it:
    /// they take `budgetToday`, because a cycle that stops advancing when you stop
    /// spending showed last month's budget on the 1st. See `budgetToday`.
    /// Anything that means the literal current day (calendar Today ring,
    /// Today/Yesterday labels, scheduled next-runs, posting dates) must use
    /// `wallToday` — this value lags behind the real date whenever the newest
    /// transaction isn't from today.
    public var today: String { txns.map(\.date).max() ?? Self.isoDay(Date()) }

    /// The real current day (wall clock), for surfaces that mean literal today.
    public var wallToday: String { Self.isoDay(Date()) }

    /// The day BUDGET CYCLES are measured from — the wall clock, deliberately NOT
    /// `today`.
    ///
    /// Budget windows used to be anchored on the data, matching the web, whose two
    /// stated reasons are demo determinism and avoiding a React hydration mismatch
    /// (`no Date() → no hydration mismatch`). Neither applies to a native app: there
    /// is no server render here, and a real ledger is not a fixture.
    ///
    /// What it cost: with the newest transaction on 31 July, opening the app on
    /// 1 August showed JULY's cycle — last month's spend, "0 days left" on every
    /// budget — because the ledger's "today" had not moved. Any quiet spell froze
    /// the cycle at the last thing you recorded.
    ///
    /// Named rather than spelled `wallToday` at each call site so this decision lives
    /// in one place if it is ever revisited.
    public var budgetToday: String { wallToday }

    /// What the Insights highlights are worked out from: the month of the newest
    /// transaction, but budgets as they stand today, like every other budget surface.
    var insightContext: InsightContext {
        InsightContext(txns: txns, accounts: accounts, budgets: budgets, categories: pickableCategories,
                       ledgerId: activeLedgerId, month: String(today.prefix(7)), today: today,
                       budgetToday: budgetToday, currency: baseCurrency)
    }

    public var categoryNodes: [CategoryNode] {
        categories.map { CategoryNode(id: $0.id, parentId: $0.parentId) }
    }
    /// Non-system categories for the active ledger (write-screen pickers), in
    /// projection order. System equity categories (opening/adjustment/fx) are
    /// excluded — they're booked by the engine, never picked by the user.
    public var pickableCategories: [CategoryRow] {
        categories.filter { ($0.kind ?? "") != "equity" }
    }
    /// Counterparties ("merchants") for the active ledger — read surface for
    /// Spotlight indexing and merchant pickers.
    public var merchants: [Counterparty] { counterparties }
    public func categoryName(_ id: String?) -> String? {
        guard let id else { return nil }
        return categoriesById[id]?.name
    }

    /// The leading glyph for a transaction-shaped row — see `RowGlyph`.
    ///
    /// Resolution walks the category's ancestors for an inherited icon/colour, so it
    /// goes through the cached `categoriesById` map: this runs once per visible row per
    /// frame while a feed scrolls, and rebuilding a dictionary per row to do it would
    /// be the expensive way to draw a 18pt symbol.
    /// Internal, not public: `RowGlyph` is an in-module view concern, and the rows that
    /// call this compile into the same module.
    func rowGlyph(categoryId: String?, kind: String?) -> RowGlyph.Glyph {
        let category = categoryId.flatMap { categoriesById[$0] }
        return RowGlyph.resolve(
            kind: kind,
            categoryIcon: category.flatMap { effectiveIcon($0, categoriesById) },
            categoryColorHex: category.map { effectiveColor($0, categoriesById) })
    }

    /// `amount` in `from`, as `to`, on `date` — by the lookup posting uses
    /// (`FxConvert`), not the latest-rate map the display figures use, so a forecast
    /// credits what the write will book. nil without a rate. Reads the database: for
    /// the few conversions a forecast makes, not for a feed.
    func fxConvert(_ amount: Double, from: String, to: String, on date: String) -> Double? {
        guard let q = dbQueue else { return nil }
        return FxConvert.convert(dbQueue: q, amount, from: from, to: to, on: date)
    }

    /// The account screens' forecast, on the wall-clock day — the panel the low-balance
    /// alert plans from (`NotificationPlanner`), over the same rows and rates.
    func forecastPanel(for account: AccountRow) -> AccountForecastPanel? {
        AccountForecastPanel.make(
            account: account, scheduled: scheduled, today: wallToday,
            activity: AccountForecastPanel.activity(
                txns: txns, accounts: accounts,
                convert: { [weak self] in self?.fxConvert($0, from: $1, to: $2, on: $3) }))
    }

    /// What the month forecast needs to value a bill on a foreign-currency account in
    /// base, by the rate posting would use.
    var monthForecastActivity: ForecastActivity {
        AccountForecastPanel.activity(
            txns: txns, accounts: accounts, baseCurrency: baseCurrency,
            convert: { [weak self] in self?.fxConvert($0, from: $1, to: $2, on: $3) })
    }

    public func toBase(_ amount: Double, from currency: String?) -> Double {
        Money.convert(amount, from: currency ?? baseCurrency, to: baseCurrency, rates: rateMap) ?? amount
    }
    /// account-currency → ledger base (public, for the Phase 7 widget snapshot).
    public func baseAmount(_ amount: Double, from currency: String?) -> Double { toBase(amount, from: currency) }

    // MARK: - Attachments (engine is filesystem-agnostic; file cleanup is app-side)

    /// Attachments for a transaction (in-app receipt display).
    public func attachments(for txId: String) -> [AttachmentRow] {
        guard let q = dbQueue else { return [] }
        return (try? Projection.attachments(dbQueue: q, txId: txId)) ?? []
    }
    /// The live attachments directory (next to the DB); the pack reads from here.
    public var attachmentsRoot: URL {
        liveDBURL.deletingLastPathComponent().appendingPathComponent("attachments", isDirectory: true)
    }
    /// Absolute on-disk URL for an attachment (`relPath` already includes "attachments/…").
    public func attachmentURL(for att: AttachmentRow) -> URL {
        attachmentsRoot.deletingLastPathComponent().appendingPathComponent(att.relPath)
    }
    func unlink(relPaths: [String]) {
        let root = attachmentsRoot.deletingLastPathComponent()   // Application Support (relPath includes 'attachments/…')
        for rel in relPaths { try? FileManager.default.removeItem(at: root.appendingPathComponent(rel)) }
    }
    /// Remove an attachment row AND unlink its on-disk file.
    public func removeAttachment(id: String, relPath: String) throws {
        try apply(.removeAttachment, Args(["id": .string(id)]))
        unlink(relPaths: [relPath])
    }
    /// Delete a transaction and offer to undo it (`deleteUndo`). Its receipts'
    /// files stay on disk until the undo expires — see `FinchStore+Undo.swift`.
    ///
    /// A row a scheduled item posted takes its occurrence with it: that occurrence
    /// counts as skipped, so auto-post does not add it back and it does not read
    /// "overdue" (`deleteTransactionSkippingOccurrence`). Undo un-skips it.
    public func deleteTransaction(_ txId: String) throws {
        let captured = captureForUndo([txId])
        try apply(.deleteTransactionSkippingOccurrence, deleteArgs(txId))
        offerUndo(captured, count: 1)
    }

    /// `wallToday`: whether an occurrence is already due is a calendar question.
    private func deleteArgs(_ txId: String) -> Args {
        Args(["id": .string(txId), "today": .string(wallToday)])
    }

    /// Remove files for attachments a write has just orphaned.
    ///
    /// The ledger rows cascade-delete with their entry; the FILES do not, and
    /// the engine is filesystem-agnostic by design. Callers read the paths
    /// BEFORE the write, while the rows still resolve, then call this after —
    /// the order `removeAttachment` uses above.
    ///
    /// Needed because a grid edit can delete a whole card's transaction as a
    /// side effect of `saveTransaction`, which knows nothing about files.
    public func unlinkOrphanedAttachments(relPaths: [String]) {
        unlink(relPaths: relPaths)
    }

    /// Confirm several pending transactions as ONE write.
    ///
    /// The multi-select toolbars used to loop `apply` per row, and every `apply`
    /// fires a full round of post-write work — a whole-ledger reprojection, a widget
    /// rebuild, a Spotlight re-index. Ten selected rows meant ten rounds, all on the
    /// main actor, while ten rows were trying to animate out of the pending section.
    ///
    /// Returns how many ops did NOT throw — which is not the same as rows changed:
    /// the engine treats an unresolvable id as a silent no-op, exactly as the old
    /// per-row loop did. The count exists because `applyBatch` skips a genuinely
    /// rejected op rather than abandoning the rest, so the caller can say what it
    /// could not apply instead of failing silently — see the `bulkConfirm` sites.
    @discardableResult
    public func confirmTransactions(_ ids: [String]) -> Int {
        applyBatch(ids.map { (action: ActionName.confirmTransaction, args: Args(["id": .string($0)])) })
    }

    /// Mark several transactions reviewed as ONE write — the review queue's
    /// "Mark all reviewed", and its per-row swipe (a batch of one, so both paths
    /// count the same way).
    ///
    /// Per-row `setReviewed`, not the engine's `markAllReviewed`: that one stamps
    /// every unreviewed entry in the LEDGER, pending ones included, so under a
    /// search or a filter it would tick off rows the user was never shown — the
    /// exact "confirm all" bug the feed's pending bucket was stripped of. This acts
    /// on precisely the ids passed. Ids are posting ids; the engine resolves each
    /// to its entry, so two legs of one purchase stamp it twice, harmlessly.
    ///
    /// Same return contract as `confirmTransactions`.
    @discardableResult
    public func markReviewed(_ ids: [String]) -> Int {
        applyBatch(ids.map { (action: ActionName.setReviewed,
                              args: Args(["id": .string($0), "reviewed": .bool(true)])) })
    }

    /// Delete several transactions as one write, offering ONE undo for the lot.
    /// Receipt files are kept until that undo expires, and scheduled occurrences are
    /// skipped, as for a single delete.
    @discardableResult
    public func deleteTransactions(_ ids: [String]) -> Int {
        let captured = captureForUndo(ids)
        let applied = applyBatch(ids.map { (action: ActionName.deleteTransactionSkippingOccurrence, args: deleteArgs($0)) })
        if applied > 0 { offerUndo(captured, count: applied) }
        return applied
    }
    /// Human-readable transactions CSV for the active ledger, optionally scoped
    /// to one `YYYY-MM` month (Insights → Breakdown export). Mirrors the web's
    /// `/api/export/transactions?ledger=…&month=…`.
    public func transactionsCsv(month: String?) throws -> String {
        guard let q = dbQueue else { return "" }
        let lid = activeLedgerId
        return try q.read { db in try TxExport.csv(db, ledgerId: lid, month: month) }
    }

    /// Why deleting this ledger would be refused, or nil when it wouldn't. The
    /// delete screens ask this before offering "Delete this ledger?", so a refusal
    /// shows in place of a confirmation that would only fail. Same rule the delete
    /// itself applies (`Ledgers.deleteRefusal`).
    public func ledgerDeleteRefusal(_ ledgerId: String) -> I18nError? {
        guard let q = dbQueue else { return nil }
        return try? q.read { db in try Ledgers.deleteRefusal(db, ledgerId: ledgerId) }
    }

    // MARK: - Money formatting

    /// ledger base → display. Returns the privacy mask when privacy mode is on
    /// (masking here propagates to displayMoney(_:from:)/subtotalDisplay/netWorthDisplay).
    public func displayMoneyBase(_ baseAmount: Double) -> String {
        if privacyMode { return FinchStore.moneyMask }
        let v = Money.convert(baseAmount, from: baseCurrency, to: displayCurrency, rates: rateMap) ?? baseAmount
        return Money.format(v, currency: displayCurrency)
    }
    /// ledger base → display, ALWAYS signed (+ or −). The month headers use it: their
    /// figures are told apart by sign rather than by the words they used to carry, and
    /// income and spending both arrive as positive magnitudes.
    ///
    /// Masks first, like its unsigned sibling — so under privacy every figure is the
    /// same dots and no sign survives to reveal the month's direction.
    public func displaySignedBase(_ baseAmount: Double) -> String {
        if privacyMode { return FinchStore.moneyMask }
        let v = Money.convert(baseAmount, from: baseCurrency, to: displayCurrency, rates: rateMap) ?? baseAmount
        return Money.format(v, currency: displayCurrency, signed: true)
    }
    /// A month section header's three figures for these rows — net, in, out — signed
    /// and privacy-masked. One helper so every header that shows them (both feeds, in
    /// list and calendar mode, in UIKit and SwiftUI) cannot drift apart.
    /// `pairedOver`: every row the screen holds when `txns` is one page of them
    /// (`MonthGrouping.net`).
    public func monthHeaderFigures(_ txns: [Tx], pairedOver scope: [Tx]? = nil) -> [MonthHeaderFigures.Figure] {
        MonthHeaderFigures.make(net: MonthGrouping.net(txns, pairedOver: scope),
                                income: MonthGrouping.income(txns, pairedOver: scope),
                                expense: MonthGrouping.expense(txns, pairedOver: scope),
                                money: { self.displaySignedBase($0) })
    }

    /// What VoiceOver reads in place of those figures. Their meaning is carried by
    /// sign, colour and position — none of which a screen reader conveys — so the words
    /// the header dropped visually have to come back here.
    public func monthHeaderSpoken(_ txns: [Tx], pairedOver scope: [Tx]? = nil) -> String {
        "\(String(localized: "Net")) \(displaySignedBase(MonthGrouping.net(txns, pairedOver: scope))), "
            + "\(String(localized: "Income")) \(displayMoneyBase(MonthGrouping.income(txns, pairedOver: scope))), "
            + "\(String(localized: "Spent")) \(displayMoneyBase(MonthGrouping.expense(txns, pairedOver: scope)))"
    }

    /// account currency → base → display. Inherits privacy masking via
    /// `displayMoneyBase`.
    public func displayMoney(_ amount: Double, from currency: String?) -> String {
        displayMoneyBase(toBase(amount, from: currency))
    }
    /// ledger base → display value, exact (no symbol; the cell adds sign and
    /// color) — the calendar cells' formatter. The fraction shows only when
    /// non-zero, at the display currency's own digits ("19.99", "1,850", a
    /// dinar's "1.234"; #926), so the cell figure always corroborates the amounts
    /// in the occurrence rows and the List view instead of rounding 19.99 into
    /// a contradictory 20. Nil in privacy mode: the cells drop their amount
    /// lines entirely rather than render a grid of masks.
    public func displayExactBase(_ baseAmount: Double) -> String? {
        if privacyMode { return nil }
        let v = Money.convert(baseAmount, from: baseCurrency, to: displayCurrency, rates: rateMap) ?? baseAmount
        let exact = Currencies.roundToMinorUnits(abs(v), for: displayCurrency)
        let digits = exact == exact.rounded() ? 0 : Currencies.minorUnits(for: displayCurrency)
        return Self.exactAmountFormatters[digits]?.string(from: exact as NSNumber)
    }
    /// One formatter per fraction-digit count any currency has (0, 2, 3), built
    /// once: the calendar formats a cell per day.
    private static let exactAmountFormatters: [Int: NumberFormatter] = Dictionary(
        uniqueKeysWithValues: Set([0, 2] + Currencies.minorUnitExceptions.values).map { digits in
            let f = NumberFormatter(); f.numberStyle = .decimal
            f.minimumFractionDigits = digits; f.maximumFractionDigits = digits
            return (digits, f)
        })

    /// Format an amount already denominated in its own currency — no conversion,
    /// just format-or-mask. The privacy-aware replacement for calling
    /// Money.format directly in a view (web's `native` formatter).
    public func displayNative(_ amount: Double, currency: String) -> String {
        privacyMode ? FinchStore.moneyMask : Money.format(amount, currency: currency)
    }

    /// Whether a row belongs to a purchase flagged as an unusual spend
    /// (per-merchant z-score).
    ///
    /// Scored per PURCHASE, not per payment leg: `anomalyScore` takes a single Tx
    /// and cannot see sibling legs, so handing it one leg of a split asks it to
    /// judge a fraction of what was spent. Both legs of a flagged purchase get the
    /// badge, which is what makes the feed agree with the notification.
    ///
    /// The flagged set is cached, not recomputed: this runs per row per render, so
    /// collapsing the whole ledger on each call would be O(n) per row. Invalidated
    /// with `merchantStatsCache` on every reprojection.
    public func isAnomaly(_ tx: Tx) -> Bool {
        if anomalyKeysCache == nil {
            if merchantStatsCache == nil { merchantStatsCache = Selectors.merchantStats(txns, activeLedgerId) }
            let stats = merchantStatsCache ?? [:]
            anomalyKeysCache = Set(Selectors.byPurchase(txns)
                .filter { Selectors.anomalyScore($0, stats)?.isAnomaly ?? false }
                .map(\.purchaseKey))
        }
        return anomalyKeysCache?.contains(tx.purchaseKey) ?? false
    }

    /// The running balance (ledger base) of a transaction's account immediately
    /// after that transaction — the statement-style figure shown on each row.
    /// Built once per projection: opening balance (base) + cumulative base amounts
    /// oldest→newest, per account. `txns` is newest-first (projection order), so we
    /// walk it reversed. Opening entries are excluded from the feed (Projection), so
    /// seeding from `openingBalanceBase` doesn't double-count.
    ///
    /// **Pending transactions are skipped, and get no figure of their own (nil).**
    ///
    /// The walk used to add every transaction regardless of status, while the
    /// account's stored balance counts only confirmed ones — two rules for the same
    /// quantity. Setting a $4,200 salary to pending therefore moved the account
    /// balance and left every row's running balance exactly where it was, because by
    /// the walk's rule nothing HAD changed: same row, same amount, only its status.
    /// The top row then claimed a balance $4,200 above the one printed over it.
    ///
    /// A pending row returns nil rather than the preceding confirmed balance: this
    /// column means "the balance after this cleared", and a pending row has not.
    /// Printing the previous row's figure would be a number that is not true of the
    /// row it sits on.
    public func runningBalanceBase(for tx: Tx) -> Double? {
        if runningBalanceCache == nil {
            var running = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.openingBalanceBase ?? 0) })
            var result: [String: Double] = [:]
            for t in txns.reversed() {
                guard t.pending != true else { continue }
                running[t.account, default: 0] += t.amount
                result[t.id] = running[t.account]
            }
            runningBalanceCache = result
        }
        return runningBalanceCache?[tx.id]
    }

    /// A transfer row's title: where the money went or came from — "To Savings" on the
    /// leg that left Checking, "From Checking" on the one that arrived. Both rows used
    /// to read just "Transfer", which the leading glyph already says, so a pair of them
    /// in the feed told you nothing about which way anything moved.
    ///
    /// Nil when there is no single other account to name (a leg whose partner isn't in
    /// the active ledger's rows, or a transfer of more than two legs) — the row then
    /// falls back to "Transfer". The leg → peer map is built once per projection, like
    /// the running balance, because this runs per visible row.
    ///
    /// The peer may be ARCHIVED: archiving keeps an account's history, and `accounts`
    /// lists only the active ones, so those transfers used to read just "Transfer".
    /// The archived names are read once, with the map, and only when a peer needs one.
    public func transferTitle(for tx: Tx) -> String? {
        guard tx.kind == "transfer" else { return nil }
        if transferPeerCache == nil {
            var names: [String: String] = [:]
            for a in accounts where names[a.id] == nil { names[a.id] = a.name }
            let peers = TransferLegs.peers(txns)
            if peers.values.contains(where: { names[$0] == nil }) {
                for a in archivedAccounts() where names[a.id] == nil { names[a.id] = a.name }
            }
            transferPeerCache = peers.compactMapValues { names[$0] }
        }
        guard let name = transferPeerCache?[tx.id], !name.isEmpty else { return nil }
        return tx.amount < 0 ? String(localized: "To \(name)") : String(localized: "From \(name)")
    }

    // MARK: - Scheduled

    /// How many split rows a scheduled template has. Non-zero on an income
    /// template means the posting fans out across several ACCOUNTS — see
    /// `ScheduledPostRouting`, which keeps those on the silent engine path.
    public func scheduledSplitCount(templateId: String) -> Int {
        guard let q = dbQueue else { return 0 }
        return (try? Projection.scheduledSplitCount(dbQueue: q, templateId: templateId)) ?? 0
    }

    /// A draft `Tx` seeding the Add sheet from ONE occurrence of a scheduled
    /// template — the same posting `postScheduled` would make, but presented for
    /// confirmation instead of written silently.
    ///
    /// `date` and `occurrenceDate` are BOTH the occurrence: the date is what the
    /// user sees and may still move, the occurrence is the calendar cell being
    /// fulfilled, and keeping them separate is what lets the badge flip even when
    /// the user re-dates the transaction (`Selectors.scheduledPostedMap`).
    ///
    /// A variable-amount template (`amount == nil`) yields 0, which the sheet
    /// renders as an EMPTY amount field — that case used to be refused outright
    /// by the engine (`error.scheduled.variableAmount`).
    public func txPrefill(for template: ScheduledTemplate, occurrence: String) -> Tx {
        let magnitude = template.amount.map(abs) ?? 0
        let isInflow = template.type == "income" || template.type == "refund"
        let description = template.description ?? template.name
        return Tx(id: "", merchant: description, category: template.categoryId,
                  amount: isInflow ? magnitude : -magnitude,
                  account: template.accountId, date: occurrence,
                  kind: template.type,
                  // A transfer has no merchant field in the sheet, so its
                  // description rides along as the note instead.
                  note: template.type == "transfer" ? description : nil,
                  sourceTemplateId: template.id, occurrenceDate: occurrence)
    }

    // MARK: - Accounts grouping

    /// Group names in `account_groups.sort_order` (store.accountGroups is projected
    /// ORDER BY sort_order, name). Includes EMPTY groups — a freshly added group
    /// shows immediately (mirrors budgetGroupsOrdered).
    public var accountGroupsOrdered: [String] {
        accountGroups.map(\.name)
    }
    /// Accounts with no group — rendered bare at the top of the list (no "Ungrouped" header).
    public var ungroupedAccounts: [AccountRow] { accounts.filter { $0.groupName == nil } }
    public func accounts(in group: String) -> [AccountRow] {
        accounts.filter { ($0.groupName ?? "Ungrouped") == group }
    }
    /// Archived (is_active = 0) accounts for the active ledger — the unarchive view.
    public func archivedAccounts() -> [AccountRow] {
        guard let q = dbQueue else { return [] }
        return (try? Projection.archivedAccounts(dbQueue: q, ledgerId: activeLedgerId)) ?? []
    }
    /// This account's transactions (active ledger), newest first.
    public func transactions(for accountId: String) -> [Tx] {
        Selectors.selectTransactions(txns, ListOptions(ledgerId: activeLedgerId, accountId: accountId))
    }

    public func subtotalDisplay(for group: String) -> String {
        displayMoneyBase(accounts(in: group).reduce(0.0) { $0 + toBase($1.balance, from: $1.currency) })
    }
    public var netWorthDisplay: String {
        displayMoneyBase(accounts.filter { ($0.includeInNetWorth ?? 1) == 1 }
            .reduce(0.0) { $0 + toBase($1.balance, from: $1.currency) })
    }
    /// Total liabilities (active ledger): the sum of negative balances among
    /// net-worth accounts, in display currency (a negative figure). Assets +
    /// liabilities = net worth.
    public var liabilitiesDisplay: String {
        displayMoneyBase(accounts.filter { ($0.includeInNetWorth ?? 1) == 1 }
            .reduce(0.0) { sum, a in
                let b = toBase(a.balance, from: a.currency)
                return b < 0 ? sum + b : sum
            })
    }

    // MARK: - Budgets grouping

    /// Group names in `budget_groups.sort_order` (store.budgetGroups is projected
    /// ORDER BY sort_order, name). Includes EMPTY groups — a freshly added group
    /// shows immediately (user direction; the old hide-empty rule read as a bug).
    public var budgetGroupsOrdered: [String] {
        budgetGroups.map(\.name)
    }
    /// Budgets with no (resolvable) group — rendered bare at the top.
    public var ungroupedBudgets: [BudgetRow] {
        applyBudgetOrder(budgets.filter { $0.groupId.flatMap { budgetGroupNames[$0] } == nil })
    }
    public func budgets(in group: String) -> [BudgetRow] {
        applyBudgetOrder(budgets.filter { (($0.groupId.flatMap { budgetGroupNames[$0] }) ?? "Ungrouped") == group })
    }
    /// Apply the user's manual order (app_state budgetOrderByLedger); unknown ids
    /// (e.g. newly created budgets) keep their relative created_at order, after
    /// the ordered ones.
    private func applyBudgetOrder(_ list: [BudgetRow]) -> [BudgetRow] {
        guard let order = budgetOrderByLedger[activeLedgerId], !order.isEmpty else { return list }
        let pos = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        return list.enumerated().sorted {
            (pos[$0.element.id] ?? order.count + $0.offset) < (pos[$1.element.id] ?? order.count + $1.offset)
        }.map(\.element)
    }
    /// The group's total budget (sum of each member's cycle base) in display
    /// currency — the Budgets-page analogue of Accounts' `subtotalDisplay`.
    public func budgetSubtotalDisplay(for group: String) -> String {
        displayMoneyBase(budgets(in: group).reduce(0.0) {
            $0 + Selectors.budgetProgress($1, txns, budgetToday, categoryNodes, currency: baseCurrency).base
        })
    }
    /// Ledger-wide budget health for the Budgets summary card — spend totals with
    /// savings goals split out (see BudgetSummary). Raw base-currency doubles; the
    /// card formats via the privacy-aware displayMoneyBase.
    var budgetSummary: BudgetSummary {
        BudgetSummary.compute(budgets) { b in
            let p = Selectors.budgetProgress(b, txns, budgetToday, categoryNodes, currency: baseCurrency)
            return (p.used, p.base, p.over)
        }
    }

    /// Whole days from the WALL CLOCK to `ymd` INCLUSIVE (device timezone), floored at 0.
    ///
    /// Two things this gets right that the previous version did not, both reported
    /// from a device on the 1st of a month:
    ///
    /// Dates here are in the DEVICE's timezone, not UTC: `AppDate` sets a locale but
    /// no `timeZone`, so its formatters use the current one. (An older comment on this
    /// method claimed UTC. Harmless while the unit was whole days; it would be an
    /// hours-sized error now that `remaining(until:)` exists.)
    ///
    /// **The anchor.** It measured from `today` — the newest transaction's date —
    /// while the cycle it is describing comes from `budgetToday` (the wall clock).
    /// Mixing the two overstated the count by however long since you last recorded
    /// something: `Aug 31 - Jul 30 = 32 days left` in an August that has 31.
    ///
    /// **Today counts.** Counting only the days AFTER today made a cycle's final day
    /// read "0 days left" while it was still running and still spendable. Today is a
    /// day you can still use, so it is included: the 1st of a 31-day month reads
    /// "31 days left", the last day reads "1 day left", and it rolls over the morning
    /// after.
    ///
    /// Deliberately different from `MonthForecast.daysRemaining`, which stays
    /// exclusive — that one is a term in the run-rate maths ("days of spending still
    /// to come"), not a label.
    public func daysLeft(until ymd: String) -> Int {
        guard let to = Self.parseDay(ymd), let now = Self.parseDay(budgetToday) else { return 0 }
        let daysAfterToday = Int((to.timeIntervalSince(now) / 86_400).rounded(.up))
        return max(0, daysAfterToday + 1)
    }

    /// How much of a cycle is left, at the granularity worth showing.
    ///
    /// A budget cycle ends at a MOMENT, and where that moment falls depends on
    /// whether the budget carries a turnover time:
    ///
    ///  - Without one, `cycle.to` is the last day and the cycle runs until that day
    ///    ENDS — local midnight, derived rather than stored.
    ///  - With one, `cycle.to` is the day the cycle stops ON and `toTime` is the
    ///    moment inside it. Counting to the end of that day instead would overstate
    ///    the remainder by up to a day — the same class of error as the "32 days
    ///    left" in a 31-day month this helper was written to fix.
    ///
    /// Hours appear only on the FINAL day, where they are the useful unit — "7 hours
    /// left" beats "1 day left" when you are deciding whether to buy something now.
    /// Above that it stays in days, matching `daysLeft`.
    public enum CycleRemaining: Equatable, Sendable {
        case days(Int)          // 24h or more, inclusive of today
        case hours(Int)         // the final day, 1...23
        case lessThanAnHour     // the last stretch; minutes would go stale unrendered
        case ended

        /// The budget row's countdown, " · 3 days left". One and many are separate
        /// keys: "day\(d == 1 ? "" : "s")" built the plural in English, so the key
        /// carried a stray %@ and Chinese had no sensible way to translate it.
        public var caption: String? {
            switch self {
            case .days(1): String(localized: " · 1 day left")
            case .days(let d): String(localized: " · \(d) days left")
            case .hours(1): String(localized: " · 1 hour left")
            case .hours(let h): String(localized: " · \(h) hours left")
            case .lessThanAnHour: String(localized: " · less than an hour left")
            case .ended: nil
            }
        }
    }

    /// - Note: computed at render time, so it does not tick on its own. Fine at hour
    ///   granularity; it is the reason this stops short of minutes.
    /// - Parameter now: the moment to measure from. Defaults to the wall clock;
    ///   injectable so the boundary cases can be asserted exactly instead of
    ///   depending on what time of day the suite happens to run.
    public func remaining(until ymd: String, toTime: String? = nil, now: Date = Date()) -> CycleRemaining {
        guard let lastDay = Self.parseDay(ymd) else { return .ended }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let cycleEnd: Date
        if let t = toTime, !t.isEmpty, t != "00:00" {
            // A turnover time: the cycle stops at that moment ON `ymd`.
            let parts = t.split(separator: ":")
            let h = Int(parts.first ?? "0") ?? 0, m = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
            guard let end = cal.date(byAdding: DateComponents(hour: h, minute: m),
                                     to: cal.startOfDay(for: lastDay)) else { return .ended }
            cycleEnd = end
        } else {
            // The cycle ends when its last day ends: the start of the NEXT day. Built with
            // Calendar rather than +86400 so a DST boundary cannot shift it by an hour.
            guard let end = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: lastDay)) else {
                return .ended
            }
            cycleEnd = end
        }
        let seconds = cycleEnd.timeIntervalSince(now)
        if seconds <= 0 { return .ended }
        if seconds >= 86_400 { return .days(Int((seconds / 86_400).rounded(.up))) }
        if seconds >= 3_600 { return .hours(Int(seconds / 3_600)) }
        return .lessThanAnHour
    }

    // MARK: - Per-ledger reads (two-layer Ledger tab: detail works for ANY ledger)

    /// Summary figures for the ledger detail page; money fields are in the
    /// ledger's own base currency. Computed for the active ledger from the live
    /// published state, and for any other ledger from a fresh projection read.
    public struct LedgerSummary: Equatable, Sendable {
        public let netWorth: Double
        public let monthIncome: Double
        public let monthExpense: Double
        public let accounts: [AccountRow]
    }

    /// A ledger's base currency (falls back to the active base if unknown).
    func baseCurrency(forLedger ledgerId: String) -> String {
        ledgers.first { $0.id == ledgerId }?.base ?? baseCurrency
    }
    /// Display currency chosen for a ledger (defaults to its base).
    public func displayCurrency(forLedger ledgerId: String) -> String {
        displayCurrencyByLedger[ledgerId] ?? baseCurrency(forLedger: ledgerId)
    }
    /// Display-currency options for a ledger: its base + every FX rate currency.
    public func availableDisplayCurrencies(forLedger ledgerId: String) -> [String] {
        let base = baseCurrency(forLedger: ledgerId)
        return [base] + ratedCurrencies.subtracting([base]).sorted()
    }
    /// account-currency → a specific ledger's base.
    func toBase(_ amount: Double, from currency: String?, ledgerBase: String) -> Double {
        Money.convert(amount, from: currency ?? ledgerBase, to: ledgerBase, rates: rateMap) ?? amount
    }
    /// Format a ledger-base amount into that ledger's display currency (privacy-masked).
    ///
    /// With no rate to convert, it shows the amount in the ledger's base, rather than
    /// the base figure under the display currency's symbol.
    public func displayMoney(_ baseAmount: Double, forLedger ledgerId: String) -> String {
        if privacyMode { return FinchStore.moneyMask }
        let base = baseCurrency(forLedger: ledgerId)
        let disp = displayCurrency(forLedger: ledgerId)
        guard let v = Money.convert(baseAmount, from: base, to: disp, rates: rateMap) else {
            return Money.format(baseAmount, currency: base)
        }
        return Money.format(v, currency: disp)
    }
    /// Accounts for a ledger: live state when active, else a fresh read.
    func accounts(forLedger ledgerId: String) -> [AccountRow] {
        if ledgerId == activeLedgerId { return accounts }
        guard let q = dbQueue else { return [] }
        return (try? Projection.accounts(dbQueue: q, ledgerId: ledgerId)) ?? []
    }
    /// `pickableCategories` for a ledger: live state when active, else a fresh read.
    func pickableCategories(forLedger ledgerId: String) -> [CategoryRow] {
        if ledgerId == activeLedgerId { return pickableCategories }
        guard let q = dbQueue else { return [] }
        return ((try? Projection.categories(dbQueue: q, ledgerId: ledgerId)) ?? []).filter { ($0.kind ?? "") != "equity" }
    }
    /// Transactions for a ledger: live state when active, else a fresh read.
    func txns(forLedger ledgerId: String) -> [Tx] {
        if ledgerId == activeLedgerId { return txns }
        guard let q = dbQueue else { return [] }
        return (try? Projection.run(dbQueue: q, ledgerId: ledgerId)) ?? []
    }
    /// Net worth (ledger base) for any ledger — used by the list rows.
    public func netWorth(forLedger ledgerId: String) -> Double {
        let base = baseCurrency(forLedger: ledgerId)
        return Selectors.ledgerNetWorth(accounts(forLedger: ledgerId), ledgerId) { amt, ccy in
            self.toBase(amt, from: ccy, ledgerBase: base)
        }
    }
    /// Full per-ledger summary for the detail page. "This month" is anchored to
    /// the ledger's own latest transaction date (wall clock if empty), mirroring
    /// how the app anchors `today` to the max tx date.
    public func ledgerSummary(_ ledgerId: String) -> LedgerSummary {
        let base = baseCurrency(forLedger: ledgerId)
        let accts = accounts(forLedger: ledgerId)
        let tx = txns(forLedger: ledgerId)
        let nw = Selectors.ledgerNetWorth(accts, ledgerId) { amt, ccy in
            self.toBase(amt, from: ccy, ledgerBase: base)
        }
        let anchor = tx.map(\.date).max() ?? Self.isoDay(Date())
        let p = Selectors.monthlyCashflow(tx, ledgerId, String(anchor.prefix(7)), 1).first
        return LedgerSummary(netWorth: nw, monthIncome: p?.inc ?? 0,
                             monthExpense: p?.exp ?? 0, accounts: accts)
    }
    /// Set display currency for a specific (possibly non-active) ledger.
    public func setDisplayCurrency(_ currency: String, ledgerId: String) {
        try? apply(.setDisplayCurrency, Args(["ledgerId": .string(ledgerId), "currency": .string(currency)]))
    }

    // MARK: - Day helpers
    // These delegate to `AppDate.isoDay` rather than owning a second formatter. They
    // used to keep their own, pinned to UTC, which made this the app's *other*
    // yyyy-MM-dd converter — disagreeing with `AppDate` by up to a day. That is what
    // put `wallToday` (below) a day behind between 00:00 and 08:00 at UTC+8, so
    // "today" comparisons and the Scheduled "missed" badge were wrong every morning.
    static func isoDay(_ d: Date) -> String { AppDate.isoDay.string(from: d) }
    static func parseDay(_ s: String) -> Date? { AppDate.isoDay.date(from: String(s.prefix(10))) }
}

/// Settings › Database info. Amounts/dates formatted for the rows.
public struct DatabaseInfo: Equatable, Sendable {
    public let filename: String
    public let sizeBytes: Int
    public let schemaVersion: String
    public let lastImportedAt: Date?
    public let rowCounts: [String: Int]
    public static let empty = DatabaseInfo(
        filename: "—", sizeBytes: 0, schemaVersion: "—", lastImportedAt: nil, rowCounts: [:])
    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file)
    }
    public var lastImportedAtDisplay: String {
        guard let d = lastImportedAt else { return "—" }
        return d.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(AppDate.h24Locale))
    }
    public var rowCountsOrdered: [(String, Int)] {
        rowCounts.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }
}

// MARK: - Cross-ledger transfers (2026-08-12 design)

/// The other half of a cross-ledger transfer — it lives in a DIFFERENT ledger, so
/// the store's active-ledger slices cannot see it and this reads the database
/// directly. Deliberately a flat summary rather than a `Tx`: the caller needs to
/// SHOW the partner (and let its amount be edited), not project another ledger.
public struct InterledgerPartner: Equatable, Sendable {
    public let entryId: String
    public let ledgerName: String
    public let accountId: String
    public let accountName: String
    /// Signed, in the partner account's own currency.
    public let amount: Double
    public let currency: String
}

public extension FinchStore {
    /// Look up the partner of a cross-ledger half. `id` is whatever the UI holds —
    /// a `Tx.id` is a POSTING id, so it is resolved to its entry first.
    ///
    /// Returns nil when there is no partner. The app no longer makes such a half (a
    /// ledger holding one refuses to be deleted, #874), but a file from an older
    /// build can carry one: still balanced and still true, just with nothing to name.
    func interledgerPartner(of id: String) -> InterledgerPartner? {
        guard let q = dbQueue else { return nil }
        return try? q.read { db -> InterledgerPartner? in
            guard let ref = try Entries.resolveEntryRef(db, id),
                  let link = try String.fetchOne(db, sql:
                    "SELECT interledger_link_id FROM entries WHERE id = ?", arguments: [ref.entryId])
            else { return nil }
            guard let row = try Row.fetchOne(db, sql: """
                SELECT e.id AS entry_id, l.name AS ledger_name, a.id AS account_id, a.name AS account_name,
                       p.amount AS amount, p.currency AS currency
                  FROM entries e
                  JOIN ledgers l ON l.id = e.ledger_id
                  JOIN postings p ON p.entry_id = e.id AND p.account_id IS NOT NULL
                  JOIN accounts a ON a.id = p.account_id
                 WHERE e.interledger_link_id = ? AND e.id != ?
                 LIMIT 1
                """, arguments: [link, ref.entryId]) else { return nil }
            return InterledgerPartner(entryId: row["entry_id"], ledgerName: row["ledger_name"],
                                      accountId: row["account_id"],
                                      accountName: row["account_name"], amount: row["amount"],
                                      currency: row["currency"])
        }
    }
}
