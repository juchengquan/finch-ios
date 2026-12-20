-- #935: the cached balance keeps the decimals of its account currency.
--
-- Before this step tr_post_balance rounded every account to the cent, so a
-- dinar account lost its fils one purchase at a time (#926 worked around it in
-- the app after each write). This replaces the rule, and recomputes the cache
-- once so a balance rounded to the cent before #926 is correct now.

DROP TRIGGER IF EXISTS tr_post_balance;

CREATE TRIGGER IF NOT EXISTS tr_post_balance AFTER INSERT ON postings
FOR EACH ROW WHEN NEW.account_id IS NOT NULL
  AND (SELECT status FROM entries WHERE id = NEW.entry_id) = 'confirmed'
BEGIN
  UPDATE accounts
     SET current_balance = ROUND(current_balance + NEW.amount, CASE WHEN currency IN ('BHD','IQD','JOD','KWD','LYD','OMR','TND') THEN 3 ELSE 2 END),
         updated_at = CURRENT_TIMESTAMP
   WHERE id = NEW.account_id;
END;

-- The balance statement of the recovery re-derive, run once here: every cached
-- balance from its confirmed postings, at the precision of the currency. It
-- changes values, not row counts (changes_counts stays empty).
UPDATE accounts SET current_balance = ROUND(COALESCE((
   SELECT SUM(p.amount) FROM postings p JOIN entries e ON e.id = p.entry_id
    WHERE p.account_id = accounts.id AND e.status = 'confirmed'), 0), CASE WHEN accounts.currency IN ('BHD','IQD','JOD','KWD','LYD','OMR','TND') THEN 3 ELSE 2 END);
