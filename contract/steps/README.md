# Contract steps

Each step is a folder named by its version without punctuation
(`2027-01-10T00:00:00Z` → `20270110T000000Z`), applied to a ledger when its
version is above the ledger's `contract_version` (design §5).

```
<YYYYMMDDTHHMMSSZ>/
  step.json            { "version", "min_reader_version", "kind": "sql" | "paired",
                         "foreign_keys_off", "legacy_alter_table", "summary",
                         "changes_counts": [] }
  up.sql               kind "sql": one multi-statement string. No PRAGMA, nothing
                       that depends on the clock or chance.
  README.md            kind "paired": the spec both halves follow (required)
  fixture/before.sql   required for "paired", recommended for "sql"
```

A paired step's halves are `frontend/lib/db/contract-steps/<folder>.ts`,
registered in `frontend/lib/db/contract-steps/index.ts`, and FinchCore's
`ContractPairedSteps.registry`. They take `now` and the instance id as
parameters and catch no error.

`changes_counts` (optional, default none) lists the §6.6 counts the step may
change: a table name for its row count, `<table>.<column>` for its non-null
values (the keys are `CONTRACT_COUNT_KEYS` in `frontend/lib/db/core/contract-shape.ts`).

Every step must pass the per-step harness on every era (design §5.1.1): after
it, each era's shape is `shapeAt(version)`, every count it doesn't declare is
unchanged, the re-derive runs, and a recovery changes nothing. A paired step's
`fixture/before.sql` is run by both halves too, and must give its
`fixture/after.dump` (written by `frontend/scripts/write-contract-fixtures.ts`).

The first step is the baseline upgrade B, `20261216T000000Z/`.
