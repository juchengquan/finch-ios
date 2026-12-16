#if os(iOS)
import UIKit
import SwiftUI
import Combine
import FinchCore

/// The compact shell's UIKit replacement: a real `UITabBarController` with a
/// `UINavigationController` per tab, each hosting the existing SwiftUI tab root.
///
/// The five slots and their order match `TabBarShell` exactly — Accounts,
/// Budgets, Scheduled, Insights, Settings. Activity is not a slot (it lives
/// inside Accounts) and Ledger is a corner control, as before.
///
/// Two-way binding with `DeepLinkRouter` so App Intents, notifications, Spotlight
/// and the command palette keep driving navigation from outside the view tree.
final class RootTabBarController: UITabBarController {

    private let store = FinchStore.shared
    private let router = DeepLinkRouter.shared
    private var cancellables = Set<AnyCancellable>()

    /// Bar order. `AppTab` has seven cases; only these five are slots.
    private let slots: [AppTab] = [.accounts, .budgets, .scheduled, .insights, .settings]

    /// Tabs whose converted UIKit screens are live — **on by default** now. Anything
    /// not listed there stays a hosted SwiftUI root, as does everything under
    /// `-uikitActivity NO`. See `UIKitScreens` for the switch and why it survives.
    private static var uikitNavTabs: Set<AppTab> { UIKitScreens.navTabs }

    override func viewDidLoad() {
        super.viewDidLoad()
        delegate = self
        viewControllers = slots.map { tab in
            // NO UINavigationController wrapper. Each SwiftUI tab root supplies its
            // OWN NavigationStack, so wrapping it double-stacks the bars — two
            // titles, two toolbars. Phase 1 changes the ROOT only and must stay
            // behaviour-identical; a UINavigationController arrives per tab in
            // Phase 2, when that tab's screens are converted and the SwiftUI stack
            // is removed with them.
            // Phase 2: a tab whose screens are being converted gets a real
            // UINavigationController, and its SwiftUI root renders WITHOUT its own
            // NavigationStack (ownsNavigationStack: false) so the bars do not
            // double. Unconverted tabs stay as bare hosted roots.
            // Budgets is native at BOTH widths: the same `BudgetsListVC` is the compact
            // tab root here and the iPad supplementary column in `SplitShellVC`, which
            // is what stops the two from drifting. `TabChromeVC` gives it the FAB and
            // the focused-tx sheet that a hosted root gets for free from `TabChrome`.
            let vc: UIViewController
            if tab == .accounts, Self.uikitNavTabs.contains(tab) {
                let nav = UINavigationController(rootViewController: AccountsListVC())
                nav.navigationBar.prefersLargeTitles = true
                vc = TabChromeVC(content: nav, tab: tab, store: store, router: router)
            } else if tab == .budgets, Self.uikitNavTabs.contains(tab) {
                let nav = UINavigationController(rootViewController: BudgetsListVC())
                nav.navigationBar.prefersLargeTitles = true
                vc = TabChromeVC(content: nav, tab: tab, store: store, router: router)
            } else if tab == .scheduled, Self.uikitNavTabs.contains(tab) {
                let nav = UINavigationController(rootViewController: ScheduledListVC())
                nav.navigationBar.prefersLargeTitles = true
                vc = TabChromeVC(content: nav, tab: tab, store: store, router: router)
            } else if tab == .settings, Self.uikitNavTabs.contains(tab) {
                // Phase 4: the Settings ROOT is native too now, so this tab no longer
                // hosts SwiftUI at all — the menu and everything it pushes are UIKit.
                //
                // No `TabChromeVC`: Settings never has a FAB (asserted by
                // `TabChromeUITests.testSettingsHasNoFAB`), so it needs no chrome
                // container — the same reason the hosted root skipped one.
                let nav = UINavigationController(rootViewController: SettingsListVC())
                nav.navigationBar.prefersLargeTitles = true
                vc = nav
            } else if Self.uikitNavTabs.contains(tab) {
                // Same treatment Budgets gets: the chrome is hosted OVER the whole
                // navigation controller, so the FAB floats above pushed screens instead
                // of being covered by them (§2c).
                let nav = navigationTab(tab)
                vc = TabChromeVC(content: nav, tab: tab, store: store, router: router)
            } else {
                vc = hostedRoot(tab)
            }
            vc.tabBarItem = UITabBarItem(title: tab.title,
                                         image: UIImage(systemName: tab.icon),
                                         tag: slots.firstIndex(of: tab) ?? 0)
            return vc
        }
        bindRouter()
    }

    /// Each tab root is still SwiftUI. The environment objects and the app-wide
    /// section spacing that `AdaptiveShell` applied must be re-attached here —
    /// hosting controllers do not inherit them. (Text size is NOT re-attached: it is
    /// a window-level trait override in `MainSceneDelegate`, which every host
    /// inherits — see `applyTextSizePreference`.)
    private func hostedRoot(_ tab: AppTab) -> UIViewController {
        let host = UIHostingController(rootView:
            TabRootHost(tab: tab)
                .finchSectionSpacing()
                .environmentObject(store)
                .environmentObject(router)
                .environmentObject(BiometricGate.shared)
        )
        // No `host.title`: the hosted SwiftUI root sets its own navigationTitle.
        return host
    }

    /// A tab backed by a real `UINavigationController`, with the SwiftUI root
    /// rendered stack-less and the native-route seam installed so its drills push
    /// converted view controllers.
    private func navigationTab(_ tab: AppTab) -> UINavigationController {
        let nav = UINavigationController()
        let root = UIHostingController(rootView:
            StacklessTabRoot(tab: tab)
                .finchSectionSpacing()
                .environmentObject(store)
                .environmentObject(router)
                .environmentObject(BiometricGate.shared)
                .environment(\.nativeRoute, { [weak nav] route in
                    guard let nav else { return false }
                    switch route {
                    case .activity:
                        nav.pushViewController(ActivityFeedVC(), animated: true)
                        return true
                    case .account(let id):
                        nav.pushViewController(AccountDetailVC(accountId: id), animated: true)
                        return true
                    case .budget(let id):
                        nav.pushViewController(BudgetDetailVC(budgetId: id), animated: true)
                        return true
                    case .categories:
                        nav.pushViewController(CategoriesVC(), animated: true)
                        return true
                    case .tags:
                        nav.pushViewController(TagsVC(), animated: true)
                        return true
                    case .merchants:
                        nav.pushViewController(MerchantsVC(), animated: true)
                        return true
                    case .currencies:
                        nav.pushViewController(CurrenciesVC(), animated: true)
                        return true
                    case .powerTools:
                        nav.pushViewController(PowerToolsVC(), animated: true)
                        return true
                    case .appearance:
                        nav.pushViewController(AppearanceSettingsVC(), animated: true)
                        return true
                    case .notifications:
                        nav.pushViewController(NotificationsSettingsVC(), animated: true)
                        return true
                    case .security:
                        nav.pushViewController(SecuritySettingsVC(), animated: true)
                        return true
                    case .backupsSync:
                        nav.pushViewController(BackupSyncSettingsVC(), animated: true)
                        return true
                    case .about:
                        nav.pushViewController(AboutSettingsVC(), animated: true)
                        return true
                    default:
                        // Not converted yet — the screen keeps its own cover.
                        return false
                    }
                })
        )
        nav.setViewControllers([root], animated: false)
        nav.navigationBar.prefersLargeTitles = true
        return nav
    }

    // MARK: Router bridge

    /// The ledger cover, natively. Tracked so the router's `showLedger = false` can
    /// dismiss it — the flag is set from several places (the corner button, a `.ledger`
    /// deep link, the tab intercept), and a presentation nobody holds a reference to
    /// cannot be closed by any of them.
    private weak var ledgerNav: UIViewController?
    /// The ledger when it is PUSHED onto a tab's stack rather than presented.
    private weak var pushedLedger: LedgersVC?

    /// The selected tab's navigation controller, when it has one. `TabChromeVC` holds
    /// its content as a child, so a wrapped tab is reached through `children`.
    private var selectedTabNav: UINavigationController? {
        if let nav = selectedViewController as? UINavigationController { return nav }
        return selectedViewController?.children.first as? UINavigationController
    }

    /// PUSH the ledger when the tab has a stack; fall back to the modal when it does not.
    ///
    /// **Why push is the right answer.** `RightSlideModal` imitates a push, and next to
    /// the real thing the imitation reads wrong — the drills on this tab are actual
    /// `UINavigationController` pushes, with Apple's curve, the leading-edge shadow, the
    /// dimming and the interactive swipe-back. Matching all of that by hand is a losing
    /// game; being the same component is free. This is the endgame `RightSlideModal`'s
    /// own comment describes, now reachable because four of the five tabs are native.
    ///
    /// **Why it is safe to push again.** Both slide-modals exist to dodge the iOS 26
    /// resume shadow, which needs a HOSTED SwiftUI scroll view at navigation depth
    /// (reproducer B). `LedgersVC` and `LedgerDetailVC` are native collection views
    /// since #648, and converting the screen is exactly what #643 measured as the fix.
    ///
    /// The modal stays for Insights, which is still a hosted root with no stack to push
    /// onto, and for the whole app while the flag is off.
    /// Open a `category:` / `counterparty:` deep link on the selected tab's stack.
    ///
    /// Only these two kinds: `tx:` is the edit sheet (`focusedTx`), and `account:` /
    /// `budget:` are owned by their own lists, which know whether to push or to select
    /// a column. Nothing owned these two, which is the defect.
    private func consumeFocusedRecord() {
        guard let id = router.focusedId, let nav = selectedTabNav else { return }
        let source: TxListDetailVC.Source
        if let c = store.categories.first(where: { $0.id == id }) {
            source = .category(c)
        } else if let m = store.merchants.first(where: { $0.id == id }) {
            source = .merchant(m)
        } else {
            return   // another kind's id, or the projection has not landed yet
        }
        router.focusedId = nil
        // Guard against stacking a second copy if the same link is delivered twice.
        guard !(nav.topViewController is TxListDetailVC) else { return }
        nav.pushViewController(TxListDetailVC(source), animated: true)
    }

    private func presentLedgers() {
        guard ledgerNav == nil, pushedLedger == nil else { return }   // single slot, as the cover had
        let vc = LedgersVC()

        if let nav = selectedTabNav {
            // No custom chevron: a push supplies its own back item, labelled with the
            // previous screen's title, plus the interactive swipe-back.
            vc.onPoppedFromStack = { [weak self] in
                self?.pushedLedger = nil
                self?.router.showLedger = false
            }
            pushedLedger = vc
            nav.pushViewController(vc, animated: true)
            return
        }

        vc.navigationItem.leftBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "chevron.left"),
            primaryAction: UIAction { [weak self] _ in self?.router.showLedger = false })
        vc.navigationItem.leftBarButtonItem?.accessibilityLabel = String(localized: "Back")
        RightSlideModal.present(vc, from: self)
        ledgerNav = vc.navigationController
    }

    private func dismissLedgers() {
        if let vc = pushedLedger {
            pushedLedger = nil
            // Pop to the ledger's parent — `popToViewController` rather than
            // `popViewController` so a ledger DETAIL open at the time goes too.
            if let nav = vc.navigationController,
               let below = nav.viewControllers.firstIndex(of: vc).map({ $0 - 1 }),
               below >= 0 {
                nav.popToViewController(nav.viewControllers[below], animated: true)
            } else {
                vc.navigationController?.popViewController(animated: true)
            }
            return
        }
        guard let nav = ledgerNav else { return }
        ledgerNav = nil
        nav.dismiss(animated: true)
    }

    private func bindRouter() {
        // Router -> bar. A `.ledger` target is not a slot: it is the corner
        // presentation, so the bar settles on a real tab instead (same rule as
        // CompactTabRouting).
        router.$selectedTab
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tab in
                guard let self else { return }
                if tab == .ledger { self.router.showLedger = true; return }
                if let i = self.slots.firstIndex(of: tab), i != self.selectedIndex {
                    self.selectedIndex = i
                }
            }
            .store(in: &cancellables)

        // `category:` and `counterparty:` had NO consumer anywhere — measured, both
        // dead-ended silently. Spotlight indexes and offers both, and the ids were
        // being checked against collections they can never appear in: `category:`
        // routes to the Budgets tab, whose guard tests `store.budgets`, and
        // `counterparty:` routes to Activity, whose guard tests `store.txns`. A
        // category id is not a budget id and a merchant id is not a posting id, so
        // every one of those taps switched a tab and stopped.
        //
        // They open the SAME screen a tap does — `TxListDetailVC`, the record's
        // transactions — so a Spotlight result and an in-app drill land in the same
        // place. Driven off the store as well as the id for the reason in
        // `AccountsListVC`: the link can arrive before the projection.
        router.$focusedId
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.consumeFocusedRecord() }
            .store(in: &cancellables)
        store.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.consumeFocusedRecord() }
            .store(in: &cancellables)

        // The ledger flow. It used to be a hosted SwiftUI cover applied in TabChrome —
        // the last hosted scroll view left in this shell. Both of its screens are now
        // UIKit (LedgersVC / LedgerDetailVC), so it presents natively and its pushes
        // are real pushes.
        router.$showLedger
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] show in
                guard let self else { return }
                if show { self.presentLedgers() } else { self.dismissLedgers() }
            }
            .store(in: &cancellables)

        // Global sheets, presented from the shell exactly as the SwiftUI root did.
        router.$showAddTransaction
            .receive(on: DispatchQueue.main)
            .sink { [weak self] show in
                guard let self else { return }
                if show { self.presentAddTransaction() }
            }
            .store(in: &cancellables)

        router.$showCommandPalette
            .receive(on: DispatchQueue.main)
            .sink { [weak self] show in
                guard let self else { return }
                if show { self.presentCommandPalette() }
            }
            .store(in: &cancellables)

        // A non-recoverable load/migration failure — the SwiftUI `.alert`.
        store.$dataError
            .receive(on: DispatchQueue.main)
            .sink { [weak self] message in
                guard let self, let message, !message.isEmpty else { return }
                let alert = UIAlertController(title: RestoreWording.dataErrorTitle(self.store, message: message),
                                              message: message, preferredStyle: .alert)
                // Held after an older finch changed the ledger (Q12 c): the way on is right
                // here. Restore and Export a copy are in Settings › Backups, as for a refusal.
                if self.store.liveFileHold != nil {
                    alert.addAction(UIAlertAction(title: RestoreWording.upgradeAnyway, style: .default) { _ in
                        self.store.dataError = nil
                        Task { @MainActor in
                            do { try await self.store.upgradeAnyway() }
                            catch { self.store.dataError = error.localizedDescription }
                        }
                    })
                }
                alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .cancel) { _ in
                    self.store.dataError = nil
                })
                self.topMost().present(alert, animated: true)
            }
            .store(in: &cancellables)

        // Once, after finch recovered a ledger an older version had opened (Q12 a, b).
        store.$ledgerNotice
            .receive(on: DispatchQueue.main)
            .sink { [weak self] message in
                guard let self, let message, !message.isEmpty else { return }
                let alert = UIAlertController(title: RestoreWording.olderVersionCheckedTitle,
                                              message: message, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .cancel) { _ in
                    self.store.ledgerNotice = nil
                })
                self.topMost().present(alert, animated: true)
            }
            .store(in: &cancellables)
    }

    private func presentAddTransaction() {
        let sheet = UIHostingController(rootView:
            AddTransactionSheet(defaultAccountId: router.pendingAddAccountId,
                                defaultCategoryId: router.pendingAddCategoryId)
                .environmentObject(store)
                .environmentObject(router)
        )
        present(sheet, animated: true)
        // Mirrors the SwiftUI sheet's onDismiss, which cleared the pre-fill.
        sheet.presentationController?.delegate = self
    }

    private func presentCommandPalette() {
        let sheet = UIHostingController(rootView: CommandPalette().environmentObject(router))
        present(sheet, animated: true)
    }

    private func topMost() -> UIViewController {
        var vc: UIViewController = self
        while let p = vc.presentedViewController { vc = p }
        return vc
    }
}

/// iOS 26 cross-dissolves tab content for ~130ms, which reads as a flashing block
/// when the outgoing list is scrolled (see ios26-liquid-glass-artifacts.md, issue 1).
/// The SwiftUI shell had to reach the backing UITabBarController through a
/// forwarding delegate proxy (`DisableTabContentTransition`) to suppress it. We own
/// the controller now, so it is just a delegate method — the proxy can be deleted
/// with the SwiftUI shell.
private final class InstantTabTransition: NSObject, UIViewControllerAnimatedTransitioning {
    func transitionDuration(using ctx: UIViewControllerContextTransitioning?) -> TimeInterval { 0 }
    func animateTransition(using ctx: UIViewControllerContextTransitioning) {
        if let to = ctx.view(forKey: .to) { ctx.containerView.addSubview(to) }
        ctx.completeTransition(!ctx.transitionWasCancelled)
    }
}

extension RootTabBarController {
    func tabBarController(_ tabBarController: UITabBarController,
                          animationControllerForTransitionFrom fromVC: UIViewController,
                          to toVC: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        InstantTabTransition()
    }
}

extension RootTabBarController: UITabBarControllerDelegate {
    /// Bar -> router, so external navigation and the bar never disagree.
    func tabBarController(_ tabBarController: UITabBarController, didSelect viewController: UIViewController) {
        router.showLedger = false
        let tab = slots[selectedIndex]
        if router.selectedTab != tab { router.selectedTab = tab }
    }
}

extension RootTabBarController: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        router.showAddTransaction = false
        router.showCommandPalette = false
        router.pendingAddAccountId = nil
        router.pendingAddCategoryId = nil
    }
}
#endif


/// What `TabBarShell` wrapped around each tab, reproduced so Phase 1 is
/// behaviour-identical: the floating add-`+` on the four content tabs (not
/// Settings), the Ledger cover presented once, and the focused-transaction sheet
/// that tx deep links / notifications / Spotlight open.
/// A tab's SwiftUI root rendered WITHOUT its own `NavigationStack`, for the tabs a
/// `UINavigationController` now owns. Only converted tabs reach here; the rest go
/// through `TabRootHost`, which keeps its stack.
private struct StacklessTabRoot: View {
    let tab: AppTab
    var body: some View {
        stackless.modifier(TabChrome(tab: tab, appliesFAB: false))
    }

    @ViewBuilder private var stackless: some View {
        switch tab {
        case .accounts: AccountsTab(ownsNavigationStack: false)
        case .budgets: BudgetsTab(ownsNavigationStack: false)
        case .settings: SettingsTab(ownsNavigationStack: false)
        default: TabRootHost(tab: tab)
        }
    }
}

private struct TabRootHost: View {
    let tab: AppTab
    @EnvironmentObject private var store: FinchStore
    @EnvironmentObject private var router: DeepLinkRouter

    var body: some View {
        tabContent(tab).modifier(TabChrome(tab: tab))
    }
}

/// The per-tab chrome `AdaptiveShell` used to supply: the floating add button, the
/// sheet for a transaction targeted from OUTSIDE the view tree (deep link, Spotlight,
/// an App Intent), and the Ledger cover behind the top-left corner control.
///
/// It lives in a modifier both tab hosts apply because it silently went missing
/// otherwise. `navigationTab` built its SwiftUI root directly, bypassing
/// `TabRootHost`, so every CONVERTED tab lost all three at once — verified on the
/// simulator: the ledger corner control on a converted tab did nothing at all, and
/// the tab root had no floating add button. Nothing failed loudly; the features were
/// simply absent.
private struct TabChrome: ViewModifier {
    let tab: AppTab
    /// False for a converted tab, whose `TabChromeVC` hosts the FAB over the whole
    /// navigation controller. Two FABs would otherwise stack on the tab root.
    var appliesFAB = true
    @EnvironmentObject private var store: FinchStore
    @EnvironmentObject private var router: DeepLinkRouter

    func body(content: Content) -> some View {
        Group {
            if tab == .settings || !appliesFAB {
                content
            } else {
                content.addTransactionFAB()
            }
        }
        .sheet(item: focusedTx) { EditTransactionSheet(txn: $0) }

    }

    /// Same binding as TabBarShell: a tx targeted from outside the view tree opens
    /// here, and dismissing clears the focus and settles the bar on Accounts.
    private var focusedTx: Binding<Tx?> {
        Binding(
            get: {
                guard router.selectedTab == .activity, let id = router.focusedId else { return nil }
                return store.txns.first { $0.id == id }
            },
            set: { newValue in
                if newValue == nil {
                    router.focusedId = nil
                    if router.selectedTab == .activity { router.selectedTab = .accounts }
                }
            }
        )
    }
}


// `AppTextSize` used to live here — a per-host SwiftUI modifier re-attached at each
// hosted root. It reached only those roots, so converted screens, presented covers
// and `-legacyShell` all ignored the setting. Replaced by the window trait override
// in `MainSceneDelegate.applyTextSizePreference`.
