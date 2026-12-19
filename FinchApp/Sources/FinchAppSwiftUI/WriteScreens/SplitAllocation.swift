import Foundation
import FinchCore

/// The rows of a split and the arithmetic that keeps them adding up to the total.
/// Axis-agnostic: a purchase split across CATEGORIES (`CategoryPickerRow`) and one
/// split across the ACCOUNTS that paid for it (`SearchablePickerRow`'s `splitting`)
/// share this one allocation model rather than each carrying its own copy.
///
/// Deliberately free of SwiftUI: this is where every allocation rule lives, so the
/// rules are tested directly instead of through a sheet. The view owns presentation
/// only. See `ios/docs/category-split-toggle-design.md` for why each rule is what it is.
struct SplitAllocation: Equatable {

    /// One ticked category or account. `pinned` means the user typed this amount,
    /// so it is held fixed and the unpinned rows divide whatever is left around it.
    struct Row: Equatable, Identifiable {
        /// Category or account id; `""` is the Uncategorized row (a `nil` leg to the
        /// engine) — meaningful for categories only, since every account has a real id.
        var id: String
        var amount: Double
        var pinned: Bool
    }

    private(set) var rows: [Row] = []
    private(set) var total: Double
    /// The currency the rows are typed in — the one the split page shows. Rows
    /// round to its minor units (ISO 4217: whole yen, cents, fils) and the save
    /// gate requires them to reach the total to within half one of its minor
    /// units. `""` (not known yet) takes ISO's default of two decimals, which is
    /// what every split used before #927.
    private(set) var currency: String

    init(total: Double, currency: String = "") {
        self.total = total
        self.currency = currency
    }

    var allocated: Double { rows.reduce(0) { $0 + $1.amount } }
    func isTicked(_ id: String) -> Bool { rows.contains { $0.id == id } }

    mutating func tick(_ id: String) {
        guard !isTicked(id) else { return }
        rows.append(Row(id: id, amount: 0, pinned: false))
        redistribute()
    }

    /// A value pins the row (the user typed it); `nil` unpins it so it floats again.
    ///
    /// Rows are positive magnitudes — `merging`, `cells`, `payload` and the
    /// field display all take `abs`. A minus sign that reaches the field (paste,
    /// a hardware keyboard) is dropped here too: kept signed, it could make the
    /// rows sum to the total while the saved cells (written as magnitudes) added
    /// up to more (#932).
    mutating func setAmount(_ id: String, _ amount: Double?) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        if let amount {
            rows[i].amount = rounded(abs(amount))
            rows[i].pinned = true
        } else {
            rows[i].pinned = false
        }
        redistribute()
    }

    mutating func untick(_ id: String) {
        rows.removeAll { $0.id == id }
        redistribute()
    }

    mutating func setTotal(_ total: Double) {
        self.total = total
        redistribute()
    }

    /// Divide what the pinned rows have not claimed evenly across the unpinned ones,
    /// giving the last of them the remainder so the rows sum to the total exactly —
    /// the same trick the engine uses on its final leg rather than leaving a residue.
    private mutating func redistribute() {
        let claimed = rows.filter(\.pinned).reduce(0) { $0 + $1.amount }
        let free = rows.indices.filter { !rows[$0].pinned }
        guard !free.isEmpty else { return }
        let remaining = max(0, rounded(total - claimed))
        let share = rounded(remaining / Double(free.count))
        var used = 0.0
        for (n, i) in free.enumerated() {
            let isLast = n == free.count - 1
            rows[i].amount = isLast ? rounded(remaining - used) : share
            if !isLast { used += share }
        }
    }

    /// `x` in this split's currency: rounded to its minor units, half away from
    /// zero — the rule the engine stores amounts by (`Currencies.roundToMinorUnits`,
    /// #926). For a two-decimal currency, and for `""`, this is exactly the
    /// `(x * 100).rounded() / 100` every split used before #927.
    func rounded(_ x: Double) -> Double { Currencies.roundToMinorUnits(x, for: currency) }

    // MARK: - Validation and collapse

    /// Why Confirm is blocked, or nil when the selection is writable.
    enum Problem: Equatable {
        /// Two-plus ticked but the transaction has no amount to divide yet.
        case needsAmount
        /// Two-plus ticked but fewer than two carry a positive amount.
        case needsTwo
        /// Funded rows do not add up to the total.
        case sumMismatch
    }

    private var funded: [Row] { rows.filter { $0.amount > 0 } }

    /// Whether the rows reach the total to within half this currency's smallest
    /// unit — the engine's own line (`Currencies.halfMinorUnit`, #758): 0.005
    /// for a two-decimal currency, ¥0.5, 0.0005 BHD. A difference smaller than
    /// that cannot be typed in the currency, and `displayNative` would show it
    /// as nothing.
    ///
    /// **One rule, two readers.** `problem` refuses Save on it and
    /// `PurchaseFlow.isBalanced` puts "N unaccounted" on the grid when it is
    /// false, so ✓ can never be enabled while the red line is showing (#932).
    var isFullyAllocated: Bool {
        abs(total - allocated) < Currencies.halfMinorUnit(for: currency)
    }

    var problem: Problem? {
        // Fewer than two ticked is not a split at all — it is a plain single-category
        // transaction, which is legal and is all the engine will accept below two.
        guard rows.count >= 2 else { return nil }
        guard total > 0 else { return .needsAmount }
        guard funded.count >= 2 else { return .needsTwo }
        // **This is the only check that the rows add up to the total.** Both
        // sheets save through `.saveTransaction` with cells only — its input has
        // no total to compare against — so a split that did not reach the typed
        // total would be SAVED AS THE ROWS' SUM: 50 + 50.01 against a $100 total
        // would save a $100.01 purchase. No per-row slack: Save waits until the
        // split adds up to within half the currency's smallest unit (#932).
        guard isFullyAllocated else { return .sumMismatch }
        return nil
    }

    /// The row a collapse keeps — the largest leg, matching the rule the projection
    /// already uses to pick the category a split displays (and, for accounts, the
    /// same "keep the biggest one" rule applied one axis over).
    ///
    /// **Ties go to the LAST ticked.** The pickers no longer collect amounts, so
    /// a freshly ticked split is all zeros and every row ties; the newest choice
    /// is the most recent thing the user actually said. A REOPENED split does
    /// carry amounts, and there the largest still wins outright.
    ///
    /// `max(by:)` cannot express this — it keeps the first among equals — so the
    /// scan is explicit.
    var dominantId: String? {
        var best: Row?
        for row in rows where best == nil || row.amount >= best!.amount { best = row }
        return best?.id
    }

    /// Every ticked row, funded or not — the SELECTION, where `payload` is what
    /// gets WRITTEN.
    ///
    /// The pickers collect no amounts, so a selection straight off page 1 is all
    /// zeros and `payload` would be empty. Anything deciding *shape* wants this;
    /// only the save path wants `payload`.
    var selection: [(id: String?, amount: Double)] {
        rows.map { (id: $0.id.isEmpty ? nil : $0.id, amount: $0.amount) }
    }

    /// What gets written. Zero rows drop out; `""` becomes a nil (uncategorised) leg
    /// — moot for accounts, which never tick an empty id.
    var payload: [(id: String?, amount: Double)] {
        funded.map { (id: $0.id.isEmpty ? nil : $0.id, amount: $0.amount) }
    }

    /// Load stored splits, folding repeats into one row each. Rows arrive PINNED:
    /// they are amounts the user set before, and must not be re-divided on open.
    /// `currency` is the one the amounts are in, and the page will show.
    static func merging(_ splits: [(id: String?, amount: Double)], total: Double,
                        currency: String) -> SplitAllocation {
        var out = SplitAllocation(total: total, currency: currency)
        for s in splits {
            let id = s.id ?? ""
            if let i = out.rows.firstIndex(where: { $0.id == id }) {
                out.rows[i].amount = out.rounded(out.rows[i].amount + abs(s.amount))
            } else {
                out.rows.append(Row(id: id, amount: out.rounded(abs(s.amount)), pinned: true))
            }
        }
        return out
    }
}
