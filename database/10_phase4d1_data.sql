-- ============================================================================
-- FORTFOLIO 2.0 - PHASE 4d-1: DATA (fund prices, fundamentals checks, industry)
-- Target: Supabase (PostgreSQL 15+). Apply AFTER 09.
-- Spec: docs/spec/FORTFOLIO_SPEC.md §14 (CR-003, CR-006 data, CR-007). Approved 2026-12-04.
-- ============================================================================
-- P1  CR-007: every stored price carries its source (MARKET = Yahoo,
--     BIZPORTAL = Israeli mutual fund page, MANUAL = entered by the user) and
--     the trading day it belongs to (price_as_of).
-- P2  fn_set_manual_price: the user enters a mutual fund price (shekels) and
--     its date - a fallback, never overriding a newer automatic price. Logged.
-- P3  Freshness (GR3): a MUTUAL_FUND price is fresh while it belongs to the
--     previous TASE trading day or later (one NAV per day); every other asset
--     keeps the 15-minute rule. TASE trades Monday-Friday since 2026-01-05
--     (holidays ignored: a holiday at most delays the alert by one day).
-- F1  CR-003: fundamentals keep TTM and last-annual invested capital and ROIC;
--     the backend sets data_suspect + reasons on each refresh. Rules keep
--     running; the alert is wired into the views in 4d-2. Every change of
--     state is logged in fundamentals_events (append-only).
-- F2  CR-006 data: sector and industry from the FMP company profile.
-- W1  Import: the "no purchase date" note is worded per layer.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. PRICE SOURCE AND DATE (server-owned: users have no column grant)
-- ----------------------------------------------------------------------------
alter table portfolio_assets
  add column if not exists price_source text
    check (price_source in ('MARKET', 'BIZPORTAL', 'MANUAL')),
  add column if not exists price_as_of  date;

comment on column portfolio_assets.price_as_of is
  'P1: trading day the current price belongs to (Israel date for TASE). Drives fund freshness (P3).';

create table if not exists manual_prices (
  entry_id     uuid        primary key default gen_random_uuid(),
  user_id      uuid        not null references auth.users (id) on delete cascade,
  asset_id     uuid        not null references portfolio_assets (asset_id) on delete cascade,
  entered_at   timestamptz not null default now(),
  price        numeric(18, 6) not null check (price > 0),   -- major units (shekels)
  price_date   date        not null
);
create index if not exists idx_manual_prices_asset on manual_prices (asset_id, entered_at desc);

drop trigger if exists trg_manual_prices_no_mutation on manual_prices;
create trigger trg_manual_prices_no_mutation
  before update or delete on manual_prices
  for each row execute function fn_log_immutable();

alter table manual_prices enable row level security;
drop policy if exists p_manual_prices_select_own on manual_prices;
create policy p_manual_prices_select_own on manual_prices
  for select to authenticated using (user_id = auth.uid());
revoke all on manual_prices from anon;
revoke insert, update, delete, truncate, references, trigger on manual_prices from authenticated;
grant select on manual_prices to authenticated;

-- ----------------------------------------------------------------------------
-- 2. FRESHNESS
-- ----------------------------------------------------------------------------
create or replace function fn_tase_prev_session(p_day date)
returns date
language sql
immutable
set search_path = public
as $$
  -- Last Monday-Friday day strictly before p_day (TASE week since 2026-01-05).
  select (p_day - g)::date
  from generate_series(1, 7) g
  where extract(isodow from (p_day - g)) between 1 and 5
  order by g
  limit 1;
$$;

create or replace function fn_price_is_stale(p_asset_type text, p_updated timestamptz,
                                             p_as_of date, p_ttl_minutes integer)
returns boolean
language sql
stable
set search_path = public
as $$
  select case
    when p_updated is null then true
    when p_asset_type = 'MUTUAL_FUND' then
      coalesce(p_as_of, (p_updated at time zone 'Asia/Jerusalem')::date)
        < fn_tase_prev_session((now() at time zone 'Asia/Jerusalem')::date)
    else p_updated < now() - make_interval(mins => coalesce(p_ttl_minutes, 15))
  end;
$$;

-- ----------------------------------------------------------------------------
-- 3. MANUAL FUND PRICE (fallback)
-- ----------------------------------------------------------------------------
create or replace function fn_set_manual_price(p_asset uuid, p_price numeric, p_date date)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user  uuid := auth.uid();
  v_pa    portfolio_assets%rowtype;
  v_today date := (now() at time zone 'Asia/Jerusalem')::date;
  v_raw   numeric;
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in to enter a price';
  end if;
  select * into v_pa from portfolio_assets where asset_id = p_asset and user_id = v_user;
  if not found then
    raise exception 'ASSET_NOT_FOUND: no such asset in your portfolio';
  end if;
  if v_pa.asset_type <> 'MUTUAL_FUND' then
    raise exception 'NOT_A_FUND: a manual price is only for mutual funds (one price per trading day)';
  end if;
  if p_price is null or p_price <= 0 then
    raise exception 'INVALID_PRICE: the price must be greater than 0 (in shekels, not agorot)';
  end if;
  if p_date is null or p_date > v_today then
    raise exception 'INVALID_DATE: the price date must be today or earlier';
  end if;
  if v_pa.price_source in ('MARKET', 'BIZPORTAL') and v_pa.price_as_of >= p_date then
    raise exception 'AUTOMATIC_PRICE_NEWER: the automatic price (% of %) is not older than this one',
                    v_pa.price_source, v_pa.price_as_of;
  end if;

  -- Stored RAW like every provider price: agorot for TASE, normalized in the view.
  v_raw := case when v_pa.exchange = 'TASE' then p_price * 100.0 else p_price end / v_pa.calibration_factor;

  update portfolio_assets set
    current_price    = v_raw,
    price_updated_at = now(),
    price_source     = 'MANUAL',
    price_as_of      = p_date
  where asset_id = p_asset;

  insert into manual_prices (user_id, asset_id, price, price_date) values (v_user, p_asset, p_price, p_date);

  return jsonb_build_object('asset_id', p_asset, 'ticker', v_pa.ticker, 'price', p_price, 'price_date', p_date,
                            'stale', fn_price_is_stale(v_pa.asset_type, now(), p_date, null));
end;
$$;

-- ----------------------------------------------------------------------------
-- 4. FUNDAMENTALS: anomaly inputs, state, industry
-- ----------------------------------------------------------------------------
alter table fundamentals
  add column if not exists sector                  text,
  add column if not exists industry                text,
  add column if not exists invested_capital_ttm    numeric(22, 2),
  add column if not exists invested_capital_annual numeric(22, 2),
  add column if not exists roic_annual_pct         numeric(10, 4),
  add column if not exists annual_period_end       date,
  add column if not exists data_suspect            boolean not null default false,
  add column if not exists suspect_reasons         text[],
  add column if not exists suspect_since           timestamptz;

comment on column fundamentals.data_suspect is
  'F1 (CR-003): provider values look inconsistent. Rules keep running; the user is asked to review.';

create table if not exists fundamentals_events (
  event_id    uuid        primary key default gen_random_uuid(),
  symbol      text        not null,
  occurred_at timestamptz not null default now(),
  kind        text        not null check (kind in ('SUSPECT', 'CLEARED')),
  reasons     text[],
  details     jsonb       not null default '{}'::jsonb
);
create index if not exists idx_fundamentals_events_symbol on fundamentals_events (symbol, occurred_at desc);

drop trigger if exists trg_fundamentals_events_no_mutation on fundamentals_events;
create trigger trg_fundamentals_events_no_mutation
  before update or delete on fundamentals_events
  for each row execute function fn_log_immutable();

alter table fundamentals_events enable row level security;
drop policy if exists p_fundamentals_events_read on fundamentals_events;
create policy p_fundamentals_events_read on fundamentals_events for select to authenticated using (true);
revoke all on fundamentals_events from anon;
revoke insert, update, delete, truncate, references, trigger on fundamentals_events from authenticated;
grant select on fundamentals_events to authenticated;

-- ----------------------------------------------------------------------------
-- 5. UI_PIPELINE_METRICS: freshness through fn_price_is_stale (same columns)
-- ----------------------------------------------------------------------------
create or replace view ui_pipeline_metrics
with (security_invoker = true)
as
with holdings as (
  select
    o.user_id,
    o.asset_id,
    sum(case o.transaction_type
          when 'BUY'              then  o.quantity
          when 'OPENING_POSITION' then  o.quantity
          when 'SELL'             then -o.quantity
          else 0
        end)                                                      as units_held,
    sum(case when o.transaction_type in ('BUY', 'OPENING_POSITION')
             then o.total_amount + o.fee else 0 end)              as gross_invested,
    min(o.executed_at) filter
        (where o.transaction_type in ('BUY', 'OPENING_POSITION')) as first_buy_at
  from ops_log o
  where o.asset_id is not null
    and o.transaction_type in ('BUY', 'SELL', 'OPENING_POSITION')
  group by o.user_id, o.asset_id
  having sum(case o.transaction_type
               when 'BUY'              then  o.quantity
               when 'OPENING_POSITION' then  o.quantity
               when 'SELL'             then -o.quantity
               else 0
             end) > 0                                             -- GOLDEN RULE #2
),
priced as (
  select
    h.user_id,
    h.asset_id,
    h.units_held,
    h.gross_invested,
    h.first_buy_at,
    pa.ticker,
    pa.data_symbol,
    pa.exchange,
    pa.asset_type,
    pa.moat,
    pa.is_legacy,
    pa.layer_code,
    pa.currency                                         as asset_currency,
    pa.price_updated_at,
    pa.price_as_of,
    case when pa.exchange = 'TASE'
         then (pa.current_price * pa.calibration_factor) / 100.0
         else  pa.current_price * pa.calibration_factor
    end                                                 as normalized_price,
    case when pa.exchange = 'TASE'
         then (pa.high_52w * pa.calibration_factor) / 100.0
         else  pa.high_52w * pa.calibration_factor
    end                                                 as normalized_high_52w,
    coalesce(s.base_currency, 'ILS')                    as base_currency,
    coalesce(s.market_data_ttl_minutes, 15)             as ttl_minutes,
    coalesce(s.single_stock_cap_pct, 5.00)              as cap_pct,
    coalesce(s.overweight_tolerance_pct, 1.00)          as overweight_tolerance_pct,
    al.display_name                                     as layer_name,
    al.target_weight_pct,
    coalesce(rp.stop_override_pct, al.trailing_stop_pct) as effective_stop_pct,
    al.audit_drawdown_pct,
    rp.peak_price,
    rp.protection_state,
    rp.entry_price,
    rp.entry_hwm,
    rp.quality_peak_since_entry,
    rp.next_audit_level,
    coalesce(rp.audit_latched, false)                   as audit_latched,
    rp.audit_reason,
    rp.audit_triggered_session,
    rp.last_audit_outcome,
    f.roic_ttm_pct,
    tpl.roic_floor_pct
  from holdings h
  join portfolio_assets pa on pa.asset_id = h.asset_id
  join allocation_layers al on al.user_id = pa.user_id
                           and al.layer_code = pa.layer_code
  left join user_settings s on s.user_id = h.user_id
  left join risk_profiles rp on rp.asset_id = h.asset_id
  left join fundamentals f on f.symbol = pa.data_symbol
  cross join lateral fn_quality_template(h.user_id) tpl
),
valued as (
  select
    p.*,
    fn_price_is_stale(p.asset_type, p.price_updated_at, p.price_as_of, p.ttl_minutes)
                                                        as is_stale,
    p.units_held * p.normalized_price                   as market_value_local,
    p.units_held * p.normalized_price * fn_fx_rate(p.asset_currency, p.base_currency)
                                                        as market_value_base,
    fn_available_cash_base(p.user_id)                   as available_cash_base,
    case
      when p.effective_stop_pct is null then null
      when p.protection_state = 'TRAILING' and p.peak_price > 0
        then p.peak_price  * (1 - p.effective_stop_pct / 100.0)
      when p.protection_state = 'RECOVERY' and p.entry_price > 0
        then p.entry_price * (1 - p.effective_stop_pct / 100.0)
    end                                                 as stop_price
  from priced p
),
totals as (
  select
    v.*,
    sum(v.market_value_base) over w_user                as invested_value_base,
    sum(v.market_value_base) over w_user
      + v.available_cash_base                           as total_capital_base,
    sum(v.market_value_base) over w_layer               as layer_value_base
  from valued v
  window
    w_user  as (partition by v.user_id),
    w_layer as (partition by v.user_id, v.layer_code)
),
flags as (
  select
    t.*,
    (t.market_value_base / nullif(t.total_capital_base, 0)) * 100      as weight_pct,
    (t.layer_value_base  / nullif(t.total_capital_base, 0)) * 100      as layer_pct,
    t.is_stale                                                          as f_stale,
    (t.stop_price is not null and t.normalized_price <= t.stop_price)   as f_sell,
    (t.audit_drawdown_pct is not null and t.audit_latched)              as f_audit,
    (t.is_legacy and (t.roic_ttm_pct < 8.0
                      or t.moat = 'NONE'
                      or t.last_audit_outcome = 'THESIS_BROKEN'))      as f_legacy_exit,
    (not t.is_legacy and t.audit_drawdown_pct is not null
       and t.roic_ttm_pct < t.roic_floor_pct)                          as f_degradation
  from totals t
),
locks as (
  select
    f.*,
    f.is_legacy                                                        as f_legacy_lock,
    (f.asset_type = 'STOCK' and f.weight_pct >= f.cap_pct)             as f_cap_lock,
    (f.layer_pct > f.target_weight_pct + f.overweight_tolerance_pct)   as f_overweight_lock
  from flags f
)
select
  l.user_id,
  l.asset_id,
  l.ticker,
  l.data_symbol,
  l.exchange,
  l.asset_type,
  l.moat,
  l.is_legacy,
  l.layer_code,
  l.layer_name,
  l.asset_currency,
  l.base_currency,
  l.units_held,
  round(l.normalized_price,    4)                       as normalized_price,
  round(l.normalized_high_52w, 4)                       as normalized_high_52w,
  round(l.market_value_local,  2)                       as market_value_local,
  round(l.market_value_base,   2)                       as market_value_base,
  round(l.invested_value_base, 2)                       as invested_value_base,
  round(l.available_cash_base, 2)                       as available_cash_base,
  round(l.total_capital_base,  2)                       as portfolio_value_base,
  round((l.available_cash_base
         / nullif(l.total_capital_base, 0)) * 100, 2)   as cash_weight_pct,
  round(l.weight_pct, 2)                                as current_weight_pct,
  round(l.layer_pct,  2)                                as layer_weight_pct,
  l.target_weight_pct,
  round(l.layer_pct - l.target_weight_pct, 2)           as layer_drift_pct,
  case when l.normalized_high_52w > 0
       then round((1 - l.normalized_price / l.normalized_high_52w) * 100, 2)
  end                                                   as drawdown_52w_pct,
  case when l.stop_price > 0
       then round(((l.normalized_price - l.stop_price) / l.stop_price) * 100, 2)
  end                                                   as distance_to_stop_pct,
  case when l.effective_stop_pct is not null then l.protection_state end
                                                        as protection_state,
  round(l.entry_price, 4)                               as entry_price,
  round(l.entry_hwm,   4)                               as entry_hwm,
  round(l.stop_price,  4)                               as stop_price,
  case when l.effective_stop_pct is null then null
       when l.protection_state = 'TRAILING' then 'TRAILING_STOP'
       else 'STOP_MARKET'
  end                                                   as stop_order_type,
  case when l.effective_stop_pct is not null and l.protection_state = 'RECOVERY'
       then round(l.entry_hwm, 4)
  end                                                   as alert_trigger_price,
  l.peak_price,
  l.price_updated_at,
  l.is_stale,

  -- Quality (R3-R5): populated for Quality-layer holdings
  case when l.audit_drawdown_pct is not null then round(l.quality_peak_since_entry, 4) end
                                                        as quality_peak_since_entry,
  case when l.audit_drawdown_pct is not null and l.quality_peak_since_entry > 0
       then round(l.quality_peak_since_entry * (1 - l.audit_drawdown_pct / 100.0), 4)
  end                                                   as audit_trigger_level,
  case when l.audit_drawdown_pct is not null then round(l.next_audit_level, 4) end
                                                        as next_audit_level,
  case when l.f_audit then l.audit_reason end           as audit_reason,
  case when l.f_audit then l.audit_triggered_session end as audit_triggered_session,
  l.last_audit_outcome,
  l.roic_ttm_pct,
  case when l.audit_drawdown_pct is not null then l.roic_floor_pct end
                                                        as roic_floor_pct,

  -- C2 headline: DATA_STALE > SELL_TRIGGERED > FUNDAMENTAL_AUDIT_REQUIRED
  --   > LEGACY_EXIT > FUNDAMENTAL_DEGRADATION > HOLD
  case
    when l.f_stale                       then 'DATA_STALE'
    when l.f_sell                        then 'SELL_TRIGGERED'
    when l.f_audit                       then 'FUNDAMENTAL_AUDIT_REQUIRED'
    when coalesce(l.f_legacy_exit, false) then 'LEGACY_EXIT'
    when coalesce(l.f_degradation, false) then 'FUNDAMENTAL_DEGRADATION'
    else 'HOLD'
  end                                                   as defense_status,

  -- C2 purchase permission: LEGACY_NO_ADD > CAP_LOCK > OVERWEIGHT_LOCK
  case
    when l.f_legacy_lock     then 'LEGACY_NO_ADD'
    when l.f_cap_lock        then 'CAP_LOCK'
    when l.f_overweight_lock then 'OVERWEIGHT_LOCK'
  end                                                   as buy_lock,

  -- C2 every active alert, so the UI never hides a co-occurring one
  array_remove(array[
    case when l.f_stale           then 'DATA_STALE' end,
    case when l.f_sell            then 'SELL_TRIGGERED' end,
    case when l.f_audit           then 'FUNDAMENTAL_AUDIT_REQUIRED' end,
    case when l.f_legacy_exit     then 'LEGACY_EXIT' end,
    case when l.f_degradation     then 'FUNDAMENTAL_DEGRADATION' end,
    case when l.f_legacy_lock     then 'LEGACY_NO_ADD' end,
    case when l.f_cap_lock        then 'CAP_LOCK' end,
    case when l.f_overweight_lock then 'OVERWEIGHT_LOCK' end
  ], null)                                              as active_alerts
from locks l;

-- ----------------------------------------------------------------------------
-- 6. IMPORT: per-layer wording of the unknown-date note
-- ----------------------------------------------------------------------------
create or replace function fn_import_portfolio(p_payload jsonb, p_dry_run boolean default true)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user      uuid := auth.uid();
  v_template  text;
  v_errors    jsonb := '[]'::jsonb;
  v_findings  jsonb := '[]'::jsonb;
  v_review    jsonb;
  v_counts    jsonb;
  h           record;
  c           record;
  v_asset     uuid;
  v_held      numeric;
  v_balance   numeric;
  v_has_cash  boolean;
  v_created   integer := 0;
  v_updated   integer := 0;
  v_positions integer := 0;
  v_cash_rows integer := 0;
  v_file      text := coalesce(nullif(btrim(p_payload->>'file_name'), ''), 'import');
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in to import';
  end if;
  select template into v_template from user_settings where user_id = v_user;
  if v_template is null then
    raise exception 'TEMPLATE_REQUIRED: choose a template before importing (the layers come from it)';
  end if;

  -- ---------------- Validation (nothing is written when any row fails) ----------------
  for h in
    select x.*
    from jsonb_to_recordset(coalesce(p_payload->'holdings', '[]'::jsonb)) as x(
      "row" integer, ticker text, exchange text, layer_code text, asset_type text, currency text,
      units numeric, avg_cost numeric, purchase_date date, moat text, is_legacy boolean,
      raw_price numeric, raw_high_52w numeric)
  loop
    if coalesce(btrim(h.ticker), '') = '' then
      v_errors := v_errors || jsonb_build_object('row', h."row", 'field', 'ticker', 'message', 'Ticker is required');
    end if;
    if h.exchange is null or h.exchange not in (select unnest(enum_range(null::exchange_code))::text) then
      v_errors := v_errors || jsonb_build_object('row', h."row", 'field', 'exchange',
        'message', 'Exchange must be one of: ' || array_to_string(enum_range(null::exchange_code)::text[], ', '));
    end if;
    if h.layer_code is null or not exists (select 1 from allocation_layers al
                                           where al.user_id = v_user and al.layer_code = h.layer_code) then
      v_errors := v_errors || jsonb_build_object('row', h."row", 'field', 'layer',
        'message', 'Layer must be CORE, SATELLITE or QUALITY');
    end if;
    if h.asset_type is null or h.asset_type not in ('STOCK', 'ETF', 'MUTUAL_FUND', 'INDEX_FUND') then
      v_errors := v_errors || jsonb_build_object('row', h."row", 'field', 'asset_type',
        'message', 'Asset type must be STOCK, ETF, MUTUAL_FUND or INDEX_FUND');
    end if;
    if h.currency is null or h.currency !~ '^[A-Z]{3}$' then
      v_errors := v_errors || jsonb_build_object('row', h."row", 'field', 'currency', 'message', 'Currency must be a 3-letter code (USD, ILS)');
    elsif h.exchange = 'TASE' and h.currency <> 'ILS' then
      v_errors := v_errors || jsonb_build_object('row', h."row", 'field', 'currency', 'message', 'TASE assets trade in ILS');
    end if;
    if h.units is null or h.units < 0 then
      v_errors := v_errors || jsonb_build_object('row', h."row", 'field', 'units', 'message', 'Units must be 0 or more (0 = watchlist only)');
    elsif h.units <> trunc(h.units) and h.asset_type in ('STOCK', 'ETF') then
      v_errors := v_errors || jsonb_build_object('row', h."row", 'field', 'units', 'message', 'Stocks and ETFs are whole shares only');
    end if;
    if coalesce(h.units, 0) > 0 and (h.avg_cost is null or h.avg_cost <= 0) then
      v_errors := v_errors || jsonb_build_object('row', h."row", 'field', 'avg_cost', 'message', 'Average cost is required when units > 0');
    end if;
    if h.purchase_date > current_date then
      v_errors := v_errors || jsonb_build_object('row', h."row", 'field', 'purchase_date', 'message', 'Purchase date cannot be in the future');
    end if;
    if h.moat is not null and h.moat not in ('WIDE', 'NARROW', 'NONE', 'UNRATED') then
      v_errors := v_errors || jsonb_build_object('row', h."row", 'field', 'moat', 'message', 'Moat must be WIDE, NARROW, NONE or UNRATED');
    end if;
  end loop;

  -- Duplicate assets inside the file
  v_errors := v_errors || coalesce((
    select jsonb_agg(jsonb_build_object('row', d.rows[2], 'field', 'ticker',
             'message', format('%s on %s appears more than once (rows %s)', d.ticker, d.exchange, array_to_string(d.rows, ', '))))
    from (select x->>'ticker' as ticker, x->>'exchange' as exchange,
                 array_agg((x->>'row')::int order by (x->>'row')::int) as rows
            from jsonb_array_elements(coalesce(p_payload->'holdings', '[]'::jsonb)) x
           group by 1, 2 having count(*) > 1) d), '[]'::jsonb);

  for c in
    select x.* from jsonb_to_recordset(coalesce(p_payload->'cash', '[]'::jsonb)) as x("row" integer, currency text, amount numeric)
  loop
    if c.currency is null or c.currency !~ '^[A-Z]{3}$' then
      v_errors := v_errors || jsonb_build_object('row', c."row", 'field', 'currency', 'sheet', 'Cash', 'message', 'Currency must be a 3-letter code');
    end if;
    if c.amount is null or c.amount < 0 then
      v_errors := v_errors || jsonb_build_object('row', c."row", 'field', 'amount', 'sheet', 'Cash', 'message', 'Amount must be 0 or more');
    end if;
  end loop;
  v_errors := v_errors || coalesce((
    select jsonb_agg(jsonb_build_object('row', null, 'field', 'currency', 'sheet', 'Cash',
             'message', format('Cash currency %s appears more than once', d.ccy)))
    from (select x->>'currency' as ccy from jsonb_array_elements(coalesce(p_payload->'cash', '[]'::jsonb)) x
           group by 1 having count(*) > 1) d), '[]'::jsonb);

  if jsonb_array_length(v_errors) > 0 then
    return jsonb_build_object('ok', false, 'dry_run', p_dry_run, 'errors', v_errors);
  end if;

  -- ---------------- Apply (rolled back at the end of a dry run) ----------------
  begin
    v_has_cash := exists (select 1 from ops_log o where o.user_id = v_user
                          and o.transaction_type in ('DEPOSIT', 'WITHDRAWAL', 'EXCHANGE', 'BUY', 'SELL',
                                                     'DIVIDEND', 'RECONCILIATION'));

    for h in
      select x.*
      from jsonb_to_recordset(p_payload->'holdings') as x(
        "row" integer, ticker text, exchange text, layer_code text, asset_type text, currency text,
        units numeric, avg_cost numeric, purchase_date date, moat text, is_legacy boolean,
        raw_price numeric, raw_high_52w numeric)
      order by x."row"
    loop
      select pa.asset_id into v_asset from portfolio_assets pa
       where pa.user_id = v_user and pa.ticker = upper(btrim(h.ticker)) and pa.exchange = h.exchange::exchange_code;

      if v_asset is null then
        insert into portfolio_assets (user_id, ticker, exchange, layer_code, currency, asset_type, moat, is_legacy)
        values (v_user, upper(btrim(h.ticker)), h.exchange::exchange_code, h.layer_code, h.currency,
                h.asset_type, coalesce(h.moat, 'UNRATED'), coalesce(h.is_legacy, false))
        returning asset_id into v_asset;
        v_created := v_created + 1;
      else
        update portfolio_assets set
          layer_code = h.layer_code,
          asset_type = h.asset_type,
          moat       = coalesce(h.moat, moat),
          is_legacy  = coalesce(h.is_legacy, is_legacy),
          is_active  = true
        where asset_id = v_asset;
        v_updated := v_updated + 1;
      end if;

      -- Preview only: the backend's live quote, so weights and statuses are real.
      if p_dry_run and h.raw_price is not null then
        update portfolio_assets set current_price = h.raw_price,
                                    high_52w = coalesce(h.raw_high_52w, high_52w),
                                    price_updated_at = now()
         where asset_id = v_asset;
      end if;

      v_held := fn_units_held(v_user, v_asset);
      if coalesce(h.units, 0) > 0 and v_held = 0 then
        insert into ops_log (user_id, executed_at, transaction_type, asset_symbol, asset_id,
                             quantity, price_per_unit, total_amount, currency, memo)
        values (v_user,
                case when h.purchase_date is null then now()
                     else (h.purchase_date + time '12:00') at time zone 'UTC' end,
                'OPENING_POSITION', upper(btrim(h.ticker)), v_asset,
                h.units, h.avg_cost, round(h.units * h.avg_cost, 2), h.currency,
                format('Imported from %s', v_file));
        v_positions := v_positions + 1;
        if h.purchase_date is null then
          update risk_profiles set purchase_date_unknown = true where asset_id = v_asset;
          v_findings := v_findings || jsonb_build_object('level', 'INFO', 'code', 'DATE_UNKNOWN',
            'ticker', upper(btrim(h.ticker)), 'row', h."row",
            'message', case
              when exists (select 1 from allocation_layers al where al.user_id = v_user
                            and al.layer_code = h.layer_code and al.audit_drawdown_pct is not null)
              then format('%s: no purchase date - recorded with today''s date; the Quality peak starts from the 52-week close high until you set the date',
                          upper(btrim(h.ticker)))
              else format('%s: no purchase date - recorded with today''s date; no effect on the %s layer rules (you can set the date later)',
                          upper(btrim(h.ticker)), h.layer_code)
            end);
        end if;
      elsif v_held > 0 and coalesce(h.units, 0) <> v_held then
        v_findings := v_findings || jsonb_build_object('level', 'WARN', 'code', 'UNITS_MISMATCH',
          'ticker', upper(btrim(h.ticker)), 'row', h."row", 'file_units', h.units, 'ledger_units', v_held,
          'message', format('%s: file has %s units, the ledger has %s - not changed; record the trade as BUY or SELL',
                            upper(btrim(h.ticker)), h.units, v_held));
      end if;
      v_asset := null;
    end loop;

    for c in
      select x.* from jsonb_to_recordset(coalesce(p_payload->'cash', '[]'::jsonb)) as x("row" integer, currency text, amount numeric)
      order by x."row"
    loop
      v_balance := fn_cash_balance(v_user, c.currency);
      if not v_has_cash then
        if c.amount > 0 then
          insert into ops_log (user_id, transaction_type, asset_symbol, total_amount, currency, memo)
          values (v_user, 'DEPOSIT', c.currency, c.amount, c.currency, format('Opening balance (imported from %s)', v_file));
          v_cash_rows := v_cash_rows + 1;
        end if;
      elsif v_balance <> c.amount then
        v_findings := v_findings || jsonb_build_object('level', 'WARN', 'code', 'CASH_MISMATCH',
          'currency', c.currency, 'row', c."row", 'file_amount', c.amount, 'ledger_amount', round(v_balance, 2),
          'message', format('Cash %s: file has %s, the ledger has %s - not changed; record a RECONCILIATION',
                            c.currency, c.amount, round(v_balance, 2)));
      end if;
    end loop;

    v_counts := jsonb_build_object('assets_created', v_created, 'assets_updated', v_updated,
                                   'opening_positions', v_positions, 'opening_cash_rows', v_cash_rows);
    v_review := fn_portfolio_review(v_user);

    if p_dry_run then
      raise exception using errcode = 'P0099', message = 'DRY_RUN_ROLLBACK';
    end if;

    insert into data_transfers (user_id, kind, file_name, summary)
    values (v_user, 'IMPORT', v_file,
            v_counts || jsonb_build_object('findings', jsonb_array_length(v_findings)
                                                       + jsonb_array_length(v_review->'findings')));
  exception
    when sqlstate 'P0099' then
      null;   -- dry run: every write above is rolled back; v_review / v_counts are kept
  end;

  return jsonb_build_object(
    'ok', true,
    'dry_run', p_dry_run,
    'counts', v_counts,
    'import_findings', v_findings,
    'review', v_review);
end;
$$;

-- ----------------------------------------------------------------------------
-- 7. PRIVILEGES
-- ----------------------------------------------------------------------------
revoke all on ui_pipeline_metrics from anon;
revoke insert, update, delete, truncate, references, trigger on ui_pipeline_metrics from authenticated;
grant select on ui_pipeline_metrics to authenticated;

revoke execute on function public.fn_tase_prev_session(date)                           from public, anon;
revoke execute on function public.fn_price_is_stale(text, timestamptz, date, integer)  from public, anon;
revoke execute on function public.fn_set_manual_price(uuid, numeric, date)             from public, anon;
revoke execute on function public.fn_import_portfolio(jsonb, boolean)                  from public, anon;
grant  execute on function public.fn_tase_prev_session(date)                           to authenticated, service_role;
grant  execute on function public.fn_price_is_stale(text, timestamptz, date, integer)  to authenticated, service_role;
grant  execute on function public.fn_set_manual_price(uuid, numeric, date)             to authenticated;
grant  execute on function public.fn_import_portfolio(jsonb, boolean)                  to authenticated;

-- ============================================================================
-- END OF PHASE 4d-1
-- ============================================================================
