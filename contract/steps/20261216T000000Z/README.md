# Step B, the baseline upgrade (`2026-12-16T00:00:00Z`)

The first contract step (plans/2026-12-15-contract-and-versions-design.md §6).
It brings any ledger from before the contract (`contract_version` NULL, which is
every ledger made before this step) to exactly `shapeAt(B)`: `baseline.sql`
plus four `db_metadata` columns. The web's ledgers gain what iOS's already have
(`entries.group_id`, `entries.interledger_link_id`,
`scheduled_templates.start_time`, and `'interledger'` in the `entries.kind` and
`categories.system` CHECKs); an iOS ledger only gains the four columns.

Two halves follow this text:
`frontend/lib/db/contract-steps/20261216T000000Z.ts` and
`ios/FinchCore/Sources/FinchCore/Storage/ContractSteps/Step20261216T000000Z.swift`.
The era harness proves them byte-equal on every era, on both post-frozen states,
and on `fixture/before.sql` (whose dump after the step is `fixture/after.dump`).

## Pragmas (declared in step.json, set by the runner)

`foreign_keys` OFF **before** BEGIN, and `legacy_alter_table` ON. The rebuild
experiment (§6.3, §12.1) found no other safe combination: with foreign keys ON
the drop deletes every posting, tag link, receipt and refund link; with legacy
ALTER off the rename either aborts or leaves references dangling.

## The order, all in the runner's one transaction

0. Read the §6.6 counts. Refuse any column of `entries` or `categories` that is
   neither a baseline column nor one step 1 adds: the rebuild copies baseline
   columns only and would drop it silently. The error names it:
   `unknown column entries.<name>`.
1. Add, each only where `PRAGMA table_info` lacks it (a table the file lacks
   altogether is left to step 4, which creates it whole):
   `entries.group_id TEXT`, `entries.interledger_link_id TEXT`,
   `scheduled_templates.start_time TEXT`, `db_metadata.contract_version TEXT`,
   `db_metadata.min_reader_version TEXT`, `db_metadata.last_audit TEXT`,
   `db_metadata.lowered_pending INTEGER NOT NULL DEFAULT 0`.
2. If `entries` exists and its comment-stripped DDL's first
   `CHECK (kind IN (…))` lacks `'interledger'`: the baseline's `CREATE TABLE IF NOT EXISTS entries (` with
   only that head replaced by `CREATE TABLE entries_new (`; `INSERT INTO
   entries_new (<baseline columns>) SELECT <same> FROM entries`; `DROP TABLE
   entries`; `ALTER TABLE entries_new RENAME TO entries`.
3. The same for `categories`, on its `CHECK (system IN (…))`.
4. Converge: every baseline object (table, index, trigger, view; never an FTS
   shadow table) whose name the file lacks is created from its statement, tables
   first, then indexes, triggers and views, each group by name.
5. If step 2 ran, or step 4 created `entries_fts`: `DELETE FROM entries_fts`,
   then `INSERT INTO entries_fts (id, description, notes) SELECT id,
   COALESCE(description,''), COALESCE(notes,'') FROM entries`.
6. `pending_kind`: NULL on every non-pending row that has one; on every pending
   row with none, `'upcoming'` when `date > :today`, else `'due'`, where
   `:today` is the first ten characters of `now`.
7. The shape check: the file's fingerprint against the baseline plus step 1's
   columns, with the known extras (`known-extras.json`) allowed. Any difference
   fails the step, naming the object.
8. The count check: every §6.6 count is as it was in step 0, except
   `entries_fts`, which equals `entries` when step 5 ran.

The runner then checks for new foreign-key breakage and stamps B / B / B.
Nothing is ever dropped except the two tables the rebuild replaces.
