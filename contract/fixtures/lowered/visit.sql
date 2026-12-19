-- An older finch's visit to a ledger at the baseline upgrade B
-- (plans/2026-12-15-contract-and-versions-design.md §2.6, §2.6.2). Applied to B's own
-- fixture after B (contract/steps/20261216T000000Z/fixture/before.sql, then B). Both apps
-- then run their live recovery with the harness's fixed now, and must give
-- visit.after.dump byte for byte (the web writes it: frontend/scripts/write-contract-fixtures.ts).
--
-- The re-stamp every older build does on open:
UPDATE db_metadata SET schema_version = '2026-10-19T00:00:00Z';
-- A trigger a later step renamed, brought back by old DDL: it would count postings twice.
CREATE TRIGGER tr_post_balance_old AFTER INSERT ON postings BEGIN
  UPDATE accounts SET current_balance = current_balance + NEW.amount WHERE id = NEW.account_id;
END;
-- A trigger with the shape's name and another body.
DROP TRIGGER tr_entry_fts_update;
CREATE TRIGGER tr_entry_fts_update AFTER UPDATE OF description ON entries BEGIN
  UPDATE entries_fts SET description = NEW.description WHERE id = NEW.id;
END;
-- An index of its own.
CREATE INDEX idx_old_build ON entries(date);
-- A table the shape doesn't have, with data: a brought-back-table problem, never dropped.
CREATE TABLE goals (id TEXT PRIMARY KEY, name TEXT);
INSERT INTO goals VALUES ('g1', 'Holiday');
-- What old code left wrong while those weren't right.
DELETE FROM entries_fts WHERE id = 'e3';
UPDATE accounts SET current_balance = current_balance + 1;
UPDATE entries SET pending_kind = NULL WHERE id = 'e5';
