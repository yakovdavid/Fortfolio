-- Phase 4d-2 acceptance tests (industry cap, borderline review, data suspect
-- alert, Needs rating, zero-layer watchlist, Z price band). Run on a scratch
-- PostgreSQL 15+ after tests/00_supabase_stub.sql, 01 ... 11.   TEST ONLY - never on Supabase.
-- Numbers follow Jake's portfolio of 2026-12-09 (review report), Core enlarged
-- so the single-stock cap does not hide the industry lock.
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
create or replace function pg_temp.m(p_ticker text) returns ui_pipeline_metrics language sql as $$
  select * from ui_pipeline_metrics where ticker = p_ticker and user_id = 'aaaaaaaa-0000-0000-0000-00000000000a' $$;
create or replace function pg_temp.vz(p_ticker text) returns ui_quality_value_zone language sql as $$
  select * from ui_quality_value_zone where ticker = p_ticker and user_id = 'aaaaaaaa-0000-0000-0000-00000000000a' $$;

-- ============ Setup ============
insert into fx_rates values ('USD', 'ILS', 3.28, now());
insert into auth.users values ('aaaaaaaa-0000-0000-0000-00000000000a'), ('bbbbbbbb-0000-0000-0000-00000000000b');
insert into fundamentals (symbol, roic_ttm_pct, industry, last_report_date, pe_ttm, pe_5y_avg, capex_to_revenue_3y, capex_to_ocf_3y, status) values
  ('MA',   48.2959, 'Financial - Credit Services', '2026-10-30', 30, 35, 0.02, 0.05, 'OK'),
  ('V',    35.9123, 'Financial - Credit Services', '2026-10-28', 28, 30, 0.03, 0.06, 'OK'),
  ('FICO', 64.354,  'Software - Application',      '2026-11-04', 25, 40, 0.01, 0.02, 'OK'),
  ('INTU', 17.5582, 'Software - Application',      '2026-11-20', 25, 40, 0.02, 0.06, 'OK'),
  ('ADBE', 36.7873, 'Software - Application',      '2026-12-04', 15, 35, 0.02, 0.05, 'OK'),
  ('ECL',  9.2137,  'Chemicals - Specialty',       '2026-10-28', 35, 38, 0.06, 0.30, 'OK'),
  ('IDXX', 40.0,    'Medical - Diagnostics & Research', '2026-11-01', 40, 50, 0.04, 0.15, 'OK'),
  ('ZTS',  20.9,    'Drug Manufacturers - Specialty & Generic', '2026-11-04', 14, 35, 0.074, 0.249, 'OK');
-- IDXX: 504 completed sessions alternating 120 / 100 (mean 110, std 10), last close 100 -> Z = -1
insert into daily_closes (symbol, session_date, close)
select 'IDXX', date '2026-12-08' - g, case when g % 2 = 0 then 100 else 120 end from generate_series(0, 503) g;

select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select fn_apply_template('HYPER_QUALITY');
select fn_import_portfolio($json${
  "file_name": "jake.xlsx",
  "holdings": [
    {"row": 2, "ticker": "VOO",  "exchange": "ARCA",   "layer_code": "CORE",    "asset_type": "ETF",   "currency": "USD", "units": 300, "avg_cost": 500, "purchase_date": "2024-01-10"},
    {"row": 3, "ticker": "MA",   "exchange": "NYSE",   "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 10,  "avg_cost": 495, "purchase_date": "2025-06-01", "moat": "WIDE"},
    {"row": 4, "ticker": "V",    "exchange": "NYSE",   "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 11,  "avg_cost": 400, "purchase_date": "2025-06-01", "moat": "WIDE"},
    {"row": 5, "ticker": "FICO", "exchange": "NYSE",   "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 6,   "avg_cost": 700, "purchase_date": "2026-11-27", "moat": "NARROW"},
    {"row": 6, "ticker": "INTU", "exchange": "NASDAQ", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 12,  "avg_cost": 276, "purchase_date": "2026-11-27", "moat": "NARROW"},
    {"row": 7, "ticker": "ADBE", "exchange": "NASDAQ", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 14,  "avg_cost": 235, "purchase_date": "2026-11-27", "moat": "NARROW"},
    {"row": 8, "ticker": "ECL",  "exchange": "NYSE",   "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 4,   "avg_cost": 250, "purchase_date": "2023-05-01", "moat": "NARROW", "is_legacy": true},
    {"row": 9, "ticker": "IDXX", "exchange": "NASDAQ", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 0},
    {"row": 10, "ticker": "ZTS", "exchange": "NYSE",   "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 0, "moat": "WIDE"},
    {"row": 11, "ticker": "NOFUND", "exchange": "NYSE", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 0, "moat": "NONE"},
    {"row": 12, "ticker": "SAT1", "exchange": "NYSE",  "layer_code": "SATELLITE", "asset_type": "STOCK", "currency": "USD", "units": 0}
  ],
  "cash": [{"row": 2, "currency": "USD", "amount": 4000}, {"row": 3, "currency": "ILS", "amount": 2000}]
}$json$::jsonb, false);
reset role;
update portfolio_assets set price_updated_at = now(), current_price = case ticker
  when 'VOO' then 666.16 when 'MA' then 676.7 when 'V' then 439.72 when 'FICO' then 643.17 when 'INTU' then 284.44
  when 'ADBE' then 208.1 when 'ECL' then 309.78 when 'IDXX' then 500 when 'ZTS' then 81.5 else 50 end;

select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');

-- ============ I1 industry cap (CR-006) ============
select pg_temp.assert((pg_temp.m('MA')).industry_share_pct = 50.39 and (pg_temp.m('V')).industry_group = 'Financial - Credit Services',
  'Credit Services (MA + V) = 11,603.92 / 23,028.74 = 50.39% of the Quality layer');
select pg_temp.assert((pg_temp.m('FICO')).industry_share_pct = 44.23, 'Software - Application (FICO, INTU, ADBE) = 44.23%');
select pg_temp.assert((select bool_and(buy_lock = 'SECTOR_LOCK') from ui_pipeline_metrics where ticker in ('MA', 'V', 'FICO', 'INTU', 'ADBE')),
  'every Credit Services and Software holding -> SECTOR_LOCK (cap 40%)');
select pg_temp.assert((pg_temp.m('ECL')).buy_lock = 'LEGACY_NO_ADD' and 'SECTOR_LOCK' <> all((pg_temp.m('ECL')).active_alerts),
  'ECL (Chemicals 5.38%) has no industry lock; Legacy wins the headline lock');
select pg_temp.assert('SECTOR_LOCK' <> all((pg_temp.m('VOO')).active_alerts) and (pg_temp.m('VOO')).industry_group is null,
  'Core and ETFs are outside the industry cap');
select pg_temp.assert((select bool_and(defense_status = 'HOLD') from ui_pipeline_metrics where ticker in ('MA', 'FICO', 'INTU', 'ADBE')),
  'a lock never changes the health status (no sell)');
select pg_temp.assert((pg_temp.vz('FICO')).industry_cap_gate = 'FAIL' and (pg_temp.vz('FICO')).classification = 'WATCH',
  'Value Zone view: FICO fails the industry gate -> WATCH, not VALUE_ZONE');
select pg_temp.assert((pg_temp.vz('IDXX')).industry_cap_gate = 'PASS' and (pg_temp.vz('IDXX')).industry_share_pct = 0,
  'watchlist IDXX (new industry, 0%) passes the industry gate');

-- Ledger (I2): soft rule
select pg_temp.expect_error($$insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency)
  values ('aaaaaaaa-0000-0000-0000-00000000000a', 'BUY', 'FICO', pg_temp.aid('FICO'), 2, 643.17, 1286.34, 'USD')$$,
  'RULE_VIOLATION: SECTOR_LOCK', 'BUY FICO (Software -> 47.2% after the trade) rejected without an override reason');

-- ============ I3 settings ============
select pg_temp.expect_error($$select fn_set_rule_setting('INDUSTRY_CAP_PCT', 70)$$, 'OUT_OF_RANGE', 'cap above 60% rejected');
select pg_temp.expect_error($$select fn_set_rule_setting('INDUSTRY_CAP_PCT', 20)$$, 'OUT_OF_RANGE', 'cap below 25% rejected');
select pg_temp.expect_error($$update user_settings set industry_cap_pct = 60$$, 'permission denied', 'cap cannot be written directly');
select pg_temp.assert((fn_set_rule_setting('INDUSTRY_CAP_PCT', 30)->>'applied')::boolean, 'tightening 40 -> 30 applies at once');
create temp table t_loosen as select fn_set_rule_setting('INDUSTRY_CAP_PCT', 45) as r;
select pg_temp.assert(not (r->>'applied')::boolean and (r->>'requires_confirmation')::boolean
                      and jsonb_array_length(r->'would_unlock') = 1
                      and r->'would_unlock'->0->>'industry' = 'Software - Application'
                      and (select industry_cap_pct = 30 from user_settings), 'loosening 30 -> 45 first lists what unlocks (Software only), changes nothing')
  from t_loosen;
select fn_set_rule_setting('INDUSTRY_CAP_PCT', 45, true);
select pg_temp.assert((pg_temp.m('FICO')).buy_lock is null and (pg_temp.m('MA')).buy_lock = 'SECTOR_LOCK',
  'after confirmation: Software (44.23%) opens, Credit Services (50.39%) stays locked');
select fn_set_rule_setting('INDUSTRY_CAP_PCT', 40);
select pg_temp.assert((select count(*) = 3 and bool_or(confirmed) from rule_setting_changes where setting = 'INDUSTRY_CAP_PCT'),
  'three cap changes logged, the loosening marked confirmed');

-- Override (I1)
select pg_temp.expect_error($$select fn_set_industry_group(pg_temp.aid('VOO'), 'Index')$$, 'NOT_A_STOCK', 'override only for single stocks');
select pg_temp.expect_error($$update portfolio_assets set industry_override = 'X'$$, 'permission denied', 'override cannot be written directly');
select fn_set_industry_group(pg_temp.aid('ADBE'), 'Creative software');
select pg_temp.assert((pg_temp.m('FICO')).industry_share_pct = 31.58 and (pg_temp.m('FICO')).buy_lock is null
                      and (pg_temp.m('ADBE')).industry_group = 'Creative software' and (pg_temp.m('ADBE')).buy_lock is null,
  'ADBE regrouped: Software 31.58% and ADBE 12.65% both open');
select fn_set_industry_group(pg_temp.aid('ADBE'), '');
select pg_temp.assert((pg_temp.m('ADBE')).buy_lock = 'SECTOR_LOCK', 'clearing the override restores the FMP industry');
select pg_temp.assert((select count(*) = 2 from rule_setting_changes where setting = 'INDUSTRY_GROUP'), 'override changes logged');

-- ============ B1 borderline review (CR-002) ============
select pg_temp.assert('BORDERLINE_REVIEW' = any((pg_temp.m('INTU')).active_alerts) and (pg_temp.m('INTU')).borderline_floor_pct = 15,
  'INTU 17.56% vs 15% floor (2.56 points) -> BORDERLINE_REVIEW');
select pg_temp.assert('BORDERLINE_REVIEW' = any((pg_temp.m('ECL')).active_alerts) and (pg_temp.m('ECL')).borderline_floor_pct = 8,
  'ECL (Legacy) 9.21% vs 8% floor -> BORDERLINE_REVIEW');
select pg_temp.assert('BORDERLINE_REVIEW' <> all((pg_temp.m('MA')).active_alerts) and (pg_temp.m('VOO')).borderline_floor_pct is null,
  'MA (48.3%) no alert; Core has no ROIC floor');
select pg_temp.assert((pg_temp.m('INTU')).defense_status = 'HOLD', 'borderline never changes the status');
select fn_set_rule_setting('BORDERLINE_BAND_PTS', 2);
select pg_temp.assert('BORDERLINE_REVIEW' <> all((pg_temp.m('INTU')).active_alerts) and 'BORDERLINE_REVIEW' = any((pg_temp.m('ECL')).active_alerts),
  'band 2 points: INTU (2.56) drops out, ECL (1.21) stays');
select pg_temp.expect_error($$select fn_set_rule_setting('BORDERLINE_BAND_PTS', 0.5)$$, 'OUT_OF_RANGE', 'band below 1 point rejected');
select fn_set_rule_setting('BORDERLINE_BAND_PTS', 3);
select pg_temp.expect_error($$select fn_mark_rule_review(pg_temp.aid('INTU'), 'BORDERLINE', '  ')$$, 'NOTE_REQUIRED', 'a review needs a note');
select pg_temp.expect_error($$select fn_mark_rule_review(pg_temp.aid('MA'), 'BORDERLINE', 'ok')$$, 'NOTHING_TO_REVIEW', 'MA is not near its floor');
select fn_mark_rule_review(pg_temp.aid('INTU'), 'BORDERLINE', 'Annual ROIC 15.97%, trend stable, thesis intact');
select pg_temp.assert('BORDERLINE_REVIEW' <> all((pg_temp.m('INTU')).active_alerts), 'reviewed -> alert closed');
reset role;
update fundamentals set roic_ttm_pct = 17.9 where symbol = 'INTU';
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert('BORDERLINE_REVIEW' <> all((pg_temp.m('INTU')).active_alerts), 'ROIC moved 0.34 point -> stays closed');
reset role;
update fundamentals set roic_ttm_pct = 16.9 where symbol = 'INTU';
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert('BORDERLINE_REVIEW' = any((pg_temp.m('INTU')).active_alerts), 'ROIC moved 0.66 point -> alert again');
select fn_mark_rule_review(pg_temp.aid('INTU'), 'BORDERLINE', 'checked again');
reset role;
update fundamentals set last_report_date = '2027-02-20' where symbol = 'INTU';
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert('BORDERLINE_REVIEW' = any((pg_temp.m('INTU')).active_alerts), 'new report -> alert again');

-- ============ D1 data suspect (CR-003) ============
reset role;
update fundamentals set data_suspect = true, suspect_reasons = array['IC_TTM_VS_ANNUAL'], suspect_since = now() - interval '1 day'
 where symbol = 'ADBE';
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert('DATA_SUSPECT' = any((pg_temp.m('ADBE')).active_alerts) and (pg_temp.m('ADBE')).defense_status = 'HOLD',
  'DATA_SUSPECT is an alert; the status stays HOLD (rules keep running)');
select pg_temp.expect_error($$select fn_mark_rule_review(pg_temp.aid('MA'), 'DATA_SUSPECT', 'x')$$, 'NOTHING_TO_REVIEW', 'no open data check on MA');
select fn_mark_rule_review(pg_temp.aid('ADBE'), 'DATA_SUSPECT', 'Checked the 10-K: invested capital is fine');
select pg_temp.assert('DATA_SUSPECT' <> all((pg_temp.m('ADBE')).active_alerts), 'reviewed -> closed for this episode');
reset role;
update fundamentals set suspect_since = now() where symbol = 'ADBE';
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert('DATA_SUSPECT' = any((pg_temp.m('ADBE')).active_alerts), 'a new episode opens the alert again');

-- ============ N1 Needs rating (CR-004) + Z1 price band (CR-008) ============
select pg_temp.assert((pg_temp.vz('IDXX')).classification = 'NEEDS_RATING', 'IDXX: data gates pass, Moat unrated -> NEEDS_RATING');
select pg_temp.assert((pg_temp.vz('IDXX')).rating_would_open_value_zone, 'IDXX: every other rule passes -> rating would open the Value Zone');
select pg_temp.assert((pg_temp.vz('ZTS')).classification = 'INVALIDATED', 'ZTS: Capital Light fails -> INVALIDATED');
select pg_temp.assert((pg_temp.vz('NOFUND')).classification = 'INVALIDATED', 'Moat NONE / no data -> INVALIDATED');
select pg_temp.assert((pg_temp.vz('IDXX')).z_score_504 = -1 and (pg_temp.vz('IDXX')).price_at_z_minus_1 = 100
                      and (pg_temp.vz('IDXX')).price_at_z_minus_2 = 90 and (pg_temp.vz('IDXX')).last_close_vs_gate_pct = 0,
  'band: mean 110, std 10 -> gate 100, deep discount 90, last close at the gate');
select pg_temp.assert((pg_temp.vz('FICO')).price_at_z_minus_1 is null, 'no full 504-session window -> no band');

-- ============ Review findings ============
create temp table t_rev as select fn_portfolio_review('aaaaaaaa-0000-0000-0000-00000000000a') as r;
select pg_temp.assert(exists (select 1 from t_rev, jsonb_array_elements(r->'findings') f
                              where f->>'code' = 'WATCHLIST_ZERO_LAYER' and f->>'ticker' = 'SAT1'),
  'CR-005: SAT1 on the watchlist in a 0% layer -> WATCHLIST_ZERO_LAYER');
select pg_temp.assert(exists (select 1 from t_rev, jsonb_array_elements(r->'findings') f
                              where f->>'code' = 'MOAT_RATING_NEEDED' and f->>'ticker' = 'IDXX'),
  'CR-004: MOAT_RATING_NEEDED for IDXX');
select pg_temp.assert(exists (select 1 from t_rev, jsonb_array_elements(r->'findings') f
                              where f->>'code' = 'INDUSTRY_UNCLASSIFIED' and f->>'ticker' = 'NOFUND'),
  'stock without an industry -> INDUSTRY_UNCLASSIFIED');
select pg_temp.assert(exists (select 1 from t_rev, jsonb_array_elements(r->'findings') f
                              where f->>'code' = 'SECTOR_LOCK' and f->>'ticker' = 'MA' and f->>'message' like '%50.39%% of the QUALITY layer (cap 40.00%%)%'),
  'SECTOR_LOCK finding names the industry, its share and the cap');
select pg_temp.assert((select count(*) = 3 and count(*) filter (where (c->>'locked')::boolean) = 2
                       from t_rev, jsonb_array_elements(r->'concentration') c),
  'concentration table: 3 groups in Quality, 2 locked');

-- ============ Ledger: a new industry passes, an override records reality ============
insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency)
values ('aaaaaaaa-0000-0000-0000-00000000000a', 'BUY', 'IDXX', pg_temp.aid('IDXX'), 3, 500, 1500, 'USD');
select pg_temp.assert((pg_temp.m('IDXX')).units_held = 3 and (pg_temp.m('IDXX')).buy_lock is null,
  'BUY IDXX (new industry, 6.1% after the trade) accepted with no override');
insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency, override_reason)
values ('aaaaaaaa-0000-0000-0000-00000000000a', 'BUY', 'FICO', pg_temp.aid('FICO'), 1, 643.17, 643.17, 'USD', 'Executed at IBI before the rule went live');
select pg_temp.assert((pg_temp.m('FICO')).units_held = 7, 'a documented override records a trade already executed');
reset role;

-- ============ Minimum holdings + isolation ============
select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
select fn_apply_template('HYPER_QUALITY');
select fn_import_portfolio($json${"file_name": "b.xlsx", "holdings": [
  {"row": 2, "ticker": "VOO", "exchange": "ARCA", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 300, "avg_cost": 500, "purchase_date": "2024-01-10"},
  {"row": 3, "ticker": "MA", "exchange": "NYSE", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 10, "avg_cost": 495, "purchase_date": "2025-06-01", "moat": "WIDE"},
  {"row": 4, "ticker": "V",  "exchange": "NYSE", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 11, "avg_cost": 400, "purchase_date": "2025-06-01", "moat": "WIDE"}],
  "cash": []}$json$::jsonb, false);
reset role;
update portfolio_assets set price_updated_at = now(), current_price = case ticker when 'VOO' then 666.16 when 'MA' then 676.7 else 439.72 end
 where user_id = 'bbbbbbbb-0000-0000-0000-00000000000b';
select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
select pg_temp.assert((select bool_and(buy_lock is null and industry_share_pct = 100) from ui_pipeline_metrics where ticker in ('MA', 'V')),
  'only 2 single stocks in the layer -> the cap does not apply yet (100% but open)');
select pg_temp.assert((select count(*) = 0 from rule_reviews) and (select count(*) = 0 from rule_setting_changes),
  'user B cannot read user A reviews or setting changes');
select pg_temp.expect_error($$select fn_mark_rule_review(pg_temp.aid('INTU'), 'BORDERLINE', 'x')$$, 'ASSET_NOT_FOUND', 'user B cannot review user A assets');
reset role;

select pg_temp.expect_error($$delete from rule_reviews$$, 'APPEND_ONLY_VIOLATION', 'review log is append-only');
select pg_temp.expect_error($$update rule_setting_changes set new_value = '60'$$, 'APPEND_ONLY_VIOLATION', 'settings log is append-only');

\echo 'Phase 4d-2 tests: ALL PASS'
