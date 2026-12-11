-- Phase 4f acceptance tests (ledger entry through the rules, market sessions,
-- closing-price freshness for the cash plan). Run on a scratch PostgreSQL 15+
-- after tests/00_supabase_stub.sql, 01 ... 16.   TEST ONLY - never on Supabase.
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
create or replace function pg_temp.cash(p_ccy text) returns numeric language sql as $$
  select round(fn_cash_balance('aaaaaaaa-0000-0000-0000-00000000000a', p_ccy), 2) $$;

-- ============ Market sessions (F1) ============
select pg_temp.assert(fn_last_close_at('US', timestamptz '2026-12-11 08:00+00') = timestamptz '2026-12-10 21:00+00',
  'Friday 10:00 Israel: last US close = Thursday 16:00 New York');
select pg_temp.assert(fn_last_close_at('US', timestamptz '2026-12-14 10:00+00') = timestamptz '2026-12-11 21:00+00',
  'Monday morning: last US close = Friday (weekend skipped)');
select pg_temp.assert(fn_last_close_at('TASE', timestamptz '2026-12-11 16:00+00') = timestamptz '2026-12-11 15:25+00',
  'Friday 18:00 Israel: last TASE close = Friday 17:25 (TASE trades Monday-Friday)');
select pg_temp.assert(fn_market_open('US', timestamptz '2026-12-11 15:00+00') and not fn_market_open('US', timestamptz '2026-12-12 15:00+00')
                      and not fn_market_open('US', timestamptz '2026-12-11 08:00+00'),
  'US open Friday 10:00 New York; closed on Saturday and before the open');
select pg_temp.assert(fn_market_open('TASE', timestamptz '2026-12-10 08:00+00') and not fn_market_open('TASE', timestamptz '2026-12-10 16:00+00'),
  'TASE open Thursday 10:00 Israel, closed at 18:00');
-- Usable price for the plan: fetched after the last close while the market is closed (or fresh by 15 minutes).
select pg_temp.assert(fn_plan_price_ok('ETF', 'ARCA', fn_last_close_at('US') + interval '1 minute', null, 15)
                        = (not fn_market_open('US') or now() - (fn_last_close_at('US') + interval '1 minute') <= interval '15 minutes'),
  'a price fetched after the last US close is usable while the market is closed');
select pg_temp.assert(fn_plan_price_ok('ETF', 'ARCA', fn_last_close_at('US') - interval '1 minute', null, 15)
                        = (now() - (fn_last_close_at('US') - interval '1 minute') <= interval '15 minutes'),
  'a price fetched before the last close is not the closing price -> not usable (unless fresh by 15 minutes)');
select pg_temp.assert(not fn_plan_price_ok('ETF', 'ARCA', null, null, 15), 'no price -> not usable');

-- ============ Setup ============
insert into fx_rates values ('USD', 'ILS', 3.28, now());
insert into auth.users values ('aaaaaaaa-0000-0000-0000-00000000000a'), ('bbbbbbbb-0000-0000-0000-00000000000b');
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select fn_apply_template('HYPER_QUALITY');
select fn_import_portfolio($json${"file_name": "a.xlsx", "holdings": [
  {"row": 2, "ticker": "VOO", "exchange": "ARCA", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 10, "avg_cost": 500, "purchase_date": "2024-01-10"},
  {"row": 3, "ticker": "BND", "exchange": "NASDAQ", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 74, "avg_cost": 72, "purchase_date": "2024-01-10"},
  {"row": 4, "ticker": "5127527", "exchange": "TASE", "layer_code": "CORE", "asset_type": "MUTUAL_FUND", "currency": "ILS", "units": 1000, "avg_cost": 2.5275, "purchase_date": "2025-01-10"}],
  "cash": [{"row": 2, "currency": "USD", "amount": 1000}, {"row": 3, "currency": "ILS", "amount": 2000}]}$json$::jsonb, false);

-- ============ Ledger entry (L1) ============
select pg_temp.expect_error($$select fn_record_entry('GIFT', 10, 'USD')$$, 'INVALID_TYPE', 'unknown entry type rejected');
select pg_temp.expect_error($$select fn_record_entry('DEPOSIT', 0, 'ILS')$$, 'INVALID_AMOUNT', 'zero amount rejected');
select pg_temp.expect_error($$select fn_record_entry('DEPOSIT', 10, 'SHEKEL')$$, 'INVALID_CURRENCY', 'currency must be a 3-letter code');
select pg_temp.expect_error($$select fn_record_entry('DEPOSIT', 10, 'ILS', p_date => current_date + 5)$$, 'INVALID_DATE', 'future date rejected');
select fn_record_entry('DEPOSIT', 10000, 'ILS', p_date => (now() at time zone 'Asia/Jerusalem')::date - 2, p_memo => 'Monthly deposit');
select pg_temp.assert(pg_temp.cash('ILS') = 12000
                      and (select (executed_at at time zone 'Asia/Jerusalem')::date = (now() at time zone 'Asia/Jerusalem')::date - 2
                             from ops_log where memo = 'Monthly deposit'),
  'DEPOSIT 10,000 ILS (value date 2 days ago) -> ILS 12,000');
select pg_temp.expect_error($$select fn_record_entry('EXCHANGE', 9000, 'ILS', p_to_currency => 'USD')$$, 'INVALID_EXCHANGE', 'exchange needs the amount received');
select pg_temp.expect_error($$select fn_record_entry('EXCHANGE', 11000, 'ILS', p_to_currency => 'USD', p_received => 3353.66)$$,
  'ZERO_MARGIN_VIOLATION', 'exchanging below the 1,500 ILS buffer is blocked (golden rule)');
select fn_record_entry('EXCHANGE', 9000, 'ILS', p_to_currency => 'USD', p_received => 2744);
select pg_temp.assert(pg_temp.cash('ILS') = 3000 and pg_temp.cash('USD') = 3744
                      and (select fx_rate = 0.304889 from ops_log where transaction_type = 'EXCHANGE'),
  'EXCHANGE 9,000 ILS -> 2,744 USD received (rate derived 0.304889): ILS 3,000, USD 3,744');
select pg_temp.expect_error($$select fn_record_entry('BUY', p_ticker => 'BND', p_units => 2.5, p_price => 71.25)$$, 'INVALID_UNITS', 'ETFs are whole shares only');
select pg_temp.expect_error($$select fn_record_entry('BUY', p_ticker => 'XYZ', p_units => 1, p_price => 10)$$, 'ASSET_NOT_FOUND', 'unknown ticker rejected');
select fn_record_entry('BUY', p_ticker => 'bnd', p_units => 30, p_price => 71.25, p_fee => 7.50);
select pg_temp.assert(pg_temp.cash('USD') = 1599 and fn_units_held('aaaaaaaa-0000-0000-0000-00000000000a',
                        (select asset_id from portfolio_assets where ticker = 'BND')) = 104,
  'BUY 30 BND x 71.25 + 7.50 fee: USD 3,744 - 2,137.50 - 7.50 = 1,599; units 74 -> 104');
select pg_temp.expect_error($$select fn_record_entry('BUY', p_ticker => 'VOO', p_units => 3, p_price => 600)$$,
  'ZERO_MARGIN_VIOLATION', 'BUY above the cash (1,800 > 1,599) is blocked: no margin ever');
select pg_temp.expect_error($$select fn_record_entry('SELL', p_ticker => 'BND', p_units => 200, p_price => 71)$$,
  'NO_GHOST_ASSETS_VIOLATION', 'selling more than held is blocked');
select fn_record_entry('BUY', p_ticker => '5127527', p_units => 100, p_price => 2.46);
select pg_temp.assert(pg_temp.cash('ILS') = 2754 and (select total_amount = 246 and price_per_unit = 2.46
                                                         from ops_log where asset_symbol = '5127527' and transaction_type = 'BUY'),
  'BUY 100 units of the TASE fund at 2.46 ILS (shekels, like the import): 246 ILS, ILS 3,000 -> 2,754');
select fn_record_entry('DIVIDEND', 12.50, p_ticker => 'BND');
select pg_temp.assert(pg_temp.cash('USD') = 1611.50, 'DIVIDEND 12.50 USD on BND');
select pg_temp.expect_error($$select fn_record_entry('RECONCILIATION', 3, 'ILS', p_direction => 'UP')$$, 'INVALID_RECONCILIATION', 'direction must be IN or OUT');
select fn_record_entry('RECONCILIATION', 3, 'ILS', p_direction => 'out', p_category => 'fees', p_memo => 'IBI monthly fee');
select pg_temp.assert(pg_temp.cash('ILS') = 2751 and (select reconciliation_category = 'FEES' from ops_log where transaction_type = 'RECONCILIATION'),
  'RECONCILIATION OUT 3 ILS (FEES) aligns the ledger to the broker');
select fn_record_entry('WITHDRAWAL', 100, 'USD');
select pg_temp.assert(pg_temp.cash('USD') = 1511.50, 'WITHDRAWAL 100 USD');
select pg_temp.assert((select (r->'cash'->>'USD')::numeric = 1511.50 and (r->'cash'->>'ILS')::numeric = 2751
                       from (select fn_record_entry('DEPOSIT', 0.01, 'USD') as r) x) is not null,
  'every entry returns the cash balances after it');
reset role;

select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
select pg_temp.expect_error($$select fn_record_entry('BUY', p_ticker => 'BND', p_units => 1, p_price => 70)$$, 'ASSET_NOT_FOUND',
  'user B cannot trade user A''s assets');
reset role;
select pg_temp.expect_error($$delete from ops_log$$, 'OPS_LOG_APPEND_ONLY', 'the ledger stays append-only');

\echo 'Phase 4f tests: ALL PASS'
