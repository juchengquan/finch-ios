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
