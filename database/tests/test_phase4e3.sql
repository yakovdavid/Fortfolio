-- Phase 4e-3 acceptance tests (daily cash plan, CR-011). Run on a scratch
-- PostgreSQL 15+ after tests/00_supabase_stub.sql, 01 ... 15.
-- TEST ONLY - never on Supabase.  USD/ILS 3.28; IBI fees ($7.50 US; TASE 0.08% min 2.35 ILS).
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
create or replace function pg_temp.aid(p_ticker text, p_user uuid) returns uuid language sql as $$
  select asset_id from portfolio_assets where ticker = p_ticker and user_id = p_user $$;
create or replace function pg_temp.il_today() returns date language sql as $$
  select (now() at time zone 'Asia/Jerusalem')::date $$;
create or replace function pg_temp.fees() returns void language sql as $$
  insert into fee_schedules (user_id, market, fixed_fee, rate_pct, min_fee, fee_currency) values
    (current_setting('request.jwt.claim.sub')::uuid, 'US', 7.50, 0, 0, 'USD'),
    (current_setting('request.jwt.claim.sub')::uuid, 'TASE', 0, 0.08, 2.35, 'ILS') $$;

-- ============ Setup ============
insert into fx_rates values ('USD', 'ILS', 3.28, now());
insert into auth.users values ('aaaaaaaa-0000-0000-0000-00000000000a'), ('bbbbbbbb-0000-0000-0000-00000000000b'),
                              ('cccccccc-0000-0000-0000-00000000000c');
insert into fundamentals (symbol, roic_ttm_pct, industry, last_report_date, pe_ttm, pe_5y_avg, capex_to_revenue_3y, capex_to_ocf_3y, status) values
  ('MA',   48.3, 'Financial - Credit Services', '2026-10-30', 30, 35, 0.02, 0.05, 'OK'),
  ('NORM', 36.8, 'Software - Infrastructure',   '2026-12-04', 15, 35, 0.02, 0.05, 'OK'),
  ('REV',  40.0, 'Information Technology Services', '2026-11-04', 20, 40, 0.01, 0.03, 'OK');
-- NORM: Z -1, drawdown 16.7% (ordinary Value Zone). REV: Z -1.25, 45% below its high (Value Zone + entry review).
insert into daily_closes (symbol, session_date, close)
select 'NORM', date '2026-12-08' - g, case when g % 2 = 0 then 100 else 120 end from generate_series(0, 503) g;
insert into daily_closes (symbol, session_date, close)
select 'REV',  date '2026-12-08' - g, case when g = 0 then 550 when g % 2 = 0 then 600 else 1000 end from generate_series(0, 503) g;

-- ---- User A: Core near target, Quality short, cash to deploy
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select fn_apply_template('HYPER_QUALITY');
select pg_temp.fees();
select fn_import_portfolio($json${"file_name": "a.xlsx", "holdings": [
  {"row": 2, "ticker": "VOO",  "exchange": "ARCA",   "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 100, "avg_cost": 500, "purchase_date": "2024-01-10", "exposure_bucket": "US_EQUITY"},
  {"row": 3, "ticker": "VXUS", "exchange": "NASDAQ", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 200, "avg_cost": 60,  "purchase_date": "2024-01-10", "exposure_bucket": "INTL_EQUITY"},
  {"row": 4, "ticker": "BND",  "exchange": "NASDAQ", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 60,  "avg_cost": 72,  "purchase_date": "2024-01-10", "exposure_bucket": "BONDS"},
  {"row": 5, "ticker": "MA",   "exchange": "NYSE",   "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 7, "avg_cost": 495, "purchase_date": "2025-06-01", "moat": "WIDE"},
  {"row": 6, "ticker": "NORM", "exchange": "NASDAQ", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 0, "moat": "NARROW"},
  {"row": 7, "ticker": "REV",  "exchange": "NYSE",   "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 0, "moat": "WIDE"}],
  "cash": [{"row": 2, "currency": "USD", "amount": 15000}, {"row": 3, "currency": "ILS", "amount": 2000}]}$json$::jsonb, false);
select fn_set_core_targets('CUSTOM', '{"US_EQUITY": 65, "INTL_EQUITY": 25, "BONDS": 10}');
select fn_set_preferred_fund(pg_temp.aid('VOO', 'aaaaaaaa-0000-0000-0000-00000000000a'));
select fn_set_preferred_fund(pg_temp.aid('VXUS', 'aaaaaaaa-0000-0000-0000-00000000000a'));
select fn_set_preferred_fund(pg_temp.aid('BND', 'aaaaaaaa-0000-0000-0000-00000000000a'));
reset role;
update portfolio_assets set price_updated_at = now(), current_price = case ticker
  when 'VOO' then 600 when 'VXUS' then 80 when 'BND' then 70 when 'MA' then 650 when 'NORM' then 100 when 'REV' then 550 end
 where user_id = 'aaaaaaaa-0000-0000-0000-00000000000a';

select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');

-- ============ P1 minimum trade ============
select pg_temp.assert(fn_min_trade('aaaaaaaa-0000-0000-0000-00000000000a', 'US', 'USD') = 1500
                      and fn_min_trade('aaaaaaaa-0000-0000-0000-00000000000a', 'TASE', 'ILS') = 470,
  'minimum trade from the fees and the 0.5% erosion limit: US $1,500, TASE 470 ILS');

-- ============ P2 plan: DEPLOY ============
create temp table t_a as select fn_cash_plan('aaaaaaaa-0000-0000-0000-00000000000a') as p;
select pg_temp.assert((select p->>'verdict' = 'DEPLOY' and jsonb_array_length(p->'trades') = 1 from t_a),
  'user A: verdict DEPLOY with one trade');
-- Total 329,180 ILS; Quality 4.53% vs 20% (largest gap). NORM capped by the 5% single-stock limit:
-- 5% x 329,180 / 3.28 = 5,018 USD -> 50 units at 100 = 5,000 USD.
select pg_temp.assert((select t->>'ticker' = 'NORM' and (t->>'units')::numeric = 50 and (t->>'amount')::numeric = 5000
                              and (t->>'price_ceiling')::numeric = 100 and (t->>'est_fee')::numeric = 7.50
                              and (t->>'fee_pct')::numeric = 0.150 and t->>'order_type' = 'LIMIT'
                       from t_a, jsonb_array_elements(p->'trades') t),
  'NORM: 50 units x 100 = 5,000 USD (single-stock cap), ceiling 100 (Z = -1 price), fee 7.50 = 0.15%');
select pg_temp.assert((select bool_and(t->>'ticker' <> 'REV') from t_a, jsonb_array_elements(p->'trades') t)
                  and (select p->'requires_entry_review'->0->>'ticker' = 'REV' from t_a),
  'REV (lower Z but 45% below its high) is never in the trades: listed under requires_entry_review');
-- Core: room up to 81% = 3,579.84 ILS = 1,091.42 USD < $1,500 minimum -> not placed
select pg_temp.assert((select x->>'ticker' = 'BND' and x->>'reason' = 'BELOW_MINIMUM_TRADE' and (x->>'minimum_trade')::numeric = 1500
                       from t_a, jsonb_array_elements(p->'not_placed') x where x->>'layer' = 'CORE'),
  'Core route BND (tie-breaker) has room for only ~$1,091 -> below the $1,500 minimum, not placed');
select pg_temp.assert((select (p->'buying_power'->>'USD')::numeric = 15000 and (p->'buying_power_after_trades'->>'USD')::numeric = 9992.50
                              and (p->'buying_power'->>'ILS')::numeric = 500 from t_a),
  'buying power before trades 15,000 USD; after the trade 15,000 - 5,000 - 7.50; ILS 2,000 - 1,500 buffer = 500');
select pg_temp.assert((select p->>'wording' like 'Trades the constitution allows%' from t_a), 'rule wording, never a recommendation');
reset role;

-- ---- User B: Core short, Quality has nothing allowed -> CORE_ONLY
select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
select fn_apply_template('HYPER_QUALITY');
select pg_temp.fees();
select fn_import_portfolio($json${"file_name": "b.xlsx", "holdings": [
  {"row": 2, "ticker": "VOO", "exchange": "ARCA", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 40, "avg_cost": 500, "purchase_date": "2024-01-10"},
  {"row": 3, "ticker": "MA",  "exchange": "NYSE", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 4, "avg_cost": 495, "purchase_date": "2025-06-01", "moat": "WIDE"}],
  "cash": [{"row": 2, "currency": "USD", "amount": 6000}]}$json$::jsonb, false);
reset role;
update portfolio_assets set price_updated_at = now(), current_price = case ticker when 'VOO' then 600 else 650 end
 where user_id = 'bbbbbbbb-0000-0000-0000-00000000000b';
select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
create temp table t_b as select fn_cash_plan('bbbbbbbb-0000-0000-0000-00000000000b') as p;
-- Core 78,720 / 106,928 = 73.6%; room to 81% = 7,891.68 ILS = 2,406 USD -> 4 x 600 = 2,400
select pg_temp.assert((select p->>'verdict' = 'CORE_ONLY' and p->'trades'->0->>'ticker' = 'VOO'
                              and (p->'trades'->0->>'units')::numeric = 4 and p->'core_routing'->>'status' = 'CORE_TARGETS_NOT_SET' from t_b),
  'user B: Quality has no allowed name -> CORE_ONLY, 4 x VOO (largest Core holding, targets not set)');
create temp table t_b2 as select fn_cash_plan('aaaaaaaa-0000-0000-0000-00000000000a') as p;
select pg_temp.assert((select jsonb_array_length(p->'trades') = 0 and p->>'verdict' = 'HOLD_CASH' from t_b2),
  'user B cannot see user A''s portfolio through the plan');
reset role;

-- ---- User C: little cash, then an expected deposit
select pg_temp.act_as('cccccccc-0000-0000-0000-00000000000c');
select fn_apply_template('HYPER_QUALITY');
select pg_temp.fees();
select fn_import_portfolio($json${"file_name": "c.xlsx", "holdings": [
  {"row": 2, "ticker": "VOO", "exchange": "ARCA", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 40, "avg_cost": 500, "purchase_date": "2024-01-10"}],
  "cash": []}$json$::jsonb, false);
reset role;
insert into ops_log (user_id, executed_at, transaction_type, asset_symbol, total_amount, currency, memo)
values ('cccccccc-0000-0000-0000-00000000000c', now() - interval '40 days', 'DEPOSIT', 'USD', 1000, 'USD', 'old deposit');
update portfolio_assets set price_updated_at = now(), current_price = 600 where user_id = 'cccccccc-0000-0000-0000-00000000000c';
select pg_temp.act_as('cccccccc-0000-0000-0000-00000000000c');
select pg_temp.assert((select p->>'verdict' = 'HOLD_CASH' and p->>'reason' like 'Buying power is below the minimum trade in every market%'
                       from (select fn_cash_plan('cccccccc-0000-0000-0000-00000000000c') as p) x),
  'user C: $1,000 buying power < $1,500 minimum -> HOLD_CASH with the reason');
select pg_temp.expect_error($$select fn_set_cash_settings('HOURLY')$$, 'INVALID_SCHEDULE', 'unknown schedule rejected');
select pg_temp.expect_error($$select fn_set_cash_settings(null, 31)$$, 'OUT_OF_RANGE', 'deposit day above 28 rejected');
select fn_set_cash_settings(null,
  case when extract(day from pg_temp.il_today() + 1) <= 28 then extract(day from pg_temp.il_today() + 1)::int else 1 end, 10);
select pg_temp.assert((select p->>'verdict' = 'WAIT_DEPOSIT' and (p->>'next_deposit')::date - pg_temp.il_today() <= 10
                       from (select fn_cash_plan('cccccccc-0000-0000-0000-00000000000c') as p) x),
  'deposit expected within the wait window and none arrived this cycle -> WAIT_DEPOSIT');
select pg_temp.assert((select count(*) = 1 from rule_setting_changes where setting = 'CASH_PLAN'), 'cash plan settings logged');
reset role;

-- ============ P3 daily job ============
select pg_temp.expect_error($$select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a'); select fn_cash_plans_daily()$$,
  'permission denied', 'users cannot run the daily job');
reset role;
create temp table t_job as select fn_cash_plans_daily() as r;
select pg_temp.assert((select jsonb_array_length(r->'stored') = 3 from t_job)
                  and (select count(*) = 3 from cash_plans where plan_date = pg_temp.il_today()),
  'daily job stores one plan per user');
select pg_temp.assert((select jsonb_array_length(fn_cash_plans_daily()->'stored') = 0), 'a second run the same day stores nothing');
select pg_temp.assert((select string_agg(verdict, ',' order by user_id) = 'DEPLOY,CORE_ONLY,WAIT_DEPOSIT' from cash_plans),
  'stored verdicts: A DEPLOY, B CORE_ONLY, C WAIT_DEPOSIT');
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert((select count(*) = 1 from cash_plans), 'a user reads only their own stored plans');
reset role;
select pg_temp.expect_error($$delete from cash_plans$$, 'APPEND_ONLY_VIOLATION', 'stored plans are append-only');

\echo 'Phase 4e-3 tests: ALL PASS'
