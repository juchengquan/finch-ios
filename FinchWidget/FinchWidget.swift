import AppIntents
import WidgetKit
import SwiftUI
import FinchCore

/// Phase 7 — the WidgetKit extension. Read-only; it renders the `WidgetSnapshot`
/// the app writes to the shared App Group container (no DB access in the
/// extension process). Net worth + a budget ring + this week's spend.
struct FinchEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
    /// The app can't open the ledger, so `snapshot` is out of date (#898).
    var stale: WidgetStaleMark?
}

/// How out-of-date figures look: dimmed, beside the app's note (#898).
extension View {
    func dimmed(_ stale: WidgetStaleMark?) -> some View { opacity(stale == nil ? 1 : 0.4) }
}

/// An inline lock-screen widget's single line. It can't be dimmed and has no room for
/// the note, so while stale a clock symbol goes in front (owner, 2026-12-15), and
/// VoiceOver reads the note for it.
struct InlineLine: View {
    let text: Text
    let stale: WidgetStaleMark?
    var body: some View {
        if let stale {
            Label {
                text
            } icon: {
                Image(systemName: "clock.badge.exclamationmark")
                    .accessibilityLabel(Text(verbatim: stale.note))
            }
        } else {
            text
        }
    }
}

/// The app's note on out-of-date figures. Already in the app's language. It shrinks rather
/// than truncates: the small widgets have about 100pt for it.
struct StaleNote: View {
    let mark: WidgetStaleMark
    var body: some View {
        Text(verbatim: mark.note).font(.caption2).foregroundStyle(.secondary)
            .lineLimit(1).minimumScaleFactor(0.65)
    }
}

struct FinchProvider: TimelineProvider {
    func placeholder(in context: Context) -> FinchEntry { FinchEntry(date: Date(), snapshot: nil) }

    func getSnapshot(in context: Context, completion: @escaping (FinchEntry) -> Void) {
        completion(entry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<FinchEntry>) -> Void) {
        let entry = entry()
        // Refresh hourly; the app also rewrites the snapshot after every write.
        completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(3600))))
    }

    private func entry() -> FinchEntry {
        let reading = AppGroup.readWidget()
        return FinchEntry(date: Date(), snapshot: reading.snapshot, stale: reading.stale)
    }
}

struct FinchWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: FinchEntry

    private var pct: Int { entry.snapshot?.budgetUsedPct ?? 0 }
    private var nw: String { money(entry.snapshot?.netWorth, entry.snapshot?.currency) }
    private var wk: String { money(entry.snapshot?.weeklySpent, entry.snapshot?.currency) }

    var body: some View {
        switch family {
        case .accessoryCircular:
            Gauge(value: Double(max(0, pct)), in: 0...100) {
                Text("Budget")
            } currentValueLabel: {
                Text("\(pct)")
            }
            .gaugeStyle(.accessoryCircular)
            .dimmed(entry.stale)
            .containerBackground(.clear, for: .widget)
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 2) {
                Group {
                    Text("Net worth").font(.caption2).foregroundStyle(.secondary)
                    Text(nw).font(.headline).minimumScaleFactor(0.6).widgetAccentable().privacySensitive()
                }
                .dimmed(entry.stale)
                // Three lines fit: the note takes the place of the smaller figures.
                if let stale = entry.stale {
                    StaleNote(mark: stale)
                } else {
                    Text("Budget \(pct)% · Wk \(wk)").font(.caption2).foregroundStyle(.secondary).privacySensitive()
                }
            }
            .containerBackground(.clear, for: .widget)
        case .accessoryInline:
            InlineLine(text: Text("finch · \(nw)"), stale: entry.stale).privacySensitive()
                .containerBackground(.clear, for: .widget)
        default:
            systemLayout
                .containerBackground(.fill.tertiary, for: .widget)
        }
    }

    private var systemLayout: some View {
        VStack(alignment: .leading, spacing: 6) {
            figures.dimmed(entry.stale)
            if let stale = entry.stale { StaleNote(mark: stale) }
        }
        .padding()
    }

    private var figures: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Net worth").font(.caption2).foregroundStyle(.secondary)
            Text(nw).font(.title3).fontWeight(.semibold).minimumScaleFactor(0.6).privacySensitive()
            Spacer(minLength: 2)
            HStack {
                Gauge(value: Double(max(0, pct)), in: 0...100) {
                    Text("Budget")
                } currentValueLabel: {
                    Text("\(pct)%").font(.caption2)
                }
                .gaugeStyle(.accessoryCircularCapacity)
                .scaleEffect(0.8)
                VStack(alignment: .leading, spacing: 1) {
                    Text("This week").font(.caption2).foregroundStyle(.secondary)
                    Text(wk).font(.caption).fontWeight(.medium).privacySensitive()
                }
            }
        }
    }

    /// The phone's "Hide amounts" reaches the widget through the snapshot.
    private func money(_ amount: Double?, _ currency: String?) -> String {
        guard let amount else { return "—" }
        if entry.snapshot?.masked == true { return maskedAmount }
        let f = NumberFormatter(); f.numberStyle = .currency; f.currencyCode = currency ?? "USD"
        f.maximumFractionDigits = 0
        return f.string(from: NSNumber(value: amount)) ?? "\(Int(amount))"
    }
}

struct FinchWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "FinchOverview", provider: FinchProvider()) { entry in
            // While stale a tap opens finch itself: the ledger can't take a transaction.
            FinchWidgetView(entry: entry)
                .widgetURL(WidgetStaleMark.tapURL(URL(string: "finch://add"), stale: entry.stale))
        }
        .configurationDisplayName("finch overview")
        .description("Net worth, budget usage, and this week's spending.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

/// `finch://add`, optionally carrying the account to pre-select in the Add sheet
/// (parsed by `DeepLinkRouter.handle`).
func addURL(accountId: String?) -> URL? {
    var c = URLComponents()
    c.scheme = "finch"
    c.host = "add"
    if let accountId { c.queryItems = [URLQueryItem(name: "account", value: accountId)] }
    return c.url
}

/// What a masked amount reads as — the app's `FinchStore.moneyMask`.
let maskedAmount = "••••"

struct AccountEntry: TimelineEntry {
    let date: Date
    let item: AccountSnapshotItem?
    var masked = false
    var stale: WidgetStaleMark?
}

struct AccountProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> AccountEntry { AccountEntry(date: Date(), item: nil) }
    func snapshot(for configuration: SelectAccountIntent, in context: Context) async -> AccountEntry { entry(configuration) }
    func timeline(for configuration: SelectAccountIntent, in context: Context) async -> Timeline<AccountEntry> {
        Timeline(entries: [entry(configuration)], policy: .after(Date().addingTimeInterval(3600)))
    }
    private func entry(_ c: SelectAccountIntent) -> AccountEntry {
        let reading = AppGroup.readWidget(), snap = reading.snapshot
        let item = snap?.accounts?.first { $0.id == c.account?.id } ?? snap?.accounts?.first
        return AccountEntry(date: Date(), item: item, masked: snap?.masked == true, stale: reading.stale(for: item))
    }
}

struct AccountWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: AccountEntry
    var body: some View {
        if let item = entry.item {
            let amount = entry.masked ? maskedAmount : Money.format(item.balance, currency: item.currency)
            switch family {
            case .accessoryInline:
                InlineLine(text: Text("\(item.name) · \(amount)"), stale: entry.stale)
                    .privacySensitive().containerBackground(.clear, for: .widget)
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 2) {
                    Group {
                        Text(item.name).font(.caption2).foregroundStyle(.secondary)
                        Text(amount).font(.headline).minimumScaleFactor(0.6).widgetAccentable().privacySensitive()
                    }
                    .dimmed(entry.stale)
                    if let stale = entry.stale { StaleNote(mark: stale) }
                }.containerBackground(.clear, for: .widget)
            default:
                VStack(alignment: .leading, spacing: 4) {
                    Group {
                        Text(item.name).font(.caption).foregroundStyle(.secondary)
                        Text(amount).font(.title3).fontWeight(.semibold).minimumScaleFactor(0.6).privacySensitive()
                    }
                    .dimmed(entry.stale)
                    if let stale = entry.stale { StaleNote(mark: stale) }
                }.padding().containerBackground(.fill.tertiary, for: .widget)
            }
        } else {
            Text("Pick an account").font(.caption).foregroundStyle(.secondary)
                .containerBackground(.fill.tertiary, for: .widget)
        }
    }
}

struct AccountWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "FinchAccount", intent: SelectAccountIntent.self, provider: AccountProvider()) { entry in
            // Quick-add lands on this widget's account (falls back to a plain add
            // while unconfigured/empty); while stale, finch itself.
            AccountWidgetView(entry: entry)
                .widgetURL(WidgetStaleMark.tapURL(addURL(accountId: entry.item?.id), stale: entry.stale))
        }
        .configurationDisplayName("finch account")
        .description("A chosen account's balance.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryInline])
    }
}

struct BudgetEntry: TimelineEntry {
    let date: Date
    let item: BudgetSnapshotItem?
    var stale: WidgetStaleMark?
}

struct BudgetProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> BudgetEntry { BudgetEntry(date: Date(), item: nil) }
    func snapshot(for configuration: SelectBudgetIntent, in context: Context) async -> BudgetEntry { entry(configuration) }
    func timeline(for configuration: SelectBudgetIntent, in context: Context) async -> Timeline<BudgetEntry> {
        Timeline(entries: [entry(configuration)], policy: .after(Date().addingTimeInterval(3600)))
    }
    private func entry(_ c: SelectBudgetIntent) -> BudgetEntry {
        let reading = AppGroup.readWidget(), snap = reading.snapshot
        let item = snap?.budgets?.first { $0.id == c.budget?.id } ?? snap?.budgets?.first
        return BudgetEntry(date: Date(), item: item, stale: reading.stale(for: item))
    }
}

struct BudgetWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: BudgetEntry
    var body: some View {
        if let item = entry.item {
            switch family {
            case .accessoryCircular:
                Gauge(value: Double(max(0, item.usedPct)), in: 0...100) { Text("Budget") } currentValueLabel: { Text("\(item.usedPct)") }
                    .gaugeStyle(.accessoryCircular)
                    .dimmed(entry.stale)
                    .containerBackground(.clear, for: .widget)
            default:
                VStack(spacing: 6) {
                    Group {
                        Text(item.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Gauge(value: Double(max(0, item.usedPct)), in: 0...100) { Text("Budget") } currentValueLabel: { Text("\(item.usedPct)%") }
                            .gaugeStyle(.accessoryCircularCapacity)
                    }
                    .dimmed(entry.stale)
                    if let stale = entry.stale { StaleNote(mark: stale) }
                }.padding().containerBackground(.fill.tertiary, for: .widget)
            }
        } else {
            Text("Pick a budget").font(.caption).foregroundStyle(.secondary)
                .containerBackground(.fill.tertiary, for: .widget)
        }
    }
}

struct BudgetWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "FinchBudget", intent: SelectBudgetIntent.self, provider: BudgetProvider()) { entry in
            BudgetWidgetView(entry: entry)
                .widgetURL(WidgetStaleMark.tapURL(URL(string: "finch://add"), stale: entry.stale))
        }
        .configurationDisplayName("finch budget")
        .description("A chosen budget's usage.")
        .supportedFamilies([.systemSmall, .accessoryCircular])
    }
}

@main
struct FinchWidgetBundle: WidgetBundle {
    var body: some Widget { FinchWidget(); AccountWidget(); BudgetWidget() }
}
