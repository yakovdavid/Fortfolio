-- Phase 2.2 acceptance tests. Run on a scratch PostgreSQL 15+ after:
--   tests/00_supabase_stub.sql, 01, 02, 03, 04, 05.   TEST ONLY - never on Supabase.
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
-- Expects the statement to fail with an error message starting with `prefix`.
create or replace function pg_temp.expect_error(stmt text, prefix text, label text) returns void language plpgsql as $$
begin
  execute stmt;
  raise exception 'FAIL: % (statement succeeded)', label;
exception
  when raise_exception or check_violation or insufficient_privilege then
    if sqlerrm like prefix || '%' then raise notice 'PASS: %', label;
    else raise exception 'FAIL: % (got: %)', label, sqlerrm; end if;
end $$;

insert into fx_rates values ('USD', 'ILS', 3.7, now());

-- ============ Signup creates settings ============
insert into auth.users values ('aaaaaaaa-0000-0000-0000-00000000000a'), ('bbbbbbbb-0000-0000-0000-00000000000b');
select pg_temp.assert((select count(*) = 2 from user_settings), 'signup trigger creates user_settings for every new user');
select pg_temp.assert((select credit_line_amount = 0 and operational_cash_buffer = 1500 and single_stock_cap_pct = 5
  from user_settings where user_id = 'aaaaaaaa-0000-0000-0000-00000000000a'), 'product defaults: no credit line assumed, 1,500 buffer, 5% cap');

-- ============ User A ============
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
update user_settings set credit_line_amount = 30000 where user_id = auth.uid();
begin;
insert into allocation_layers (user_id, layer_code, display_name, target_weight_pct, trailing_stop_pct, audit_drawdown_pct) values
  (auth.uid(), 'CORE', 'Core', 70, null, null),
  (auth.uid(), 'SATELLITE', 'Satellite', 20, 12, null),
  (auth.uid(), 'QUALITY', 'Quality', 10, null, 15);
commit;
insert into fee_schedules (user_id, market, fixed_fee, fee_currency) values (auth.uid(), 'US', 7.5, 'USD');

-- ---- C3: the credit line is not cash ----
insert into ops_log (user_id, transaction_type, asset_symbol, total_amount, currency) values (auth.uid(), 'DEPOSIT', 'ILS', 20000, 'ILS');
insert into ops_log (user_id, transaction_type, asset_symbol, total_amount, currency) values (auth.uid(), 'WITHDRAWAL', 'ILS', 18000, 'ILS');
select pg_temp.assert(fn_cash_balance(auth.uid(), 'ILS') = 2000,
  'C3: 18,000 withdrawal from 20,000 allowed (old rule subtracted the 30K credit line and blocked it)');
select pg_temp.expect_error($$insert into ops_log (user_id, transaction_type, asset_symbol, total_amount, currency, override_reason)
  values (auth.uid(), 'WITHDRAWAL', 'ILS', 600, 'ILS', 'please')$$, 'ZERO_MARGIN_VIOLATION',
  'GR1 is HARD: leaving 1,400 < 1,500 buffer is blocked even with override_reason');

insert into ops_log (user_id, transaction_type, asset_symbol, total_amount, currency) values (auth.uid(), 'DEPOSIT', 'ILS', 400000, 'ILS');
insert into ops_log (user_id, transaction_type, asset_symbol, total_amount, currency, fx_rate)
  values (auth.uid(), 'EXCHANGE', 'USD', 148000, 'ILS', 0.27027027);
-- ILS 254,000 + USD 40,000 (=148,000 ILS) = 402,000 ILS, credit line excluded
select pg_temp.assert(abs(fn_available_cash_base(auth.uid()) - 402000) < 1,
  'C3: available cash = all ledger cash in base (402,000), credit line not added or subtracted');

insert into portfolio_assets (user_id, ticker, exchange, layer_code, currency, asset_type) values
  (auth.uid(), 'VOO', 'ARCA', 'CORE', 'USD', 'ETF'),
  (auth.uid(), 'MA', 'NYSE', 'QUALITY', 'USD', 'STOCK'),
  (auth.uid(), 'JNJ', 'NYSE', 'QUALITY', 'USD', 'STOCK');
insert into portfolio_assets (user_id, ticker, exchange, layer_code, currency, asset_type, moat, is_legacy)
  values (auth.uid(), 'DE', 'NYSE', 'QUALITY', 'USD', 'STOCK', 'NARROW', true);
reset role;
update portfolio_assets set current_price = 500, high_52w = 520, price_updated_at = now() where ticker = 'VOO';
update portfolio_assets set current_price = 600, high_52w = 650, price_updated_at = now() where ticker = 'MA';
update portfolio_assets set current_price = 400, high_52w = 450, price_updated_at = now() where ticker = 'DE';
update portfolio_assets set current_price = 150, high_52w = 160, price_updated_at = now() where ticker = 'JNJ';
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');

-- ---- §6 fee erosion (soft) ----
select pg_temp.expect_error($$insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency, fee)
  select auth.uid(), 'BUY', 'MA', asset_id, 2, 600, 1200, 'USD', 7.5 from portfolio_assets where ticker = 'MA'$$,
  'RULE_VIOLATION: FEE_EROSION', 'FEE_EROSION: $7.50 on $1,200 = 0.63% > 0.5% is rejected');
insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency, fee)
  select auth.uid(), 'BUY', 'MA', asset_id, 5, 600, 3000, 'USD', 7.5 from portfolio_assets where ticker = 'MA';
select pg_temp.assert((select units_held = 5 and buy_lock is null from ui_pipeline_metrics where ticker = 'MA'),
  'clean BUY passes: $3,000 (fee 0.25%, weight 2.8%) recorded, no buy lock');

-- ---- R6 single-stock cap (soft) ----
select pg_temp.expect_error($$insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency, fee)
  select auth.uid(), 'BUY', 'MA', asset_id, 5, 600, 3000, 'USD', 7.5 from portfolio_assets where ticker = 'MA'$$,
  'RULE_VIOLATION: CAP_LOCK', 'CAP_LOCK: a BUY taking MA to ~5.5% of capital is rejected');
insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency, fee, override_reason)
  select auth.uid(), 'BUY', 'MA', asset_id, 5, 600, 3000, 'USD', 7.5, 'Executed at IBI before price move' from portfolio_assets where ticker = 'MA';
select pg_temp.assert((select count(*) = 1 from ops_log where override_reason is not null),
  'override_reason lets a soft violation be recorded, and it stays visible in the ledger');
select pg_temp.assert((select buy_lock = 'CAP_LOCK' and 'CAP_LOCK' = any(active_alerts) and current_weight_pct > 5
  from ui_pipeline_metrics where ticker = 'MA'), 'view: MA above 5% shows buy_lock CAP_LOCK and the alert');
insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency, fee)
  select auth.uid(), 'BUY', 'VOO', asset_id, 60, 500, 30000, 'USD', 7.5 from portfolio_assets where ticker = 'VOO';
select pg_temp.assert((select current_weight_pct > 25 and buy_lock is null from ui_pipeline_metrics where ticker = 'VOO'),
  'R6 applies to STOCK only: a 27% ETF position is allowed and not locked');

-- ---- R5 Legacy (soft) ----
select pg_temp.expect_error($$insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency, fee)
  select auth.uid(), 'BUY', 'DE', asset_id, 4, 400, 1600, 'USD', 7.5 from portfolio_assets where ticker = 'DE'$$,
  'RULE_VIOLATION: LEGACY_NO_ADD', 'LEGACY_NO_ADD: any BUY on a Legacy holding is rejected');
insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency, fee, override_reason)
  select auth.uid(), 'BUY', 'DE', asset_id, 4, 400, 1600, 'USD', 7.5, 'Test override' from portfolio_assets where ticker = 'DE';
select pg_temp.assert((select buy_lock = 'LEGACY_NO_ADD' and moat = 'NARROW' and is_legacy from ui_pipeline_metrics where ticker = 'DE'),
  'view: Legacy holding shows buy_lock LEGACY_NO_ADD (precedence over other locks) with its Moat');

-- ---- D2 OPENING_POSITION ----
create temp table cash_before as select fn_cash_balance(auth.uid(), 'USD') as usd;
insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency, executed_at)
  select auth.uid(), 'OPENING_POSITION', 'JNJ', asset_id, 200, 140, 28000, 'USD', '2024-01-02T15:00:00Z'
  from portfolio_assets where ticker = 'JNJ';
select pg_temp.assert(fn_cash_balance(auth.uid(), 'USD') = (select usd from cash_before),
  'D2: OPENING_POSITION has no cash effect');
select pg_temp.assert((select units_held = 200 and buy_lock = 'CAP_LOCK' from ui_pipeline_metrics where ticker = 'JNJ'),
  'D2: OPENING_POSITION creates units (exempt from the cap), and the view then shows CAP_LOCK');
select pg_temp.assert((select entry_price = 140 and position_opened_at = '2024-01-02T15:00:00Z'
  from risk_profiles rp join portfolio_assets pa using (asset_id) where pa.ticker = 'JNJ'),
  'D2: OPENING_POSITION opens a position cycle at the broker cost and original date');
select pg_temp.assert((select fn_units_held(auth.uid(), asset_id) = 200 from portfolio_assets where ticker = 'JNJ'),
  'D2: fn_units_held counts OPENING_POSITION, so it can be sold later');

-- ---- D1 RECONCILIATION ----
insert into ops_log (user_id, transaction_type, asset_symbol, total_amount, currency, reconciliation_direction)
  values (auth.uid(), 'RECONCILIATION', 'ILS', 50, 'ILS', 'OUT');
select pg_temp.assert((select reconciliation_category = 'UNEXPLAINED' from ops_log where transaction_type = 'RECONCILIATION'),
  'D1: category defaults to UNEXPLAINED when not given');
select pg_temp.expect_error($$insert into ops_log (user_id, transaction_type, asset_symbol, total_amount, currency)
  values (auth.uid(), 'RECONCILIATION', 'ILS', 10, 'ILS')$$, 'new row for relation "ops_log" violates check constraint',
  'D1: a RECONCILIATION without direction is rejected');
insert into ops_log (user_id, transaction_type, asset_symbol, total_amount, currency, reconciliation_direction, reconciliation_category, memo)
  values (auth.uid(), 'RECONCILIATION', 'ILS', 253000, 'ILS', 'OUT', 'FEES', 'big test');
select pg_temp.assert(fn_cash_balance(auth.uid(), 'ILS') < 1500,
  'D1: RECONCILIATION is exempt from GR1 (records broker reality even below the buffer)');

-- ---- HARD: ghost sell ----
select pg_temp.expect_error($$insert into ops_log (user_id, transaction_type, asset_symbol, asset_id, quantity, price_per_unit, total_amount, currency, override_reason)
  select auth.uid(), 'SELL', 'MA', asset_id, 999, 600, 599400, 'USD', 'override attempt' from portfolio_assets where ticker = 'MA'$$,
  'NO_GHOST_ASSETS_VIOLATION', 'GR2 is HARD: overselling is blocked even with override_reason');

-- ---- Registry grants ----
update portfolio_assets set moat = 'WIDE' where ticker = 'MA';
select pg_temp.assert((select moat = 'WIDE' from portfolio_assets where ticker = 'MA'), 'user can set Moat on own asset');
select pg_temp.expect_error($$update portfolio_assets set current_price = 1 where ticker = 'MA'$$, 'permission denied',
  'user still cannot write market prices (S2 intact)');
select pg_temp.expect_error($$update portfolio_assets set moat = 'GREAT' where ticker = 'MA'$$, 'new row for relation "portfolio_assets" violates check constraint',
  'Moat accepts only WIDE / NARROW / NONE / UNRATED');

-- ---- Status model sanity ----
select pg_temp.assert((select bool_and(defense_status = 'HOLD') from ui_pipeline_metrics),
  'defense_status stays HOLD when no defense trigger fires (locks live in buy_lock, not in the headline)');
reset role;

-- ============ Isolation ============
select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
select pg_temp.assert((select count(*) = 0 from ui_pipeline_metrics) and (select count(*) = 0 from fee_schedules),
  'user B sees none of user A view rows or fee schedules');
select pg_temp.assert(fn_available_cash_base('aaaaaaaa-0000-0000-0000-00000000000a') = 0, 'user B cannot read user A cash through the helper (RLS)');
reset role;
\echo ALL 2.2 TESTS COMPLETED
