#if os(iOS)
import UIKit
import SwiftUI
import CoreSpotlight
import Combine
import UserNotifications
import FinchCore

// MARK: - Phase 1 of the UIKit migration: the app's UIKit root
//
// The iOS app's entry point is now UIKit — `UIApplicationDelegate` → `UIWindow` →
// `UITabBarController` → per-tab `UINavigationController`. `FinchMac` keeps the
// SwiftUI `App` (FinchApp.swift, excluded from the iOS target in project.yml).
//
// Every screen is still SwiftUI, hosted. That is deliberate: this phase changes
// the ROOT only, so it must be behaviour-identical. Screens convert in Phase 2.
//
// `-legacyShell YES` falls back to hosting `AdaptiveShell` whole, which is the
// pre-migration behaviour — an escape hatch while the two shells coexist.

@main
final class UIKitAppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ app: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // The "Use system size" toggle is gone; seed the slider for anyone
        // upgrading from it BEFORE any scene connects and reads the preference.
        // THIS is the iOS entry point — `FinchApp.swift` is excluded from the iOS
        // target (project.yml) and only boots FinchMac, so the mirror of this call
        // in `FinchApp.init()` runs on macOS alone.
        AppDate.force24HourClock()
        TextSize.migrateLegacySystemPreference(systemStep: TextSize.currentSystemStep)
        // Before this returns, or iOS has no one to hand the tap that launched the
        // app to (`NotificationService.installDelegate`).
        NotificationService.shared.installDelegate()
        return true
    }

    func application(_ app: UIApplication,
                     configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        UISceneConfiguration(name: "Default Configuration", sessionRole: session.role)
    }
}

final class MainSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var lockWindow: UIWindow?
    /// Covers the app while it is inactive, so the app-switcher snapshot iOS takes
    /// on the way to the background shows no balances. See `sceneWillResignActive`.
    private var privacyCover: UIWindow?
    private var undoBanner: UndoBannerController?
    private var idleTimer: Timer?
    private var cancellables = Set<AnyCancellable>()

    private let store: FinchStore
    private let router = DeepLinkRouter.shared
    private let gate = BiometricGate.shared

    /// What iOS calls, from the scene configuration.
    override init() { store = .shared; super.init() }
    /// A test's own store, so it can drive the scene-phase handlers.
    init(store: FinchStore) { self.store = store; super.init() }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let w = UIWindow(windowScene: windowScene)
        w.rootViewController = Self.makeRoot(for: w)
        applyWindowPreferences(to: w)
        w.makeKeyAndVisible()
        window = w

        // Shared with the SwiftUI entry point. This used to be a hand-copy of that
        // sequence, which is how it missed the first-paint fix — see LaunchSequence.
        Task { @MainActor in
            await LaunchSequence.run(store: store, router: router, gate: gate)
        }

        observeLock()
        observeAppearance()
        startIdleTimer()
        installActivityMonitor(on: w)
        installGlobalOverlay(on: w)
        let banner = UndoBannerController(scene: windowScene, store: store)
        applyWindowPreferences(to: banner.bannerWindow)
        undoBanner = banner
        handle(connectionOptions: options)
    }

    /// Compact gets the tab bar, regular gets the split view — both UIKit as of
    /// Phase 3. Until then a wide window fell back to the hosted SwiftUI shell, so
    /// iPhone and iPad ran different code paths and anything verified on one had to be
    /// re-verified on the other.
    ///
    /// `-legacyShell YES` still returns the whole SwiftUI shell, for either width. It
    /// is the escape hatch while both exist, and the A/B control for anything that
    /// looks wrong on iPad.
    private static func makeRoot(for window: UIWindow) -> UIViewController {
        if UserDefaults.standard.bool(forKey: "legacyShell") {
            return UIHostingController(rootView: AppRootHost())
        }
        let wide = window.traitCollection.horizontalSizeClass == .regular
        return wide
            ? SplitShellVC(store: FinchStore.shared,
                           router: DeepLinkRouter.shared,
                           gate: BiometricGate.shared)
            : RootTabBarController()
    }

    /// iPad multitasking changes the size class at runtime (Split View, Slide Over),
    /// so the root has to be able to swap. Rebuilding is acceptable here because
    /// all state lives in the store and the router, not in the view tree.
    func windowScene(_ windowScene: UIWindowScene,
                     didUpdate previousCoordinateSpace: UICoordinateSpace,
                     interfaceOrientation: UIInterfaceOrientation,
                     traitCollection previousTraitCollection: UITraitCollection) {
        guard let w = window else { return }
        let wasWide = previousTraitCollection.horizontalSizeClass == .regular
        let isWide = w.traitCollection.horizontalSizeClass == .regular
        guard wasWide != isWide else { return }
        w.rootViewController = Self.makeRoot(for: w)
        installGlobalOverlay(on: w)
    }

    // MARK: Scene phase — the `.onChange(of: scenePhase)` block

    /// With a lock set, cover the app before iOS takes the app-switcher snapshot.
    /// The lock itself is only evaluated on return (`didBecomeActive`), so without
    /// this the switcher showed every balance indefinitely — and briefly on return,
    /// until the lock window appeared. With the lock off there is nothing to hide
    /// behind; Hide amounts already masks the figures for anyone who wants that.
    func sceneWillResignActive(_ scene: UIScene) {
        guard gate.settings.policy != .off, privacyCover == nil, let scene = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert + 2        // above the lock window too: one cover, whatever is showing
        let vc = UIViewController()
        let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterial))
        blur.frame = vc.view.bounds
        blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        vc.view.addSubview(blur)
        w.rootViewController = vc
        applyWindowPreferences(to: w)
        w.isHidden = false                // visible, but never key: it must not take input
        privacyCover = w
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        gate.didEnterBackground()
        // An undo offer does not outlive the visit: the banner would be gone or
        // stale on return, and the receipt files it holds back can be let go now.
        store.expireDeleteUndo()
        // The debounced widget / Watch / Spotlight round would otherwise sit unfired
        // until the next write — and the home screen the user is returning to is
        // exactly where a stale widget shows.
        store.flushAmbientSideEffects()
        Task { await AutoBackupManager.shared.backupIfDue() }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        gate.didBecomeActive()
        // A launch that found the ledger locked by another process tries again
        // (version-checks design §2.1.1). Spotlight waits for the lock, as at launch.
        store.retryBusyLaunchOnForeground(isLocked: gate.isLocked)
        // The day may have changed in the background. Unlocked, the reload below closes
        // budget periods too; this call is for a return behind the lock, which skips it.
        store.closeBudgetPeriodsIfDue()
        // After the lock decision, and with the lock window already up when it
        // locked: the `isLocked` sink presents it a main-queue turn later, and
        // dropping the cover first would show the content for that frame.
        if gate.isLocked { presentLockWindow() }
        privacyCover?.isHidden = true
        privacyCover = nil
        if !gate.isLocked {
            Task { await RateAutoUpdater.refreshIfDue(store: store) }
            // The app can sit backgrounded across midnight, and `pending_kind` caches a
            // rule that changes at midnight. Reprojecting refreshes it (see
            // FinchStore.reprojectActiveLedger) and republishes, so "To confirm" is
            // right the moment you look rather than after the next write.
            store.reprojectActiveLedger()
            // …and the same midnight may have made a scheduled occurrence due.
            Task { await store.autoPostDueScheduled() }
        }
    }

    // MARK: Deep links, Spotlight, Siri

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        if let url = URLContexts.first?.url { router.handle(url) }
    }

    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        if userActivity.activityType == CSSearchableItemActionType,
           let id = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String {
            router.route(to: id)
        }
    }

    private func handle(connectionOptions options: UIScene.ConnectionOptions) {
        if let url = options.urlContexts.first?.url { router.handle(url) }
        for activity in options.userActivities where activity.activityType == CSSearchableItemActionType {
            if let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String {
                router.route(to: id)
            }
        }
    }

    // MARK: The biometric lock
    //
    // SECURITY: in SwiftUI the lock was a `ZStack` sibling, so it simply drew over
    // the shell. In UIKit it must be its OWN WINDOW at a higher level — a child
    // view controller would sit below any presented sheet, leaving account data
    // visible over the lock. This is the migration's one genuine security gate.

    private func observeLock() {
        gate.$isLocked
            .receive(on: DispatchQueue.main)
            .sink { [weak self] locked in
                guard let self else { return }
                if locked {
                    self.router.showCommandPalette = false
                    self.router.showAddTransaction = false
                    self.router.pendingAddAccountId = nil
                    self.router.pendingAddCategoryId = nil
                    self.presentLockWindow()
                } else {
                    self.dismissLockWindow()
                }
                Task {
                    if locked { await SpotlightIndexer.shared.clearAll() }
                    else { await SpotlightIndexer.shared.indexAll(store: self.store) }
                }
            }
            .store(in: &cancellables)
        // Auto-post is lock-gated at launch and on foreground, so an unlock is when
        // a launch behind the lock catches up. Transitions only — the publisher
        // replays the current value on subscribe, and launch has its own call.
        gate.$isLocked
            .removeDuplicates()
            .dropFirst()
            .filter { !$0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                Task { await self.store.autoPostDueScheduled() }
            }
            .store(in: &cancellables)
    }

    private func presentLockWindow() {
        guard lockWindow == nil, let scene = window?.windowScene else { return }
        store.expireDeleteUndo()   // nothing to act on behind the lock
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert + 1        // above every sheet and alert
        w.rootViewController = UIHostingController(rootView: LockView().environmentObject(gate))
        applyWindowPreferences(to: w)
        w.makeKeyAndVisible()
        lockWindow = w
    }

    private func dismissLockWindow() {
        lockWindow?.isHidden = true
        lockWindow = nil
        window?.makeKeyAndVisible()
    }

    // MARK: App-wide behaviours the SwiftUI root used to provide
    //
    // Phase 1 replaced the root but initially dropped these. They are not
    // cosmetic: the idle timer and the activity monitor together are what make
    // the `.onIdle` biometric lock policy fire at all.

    /// `Timer.publish(every: 30) { gate.tick() }` in the SwiftUI root.
    private func startIdleTimer() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.gate.tick()
        }
    }

    /// `ActivityMonitor()` — a passive touch observer that resets the idle clock
    /// without consuming the interaction. It is a UIKit probe underneath, so the
    /// SwiftUI wrapper is not needed: attach the same recognizer to the window.
    private func installActivityMonitor(on window: UIWindow) {
        let tap = UITapGestureRecognizer(target: self, action: #selector(noteActivity))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        window.addGestureRecognizer(tap)
    }

    @objc private func noteActivity() { gate.noteActivity() }

    /// The app-wide toast layer and the import/hydrate progress HUD, both of which
    /// the SwiftUI root hosted. A transparent, non-interactive hosting controller
    /// over the shell keeps them in one place rather than per tab.
    private func installGlobalOverlay(on window: UIWindow) {
        let host = UIHostingController(rootView: GlobalOverlay().environmentObject(store))
        host.view.backgroundColor = .clear
        guard let root = window.rootViewController else { return }
        root.addChild(host)
        host.view.frame = root.view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.isUserInteractionEnabled = false
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
    }

    /// The appearance and text-size preferences are live in SwiftUI (`preferredColorScheme`
    /// / `dynamicTypeSize` read `@AppStorage`); here they must be re-applied when the
    /// setting changes.
    private func observeAppearance() {
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, let w = self.window else { return }
                self.applyWindowPreferences(to: w)
                self.lockWindow.map { self.applyWindowPreferences(to: $0) }
                self.undoBanner.map { self.applyWindowPreferences(to: $0.bannerWindow) }
            }
            .store(in: &cancellables)
    }

    /// Both window-wide display preferences, applied together because they are set
    /// and re-applied at exactly the same points.
    private func applyWindowPreferences(to window: UIWindow) {
        applyAppearancePreference(to: window)
        applyTextSizePreference(to: window)
    }

    /// `preferredColorScheme` in SwiftUI; `overrideUserInterfaceStyle` here.
    private func applyAppearancePreference(to window: UIWindow) {
        let raw = UserDefaults.standard.string(forKey: "finch.appearance")
        switch AppearancePreference(rawValue: raw ?? "") {
        case .light: window.overrideUserInterfaceStyle = .light
        case .dark:  window.overrideUserInterfaceStyle = .dark
        default:     window.overrideUserInterfaceStyle = .unspecified
        }
    }

    /// `dynamicTypeSize` in SwiftUI; a WINDOW-LEVEL trait override here.
    ///
    /// This is deliberately the window and not each host. The preference used to be a
    /// SwiftUI modifier re-attached at `RootTabBarController`'s hosted roots and
    /// `SplitShellVC`'s columns, which meant it reached those roots and nothing else:
    /// converted screens pushed onto a nav controller render UIKit labels straight from
    /// the trait collection, the Appearance & Language cover is presented outside those
    /// hosts, and `-legacyShell` never applied it at all — so all three silently
    /// followed the OS instead. A window trait override cascades to every one of them,
    /// including hosted SwiftUI, which maps the trait back into `dynamicTypeSize`.
    private func applyTextSizePreference(to window: UIWindow) {
        let defaults = UserDefaults.standard
        // `integer(forKey:)` rather than `object(forKey:) as? Int` so a value injected
        // through the launch-argument domain (which arrives as a String) still applies
        // — that is how this gets driven on the simulator. The presence check keeps an
        // absent key on `defaultStep` instead of `integer`'s 0, which is `.xSmall`.
        let step = defaults.object(forKey: TextSize.stepKey) != nil
            ? defaults.integer(forKey: TextSize.stepKey)
            : TextSize.defaultStep
        window.traitOverrides.preferredContentSizeCategory = TextSize.category(forStep: step)
    }
}

/// The gesture must observe without consuming, exactly like `ActivityMonitor`.
extension MainSceneDelegate: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool { true }
}

/// The app-wide toast layer plus the import/hydrate HUD — the two overlays the
/// SwiftUI root carried in its ZStack.
private struct GlobalOverlay: View {
    @EnvironmentObject private var store: FinchStore
    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .overlay {
                if store.isImporting || store.isHydrating {
                    ProgressView(store.isImporting ? "Importing…" : "Loading…")
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .toastOverlay()
    }
}

/// `-legacyShell YES`: the pre-migration behaviour, the whole SwiftUI shell hosted.
/// Kept as an escape hatch while both shells coexist.
private struct AppRootHost: View {
    @StateObject private var store = FinchStore.shared
    @StateObject private var router = DeepLinkRouter.shared
    @StateObject private var gate = BiometricGate.shared
    var body: some View {
        AdaptiveShell()
            .environmentObject(store)
            .environmentObject(router)
            .environmentObject(gate)
    }
}
#endif
