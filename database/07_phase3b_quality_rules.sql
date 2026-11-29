-- ============================================================================
-- FORTFOLIO 2.0 - PHASE 3b: QUALITY RULES
-- Target: Supabase (PostgreSQL 15+). Apply AFTER 06.
-- Spec: docs/spec/FORTFOLIO_SPEC.md §3.3 R2-R5, §8, §9.
-- ============================================================================
-- A Quality layer is any layer with audit_drawdown_pct set (generic DNA).
--
-- Template until Phase 4 (approved 2026-11-29): a user with a funded
-- trailing-stop (Satellite) layer runs Tactical (ROIC > 8%); otherwise
-- Hyper-Quality (ROIC > 15% + Capital Light).
--
-- R2  ui_quality_value_zone: PASS / FAIL / UNKNOWN per gate, classification
--     INVALIDATED (quality gate) / WATCH (price or portfolio gate) /
--     VALUE_ZONE / LEGACY. Unknown fails its gate.
-- R3  FUNDAMENTAL AUDIT state in risk_profiles, advanced once per completed
--     session by fn_quality_daily (service role only):
--       peak since entry (normalized local currency, only rises)
--       DRAWDOWN    close <= peak x (1 - audit%)          (while armed)
--       STEP        close <= next_audit_level             (after "intact")
--       POST_EARNINGS 3rd completed session after a new report
--     Latch until the user marks the audit (fn_mark_quality_audit).
--     "Thesis intact" below the line -> step = close x (1 - audit%), line
--     disarmed until a close back above it. "Thesis broken" -> is_legacy =
--     true (decision 2026-11-29) and LEGACY_EXIT. Never a sell.
--     Every mark goes to quality_audits (append-only).
-- R4  FUNDAMENTAL_DEGRADATION: ROIC TTM < template floor (not for Legacy).
-- R5  LEGACY_EXIT: Legacy and (ROIC TTM < 8% or Moat NONE or last audit =
--     thesis broken).
-- The AUDIT status in ui_pipeline_metrics now comes from the latch, no longer
-- from the 52-week high.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. AUDIT STATE (risk_profiles, server-owned) + AUDIT LOG
-- ----------------------------------------------------------------------------
alter table risk_profiles
  add column if not exists quality_peak_since_entry numeric(18, 6)
    check (quality_peak_since_entry is null or quality_peak_since_entry > 0),
  add column if not exists drawdown_armed        boolean not null default true,
  add column if not exists next_audit_level      numeric(18, 6)
    check (next_audit_level is null or next_audit_level > 0),
  add column if not exists audit_latched         boolean not null default false,
  add column if not exists audit_reason          text
    check (audit_reason in ('DRAWDOWN', 'STEP', 'POST_EARNINGS')),
  add column if not exists audit_triggered_session date,
  add column if not exists report_baseline_date  date,
  add column if not exists last_audit_outcome    text
    check (last_audit_outcome in ('THESIS_INTACT', 'THESIS_BROKEN')),
  add column if not exists quality_last_session  date;

comment on column risk_profiles.quality_peak_since_entry is
  'R3: highest completed daily close since the position cycle opened (or the entry price), normalized local currency. Only rises.';
comment on column risk_profiles.audit_latched is
  'R3: FUNDAMENTAL_AUDIT_REQUIRED latch. Cleared only by fn_mark_quality_audit, never by price.';
comment on column risk_profiles.quality_last_session is
  'R3: last completed session processed by fn_quality_daily (idempotency key).';

create table if not exists quality_audits (
  audit_id          uuid        primary key default gen_random_uuid(),
  user_id           uuid        not null references auth.users (id) on delete cascade,
  asset_id          uuid        not null references portfolio_assets (asset_id) on delete cascade,
  audited_at        timestamptz not null default now(),
  outcome           text        not null check (outcome in ('THESIS_INTACT', 'THESIS_BROKEN')),
  trigger_reason    text        check (trigger_reason in ('DRAWDOWN', 'STEP', 'POST_EARNINGS')),
  triggered_session date,
  close_at_mark     numeric(18, 6),
  peak_at_mark      numeric(18, 6),
  next_audit_level  numeric(18, 6),
  note              text
);

create index if not exists idx_quality_audits_asset on quality_audits (asset_id, audited_at desc);

create or replace function fn_quality_audits_immutable()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  raise exception 'APPEND_ONLY_VIOLATION: quality_audits rows are never updated or deleted';
end;
$$;

drop trigger if exists trg_quality_audits_no_mutation on quality_audits;
create trigger trg_quality_audits_no_mutation
  before update or delete on quality_audits
  for each row execute function fn_quality_audits_immutable();

alter table quality_audits enable row level security;
drop policy if exists p_quality_audits_select_own on quality_audits;
create policy p_quality_audits_select_own on quality_audits
  for select to authenticated using (user_id = auth.uid());

revoke all on quality_audits from anon;
revoke insert, update, delete, truncate, references, trigger on quality_audits from authenticated;
grant select on quality_audits to authenticated;

-- ----------------------------------------------------------------------------
-- 2. HELPERS
-- ----------------------------------------------------------------------------
-- Interim template (Phase 4 replaces it with the stored template).
create or replace function fn_quality_template(p_user uuid)
returns table (template text, roic_floor_pct numeric, capital_light_required boolean)
language sql
stable
set search_path = public
as $$
  select case when t.has_satellite then 'TACTICAL' else 'HYPER_QUALITY' end,
         case when t.has_satellite then 8.0 else 15.0 end::numeric,
         not t.has_satellite
  from (select exists (select 1 from allocation_layers al
                       where al.user_id = p_user
                         and al.trailing_stop_pct is not null
                         and al.target_weight_pct > 0) as has_satellite) t;
$$;

-- RAW provider close -> normalized local currency (same formula as current_price).
create or replace function fn_normalize_price(p_asset uuid, p_raw numeric)
returns numeric
language sql
stable
set search_path = public
as $$
  select case when pa.exchange = 'TASE'
              then (p_raw * pa.calibration_factor) / 100.0
              else  p_raw * pa.calibration_factor
         end
  from portfolio_assets pa
  where pa.asset_id = p_asset;
$$;

-- ----------------------------------------------------------------------------
-- 3. DAILY QUALITY JOB (service role only)
-- ----------------------------------------------------------------------------
create or replace function fn_quality_daily(p_asset uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_pa        portfolio_assets%rowtype;
  v_rp        risk_profiles%rowtype;
  v_dd        numeric;
  v_mult      numeric;
  v_latest    date;
  v_from      date;
  v_opened    date;
  v_peak      numeric;
  v_report    date;
  v_close     record;
  v_c         numeric;
  v_line      numeric;
  v_n         integer;
  v_processed integer := 0;
  v_new_latch boolean := false;
begin
  select * into v_pa from portfolio_assets where asset_id = p_asset;
  if not found then
    return jsonb_build_object('asset_id', p_asset, 'skipped', 'NOT_FOUND');
  end if;

  select al.audit_drawdown_pct into v_dd
    from allocation_layers al
   where al.user_id = v_pa.user_id and al.layer_code = v_pa.layer_code;
  if v_dd is null then
    return jsonb_build_object('asset_id', p_asset, 'skipped', 'NOT_QUALITY_LAYER');
  end if;
  v_mult := 1 - v_dd / 100.0;

  if fn_units_held(v_pa.user_id, p_asset) <= 0 then
    return jsonb_build_object('asset_id', p_asset, 'skipped', 'NOT_HELD');
  end if;

  select max(session_date) into v_latest from daily_closes where symbol = v_pa.data_symbol;
  if v_latest is null then
    return jsonb_build_object('asset_id', p_asset, 'symbol', v_pa.data_symbol, 'skipped', 'NO_CLOSES');
  end if;

  select * into v_rp from risk_profiles where asset_id = p_asset for update;
  if not found then
    insert into risk_profiles (asset_id) values (p_asset) returning * into v_rp;
  end if;

  if v_rp.quality_last_session is not null and v_rp.quality_last_session >= v_latest then
    return jsonb_build_object('asset_id', p_asset, 'symbol', v_pa.data_symbol, 'skipped', 'UP_TO_DATE',
                              'session', v_latest);
  end if;

  select f.last_report_date into v_report from fundamentals f where f.symbol = v_pa.data_symbol;

  -- ---- Initialization: peak since the cycle opened; only the latest close is evaluated.
  if v_rp.quality_peak_since_entry is null then
    v_opened := coalesce(
      v_rp.position_opened_at,
      (select min(o.executed_at) from ops_log o
        where o.asset_id = p_asset and o.transaction_type in ('BUY', 'OPENING_POSITION'))
    )::date;
    select max(fn_normalize_price(p_asset, dc.close)) into v_peak
      from daily_closes dc
     where dc.symbol = v_pa.data_symbol and dc.session_date >= v_opened;
    if v_peak is null then
      select fn_normalize_price(p_asset, s.high_close_252) into v_peak
        from symbol_price_stats s where s.symbol = v_pa.data_symbol;
    end if;
    v_rp.quality_peak_since_entry := greatest(v_peak, v_rp.entry_price);  -- greatest() skips nulls
    v_rp.drawdown_armed := true;
    v_rp.report_baseline_date := v_report;   -- the first report seen is a baseline only
    v_from := v_latest - 1;
  else
    v_from := coalesce(v_rp.quality_last_session, v_latest - 1);
  end if;

  -- ---- One step per completed session, oldest first.
  for v_close in
    select dc.session_date, dc.close from daily_closes dc
     where dc.symbol = v_pa.data_symbol and dc.session_date > v_from
     order by dc.session_date
  loop
    v_c := fn_normalize_price(p_asset, v_close.close);
    v_processed := v_processed + 1;
    v_rp.quality_peak_since_entry := greatest(v_rp.quality_peak_since_entry, v_c);
    v_line := v_rp.quality_peak_since_entry * v_mult;

    -- Post-earnings: a report newer than the baseline.
    if v_report is not null
       and (v_rp.report_baseline_date is null or v_report > v_rp.report_baseline_date) then
      if v_rp.report_baseline_date is null or v_rp.audit_latched then
        v_rp.report_baseline_date := v_report;          -- baseline, or covered by the pending audit
      else
        select count(*) into v_n from daily_closes dc
         where dc.symbol = v_pa.data_symbol
           and dc.session_date > v_report and dc.session_date <= v_close.session_date;
        if v_n >= 3 then
          v_rp.audit_latched := true;
          v_rp.audit_reason := 'POST_EARNINGS';
          v_rp.audit_triggered_session := v_close.session_date;
          v_rp.report_baseline_date := v_report;
          v_new_latch := true;
        end if;
      end if;
    end if;

    if not v_rp.audit_latched then
      if v_rp.drawdown_armed and v_c <= v_line then
        v_rp.audit_latched := true;
        v_rp.audit_reason := 'DRAWDOWN';
        v_rp.audit_triggered_session := v_close.session_date;
        v_new_latch := true;
      elsif not v_rp.drawdown_armed and v_c > v_line then
        v_rp.drawdown_armed := true;                   -- back above the line: re-arm, cancel the step
        v_rp.next_audit_level := null;
      elsif v_rp.next_audit_level is not null and v_c <= v_rp.next_audit_level then
        v_rp.audit_latched := true;
        v_rp.audit_reason := 'STEP';
        v_rp.audit_triggered_session := v_close.session_date;
        v_new_latch := true;
      end if;
    end if;
  end loop;

  update risk_profiles set
    quality_peak_since_entry = v_rp.quality_peak_since_entry,
    drawdown_armed           = v_rp.drawdown_armed,
    next_audit_level         = v_rp.next_audit_level,
    audit_latched            = v_rp.audit_latched,
    audit_reason             = v_rp.audit_reason,
    audit_triggered_session  = v_rp.audit_triggered_session,
    report_baseline_date     = v_rp.report_baseline_date,
    quality_last_session     = v_latest
  where asset_id = p_asset;

  return jsonb_build_object(
    'asset_id', p_asset, 'symbol', v_pa.data_symbol, 'session', v_latest,
    'sessions_processed', v_processed,
    'peak', round(v_rp.quality_peak_since_entry, 4),
    'audit_latched', v_rp.audit_latched, 'audit_reason', v_rp.audit_reason,
    'new_audit', v_new_latch);
end;
$$;

create or replace function fn_quality_daily_all()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_asset   uuid;
  v_results jsonb := '[]'::jsonb;
begin
  for v_asset in
    select pa.asset_id
      from portfolio_assets pa
      join allocation_layers al on al.user_id = pa.user_id and al.layer_code = pa.layer_code
     where pa.is_active and al.audit_drawdown_pct is not null
     order by pa.asset_id
  loop
    v_results := v_results || fn_quality_daily(v_asset);
  end loop;
  return v_results;
end;
$$;

-- ----------------------------------------------------------------------------
-- 4. MARK AUDITED (end user, own assets only)
-- ----------------------------------------------------------------------------
create or replace function fn_mark_quality_audit(p_asset uuid, p_outcome text, p_note text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user  uuid := auth.uid();
  v_pa    portfolio_assets%rowtype;
  v_rp    risk_profiles%rowtype;
  v_dd    numeric;
  v_mult  numeric;
  v_close numeric;
  v_next  numeric;
  v_armed boolean;
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in to mark an audit';
  end if;
  if p_outcome is null or p_outcome not in ('THESIS_INTACT', 'THESIS_BROKEN') then
    raise exception 'INVALID_OUTCOME: outcome must be THESIS_INTACT or THESIS_BROKEN';
  end if;

  select * into v_pa from portfolio_assets where asset_id = p_asset and user_id = v_user;
  if not found then
    raise exception 'ASSET_NOT_FOUND: no such asset in your portfolio';
  end if;

  select * into v_rp from risk_profiles where asset_id = p_asset for update;
  if not found or not v_rp.audit_latched then
    raise exception 'NO_PENDING_AUDIT: this asset has no FUNDAMENTAL_AUDIT_REQUIRED to close';
  end if;

  select al.audit_drawdown_pct into v_dd
    from allocation_layers al where al.user_id = v_user and al.layer_code = v_pa.layer_code;
  v_mult := 1 - coalesce(v_dd, 15) / 100.0;

  select fn_normalize_price(p_asset, dc.close) into v_close
    from daily_closes dc where dc.symbol = v_pa.data_symbol
   order by dc.session_date desc limit 1;

  if p_outcome = 'THESIS_INTACT' then
    if v_close is not null and v_rp.quality_peak_since_entry is not null
       and v_close <= v_rp.quality_peak_since_entry * v_mult then
      v_next  := round(v_close * v_mult, 6);    -- step below the current close
      v_armed := false;                          -- line re-arms on a close back above it
    else
      v_next  := null;                           -- already above the line: normal state
      v_armed := true;
    end if;
  else
    v_next  := null;
    v_armed := true;
    update portfolio_assets set is_legacy = true where asset_id = p_asset;   -- decision 2026-11-29
  end if;

  update risk_profiles set
    audit_latched      = false,
    next_audit_level   = v_next,
    drawdown_armed     = v_armed,
    last_audit_outcome = p_outcome
  where asset_id = p_asset;

  insert into quality_audits
    (user_id, asset_id, outcome, trigger_reason, triggered_session,
     close_at_mark, peak_at_mark, next_audit_level, note)
  values
    (v_user, p_asset, p_outcome, v_rp.audit_reason, v_rp.audit_triggered_session,
     v_close, v_rp.quality_peak_since_entry, v_next, nullif(btrim(p_note), ''));

  return jsonb_build_object('asset_id', p_asset, 'outcome', p_outcome,
                            'next_audit_level', v_next, 'is_legacy', p_outcome = 'THESIS_BROKEN');
end;
$$;

-- ----------------------------------------------------------------------------
-- 5. NEW POSITION CYCLE resets the Quality state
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
    return null;   -- add-on inside an open cycle: protection and Quality state untouched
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
    protection_state         = excluded.protection_state,
    entry_price              = excluded.entry_price,
    entry_hwm                = excluded.entry_hwm,
    position_opened_at       = excluded.position_opened_at,
    breakout_at              = excluded.breakout_at,
    peak_price               = excluded.peak_price,
    peak_updated_at          = excluded.peak_updated_at,
    quality_peak_since_entry = null,
    drawdown_armed           = true,
    next_audit_level         = null,
    audit_latched            = false,
    audit_reason             = null,
    audit_triggered_session  = null,
    report_baseline_date     = null,
    last_audit_outcome       = null,
    quality_last_session     = null;

  return null;
end;
$$;

-- ----------------------------------------------------------------------------
-- 6. UI_PIPELINE_METRICS v3b
-- ----------------------------------------------------------------------------
-- Changes vs 2.2: AUDIT from the latch; + FUNDAMENTAL_DEGRADATION, LEGACY_EXIT;
-- + Quality columns (peak, trigger line, step, reason, last outcome, ROIC).
drop view if exists ui_quality_value_zone;
drop view if exists ui_pipeline_metrics;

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
-- 7. UI_QUALITY_VALUE_ZONE (R2) - every active asset in a Quality layer
-- ----------------------------------------------------------------------------
create view ui_quality_value_zone
with (security_invoker = true)
as
with base as (
  select
    pa.user_id,
    pa.asset_id,
    pa.ticker,
    pa.data_symbol,
    pa.layer_code,
    pa.asset_type,
    pa.moat,
    pa.is_legacy,
    tpl.template,
    tpl.roic_floor_pct,
    tpl.capital_light_required,
    f.status                                   as fundamentals_status,
    f.fetched_at                               as fundamentals_fetched_at,
    f.roic_ttm_pct,
    f.pe_ttm,
    f.pe_5y_avg,
    f.capex_to_revenue_3y,
    f.capex_to_ocf_3y,
    sps.last_session_date,
    sps.sessions_504,
    sps.z_score_504,
    coalesce(m.current_weight_pct, 0)          as current_weight_pct,
    (m.asset_id is not null)                   as is_held,
    coalesce(s.single_stock_cap_pct, 5.00)     as cap_pct
  from portfolio_assets pa
  join allocation_layers al on al.user_id = pa.user_id
                           and al.layer_code = pa.layer_code
                           and al.audit_drawdown_pct is not null
  cross join lateral fn_quality_template(pa.user_id) tpl
  left join fundamentals f on f.symbol = pa.data_symbol
  left join symbol_price_stats sps on sps.symbol = pa.data_symbol
  left join ui_pipeline_metrics m on m.asset_id = pa.asset_id
  left join user_settings s on s.user_id = pa.user_id
  where pa.is_active
),
gates as (
  select
    b.*,
    case when b.roic_ttm_pct is null then 'UNKNOWN'
         when b.roic_ttm_pct > b.roic_floor_pct then 'PASS' else 'FAIL' end            as roic_gate,
    case when b.moat in ('WIDE', 'NARROW') then 'PASS'
         when b.moat = 'NONE' then 'FAIL' else 'UNKNOWN' end                          as moat_gate,
    case when not b.capital_light_required then 'NOT_REQUIRED'
         when b.capex_to_revenue_3y is null or b.capex_to_ocf_3y is null then 'UNKNOWN'
         when b.capex_to_revenue_3y <= 0.05 and b.capex_to_ocf_3y <= 0.20 then 'PASS'
         else 'FAIL' end                                                              as capital_light_gate,
    case when b.pe_ttm is null or b.pe_5y_avg is null then 'UNKNOWN'
         when b.pe_ttm > 0 and b.pe_ttm < b.pe_5y_avg then 'PASS' else 'FAIL' end      as valuation_gate,
    case when b.z_score_504 is null then 'UNKNOWN'
         when b.z_score_504 <= -1.0 then 'PASS' else 'FAIL' end                        as statistical_gate,
    case when b.asset_type <> 'STOCK' then 'NOT_REQUIRED'
         when b.current_weight_pct < b.cap_pct then 'PASS' else 'FAIL' end            as position_cap_gate
  from base b
)
select
  g.user_id, g.asset_id, g.ticker, g.data_symbol, g.layer_code, g.asset_type, g.is_held, g.is_legacy,
  g.template, g.fundamentals_status, g.fundamentals_fetched_at, g.last_session_date,
  g.roic_ttm_pct, g.roic_floor_pct, g.roic_gate,
  g.moat, g.moat_gate,
  round(g.capex_to_revenue_3y * 100, 2) as capex_to_revenue_3y_pct,
  round(g.capex_to_ocf_3y * 100, 2)     as capex_to_ocf_3y_pct,
  g.capital_light_gate,
  g.pe_ttm, g.pe_5y_avg, g.valuation_gate,
  g.z_score_504, g.sessions_504, g.statistical_gate,
  g.current_weight_pct, g.cap_pct, g.position_cap_gate,
  case
    when g.is_legacy then 'LEGACY'
    when g.roic_gate <> 'PASS' or g.moat_gate <> 'PASS'
         or g.capital_light_gate not in ('PASS', 'NOT_REQUIRED') then 'INVALIDATED'
    when g.valuation_gate <> 'PASS' or g.statistical_gate <> 'PASS'
         or g.position_cap_gate not in ('PASS', 'NOT_REQUIRED') then 'WATCH'
    else 'VALUE_ZONE'
  end as classification
from gates g;

-- ----------------------------------------------------------------------------
-- 8. PRIVILEGES
-- ----------------------------------------------------------------------------
revoke all on ui_pipeline_metrics, ui_quality_value_zone from anon;
revoke insert, update, delete, truncate, references, trigger
  on ui_pipeline_metrics, ui_quality_value_zone from authenticated;
grant select on ui_pipeline_metrics, ui_quality_value_zone to authenticated;

revoke execute on function public.fn_quality_daily(uuid)               from public, anon, authenticated;
revoke execute on function public.fn_quality_daily_all()               from public, anon, authenticated;
revoke execute on function public.fn_open_position_cycle()             from public, anon, authenticated;
revoke execute on function public.fn_quality_audits_immutable()        from public, anon, authenticated;
revoke execute on function public.fn_mark_quality_audit(uuid, text, text) from public, anon;
grant  execute on function public.fn_quality_daily(uuid)               to service_role;
grant  execute on function public.fn_quality_daily_all()               to service_role;
grant  execute on function public.fn_mark_quality_audit(uuid, text, text) to authenticated;

-- ============================================================================
-- END OF PHASE 3b
-- ============================================================================
