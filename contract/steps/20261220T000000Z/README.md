# The balance rule at the currency's own decimals (`2026-12-20T00:00:00Z`)

The contract step behind #935 (and the follow-up recorded on #926). It raises
the floor to itself: an older build's `tr_post_balance` still rounds every
account to the cent, so a file that has this step must not be opened by one.

## What it does

`contract/schema.sql` already creates `tr_post_balance` rounding
`current_balance + NEW.amount` to 2 decimals whatever the account's currency.
Since #926 the app worked around it: after each write that touched a 3-decimal
account it recomputed the balance from the postings. The database itself still
rounded a dinar balance to cents for any write the app did not follow up on.

`up.sql` drops and recreates the trigger so it rounds to the account currency's
own minor units, the same `CASE` the audit and the re-derive use
(`balanceDigitsSql('currency')` on the web, `Currencies.balanceDigitsSQL` on
iOS): 3 for BHD, IQD, JOD, KWD, LYD, OMR and TND, 2 otherwise. In the trigger's
`UPDATE accounts`, the unqualified `currency` is the account row being updated.
The trigger text is the one in `schema.sql`, so a new ledger and an upgraded one
have the same shape.

The trigger's `updated_at` is `CURRENT_TIMESTAMP`, not `datetime('now')`:
a SQL step may not contain a clock call (the generator refuses it), and both
give the same UTC `YYYY-MM-DD HH:MM:SS` text. `schema.sql` was changed the same
way so the shape matches.

## Recomputing the cached balances: yes

The step also runs the balance statement of the recovery re-derive once:
every `accounts.current_balance` from its confirmed postings at the currency's
precision. A ledger upgraded from before #926 can carry a dinar cache that is
still cent-rounded, and no write would necessarily touch it soon; the audit
would report `balance-drift` on it, and its next posting would build on the
wrong figure. This step is the one moment every account is visited.

`changes_counts` stays empty: the statement changes values, not rows, and
`current_balance` is not one of the §6.6 counts. The per-step harness passes on
every era with the statement in place (shape, counts, re-derive, and recovery
no-op: it is the re-derive's own statement, so a re-derive after it changes
nothing). `minor-unit-storage.test.ts` pins that a cent-rounded cache comes back
to the fils and that the recreated trigger keeps them afterwards.

## Pragmas

None: it replaces one trigger and updates one column.
