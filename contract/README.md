# contract/: the shared database format

Both finch apps read and write the same ledger file. This folder is the one
description of that file they both follow. The full design is
`plans/2026-12-15-contract-and-versions-design.md`; these are its rules, short.

| file | what it is |
|---|---|
| `schema.sql` | The DDL of a **brand-new** ledger, and nothing else. Every statement is `CREATE … IF NOT EXISTS`; no `PRAGMA`, no backticks. |
| `baseline.sql` | `schema.sql` as it stands when the first step (`B`, the baseline upgrade) merges, then **never edited**. Its sha256 is pinned in `versions.json`. Until that step exists the two files are identical. |
| `versions.json` | `frozen_version` (the last version before the contract), `baseline_version` (null until `B`), `baseline_sha256`. |
| `steps/<YYYYMMDDTHHMMSSZ>/` | One contract step each; see `steps/README.md`. The first is the baseline upgrade B (`20261216T000000Z`). |
| `known-extras.json` | Objects a ledger may carry beyond the shape, by name (design §6.5). |
| `pack-format.md` | The `.finch` pack format. |
| `fixtures/` | Test vectors both apps run, and the era corpus (`fixtures/eras/`). |
| `tools/generate.ts` | The generator. |

## The backup checksum

Both apps stamp `db_metadata.checksum` on export over a deterministic row dump
of the canonical tables and verify it on import. New exports cover all **18**
canonical tables, in this order:

`ledgers, account_groups, accounts, categories, counterparties, entries,
postings, entry_tags, entry_attachments, budgets, tags, scheduled_templates,
scheduled_splits, exchange_rates, app_state, holdings, rules, budget_groups`.

Packs exported before `holdings`, `rules` and `budget_groups` were added carry
the **frozen 15-table legacy order** — the first fifteen names above, ending
at `app_state`. New tables are always appended after `app_state`; never insert
into or reorder the list. Verification is version-aware and accepts **either**
digest: the 18-table one for new exports, or the legacy 15-table one for old
packs. Both engines implement the same lists and the same accept-either check.

## Change the schema

Never edit an app's copy. Edit `contract/`, then from the repo root:

```bash
bun contract/tools/generate.ts           # writes both generated copies
bun contract/tools/generate.ts --check   # what CI runs (the `guards` job, ci-local.sh)
```

It writes `contract/generated/Schema+Generated.swift` (carried into finch-ios by
`tools/sync-ios.ts`) and `frontend/lib/db/core/contract.generated.ts`. Each app
tests the hashes in its copy, so a hand edit fails. The generator builds its
step list from `steps/` and never reads its own output.

An existing ledger changes **only** through a step, and `schema.sql` must give
the shape `baseline.sql` plus every step gives (the generator checks).

Both apps create a new ledger from `schema.sql` (the web's `SCHEMA` is it, held
byte for byte by `contract-ddl-guard.test.ts`). An existing ledger goes through
its app's frozen list only while it has no `contract_version`, then through the
contract runner (web `lib/db/core/upgrade.ts`, iOS `Migrations.runAll`).

To run the upgrade on a copy of a real backup and see the row counts before and
after, the checks and the timing (the original is only read):

```bash
cd frontend && bun scripts/upgrade-copy.ts <backup>        # the web engine
cd ios && swift run contract-eras --upgrade-copy <backup>  # FinchCore, on this Mac
```

## The era corpus and the per-step harness

`fixtures/eras/` holds a ledger from every web schema version since the
double-entry cutover, each made by that version's own code, plus what each
app's frozen migrations make of it. Every step must keep the rules of design
§5.1.1 on every era, on both apps, and both apps' dumps must be byte-equal
(`fixtures/eras/manifest.json`). To regenerate:

```bash
cd frontend && bun scripts/make-contract-eras.ts        # only to add an era
cd ios && swift run contract-eras                        # the iOS post-frozen copies (macOS)
cd frontend && bun scripts/write-contract-fixtures.ts    # web post-frozen copies, dumps, manifest,
                                                         # and each paired step's fixture/after.dump
```

`swift run contract-eras --check` (post-merge CI and `ci-local.sh`) fails when
a committed iOS post-frozen copy is stale; `bun test lib` fails on everything
else.

## After split day

The generator runs only in `finch`: computing the shape hashes needs the web's
contract runner. `finch-ios` receives `contract/` and the generated
`Schema+Generated.swift` through the sync script, and runs only the hash tests.

The sync script also carries the fixtures only web code can make (the parity
and round-trip fixtures, the version-probe and era ledgers). Run it against a
`finch-ios` checkout and commit the result there:

```bash
bun contract/tools/sync-ios.ts <path to finch-ios>
bun contract/tools/sync-ios.ts <path to finch-ios> --status   # exit 1 if out of sync
```

It writes `contract/SYNCED.json` in the target: every synced path with its
sha256, and the finch commit they came from. `finch-ios`'s
`scripts/check-sync.py` (its `guards` CI job) fails on any local edit, so
change the source here, regenerate, and sync again.
