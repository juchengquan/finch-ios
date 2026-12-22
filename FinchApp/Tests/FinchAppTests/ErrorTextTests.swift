import XCTest
import FinchCore
@testable import FinchApp

/// `i18nMessage` is what every write screen shows for a refused write.
final class ErrorTextTests: XCTestCase {
    private let noRate = I18nError("error.fx.noRate", ["from": "KRW", "to": "USD", "currency": "KRW"],
                                   "No exchange rate for KRW → USD yet. Enter a KRW rate by hand in Settings › Currencies, or turn KRW on there and tap Refresh now.")

    func test_english_isTheEngineMessage() {
        XCTAssertEqual(i18nMessage(noRate, zh: false), noRate.message)
    }

    /// The zh string names the pair: placeholders are filled, not shown as braces.
    func test_zh_fillsThePlaceholders() {
        let s = i18nMessage(noRate, zh: true)
        XCTAssertTrue(s.contains("KRW → USD"), s)
        XCTAssertFalse(s.contains("{"), s)
    }

    /// Refusing to skip a posted occurrence names it, as the English does, and says
    /// 记账 like the neighbouring scheduled errors rather than 发布.
    func test_zh_skipAlreadyPosted_namesTheItemAndDate() {
        let e = I18nError("error.scheduled.skipAlreadyPosted", ["name": "Gym", "date": "2026-04-15"],
                          "\"Gym\" was already posted for 2026-04-15")
        let s = i18nMessage(e, zh: true)
        XCTAssertTrue(s.contains("Gym") && s.contains("2026-04-15"), s)
        XCTAssertTrue(s.contains("记账"), s)
        XCTAssertFalse(s.contains("发布"), s)
    }

    /// The ledger-delete refusal (#874) names the ledger and the transfer count in zh,
    /// as the English does. One template serves every count, so it says 相关转账
    /// ("the transfers concerned"), which reads right for one transfer as for
    /// several; 这些转账 ("these transfers") read wrong at a count of 1.
    func test_zh_ledgerDeleteRefusal_namesTheLedgerAndCount() {
        for count in ["1", "2"] {
            let e = I18nError("error.ledger.hasInterledgerTransfers", ["name": "Travel", "count": count],
                              "Travel can't be deleted.")
            let s = i18nMessage(e, zh: true)
            XCTAssertTrue(s.contains("Travel") && s.contains("有 \(count) 笔转账"), s)
            XCTAssertTrue(s.contains("请先删除相关转账"), s)
            XCTAssertFalse(s.contains("这些"), "plural-only wording at count \(count): \(s)")
            XCTAssertFalse(s.contains("{"), s)
        }
    }

    func test_zh_refundLinkRefusals_haveChinese() {
        for code in ["error.refund.purchaseGone", "error.refund.ofItself"] {
            let s = i18nMessage(I18nError(code, [:], "Fallback"), zh: true)
            XCTAssertTrue(s.contains("退款"), "\(code): \(s)")
        }
    }

    func test_zh_withoutAnEntry_fallsBackToEnglish() {
        let e = I18nError("error.not.a.code", [:], "Fallback")
        XCTAssertEqual(i18nMessage(e, zh: true), "Fallback")
    }
}
