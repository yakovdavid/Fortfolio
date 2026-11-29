-- Phase 3a acceptance tests. Run on a scratch PostgreSQL 15+ after:
--   tests/00_supabase_stub.sql, 01, 02, 03, 04, 05, 06.   TEST ONLY - never on Supabase.
\set ON_ERROR_STOP 1
\set QUIET 1
create or replace function pg_temp.assert(cond boolean, label text) returns void language plpgsql as $$
begin
  if cond is not true then raise exception 'FAIL: %', label; end if;
  raise notice 'PASS: %', label;
end $$;
create or replace function pg_temp.expect_error(stmt text, prefix text, label text) returns void language plpgsql as $$
begin
  execute stmt;
  raise exception 'FAIL: % (statement succeeded)', label;
exception
  when insufficient_privilege or check_violation then
    if sqlerrm like prefix || '%' then raise notice 'PASS: %', label;
    else raise exception 'FAIL: % (got: %)', label, sqlerrm; end if;
end $$;

-- ---------- Data (as owner = service role equivalent) ----------
-- FULL: 504 sessions 1..504 (newest = 504). PART: 10 sessions. FICO: real closes.
insert into daily_closes (symbol, session_date, close)
select 'FULL', date '2024-01-01' + g, g from generate_series(1, 504) g;
insert into daily_closes (symbol, session_date, close)
select 'FULL', date '2023-01-01' + g, 9999 from generate_series(1, 5) g;   -- older than the window
insert into daily_closes (symbol, session_date, close)
select 'PART', date '2026-01-01' + g, 100 + g from generate_series(1, 10) g;
insert into daily_closes (symbol, session_date, close) values
  ('FICO', '2026-11-20', 694.31), ('FICO', '2026-11-23', 723.35), ('FICO', '2026-11-24', 703.33),
  ('FICO', '2026-11-25', 699.81), ('FICO', '2026-11-27', 708.57);

-- ---------- View math ----------
select pg_temp.assert((select last_close = 504 and sessions_504 = 504 from symbol_price_stats where symbol = 'FULL'),
  'last close and 504-session window ignore older rows');
-- 1..504: mean 252.5, population stddev sqrt((504^2-1)/12) = 145.4917; Z = (504-252.5)/145.4917 = 1.7286
select pg_temp.assert((select mean_504 = 252.5 and abs(stddev_504 - 145.4917) < 0.001
                               and abs(z_score_504 - 1.7286) < 0.0005 from symbol_price_stats where symbol = 'FULL'),
  'Z-Score over 504 sessions (stddev_pop)');
select pg_temp.assert((select high_close_252 = 504 from symbol_price_stats where symbol = 'FULL'),
  '252-session close high');
select pg_temp.assert((select z_score_504 is null and sessions_504 = 10 from symbol_price_stats where symbol = 'PART'),
  'partial window -> Z-Score unknown (null)');
select pg_temp.assert((select last_session_date = '2026-11-27' and last_close = 708.57 and high_close_252 = 723.35
                       from symbol_price_stats where symbol = 'FICO'),
  'FICO real closes: last 708.57, high 723.35');

-- ---------- Constraints ----------
select pg_temp.expect_error($$insert into daily_closes (symbol, session_date, close) values ('X', '2026-01-01', 0)$$,
  'new row for relation "daily_closes" violates check constraint', 'close must be > 0');
select pg_temp.expect_error($$insert into fundamentals (symbol, status) values ('X', 'MAYBE')$$,
  'new row for relation "fundamentals" violates check constraint', 'fundamentals status whitelist');

insert into fundamentals (symbol, roic_ttm_pct, status) values ('CNI', 8.888, 'OK'),
                                                              ('5127527.TA', null, 'NOT_COVERED');

-- ---------- Access: authenticated reads, never writes ----------
set role authenticated;
select pg_temp.assert((select count(*) = 2 from fundamentals), 'authenticated can read fundamentals');
select pg_temp.assert((select count(*) = 3 from symbol_price_stats), 'authenticated can read price stats');
select pg_temp.expect_error($$insert into daily_closes (symbol, session_date, close) values ('FICO', '2026-11-30', 1)$$,
  'permission denied', 'authenticated cannot insert closes');
select pg_temp.expect_error($$update fundamentals set roic_ttm_pct = 99 where symbol = 'CNI'$$,
  'permission denied', 'authenticated cannot update fundamentals');
select pg_temp.expect_error($$delete from daily_closes$$, 'permission denied', 'authenticated cannot delete closes');
reset role;

set role anon;
select pg_temp.expect_error($$select * from fundamentals$$, 'permission denied', 'anon cannot read fundamentals');
select pg_temp.expect_error($$select * from symbol_price_stats$$, 'permission denied', 'anon cannot read price stats');
reset role;

\echo 'Phase 3a tests: ALL PASS'
