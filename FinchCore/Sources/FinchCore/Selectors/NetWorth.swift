import Foundation

// Phase 1.5 batch 3a — account / net-worth selectors (mirror of lib/select.ts).
// They take the projected AccountRow[] and an optional `ToBase` conversion (so
// mixed-currency balances sum in one currency); the parity fixtures use the
// default identity (single-currency), which closures-can't-serialize forces.

/// Re-express an amount in some currency into the ledger base. Defaults to
/// identity (no-op when every account is already in the ledger base).
public typealias ToBase = (Double, String?) -> Double

public struct NetWorthExplained: Equatable, Sendable, Codable {
    public let m: String          // YYYY-MM key (NOT a label, unlike netWorthByMonth)
    public let income: Double
    public let expense: Double
    public let adjustment: Double
    /// Money moved to (−) or from (+) another ledger: the `interledger` halves
    /// (#904). It used to fall into `fx` as part of the residual.
    public let interledger: Double
    public let fx: Double
    public let net: Double
}
public struct AccountTypeBalance: Equatable, Sendable, Codable {
    public let type: String
    public let balance: Double
}
public struct Transfer: Equatable, Sendable, Codable {
    public let id: String
    public let date: String
    public let time: String?
    public let amount: Double          // native (from-leg)
    public let toAmount: Double        // native (to-leg)
    public let fromCurrency: String
    public let toCurrency: String
    public let fromAccountId: String?
    public let toAccountId: String?
    public let fromName: String?
    public let toName: String?
    public let note: String?
    /// True on one half of a transfer between two ledgers (#904); nil on every
    /// other transfer. The other ledger's side has no account id; its name is
    /// the one stamped on the half when it was written ("Family · Joint").
    public var betweenLedgers: Bool? = nil
}

extension Selectors {

    static func byDateAsc(_ a: Tx, _ b: Tx) -> Bool {
        if a.date != b.date { return a.date < b.date }
        return (a.time ?? "") < (b.time ?? "")
    }

    /// Reconstruct the running-balance curve from a tx set whose final value is
    /// `endValue`: opening = end − Σamounts, then accumulate. NOT rounded (the
    /// web returns raw doubles; identical accumulation order → identical FP).
    static func runningSeries(_ txns: [Tx], _ endValue: Double,
                              _ amountOf: (Tx) -> Double = { $0.amount }) -> [Double] {
        let rows = txns.sorted(by: byDateAsc)
        let opening = endValue - rows.reduce(0.0) { $0 + amountOf($1) }
        var out = [opening]
        var bal = opening
        for t in rows { bal += amountOf(t); out.append(bal) }
        return out
    }

    /// Accounts counting toward net worth for a ledger (active + included).
    private static func netWorthAccounts(_ accounts: [AccountRow], _ ledgerId: String) -> [AccountRow] {
        accounts.filter { $0.ledgerId == ledgerId && ($0.includeInNetWorth ?? 1) != 0 && ($0.isActive ?? true) }
    }

    /// Total net worth for a ledger: sum of net-worth-eligible accounts' balances,
    /// each re-expressed into the ledger base via `toBase`. Mirrors the store's
    /// `netWorthDisplay`, but parameterized by ledger so any (non-active) ledger
    /// can be summed.
    public static func ledgerNetWorth(_ accounts: [AccountRow], _ ledgerId: String,
                                      _ toBase: ToBase = { a, _ in a }) -> Double {
        netWorthAccounts(accounts, ledgerId).reduce(0.0) { $0 + toBase($1.balance, $1.currency) }
    }

    // MARK: netWorthByMonth

    /// `toBase` has no default: the chart is a sum across accounts, and without a
    /// conversion a ¥1,000,000 account added a million to a USD ledger's net worth.
    public static func netWorthByMonth(_ txns: [Tx], _ accounts: [AccountRow], _ ledgerId: String,
                                       _ endMonth: String, _ n: Int,
                                       _ toBase: ToBase, _ currency: String = "USD") -> [MonthlyPoint] {
        if endMonth.isEmpty { return [] }
        let months = monthsBack(endMonth, n)
        let total = netWorthAccounts(accounts, ledgerId).reduce(0.0) { $0 + toBase($1.balance, $1.currency) }
        let ledgerTxns = txns.filter { ledgerOf($0) == ledgerId && !($0.pending ?? false) }
        let sorted = ledgerTxns.sorted(by: byDateAsc)
        let opening = total - sorted.reduce(0.0) { $0 + $1.amount }
        var bal = opening
        var i = 0
        return months.map { mo in
            while i < sorted.count && String(sorted[i].date.prefix(7)) <= mo { bal += sorted[i].amount; i += 1 }
            return MonthlyPoint(m: monthLabels[(Int(mo.suffix(2)) ?? 1) - 1], v: Currencies.roundToMinorUnits(bal, for: currency))
        }
    }

    // MARK: netWorthExplained

    public static func netWorthExplained(_ txns: [Tx], _ accounts: [AccountRow], _ ledgerId: String,
                                         _ endMonth: String, _ n: Int,
                                         _ toBase: ToBase = { a, _ in a },
                                         _ currency: String = "USD") -> [NetWorthExplained] {
        if endMonth.isEmpty { return [] }
        let months = monthsBack(endMonth, n)
        let series = netWorthByMonth(txns, accounts, ledgerId, endMonth, n + 1, toBase, currency)
        let extendedMonths = monthsBack(endMonth, n + 1)
        var deltas: [String: Double] = [:]
        var i = 1
        while i < series.count && i < extendedMonths.count {
            deltas[extendedMonths[i]] = series[i].v - series[i - 1].v
            i += 1
        }
        let ledgerTxns = txns.filter { ledgerOf($0) == ledgerId && !($0.pending ?? false) }
        return months.map { m in
            var income = 0.0, expensePositive = 0.0, refundPositive = 0.0, adjustment = 0.0, interledger = 0.0
            for t in ledgerTxns where t.date.hasPrefix(m) {
                switch t.kind {
                case "income": income += t.amount
                case "expense": expensePositive += abs(t.amount)
                case "refund": refundPositive += t.amount
                case "adjustment": adjustment += t.amount
                case "interledger": interledger += t.amount
                default: break
                }
            }
            let expense = expensePositive - refundPositive
            let net = deltas[m] ?? 0
            let fx = Currencies.roundToMinorUnits(net - income + expense - adjustment - interledger, for: currency)
            return NetWorthExplained(m: m, income: Currencies.roundSum(income), expense: Currencies.roundSum(expense),
                                     adjustment: Currencies.roundSum(adjustment), interledger: Currencies.roundSum(interledger),
                                     fx: fx, net: Currencies.roundToMinorUnits(net, for: currency))
        }
    }

    // MARK: balanceSeries / netWorthSeries

    /// Balance-over-time for one account (account currency: walks `accountAmount`).
    public static func balanceSeries(_ txns: [Tx], _ accountId: String, _ currentBalance: Double) -> [Double] {
        runningSeries(txns.filter { $0.account == accountId && !($0.pending ?? false) },
                      currentBalance, \.accountCurrencyAmount)
    }

    /// Net-worth-over-time for a ledger (ends at the current total).
    public static func netWorthSeries(_ txns: [Tx], _ accounts: [AccountRow], _ ledgerId: String,
                                      _ toBase: ToBase = { a, _ in a }) -> [Double] {
        let total = netWorthAccounts(accounts, ledgerId).reduce(0.0) { $0 + toBase($1.balance, $1.currency) }
        return runningSeries(txns.filter { ledgerOf($0) == ledgerId && !($0.pending ?? false) }, total)
    }

    // MARK: netWorthByAccountType

    public static func netWorthByAccountType(_ accounts: [AccountRow], _ ledgerId: String,
                                             _ toBase: ToBase = { a, _ in a },
                                             _ currency: String = "USD") -> [AccountTypeBalance] {
        var byType: [String: Double] = [:]
        for a in accounts {
            if a.ledgerId != ledgerId { continue }
            if (a.includeInNetWorth ?? 1) == 0 { continue }
            if !(a.isActive ?? true) { continue }
            byType[a.type ?? "", default: 0] += toBase(a.balance, a.currency)
        }
        let order = ["cash", "savings", "investment", "credit_card", "fx", "virtual"]
        return order.map { AccountTypeBalance(type: $0, balance: Currencies.roundToMinorUnits(byType[$0] ?? 0, for: currency)) }
    }

    // MARK: selectTransfers

    /// A transfer between ledgers is listed too, marked `betweenLedgers` (#904).
    /// Only this ledger's half is in its books, so its row is that half alone:
    /// this ledger's account on one side, and on the other the name stamped on
    /// the half when it was written (`Interledger.label`, "Family · Joint"), with
    /// no account id. Both amounts are this half's own figure, in its account's
    /// currency; what the other ledger received or sent is in the other ledger.
    public static func selectTransfers(_ txns: [Tx], _ accounts: [AccountRow], _ ledgerId: String) -> [Transfer] {
        let ledgerAccounts = accounts.filter { $0.ledgerId == ledgerId }
        let nameById = Dictionary(uniqueKeysWithValues: ledgerAccounts.compactMap { a in a.name.map { (a.id, $0) } })
        let curById = Dictionary(uniqueKeysWithValues: ledgerAccounts.compactMap { a in a.currency.map { (a.id, $0) } })
        var groups: [String: [Tx]] = [:]
        var halves = Set<String>()
        var order: [String] = []
        for t in txns {
            if ledgerOf(t) != ledgerId { continue }
            var key = t.transferGroupId
            if key == nil && kindOf(t) == "interledger" {
                key = t.entryId ?? t.id
                halves.insert(key!)
            }
            guard let g = key else { continue }
            if groups[g] == nil { order.append(g) }
            groups[g, default: []].append(t)
        }
        var out: [Transfer] = []
        for id in order {
            let rows = groups[id]!
            if halves.contains(id) {
                let half = rows[0]
                let here = nameById[half.account]
                let there: String? = half.merchant.isEmpty ? nil : half.merchant
                let sent = half.amount < 0
                let currency = curById[half.account] ?? half.currency ?? "USD"
                let amount = abs(half.nativeAmount ?? half.amount)
                out.append(Transfer(
                    id: id, date: half.date, time: half.time, amount: amount, toAmount: amount,
                    fromCurrency: currency, toCurrency: currency,
                    fromAccountId: sent ? half.account : nil, toAccountId: sent ? nil : half.account,
                    fromName: sent ? here : there, toName: sent ? there : here,
                    note: half.note, betweenLedgers: true))
                continue
            }
            let outLeg = rows.first { $0.amount < 0 }
            let inLeg = rows.first { $0.amount > 0 }
            let date = rows.reduce(rows[0].date) { $1.date > $0 ? $1.date : $0 }
            let fromId = outLeg?.account
            let toId = inLeg?.account
            out.append(Transfer(
                id: id, date: date, time: rows.compactMap { $0.time }.first,
                amount: outLeg.map { abs($0.nativeAmount ?? $0.amount) } ?? 0,
                toAmount: inLeg.map { abs($0.nativeAmount ?? $0.amount) } ?? 0,
                fromCurrency: (fromId.flatMap { curById[$0] }) ?? outLeg?.currency ?? "USD",
                toCurrency: (toId.flatMap { curById[$0] }) ?? inLeg?.currency ?? "USD",
                fromAccountId: fromId, toAccountId: toId,
                fromName: fromId.flatMap { nameById[$0] }, toName: toId.flatMap { nameById[$0] },
                note: rows.compactMap { $0.note }.first))
        }
        // Stable: equal-date transfers keep input order (web returns 0 for ties).
        return out.enumerated().sorted { a, b in
            if a.element.date != b.element.date { return a.element.date > b.element.date }
            return a.offset < b.offset
        }.map { $0.element }
    }
}
