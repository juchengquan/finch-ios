import Foundation

// Phase 1.5 batch 4 — holdings / FX selectors (mirror of lib/select.ts).

/// A holding/position (mirror of lib/db/domain/holdings/types.ts::Holding).
public struct Holding: Equatable, Sendable, Codable, Identifiable {
    public let id: String
    public let ledgerId: String
    public let accountId: String
    public let symbol: String
    public let name: String?
    public let shares: Double
    public let costBasis: Double
    public let currency: String
    public let lastPrice: Double?
    public let lastPriceDate: String?
    public let notes: String?
}

extension Selectors {

    /// Holdings for one account.
    public static func holdingsForAccount(_ holdings: [Holding], _ accountId: String) -> [Holding] {
        holdings.filter { $0.accountId == accountId }
    }

    /// Live market value of one position (own currency). Nil when no price logged.
    public static func holdingValue(_ h: Holding) -> Double? {
        guard let price = h.lastPrice else { return nil }
        return Currencies.roundToMinorUnits(h.shares * price, for: h.currency)
    }

    /// Unrealized gain/loss on one position (value − costBasis). Nil when no price.
    public static func holdingGainLoss(_ h: Holding) -> Double? {
        guard let v = holdingValue(h) else { return nil }
        return Currencies.roundToMinorUnits(v - h.costBasis, for: h.currency)
    }

    /// Sum of holding values for `accountId` (account currency); priced positions
    /// use value, unpriced ones fall back to cost basis.
    public static func holdingsValueForAccount(_ holdings: [Holding], _ accountId: String,
                                               currency: String = "USD") -> Double {
        var total = 0.0
        for h in holdings where h.accountId == accountId {
            total += holdingValue(h) ?? h.costBasis
        }
        return Currencies.roundToMinorUnits(total, for: currency)
    }

    /// Whether an account's holdings panel applies: investment accounts always,
    /// and any other account type that actually holds positions. iOS can record
    /// holdings on a non-investment account, and hiding them understates the
    /// account's value.
    public static func accountShowsHoldings(_ accountType: String?, _ holdings: [Holding],
                                            _ accountId: String) -> Bool {
        accountType == "investment" || holdings.contains { $0.accountId == accountId }
    }

    /// Total value of an account that shows holdings: cash + holdings value. The
    /// same gate as the holdings panel (`accountShowsHoldings`) decides:
    /// investment accounts always, other types only when they hold positions of
    /// their own. Anything else returns the cash balance unchanged (account
    /// currency).
    public static func investmentAccountTotal(_ account: AccountRow, _ holdings: [Holding]) -> Double {
        if !accountShowsHoldings(account.type, holdings, account.id) { return account.balance }
        return Currencies.roundToMinorUnits(account.balance + holdingsValueForAccount(holdings, account.id, currency: account.currency ?? ""), for: account.currency ?? "")
    }

    /// Unrealized FX gain/loss on one account, in ledger base.
    ///   cost basis    = openingBalanceBase + Σ amount_base of confirmed txns
    ///   current value = toBase(currentBalance, accountCurrency)
    public static func unrealizedFx(_ account: AccountRow, _ txns: [Tx],
                                    _ toBase: ToBase = { a, _ in a },
                                    currency: String = "USD") -> Double {
        let currentValueBase = toBase(account.balance, account.currency)
        var costBasis = account.openingBalanceBase ?? 0
        for t in txns {
            if ledgerOf(t) != account.ledgerId { continue }
            if t.account != account.id { continue }
            if (t.pending ?? false) { continue }
            costBasis += t.amount
        }
        return Currencies.roundToMinorUnits(currentValueBase - costBasis, for: currency)
    }
}
