-- Phase 4d-1 acceptance tests (fund price source and freshness, manual price,
-- fundamentals checks storage, import wording). Run on a scratch PostgreSQL 15+
-- after tests/00_supabase_stub.sql, 01 ... 10.   TEST ONLY - never on Supabase.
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
  select asset_id from portfolio_assets where ticker = p_ticker $$;
create or replace function pg_temp.il_today() returns date language sql as $$
  select (now() at time zone 'Asia/Jerusalem')::date $$;

-- ============ TASE calendar (Monday-Friday since 2026-01-05) ============
select pg_temp.assert(fn_tase_prev_session('2026-12-07') = '2026-12-04', 'Monday -> previous Friday');
select pg_temp.assert(fn_tase_prev_session('2026-12-05') = '2026-12-04', 'Saturday -> Friday');
select pg_temp.assert(fn_tase_prev_session('2026-12-06') = '2026-12-04', 'Sunday -> Friday (no Sunday trading)');
select pg_temp.assert(fn_tase_prev_session('2026-12-04') = '2026-12-03', 'Friday -> Thursday');

-- ============ Freshness rule ============
select pg_temp.assert(not fn_price_is_stale('MUTUAL_FUND', now() - interval '3 hours', fn_tase_prev_session(pg_temp.il_today()), 15),
  'fund price of the previous trading day is fresh (one NAV per day)');
select pg_temp.assert(not fn_price_is_stale('MUTUAL_FUND', now(), pg_temp.il_today(), 15), 'fund price of today is fresh');
select pg_temp.assert(fn_price_is_stale('MUTUAL_FUND', now(), fn_tase_prev_session(fn_tase_prev_session(pg_temp.il_today())), 15),
  'fund price two trading days old is stale');
select pg_temp.assert(fn_price_is_stale('STOCK', now() - interval '20 minutes', pg_temp.il_today(), 15),
  'stock: 15-minute rule unchanged (20 minutes -> stale)');
select pg_temp.assert(not fn_price_is_stale('ETF', now() - interval '5 minutes', null, 15), 'ETF 5 minutes old -> fresh');
select pg_temp.assert(fn_price_is_stale('MUTUAL_FUND', null, pg_temp.il_today(), 15), 'no price at all -> stale');

-- ============ Setup: user with a fund and a stock ============
insert into fx_rates values ('USD', 'ILS', 3.28, now());
insert into auth.users values ('aaaaaaaa-0000-0000-0000-00000000000a'), ('bbbbbbbb-0000-0000-0000-00000000000b');
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select fn_apply_template('HYPER_QUALITY');
create temp table t_imp as select fn_import_portfolio($json${
  "file_name": "jake.xlsx",
  "holdings": [
    {"row": 2, "ticker": "5127527", "exchange": "TASE", "layer_code": "CORE", "asset_type": "MUTUAL_FUND", "currency": "ILS", "units": 11347, "avg_cost": 2.5275},
    {"row": 3, "ticker": "MA", "exchange": "NYSE", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 10, "avg_cost": 495.55, "moat": "WIDE"}
  ],
  "cash": [{"row": 2, "currency": "ILS", "amount": 154.8}]
}$json$::jsonb, false) as r;
reset role;

select pg_temp.assert((select f->>'message' like '%no effect on the CORE layer rules%'
                       from t_imp, jsonb_array_elements(r->'import_findings') f where f->>'ticker' = '5127527')
                  and (select f->>'message' like '%Quality peak starts from the 52-week close high%'
                       from t_imp, jsonb_array_elements(r->'import_findings') f where f->>'ticker' = 'MA'),
  'unknown-date note worded per layer (Core: no rule effect; Quality: peak fallback)');

-- ============ Manual fund price ============
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert((select is_stale and defense_status = 'DATA_STALE' from ui_pipeline_metrics where ticker = '5127527'),
  'fund without a price is DATA_STALE');
select pg_temp.expect_error($$select fn_set_manual_price(pg_temp.aid('MA'), 600, current_date - 1)$$, 'NOT_A_FUND', 'manual price only for mutual funds');
select pg_temp.expect_error($$select fn_set_manual_price(pg_temp.aid('5127527'), 0, current_date - 1)$$, 'INVALID_PRICE', 'price must be positive');
select pg_temp.expect_error($$select fn_set_manual_price(pg_temp.aid('5127527'), 2.513, current_date + 2)$$, 'INVALID_DATE', 'future date rejected');
select fn_set_manual_price(pg_temp.aid('5127527'), 2.513, fn_tase_prev_session(pg_temp.il_today()));
reset role;
select pg_temp.assert((select current_price = 251.3 and price_source = 'MANUAL' from portfolio_assets where ticker = '5127527'),
  'stored RAW in agorot (2.513 ILS -> 251.3), source MANUAL');
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert((select normalized_price = 2.513 and not is_stale and market_value_local = 28515.01
                       from ui_pipeline_metrics where ticker = '5127527'),
  'view: 2.513 ILS (agorot / 100 once), fresh, value 11,347 x 2.513 = 28,515.01');
select pg_temp.assert((select count(*) = 1 from manual_prices), 'manual price logged');
reset role;

-- An automatic price that is not older wins
update portfolio_assets set price_source = 'BIZPORTAL', price_as_of = pg_temp.il_today(), current_price = 252, price_updated_at = now()
 where ticker = '5127527';
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.expect_error($$select fn_set_manual_price(pg_temp.aid('5127527'), 2.40, fn_tase_prev_session(pg_temp.il_today()))$$,
  'AUTOMATIC_PRICE_NEWER', 'manual price never overrides a newer automatic price');
reset role;
-- A stale automatic price can be replaced manually
update portfolio_assets set price_as_of = fn_tase_prev_session(fn_tase_prev_session(pg_temp.il_today())) where ticker = '5127527';
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert((select is_stale from ui_pipeline_metrics where ticker = '5127527'), 'automatic price two trading days old -> stale');
select fn_set_manual_price(pg_temp.aid('5127527'), 2.52, fn_tase_prev_session(pg_temp.il_today()));
select pg_temp.assert((select not is_stale and normalized_price = 2.52 from ui_pipeline_metrics where ticker = '5127527'),
  'manual fallback replaces a stale automatic price');
select pg_temp.expect_error($$update portfolio_assets set price_source = 'MANUAL', price_as_of = current_date$$, 'permission denied',
  'users cannot write price source / date directly');
reset role;

select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
select pg_temp.expect_error($$select fn_set_manual_price((select asset_id from portfolio_assets limit 1), 2.5, current_date - 1)$$,
  'ASSET_NOT_FOUND', 'user B cannot price user A assets');
select pg_temp.assert((select count(*) = 0 from manual_prices), 'user B cannot read user A manual prices');
reset role;

-- ============ Fundamentals storage ============
insert into fundamentals (symbol, roic_ttm_pct, invested_capital_ttm, invested_capital_annual, roic_annual_pct,
                          annual_period_end, sector, industry, data_suspect, suspect_reasons, suspect_since, status)
values ('DE', 22.1, 4800000000, 64100000000, 7.1, '2025-11-02', 'Industrials', 'Agricultural - Machinery',
        true, array['IC_TTM_VS_ANNUAL', 'ROIC_TTM_VS_ANNUAL'], now(), 'OK');
insert into fundamentals_events (symbol, kind, reasons) values ('DE', 'SUSPECT', array['IC_TTM_VS_ANNUAL', 'ROIC_TTM_VS_ANNUAL']);
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert((select data_suspect and industry = 'Agricultural - Machinery' from fundamentals where symbol = 'DE')
                  and (select count(*) = 1 from fundamentals_events),
  'users can read fundamentals checks, industry and the event log');
select pg_temp.expect_error($$update fundamentals set data_suspect = false$$, 'permission denied', 'users cannot clear a data check');
select pg_temp.expect_error($$insert into fundamentals_events (symbol, kind) values ('X', 'CLEARED')$$, 'permission denied',
  'users cannot write the fundamentals event log');
reset role;
select pg_temp.expect_error($$delete from fundamentals_events$$, 'APPEND_ONLY_VIOLATION', 'fundamentals event log is append-only');
select pg_temp.expect_error($$update manual_prices set price = 1$$, 'APPEND_ONLY_VIOLATION', 'manual price log is append-only');

\echo 'Phase 4d-1 tests: ALL PASS'
