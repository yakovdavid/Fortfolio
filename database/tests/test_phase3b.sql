-- Phase 3b acceptance tests. Run on a scratch PostgreSQL 15+ after:
--   tests/00_supabase_stub.sql, 01 ... 07.   TEST ONLY - never on Supabase.
-- Spec test vectors (R3): FICO peak 706.50 -> trigger 600.53; intact at 590.00
-- -> step 501.50; intact at 500.00 -> step 425.00. Report 2026-11-04 ->
-- sessions 11-05, 11-06, 11-09 -> audit due on the 2026-11-09 close.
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
  when raise_exception or check_violation or insufficient_privilege then
    if sqlerrm like prefix || '%' then raise notice 'PASS: %', label;
    else raise exception 'FAIL: % (got: %)', label, sqlerrm; end if;
end $$;
create or replace function pg_temp.rp(p_ticker text) returns risk_profiles language sql as $$
  select rp.* from risk_profiles rp join portfolio_assets pa using (asset_id) where pa.ticker = p_ticker $$;
create or replace function pg_temp.aid(p_ticker text) returns uuid language sql as $$
  select asset_id from portfolio_assets where ticker = p_ticker $$;
create or replace function pg_temp.close(p_symbol text, p_date date, p_close numeric) returns void language sql as $$
  insert into daily_closes (symbol, session_date, close) values (p_symbol, p_date, p_close) $$;
create or replace function pg_temp.run(p_ticker text) returns jsonb language sql as $$
  select fn_quality_daily((select asset_id from portfolio_assets where ticker = p_ticker)) $$;

insert into fx_rates values ('USD', 'ILS', 3.7, now());
insert into auth.users values ('aaaaaaaa-0000-0000-0000-00000000000a'), ('bbbbbbbb-0000-0000-0000-00000000000b');

-- ============ User A: Tactical (funded Satellite layer) ============
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
begin;
insert into allocation_layers (user_id, layer_code, display_name, target_weight_pct, trailing_stop_pct, audit_drawdown_pct) values
  (auth.uid(), 'CORE', 'Core', 70, null, null),
  (auth.uid(), 'SATELLITE', 'Satellite', 20, 12, null),
  (auth.uid(), 'QUALITY', 'Quality', 10, null, 15);
commit;
insert into ops_log (user_id, transaction_type, asset_symbol, total_amount, currency) values (auth.uid(), 'DEPOSIT', 'USD', 1000000, 'USD');
insert into portfolio_assets (user_id, ticker, exchange, layer_code, currency, asset_type, moat) values
  (auth.uid(), 'FICO', 'NYSE', 'QUALITY', 'USD', 'STOCK', 'NARROW'),
  (auth.uid(), 'ERN',  'NYSE', 'QUALITY', 'USD', 'STOCK', 'WIDE'),
  (auth.uid(), 'RISE', 'NYSE', 'QUALITY', 'USD', 'STOCK', 'WIDE');
reset role;
update portfolio_assets set current_price = 700, high_52w = 750, price_updated_at = now() where ticker in ('FICO', 'ERN', 'RISE');
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
insert into ops_log (user_id, executed_at, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency)
  select auth.uid(), '2026-10-01 15:00+00', 'BUY', 'FICO', asset_id, 1, 700, 700, 'USD' from portfolio_assets where ticker = 'FICO';
insert into ops_log (user_id, executed_at, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency)
  select auth.uid(), '2026-10-01 15:00+00', 'BUY', 'ERN', asset_id, 1, 100, 100, 'USD' from portfolio_assets where ticker = 'ERN';
reset role;

select pg_temp.assert((select template = 'TACTICAL' and roic_floor_pct = 8 and not capital_light_required
                       from fn_quality_template('aaaaaaaa-0000-0000-0000-00000000000a')),
  'template: funded Satellite layer -> Tactical (ROIC > 8%, no Capital Light)');

-- ============ R3 drawdown / step / re-arm (FICO vectors) ============
select pg_temp.close('FICO', '2026-10-01', 700);
select pg_temp.assert((pg_temp.run('FICO') ->> 'peak')::numeric = 700, 'init: peak = max(close since entry, entry price) = 700');
select pg_temp.assert((pg_temp.run('FICO') ->> 'skipped') = 'UP_TO_DATE', 'idempotent: same session is not processed twice');

select pg_temp.close('FICO', '2026-10-02', 706.50);
select pg_temp.close('FICO', '2026-10-05', 650);
select pg_temp.close('FICO', '2026-10-06', 600.53);
select pg_temp.assert((pg_temp.run('FICO') ->> 'sessions_processed')::int = 3, 'catch-up: three new sessions processed in order');
select pg_temp.assert(((pg_temp.rp('FICO')).quality_peak_since_entry = 706.50 and not (pg_temp.rp('FICO')).audit_latched),
  'peak 706.50; close 600.53 is above the 600.525 line -> no audit');
select pg_temp.assert((select audit_trigger_level = 600.525 and defense_status = 'HOLD'
                       from ui_pipeline_metrics where ticker = 'FICO'),
  'view: audit trigger level 600.525 (spec 600.53), status HOLD');

select pg_temp.close('FICO', '2026-10-07', 600.52);
select pg_temp.run('FICO');
select pg_temp.assert(((pg_temp.rp('FICO')).audit_latched and (pg_temp.rp('FICO')).audit_reason = 'DRAWDOWN'
                       and (pg_temp.rp('FICO')).audit_triggered_session = '2026-10-07'),
  'DRAWDOWN: close 600.52 <= peak x 0.85 -> AUDIT latched');
select pg_temp.assert((select defense_status = 'FUNDAMENTAL_AUDIT_REQUIRED' and audit_reason = 'DRAWDOWN'
                              and 'FUNDAMENTAL_AUDIT_REQUIRED' = any(active_alerts)
                       from ui_pipeline_metrics where ticker = 'FICO'),
  'view: FUNDAMENTAL_AUDIT_REQUIRED from the latch');

select pg_temp.close('FICO', '2026-10-08', 690);
select pg_temp.close('FICO', '2026-10-09', 590);
select pg_temp.run('FICO');
select pg_temp.assert((pg_temp.rp('FICO')).audit_latched, 'latch survives a price recovery (never cleared by price)');

-- Mark audited
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.expect_error($$select fn_mark_quality_audit(pg_temp.aid('FICO'), 'MAYBE')$$, 'INVALID_OUTCOME', 'outcome whitelist');
select fn_mark_quality_audit(pg_temp.aid('FICO'), 'THESIS_INTACT', 'Moat intact, cyclical dip');
reset role;
select set_config('request.jwt.claim.sub', '', false);
select pg_temp.assert(((pg_temp.rp('FICO')).next_audit_level = 501.50 and not (pg_temp.rp('FICO')).audit_latched
                       and not (pg_temp.rp('FICO')).drawdown_armed),
  'intact at 590.00 -> step 501.50, latch cleared, line disarmed');
select pg_temp.assert((select count(*) = 1 from quality_audits where outcome = 'THESIS_INTACT' and close_at_mark = 590
                       and trigger_reason = 'DRAWDOWN' and next_audit_level = 501.50 and peak_at_mark = 706.50),
  'audit log row written (outcome, reason, close, peak, step)');
select pg_temp.expect_error($$select fn_mark_quality_audit(pg_temp.aid('FICO'), 'THESIS_INTACT')$$, 'NOT_AUTHENTICATED',
  'marking needs a signed-in user');

select pg_temp.close('FICO', '2026-10-12', 560);
select pg_temp.run('FICO');
select pg_temp.assert(not (pg_temp.rp('FICO')).audit_latched, 'below the line but above the step -> no new audit');

select pg_temp.close('FICO', '2026-10-13', 500);
select pg_temp.run('FICO');
select pg_temp.assert(((pg_temp.rp('FICO')).audit_latched and (pg_temp.rp('FICO')).audit_reason = 'STEP'),
  'STEP: close 500 <= 501.50 -> AUDIT');
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select fn_mark_quality_audit(pg_temp.aid('FICO'), 'THESIS_INTACT');
reset role;
select pg_temp.assert((pg_temp.rp('FICO')).next_audit_level = 425.00, 'intact at 500.00 -> step 425.00');

select pg_temp.close('FICO', '2026-10-14', 610);
select pg_temp.run('FICO');
select pg_temp.assert(((pg_temp.rp('FICO')).drawdown_armed and (pg_temp.rp('FICO')).next_audit_level is null
                       and not (pg_temp.rp('FICO')).audit_latched),
  're-arm: close 610 back above 600.525 cancels the step');

select pg_temp.close('FICO', '2026-10-15', 600);
select pg_temp.run('FICO');
select pg_temp.assert(((pg_temp.rp('FICO')).audit_latched and (pg_temp.rp('FICO')).audit_reason = 'DRAWDOWN'),
  'after re-arm a new drawdown triggers again');

-- Thesis broken -> Legacy + LEGACY_EXIT (decision 2026-11-29)
insert into fundamentals (symbol, roic_ttm_pct, status) values ('FICO', 50, 'OK');
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select fn_mark_quality_audit(pg_temp.aid('FICO'), 'THESIS_BROKEN', 'Competitive position lost');
select pg_temp.assert((select is_legacy and defense_status = 'LEGACY_EXIT' and buy_lock = 'LEGACY_NO_ADD'
                              and last_audit_outcome = 'THESIS_BROKEN'
                       from ui_pipeline_metrics where ticker = 'FICO'),
  'thesis broken -> is_legacy, LEGACY_EXIT, LEGACY_NO_ADD (even with ROIC 50%)');
select pg_temp.expect_error($$select fn_mark_quality_audit(pg_temp.aid('FICO'), 'THESIS_INTACT')$$, 'NO_PENDING_AUDIT',
  'cannot mark an asset without a pending audit');
select pg_temp.expect_error($$insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency)
  select auth.uid(), 'BUY', 'FICO', asset_id, 1, 600, 600, 'USD' from portfolio_assets where ticker = 'FICO'$$,
  'RULE_VIOLATION: LEGACY_NO_ADD', 'after thesis broken, a BUY is blocked (Legacy no-add)');

-- ---- Security ----
select pg_temp.expect_error($$select fn_quality_daily(pg_temp.aid('ERN'))$$, 'permission denied', 'users cannot run the daily job');
select pg_temp.expect_error($$select fn_quality_daily_all()$$, 'permission denied', 'users cannot run the daily job (all)');
select pg_temp.expect_error($$update risk_profiles set audit_latched = false$$, 'permission denied', 'users cannot clear the latch directly');
select pg_temp.expect_error($$insert into quality_audits (user_id, asset_id, outcome) values (auth.uid(), pg_temp.aid('ERN'), 'THESIS_INTACT')$$,
  'permission denied', 'users cannot write the audit log directly');
reset role;
select pg_temp.expect_error($$update quality_audits set note = 'x'$$, 'APPEND_ONLY_VIOLATION', 'audit log is append-only (update)');
select pg_temp.expect_error($$delete from quality_audits$$, 'APPEND_ONLY_VIOLATION', 'audit log is append-only (delete)');

select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
select pg_temp.assert((select count(*) = 0 from quality_audits), 'user B cannot read user A audit log');
select pg_temp.expect_error($$select fn_mark_quality_audit((select asset_id from portfolio_assets limit 1), 'THESIS_INTACT')$$,
  'ASSET_NOT_FOUND', 'user B cannot mark user A asset');
reset role;
select set_config('request.jwt.claim.sub', '', false);
select pg_temp.expect_error($$select fn_mark_quality_audit(pg_temp.aid('ERN'), 'THESIS_INTACT')$$, 'NOT_AUTHENTICATED',
  'no JWT -> not authenticated');

-- ============ R3 post-earnings (spec vector) ============
insert into fundamentals (symbol, roic_ttm_pct, last_report_date, status) values ('ERN', 7.5, '2026-07-29', 'OK');
select pg_temp.close('ERN', '2026-10-01', 100);
select pg_temp.run('ERN');
select pg_temp.assert(((pg_temp.rp('ERN')).report_baseline_date = '2026-07-29' and not (pg_temp.rp('ERN')).audit_latched),
  'first report seen is a baseline only');
update fundamentals set last_report_date = '2026-11-04' where symbol = 'ERN';
select pg_temp.close('ERN', '2026-11-04', 101);
select pg_temp.close('ERN', '2026-11-05', 102);
select pg_temp.close('ERN', '2026-11-06', 103);
select pg_temp.run('ERN');
select pg_temp.assert(not (pg_temp.rp('ERN')).audit_latched, 'two sessions after the report -> not yet');
select pg_temp.close('ERN', '2026-11-09', 104);
select pg_temp.run('ERN');
select pg_temp.assert(((pg_temp.rp('ERN')).audit_latched and (pg_temp.rp('ERN')).audit_reason = 'POST_EARNINGS'
                       and (pg_temp.rp('ERN')).audit_triggered_session = '2026-11-09'),
  'POST_EARNINGS: due on the 2026-11-09 close (3rd completed session)');
update fundamentals set last_report_date = '2027-01-27' where symbol = 'ERN';
select pg_temp.close('ERN', '2027-01-28', 104);
select pg_temp.close('ERN', '2027-01-29', 104);
select pg_temp.close('ERN', '2027-02-01', 104);
select pg_temp.run('ERN');
select pg_temp.assert((pg_temp.rp('ERN')).report_baseline_date = '2027-01-27', 'a report during a pending audit is covered by it');
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select fn_mark_quality_audit(pg_temp.aid('ERN'), 'THESIS_INTACT');
reset role;
select pg_temp.assert(((pg_temp.rp('ERN')).next_audit_level is null and (pg_temp.rp('ERN')).drawdown_armed),
  'intact while above the line -> normal state, no step');
select pg_temp.close('ERN', '2027-02-02', 104);
select pg_temp.run('ERN');
select pg_temp.assert(not (pg_temp.rp('ERN')).audit_latched, 'covered report does not trigger again');

-- ============ R4 degradation ============
select pg_temp.assert((select defense_status = 'FUNDAMENTAL_DEGRADATION' and roic_floor_pct = 8 and roic_ttm_pct = 7.5
                       from ui_pipeline_metrics where ticker = 'ERN'),
  'DEGRADATION: ROIC 7.5% < Tactical floor 8%');

-- ============ New cycle resets the Quality state ============
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency)
  select auth.uid(), 'SELL', 'ERN', asset_id, 1, 104, 104, 'USD' from portfolio_assets where ticker = 'ERN';
insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency)
  select auth.uid(), 'BUY', 'ERN', asset_id, 1, 104, 104, 'USD' from portfolio_assets where ticker = 'ERN';
reset role;
select pg_temp.assert(((pg_temp.rp('ERN')).quality_peak_since_entry is null and (pg_temp.rp('ERN')).last_audit_outcome is null
                       and (pg_temp.rp('ERN')).quality_last_session is null),
  're-entry after a full exit starts a fresh Quality state');

-- ============ R2 Value Zone ============
insert into portfolio_assets (user_id, ticker, exchange, layer_code, currency, asset_type, moat)
  values ('aaaaaaaa-0000-0000-0000-00000000000a', 'SIDE', 'NYSE', 'CORE', 'USD', 'ETF', 'UNRATED');
insert into fundamentals (symbol, roic_ttm_pct, pe_ttm, pe_5y_avg, capex_to_revenue_3y, capex_to_ocf_3y, status) values
  ('RISE', 30, 15, 30, 0.10, 0.40, 'OK'),
  ('ZTS',  20.9231, 13.9983, 35.7764, 0.074012, 0.248915, 'OK'),
  ('ADBE', 30, 15, 30, 0.02, 0.10, 'OK'),
  ('NEWCO', 25, null, null, null, null, 'PARTIAL');
insert into daily_closes (symbol, session_date, close)
  select s, date '2024-01-01' + g, 1000 - g from generate_series(1, 504) g, unnest(array['ZTS', 'ADBE']) s;
insert into daily_closes (symbol, session_date, close)
  select 'RISE', date '2024-01-01' + g, 100 + g from generate_series(1, 504) g;

begin;
select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
insert into allocation_layers (user_id, layer_code, display_name, target_weight_pct, trailing_stop_pct, audit_drawdown_pct) values
  (auth.uid(), 'CORE', 'Core', 80, null, null),
  (auth.uid(), 'SATELLITE', 'Satellite', 0, 12, null),
  (auth.uid(), 'QUALITY', 'Quality', 20, null, 15);
commit;
select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
insert into portfolio_assets (user_id, ticker, exchange, layer_code, currency, asset_type, moat) values
  (auth.uid(), 'ZTS', 'NYSE', 'QUALITY', 'USD', 'STOCK', 'NARROW'),
  (auth.uid(), 'ADBE', 'NASDAQ', 'QUALITY', 'USD', 'STOCK', 'WIDE'),
  (auth.uid(), 'NEWCO', 'NYSE', 'QUALITY', 'USD', 'STOCK', 'UNRATED');
select pg_temp.assert((select count(*) = 3 from ui_quality_value_zone), 'RLS: user B sees only own Quality assets');
select pg_temp.assert((select template = 'HYPER_QUALITY' and roic_floor_pct = 15 from ui_quality_value_zone where ticker = 'ZTS'),
  'template: 0% Satellite -> Hyper-Quality (ROIC > 15% + Capital Light)');
select pg_temp.assert((select roic_gate = 'PASS' and moat_gate = 'PASS' and capital_light_gate = 'FAIL'
                              and capex_to_revenue_3y_pct = 7.40 and capex_to_ocf_3y_pct = 24.89
                              and valuation_gate = 'PASS' and statistical_gate = 'PASS'
                              and classification = 'INVALIDATED'
                       from ui_quality_value_zone where ticker = 'ZTS'),
  'ZTS (live values): only Capital Light fails -> INVALIDATED');
select pg_temp.assert((select classification = 'VALUE_ZONE' and position_cap_gate = 'PASS' and z_score_504 < -1
                       from ui_quality_value_zone where ticker = 'ADBE'),
  'all gates pass -> VALUE_ZONE');
select pg_temp.assert((select moat_gate = 'UNKNOWN' and valuation_gate = 'UNKNOWN' and statistical_gate = 'UNKNOWN'
                              and capital_light_gate = 'UNKNOWN' and classification = 'INVALIDATED'
                       from ui_quality_value_zone where ticker = 'NEWCO'),
  'unknown data fails its gate (UNRATED moat, missing P/E, no closes)');
reset role;

select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert((select capital_light_gate = 'NOT_REQUIRED' and statistical_gate = 'FAIL' and classification = 'WATCH'
                       from ui_quality_value_zone where ticker = 'RISE'),
  'Tactical: Capital Light not required; Z above -1 -> WATCH');
select pg_temp.assert((select classification = 'LEGACY' from ui_quality_value_zone where ticker = 'FICO'),
  'Legacy holding: classification LEGACY (no Value Zone signal)');
select pg_temp.assert(not exists (select 1 from ui_quality_value_zone where ticker = 'SIDE'),
  'non-Quality layers are not screened');
reset role;

select pg_temp.assert((select jsonb_array_length(fn_quality_daily_all()) = 6), 'daily job (all) visits every active Quality asset of every user (3 + 3)');

set role anon;
select pg_temp.expect_error($$select * from ui_quality_value_zone$$, 'permission denied', 'anon cannot read the Value Zone view');
reset role;

\echo 'Phase 3b tests: ALL PASS'
