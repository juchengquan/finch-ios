# Step 6, the timeline (`2026-12-17T00:00:00Z`)

The contract step the overwrite warning reads
(plans/2026-12-15-contract-and-versions-design.md §7.1, §7.6). It raises the
floor to itself: an older build would never count a change, renew
`instance_id` on import or carry the lineage forward, so the warning would
silently stop protecting anything.

Two halves follow this text:
`frontend/lib/db/contract-steps/20261217T000000Z.ts` and
`ios/FinchCore/Sources/FinchCore/Storage/ContractSteps/Step20261217T000000Z.swift`.
The era harness proves them byte-equal on every era, on both post-frozen states,
and on `fixture/before.sql` (whose dump after the step is `fixture/after.dump`).

## Pragmas

None: it only adds columns to `db_metadata` and writes its one row.

## The order, in the runner's one transaction

1. Add to `db_metadata`, in this order, each only where `PRAGMA table_info`
   lacks it:
   `instance_id TEXT NOT NULL DEFAULT ''`,
   `change_count INTEGER NOT NULL DEFAULT 0`,
   `lineage TEXT NOT NULL DEFAULT '{}'`,
   `history_unknown INTEGER NOT NULL DEFAULT 0`.
2. `UPDATE db_metadata SET instance_id = :instanceId, change_count = 0,
   lineage = '{}', history_unknown = 1 WHERE id = 1`: a new timeline, and its
   history before this step can't be known, so the ledger's own next import
   warns, once.

A brand-new ledger never runs this step. It is made from `schema.sql`, which
has the four columns, and is stamped (S2) with a new `instance_id` and
`history_unknown = 0`.

## What the columns mean

- `instance_id`: this file's timeline. New on a fresh file, on every import or
  restore (on the staged copy, before the swap), and when a timeline is ended.
  An export never changes it.
- `change_count`: the user's changes on this timeline, from 0, never reset.
  Ambient writes (exchange-rate updates, auto-posting, the page-load
  `generateDueScheduled`, seeding, migrations, recovery) never count.
- `lineage`: canonical JSON `{"<instance_id>": count}`: for other timelines,
  how many of their changes this file contains. Count-0 entries are omitted. A
  count of 2^53 (9007199254740992) means that timeline ended and this file holds
  all of it.
- `history_unknown`: 1 only on a file that existed before this step. Read only
  when this file is the live side of an import's verdict; never copied, and
  never read from a pack.

## Known limitation: two files on one timeline

Decided on #887: documented, not mitigated (no host stamp). If a data folder is
duplicated outside finch, two files carry the same `instance_id` and can
diverge. That happens with an OS-level restore of a device backup (an iCloud or
Finder backup of the iPhone, a Time Machine restore on the Mac), a copied
`FINCH_DB_DIR`, a restored VM or container snapshot, or a second web server on
a copy of the data. The verdict then compares their counts as one history and
can say OK where edits would be lost. A lowered return on one of the copies
widens it: it records the shared timeline at the sentinel, which claims all of
it (design §7.1).
