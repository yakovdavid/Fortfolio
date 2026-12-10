-- Phase 4e-2 acceptance tests (deep-discount entry review, CR-009). Run on a
-- scratch PostgreSQL 15+ after tests/00_supabase_stub.sql, 01 ... 13.
-- TEST ONLY - never on Supabase.
-- DEEP mirrors FICO (drawdown trigger, Z above -2), ZED a Z-only trigger,
-- NORM mirrors ADBE on 2026-11-27 (normal Value Zone, no trigger).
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
create or replace function pg_temp.aid(p_ticker text) returns uuid language sql as $$
  select asset_id from portfolio_assets where ticker = p_ticker and user_id = 'aaaaaaaa-0000-0000-0000-00000000000a' $$;
create or replace function pg_temp.vz(p_ticker text) returns ui_quality_value_zone language sql as $$
  select * from ui_quality_value_zone where ticker = p_ticker and user_id = 'aaaaaaaa-0000-0000-0000-00000000000a' $$;
create or replace function pg_temp.il_today() returns date language sql as $$
  select (now() at time zone 'Asia/Jerusalem')::date $$;
create or replace function pg_temp.buy(p_ticker text, p_units numeric, p_price numeric, p_reason text default null)
returns void language sql as $$
  insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency, override_reason)
  values ('aaaaaaaa-0000-0000-0000-00000000000a', 'BUY', p_ticker, pg_temp.aid(p_ticker), p_units, p_price, p_units * p_price, 'USD', p_reason) $$;

-- ============ Setup ============
insert into fx_rates values ('USD', 'ILS', 3.28, now());
insert into auth.users values ('aaaaaaaa-0000-0000-0000-00000000000a'), ('bbbbbbbb-0000-0000-0000-00000000000b');
insert into fundamentals (symbol, roic_ttm_pct, roic_annual_pct, industry, last_report_date, pe_ttm, pe_5y_avg, capex_to_revenue_3y, capex_to_ocf_3y, status) values
  ('DEEP', 64.35, 60.1, 'Software - Application', '2026-11-04', 25, 40, 0.01, 0.02, 'OK'),
  ('ZED',  30.0,  29.0, 'Specialty Business Services', '2026-11-01', 20, 30, 0.02, 0.05, 'OK'),
  ('NORM', 36.79, 36.69, 'Software - Infrastructure', '2026-12-04', 15, 35, 0.02, 0.05, 'OK');
-- 504 completed sessions each (g = 0 is the latest, 2026-12-08)
insert into daily_closes (symbol, session_date, close)
select 'DEEP', date '2026-12-08' - g, case when g = 0 then 550 when g % 2 = 0 then 400 else 1000 end from generate_series(0, 503) g;
insert into daily_closes (symbol, session_date, close)
select 'ZED',  date '2026-12-08' - g, case when g = 0 then 90  when g % 2 = 0 then 100 else 102 end from generate_series(0, 503) g;
insert into daily_closes (symbol, session_date, close)
select 'NORM', date '2026-12-08' - g, case when g % 2 = 0 then 100 else 120 end from generate_series(0, 503) g;

select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select fn_apply_template('HYPER_QUALITY');
select fn_import_portfolio($json${"file_name": "a.xlsx", "holdings": [
  {"row": 2, "ticker": "VOO",  "exchange": "ARCA",   "layer_code": "CORE",    "asset_type": "ETF",   "currency": "USD", "units": 300, "avg_cost": 500, "purchase_date": "2024-01-10"},
  {"row": 3, "ticker": "DEEP", "exchange": "NYSE",   "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 2, "avg_cost": 700, "purchase_date": "2026-11-27", "moat": "NARROW"},
  {"row": 4, "ticker": "ZED",  "exchange": "NYSE",   "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 0, "moat": "WIDE"},
  {"row": 5, "ticker": "NORM", "exchange": "NASDAQ", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 0, "moat": "NARROW"}],
  "cash": [{"row": 2, "currency": "USD", "amount": 6000}, {"row": 3, "currency": "ILS", "amount": 2000}]}$json$::jsonb, false);
reset role;
update portfolio_assets set price_updated_at = now(), current_price = case ticker
  when 'VOO' then 666.16 when 'DEEP' then 550 when 'ZED' then 90 else 100 end;
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');

-- ============ Trigger ============
select pg_temp.assert((pg_temp.vz('DEEP')).entry_review_status = 'REQUIRED' and (pg_temp.vz('DEEP')).deep_reasons = array['DRAWDOWN']
                      and (pg_temp.vz('DEEP')).drawdown_252_pct = 45 and (pg_temp.vz('DEEP')).z_score_504 > -2,
  'DEEP: 550 vs 52-week closing high 1,000 (-45%), Z above -2 -> review required by drawdown (the FICO case)');
select pg_temp.assert((pg_temp.vz('ZED')).entry_review_status = 'REQUIRED' and (pg_temp.vz('ZED')).deep_reasons = array['Z_SCORE']
                      and (pg_temp.vz('ZED')).drawdown_252_pct < 40,
  'ZED: Z far below -2 with only an 11.8% drawdown -> review required by Z');
select pg_temp.assert((pg_temp.vz('NORM')).entry_review_status = 'NOT_REQUIRED' and cardinality((pg_temp.vz('NORM')).deep_reasons) = 0,
  'NORM: Z -1, drawdown 16.7% -> ordinary Value Zone, no review (the ADBE 2026-11-27 case)');
select pg_temp.assert((pg_temp.vz('DEEP')).classification = 'WATCH' and (pg_temp.vz('NORM')).classification = 'VALUE_ZONE',
  'the review is separate from the classification (DEEP stays WATCH on Z -0.5, NORM stays VALUE_ZONE)');

-- ============ Settings ============
select fn_set_rule_setting('DEEP_DRAWDOWN_PCT', 50);
select pg_temp.assert((pg_temp.vz('DEEP')).entry_review_status = 'NOT_REQUIRED', 'drawdown threshold 50%: DEEP (45%) no longer triggers');
select fn_set_rule_setting('DEEP_DRAWDOWN_PCT', 40);
select pg_temp.expect_error($$select fn_set_rule_setting('DEEP_Z_THRESHOLD', -4)$$, 'OUT_OF_RANGE', 'Z threshold below -3 rejected');
select pg_temp.expect_error($$select fn_set_rule_setting('DEEP_DRAWDOWN_PCT', 70)$$, 'OUT_OF_RANGE', 'drawdown threshold above 60% rejected');
select pg_temp.expect_error($$update user_settings set deep_z_threshold = -3$$, 'permission denied', 'thresholds cannot be written directly');
select pg_temp.assert((select count(*) = 2 from rule_setting_changes where setting = 'DEEP_DRAWDOWN_PCT'), 'threshold changes logged');

-- ============ Ledger: soft gate ============
select pg_temp.expect_error($$select pg_temp.buy('DEEP', 1, 550)$$, 'RULE_VIOLATION: ENTRY_REVIEW_REQUIRED',
  'BUY DEEP without a review -> soft violation');

-- ============ Recording a review ============
select pg_temp.expect_error($$select fn_mark_entry_review(pg_temp.aid('NORM'), 'x', 'NARROW', true)$$, 'NOTHING_TO_REVIEW', 'no review for an ordinary candidate');
select pg_temp.expect_error($$select fn_mark_entry_review(pg_temp.aid('DEEP'), ' ', 'NARROW', true)$$, 'CAUSE_REQUIRED', 'the cause of the drop is required');
select pg_temp.expect_error($$select fn_mark_entry_review(pg_temp.aid('DEEP'), 'AI fear', 'STRONG', true)$$, 'INVALID_MOAT', 'Moat must be WIDE, NARROW or NONE');
select pg_temp.expect_error($$select fn_mark_entry_review(pg_temp.aid('DEEP'), 'AI fear', 'NARROW', false)$$, 'ROIC_TREND_REQUIRED', 'ROIC trend must be checked');
create temp table t_rv as select fn_mark_entry_review(pg_temp.aid('DEEP'), 'AI-disruption fear and pricing pressure; scores remain the standard', 'NARROW', true,
                                                     'Same thesis as 2026-11-27') as r;
select pg_temp.assert((select r->>'outcome' = 'PASSED' and (r->>'valid_until')::date = pg_temp.il_today() + 90
                              and r->>'reopens_if' like '%below 467.50%' from t_rv),
  'review recorded: valid 90 days, re-opens below 467.50 (550 - 15%)');
select pg_temp.assert((pg_temp.vz('DEEP')).entry_review_status = 'VALID', 'status VALID after the review');
select pg_temp.buy('DEEP', 1, 550);
select pg_temp.assert((select units_held = 3 from ui_pipeline_metrics where ticker = 'DEEP'), 'BUY accepted with a valid review, no override needed');

-- ============ Expiry ============
reset role;
insert into daily_closes (symbol, session_date, close) values ('DEEP', '2026-12-09', 460);
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert((pg_temp.vz('DEEP')).entry_review_status = 'REQUIRED', 'close 460 < 467.50 (a further 15% fall) -> review required again');
select fn_mark_entry_review(pg_temp.aid('DEEP'), 'Further fall after guidance; thesis re-checked', 'NARROW', true);
select pg_temp.assert((pg_temp.vz('DEEP')).entry_review_status = 'VALID', 'a new review restores VALID');
reset role;
update fundamentals set last_report_date = pg_temp.il_today() where symbol = 'DEEP';
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert((pg_temp.vz('DEEP')).entry_review_status = 'REQUIRED', 'a new quarterly report -> review required again');
reset role;
insert into entry_reviews (user_id, asset_id, reviewed_at, outcome, drop_cause, moat_confirmed, roic_trend_checked,
                           close_at_review, report_date_at_review, valid_until)
values ('aaaaaaaa-0000-0000-0000-00000000000a', pg_temp.aid('ZED'), now() - interval '91 days', 'PASSED', 'old review', 'WIDE', true,
        90, '2026-11-01', pg_temp.il_today() - 1);
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert((pg_temp.vz('ZED')).entry_review_status = 'REQUIRED', 'a review older than 90 days has expired');

-- ============ Moat NONE ends the review ============
create temp table t_none as select fn_mark_entry_review(pg_temp.aid('ZED'), 'Customer losses to a cheaper rival', 'NONE', true) as r;
select pg_temp.assert((select r->>'outcome' = 'INVALIDATED' from t_none)
                      and (select moat = 'NONE' from portfolio_assets where ticker = 'ZED')
                      and (pg_temp.vz('ZED')).classification = 'INVALIDATED',
  'Moat re-rated NONE -> review INVALIDATED, asset Invalidated');

-- ============ Review finding, isolation, append-only ============
create temp table t_rev as select fn_portfolio_review('aaaaaaaa-0000-0000-0000-00000000000a') as r;
select pg_temp.assert(exists (select 1 from t_rev, jsonb_array_elements(r->'findings') f
                              where f->>'code' = 'ENTRY_REVIEW_REQUIRED' and f->>'ticker' = 'DEEP'
                                and f->>'message' like '%DRAWDOWN%'),
  'review lists ENTRY_REVIEW_REQUIRED for DEEP with the reason');
reset role;
select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
select pg_temp.assert((select count(*) = 0 from entry_reviews), 'user B cannot read user A reviews');
select pg_temp.expect_error($$select fn_mark_entry_review(pg_temp.aid('DEEP'), 'x', 'WIDE', true)$$, 'ASSET_NOT_FOUND', 'user B cannot review user A assets');
reset role;
select pg_temp.expect_error($$delete from entry_reviews$$, 'APPEND_ONLY_VIOLATION', 'entry reviews are append-only');

\echo 'Phase 4e-2 tests: ALL PASS'
