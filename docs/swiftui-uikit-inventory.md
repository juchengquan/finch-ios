# SwiftUI / UIKit inventory — what runs where

**Snapshot of `feat/frontend` @ `6541d7ec`, 2026-08-10.** This is an inventory, not a
policy. For the (stale — see the warning at the bottom) policy note, see
`ios/swiftui-vs-uikit.md`.

Everything below describes a **default iPhone build**: no launch flags, which means
`UIKitScreens.isEnabled == true` (absent key ⇒ on) and `legacyShell` off.

## The distinction that matters

"Converted to UIKit" means the **scroll view and navigation** are native. It does NOT
mean the pixels are. Nearly every native list still renders its cells with SwiftUI
through `UIHostingConfiguration` — 95 hosting sites across `FinchAppUIKit/`.

So a converted screen is native scaffolding around SwiftUI content. Ask which half you
mean before answering "is X SwiftUI?".

The reason the scaffolding is what got converted: the iOS 26 resume shadow needs a
**hosted SwiftUI scroll view at navigation depth** (reproducer B). Depth and the scroll
view are the trigger; cell content is not. See `ios/docs/ios26-shadow-variant-matrix.md`.

## Screen roots

| Screen | Implementation | Entry point |
|---|---|---|
| Accounts | **UIKit** `AccountsListVC` | tab 1 |
| Budgets | **UIKit** `BudgetsListVC` | tab 2 |
| Scheduled | **UIKit** `ScheduledListVC` | tab 3 |
| **Insights** | **SwiftUI** `InsightsTab` | tab 4 |
| Settings | **UIKit** `SettingsListVC` | tab 5 |
| Ledger | **UIKit** `LedgersVC` | top-left corner control |
| Activity | **UIKit** `ActivityFeedVC` | Accounts → "All Transactions" |

`RootTabBarController.slots` is `[.accounts, .budgets, .scheduled, .insights, .settings]`
— `AppTab` has seven cases, only these five are bar slots. `UIKitScreens.navTabs` is
`[.accounts, .budgets, .scheduled, .settings]`, so **Insights is the one slot that falls
through to `TabRootHost` → `InsightsTab()`** and is the last hosted SwiftUI root.

Ledger and Activity are not slots; both are native.

## Still SwiftUI

| Surface | Kind | Reached from | Why still SwiftUI |
|---|---|---|---|
| `InsightsTab` | screen root | tab bar | not yet converted |
| `AddTransactionSheet` | sheet | FAB | presented, never pushed |
| `EditTransactionSheet` | sheet | tapping a transaction row | " |
| `AccountSheet` | sheet | `AccountsListVC`, `AccountDetailVC` | " |
| `BudgetSheet` | sheet | `BudgetsListVC`, `BudgetDetailVC` | " |
| `ScheduledSheet` | sheet | `ScheduledListVC` | " |
| `AdjustBalanceSheet` | sheet | `AccountDetailVC` | " |
| `ReconcileSheet` | sheet | `AccountsListVC`, `AccountDetailVC` | " |
| `TransactionFilterSheet` | sheet | `ActivityFeedVC` (via `FilterSheetHost`) | " |
| `BulkRecategorizeSheet` | sheet | `ActivityFeedVC` | " |
| `LedgerPickerSheet` | sheet | `CategoriesVC`, `TagsVC` | " |
| `AddLedgerSheet` | sheet | `LedgersVC` | " |
| `EditLedgerSheet` | sheet | `LedgerDetailVC` | " |
| `PurchaseGridPage` | pushed page | *inside* Add/Edit Transaction | nested in a SwiftUI sheet |
| Picker rows — Category, Merchant, Currency, Icon, MultiSelect, Searchable | sheet content | *inside* the write sheets | " |
| `CommandPalette` | overlay | keyboard shortcut | presented |
| `LockView` | overlay | biometric gate | presented |
| `TxRow` | cell content | every transaction list | `UIHostingConfiguration` |
| `AccountRowView` | cell content | Accounts | " |
| `BudgetRowView` | cell content | Budgets | " |
| `ScheduledRow` | cell content | Scheduled | " |
| `HoldingRow` | cell content | Holdings | " |
| `StatusSummaryRow` | cell content | Activity | " |
| `MonthFiguresHeader` | section header | Activity | " |
| `BudgetSummaryCard` | cell content | Budgets | " |
| `ViewModePickerRow` | cell content | Activity, account page, Scheduled | " |
| `PrivacyToggleRow` | cell content | Settings | " |
| `TransactionDetailView` | detail column | **iPad only** | sibling column, not pushed |
| `ScheduledDetailView` | detail column | **iPad only** | " |

**Why the sheets stay.** They are *presented*, never *pushed*, so they cannot be at
navigation depth and cannot shadow. They also own the write forms, which it would be
reckless to retype. This is a deliberate stopping point, not unfinished work — see the
header comment in `LedgersVC.swift`.

**Why the two iPad detail views stay.** In `SplitShellVC` they are sibling *columns*, not
pushed screens, so the depth condition does not apply. Noted inline at
`SplitShellVC.swift:270` and `:284`.

## Not in play by default

| Surface | Condition |
|---|---|
| `AdaptiveShell` + every `*Tab` + every `*DetailView` | `-legacyShell YES` (`UIKitShell.makeRoot`) |
| SwiftUI drill-ins throughout | `-uikitActivity NO` |
| The entire app | **macOS** — boots the SwiftUI shell, not `UIKitShell` |

`-uikitActivity NO` is kept deliberately: `NavigationUITests` runs its whole suite twice,
once per implementation, and that is the only thing asserting the two stay in step.
Deleting the flag would delete half that coverage.

## UIKit files (39)

`AboutSettingsVC` `AccountDetailVC` `AccountsListVC` `ActivityFeedVC` `AddTxFABProviding`
`AppearanceSettingsVC` `BackupSyncSettingsVC` `BackupsVC` `BudgetDetailVC` `BudgetsListVC`
`CategoriesVC` `CurrenciesVC` `ExchangeRateHistoryVC` `HoldingsVC` `LedgerDetailVC`
`LedgersVC` `MenuValueButton` `MerchantsVC` `MonthSectionHeader` `NotificationsSettingsVC`
`PowerToolsVC` `ReorderGrip` `RightSlideModal` `RootTabBarController` `RulesManagerVC`
`ScheduledListVC` `SecuritySettingsVC` `SettingsListVC` `SplitDisplayMode` `SplitShellVC`
`TabChromeVC` `TagsVC` `ToggleAccessory` `TrailingLabel` `TxListDetailVC` `TxRowActions`
`TxRowCell` `TxnsLoadingCell` `UIKitScreens` `UIKitShell`

## Regenerating this

This inventory goes stale — the conversion is ongoing, and a stale comment in
`UIKitScreens.swift:38` ("Activity and Accounts are still hosted SwiftUI roots") is
exactly how. Prefer re-running these over trusting the tables:

```bash
# which tabs are bar slots, and which of those are native
grep -n "private let slots" ios/FinchApp/Sources/FinchAppUIKit/RootTabBarController.swift
grep -n -A 3 "static var navTabs" ios/FinchApp/Sources/FinchAppUIKit/UIKitScreens.swift

# every SwiftUI view hosted from the UIKit layer
grep -rn "UIHostingController(rootView:\|UIHostingConfiguration" \
  ios/FinchApp/Sources/FinchAppUIKit/*.swift

# is a given sheet reachable from the UIKit shell, or legacy-only?
grep -rln "AccountSheet(" ios/FinchApp/Sources/FinchAppUIKit/*.swift

# what a screen root actually is
grep -n "rootViewController:" ios/FinchApp/Sources/FinchAppUIKit/RootTabBarController.swift
```

## Warning about `ios/swiftui-vs-uikit.md`

That file is the **pre-migration policy** and no longer describes this codebase. It says
the app is "~99% SwiftUI", that UIKit is touched "in exactly four places", and to "never
adopt UIKit for an entire flow". All three are now false: there are 39 UIKit files, the
shell itself is UIKit, and four of five tab roots are native view controllers.

The migration was a deliberate reversal of that policy for one reason — the iOS 26 resume
shadow (#643, #648) — not a drift. The policy note has not been updated to say so.

---

_Moved from finch's `ios/docs/` when the native app split out (2026-12-20). It is a
snapshot and not kept current; the policy note it refers to, `ios/swiftui-vs-uikit.md`,
stayed in finch's history._
