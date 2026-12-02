-- Phase 4b fix acceptance tests (purchase date). Run on a scratch PostgreSQL 15+
-- after tests/00_supabase_stub.sql, 01 ... 09.   TEST ONLY - never on Supabase.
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
  when raise_exception or insufficient_privilege then
    if sqlerrm like prefix || '%' then raise notice 'PASS: %', label;
    else raise exception 'FAIL: % (got: %)', label, sqlerrm; end if;
end $$;
create or replace function pg_temp.rp(p_ticker text) returns risk_profiles language sql as $$
  select rp.* from risk_profiles rp join portfolio_assets pa using (asset_id) where pa.ticker = p_ticker $$;
create or replace function pg_temp.aid(p_ticker text) returns uuid language sql as $$
  select asset_id from portfolio_assets where ticker = p_ticker $$;

insert into fx_rates values ('USD', 'ILS', 3.25, now());
insert into auth.users values ('aaaaaaaa-0000-0000-0000-00000000000a'), ('bbbbbbbb-0000-0000-0000-00000000000b');
-- 300 sessions falling from 400 to ~220 (the stocks are bought far below their 52-week high)
insert into daily_closes (symbol, session_date, close)
select s, date '2026-11-30' - (300 - g), 400 - g * 0.6 from generate_series(1, 300) g, unnest(array['ADBE', 'INTU']) s;

select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select fn_apply_template('HYPER_QUALITY');
select fn_import_portfolio($json${
  "file_name": "jake.xlsx",
  "holdings": [
    {"row": 2, "ticker": "ADBE", "exchange": "NASDAQ", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD",
     "units": 14, "avg_cost": 228.62, "purchase_date": "2026-12-01", "moat": "NARROW"},
    {"row": 3, "ticker": "INTU", "exchange": "NASDAQ", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD",
     "units": 12, "avg_cost": 250, "moat": "NARROW"},
    {"row": 4, "ticker": "WTCH", "exchange": "NYSE", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 0}
  ],
  "cash": [{"row": 2, "currency": "USD", "amount": 1000}]
}$json$::jsonb, false);
reset role;

select pg_temp.assert(not (pg_temp.rp('ADBE')).purchase_date_unknown and (pg_temp.rp('INTU')).purchase_date_unknown,
  'import flags only the holding without a purchase date');

select fn_quality_daily(pg_temp.aid('ADBE'));
select fn_quality_daily(pg_temp.aid('INTU'));
select pg_temp.assert((pg_temp.rp('ADBE')).quality_peak_since_entry = 228.62 and not (pg_temp.rp('ADBE')).audit_latched,
  'known recent date, no close since -> peak = entry price (no false AUDIT)');
select pg_temp.assert((pg_temp.rp('INTU')).quality_peak_since_entry = 370.6 and (pg_temp.rp('INTU')).audit_latched
                  and (pg_temp.rp('INTU')).audit_reason = 'DRAWDOWN',
  'unknown date -> peak = 52-week close high (spec fallback), AUDIT latched');

select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert((select h->'purchase_date' = 'null'::jsonb
                       from jsonb_array_elements(fn_export_portfolio('x.xlsx')->'holdings') h where h->>'ticker' = 'INTU'),
  'export leaves an unknown date empty');
select pg_temp.expect_error($$select fn_set_purchase_date(pg_temp.aid('INTU'), current_date + 1)$$, 'INVALID_DATE', 'future date rejected');
select pg_temp.expect_error($$select fn_set_purchase_date(pg_temp.aid('WTCH'), '2026-11-01')$$, 'NOT_HELD', 'watchlist asset has no purchase date');
create temp table t_set as select fn_set_purchase_date(pg_temp.aid('INTU'), '2026-11-28') as r;
reset role;
select pg_temp.assert((select (r->>'old_peak')::numeric = 370.6 and (r->>'new_peak')::numeric = 250 from t_set),
  'set date later: peak recalculated from the date (max(closes since 2026-11-28, entry 250) = 250; close 220 is above the 212.50 line)');
select pg_temp.assert(not (pg_temp.rp('INTU')).audit_latched and not (pg_temp.rp('INTU')).purchase_date_unknown
                  and (pg_temp.rp('INTU')).position_opened_at::date = '2026-11-28',
  'placeholder DRAWDOWN audit cleared; date stored in the position profile');
select pg_temp.assert((select count(*) = 1 from ops_log where asset_symbol = 'INTU' and executed_at::date = current_date),
  'ledger row untouched (append-only)');
select pg_temp.assert((select count(*) = 1 from position_date_changes where new_date = '2026-11-28'),
  'date change logged');
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert((select h->>'purchase_date' = '2026-11-28'
                       from jsonb_array_elements(fn_export_portfolio('y.xlsx')->'holdings') h where h->>'ticker' = 'INTU'),
  'export shows the corrected date');
reset role;

-- A real drawdown found after the correction re-latches
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select fn_set_purchase_date(pg_temp.aid('ADBE'), '2026-06-01');
reset role;
select pg_temp.assert((pg_temp.rp('ADBE')).audit_latched and (pg_temp.rp('ADBE')).quality_peak_since_entry > 280,
  'earlier real date: peak from the closes since then; a real drawdown latches AUDIT');
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select fn_set_purchase_date(pg_temp.aid('ADBE'), '2026-12-01');
reset role;
select pg_temp.assert((pg_temp.rp('ADBE')).audit_latched,
  'an audit not raised from the placeholder stays latched until marked');

-- Isolation and security
select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
select pg_temp.expect_error($$select fn_set_purchase_date((select asset_id from portfolio_assets limit 1), '2026-11-01')$$,
  'ASSET_NOT_FOUND', 'user B cannot change user A dates');
select pg_temp.assert((select count(*) = 0 from position_date_changes), 'user B cannot read user A date log');
reset role;
select set_config('request.jwt.claim.sub', '', false);
select pg_temp.expect_error($$update position_date_changes set new_date = '2020-01-01'$$, 'APPEND_ONLY_VIOLATION', 'date log is append-only');

-- New cycle resets the flag
update risk_profiles set purchase_date_unknown = true where asset_id = pg_temp.aid('INTU');
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency, override_reason)
  values (auth.uid(), 'SELL', 'INTU', pg_temp.aid('INTU'), 12, 220, 2640, 'USD', null);
insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency, override_reason)
  values (auth.uid(), 'BUY', 'INTU', pg_temp.aid('INTU'), 1, 220, 220, 'USD', 'test');
reset role;
select pg_temp.assert(not (pg_temp.rp('INTU')).purchase_date_unknown, 're-entry after a full exit clears the flag');

\echo 'Phase 4b tests: ALL PASS'
