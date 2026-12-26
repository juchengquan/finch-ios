import Foundation
import UserNotifications
import FinchCore

/// User toggles for the categories (global, app-local — not ledger data, so
/// UserDefaults, not the chokepoint). All on by default.
public enum NotificationPrefs {
    private static let key = "finch.notifications.disabledKinds"
    private static let quietStartKey = "finch.notifications.quietStart"
    private static let quietEndKey = "finch.notifications.quietEnd"
    private static let deliveryHourKey = "finch.notifications.deliveryHour"

    /// The window in which nothing may interrupt. Reactive alerts raised inside it are
    /// HELD to its end, never dropped. Default 22:00–08:00.
    public static var quietHours: QuietHours {
        get {
            let d = UserDefaults.standard
            let start = d.object(forKey: quietStartKey) as? Int ?? QuietHours.default.startHour
            let end = d.object(forKey: quietEndKey) as? Int ?? QuietHours.default.endHour
            return QuietHours(startHour: start, endHour: end)
        }
        set {
            UserDefaults.standard.set(newValue.startHour, forKey: quietStartKey)
            UserDefaults.standard.set(newValue.endHour, forKey: quietEndKey)
        }
    }

    /// The hour of day a PRE-SCHEDULED alert fires on its date. Separate from the quiet
    /// window on purpose; where the two disagree the window wins.
    public static var deliveryHour: Int {
        get { UserDefaults.standard.object(forKey: deliveryHourKey) as? Int ?? 9 }
        set { UserDefaults.standard.set(newValue, forKey: deliveryHourKey) }
    }
    public static var enabled: Set<NotificationKind> {
        let disabled = Set((UserDefaults.standard.array(forKey: key) as? [String] ?? [])
            .compactMap(NotificationKind.init(rawValue:)))
        return Set(NotificationKind.allCases).subtracting(disabled)
    }
    public static func isOn(_ k: NotificationKind) -> Bool { enabled.contains(k) }
    public static func set(_ k: NotificationKind, on: Bool) {
        var disabled = Set((UserDefaults.standard.array(forKey: key) as? [String] ?? []))
        if on { disabled.remove(k.rawValue) } else { disabled.insert(k.rawValue) }
        UserDefaults.standard.set(Array(disabled), forKey: key)
    }
}

/// Durable "already shown" / "snoozed until" records. Device-local view state,
/// so UserDefaults — never the chokepoint, never exported (same rule as the
/// per-kind toggles above).
enum NotificationState {
    private static let firedKey = "finch.notifications.firedIds"
    private static let snoozeKey = "finch.notifications.snoozedUntil"
    private static let summaryKey = "finch.notifications.summarySentOn"
    private static let autoPostToldKey = "finch.notifications.autoPostRefusalsTold"
    private static let heldRefusalsKey = "finch.notifications.heldRefusals"

    /// A refusal raised while the permission prompt was still unanswered.
    struct HeldRefusal: Codable, Equatable {
        let id, title, body: String
        let tab: String?
    }

    /// The refusals waiting for that answer (#38). Saved, because nothing raises one
    /// again: an auto-post run does not go back over earlier days, nor the Watch over an
    /// add it has sent. So closing the app on the prompt must not lose them.
    static var heldRefusals: [HeldRefusal] {
        get {
            UserDefaults.standard.data(forKey: heldRefusalsKey)
                .flatMap { try? JSONDecoder().decode([HeldRefusal].self, from: $0) } ?? []
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: heldRefusalsKey) }
    }

    /// The auto-post refusals the last run reported, as `templateId:occurrence`
    /// (`NotificationPlanner.autoPostRefusalAlerts`).
    static var autoPostRefusalsTold: Set<String> {
        get { Set(UserDefaults.standard.array(forKey: autoPostToldKey) as? [String] ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: autoPostToldKey) }
    }

    static var fired: Set<String> {
        get { Set(UserDefaults.standard.array(forKey: firedKey) as? [String] ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: firedKey) }
    }

    /// The day the "more to review" summary was last sent: once a day at most.
    static var summarySentOn: String? {
        get { UserDefaults.standard.string(forKey: summaryKey) }
        set { UserDefaults.standard.set(newValue, forKey: summaryKey) }
    }

    /// id → deadline. Stored as epoch seconds so it survives relaunches.
    static var snoozedUntil: [String: Date] {
        get {
            let raw = UserDefaults.standard.dictionary(forKey: snoozeKey) as? [String: Double] ?? [:]
            return raw.mapValues { Date(timeIntervalSince1970: $0) }
        }
        set {
            UserDefaults.standard.set(newValue.mapValues(\.timeIntervalSince1970), forKey: snoozeKey)
        }
    }
}

/// Phase 6.2 — schedules the planned local notifications and routes their action
/// buttons / taps through `DeepLinkRouter`. Thin shell over `NotificationPlanner`
/// (the tested decision logic). All notifications are LOCAL (no push).
@MainActor
public final class NotificationService: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    public static let shared = NotificationService()
    private let center = UNUserNotificationCenter.current()
    private weak var store: FinchStore?
    private weak var router: DeepLinkRouter?
    /// The notification permission as it stands, and handing a request to iOS.
    /// Replaced in tests, which must not raise the prompt (#32).
    var permission: @MainActor () async -> UNAuthorizationStatus = {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
    var submit: @MainActor (UNNotificationRequest) async throws -> Void = {
        try await UNUserNotificationCenter.current().add($0)
    }
    /// True when the user denied notification permission — surfaced in Settings
    /// so the otherwise-silently-dropped alerts have an explanation + a fix.
    @Published public private(set) var authorizationDenied = false
    /// The ledgers not on screen: their plan, rebuilt only when its key moves
    /// (`LedgerNotificationPlans`).
    private var otherLedgerPlans: OtherLedgerPlans?

    /// Whether `configure` has wired the store and router, and the responses that
    /// arrived before it did.
    private var isConfigured = false
    private var configuredWaiters: [CheckedContinuation<Void, Never>] = []

    /// Become the notification centre's delegate. Called from the app delegate's
    /// `didFinishLaunching`: a tap or button that LAUNCHED the app is delivered right
    /// after it, and `configure` runs much later in the launch sequence — so the
    /// delegate was not there yet, and the tap opened the app on the wrong screen and
    /// "Snooze" or "Confirm now" did nothing. Responses that arrive early wait for
    /// `configure` (`awaitConfigured`).
    public func installDelegate() { center.delegate = self }

    private func awaitConfigured() async {
        if isConfigured { return }
        await withCheckedContinuation { configuredWaiters.append($0) }
    }

    public func configure(store: FinchStore, router: DeepLinkRouter) {
        self.store = store; self.router = router
        center.delegate = self
        isConfigured = true
        let waiters = configuredWaiters
        configuredWaiters = []
        for w in waiters { w.resume() }
        registerCategories()
        // Clear any badge left by an earlier build. Removing the code that SETS a
        // badge does not unset one already on the springboard icon — without this,
        // anyone who ran the badging build keeps a stale number forever, with
        // nothing in the app able to clear it.
        Task { try? await center.setBadgeCount(0) }
    }

    /// `-disableNotifications YES`, the UI tests' flag: nothing is scheduled and nothing
    /// is shown, whichever path asks. The launch sequence skipped only the prompt and its
    /// own planner, yet flagged launches still scheduled alerts a few seconds in, and every
    /// write re-planned too. The banners came down over the Add sheet's Cancel and Save,
    /// and a tapped Cancel opened the banner instead (#899). Read from the flag itself,
    /// not set during launch: `willPresent` is nonisolated, and a write can re-plan at
    /// any point.
    nonisolated static var isSilencedForUITests: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "disableNotifications")
        #else
        false
        #endif
    }

    #if DEBUG
    /// Withdraw what an earlier launch without the flag left behind: a plan made by the
    /// hosted unit tests' launch, or by a run by hand, fires into whichever UI test is
    /// on screen when its trigger comes up.
    func withdrawAllForUITests() {
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }
    #endif

    /// Every request goes through here, so the UI-test flag covers each path that
    /// schedules: the planner, a refusal, a snooze.
    private func add(_ request: UNNotificationRequest) async {
        guard !Self.isSilencedForUITests else { return }
        try? await submit(request)
    }

    public func requestPermissionIfNeeded() async {
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            // No .badge: the app has no notification centre, so a badge would point at
            // something with no destination — see refresh().
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
        authorizationDenied = await center.notificationSettings().authorizationStatus == .denied
    }

    /// Re-plan from current state and schedule anything not already pending or
    /// delivered (stable ids → no duplicate fires). Called on launch + writes.
    public func refresh() async {
        // One at a time. Every write starts one, and a refresh suspends at several
        // awaits: two interleaved read the same pending set and fired record, both
        // scheduled, and the later one wrote its stale `fired` over the other's.
        let previous = refreshTask
        let task = Task { [weak self] in
            await previous?.value
            await self?.performRefresh()
        }
        refreshTask = task
        await task.value
    }

    private var refreshTask: Task<Void, Never>?

    private func performRefresh() async {
        guard let store else { return }
        let status = await permission()
        authorizationDenied = (status == .denied)
        // Nothing while the prompt is still up: an alert planned now would be recorded as
        // shown without ever appearing, and the refresh after "Allow" would skip it
        // (#38). The launch sequence refreshes once the user has answered.
        if status == .notDetermined { return }
        let held = NotificationState.heldRefusals
        if !held.isEmpty { NotificationState.heldRefusals = [] }
        if status == .denied { return }   // nothing to schedule; the system drops them
        for r in held {
            await postRefusal(id: r.id, title: r.title, body: r.body, tab: r.tab.flatMap(AppTab.init(rawValue:)))
        }
        // today = data-anchored (budget windows); wallToday = the real calendar
        // day (is-it-due-now). See NotificationPlanner.plan.
        let planned = NotificationPlanner.plan(
            budgets: store.budgets, txns: store.txns, scheduled: store.scheduled,
            categories: store.categoryNodes, today: store.today, wallToday: store.wallToday,
            ledgerId: store.activeLedgerId,
            enabled: NotificationPrefs.enabled, money: { store.displayMoneyBase($0) },
            deliveryHour: NotificationPrefs.deliveryHour,
            // The forecast is in the account's own currency; `displayMoney` converts it
            // to the display currency exactly as the account screen's figures are, and
            // masks it in privacy mode like every other alert's amount.
            accounts: store.accounts, accountMoney: { store.displayMoney($0, from: $1) },
            fxConvert: { store.fxConvert($0, from: $1, to: $2, on: $3) },
            currency: store.baseCurrency)
            + (await plansForOtherLedgers(store))

        let pending = Set(await center.pendingNotificationRequests().map(\.identifier))
        let delivered = Set(await center.deliveredNotifications().map(\.request.identifier))
        let now = Date()
        let decision = NotificationPlanner.reconcile(
            planned: planned, pending: pending, delivered: delivered,
            fired: NotificationState.fired, snoozedUntil: NotificationState.snoozedUntil, now: now,
            templateIds: Set(store.scheduled.map(\.id)).union(otherLedgerPlans?.templateIds ?? []),
            wallToday: store.wallToday)

        if !decision.cancelPending.isEmpty { center.removePendingNotificationRequests(withIdentifiers: decision.cancelPending) }
        if !decision.cancelDelivered.isEmpty { center.removeDeliveredNotifications(withIdentifiers: decision.cancelDelivered) }
        NotificationState.fired = decision.fired
        NotificationState.snoozedUntil = decision.snoozedUntil
        let due = decision.schedule

        // Send at most a few at once. A statement import can make many alerts true in
        // one write -- anomaly scoring runs over the 50 most recent purchases -- and
        // without this they arrive seconds apart. The overflow is summarised, not
        // dropped, and the summary's id is stable per day so re-planning replaces it.
        let summaryId = "summary:\(store.wallToday)"
        let capped = NotificationPolicy.capImmediate(
            due, cap: Self.burstCap, summarySentToday: NotificationState.summarySentOn == store.wallToday) { more in
            PlannedNotification(
                id: summaryId, kind: .anomaly,
                title: String(localized: "More to review"),
                body: String(localized: "\(more) more need your attention."),
                tab: .activity, focusId: nil)
        }

        let quiet = NotificationPrefs.quietHours
        for p in capped {
            let trigger: UNNotificationTrigger
            if p.kind == .weeklyDigest {
                trigger = UNCalendarNotificationTrigger(dateMatching: Self.sundayMorning, repeats: true)
            } else if let at = p.deliverOn {
                // Known in advance: hand it to iOS, which delivers it with the app shut.
                // The quiet window WINS over the delivery hour when they disagree -- the
                // window is the promise about being disturbed, the hour is a preference
                // about when things land.
                let when = NotificationPolicy.deliveryTime(raisedAt: at, quiet: quiet)
                trigger = UNCalendarNotificationTrigger(
                    dateMatching: Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: when),
                    repeats: false)
            } else {
                // Reactive: now, unless now is a bad hour, in which case hold it.
                let when = NotificationPolicy.deliveryTime(raisedAt: now, quiet: quiet)
                trigger = when <= now
                    ? UNTimeIntervalNotificationTrigger(timeInterval: 3, repeats: false)
                    : UNCalendarNotificationTrigger(
                        dateMatching: Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: when),
                        repeats: false)
            }
            await add(UNNotificationRequest(identifier: p.id, content: Self.content(for: p), trigger: trigger))
            // The digest repeats on a calendar trigger — recording it as fired
            // would suppress every future week.
            if p.kind != .weeklyDigest { NotificationState.fired.insert(p.id) }
            if p.id == summaryId { NotificationState.summarySentOn = store.wallToday }
        }
    }

    /// Every other ledger's notifications. Without them the reconcile step below
    /// withdrew those ledgers' reminders and forgot their dismissals on a switch.
    /// Cached under a key of everything they depend on; a miss reads the ledgers
    /// off the main actor.
    private func plansForOtherLedgers(_ store: FinchStore) async -> [PlannedNotification] {
        guard let q = store.dbQueue else { return [] }
        let active = store.activeLedgerId
        let enabled = NotificationPrefs.enabled
        let hour = NotificationPrefs.deliveryHour
        let data = await Task.detached { FinchStore.otherLedgerDataSignature(q, active: active) }.value
        let key = [active, store.wallToday, String(store.privacyMode), String(hour),
                   enabled.map(\.rawValue).sorted().joined(separator: ","),
                   store.displayCurrencyByLedger.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ","),
                   data].joined(separator: "|")
        if let cached = otherLedgerPlans, cached.key == key { return cached.planned }
        let slices = await Task.detached { FinchStore.loadOtherLedgers(q, active: active) }.value
        let planned = store.planNotifications(for: slices, enabled: enabled, deliveryHour: hour)
        otherLedgerPlans = OtherLedgerPlans(key: key, planned: planned,
                                            templateIds: Set(slices.flatMap { $0.scheduled.map(\.id) }))
        return planned
    }

    /// Tell the user about a write the engine refused while nobody was looking — a
    /// wrist add the phone turned down, which would otherwise vanish. Shown now, or
    /// when quiet hours end. The id carries `unplannedPrefix`, so re-planning keeps it.
    ///
    /// `holdForQuietHours: false` is for a refusal answering a tap the user has just
    /// made ("Confirm now"): they are awake and waiting for the result, so holding it
    /// to 08:00 would only make it look as if nothing happened.
    ///
    /// `tab` is where a tap on it opens.
    ///
    /// Raised while the permission prompt is unanswered, it is kept until the first
    /// refresh after the answer (`NotificationState.heldRefusals`).
    public func notifyRefused(id: String, title: String, body: String, holdForQuietHours: Bool = true,
                              tab: AppTab? = nil) async {
        switch await permission() {
        case .denied: return
        case .notDetermined:
            if !NotificationState.heldRefusals.contains(where: { $0.id == id }) {
                NotificationState.heldRefusals.append(.init(id: id, title: title, body: body,
                                                            tab: tab?.rawValue))
            }
        default: await postRefusal(id: id, title: title, body: body, holdForQuietHours: holdForQuietHours, tab: tab)
        }
    }

    private func postRefusal(id: String, title: String, body: String, holdForQuietHours: Bool = true,
                             tab: AppTab?) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let tab { content.userInfo = ["tab": String(describing: tab)] }
        let now = Date()
        let when = holdForQuietHours
            ? NotificationPolicy.deliveryTime(raisedAt: now, quiet: NotificationPrefs.quietHours) : now
        let trigger: UNNotificationTrigger = when <= now
            ? UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
            : UNCalendarNotificationTrigger(
                dateMatching: Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: when),
                repeats: false)
        await add(UNNotificationRequest(
            identifier: NotificationPlanner.unplannedPrefix + id, content: content, trigger: trigger))
    }

    /// Tell the user about the occurrences an auto-post run could not add, once each
    /// (`NotificationPlanner.autoPostRefusalAlerts`). Every run reports here, an empty
    /// one too, so what is remembered stays this run's. Under the Scheduled toggle:
    /// these are about scheduled items, and someone who turned their reminders off
    /// asked not to hear about them. A tap opens Scheduled, where the item reads
    /// overdue and Post says why.
    func notifyAutoPostRefused(_ refused: [AutoPostRefusal]) async {
        let (alerts, told) = NotificationPlanner.autoPostRefusalAlerts(
            refused, alreadyTold: NotificationState.autoPostRefusalsTold, reason: { i18nMessage($0) })
        NotificationState.autoPostRefusalsTold = told
        guard NotificationPrefs.isOn(.scheduledDue) else { return }
        for a in alerts { await notifyRefused(id: a.id, title: a.title, body: a.body, tab: .scheduled) }
    }

    // NO app-icon badge, deliberately. One was added alongside these fixes to
    // justify the .badge authorization option, which was being requested and never
    // used — but the app has no notification centre and PlannedNotification never
    // reaches the UI, so the number pointed at nothing the user could open. Worse,
    // it counted LIVE conditions rather than unread items, so it could not be
    // cleared by looking: it sat until the budget dropped back under its threshold.
    // Every condition it counted is already surfaced with context on its own tab
    // (Budgets shows "N over" in the summary card). If a real notification centre
    // ever lands, a badge over THAT is worth revisiting.

    private static func content(for p: PlannedNotification) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = p.title
        content.body = p.body
        content.categoryIdentifier = p.kind.rawValue
        content.sound = .default
        var info: [String: String] = ["kind": p.kind.rawValue]
        if let tab = p.tab { info["tab"] = String(describing: tab) }
        if let fid = p.focusId { info["focusId"] = fid }
        if let occ = p.occurrence { info["occurrence"] = occ }
        content.userInfo = info
        return content
    }

    /// Sunday, at the user's Delivery time.
    ///
    /// The DAY stays fixed — a weekly digest has to land on a boundary, and letting the
    /// day move would mean recomputing which week it covers. Only the HOUR follows the
    /// preference, so the digest arrives alongside everything else the user asked for
    /// rather than at a 09:00 nobody chose.
    ///
    /// Quiet hours still win: a Delivery time inside the window is pushed to the
    /// window's end, exactly as a pre-scheduled alert is.
    private static var sundayMorning: DateComponents {
        var c = DateComponents()
        c.weekday = 1
        c.hour = digestHour
        c.minute = 0
        return c
    }

    /// The Delivery time, moved out of quiet hours if it sits inside them.
    static var digestHour: Int {
        NotificationPolicy.allowedHour(NotificationPrefs.deliveryHour, quiet: NotificationPrefs.quietHours)
    }

    /// Action titles use String(localized:) — UNNotificationAction takes a plain
    /// String, so these buttons showed English in every language. Registered once
    /// at configure(); a language change needs the relaunch the app already asks for.
    private func registerCategories() {
        let scheduled = UNNotificationCategory(identifier: NotificationKind.scheduledDue.rawValue, actions: [
            UNNotificationAction(identifier: "confirmNow", title: String(localized: "Confirm now"), options: [.foreground]),
            UNNotificationAction(identifier: "snooze1h", title: String(localized: "Snooze 1 hour"), options: []),
        ], intentIdentifiers: [], options: [])
        let budget = UNNotificationCategory(identifier: NotificationKind.budgetWarning.rawValue, actions: [
            UNNotificationAction(identifier: "viewBudgets", title: String(localized: "View budgets"), options: [.foreground]),
        ], intentIdentifiers: [], options: [])
        let anomaly = UNNotificationCategory(identifier: NotificationKind.anomaly.rawValue, actions: [
            UNNotificationAction(identifier: "viewTransaction", title: String(localized: "View transaction"), options: [.foreground]),
        ], intentIdentifiers: [], options: [])
        let digest = UNNotificationCategory(identifier: NotificationKind.weeklyDigest.rawValue, actions: [],
                                            intentIdentifiers: [], options: [])
        // No action button: the tap itself opens the account (see didReceive), and a
        // "View account" button would only repeat it.
        let lowBalance = UNNotificationCategory(identifier: NotificationKind.lowBalance.rawValue, actions: [],
                                                intentIdentifiers: [], options: [])
        center.setNotificationCategories([scheduled, budget, lowBalance, anomaly, digest])
    }

    // MARK: UNUserNotificationCenterDelegate

    /// Under the UI-test flag, nothing: one already on its way when the app launched
    /// (before `withdrawAllForUITests` ran) would otherwise still come down in front.
    nonisolated public func userNotificationCenter(_ center: UNUserNotificationCenter,
                                                   willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        Self.isSilencedForUITests ? [] : [.banner, .list, .sound]
    }

    nonisolated public func userNotificationCenter(_ center: UNUserNotificationCenter,
                                                   didReceive response: UNNotificationResponse) async {
        let request = response.notification.request
        let info = request.content.userInfo
        let action = response.actionIdentifier
        let focusId = info["focusId"] as? String
        let tabName = info["tab"] as? String   // extract before the @Sendable hop (info isn't Sendable)
        let kindName = info["kind"] as? String
        let occurrence = info["occurrence"] as? String   // nil on a reminder from before they named one
        let notifId = request.identifier
        let title = request.content.title
        let body = request.content.body
        await awaitConfigured()   // a response that launched the app arrives before the store is wired

        if action == "snooze1h" {
            // A real hour, not a dismissal. The old handler just fell through with
            // "re-plan will re-surface if still due", so the next write fired it
            // again within seconds — the button's label was a promise the code
            // didn't keep. Re-arm the same alert on a 1h trigger and record the
            // deadline so re-planning leaves it alone until then.
            await snooze(id: notifId, title: title, body: body, kind: kindName,
                         tab: tabName, focusId: focusId, occurrence: occurrence)
            return
        }

        let refusal: (title: String, body: String)? = await MainActor.run {
            switch action {
            case "confirmNow":
                router?.open(.scheduled)
                guard let id = focusId, let store else { return nil }
                return Self.confirmNowRefusal(templateId: id, occurrence: occurrence, title: title, store: store)
            case "viewBudgets": router?.open(.budgets)
            case "viewTransaction":
                if let id = focusId { router?.route(to: "tx:\(id)") } else { router?.open(.activity) }
            default:                  // tap (UNNotificationDefaultActionIdentifier)
                // A low-balance alert is about ONE account: open it, where the forecast
                // is, rather than leaving the user to find it in the list.
                if kindName == NotificationKind.lowBalance.rawValue, let id = focusId {
                    router?.route(to: "account:\(id)")
                } else if let tabName, let t = Self.tab(from: tabName) { router?.open(t) }
            }
            return nil
        }
        if let refusal {
            await notifyRefused(id: "confirm:\(notifId)", title: refusal.title, body: refusal.body,
                                holdForQuietHours: false)
        }
    }

    /// "Confirm now", and what to tell the user when it is refused: nil when it
    /// booked, else the alert's title and body. Said, not swallowed: the button opens
    /// Scheduled, and with the item still due there and no message the tap looked
    /// like it did nothing. Most often a missing exchange rate, which the user has to
    /// fix. `title` is the reminder's, for a template no longer there.
    static func confirmNowRefusal(templateId id: String, occurrence: String?, title: String,
                                  store: FinchStore) -> (title: String, body: String)? {
        do {
            try confirmNow(templateId: id, occurrence: occurrence, store: store)
            return nil
        } catch {
            let name = store.scheduled.first { $0.id == id }?.name ?? title
            return (name, String(localized: "Couldn't add it: \(i18nMessage(error))"))
        }
    }

    /// The "Confirm now" button on a scheduled reminder: book exactly the occurrence
    /// the reminder named, or throw why not, for the caller to tell the user.
    ///
    /// The NAMED one, not whatever `resumeOccurrence` says now. By the time the button
    /// is tapped that occurrence may have been skipped, paid from the app, or moved by
    /// an edit — and resolving afresh then fell forward to the next one, posting a
    /// confirmed expense dated weeks ahead. Each of those is now refused instead, and
    /// so is any occurrence after today: there is no sheet here to confirm a date, the
    /// rule `ScheduledPoster.postNow` applies to its silent path.
    ///
    /// When the occurrence already has a row, this acts on THAT row instead of
    /// posting a second one: a pending row (an `auto_post = 0` template, or an older
    /// build) is confirmed, and a row already booked confirmed is refused as posted.
    /// The planner does not remind about auto-post templates, but an alert delivered
    /// before the switch was turned on can still be tapped.
    ///
    /// `occurrence` is nil only on a reminder delivered by an earlier build. That one
    /// resolves as before — the oldest waiting row, else the occurrence Post would
    /// open — and is held to the same rules.
    static func confirmNow(templateId id: String, occurrence named: String?, store: FinchStore) throws {
        let today = store.wallToday
        guard let t = store.scheduled.first(where: { $0.id == id }) else {
            throw I18nError("error.notFound.template", [:], "Template not found")
        }
        let posted = Selectors.scheduledPostedMap(store.txns)
        func waiting(_ matches: (String) -> Bool) -> Tx? {
            store.txns
                .filter { $0.sourceTemplateId == id && ($0.pending ?? false) && matches($0.occurrenceDate ?? $0.date) }
                .min { ($0.occurrenceDate ?? $0.date) < ($1.occurrenceDate ?? $1.date) }
        }

        let occ: String
        if let named {
            occ = named
        } else {
            if let row = waiting({ $0 <= today }) {
                try store.apply(.confirmTransaction, Args(["id": .string(row.id)]))
                return
            }
            guard let resumed = Selectors.resumeOccurrence(template: t, posted: posted, today: today) else {
                throw I18nError("error.scheduled.nothingToPost", ["name": t.name],
                                "Nothing left to post for \"\(t.name)\".")
            }
            occ = resumed
        }
        if occ > today {
            throw I18nError("error.scheduled.notDueYet", ["name": t.name, "date": occ],
                            "\"\(t.name)\" for \(occ) isn't due yet")
        }
        switch posted["\(id)|\(occ)"] {
        case true?:
            if let row = waiting({ $0 == occ }) {
                try store.apply(.confirmTransaction, Args(["id": .string(row.id)]))
            }
            return
        case false?:
            throw I18nError("error.scheduled.alreadyPosted", ["name": t.name, "date": occ],
                            "\"\(t.name)\" was already posted for \(occ)")
        case nil:
            break
        }
        // Moved by an edit, or past the end date: not an occurrence any more.
        guard Selectors.isOccurrence(t, occ) else {
            throw I18nError("error.scheduled.notAnOccurrence", ["name": t.name, "date": occ],
                            "\(occ) is not an occurrence of \"\(t.name)\"")
        }
        if Selectors.activeSkips(template: t, posted: posted).contains(occ) {
            throw I18nError("error.scheduled.occurrenceSkipped", ["name": t.name, "date": occ],
                            "\"\(t.name)\" for \(occ) was skipped")
        }
        try store.apply(.postScheduled, Args(["templateId": .string(id), "date": .string(occ)]))
    }

    /// Re-arm a notification an hour out and mark it snoozed until then.
    private func snooze(id: String, title: String, body: String,
                        kind: String?, tab: String?, focusId: String?, occurrence: String?) async {
        NotificationState.snoozedUntil[id] = Date().addingTimeInterval(Self.snoozeInterval)
        // Clear the once-only record: this alert is deliberately meant to return.
        NotificationState.fired.remove(id)

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let kind { content.categoryIdentifier = kind }
        content.sound = .default
        var info: [String: String] = [:]
        if let kind { info["kind"] = kind }
        if let tab { info["tab"] = tab }
        if let focusId { info["focusId"] = focusId }
        if let occurrence { info["occurrence"] = occurrence }   // so the snoozed one's Confirm still names it
        content.userInfo = info

        await add(UNNotificationRequest(
            identifier: id, content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: Self.snoozeInterval, repeats: false)))
    }

    /// How many alerts may arrive from one refresh before the rest collapse into a
    /// summary. A judgement, not a measurement -- change it here if it reads wrong.
    static let burstCap = 3
    static let snoozeInterval: TimeInterval = 3600

    private static func tab(from raw: String) -> AppTab? {
        switch raw {
        case "accounts": return .accounts; case "activity": return .activity
        case "budgets": return .budgets; case "insights": return .insights
        case "scheduled": return .scheduled; case "settings": return .settings
        default: return nil
        }
    }
}
