import Foundation

/// Live reconcile tracker: how the cleared balance compares to the statement target.
public struct ReconcileState: Equatable, Sendable {
    public let clearedBalance: Double
    public let difference: Double      // statementBalance − clearedBalance
    /// |difference| under half the account currency's smallest unit (0.005 for
    /// dollars, 0.5 for yen) — the line reconcileAccount draws before it posts an
    /// adjustment (#758).
    public let balanced: Bool
    public let clearedCount: Int
    public let unclearedCount: Int
    public init(clearedBalance: Double, difference: Double, balanced: Bool, clearedCount: Int, unclearedCount: Int) {
        self.clearedBalance = clearedBalance; self.difference = difference; self.balanced = balanced
        self.clearedCount = clearedCount; self.unclearedCount = unclearedCount
    }
}

extension Selectors {
    /// `statementBalance` and the result are in the account's native currency.
    /// clearedBalance = balance − Σ(confirmed, uncleared account-leg txns) — equals
    /// opening + Σ(confirmed cleared), since the opening leg is always cleared and the
    /// confirmed `balance` already includes it.
    public static func reconcileState(_ account: AccountRow, _ txns: [Tx], _ statementBalance: Double) -> ReconcileState {
        let acct = txns.filter { $0.account == account.id }
        let confirmed = acct.filter { $0.pending != true }
        let uncleared = confirmed.filter { $0.clearedAt == nil }
        let cleared = confirmed.filter { $0.clearedAt != nil }
        // What each row moved the account by, in the account's currency. The typed
        // figure is in whatever currency was typed: ¥ entered on a dollar card took
        // ¥ off a dollar balance, so a reconciled account read off by the difference.
        let nativeAmt: (Tx) -> Double = \.accountCurrencyAmount
        // The cleared balance is a sum of stored amounts; the gap is rounded to the
        // account currency's own precision, as reconcileAccount stores it (#926).
        let clearedBalance = Currencies.roundSum(account.balance - uncleared.reduce(0) { $0 + nativeAmt($1) })
        let difference = Currencies.roundToMinorUnits(statementBalance - clearedBalance, for: account.currency ?? "")
        return ReconcileState(
            clearedBalance: clearedBalance, difference: difference, balanced: abs(difference) < Currencies.halfMinorUnit(for: account.currency ?? ""),
            clearedCount: cleared.count, unclearedCount: uncleared.count)
    }
}
