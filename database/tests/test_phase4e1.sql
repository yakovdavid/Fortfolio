-- Phase 4e-1 acceptance tests (Core exposure classes, Core sub-targets and
-- routing, Core Shield). Run on a scratch PostgreSQL 15+ after
-- tests/00_supabase_stub.sql, 01 ... 12.   TEST ONLY - never on Supabase.
-- Core = Jake's Core of 2026-12-09 (review report prices), USD/ILS 3.28.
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
create or replace function pg_temp.aid(p_ticker text, p_user uuid default 'aaaaaaaa-0000-0000-0000-00000000000a') returns uuid language sql as $$
  select asset_id from portfolio_assets where ticker = p_ticker and user_id = p_user $$;
create or replace function pg_temp.route() returns jsonb language sql as $$
  select fn_core_routing('aaaaaaaa-0000-0000-0000-00000000000a') $$;
create or replace function pg_temp.bucket(p_bucket text) returns jsonb language sql as $$
  select b from jsonb_array_elements(pg_temp.route()->'buckets') b where b->>'bucket' = p_bucket $$;

-- ============ Setup ============
insert into fx_rates values ('USD', 'ILS', 3.28, now());
insert into auth.users values ('aaaaaaaa-0000-0000-0000-00000000000a'), ('bbbbbbbb-0000-0000-0000-00000000000b');
insert into fundamentals (symbol, roic_ttm_pct, industry, pe_ttm, pe_5y_avg, capex_to_revenue_3y, capex_to_ocf_3y, status) values
  ('MA', 48.3, 'Financial - Credit Services', 30, 35, 0.02, 0.05, 'OK'),
  ('V',  35.9, 'Financial - Credit Services', 28, 30, 0.03, 0.06, 'OK'),
  ('IDXX', 40, 'Medical - Diagnostics & Research', 40, 50, 0.04, 0.15, 'OK');

select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select fn_apply_template('HYPER_QUALITY');
select fn_import_portfolio($json${
  "file_name": "jake.xlsx",
  "holdings": [
    {"row": 2, "ticker": "VOO",  "exchange": "ARCA", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 93,  "avg_cost": 500, "purchase_date": "2024-01-10"},
    {"row": 3, "ticker": "VXUS", "exchange": "NASDAQ", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 255, "avg_cost": 60, "purchase_date": "2024-01-10"},
    {"row": 4, "ticker": "5127527", "exchange": "TASE", "layer_code": "CORE", "asset_type": "MUTUAL_FUND", "currency": "ILS", "units": 11347, "avg_cost": 2.5275, "purchase_date": "2025-01-10",
     "exposure_bucket": "us_equity", "underlying_region": "US", "benchmark": "S&P 500"},
    {"row": 5, "ticker": "RSP",  "exchange": "ARCA", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 25,  "avg_cost": 170, "purchase_date": "2024-01-10"},
    {"row": 6, "ticker": "BND",  "exchange": "NASDAQ", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 74,  "avg_cost": 72, "purchase_date": "2024-01-10"},
    {"row": 7, "ticker": "BRK-B", "exchange": "NYSE", "layer_code": "CORE", "asset_type": "STOCK", "currency": "USD", "units": 2, "avg_cost": 400, "purchase_date": "2024-01-10"},
    {"row": 8, "ticker": "SCHD", "exchange": "ARCA", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 5,   "avg_cost": 30, "purchase_date": "2024-01-10"},
    {"row": 9, "ticker": "MA",   "exchange": "NYSE", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 10, "avg_cost": 495, "purchase_date": "2025-06-01", "moat": "WIDE"}
  ],
  "cash": [{"row": 2, "currency": "USD", "amount": 4000}, {"row": 3, "currency": "ILS", "amount": 2000}]
}$json$::jsonb, false);
reset role;
update portfolio_assets set price_updated_at = now(), price_as_of = (now() at time zone 'Asia/Jerusalem')::date,
  current_price = case ticker
    when 'VOO' then 666.16 when 'VXUS' then 80.69 when '5127527' then 246.39 when 'RSP' then 218.26
    when 'BND' then 71.13 when 'BRK-B' then 571.49 when 'SCHD' then 35.18 when 'MA' then 676.7 else 100 end;

select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');

-- ============ E1 exposure: explicit, never inferred ============
select pg_temp.assert((select exposure_bucket = 'US_EQUITY' and underlying_region = 'US' and benchmark = 'S&P 500' and currency = 'ILS'
                       from portfolio_assets where ticker = '5127527'),
  'import: 5127527 (TASE, ILS) classified US_EQUITY / US / S&P 500 - the trading currency stays ILS');
select pg_temp.assert((select exposure_bucket is null from portfolio_assets where ticker = 'VOO'),
  'no class in the file -> none is guessed (VOO stays unclassified)');
select pg_temp.assert(pg_temp.route()->>'status' = 'CORE_TARGETS_NOT_SET' and pg_temp.route()->>'route_ticker' = 'VOO',
  'no targets -> largest Core holding (VOO), flagged');
create temp table t_rev0 as select fn_portfolio_review('aaaaaaaa-0000-0000-0000-00000000000a') as r;
select pg_temp.assert((select count(*) = 6 from t_rev0, jsonb_array_elements(r->'findings') f where f->>'code' = 'EXPOSURE_UNCLASSIFIED')
                  and exists (select 1 from t_rev0, jsonb_array_elements(r->'findings') f where f->>'code' = 'CORE_TARGETS_NOT_SET'),
  'review: 6 unclassified Core assets + CORE_TARGETS_NOT_SET');

select pg_temp.expect_error($$select fn_set_exposure(pg_temp.aid('VOO'), 'ISRAEL')$$, 'INVALID_BUCKET', 'unknown class rejected');
select pg_temp.expect_error($$select fn_set_exposure(pg_temp.aid('VOO'), 'US_EQUITY', 'EU')$$, 'INVALID_REGION', 'unknown region rejected');
select pg_temp.expect_error($$update portfolio_assets set exposure_bucket = 'BONDS'$$, 'permission denied', 'class cannot be written directly');
select fn_set_exposure(pg_temp.aid('VOO'),   'US_EQUITY',   'US',   'S&P 500');
select fn_set_exposure(pg_temp.aid('RSP'),   'US_EQUITY',   'US',   'S&P 500 Equal Weight');
select fn_set_exposure(pg_temp.aid('BRK-B'), 'US_EQUITY',   'US');
select fn_set_exposure(pg_temp.aid('VXUS'),  'INTL_EQUITY', 'INTL', 'FTSE Global All Cap ex US');
select fn_set_exposure(pg_temp.aid('BND'),   'BONDS',       'US',   'Bloomberg US Aggregate');
select pg_temp.assert((select count(*) = 5 from rule_setting_changes where setting = 'EXPOSURE'), 'every classification logged');

-- ============ E2 targets ============
select pg_temp.expect_error($$select fn_set_core_targets('BALANCED')$$, 'INVALID_PRESET', 'unknown preset rejected');
select pg_temp.expect_error($$select fn_set_core_targets('CUSTOM', '{"US_EQUITY": 60, "INTL_EQUITY": 30}')$$, 'TARGETS_SUM', 'custom split must add up to 100');
select pg_temp.expect_error($$select fn_set_core_targets('CUSTOM', '{"US_EQUITY": 90, "GOLD": 10}')$$, 'INVALID_BUCKET', 'unknown class in a custom split');
select pg_temp.expect_error($$insert into core_sub_targets values ('aaaaaaaa-0000-0000-0000-00000000000a', 'BONDS', 100, null)$$,
  'permission denied', 'targets cannot be written directly');
select fn_set_core_targets('CUSTOM', '{"US_EQUITY": 65, "INTL_EQUITY": 25, "BONDS": 10}');
select pg_temp.assert((select core_preset = 'CUSTOM' from user_settings) and (select count(*) = 3 from core_sub_targets),
  'Jake''s split 65 / 25 / 10 stored as CUSTOM');
select pg_temp.assert(pg_temp.route()->'unclassified'->0->>'ticker' = 'SCHD' and jsonb_array_length(pg_temp.route()->'unclassified') = 1,
  'SCHD still unclassified: listed and kept out of the class shares');

select pg_temp.expect_error($$select fn_set_preferred_fund(pg_temp.aid('MA'))$$, 'NOT_CORE', 'a Quality stock cannot be a Core preferred fund');
select pg_temp.expect_error($$select fn_set_preferred_fund(pg_temp.aid('SCHD'))$$, 'EXPOSURE_REQUIRED', 'classify before choosing as preferred');
select fn_set_exposure(pg_temp.aid('SCHD'), 'US_EQUITY', 'US', 'Dow Jones US Dividend 100');
select fn_set_preferred_fund(pg_temp.aid('VOO'));
select fn_set_preferred_fund(pg_temp.aid('VXUS'));
select fn_set_preferred_fund(pg_temp.aid('BND'));

-- ============ E3 routing ============
select pg_temp.assert((pg_temp.bucket('US_EQUITY')->>'actual_pct')::numeric = 74.94
                  and (pg_temp.bucket('INTL_EQUITY')->>'actual_pct')::numeric = 19.96
                  and (pg_temp.bucket('BONDS')->>'actual_pct')::numeric = 5.11,
  'Core split: US 74.94% (VOO, 5127527, RSP, BRK-B, SCHD) / Intl 19.96% / Bonds 5.11%');
select pg_temp.assert((pg_temp.bucket('US_EQUITY')->>'shortfall_pts')::numeric = -9.94
                  and (pg_temp.bucket('INTL_EQUITY')->>'shortfall_pts')::numeric = 5.04
                  and (pg_temp.bucket('BONDS')->>'shortfall_pts')::numeric = 4.89,
  'shortfalls vs 65 / 25 / 10: US -9.94, Intl 5.04, Bonds 4.89');
select pg_temp.assert(pg_temp.route()->>'route_bucket' = 'BONDS' and pg_temp.route()->>'route_ticker' = 'BND'
                      and pg_temp.route()->>'reason' like 'Shortfalls within%relative%',
  'tie-breaker: 5.04 vs 4.89 (< 0.5 point) -> relative 20% vs 49% -> BONDS -> BND');
select fn_set_core_targets('US_TILTED');
select pg_temp.assert(pg_temp.route()->>'route_bucket' = 'BONDS' and pg_temp.route()->>'reason' = 'Largest shortfall vs target'
                      and pg_temp.route()->>'route_ticker' = 'BND',
  'preset US_TILTED 70 / 20 / 10: Bonds clearly largest; preferred funds kept across the change');
select fn_set_core_targets('CUSTOM', '{"US_EQUITY": 55, "INTL_EQUITY": 25, "BONDS": 10, "HOME_EQUITY": 10}');
select pg_temp.assert(pg_temp.route()->>'route_bucket' = 'HOME_EQUITY' and pg_temp.route()->>'status' = 'NO_FUND_IN_BUCKET',
  'a class with no fund at all is reported, never silently skipped');
select fn_set_core_targets('CUSTOM', '{"US_EQUITY": 65, "INTL_EQUITY": 25, "BONDS": 10}');
select fn_set_exposure(pg_temp.aid('BND'), 'LOCAL_BONDS', 'IL');
select pg_temp.assert((select preferred_asset_id is null from core_sub_targets where bucket = 'BONDS'),
  're-classifying the preferred fund clears it from its old class');
select fn_set_exposure(pg_temp.aid('BND'), 'BONDS', 'US');
select pg_temp.assert(pg_temp.route()->>'status' = 'PREFERRED_NOT_SET' and pg_temp.route()->>'route_ticker' = 'BND',
  'no preferred fund -> largest holding of the class, flagged');
select fn_set_preferred_fund(pg_temp.aid('BND'));

-- ============ C4 Core Shield ============
select pg_temp.assert((select core_weight_pct > 75 and not core_shield_active from ui_pipeline_metrics where ticker = 'MA'),
  'Core well above 75% -> no Core Shield on MA');
reset role;

select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
select fn_apply_template('HYPER_QUALITY');
select fn_import_portfolio($json${"file_name": "b.xlsx", "holdings": [
  {"row": 2, "ticker": "VOO",  "exchange": "ARCA", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 60, "avg_cost": 500, "purchase_date": "2024-01-10"},
  {"row": 3, "ticker": "MA",   "exchange": "NYSE", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 3, "avg_cost": 495, "purchase_date": "2025-06-01", "moat": "WIDE"},
  {"row": 4, "ticker": "IDXX", "exchange": "NASDAQ", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 0, "moat": "WIDE"}],
  "cash": [{"row": 2, "currency": "USD", "amount": 20000}, {"row": 3, "currency": "ILS", "amount": 2000}]}$json$::jsonb, false);
reset role;
update portfolio_assets set price_updated_at = now(), current_price = case ticker when 'VOO' then 666.16 when 'MA' then 676.7 else 500 end
 where user_id = 'bbbbbbbb-0000-0000-0000-00000000000b';
select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
-- Core 39,969.60 USD / (39,969.60 + 2,030.10 + 20,000 + 609.76) = 63.84% vs 80% target (ILS base, USD/ILS 3.28)
select pg_temp.assert((select core_weight_pct = 63.84 and core_shield_active and buy_lock = 'CORE_SHIELD_LOCK'
                       from ui_pipeline_metrics where ticker = 'MA'),
  'Core 63.84% vs 80% (more than 5 points short) -> CORE_SHIELD_LOCK on MA');
select pg_temp.assert((select buy_lock is distinct from 'CORE_SHIELD_LOCK' and not core_shield_active from ui_pipeline_metrics where ticker = 'VOO'),
  'Core assets are never shielded');
select pg_temp.assert((select core_shield_gate = 'FAIL' and classification = 'WATCH' from ui_quality_value_zone where ticker = 'IDXX'),
  'Value Zone view: Core Shield fails the gate -> IDXX is WATCH');
select pg_temp.expect_error($$insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency)
  values ('bbbbbbbb-0000-0000-0000-00000000000b', 'BUY', 'MA', pg_temp.aid('MA', 'bbbbbbbb-0000-0000-0000-00000000000b'), 1, 676.7, 676.7, 'USD')$$,
  'RULE_VIOLATION: CORE_SHIELD_LOCK', 'BUY MA while Core is short -> soft violation');
insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency)
values ('bbbbbbbb-0000-0000-0000-00000000000b', 'BUY', 'VOO', pg_temp.aid('VOO', 'bbbbbbbb-0000-0000-0000-00000000000b'), 25, 666.16, 16654, 'USD');
-- Core 56,623.60 / 62,609.46 = 90.4% -> shield off
select pg_temp.assert((select not core_shield_active and buy_lock is distinct from 'CORE_SHIELD_LOCK' from ui_pipeline_metrics where ticker = 'MA'),
  'after a Core purchase the shield lifts by itself');
select pg_temp.assert((select count(*) = 0 from core_sub_targets) and (select count(*) = 0 from rule_setting_changes),
  'user B cannot read user A targets or logs');
select pg_temp.expect_error($$select fn_set_preferred_fund(pg_temp.aid('BND'))$$, 'ASSET_NOT_FOUND', 'user B cannot touch user A assets');
reset role;

-- ============ Import validation, export, review ============
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
create temp table t_bad as select fn_import_portfolio($json${"file_name": "x.xlsx", "holdings": [
  {"row": 2, "ticker": "VOO", "exchange": "ARCA", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 93, "avg_cost": 500,
   "exposure_bucket": "CRYPTO", "underlying_region": "MARS"}], "cash": []}$json$::jsonb, true) as r;
select pg_temp.assert((select not (r->>'ok')::boolean
                       and exists (select 1 from jsonb_array_elements(r->'errors') e where e->>'field' = 'exposure')
                       and exists (select 1 from jsonb_array_elements(r->'errors') e where e->>'field' = 'region') from t_bad),
  'import rejects an unknown exposure class or region');
select pg_temp.assert((select h->>'exposure' = 'US_EQUITY' and h->>'benchmark' = 'S&P 500'
                       from jsonb_array_elements(fn_export_portfolio('e.xlsx')->'holdings') h where h->>'ticker' = '5127527'),
  'export carries exposure / region / benchmark');
create temp table t_rev as select fn_portfolio_review('aaaaaaaa-0000-0000-0000-00000000000a') as r;
select pg_temp.assert((select r->'core_routing'->>'route_ticker' = 'BND' from t_rev)
                  and not exists (select 1 from t_rev, jsonb_array_elements(r->'findings') f
                                  where f->>'code' in ('EXPOSURE_UNCLASSIFIED', 'CORE_TARGETS_NOT_SET', 'PREFERRED_FUND_NOT_SET')),
  'review carries the routing (BND) and no classification findings remain');
reset role;
select pg_temp.expect_error($$delete from rule_setting_changes$$, 'APPEND_ONLY_VIOLATION', 'settings log stays append-only');

\echo 'Phase 4e-1 tests: ALL PASS'
