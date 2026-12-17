-- Phase 4g acceptance tests (CR-013 earnings-proximity warning). Run on a
-- scratch PostgreSQL 15+ after tests/00_supabase_stub.sql, 01 ... 18.
-- TEST ONLY - never on Supabase. Warning only: nothing here may block or lock.
\set ON_ERROR_STOP 1
\set QUIET 1
create or replace function pg_temp.assert(cond boolean, label text) returns void language plpgsql as $$
begin
  if cond is not true then raise exception 'FAIL: %', label; end if;
  raise notice 'PASS: %', label;
end $$;
create or replace function pg_temp.act_as(u uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', u::text, false);
  execute 'set role authenticated';
end $$;
create or replace function pg_temp.expect_error(stmt text, prefix text, label text) returns void language plpgsql as $$
begin
  execute stmt;
  raise exception 'FAIL: % (statement succeeded)', label;
exception
  when raise_exception or insufficient_privilege or check_violation then
    if sqlerrm like prefix || '%' then raise notice 'PASS: %', label;
    else raise exception 'FAIL: % (got: %)', label, sqlerrm; end if;
end $$;
create or replace function pg_temp.st(p_symbol text, p_as_of date, p_window int default 10) returns jsonb language sql as $$
  select fn_earnings_status(p_symbol, p_as_of, p_window) $$;
create or replace function pg_temp.ep(p_ticker text) returns ui_earnings_proximity language sql as $$
  select * from ui_earnings_proximity where ticker = p_ticker and user_id = 'aaaaaaaa-0000-0000-0000-00000000000a' $$;
create or replace function pg_temp.finding(p_code text, p_ticker text) returns jsonb language sql as $$
  select f from jsonb_array_elements(fn_portfolio_review('aaaaaaaa-0000-0000-0000-00000000000a')->'findings') f
   where f->>'code' = p_code and f->>'ticker' = p_ticker $$;
create or replace function pg_temp.ny_today() returns date language sql as $$ select (now() at time zone 'America/New_York')::date $$;

-- ============ 1. Session counting (weekdays, holidays not modelled) ============
select pg_temp.assert(fn_weekdays_between('2026-11-27', '2026-12-09') = 8, 'ADBE: Fri 27.11 -> Wed 9.12 = 8 sessions');
select pg_temp.assert(fn_weekdays_between('2026-12-14', '2026-12-22') = 6, 'PAYX: Mon 14.12 -> Tue 22.12 = 6 sessions');
select pg_temp.assert(fn_weekdays_between('2026-12-14', '2026-12-17') = 3, 'ACN: Mon 14.12 -> Thu 17.12 = 3 sessions');
select pg_temp.assert(fn_weekdays_between('2026-12-17', '2026-12-17') = 0 and fn_weekdays_between('2026-12-18', '2026-12-17') = 0,
                      'same day or a past date = 0');

-- ============ 2. Status vectors (fixed dates) ============
insert into fundamentals (symbol, status, last_report_date, next_report_date) values
  ('ADBX', 'OK', '2026-09-11', '2026-12-09'),      -- ADBE case, seen on 27.11
  ('ECLX', 'OK', '2026-10-27', '2027-02-09'),      -- far away
  ('ACNX', 'OK', '2026-12-17', null),              -- reported today, next date not published yet
  ('ADB2', 'OK', '2026-12-09', '2027-03-11');      -- back-dated BUY on 27.11 looks at the 9.12 report
select pg_temp.assert(pg_temp.st('ADBX', '2026-11-27')->>'flag' = 'EARNINGS_SOON'
                      and (pg_temp.st('ADBX', '2026-11-27')->>'sessions')::int = 8
                      and pg_temp.st('ADBX', '2026-11-27')->>'report_date' = '2026-12-09',
                      'ADBE 27.11: report 9.12 in 8 sessions -> EARNINGS_SOON');
select pg_temp.assert(pg_temp.st('ADBX', '2026-11-27', 5)->>'flag' is null and (pg_temp.st('ADBX', '2026-11-27', 5)->>'sessions')::int = 8,
                      'window 5: same report, no warning (sessions still shown)');
select pg_temp.assert(pg_temp.st('ADBX', '2026-11-27', 0)->>'flag' is null and pg_temp.st('ADBX', '2026-11-27', 0)->>'report_date' is null,
                      'window 0 = off');
select pg_temp.assert(pg_temp.st('ECLX', '2026-12-14')->>'flag' is null and (pg_temp.st('ECLX', '2026-12-14')->>'sessions')::int > 10,
                      'ECL: report 9.2.2027 -> no warning');
select pg_temp.assert(pg_temp.st('ACNX', '2026-12-17')->>'flag' = 'EARNINGS_SOON' and (pg_temp.st('ACNX', '2026-12-17')->>'sessions')::int = 0,
                      'ACN reported today -> warning with 0 sessions');
select pg_temp.assert(pg_temp.st('ACNX', '2026-12-18')->>'flag' = 'EARNINGS_SOON',
                      'next day, no close after the report yet -> still warned');
insert into daily_closes (symbol, session_date, close) values ('ACNX', '2026-12-18', 250);
select pg_temp.assert(pg_temp.st('ACNX', '2026-12-18')->>'flag' = 'EARNINGS_DATE_UNKNOWN',
                      'after the first close past the report, no next date -> EARNINGS_DATE_UNKNOWN (info)');
select pg_temp.assert(pg_temp.st('ADB2', '2026-11-27')->>'report_date' = '2026-12-09'
                      and pg_temp.st('ADB2', '2026-11-27')->>'flag' = 'EARNINGS_SOON',
                      'back-dated date: the report that followed it is used');
select pg_temp.assert(pg_temp.st('NOPE', '2026-12-17')->>'flag' = 'EARNINGS_DATE_UNKNOWN', 'no fundamentals -> unknown, never a pass');

-- ============ Setup (today-relative dates) ============
insert into fx_rates values ('USD', 'ILS', 3.28, now());
insert into auth.users values ('aaaaaaaa-0000-0000-0000-00000000000a'), ('bbbbbbbb-0000-0000-0000-00000000000b');
insert into fundamentals (symbol, status, roic_ttm_pct, last_report_date, next_report_date) values
  ('AAA', 'OK', 30, pg_temp.ny_today() - 80, pg_temp.ny_today() + 1),
  ('BBB', 'OK', 30, pg_temp.ny_today() - 30, pg_temp.ny_today() + 60),
  ('CCC', 'OK', 30, pg_temp.ny_today() - 80, pg_temp.ny_today() + 1);
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select fn_apply_template('HYPER_QUALITY');
select fn_import_portfolio($json${"file_name": "a.xlsx", "holdings": [
  {"row": 2, "ticker": "VOO", "exchange": "ARCA", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 10, "avg_cost": 500, "purchase_date": "2024-01-10"},
  {"row": 3, "ticker": "AAA", "exchange": "NYSE", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 2, "avg_cost": 100, "purchase_date": "2025-01-10", "moat": "WIDE"},
  {"row": 4, "ticker": "BBB", "exchange": "NASDAQ", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 0, "moat": "NARROW"},
  {"row": 5, "ticker": "CCC", "exchange": "NYSE", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 1, "avg_cost": 100, "purchase_date": "2025-01-10", "moat": "NARROW", "is_legacy": true}],
  "cash": [{"row": 2, "currency": "USD", "amount": 20000}]}$json$::jsonb, false);

-- ============ 3. View ============
select pg_temp.assert((pg_temp.ep('AAA')).earnings_flag = 'EARNINGS_SOON' and (pg_temp.ep('AAA')).is_held
                      and (pg_temp.ep('AAA')).window_sessions = 10, 'held AAA: report tomorrow -> EARNINGS_SOON');
select pg_temp.assert((pg_temp.ep('BBB')).earnings_flag is null and not (pg_temp.ep('BBB')).is_held,
                      'watchlist BBB: report in 60 days -> no warning');
select pg_temp.assert((select count(*) from ui_earnings_proximity where ticker = 'VOO') = 0, 'Core ETF is not in the view');

-- ============ 4. Review and cash plan (information only) ============
select pg_temp.assert(pg_temp.finding('EARNINGS_SOON', 'AAA')->>'level' = 'INFO', 'AAA: EARNINGS_SOON finding, level INFO');
select pg_temp.assert(pg_temp.finding('EARNINGS_SOON', 'CCC') is null, 'Legacy CCC: no finding (adding is closed anyway)');
select pg_temp.assert(pg_temp.finding('EARNINGS_SOON', 'BBB') is null, 'BBB: no finding');
select pg_temp.assert((select h->>'earnings_flag' from jsonb_array_elements(fn_portfolio_review('aaaaaaaa-0000-0000-0000-00000000000a')->'layers') l,
                              jsonb_array_elements(l->'holdings') h where h->>'ticker' = 'AAA') = 'EARNINGS_SOON',
                      'holdings carry earnings_flag');
select pg_temp.assert((select m.buy_lock is distinct from 'EARNINGS_SOON' and not ('EARNINGS_SOON' = any(coalesce(m.active_alerts, '{}')))
                         from ui_pipeline_metrics m where m.ticker = 'AAA'), 'never a lock: buy_lock and alerts untouched');
select pg_temp.assert(fn_attach_earnings('aaaaaaaa-0000-0000-0000-00000000000a', '[{"ticker": "AAA"}, {"ticker": "BBB"}]'::jsonb)
                        = jsonb_build_array(jsonb_build_object('ticker', 'AAA', 'earnings',
                            jsonb_build_object('flag', 'EARNINGS_SOON', 'report_date', pg_temp.ny_today() + 1,
                                               'sessions', fn_weekdays_between(pg_temp.ny_today(), pg_temp.ny_today() + 1))),
                          jsonb_build_object('ticker', 'BBB')),
                      'cash plan helper: the flagged name gets an earnings object, nothing is removed');
select pg_temp.assert(fn_cash_plan('aaaaaaaa-0000-0000-0000-00000000000a') ? 'verdict', 'cash plan still runs');

-- ============ 5. Setting ============
select pg_temp.expect_error($$select fn_set_rule_setting('EARNINGS_WINDOW_SESSIONS', 21)$$, 'OUT_OF_RANGE', 'above 20 rejected');
select pg_temp.expect_error($$select fn_set_rule_setting('EARNINGS_WINDOW_SESSIONS', 2.5)$$, 'OUT_OF_RANGE', 'whole sessions only');
select pg_temp.assert(not (fn_set_rule_setting('EARNINGS_WINDOW_SESSIONS', 0)->>'applied')::boolean
                      and (fn_set_rule_setting('EARNINGS_WINDOW_SESSIONS', 0)->'would_unlock'->0->>'ticker') = 'AAA',
                      'switching off needs confirmation and lists the warnings that disappear');
select pg_temp.assert((select earnings_window_sessions from user_settings) = 10, 'nothing changed without confirmation');
select pg_temp.assert((fn_set_rule_setting('EARNINGS_WINDOW_SESSIONS', 0, true)->>'applied')::boolean
                      and (pg_temp.ep('AAA')).earnings_flag is null, 'confirmed: off, AAA no longer warned');
select pg_temp.assert((fn_set_rule_setting('EARNINGS_WINDOW_SESSIONS', 12)->>'applied')::boolean
                      and (pg_temp.ep('AAA')).earnings_flag = 'EARNINGS_SOON', 'widening applies without confirmation');
select pg_temp.assert((select count(*) from rule_setting_changes where setting = 'EARNINGS_WINDOW_SESSIONS') = 2, 'both changes logged');
select fn_set_rule_setting('EARNINGS_WINDOW_SESSIONS', 10, true);

-- ============ 6. Every Quality BUY stores the status of its trade date ============
select fn_record_entry('BUY', p_ticker => 'AAA', p_units => 1, p_price => 100, p_fee => 7.5, p_override => 'test');
select pg_temp.assert((select earnings_flag = 'EARNINGS_SOON' and window_sessions = 10 and report_date = pg_temp.ny_today() + 1
                         from trade_earnings_flags t join portfolio_assets pa on pa.asset_id = t.asset_id where pa.ticker = 'AAA'),
                      'BUY AAA recorded (never blocked) with EARNINGS_SOON stored');
select fn_record_entry('BUY', p_ticker => 'BBB', p_units => 1, p_price => 100, p_fee => 7.5, p_override => 'test');
select pg_temp.assert((select earnings_flag = 'NONE' from trade_earnings_flags t join portfolio_assets pa on pa.asset_id = t.asset_id
                        where pa.ticker = 'BBB'), 'BUY BBB stored as NONE (for before/after comparisons)');
select fn_record_entry('BUY', p_ticker => 'VOO', p_units => 1, p_price => 500, p_fee => 7.5);
select pg_temp.assert((select count(*) from trade_earnings_flags) = 2, 'Core BUY is not logged here');
select pg_temp.expect_error($$update trade_earnings_flags set earnings_flag = 'NONE'$$, 'permission denied', 'user cannot edit the log');
select pg_temp.expect_error($$insert into trade_earnings_flags (entry_id, user_id, asset_id, trade_date, earnings_flag, window_sessions)
                              select entry_id, user_id, asset_id, current_date, 'NONE', 10 from ops_log limit 1$$,
                            'permission denied', 'user cannot write the log directly');
reset role;
select pg_temp.expect_error($$update trade_earnings_flags set earnings_flag = 'NONE'$$, 'APPEND_ONLY_VIOLATION', 'owner role cannot edit either');
select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
select pg_temp.assert((select count(*) from trade_earnings_flags) = 0 and (select count(*) from ui_earnings_proximity) = 0,
                      'another user sees nothing');
reset role;
select pg_temp.assert(true, 'END');
