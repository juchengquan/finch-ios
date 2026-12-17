import Foundation

/// ISO 4217 active alphabetic currency codes — the option set for the FX rate
/// picker. Sorted + unique. (USD is included; the picker filters it out as the
/// hub.) Codes beyond the few in `Money.currencies` format via the `Money.format`
/// fallback (`"CODE 1.23"`), which is fine for a rate-entry picker.
public enum Currencies {
    /// ISO 4217 minor units — fraction digits per currency, EXCEPTIONS ONLY
    /// (absent ⇒ 2, the ISO default). Checked in rather than read from platform
    /// ICU data, which drifts by OS version; mirrored at frontend/lib/currency.ts
    /// and pinned to it by CurrencyParityTests + currency-minor-units.json.
    public static let minorUnitExceptions: [String: Int] = [
        // 0-decimal currencies
        "BIF": 0, "CLP": 0, "DJF": 0, "GNF": 0, "ISK": 0, "JPY": 0, "KMF": 0, "KRW": 0,
        "PYG": 0, "RWF": 0, "UGX": 0, "VND": 0, "VUV": 0, "XAF": 0, "XOF": 0, "XPF": 0,
        // 3-decimal currencies
        "BHD": 3, "IQD": 3, "JOD": 3, "KWD": 3, "LYD": 3, "OMR": 3, "TND": 3,
    ]

    /// Fraction digits for `code`; unknown codes take the ISO default (2).
    public static func minorUnits(for code: String) -> Int {
        minorUnitExceptions[code] ?? 2
    }

    /// Half the currency's smallest unit — 0.5 for JPY, 0.005 for USD, 0.0005
    /// for BHD: the most two figures in that currency can differ by and still be
    /// the same amount once each is rounded to it. Mirror of the web's
    /// `halfMinorUnit` (frontend/lib/currency.ts); dividing by an exact power of
    /// ten gives the same double on both sides, and 0.005 exactly for
    /// two-decimal codes.
    public static func halfMinorUnit(for code: String) -> Double {
        var scale = 1.0
        for _ in 0..<minorUnits(for: code) { scale *= 10 }
        return 0.5 / scale
    }

    /// The most fraction digits any currency has (3: BHD, KWD, …). Every stored
    /// amount has at most this many decimals, so a sum of them is exact here.
    /// Mirror of the web's `FINEST_MINOR_UNITS` (frontend/lib/currency.ts).
    public static let finestMinorUnits = max(2, minorUnitExceptions.values.max() ?? 2)

    /// SQL for the digits an account's cached balance is kept to, given the SQL
    /// `column` holding its currency: the currency's minor units, never fewer than
    /// 2 (#926). `CASE WHEN c IN ('BHD',…) THEN 3 ELSE 2 END`, built from the
    /// table above, so the audit and the re-derive compare and store a balance at
    /// exactly the precision `recomputeAccountFromPostings` keeps it. Mirror of the
    /// web's `balanceDigitsSql` (frontend/lib/currency.ts); both build the same text.
    public static func balanceDigitsSQL(_ column: String) -> String {
        var byDigits: [Int: [String]] = [:]
        for (code, digits) in minorUnitExceptions where digits > 2 { byDigits[digits, default: []].append(code) }
        if byDigits.isEmpty { return "2" }
        let whens = byDigits.keys.sorted().map { digits in
            "WHEN \(column) IN (\(byDigits[digits]!.sorted().map { "'\($0)'" }.joined(separator: ","))) THEN \(digits)"
        }
        return "CASE \(whens.joined(separator: " ")) ELSE 2 END"
    }

    /// Round an amount to its currency's own precision — ISO 4217 minor units
    /// (0 for JPY, 2 for USD, 3 for BHD) — half away from zero (#926). The rule
    /// for every amount the engine STORES, in the currency the amount is in: an
    /// account leg's amount in the account's currency, a base amount in the
    /// ledger's base currency.
    ///
    /// For a two-decimal code this is `Entries.r2` to the bit: the same
    /// expression, with a scale of exactly 100. Mirror of the web's
    /// `roundToMinorUnits` (frontend/lib/round.ts).
    public static func roundToMinorUnits(_ n: Double, for code: String) -> Double {
        round(n, digits: minorUnits(for: code))
    }

    /// Whether two figures in `code` are the same amount once stored (#928): each
    /// rounded to the currency's minor units, then compared exactly. Rounding a
    /// figure always gives the same double for the same multiple of the minor
    /// unit, so no tolerance is needed. The rule for a same-currency transfer's
    /// two sides: 10.00 and 10.004 are the same dollar amount, 10.004 and 10.006
    /// are not (10.00 and 10.01). Mirror of the web's `sameStoredAmount`
    /// (frontend/lib/round.ts).
    public static func sameStoredAmount(_ a: Double, _ b: Double, for code: String) -> Bool {
        roundToMinorUnits(a, for: code) == roundToMinorUnits(b, for: code)
    }

    /// A sum of stored amounts, rounded only to strip float dust (#926): to
    /// `finestMinorUnits` (3) decimals. Each stored amount has at most that many —
    /// its currency's own (newer rows) or two (older rows, stored to the cent
    /// whatever the currency) — so the sum is exact in any currency, and a yen sum
    /// keeps an older row's cents. Needs no currency, so a selector can use it.
    ///
    /// For a sum of two-decimal amounts it is `r2`'s result to the bit: both land
    /// on the double nearest the same multiple of 0.01. Not for an average, a
    /// product or a typed figure, which can carry more decimals than any stored
    /// amount. Mirror of the web's `roundSum` (frontend/lib/round.ts).
    public static func roundSum(_ n: Double) -> Double {
        round(n, digits: finestMinorUnits)
    }

    /// Half away from zero at `digits` decimals — `r2`'s expression at any
    /// precision (a negative zero stays negative, as `r2`'s does).
    private static func round(_ n: Double, digits: Int) -> Double {
        var scale = 1.0
        for _ in 0..<digits { scale *= 10 }
        return (n * scale).rounded() / scale
    }

    public static let iso: [String] = [
        "AED", "AFN", "ALL", "AMD", "ANG", "AOA", "ARS", "AUD", "AWG", "AZN",
        "BAM", "BBD", "BDT", "BGN", "BHD", "BIF", "BMD", "BND", "BOB", "BRL",
        "BSD", "BTN", "BWP", "BYN", "BZD", "CAD", "CDF", "CHF", "CLP", "CNY",
        "COP", "CRC", "CUP", "CVE", "CZK", "DJF", "DKK", "DOP", "DZD", "EGP",
        "ERN", "ETB", "EUR", "FJD", "FKP", "GBP", "GEL", "GHS", "GIP", "GMD",
        "GNF", "GTQ", "GYD", "HKD", "HNL", "HTG", "HUF", "IDR", "ILS", "INR",
        "IQD", "IRR", "ISK", "JMD", "JOD", "JPY", "KES", "KGS", "KHR", "KMF",
        "KPW", "KRW", "KWD", "KYD", "KZT", "LAK", "LBP", "LKR", "LRD", "LSL",
        "LYD", "MAD", "MDL", "MGA", "MKD", "MMK", "MNT", "MOP", "MRU", "MUR",
        "MVR", "MWK", "MXN", "MYR", "MZN", "NAD", "NGN", "NIO", "NOK", "NPR",
        "NZD", "OMR", "PAB", "PEN", "PGK", "PHP", "PKR", "PLN", "PYG", "QAR",
        "RON", "RSD", "RUB", "RWF", "SAR", "SBD", "SCR", "SDG", "SEK", "SGD",
        "SHP", "SLE", "SOS", "SRD", "SSP", "STN", "SYP", "SZL", "THB", "TJS",
        "TMT", "TND", "TOP", "TRY", "TTD", "TWD", "TZS", "UAH", "UGX", "USD",
        "UYU", "UZS", "VED", "VES", "VND", "VUV", "WST", "XAF", "XCD", "XOF",
        "XPF", "YER", "ZAR", "ZMW", "ZWL",
    ]
}
