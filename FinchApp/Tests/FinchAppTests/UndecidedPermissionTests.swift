import UserNotifications
import XCTest
import FinchCore
@testable import FinchApp

/// An alert planned before the user answers "Allow notifications?" must wait for the
/// answer (#38). It used to be recorded as shown at once, so it never came.
@MainActor
final class UndecidedPermissionTests: XCTestCase {
    private var service: NotificationService!
    private var status = UNAuthorizationStatus.notDetermined
    private var submitted: [String] = []
    private var saved: [String: Any] = [:]
    private var livePermission: (@MainActor () async -> UNAuthorizationStatus)?

    override func setUp() async throws {
        try await MidnightGuard.waitIfClose()
        // The host app's own service shares the saved records: keep it out, and let a
        // round it has already started finish.
        livePermission = NotificationService.shared.permission
        NotificationService.shared.permission = { .notDetermined }
        await NotificationService.shared.refresh()

        let defaults = UserDefaults.standard
        saved = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("finch.notifications.") }
        for key in saved.keys { defaults.removeObject(forKey: key) }

        status = .notDetermined
        submitted = []
        service = NotificationService()
        service.permission = { [unowned self] in self.status }
        service.submit = { [unowned self] in self.submitted.append($0.identifier) }
    }

    override func tearDown() async throws {
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("finch.notifications.") {
            defaults.removeObject(forKey: key)
        }
        for (key, value) in saved { defaults.set(value, forKey: key) }
        NotificationService.shared.installDelegate()   // `configure` below took it
        if let livePermission { NotificationService.shared.permission = livePermission }
        service = nil
    }

    /// Five budgets over their limit: more than the burst cap, so the summary is due too.
    private func storeOverBudget() async throws -> FinchStore {
        let packURL = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "sample", withExtension: "finch", subdirectory: "Fixtures/roundtrip"))
        let store = FinchStore()
        try await store.loadPack(from: try Data(contentsOf: packURL), confirmOverwrite: true)
        let category = "cat-\(UUID().uuidString.prefix(6))"
        try store.apply(.createCategory, Args([
            "id": .string(category), "ledgerId": .string(store.activeLedgerId),
            "name": .string("Over"), "type": .string("expense")]))
        let account = try XCTUnwrap(store.accounts.first { $0.currency == store.baseCurrency })
        for i in 1...5 {
            try store.apply(.createBudget, Args([
                "ledgerId": .string(store.activeLedgerId), "name": .string("Over \(i)"),
                "type": .string("expense"), "amount": .double(10), "frequency": .string("monthly"),
                "startDate": .string("\(store.wallToday.prefix(7))-01"),
                "categoryIds": .array([.string(category)])]))
        }
        try store.apply(.addTransaction, Args([
            "ledgerId": .string(store.activeLedgerId), "accountId": .string(account.id),
            "categoryId": .string(category), "amount": .double(-500), "merchant": .string("Over"),
            "date": .string(store.wallToday), "skipRules": .bool(true)]))
        return store
    }

    func test_alertsWaitForTheAnswer_thenCome() async throws {
        let store = try await storeOverBudget()
        let router = DeepLinkRouter()
        service.configure(store: store, router: router)
        for kind in NotificationKind.allCases where kind != .budgetWarning { NotificationPrefs.set(kind, on: false) }

        await service.refresh()
        XCTAssertEqual(submitted, [], "nothing is handed over while the prompt is up")
        XCTAssertEqual(NotificationState.fired, [], "nor recorded as shown")
        XCTAssertNil(NotificationState.summarySentOn)
        XCTAssertFalse(service.authorizationDenied)

        status = .authorized
        await service.refresh()
        XCTAssertEqual(submitted.count, NotificationService.burstCap + 1, "three alerts and the summary")
        XCTAssertEqual(submitted.last, "summary:\(store.wallToday)")
        XCTAssertEqual(NotificationState.fired, Set(submitted))
        XCTAssertEqual(NotificationState.summarySentOn, store.wallToday)
    }

    func test_deniedSchedulesAndRecordsNothing() async throws {
        let store = try await storeOverBudget()
        let router = DeepLinkRouter()
        service.configure(store: store, router: router)
        status = .denied
        await service.refresh()
        XCTAssertEqual(submitted, [])
        XCTAssertEqual(NotificationState.fired, [])
        XCTAssertTrue(service.authorizationDenied)
    }

    /// "Couldn't add it automatically" is raised once: the next run covers only later days
    /// and reports nothing. So it has to be kept for the answer, not raised again.
    func test_aRefusedAutoPostIsKeptForTheAnswer() async {
        let store = FinchStore()
        let router = DeepLinkRouter()
        service.configure(store: store, router: router)
        let refusal = AutoPostRefusal(templateId: "gym", name: "Gym", occurrence: "2026-12-01",
                                      error: I18nError("error.fx.noRate", [:], "No rate"))
        await service.notifyAutoPostRefused([refusal])
        await service.notifyAutoPostRefused([])
        await service.refresh()
        XCTAssertEqual(submitted, [])
        XCTAssertEqual(NotificationState.heldRefusals.map(\.tab), ["scheduled"])

        status = .authorized
        await service.refresh()
        await service.refresh()
        XCTAssertEqual(submitted, ["refused:autoPost:gym:2026-12-01"], "sent once")
        XCTAssertEqual(NotificationState.heldRefusals, [])
    }

    /// Any other refusal too (a Watch add), once per id; and "Don't Allow" drops it.
    func test_aRefusalRaisedTwiceIsKeptOnce_andDeniedDropsIt() async {
        let store = FinchStore()
        let router = DeepLinkRouter()
        service.configure(store: store, router: router)
        for _ in 0..<2 { await service.notifyRefused(id: "watch-1", title: "Coffee", body: "Couldn't add it") }
        XCTAssertEqual(NotificationState.heldRefusals.map(\.id), ["watch-1"])

        status = .denied
        await service.refresh()
        status = .authorized
        await service.refresh()
        XCTAssertEqual(submitted, [])
        XCTAssertEqual(NotificationState.heldRefusals, [])
    }
}
