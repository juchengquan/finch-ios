import XCTest
@testable import FinchCore

/// #934: a summary figure is an amount in a currency, so it keeps that
/// currency's own decimals (three for the dinar, none for the yen) instead of
/// always rounding to cents. USD is unchanged: `roundToMinorUnits` at 2 is `r2`
/// to the bit.
final class SummaryCurrencyDecimalsTests: XCTestCase {
    private func tx(_ amount: Double, _ date: String, kind: String? = nil) -> Tx {
        Tx(id: UUID().uuidString, merchant: "M", category: nil, amount: amount,
           account: "a1", date: date, pending: false, ledgerId: "personal", kind: kind)
    }

    private func account(_ balance: Double, _ currency: String = "USD", type: String = "cash",
                         openingBase: Double? = nil) -> AccountRow {
        AccountRow(id: "a1", balance: balance, ledgerId: "personal", currency: currency,
                   includeInNetWorth: 1, isActive: true, name: "A", type: type,
                   openingBalanceBase: openingBase)
    }

    private func budget(_ amount: Double) -> BudgetRow {
        BudgetRow(id: "b1", ledgerId: "personal", groupId: nil, name: "B", type: "expense",
                  amount: amount, saved: 0, carryForward: 0, frequency: "monthly",
                  startDate: "2026-01-01", endDate: nil, isRecurring: 1, rollover: 0,
                  rolloverLimit: nil, pendingAmount: nil, lastRolledPeriod: nil,
                  accountIds: [], categoryIds: [], tagIds: [], counterpartyIds: [], warningPct: 80)
    }

    private func holding(shares: Double, costBasis: Double, currency: String, lastPrice: Double?) -> Holding {
        Holding(id: "h1", ledgerId: "personal", accountId: "a1", symbol: "X", name: nil,
                shares: shares, costBasis: costBasis, currency: currency,
                lastPrice: lastPrice, lastPriceDate: nil, notes: nil)
    }

    func test_budgetProgress_keepsTheDinarFils() {
        let p = Selectors.budgetProgress(budget(1.234), [tx(-1.234, "2026-05-03")], "2026-05-15", [], currency: "BHD")
        XCTAssertEqual(p.base, 1.234)      // r2 would give 1.23
        XCTAssertEqual(p.used, 1.234)
        XCTAssertEqual(p.remaining, 0)     // r2 on 1.23 - 1.234 would read -0.00
    }

    func test_budgetProgress_roundsYenToWholeYen() {
        let p = Selectors.budgetProgress(budget(1000.4), [tx(-333, "2026-05-03")], "2026-05-15", [], currency: "JPY")
        XCTAssertEqual(p.base, 1000)       // r2 would give 1000.4
        XCTAssertEqual(p.remaining, 667)
    }

    func test_netWorthByMonth_keepsTheDinarFilsAndYenWhole() {
        let bhd = Selectors.netWorthByMonth([], [account(1000.1234, "BHD")], "personal", "2026-05", 1, { a, _ in a }, "BHD")
        XCTAssertEqual(bhd.last?.v ?? .nan, 1000.123) // r2 would cut it to 1000.12
        let jpy = Selectors.netWorthByMonth([], [account(1000.6, "JPY")], "personal", "2026-05", 1, { a, _ in a }, "JPY")
        XCTAssertEqual(jpy.last?.v ?? .nan, 1001) // whole yen, not 1000.6
    }

    func test_netWorthExplained_keepsTheDinarNetAndFx() {
        let accounts = [account(1000.006, "BHD")]
        let txns = [tx(-0.002, "2026-05-10", kind: "expense"), tx(-0.001, "2026-05-11", kind: "transfer")]
        let row = Selectors.netWorthExplained(txns, accounts, "personal", "2026-05", 1, { a, _ in a }, "BHD").first
        XCTAssertEqual(row?.net ?? .nan, -0.003) // r2 would show 0
        XCTAssertEqual(row?.fx ?? .nan, -0.001) // r2 would show 0
    }

    func test_netWorthByAccountType_roundsToTheLedgerCurrency() {
        func cash(_ currency: String) -> Double {
            Selectors.netWorthByAccountType([account(100.1234)], "personal", { a, _ in a }, currency)
                .first { $0.type == "cash" }!.balance
        }
        XCTAssertEqual(cash("BHD"), 100.123)
        XCTAssertEqual(cash("JPY"), 100)
    }

    func test_monthForecast_keepsTheDinarRunRateAndRoundsYen() {
        let txns = [tx(-1, "2026-05-02")]
        let bhd = Selectors.monthForecast(txns, [], "personal", "2026-05", "2026-05-03", currency: "BHD")!
        XCTAssertEqual(bhd.dailyRunRate, 0.333)
        XCTAssertEqual(bhd.unscheduledRest, 9.333)
        XCTAssertEqual(bhd.projected, 10.333)
        let jpy = Selectors.monthForecast(txns, [], "personal", "2026-05", "2026-05-03", currency: "JPY")!
        XCTAssertEqual(jpy.dailyRunRate, 0)
        XCTAssertEqual(jpy.unscheduledRest, 9)
        XCTAssertEqual(jpy.projected, 10) // whole yen, not 10.33
    }

    func test_holdings_roundToTheirOwnCurrency() {
        let h = holding(shares: 1, costBasis: 0.0004, currency: "BHD", lastPrice: 1.234)
        XCTAssertEqual(Selectors.holdingValue(h), 1.234)
        XCTAssertEqual(Selectors.holdingGainLoss(h), 1.234) // r2 would give 1.23
        XCTAssertEqual(Selectors.holdingsValueForAccount([h], "a1", currency: "BHD"), 1.234)
        let y = holding(shares: 3, costBasis: 0, currency: "JPY", lastPrice: 333.4)
        XCTAssertEqual(Selectors.holdingValue(y), 1000) // whole yen, not 1000.2
    }

    /// #1020: the holdings gate is "investment OR this account holds positions",
    /// not the account type alone. A savings account with holdings shows them.
    func test_investmentAccountTotal_showsHoldingsOnANonInvestmentAccount() {
        let h = holding(shares: 10, costBasis: 1000, currency: "USD", lastPrice: 120)
        XCTAssertTrue(Selectors.accountShowsHoldings("savings", [h], "a1"))
        XCTAssertEqual(Selectors.investmentAccountTotal(account(5000, type: "savings"), [h]), 6200)
        // No holdings of its own: the savings account stays cash.
        XCTAssertFalse(Selectors.accountShowsHoldings("savings", [], "a1"))
        XCTAssertEqual(Selectors.investmentAccountTotal(account(5000, type: "savings"), []), 5000)
        // Another account's holding does not count.
        let other = AccountRow(id: "a2", balance: 5000, currency: "USD", type: "savings")
        XCTAssertEqual(Selectors.investmentAccountTotal(other, [h]), 5000)
        // Investment accounts always show holdings.
        XCTAssertTrue(Selectors.accountShowsHoldings("investment", [], "a1"))
    }
}
