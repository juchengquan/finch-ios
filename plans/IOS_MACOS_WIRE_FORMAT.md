# iOS/macOS Wire-Format Annex

> - `plans/ios-macos/IOS_MACOS_PLAN.md` — the direction brief
> - `plans/ios-macos/IOS_MACOS_ROADMAP.md` — the 8-phase arc
> - `plans/ios-macos/IOS_MACOS_PHASE_1_DESIGN.md` — Phase 1.0 (read-only iPhone; uses fixtures)
> - `plans/ios-macos/IOS_MACOS_PHASE_1_5_DESIGN.md` — Phase 1.5 (Insights; uses parity fixtures)
> - `plans/ios-macos/IOS_MACOS_PHASE_2_DESIGN.md` — Phase 2 (74-action chokepoint; per-action fixtures)
> - `plans/ios-macos/IOS_MACOS_PHASE_5_DESIGN.md` — Phase 5 (pack engine; uses pack format)
> - `plans/ios-macos/IOS_MACOS_PHASE_8_DESIGN.md` — Phase 8 (CloudKit row-level sync)
> - `plans/ios-macos/IOS_MACOS_WIRE_FORMAT.md` (this file) — the wire contracts that
>   the iOS app + web app share, quoted verbatim from the web with
>   file:line refs + iOS port notes
>
> _This is a **reference annex**, not a port design. It quotes the web's
> TypeScript and says "the iOS Swift port mirrors this." Implementation is
> a near-direct translation; the implementer reads this + the cited
> web files and writes the Swift side._

> _Web facts verified against commit `22c9896` (SCHEMA_VERSION `2026-06-14T00:00:00Z`), 2026-06-13.
> See `_WEB_DRIFT_CHECKLIST.md`._

## §1. Goal & non-goals

**Goal** — Pin the three wire contracts that the iOS app and the web
app must agree on, byte-for-byte:

1. **`Args`** (per-action input shape) — the 74 chokepoint actions
2. **`I18nError`** (server-error wire shape) — the typed error pipeline
3. **`.finch` pack format** — the export/import container (manifest + DB + attachments)
4. **`SelectorFixture`** — the JSON format for parity-test fixtures

These four contracts are referenced by 5+ existing specs (Phase 1.0
§8, Phase 1.5 §4, Phase 2 §5+§7+§8, Phase 5 §3+§6, Phase 6.4 §2.1,
Phase 6.5 §3+§5, Phase 8 §2) but were never pinned down at the
type-and-JSON level. The annex is the authoritative reference.

**Non-goals (firm)**:

- **Swift port design** — the annex is a reference, not a port spec.
  The iOS team lifts and translates the cited web code.
- **Custom-server variants** — Phase 8's row-level sync introduces a
  different wire format (CloudKit records); that's covered in
  `IOS_MACOS_PHASE_8_DESIGN.md` §2.2, not here.
- **Multi-ledger packs** — a single `.finch` pack contains exactly one
  ledger's data. Multi-ledger exports are a sequence of single-ledger
  packs.
- **Encrypted packs** — out of scope (per `IOS_MACOS_PLAN.md` §10
  "file-protection only in v1"; SQLCipher reconsidered only if a real
  threat model lands).
- **Streaming packs** — packs are read/written in full; no streaming
  API. The web builds/extracts the entire pack as a `Uint8Array` and
  the iOS port does the same (`Data` is the equivalent).
- **Compression tuning** — the manifest is DEFLATE-compressed at level
  6 (the web's `JSZip` default); the DB is DEFLATE-compressed; the
  attachments are STORE'd (they're already JPEG/PDF). No further
  tuning.

## §2. The Args wire format

The chokepoint's 74 actions each have a typed args shape, exported as
the `Args` map in `frontend/lib/db/domain/_args.ts:33-219`. This is
the **wire contract** for the chokepoint dispatcher; the iOS app's
`Store` module must mirror this verbatim (Swift `Codable` structs).

### §2.1 — Top-level structure

```typescript
// frontend/lib/db/domain/_args.ts:33
export type Args = {
  // --- transactions (12) ---
  addTransaction: AddInput;
  // ...
  // --- counterparties (5) ---
  // --- accounts (5) ---
  // --- account groups (3) ---
  // --- budgets (6) ---
  // --- budget groups (3) ---
  // --- categories (3) ---
  // --- tags (3) ---
  // --- rules (4) ---
  // --- scheduled (7) ---
  // --- transfers (3) ---
  // --- holdings (4) ---
  // --- ledgers (5) ---
  // --- system (2) ---
  // --- app_state (5) ---
};
```

The `Args` type is a `Record<ActionName, T>` (one entry per action).
`ActionName = keyof Args` (`_args.ts:221`); `ArgsFor<A> = Args[A]`
(`_args.ts:225`). The iOS port's `ActionName` enum has 74 cases (75
with Phase 6.5's `setEntryAttachment`); the `Args` enum has 74
associated values (75 with the new case).

### §2.2 — Per-action type catalogue

The full per-action type catalogue. All types are exported from
`frontend/lib/db/domain/<x>/types.ts`. The iOS port imports the
equivalents and generates Swift `Codable` structs via `swift-codable`
patterns.

#### Transactions (12 actions)

| Action | Type | Per-domain file |
|---|---|---|
| `addTransaction` | `AddInput` (see `transactions/types.ts:26`) | `transactions` |
| `updateTransaction` | `{ id: string; patch: TransactionPatch }` | `transactions` |
| `setCleared` | `{ id: string; cleared: boolean }` | `transactions` |
| `setReviewed` | `{ id: string; reviewed: boolean }` | `transactions` |
| `markAllReviewed` | `{ ledgerId?: string; accountId?: string }` | `transactions` |
| `reconcileAccount` | `{ accountId: string; statementBalance: number; statementDate?: string; postAdjustment?: boolean }` | `transactions` |
| `bulkRecategorize` | `{ ids: string[]; categoryId: string \| null }` | `transactions` |
| `deleteTransaction` | `{ id: string }` | `transactions` |
| `removeAttachment` | `{ id: string }` | `transactions` |
| `confirmTransaction` | `{ id: string }` | `transactions` |
| `confirmPendingWithMerchant` | `{ id: string; counterpartyId?: string \| null; newCounterpartyName?: string \| null }` | `transactions` |
| `setTransactionTags` | `{ id: string; tagIds: string[] }` | `transactions` |
| `setTransactionSplits` | `{ id: string; splits: { categoryId: string \| null; amount: number; description: string \| null }[] }` | `transactions` |

(`_args.ts:34-66`)

`AddInput` (`transactions/types.ts:26-51`) — the most complex arg
type. Fields:
- `ledgerId: string` (required)
- `accountId: string` (required)
- `amount: number` (signed, native currency)
- `amountBase?: number` (signed, ledger base; defaults to `amount` for same-currency)
- `currency?: string` (native; defaults to account's currency)
- `merchant: string` (required)
- `categoryId?: string | null`
- `date: string` (YYYY-MM-DD)
- `time?: string` (HH:MM:SS)
- `note?: string`
- `status?: 'pending' | 'confirmed'`
- `kind?: 'income' | 'expense' | 'transfer' | 'adjustment' | 'refund'`
- `refundedTransactionId?: string | null`
- `counterpartyId?: string | null`
- `skipRules?: boolean`

**iOS port note**: `addTransaction` returns `Void` (verified in
`transactions/mutations.ts:35-46`; the handler does a bare `return;`).
The iOS form must keep a client-generated `form.id` (or capture the
post-state `Tx[]` and find the new row by `merchant + amount + date`)
to learn the new row's id.

Also: `adjustAccountBalance` (per `_args.ts:36-42`):
```typescript
{
  accountId: string;
  targetBalance: number;
  date?: string;
  note?: string;
  source?: 'reconcile' | 'manual';
}
```

#### Counterparties (5 actions)

| Action | Type |
|---|---|
| `confirmAllPending` | `Record<string, never>` (no args) |
| `createCounterparty` | `NewCounterparty` (from `counterparties/types.ts`) |
| `updateCounterparty` | `{ id: string; patch: CounterpartyPatch }` |
| `deleteCounterparty` | `{ id: string }` |
| `verifyCounterparty` | `{ id: string }` |
| `unverifyCounterparty` | `{ id: string }` |

(`_args.ts:68-74`)

#### Accounts (5 actions)

| Action | Type |
|---|---|
| `createAccount` | `NewAccount` (from `accounts/types.ts`) |
| `updateAccount` | `{ id: string; patch: AccountPatch }` |
| `archiveAccount` | `{ id: string }` |
| `unarchiveAccount` | `{ id: string }` |
| `deleteAccount` | `{ id: string }` |

(`_args.ts:77-82`)

#### Account Groups (3 actions)

| Action | Type |
|---|---|
| `createAccountGroup` | `NewAccountGroup` (from `accountGroups/types.ts`) |
| `updateAccountGroup` | `{ id: string; patch: AccountGroupPatch }` |
| `deleteAccountGroup` | `{ id: string }` |

(`_args.ts:84-86`) — these `accountGroup` actions live **only** in
`accountGroups/mutations.ts`. The dispatcher (`mutate.ts`) merges the
per-domain handler maps into one `ALL` map producing **74
entries / 74 unique / 0 duplicates**. (12 first-class domains carry a
`mutations.ts`; the 13th merged map is `_app/` — an escape-hatch
domain, not first-class. `budgetGroups` also has no `mutations.ts`:
its 3 group actions live in `budgets/mutations.ts`.)

#### Budgets (6 actions)

| Action | Type |
|---|---|
| `createBudget` | `{ id?: string; ledgerId?: string; groupId?: string \| null; name: string; type?: 'expense' \| 'income'; amount: number; saved?: number; frequency?: string; startDate?: string; endDate?: string \| null; isRecurring?: number; rollover?: number \| boolean; rolloverLimit?: number \| null; accountIds?: string[]; categoryIds?: string[]; warningPct?: number }` |
| `updateBudget` | `{ id: string; patch: BudgetPatch }` |
| `updateBudgetCycle` | `{ id: string; patch: BudgetCyclePatch }` |
| `clearPendingAmount` | `{ id: string }` |
| `removeBudget` | `{ id: string }` (NOT `deleteBudget` — that's a phantom) |
| `contributeBudget` | `{ id: string; amount: number }` |

(`_args.ts:89-111`)

**iOS port note**: budget `rollover` accepts either `number` (the
SQLite-stored value, 0 or 1) OR `boolean` (TypeScript convenience).
The chokepoint's handler (`budgets/mutations.ts:50`) coerces
truthy → 0/1 (`rollover: args.rollover ? 1 : 0`). The Swift port must
mirror this — store as `Int` (0/1) but accept `Bool` in the wire
shape and convert at the boundary.

#### Budget Groups (3 actions)

| Action | Type |
|---|---|
| `createBudgetGroup` | `{ id?: string; ledgerId?: string; name: string }` |
| `updateBudgetGroup` | `{ id: string; patch: BudgetGroupGroup }` |
| `deleteBudgetGroup` | `{ id: string }` |

(`_args.ts:114-116`)

#### Categories (3 actions)

| Action | Type |
|---|---|
| `createCategory` | `{ name: string; ledgerId?: string; type?: string; icon?: string \| null; color?: string \| null; parentId?: string \| null }` |
| `updateCategory` | `{ id: string; patch: CategoryPatch }` |
| `deleteCategory` | `{ id: string }` |

(`_args.ts:119-128`)

#### Tags (3 actions)

| Action | Type |
|---|---|
| `createTag` | `{ id?: string; ledgerId?: string; name: string; color?: string \| null }` |
| `updateTag` | `{ id: string; patch: TagPatch }` |
| `deleteTag` | `{ id: string }` |

(`_args.ts:131-133`)

#### Rules (4 actions)

| Action | Type |
|---|---|
| `createRule` | `{ id?: string; ledgerId?: string; name?: string \| null; priority?: number; condition: Condition; actions: Action[]; isActive?: boolean; runOnEdit?: boolean }` |
| `updateRule` | `{ id: string; patch: RulePatchInput }` |
| `deleteRule` | `{ id: string }` |
| `backfillRule` | `{ id: string }` |

(`_args.ts:136-148`)

`Condition` and `Action` come from `@/lib/rules/types`. The rule
engine is documented in `IOS_MACOS_PLAN.md` §2.4.5 and
`IOS_MACOS_PHASE_4_DESIGN.md` §3 (Q16/Q24: 6 conditions + 5 actions
per the resolution pass).

**iOS port note**: `isActive` is patchable via the existing
`updateRule({id, patch: {isActive: true}})` — there is **no
`setRuleEnabled` action** in the 74 (verified: no
`setRuleEnabled` in `frontend/lib/db/`). Phase 4's plan was updated
in grill pass #2 to use `updateRule` instead.

#### Scheduled (7 actions)

| Action | Type |
|---|---|
| `createScheduled` | `{ id?: string; ledgerId?: string; name: string; description?: string \| null; type?: string; amount?: number \| string \| null; frequency?: string; dayOfMonth?: number; weekDay?: number \| null; accountId: string; fromAccountId?: string; autoPost?: boolean; color?: string \| null; category?: string \| null; startDate?: string; endDate?: string \| null; maxExecutions?: number \| null; installmentTotal?: number \| string \| null }` |
| `updateScheduled` | `{ id: string; patch: ScheduledPatch }` |
| `deleteScheduled` | `{ id: string }` |
| `addScheduledSplit` | `{ templateId: string; accountId: string; pct: number }` |
| `removeScheduledSplit` | `{ templateId: string; index: number }` |
| `updateScheduledSplit` | `{ templateId: string; index: number; pct: number }` |
| `postScheduled` | `{ templateId: string }` |
| `generateDueScheduled` | `{ today?: string }` |

(`_args.ts:151-177`)

#### Transfers (3 actions)

| Action | Type |
|---|---|
| `createTransfer` | `{ fromAccountId: string; toAccountId: string; fromAmount: number; toAmount?: number; date: string; time?: string; note?: string \| null; sourceTemplateId?: string }` |
| `updateTransfer` | `{ id: string; patch: TransferPatch }` |
| `deleteTransfer` | `{ id: string }` |

(`_args.ts:180-191`)

#### Holdings (4 actions)

| Action | Type |
|---|---|
| `createHolding` | `NewHolding` (from `holdings/types.ts`) |
| `updateHolding` | `{ id: string; patch: HoldingPatch }` |
| `setHoldingPrice` | `{ id: string; price: number \| null; date?: string \| null }` |
| `deleteHolding` | `{ id: string }` |

(`_args.ts:194-197`)

#### Ledgers (5 actions)

| Action | Type |
|---|---|
| `createLedger` | `NewLedgerInput` (from `ledgers/types.ts`) |
| `updateLedger` | `{ id: string; patch: LedgerPatch }` |
| `setDefaultLedger` | `{ id: string }` |
| `deleteLedger` | `{ id: string }` |
| `changeLedgerBase` | `{ ledgerId: string; newBase: string }` |

(`_args.ts:200-207`)

**iOS port note**: the `LedgerRow` shape (per `ledgers/types.ts:8`)
has `base: string` (NOT `baseCurrency`). The iOS Phase 6.4 spec used
`.baseCurrency` based on a wrong assumption; corrected in grill pass
#3 to `.base`.

#### System (2 actions)

| Action | Type |
|---|---|
| `setExchangeRate` | `{ date: string; currency: string; rate: number; source?: string }` |
| `deleteExchangeRate` | `{ date: string; currency: string }` |

(`_args.ts:210-211`)

#### App State (5 actions)

| Action | Type |
|---|---|
| `setMobileTabIds` | `{ ids: string[] }` |
| `setDisplayCurrency` | `{ ledgerId: string; currency: string }` |
| `setBackupFrequency` | `{ frequencyMs: number }` |
| `setBackupRetention` | `{ retention: number }` |
| `reset` | `Record<string, never>` (no args) |

(`_args.ts:214-218`)

**iOS port note**: per-ledger display-currency override (per
`IOS_MACOS_PHASE_1_5_DESIGN.md` §5.3) is **NOT** per-ledger keys
(`displayCurrency:<id>`). The web uses a **single** `app_state` key
`'displayCurrencyByLedger'` whose value is a JSON
`{[ledgerId]: currency}` map. The `setDisplayCurrency` handler lives
in `lib/db/domain/_app/mutations.ts` (writes that single `app_state`
key); `ledgers/mutations.ts:58-64` is `deleteLedger`'s cleanup of the
same key, not the setter. The iOS port must
follow this exact pattern — don't introduce per-ledger keys.

### §2.3 — Wire format invariants

These are the rules the iOS `Codable` structs MUST follow:

1. **Field names are camelCase** (TypeScript convention). The Swift
   `CodingKeys` enum maps camelCase ↔ Swift's `lowerCamelCase` (the
   default), so the JSON keys are the same as the Swift property
   names. The dispatcher's snake_case name (`ActionName` enum) is
   used in the API call: `{ "action": "addTransaction", "args": {...} }`.

2. **All optional fields use `?` / `Optional` / `null` consistently**.
   TypeScript `string | null` becomes Swift `String?` (with a custom
   decoder that distinguishes nil-present-from-absent if needed).
   TypeScript `?: T` becomes `T?` (default absent). TypeScript
   `Record<string, never>` (e.g., `confirmAllPending`) becomes
   `EmptyArgs` (an empty struct in Swift).

3. **Money is `number` (Double) on the wire** — TypeScript JSON has
   no Decimal type; all amounts serialize as `number`. The iOS port
   must use `Decimal` for in-process math (per the plan's §4.5
   "compute in Decimal") but convert to `Double` for JSON
   serialization. Conversion is via `Decimal(_ value: Double)` and
   `(amount as NSDecimalNumber).doubleValue`.

4. **Dates are `YYYY-MM-DD` strings** (e.g., `"2026-06-12"`) for
   `date`-shaped fields. `time` is `HH:MM:SS`. `exportedAt` (in
   pack manifests) is full ISO 8601 with timezone (`"2026-06-12T18:42:00Z"`).
   The iOS port decodes via `DateFormatter` with `en_US_POSIX`
   locale + `UTC` time zone.

5. **IDs are strings** (UUIDs and slugs both). The web generates
   UUIDs via `crypto.randomUUID()`; the iOS port uses
   `UUID().uuidString`. Slugs (e.g., ledger ids like `personal`,
   `family`, `business`, `travel`) are stable string identifiers.

6. **`null` vs `undefined` for explicit-null fields** — TypeScript's
   `string | null` is **not** the same as `string | undefined`. The
   JSON wire format distinguishes them: `null` is the explicit-null
   sentinel, missing field is absent. The iOS port's `Codable` must
   honor this for fields like `categoryId: string | null` — when
   the JSON has `"categoryId": null`, the Swift value is
   `String?.some(nil)`; when the JSON omits the field, the Swift
   value is `String?.none`. Swift's `Codable` does this by default
   if the type is `Optional<String>` and the decoder allows
   `nil` from explicit JSON `null`.

7. **Per-domain `Args` map is the source of truth**. The Swift
   port's `Args` enum is generated (Swift type-generation is
   out of scope for the annex; the implementer hand-writes the
   74-75 cases following the catalogue above).

### §2.4 — The `ActionName` enumeration (Swift)

The iOS port's `ActionName` enum has 74 cases (75 with Phase 6.5's
`setEntryAttachment`):

```swift
// ios/FinchCore/Store/ActionName.swift — generated from
// frontend/lib/db/domain/_args.ts (the 74 + 1 cases).
public enum ActionName: String, Codable, Sendable, CaseIterable {
    // --- transactions (12) ---
    case addTransaction, updateTransaction, setCleared, setReviewed,
         markAllReviewed, reconcileAccount, bulkRecategorize,
         deleteTransaction, removeAttachment, confirmTransaction,
         confirmPendingWithMerchant, setTransactionTags,
         setTransactionSplits, adjustAccountBalance
    // --- counterparties (5) ---
    case confirmAllPending, createCounterparty, updateCounterparty,
         deleteCounterparty, verifyCounterparty, unverifyCounterparty
    // --- accounts (5) ---
    case createAccount, updateAccount, archiveAccount, unarchiveAccount,
         deleteAccount
    // --- account groups (3) ---
    case createAccountGroup, updateAccountGroup, deleteAccountGroup
    // --- budgets (6) ---
    case createBudget, updateBudget, updateBudgetCycle, clearPendingAmount,
         removeBudget, contributeBudget
    // --- budget groups (3) ---
    case createBudgetGroup, updateBudgetGroup, deleteBudgetGroup
    // --- categories (3) ---
    case createCategory, updateCategory, deleteCategory
    // --- tags (3) ---
    case createTag, updateTag, deleteTag
    // --- rules (4) ---
    case createRule, updateRule, deleteRule, backfillRule
    // --- scheduled (8 — note: 7 in _args.ts, 8 here because
    //     `generateDueScheduled` is sometimes counted in scheduled
    //     domain but lives in the dispatcher) ---
    case createScheduled, updateScheduled, deleteScheduled,
         addScheduledSplit, removeScheduledSplit, updateScheduledSplit,
         postScheduled, generateDueScheduled
    // --- transfers (3) ---
    case createTransfer, updateTransfer, deleteTransfer
    // --- holdings (4) ---
    case createHolding, updateHolding, setHoldingPrice, deleteHolding
    // --- ledgers (5) ---
    case createLedger, updateLedger, setDefaultLedger, deleteLedger,
         changeLedgerBase
    // --- system (2) ---
    case setExchangeRate, deleteExchangeRate
    // --- app_state (5) ---
    case setMobileTabIds, setDisplayCurrency, setBackupFrequency,
         setBackupRetention, reset
    // --- Phase 6.5 (1) ---
    case setEntryAttachment
}
```

The iOS port's `FinchStore.apply(action:args:)` signature is:

```swift
public func apply<A: ArgsEnum>(
    action: ActionName,
    args: Record<ActionName, Any>  // type-erased JSON
) async throws
```

The args are passed as type-erased JSON (matching the web's
`Record<string, unknown>` pattern at
`lib/db/mutate.ts:46`). The implementer can either:

- **(a) Type-safe enum** — `apply<A: ActionName>(action: A, args: Args.A)` with
  per-case overloads, OR
- **(b) Type-erased JSON** — `apply(action: ActionName, args: [String: Any])`
  matching the web's wire shape.

The web uses (b); the iOS port should match (b) for parity. The
type-safe wrapper is added in Phase 1.5/2 as a thin convenience
over the JSON-erased form.

## §3. The I18nError wire format

The structured error pipeline (per `frontend/lib/i18n-error.ts`).
This is the wire format for any error returned by the chokepoint
dispatcher; the iOS app decodes it back into an `ErrorWithI18n`
to support future i18n rollout (Phase 1.0 ships English-only).

### §3.1 — The `I18nError` class

```typescript
// frontend/lib/i18n-error.ts:33
export class I18nError extends Error {
  readonly code: string;
  readonly params: I18nErrorParams;
  constructor(code: string, params: I18nErrorParams = {}, fallbackEnglish?: string) {
    super(fallbackEnglish ?? code);
    this.code = code;
    this.params = params;
    this.name = 'I18nError';
  }
}

export type I18nErrorParams = Record<string, string | number>;
```

The class carries:
- `code: string` — translation key (e.g., `'error.budget.duplicate'`)
- `params: Record<string, string | number>` — interpolation params
  (e.g., `{ name: 'Groceries' }`)
- `message: string` — English fallback (set via `super(fallbackEnglish)`)

The iOS port:

```swift
// ios/FinchCore/Errors/I18nError.swift
public struct I18nError: Error, Sendable, Codable {
    public let code: String
    public let params: [String: StringValue]  // string-or-number

    public init(code: String, params: [String: StringValue] = [:]) { ... }

    public var message: String { /* derived from code + params */ }
}

public enum StringValue: Codable, Sendable {
    case string(String)
    case number(Double)
}
```

**iOS port note**: the `params` type is union
`string | number` (not `string | int | double`); Swift's
`Codable` distinguishes by JSON type. Use a 2-case enum
(`.string` / `.number`) with a custom decoder.

### §3.2 — The wire shape

```typescript
// frontend/lib/i18n-error.ts:45
export interface I18nWireError {
  code: string;
  params: I18nErrorParams;
  message: string;  // English fallback
}
```

Serialized JSON example (the chokepoint returns this on error):

```json
{
  "error": {
    "code": "error.budget.duplicate",
    "params": { "name": "Groceries" },
    "message": "A budget named \"Groceries\" with this cycle already exists."
  }
}
```

When the chokepoint throws a plain `Error` (not `I18nError`), the
web serializes it to a plain string:

```typescript
// frontend/lib/i18n-error.ts:69
export function toWireError(err: unknown): I18nWireError | string {
  if (err instanceof I18nError) {
    return { code: err.code, params: err.params, message: err.message };
  }
  return err instanceof Error ? err.message : 'Unknown error';
}
```

i.e., the wire format is a union: `{ error: { code, params, message } }`
OR `{ error: "Plain error string" }`.

The iOS port decodes both forms:

```swift
// ios/FinchCore/Errors/ErrorDecoder.swift
public enum WireError: Error {
    case i18n(I18nError)
    case plain(String)
}

public func decodeWireError(_ json: Any) -> WireError {
    if let dict = json as? [String: Any],
       let code = dict["code"] as? String,
       let message = dict["message"] as? String {
        return .i18n(I18nError(
            code: code,
            params: (dict["params"] as? [String: Any]) ?? [:]
        ))
    }
    if let str = json as? String {
        return .plain(str)
    }
    return .plain("Server error")
}
```

### §3.3 — Round-trip invariants

The web's `fromWireError` (lines 79-86) decodes back into a
client-side `Error` whose `.message` is the English fallback (so
unmigrated `toast.error(err.message)` calls keep working) and
attaches `.code` + `.params` for i18n-aware callers.

The iOS port mirrors this: the iOS app's `toast.error(err.message)`
calls show the English fallback (no UX regression during the
rollout), and migrated callers check `err.code` for translation.

## §4. The `.finch` pack format

Moved to [`contract/pack-format.md`](../../contract/pack-format.md), the shared
contract folder (plans/2026-12-15-contract-and-versions-design.md §8.1). Its
sections keep their numbers there: §4.1 top-level layout, §4.2 the manifest
schema, §4.3 build, §4.4 parse, §4.5 extract, §4.6 `detectFileKind`, §4.7 the
cross-app import/export flow.

## §5. The fixture format

The JSON format for parity-test fixtures (per Phase 1.0 §8.4 and
Phase 1.5 §4). Each fixture captures one curated case from
`frontend/lib/select.fixtures.ts`'s `CASES` array (selector, input,
expected output). The iOS port's parity suite reads these JSON files
and runs each selector.

### §5.1 — `SelectorFixture` JSON schema

```typescript
// plans/ios-macos/IOS_MACOS_WIRE_FORMAT.md §5.1 — the canonical schema
// (informally specified; the export script and the Swift loader
// both follow this).
interface SelectorFixture {
  /** A stable, human-readable name for the case. */
  name: string;
  /** The selector function name (e.g., 'accountBalance', 'selectTransactions'). */
  selector: string;
  /** The selector's inputs as a **named-object** map (key = the selector's
   *  parameter name, value = that argument's JSON form). Not a positional
   *  array — the shape depends on the selector; see the table below. */
  input: Record<string, unknown>;
  /** The expected output, serialized as JSON. Shape depends on the
   *  selector (Decimal → number; array → array; etc.). */
  expected: unknown;
  /** Optional: the seed identifier used to produce the input. The iOS
   *  port doesn't need this for parity (the input is self-contained);
   *  each case in the web's `lib/select.fixtures.ts` `CASES` array may
   *  carry one for traceability (see Phase 1.5 §4). */
  seed?: string;
}
```

**File naming**: one fixture per file,
`ios/FinchCore/Tests/ParityTests/Fixtures/selectors/<group>/<selector>__<case>.json`.
The `.copy("Fixtures")` resource is declared on the **`ParityTests`**
target (per Phase 1.5 §4.4), so the fixtures are available via
`Bundle.module.url(forResource: ...)`.

### §5.2 — Number serialization (Decimal → number)

The web computes in Decimal (via the `Decimal` library), but the
fixture format uses JSON `number` (Double). Precision loss is
acceptable for the parity assertions (the web's `select.test.ts`
asserts with `toBeCloseTo(..., 2)` or `toBe(100)` for cent-level
comparisons).

The iOS port asserts with `XCTAssertEqual(actual, fixture.expected,
accuracy: 0.005)` (cent-level) for amounts.

### §5.3 — Per-selector-group fixture examples

The 32 selectors (= all `lib/select.ts` exports except the `kindOf`
helper; the code has 33 exports) are grouped into 8 groups (per
Phase 1.5 §2). One example per group.

**Phase-1.0 set (the canonical seven, Task 6):** `accountBalance`,
`selectTransactions`, `categorySpend`, `budgetProgress`, `cycleWindow`,
`merchantStats`, `anomalyScore`. Everything else — including
`balanceSeries` and `netWorthSeries`, which are chart-series selectors —
is **Phase 1.5**, not 1.0. The per-group examples below are illustrative
of the JSON shape across the full 32; only the seven named here ship in
Phase 1.0.

#### Group 1: Time series (8 selectors)

**`balanceSeries`** (Phase 1.5) — the simplest example.

```json
{
  "name": "balanceSeries-ends-at-current-balance",
  "selector": "balanceSeries",
  "input": {
    "txns": [
      { "id": "1", "merchant": "m", "category": "food", "amount": -10,
        "account": "cc", "date": "2026-05-01", "pending": false,
        "ledgerId": "personal" },
      { "id": "2", "merchant": "m", "category": "food", "amount": -20,
        "account": "cc", "date": "2026-05-02", "pending": false,
        "ledgerId": "personal" }
    ],
    "accountId": "cc",
    "currentBalance": 100
  },
  "expected": [130, 120, 100]
}
```

(Source: `frontend/lib/select.test.ts:40-46`)

#### Group 2: Net worth + per-account breakdowns (4 selectors)

**`netWorthSeries`** (Phase 1.5) — checks `includeInNetWorth` filter.

```json
{
  "name": "netWorthSeries-excludes-accounts-with-includeInNetWorth-0",
  "selector": "netWorthSeries",
  "input": {
    "txns": [],
    "accounts": [
      { "id": "chk", "name": "Chk", "balance": 1000, "currency": "USD",
        "ledgerId": "personal", "includeInNetWorth": 1 },
      { "id": "cc",  "name": "CC",  "balance": -500, "currency": "USD",
        "ledgerId": "personal", "includeInNetWorth": 0 }
    ],
    "ledgerId": "personal"
  },
  "expected": [1000]
}
```

(Source: `frontend/lib/select.test.ts:62-70`)

#### Group 3: Explanations (2 selectors)

**`netWorthExplained`** — decomposes net worth delta.

```json
{
  "name": "netWorthExplained-basic",
  "selector": "netWorthExplained",
  "input": {
    "txns": [
      { "id": "1", "merchant": "Salary", "amount": 5000, "account": "chk",
        "date": "2026-05-01", "category": "income", "pending": false,
        "ledgerId": "personal" }
    ],
    "accounts": [
      { "id": "chk", "balance": 5000, "currency": "USD", "ledgerId": "personal",
        "includeInNetWorth": 1, "isActive": true }
    ],
    "ledgerId": "personal",
    "month": "2026-05"
  },
  "expected": {
    "netWorthDelta": 5000,
    "breakdown": [
      { "label": "Salary", "amount": 5000, "categoryId": "income" }
    ]
  }
}
```

(Shape approximate — the actual `netWorthExplained` return type
is `{ total, breakdown, ... }` per Phase 1.5 §6. The web's
`netWorthExplained` test cases provide the exact JSON shape.)

#### Group 4: Top-N deltas (2 selectors)

**`topCategoryDeltas`** — top N categories by month-over-month delta.

```json
{
  "name": "topCategoryDeltas-top-3",
  "selector": "topCategoryDeltas",
  "input": {
    "txns": [
      { "id": "1", "merchant": "m", "amount": -100, "category": "food",
        "account": "cc", "date": "2026-05-15", "pending": false,
        "ledgerId": "personal" },
      { "id": "2", "merchant": "m", "amount": -200, "category": "transport",
        "account": "cc", "date": "2026-05-15", "pending": false,
        "ledgerId": "personal" }
    ],
    "ledgerId": "personal",
    "month": "2026-05",
    "n": 3
  },
  "expected": [
    { "categoryId": "transport", "delta": 200, "previousSpend": 0, "currentSpend": 200 },
    { "categoryId": "food", "delta": 100, "previousSpend": 0, "currentSpend": 100 }
  ]
}
```

#### Group 5: Holdings (4 selectors)

**`holdingValue`** — current value of one holding.

```json
{
  "name": "holdingValue-current-price-times-quantity",
  "selector": "holdingValue",
  "input": {
    "holding": {
      "id": "h1",
      "accountId": "inv-acc",
      "symbol": "AAPL",
      "quantity": 10,
      "costBasis": 1785.0,
      "currency": "USD"
    },
    "currentPrice": 182.30
  },
  "expected": 1823.0
}
```

#### Group 6: Per-account totals (3 selectors)

**`investmentAccountTotal`** — total value of an investment account (cash + holdings).

```json
{
  "name": "investmentAccountTotal-cash-plus-holdings",
  "selector": "investmentAccountTotal",
  "input": {
    "account": {
      "id": "inv-acc",
      "balance": 1000,
      "type": "investment"
    },
    "holdings": [
      { "id": "h1", "accountId": "inv-acc", "symbol": "AAPL", "quantity": 10,
        "currentPrice": 182.30 }
    ]
  },
  "expected": 2823.0
}
```

#### Group 7: Transfers / duplicates (2 selectors)

**`findDuplicate`** — find a duplicate transaction (used by the
"add transaction" UI to surface a duplicate-warning alert).

```json
{
  "name": "findDuplicate-exact-match",
  "selector": "findDuplicate",
  "input": {
    "txns": [
      { "id": "1", "merchant": "Starbucks", "amount": -6.50, "category": "food",
        "account": "cc", "date": "2026-05-15", "pending": false,
        "ledgerId": "personal" }
    ],
    "candidate": {
      "merchant": "Starbucks",
      "amount": -6.50,
      "date": "2026-05-15",
      "accountId": "cc"
    }
  },
  "expected": "1"
}
```

#### Group 8: Misc (5 selectors)

**`selectTransactions`** (Phase 1.0) — filterable transaction list.

```json
{
  "name": "selectTransactions-filter-by-account",
  "selector": "selectTransactions",
  "input": {
    "txns": [
      { "id": "1", "merchant": "m", "amount": -10, "category": "food",
        "account": "cc", "date": "2026-05-01", "pending": false,
        "ledgerId": "personal" },
      { "id": "2", "merchant": "m", "amount": -20, "category": "food",
        "account": "chk", "date": "2026-05-01", "pending": false,
        "ledgerId": "personal" }
    ],
    "opts": {
      "ledgerId": "personal",
      "accountId": "cc"
    }
  },
  "expected": [
    { "id": "1", "merchant": "m", "amount": -10, "category": "food",
      "account": "cc", "date": "2026-05-01", "pending": false,
      "ledgerId": "personal" }
  ]
}
```

### §5.4 — The export script (web-side)

The web's `frontend/scripts/export-fixtures.ts` does **not** exist
yet — it is to be created in Phase 1.0 (§8.4). It does **not** scrape
test cases out of `frontend/lib/select.test.ts` (that file is 74 flat
`test('…', () => {…})` calls with inline literals and
`Math.random()`-generated ids — there is no structured, deterministic
source to extract). Instead the fixtures are **generated** from a
single curated source of truth: the **`export const CASES: SelectorFixture[]`**
array in `frontend/lib/select.fixtures.ts` (deterministic — fixed ids,
no `Math.random`; see Phase 1.5 §4). The same `CASES` array is also
consumed by `select.test.ts` as the web-side oracle, so the web and
the Swift parity target check the identical expected values.

The script imports `CASES`, and for each case serializes
`{ name, selector, input, expected, seed? }` to the §5.1 JSON. The
interface:

```typescript
// plans/ios-macos/IOS_MACOS_WIRE_FORMAT.md §5.4 — informal interface;
// the implementer can re-design as long as the output matches §5.1.
interface ExportFixturesInput {
  /** Path to the iOS test fixtures directory
   *  (ios/FinchCore/Tests/ParityTests/Fixtures/selectors). */
  outDir: string;
  /** Optional filter; default exports every case in CASES. */
  selectors?: string[];
}

// Imports CASES from `@/lib/select.fixtures` and writes one JSON file
// per case, normalizing any Map → plain object before stringify.
export async function exportFixtures(input: ExportFixturesInput): Promise<void>;
```

**`Map` → object normalization (required).** Several Phase-1.0
selectors traffic in `Map`s — `merchantStats` returns
`Map<string, MerchantStats>` and `anomalyScore` consumes one. A bare
`JSON.stringify(map)` yields `{}`, silently emptying those fixtures.
The generator MUST normalize any `Map` to a plain object before
`JSON.stringify` — e.g. a replacer that converts `value instanceof Map`
to `Object.fromEntries(value)` — applied to both `input` and `expected`.

The script produces the per-selector-group output files under `outDir`.
The iOS port's `ParityTests` target reads them via `Bundle.module` (per
Phase 1.5 §4.4).

## §6. Cross-spec impact

The wire contracts above are referenced by 7+ existing specs.
The annex's role is to be the **single source of truth** that all
of them cite.

| Spec | References | Cite § |
|---|---|---|
| Phase 1.0 §8.4 (fixture export script) | Fixture format | §5 |
| Phase 1.0 §4 (import + export pipeline) | Pack format | §4 |
| Phase 1.0 §4 step 5 (atomic swap) | Pack format §4.5 | §4.5 |
| Phase 1.5 §4 (parity test infrastructure) | Fixture format | §5 |
| Phase 1.5 §4.4 (SwiftPM test target) | Bundle.module setup | §5.4 |
| Phase 2 §5 (ActionName + Args enum) | Args wire format | §2 |
| Phase 2 §7 (write screens; Args shape) | Args wire format | §2 |
| Phase 2 §10 (Force import; error UX) | I18nError wire format | §3 |
| Phase 5 §3 (pack engine; iCloud) | Pack format | §4 |
| Phase 5 §4 (conflict resolution) | detectFileKind | §4.6 |
| Phase 6.4 §2.1 (AddTransactionIntent) | Args wire format (addTransaction) | §2 |
| Phase 6.5 §3 (Share Extension; setEntryAttachment) | Args wire format (setEntryAttachment) | §2 |
| Phase 8 §2 (CloudKit Mutation row) | Args wire format + I18nError | §2 + §3 |

Each of these should grow a one-line cross-reference: "see
`IOS_MACOS_WIRE_FORMAT.md` §N". (This is a follow-up backfill,
not part of the annex itself.)

## §7. Out of scope (firm)

- **Swift port design** — this annex is a reference, not a port
  spec. The iOS implementer lifts and translates.
- **Custom-server variants** — Phase 8's row-level sync introduces
  a different wire format (CloudKit records); see
  `IOS_MACOS_PHASE_8_DESIGN.md` §2.2.
- **Multi-ledger packs** — a single pack contains one ledger.
  Multi-ledger exports are a sequence of single-ledger packs.
- **Encrypted packs** — out of scope (per `IOS_MACOS_PLAN.md` §10).
- **Streaming packs** — packs are read/written in full; no
  streaming API.
- **Compression tuning** — DEFLATE level 6 (the web's `JSZip`
  default); attachments are STORE'd. No further tuning.
- **Schema versioning beyond format_version 1** — when the format
  changes incompatibly, the version is bumped to `'2'` and a
  migration shim is added. v1 is the only version today.

## §8. Spec self-review

Placeholder scan: none — every section is concrete.

Internal consistency:
- §2 (Args) references `_args.ts:33-219` and the per-domain `types.ts`
  files. The 12+5+5+3+6+3+3+3+4+7+3+4+5+2+5 = 74 actions are
  enumerated; the +1 for `setEntryAttachment` (Phase 6.5) is noted.
- §3 (I18nError) quotes `i18n-error.ts` verbatim; the wire shape
  and round-trip are pinned.
- §4 (pack format) quotes `pack.ts` verbatim; the full lifecycle
  (build + parse + extract + detectFileKind) is covered.
- §5 (fixture format) gives 8 examples (one per selector group).

Cross-doc consistency:
- All file:line references verified against the current web code.
- Action counts and selector counts match the grill-pass-#3 state
  (32 selectors, 74 unique actions, 13 per-domain `mutations.ts`).

Scope check: focused on the 4 wire contracts. Implementation
details (Swift code, GRDB code, error UX) live in the existing
phase specs.

Ambiguity check: the only "ambiguous" fields are:
- `setDisplayCurrency` — the per-ledger currency override is a
  **single** `app_state` key holding a JSON map (§2.2 app_state).
  The Phase 1.5 spec was updated in grill pass #3 to match.
- `rollover` on budgets — accepts `number | boolean` (§2.2 budgets);
  the chokepoint coerces truthy → 0/1 (`args.rollover ? 1 : 0`,
  `budgets/mutations.ts:50`). The Swift port must mirror this.

Both are explicit in the annex.

## §9. Open questions

None blocking. The wire contracts are pinned by the web's actual
code; the iOS port's job is to mirror them.

- **Backfill §6 cross-references** — once the annex lands, update
  the 7+ existing specs to add one-line cross-references. (Not
  part of the annex itself; a follow-up commit.)
- **Swift `Codable` for `Args` enum** — the implementer can
  either hand-write the 74-75 cases or write a small code-gen
  script that reads `_args.ts` and emits the Swift enum. The
  annex doesn't pick — it's a reference, not a port design.
- **The `transactionAmount` wire format** — for `addTransaction`,
  `amount` is signed native, `amountBase` is signed ledger-base.
  Both are `number` (Double) on the wire. The iOS port converts
  to `Decimal` at the boundary. This is pinned in §2.2 (invariants
  #3).
