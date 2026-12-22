import Foundation

public struct AccountSnapshotItem: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let balance: Double
    public let currency: String
    public init(id: String, name: String, balance: Double, currency: String) {
        self.id = id; self.name = name; self.balance = balance; self.currency = currency
    }
}

public struct BudgetSnapshotItem: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let usedPct: Int
    public init(id: String, name: String, usedPct: Int) {
        self.id = id; self.name = name; self.usedPct = usedPct
    }
}

/// Phase 7 — the read-side data the WidgetKit extension + Watch app render. They
/// have no DB access, so the app writes this snapshot to the shared App Group
/// container and the widget/Watch read it. Lives in FinchCore so both the app
/// and the extension targets can use it.
public struct WidgetSnapshot: Codable, Equatable, Sendable {
    public var netWorth: Double
    public var currency: String
    /// Across all spending budgets this period. Over 100 when overspent, below 0 when
    /// more was refunded than spent.
    public var budgetUsedPct: Int
    public var weeklySpent: Double
    public var generatedAt: String
    public var accounts: [AccountSnapshotItem]?
    public var budgets: [BudgetSnapshotItem]?
    /// Hide amounts is on: every surface showing this snapshot — home and lock
    /// screen widgets, the Watch, its complication — masks its figures. Optional so
    /// a snapshot written by an older build still decodes.
    public var masked: Bool?

    public init(netWorth: Double, currency: String, budgetUsedPct: Int, weeklySpent: Double, generatedAt: String,
                accounts: [AccountSnapshotItem]? = nil, budgets: [BudgetSnapshotItem]? = nil, masked: Bool? = nil) {
        self.netWorth = netWorth; self.currency = currency
        self.budgetUsedPct = budgetUsedPct; self.weeklySpent = weeklySpent; self.generatedAt = generatedAt
        self.accounts = accounts; self.budgets = budgets; self.masked = masked
    }

    /// Net worth in base currency — sum of `includeInNetWorth` account balances,
    /// each converted account-currency → base. Pure (testable).
    public static func netWorth(_ accounts: [AccountRow], toBase: (Double, String?) -> Double) -> Double {
        accounts.filter { ($0.includeInNetWorth ?? 1) == 1 }
            .reduce(0.0) { $0 + toBase($1.balance, $1.currency) }
    }

    /// Aggregate budget usage % across spending budgets this period (used / base).
    /// Income goals are left out: "$0 of a $10,000 salary goal" counted as unused
    /// budget, so $900 of $1,000 spent read 8% instead of 90%. Pure.
    public static func budgetUsedPct(_ budgets: [BudgetRow], _ txns: [Tx], _ today: String,
                                     _ categories: [CategoryNode], currency: String = "USD") -> Int {
        var used = 0.0, base = 0.0
        for b in budgets where b.type == "expense" {
            let p = Selectors.budgetProgress(b, txns, today, categories, currency: currency)
            used += p.used; base += p.base
        }
        guard base > 0 else { return 0 }
        return Int((used / base * 100).rounded())
    }
}

/// Left beside the widget snapshot while the app can't open the ledger because the
/// version check refused it (version-checks design §2.3): the snapshot stays, and the
/// widget shows its figures dimmed, with `note`. Removed once the ledger opens.
///
/// It holds no ledger data, only the note, already in the app's language: the widget
/// bundles no string catalog, so it can't translate the note itself.
public struct WidgetStaleMark: Codable, Equatable, Sendable {
    public var note: String
    public init(note: String) { self.note = note }

    /// What the widget says when a mark can't be decoded. The app's English note.
    public static let fallbackNote = "Out of date · open finch"

    /// Where a tap on a widget goes: `url` while its figures are current; nil, which
    /// opens finch itself, while they are marked out of date (owner, 2026-12-15).
    public static func tapURL(_ url: URL?, stale: WidgetStaleMark?) -> URL? {
        stale == nil ? url : nil
    }
}

/// What a widget reads from the App Group: the app's last figures and, when the app
/// marked them out of date, the mark. A mark only applies to figures a widget shows.
public struct WidgetReading: Equatable, Sendable {
    public let snapshot: WidgetSnapshot?
    /// The mark, or nil. Always nil with no snapshot: there are no figures to show as
    /// old, so the widget looks as it does before the app first writes one.
    public let stale: WidgetStaleMark?

    public init(snapshot: WidgetSnapshot?, mark: WidgetStaleMark?) {
        self.snapshot = snapshot
        self.stale = snapshot == nil ? nil : mark
    }

    /// The mark for a widget showing `item` from the snapshot (an account, a budget):
    /// nil when it has none to show and says "Pick an account" instead.
    public func stale<Item>(for item: Item?) -> WidgetStaleMark? {
        item == nil ? nil : stale
    }
}

/// The shared App Group container (Phase 6.5 setup) — the cross-process scratch
/// space the Share Extension, Widget, and Watch use. Falls back to Application
/// Support when the App Group isn't available (e.g. an unsigned simulator build
/// without the container provisioned), so callers never crash.
public enum AppGroup {
    public static let identifier = "group.com.juchengquan.finch"

    public static var containerURL: URL {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// Where the widget snapshot is written/read.
    public static var widgetSnapshotURL: URL {
        containerURL.appendingPathComponent("widget_snapshot.json")
    }

    /// Decode the current widget snapshot (nil when none written yet).
    public static func readWidgetSnapshot(at url: URL = widgetSnapshotURL) -> WidgetSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WidgetSnapshot.self, from: data)
    }

    /// The snapshot and its out-of-date mark, as a widget shows them (`WidgetReading`).
    public static func readWidget(snapshotAt snapshotURL: URL = widgetSnapshotURL,
                                  staleAt staleURL: URL = widgetStaleURL) -> WidgetReading {
        WidgetReading(snapshot: readWidgetSnapshot(at: snapshotURL), mark: readWidgetStaleMark(at: staleURL))
    }

    /// Where the app marks the widget snapshot out of date (`WidgetStaleMark`).
    public static var widgetStaleURL: URL {
        containerURL.appendingPathComponent("widget_snapshot.stale.json")
    }

    /// The mark at `url`, or nil when the snapshot's figures are current. A mark that
    /// exists but can't be decoded still marks them out of date.
    public static func readWidgetStaleMark(at url: URL = widgetStaleURL) -> WidgetStaleMark? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONDecoder().decode(WidgetStaleMark.self, from: data))
            ?? WidgetStaleMark(note: WidgetStaleMark.fallbackNote)
    }

    /// Write `mark` at `url`, or remove it for nil. Returns whether the file changed,
    /// so the caller asks WidgetKit for a redraw only when there is something new.
    @discardableResult
    public static func setWidgetStaleMark(_ mark: WidgetStaleMark?, at url: URL = widgetStaleURL) -> Bool {
        let fm = FileManager.default
        guard let mark else {
            guard fm.fileExists(atPath: url.path) else { return false }
            return (try? fm.removeItem(at: url)) != nil
        }
        guard let data = try? JSONEncoder().encode(mark) else { return false }
        if fm.contents(atPath: url.path) == data { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    // Phase 6.5 — Share Extension handoff: the extension stages files +
    // manifests here; the app imports them on launch.
    public static var pendingManifestsDir: URL { containerURL.appendingPathComponent("pending_attachments/manifests", isDirectory: true) }
    public static var pendingFilesDir: URL { containerURL.appendingPathComponent("pending_attachments/files", isDirectory: true) }
}

/// Phase 6.5 — a receipt staged by the Share Extension into the App Group,
/// awaiting import by the app (which dispatches addTransaction + setEntryAttachment).
public struct PendingAttachment: Codable, Equatable, Sendable {
    public let id: String
    public let kind: String          // "image" | "pdf"
    public let relPath: String       // relative to the App Group container
    public let mimeType: String
    public let byteSize: Int
    public let sha256: String
    public let originalFilename: String?
    public init(id: String, kind: String, relPath: String, mimeType: String, byteSize: Int, sha256: String, originalFilename: String?) {
        self.id = id; self.kind = kind; self.relPath = relPath; self.mimeType = mimeType
        self.byteSize = byteSize; self.sha256 = sha256; self.originalFilename = originalFilename
    }
}
