-- ============================================================================
-- FORTFOLIO 2.0 - PHASE 2.2 (part 2 of 2): ALIGN THE SCHEMA WITH THE SPEC
-- Target: Supabase (PostgreSQL 15+). Apply AFTER 04_phase2_2_enum_values.sql.
-- Canonical rules: docs/spec/FORTFOLIO_SPEC.md (2026-11-29).
-- ============================================================================
-- C3  GR1 rewritten: the broker credit line is NOT cash. Zero margin = ledger
--     cash in the trade currency stays >= the operational buffer (in the
--     buffer's currency; >= 0 in any other currency). The credit line amount
--     is informational only and enters no calculation.
-- D1  RECONCILIATION: direction + required category (default UNEXPLAINED),
--     optional memo; exempt from GR1; not a deposit.
-- D2  OPENING_POSITION: creates units at the broker's average cost on the
--     original date; no cash effect; exempt from GR1.
-- R1  Moat: manual WIDE | NARROW | NONE | UNRATED (default UNRATED).
-- R5  Legacy Hold: user-set is_legacy; every BUY is a LEGACY_NO_ADD violation.
-- R6  Single-stock cap: a STOCK may not exceed single_stock_cap_pct (5%) of
--     invested + cash after the trade.
-- §6  Fee erosion: per-user fee schedules; a BUY whose expected fee exceeds
--     max_fee_erosion_pct of the trade is a FEE_EROSION violation.
-- Two-tier enforcement (approved 2026-11-29):
--     HARD (no bypass): zero margin, selling units the ledger does not hold.
--     SOFT (bypass only with ops_log.override_reason, kept visibly in the
--     ledger): single-stock cap, Legacy no-add, fee erosion. The ledger
--     records trades already executed at the broker, so a documented
--     override keeps it truthful instead of silently diverging.
-- C2  View status model: defense_status (headline) + buy_lock + active_alerts.
-- +   user_settings created automatically when a user signs up.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. USER SETTINGS: credit line (informational), buffer currency, cap, fees
-- ----------------------------------------------------------------------------
drop view if exists ui_pipeline_metrics;   -- references the columns replaced below

alter table user_settings
  add column if not exists credit_line_amount       numeric(14, 2) not null default 0
    check (credit_line_amount >= 0),
  add column if not exists credit_line_currency     char(3)        not null default 'ILS',
  add column if not exists operational_cash_buffer_currency char(3) not null default 'ILS',
  add column if not exists single_stock_cap_pct     numeric(5, 2)  not null default 5.00
    check (single_stock_cap_pct > 0 and single_stock_cap_pct <= 100),
  add column if not exists overweight_tolerance_pct numeric(5, 2)  not null default 1.00
    check (overweight_tolerance_pct >= 0),
  add column if not exists max_fee_erosion_pct      numeric(5, 2)  not null default 0.50
    check (max_fee_erosion_pct > 0 and max_fee_erosion_pct <= 100);

comment on column user_settings.credit_line_amount is
  'Broker credit line (e.g. 30,000 ILS at IBI). INFORMATIONAL ONLY: not cash, never in buying power or any denominator (GR1, spec C3).';

-- The old reserve was subtracted from real cash (C3). Carry its value over as
-- the informational credit line, then remove it.
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = 'user_settings'
               and column_name = 'emergency_reserve_amount') then
    execute 'update user_settings
                set credit_line_amount   = emergency_reserve_amount,
                    credit_line_currency = emergency_reserve_currency';
    execute 'alter table user_settings drop column emergency_reserve_amount';
    execute 'alter table user_settings drop column emergency_reserve_currency';
  end if;
end $$;

-- ----------------------------------------------------------------------------
-- 2. FEE SCHEDULES (per user, per market) - spec §6
-- ----------------------------------------------------------------------------
create table if not exists fee_schedules (
  user_id       uuid          not null references auth.users (id) on delete cascade,
  market        text          not null check (market in ('US', 'TASE', 'OTHER')),
  fixed_fee     numeric(10, 2) not null default 0 check (fixed_fee >= 0),
  rate_pct      numeric(7, 4)  not null default 0 check (rate_pct >= 0),
  min_fee       numeric(10, 2) not null default 0 check (min_fee >= 0),
  fee_currency  char(3)        not null,
  primary key (user_id, market)
);

comment on table fee_schedules is
  'Expected broker fee per trade = greatest(fixed_fee + amount * rate_pct / 100, min_fee), in fee_currency. No row = no fee-erosion check.';

alter table fee_schedules enable row level security;
drop policy if exists p_fee_schedules_own on fee_schedules;
create policy p_fee_schedules_own on fee_schedules
  for all using (user_id = auth.uid()) with check (user_id = auth.uid());
revoke truncate on fee_schedules from anon, authenticated;

-- ----------------------------------------------------------------------------
-- 3. ASSET REGISTRY: asset type (R6), Moat (R1), Legacy (R5)
-- ----------------------------------------------------------------------------
alter table portfolio_assets
  add column if not exists asset_type text,
  add column if not exists moat       text not null default 'UNRATED',
  add column if not exists is_legacy  boolean not null default false;

update portfolio_assets set asset_type = 'STOCK' where asset_type is null;  -- none expected (fresh DB)
alter table portfolio_assets alter column asset_type set not null;

alter table portfolio_assets drop constraint if exists portfolio_assets_asset_type_check;
alter table portfolio_assets add constraint portfolio_assets_asset_type_check
  check (asset_type in ('STOCK', 'ETF', 'MUTUAL_FUND', 'INDEX_FUND'));
alter table portfolio_assets drop constraint if exists portfolio_assets_moat_check;
alter table portfolio_assets add constraint portfolio_assets_moat_check
  check (moat in ('WIDE', 'NARROW', 'NONE', 'UNRATED'));

comment on column portfolio_assets.moat is 'Manual Moat rating per user (R1). Never derived from data.';
comment on column portfolio_assets.is_legacy is 'User-set Legacy Hold (R5): every BUY is a LEGACY_NO_ADD violation.';

-- Users manage the registry fields, never the market snapshot (03 / S2).
grant insert (asset_type, moat, is_legacy) on portfolio_assets to authenticated;
grant update (asset_type, moat, is_legacy) on portfolio_assets to authenticated;

-- ----------------------------------------------------------------------------
-- 4. LEDGER COLUMNS AND CONSTRAINTS for the new types
-- ----------------------------------------------------------------------------
alter table ops_log
  add column if not exists reconciliation_direction text
    check (reconciliation_direction in ('IN', 'OUT')),
  add column if not exists reconciliation_category  text
    check (reconciliation_category in ('INTEREST', 'FEES', 'DIVIDEND_TAX', 'FX', 'UNEXPLAINED')),
  add column if not exists override_reason text;

comment on column ops_log.override_reason is
  'Documented bypass of a SOFT rule (single-stock cap, Legacy no-add, fee erosion). Required to log a violating BUY; visible in the ledger.';

-- Units-creating rows need an asset, a quantity and a price.
alter table ops_log drop constraint if exists chk_trade_fields;
alter table ops_log add constraint chk_trade_fields check (
  transaction_type not in ('BUY', 'SELL', 'OPENING_POSITION')
  or (asset_id is not null and quantity is not null and price_per_unit is not null)
);

alter table ops_log drop constraint if exists chk_reconciliation_fields;
alter table ops_log add constraint chk_reconciliation_fields check (
  (transaction_type = 'RECONCILIATION'
     and reconciliation_direction is not null
     and reconciliation_category is not null)
  or (transaction_type <> 'RECONCILIATION'
     and reconciliation_direction is null
     and reconciliation_category is null)
);

-- ----------------------------------------------------------------------------
-- 5. LEDGER ARITHMETIC
-- ----------------------------------------------------------------------------
create or replace function fn_cash_balance(p_user uuid, p_currency char(3))
returns numeric
language sql
stable
set search_path = public
as $$
  select coalesce(sum(
    case
      when o.currency = p_currency then
        case o.transaction_type
          when 'DEPOSIT'          then  o.total_amount - o.fee
          when 'DIVIDEND'         then  o.total_amount - o.fee
          when 'SELL'             then  o.total_amount - o.fee
          when 'WITHDRAWAL'       then -(o.total_amount + o.fee)
          when 'BUY'              then -(o.total_amount + o.fee)
          when 'EXCHANGE'         then -(o.total_amount + o.fee)   -- source side
          when 'RECONCILIATION'   then case o.reconciliation_direction
                                         when 'IN'  then  o.total_amount
                                         when 'OUT' then -o.total_amount
                                       end
          when 'OPENING_POSITION' then 0                           -- no cash effect (D2)
        end
      when o.transaction_type = 'EXCHANGE' and o.asset_symbol = p_currency
        then o.total_amount * o.fx_rate                            -- target side
      else 0
    end), 0)
  from ops_log o
  where o.user_id = p_user;
$$;

create or replace function fn_units_held(p_user uuid, p_asset uuid)
returns numeric
language sql
stable
set search_path = public
as $$
  select coalesce(sum(
    case o.transaction_type
      when 'BUY'              then  o.quantity
      when 'OPENING_POSITION' then  o.quantity
      when 'SELL'             then -o.quantity
      else 0
    end), 0)
  from ops_log o
  where o.user_id = p_user
    and o.asset_id = p_asset;
$$;

-- Rate converting 1 unit of p_from into p_to (1 when equal, null when unknown).
create or replace function fn_fx_rate(p_from char(3), p_to char(3))
returns numeric
language sql
stable
set search_path = public
as $$
  select case when p_from = p_to then 1.0
              else (select rate from fx_rates where base_currency = p_from and quote_currency = p_to)
         end;
$$;

-- Cash available for weights (spec §5): all ledger cash in base currency,
-- credit line NOT included, negative total counts as 0. Currencies without
-- an FX rate are skipped (cannot be valued).
create or replace function fn_available_cash_base(p_user uuid)
returns numeric
language sql
stable
set search_path = public
as $$
  with ccy as (
    select distinct o.currency as c from ops_log o where o.user_id = p_user
    union
    select distinct o.asset_symbol::char(3) from ops_log o
    where o.user_id = p_user and o.transaction_type = 'EXCHANGE'
  ),
  base as (
    select coalesce((select base_currency from user_settings where user_id = p_user), 'ILS') as b
  )
  select greatest(coalesce(sum(fn_cash_balance(p_user, ccy.c) * fn_fx_rate(ccy.c, base.b)), 0), 0)
  from ccy, base;
$$;

create or replace function fn_market_for_exchange(p_exchange exchange_code)
returns text
language sql
immutable
set search_path = public
as $$
  select case p_exchange
           when 'TASE'   then 'TASE'
           when 'NYSE'   then 'US'
           when 'NASDAQ' then 'US'
           when 'ARCA'   then 'US'
           else 'OTHER'
         end;
$$;

-- Expected fee for a trade of p_amount (in p_trade_currency), converted into
-- the trade currency. Null when the user has no schedule for the market or
-- the FX rate is unknown (=> the fee-erosion rule is not evaluated).
create or replace function fn_expected_fee(p_user uuid, p_asset uuid, p_amount numeric, p_trade_currency char(3))
returns numeric
language sql
stable
set search_path = public
as $$
  select greatest(fs.fixed_fee * fn_fx_rate(fs.fee_currency, p_trade_currency)
                    + p_amount * fs.rate_pct / 100.0,
                  fs.min_fee * fn_fx_rate(fs.fee_currency, p_trade_currency))
  from portfolio_assets pa
  join fee_schedules fs on fs.user_id = p_user
                       and fs.market  = fn_market_for_exchange(pa.exchange)
  where pa.asset_id = p_asset;
$$;

-- ----------------------------------------------------------------------------
-- 6. RULE ENFORCEMENT (two tiers)
-- ----------------------------------------------------------------------------
create or replace function fn_enforce_golden_rules()
returns trigger
language plpgsql
set search_path = public
as $$
declare
  v_settings      user_settings%rowtype;
  v_has_settings  boolean;
  v_floor         numeric := 0;
  v_available     numeric;
  v_held          numeric;
  v_asset         portfolio_assets%rowtype;
  v_violations    text[] := '{}';
  v_base          char(3);
  v_fx            numeric;
  v_trade_base    numeric;
  v_fee_base      numeric;
  v_invested      numeric;
  v_cash          numeric;
  v_asset_value   numeric;
  v_post_weight   numeric;
  v_expected_fee  numeric;
begin
  select * into v_settings from user_settings where user_id = new.user_id;
  v_has_settings := found;

  -- RECONCILIATION category defaults to UNEXPLAINED (D1).
  if new.transaction_type = 'RECONCILIATION' and new.reconciliation_category is null then
    new.reconciliation_category := 'UNEXPLAINED';
  end if;

  -- ---------------- HARD 1: zero margin (GR1, C3) ----------------
  -- RECONCILIATION and OPENING_POSITION are exempt: they record reality.
  if new.transaction_type in ('BUY', 'WITHDRAWAL', 'EXCHANGE') then
    if v_has_settings and new.currency = v_settings.operational_cash_buffer_currency then
      v_floor := v_settings.operational_cash_buffer;
    end if;
    v_available := fn_cash_balance(new.user_id, new.currency) - v_floor;
    if (new.total_amount + new.fee) > v_available then
      raise exception
        'ZERO_MARGIN_VIOLATION: transaction requires % % but only % % is available above the % operational buffer (the broker credit line is never cash)',
        (new.total_amount + new.fee), new.currency, greatest(v_available, 0), new.currency, v_floor;
    end if;
  end if;

  -- ---------------- HARD 2: no ghost sells (GR2) ----------------
  if new.transaction_type = 'SELL' then
    v_held := fn_units_held(new.user_id, new.asset_id);
    if new.quantity > v_held then
      raise exception
        'NO_GHOST_ASSETS_VIOLATION: attempting to sell % units but ops_log proves only % units held',
        new.quantity, v_held;
    end if;
  end if;

  -- ---------------- SOFT rules: BUY only ----------------
  if new.transaction_type = 'BUY' then
    select * into v_asset from portfolio_assets where asset_id = new.asset_id;

    -- R5 Legacy Hold: no adds.
    if v_asset.is_legacy then
      v_violations := array_append(v_violations, 'LEGACY_NO_ADD');
    end if;

    -- R6 single-stock cap, measured after the trade.
    if v_asset.asset_type = 'STOCK' then
      v_base := coalesce(v_settings.base_currency, 'ILS');
      v_fx   := fn_fx_rate(new.currency, v_base);
      if v_fx is not null then
        v_trade_base := new.total_amount * v_fx;
        v_fee_base   := new.fee * v_fx;
        select coalesce(sum(market_value_base), 0),
               coalesce(sum(market_value_base) filter (where asset_id = new.asset_id), 0)
          into v_invested, v_asset_value
          from ui_pipeline_metrics
         where user_id = new.user_id;
        v_cash := fn_available_cash_base(new.user_id);
        -- invested grows by the trade, cash shrinks by trade + fee:
        v_post_weight := (v_asset_value + v_trade_base)
                         / nullif(v_invested + v_cash - v_fee_base, 0) * 100;
        if v_post_weight > coalesce(v_settings.single_stock_cap_pct, 5.00) then
          v_violations := array_append(v_violations, 'CAP_LOCK');
        end if;
      end if;
    end if;

    -- §6 fee erosion.
    v_expected_fee := fn_expected_fee(new.user_id, new.asset_id, new.total_amount, new.currency);
    if v_expected_fee is not null
       and v_expected_fee / new.total_amount * 100 > coalesce(v_settings.max_fee_erosion_pct, 0.50) then
      v_violations := array_append(v_violations, 'FEE_EROSION');
    end if;

    if cardinality(v_violations) > 0 and nullif(btrim(new.override_reason), '') is null then
      raise exception
        'RULE_VIOLATION: % - this BUY breaks the constitution. To record a trade already executed at the broker, provide override_reason (it stays visible in the ledger).',
        array_to_string(v_violations, ', ');
    end if;
  end if;

  return new;
end;
$$;

-- ----------------------------------------------------------------------------
-- 7. POSITION CYCLE: OPENING_POSITION opens a cycle like a BUY
-- ----------------------------------------------------------------------------
create or replace function fn_open_position_cycle()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_units_before numeric;
  v_hwm          numeric;
  v_state        text;
begin
  if new.transaction_type not in ('BUY', 'OPENING_POSITION') then
    return null;
  end if;

  v_units_before := fn_units_held(new.user_id, new.asset_id) - new.quantity;
  if v_units_before > 0 then
    return null;   -- add-on inside an open cycle: protection state untouched
  end if;

  v_hwm := fn_normalized_high_52w(new.asset_id);
  if v_hwm is not null and new.price_per_unit >= v_hwm then
    v_state := 'TRAILING';
  else
    v_state := 'RECOVERY';
  end if;

  insert into risk_profiles as rp
    (asset_id, protection_state, entry_price, entry_hwm,
     position_opened_at, breakout_at, peak_price, peak_updated_at)
  values
    (new.asset_id, v_state, new.price_per_unit, v_hwm,
     new.executed_at,
     case when v_state = 'TRAILING' then new.executed_at end,
     case when v_state = 'TRAILING' then new.price_per_unit end,
     case when v_state = 'TRAILING' then now() end)
  on conflict (asset_id) do update set
    protection_state   = excluded.protection_state,
    entry_price        = excluded.entry_price,
    entry_hwm          = excluded.entry_hwm,
    position_opened_at = excluded.position_opened_at,
    breakout_at        = excluded.breakout_at,
    peak_price         = excluded.peak_price,
    peak_updated_at    = excluded.peak_updated_at;

  return null;
end;
$$;

-- ----------------------------------------------------------------------------
-- 8. user_settings ON SIGNUP (finding of 2026-11-22: a user without settings
--    had no buffer and no cap)
-- ----------------------------------------------------------------------------
create or replace function fn_handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.user_settings (user_id) values (new.id)
  on conflict (user_id) do nothing;
  return new;
end;
$$;

drop trigger if exists trg_auth_users_create_settings on auth.users;
create trigger trg_auth_users_create_settings
  after insert on auth.users
  for each row execute function fn_handle_new_user();

-- Backfill users created before this trigger existed.
insert into user_settings (user_id)
select u.id from auth.users u
on conflict (user_id) do nothing;

-- ----------------------------------------------------------------------------
-- 9. UI_PIPELINE_METRICS v2.2
-- ----------------------------------------------------------------------------
-- Changes vs 2.1: OPENING_POSITION counts as units; available cash excludes
-- nothing but negative totals (C3); + asset_type, moat, is_legacy;
-- + buy_lock (LEGACY_NO_ADD > CAP_LOCK > OVERWEIGHT_LOCK) and active_alerts.
-- LEGACY_EXIT / FUNDAMENTAL_DEGRADATION need ROIC (Phase 3) and are not
-- produced yet; the Quality AUDIT anchor moves to the peak since entry in
-- Phase 3 (R3) - until then it stays on the 52-week high.
create view ui_pipeline_metrics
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
    rp.entry_hwm
  from holdings h
  join portfolio_assets pa on pa.asset_id = h.asset_id
  join allocation_layers al on al.user_id = pa.user_id
                           and al.layer_code = pa.layer_code
  left join user_settings s on s.user_id = h.user_id
  left join risk_profiles rp on rp.asset_id = h.asset_id
),
valued as (
  select
    p.*,
    (p.price_updated_at is null
     or p.price_updated_at < now() - make_interval(mins => p.ttl_minutes))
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
    (t.audit_drawdown_pct is not null
       and t.normalized_high_52w > 0
       and (1 - t.normalized_price / t.normalized_high_52w) * 100 >= t.audit_drawdown_pct)
                                                                        as f_audit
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

  -- C2 headline: DATA_STALE > SELL_TRIGGERED > FUNDAMENTAL_AUDIT_REQUIRED
  --   > (LEGACY_EXIT > FUNDAMENTAL_DEGRADATION: Phase 3) > HOLD
  case
    when l.f_stale then 'DATA_STALE'
    when l.f_sell  then 'SELL_TRIGGERED'
    when l.f_audit then 'FUNDAMENTAL_AUDIT_REQUIRED'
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
    case when l.f_legacy_lock     then 'LEGACY_NO_ADD' end,
    case when l.f_cap_lock        then 'CAP_LOCK' end,
    case when l.f_overweight_lock then 'OVERWEIGHT_LOCK' end
  ], null)                                              as active_alerts
from locks l;

grant select on ui_pipeline_metrics to authenticated;

-- ----------------------------------------------------------------------------
-- 10. FUNCTION PRIVILEGES (Security Advisor lints 0028 / 0029)
-- ----------------------------------------------------------------------------
revoke execute on function public.fn_handle_new_user()          from public, anon, authenticated;
revoke execute on function public.fn_open_position_cycle()      from public, anon, authenticated;
revoke execute on function public.fn_enforce_golden_rules()     from public, anon, authenticated;

-- ============================================================================
-- END OF PHASE 2.2
-- ============================================================================
