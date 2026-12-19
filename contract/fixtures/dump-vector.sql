-- A small ledger-shaped database for the cross-engine dump test
-- (plans/2026-12-15-contract-and-versions-design.md §5.3). Both apps load it,
-- write the §5.3 dump, and compare with dump-vector.dump, which the web writes
-- (cd frontend && bun scripts/write-contract-fixtures.ts). It holds the values
-- that broke a JSON or host-number dump (§12.7, §12.11): 2^53+1, 0.1, 0.1+0.2,
-- -0.0, a '/' path, non-ASCII text, a blob and a NULL.
CREATE TABLE ledgers (id TEXT PRIMARY KEY, name TEXT NOT NULL, base_currency TEXT NOT NULL DEFAULT 'SGD');
CREATE TABLE tags (id TEXT PRIMARY KEY, ledger_id TEXT NOT NULL REFERENCES ledgers(id), name TEXT NOT NULL, color TEXT);
CREATE TABLE exchange_rates (date TEXT NOT NULL, currency TEXT NOT NULL, rate REAL NOT NULL, source TEXT, PRIMARY KEY (date, currency));
CREATE TABLE app_state (key TEXT PRIMARY KEY, value TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
CREATE TABLE entry_attachments (id TEXT PRIMARY KEY, rel_path TEXT NOT NULL, byte_size INTEGER NOT NULL, sha256 BLOB);
CREATE TABLE db_metadata (id INTEGER PRIMARY KEY CHECK (id = 1), app_name TEXT NOT NULL, schema_version TEXT NOT NULL,
  app_version TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, contract_version TEXT, min_reader_version TEXT);
CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
CREATE VIRTUAL TABLE entries_fts USING fts5(id UNINDEXED, description, notes, tokenize='unicode61 remove_diacritics 2');
CREATE INDEX idx_tags_ledger ON tags(ledger_id);
CREATE TRIGGER tr_tags_noop AFTER INSERT ON tags BEGIN SELECT 1; END;
INSERT INTO ledgers VALUES ('l2', 'Travel ✈', 'EUR'), ('l1', 'Main', 'SGD');
INSERT INTO tags VALUES ('t1', 'l1', 'Café 東京', NULL), ('t0', 'l1', 'plain', '#fff');
INSERT INTO exchange_rates VALUES ('1999-01-01', 'XTS', 0.1, 'v'), ('1999-01-01', 'XTA', 0.1 + 0.2, NULL), ('1999-01-02', 'XTS', -0.0, 'neg-zero'), ('1999-01-03', 'XTS', 1e300, 'large');
INSERT INTO app_state VALUES ('k', '{"path":"attachments/2026/a.jpg"}', 'c', 'u');
INSERT INTO entry_attachments VALUES ('a1', 'attachments/2026/a.jpg', 9007199254740993, x'00ff10'), ('a0', 'r', -9223372036854775808, NULL);
INSERT INTO db_metadata VALUES (1, 'finch', '2026-10-19T00:00:00Z', 'not dumped', 'not dumped', 'not dumped', NULL, NULL);
INSERT INTO grdb_migrations VALUES ('not dumped');
INSERT INTO entries_fts (id, description, notes) VALUES ('e2', 'Lunch', ''), ('e1', 'Café', 'attachments/2026/a.jpg');
