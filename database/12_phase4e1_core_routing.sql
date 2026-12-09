-- ============================================================================
-- FORTFOLIO 2.0 - PHASE 4e-1: CORE SUB-ALLOCATION (CR-012) + CORE SHIELD
-- Target: Supabase (PostgreSQL 15+). Apply AFTER 11.
-- Spec: docs/spec/FORTFOLIO_SPEC.md §4, §14 (CR-012, both amendments). Approved 2026-12-10.
-- ============================================================================
-- E1  Exposure is explicit per asset: exposure_bucket (US_EQUITY /
--     INTL_EQUITY / BONDS / HOME_EQUITY / LOCAL_BONDS), underlying_region,
--     benchmark. It is NEVER inferred from the listing (.TA) or the trading
--     currency. Set by the user (import columns or fn_set_exposure, logged).
--     A Core asset without a class is excluded from routing and reported.
-- E2  core_sub_targets per user: a preset (GLOBAL_THREE_FUND 60/30/10,
--     US_TILTED 70/20/10, EQUITY_ONLY 75/25, CAUTIOUS 45/20/35) or a custom
--     split summing to 100. One preferred fund per class receives new money.
--     Changes logged, never retroactive, never a sell.
-- E3  fn_core_routing: each Core deposit goes 100% to the class with the
--     largest shortfall vs its target (share of the CLASSIFIED Core value).
--     Tie-breaker: when the two largest shortfalls are closer than
--     core_tie_threshold_pts (0.5), the larger relative shortfall
--     (shortfall / target) wins; then the preset order. No targets -> the
--     largest Core holding, flagged.
-- C4  Core Shield (moved into MVP 2026-12-09): Core more than
--     |core_shield_trigger_pct| (5) points under its target -> CORE_SHIELD_LOCK
--     on every asset outside Core (buy_lock precedence LEGACY_NO_ADD >
--     CAP_LOCK > SECTOR_LOCK > CORE_SHIELD_LOCK > OVERWEIGHT_LOCK); a BUY
--     outside Core is then a SOFT violation (override_reason). Never a sell.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. EXPOSURE FIELDS, SETTINGS, TARGETS
-- ----------------------------------------------------------------------------
alter table portfolio_assets
  add column if not exists exposure_bucket   text
    check (exposure_bucket in ('US_EQUITY', 'INTL_EQUITY', 'BONDS', 'HOME_EQUITY', 'LOCAL_BONDS')),
  add column if not exists underlying_region text
    check (underlying_region in ('US', 'INTL', 'IL', 'GLOBAL')),
  add column if not exists benchmark         text
    check (benchmark is null or length(benchmark) <= 80);

comment on column portfolio_assets.exposure_bucket is
  'E1 (CR-012): what the asset holds. Never inferred from the listing or the trading currency (a TASE S&P 500 tracker is US_EQUITY).';

alter table user_settings
  add column if not exists core_preset            text
    check (core_preset in ('GLOBAL_THREE_FUND', 'US_TILTED', 'EQUITY_ONLY', 'CAUTIOUS', 'CUSTOM')),
  add column if not exists core_tie_threshold_pts numeric(4, 2) not null default 0.50
    check (core_tie_threshold_pts >= 0 and core_tie_threshold_pts <= 5);

create table if not exists core_sub_targets (
  user_id            uuid         not null references auth.users (id) on delete cascade,
  bucket             text         not null
    check (bucket in ('US_EQUITY', 'INTL_EQUITY', 'BONDS', 'HOME_EQUITY', 'LOCAL_BONDS')),
  target_pct         numeric(5, 2) not null check (target_pct between 0 and 100),
  preferred_asset_id uuid         references portfolio_assets (asset_id) on delete set null,
  primary key (user_id, bucket)
);

alter table core_sub_targets enable row level security;
drop policy if exists p_core_sub_targets_select_own on core_sub_targets;
create policy p_core_sub_targets_select_own on core_sub_targets
  for select to authenticated using (user_id = auth.uid());
revoke all on core_sub_targets from anon;
revoke insert, update, delete, truncate, references, trigger on core_sub_targets from authenticated;
grant select on core_sub_targets to authenticated;

alter table rule_setting_changes drop constraint if exists rule_setting_changes_setting_check;
alter table rule_setting_changes add constraint rule_setting_changes_setting_check
  check (setting in ('INDUSTRY_CAP_PCT', 'BORDERLINE_BAND_PTS', 'INDUSTRY_GROUP',
                     'EXPOSURE', 'CORE_TARGETS', 'PREFERRED_FUND'));

create or replace function fn_bucket_order(p_bucket text)
returns integer
language sql
immutable
set search_path = public
as $$
  select case p_bucket when 'US_EQUITY' then 1 when 'INTL_EQUITY' then 2 when 'BONDS' then 3
                       when 'HOME_EQUITY' then 4 when 'LOCAL_BONDS' then 5 else 9 end;
$$;

create or replace function fn_core_preset(p_preset text)
returns jsonb
language sql
immutable
set search_path = public
as $$
  select case p_preset
    when 'GLOBAL_THREE_FUND' then '{"US_EQUITY": 60, "INTL_EQUITY": 30, "BONDS": 10}'::jsonb
    when 'US_TILTED'         then '{"US_EQUITY": 70, "INTL_EQUITY": 20, "BONDS": 10}'::jsonb
    when 'EQUITY_ONLY'       then '{"US_EQUITY": 75, "INTL_EQUITY": 25}'::jsonb
    when 'CAUTIOUS'          then '{"US_EQUITY": 45, "INTL_EQUITY": 20, "BONDS": 35}'::jsonb
  end;
$$;

-- ----------------------------------------------------------------------------
-- 2. ROUTING (security invoker: RLS applies)
-- ----------------------------------------------------------------------------
create or replace function fn_core_routing(p_user uuid)
returns jsonb
language plpgsql
stable
set search_path = public
as $$
declare
  v_thr       numeric;
  v_class     numeric;
  v_buckets   jsonb;
  v_unclass   jsonb;
  v_top       record;
  v_second    record;
  v_pick      record;
  v_reason    text;
  v_asset     uuid;
  v_ticker    text;
  v_status    text := 'OK';
  v_has_2nd   boolean;
begin
  select coalesce(s.core_tie_threshold_pts, 0.5) into v_thr from user_settings s where s.user_id = p_user;
  v_thr := coalesce(v_thr, 0.5);

  select coalesce(sum(m.market_value_base) filter (where m.exposure_bucket is not null), 0),
         coalesce(jsonb_agg(jsonb_build_object('ticker', m.ticker, 'value_base', m.market_value_base))
                    filter (where m.exposure_bucket is null), '[]'::jsonb)
    into v_class, v_unclass
    from ui_pipeline_metrics m
   where m.user_id = p_user and m.layer_code = 'CORE';

  with b as (
    select t.bucket from core_sub_targets t where t.user_id = p_user
    union
    select m.exposure_bucket from ui_pipeline_metrics m
     where m.user_id = p_user and m.layer_code = 'CORE' and m.exposure_bucket is not null
  ), v as (
    select m.exposure_bucket, sum(m.market_value_base) as value_base
      from ui_pipeline_metrics m
     where m.user_id = p_user and m.layer_code = 'CORE' and m.exposure_bucket is not null
     group by m.exposure_bucket
  ), rows as (
    select b.bucket, t.target_pct, coalesce(v.value_base, 0) as value_base,
           round(coalesce(v.value_base, 0) / nullif(v_class, 0) * 100, 2) as actual_pct,
           round(coalesce(t.target_pct, 0) - coalesce(v.value_base, 0) / nullif(v_class, 0) * 100, 2) as shortfall,
           case when t.target_pct > 0
                then round((t.target_pct - coalesce(v.value_base, 0) / nullif(v_class, 0) * 100) / t.target_pct, 4) end as relative,
           t.preferred_asset_id, pa.ticker as preferred_ticker, fn_bucket_order(b.bucket) as ord
      from b
      left join core_sub_targets t on t.user_id = p_user and t.bucket = b.bucket
      left join v on v.exposure_bucket = b.bucket
      left join portfolio_assets pa on pa.asset_id = t.preferred_asset_id
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'bucket', bucket, 'target_pct', target_pct, 'value_base', round(value_base, 2),
           'actual_pct', actual_pct, 'shortfall_pts', shortfall, 'relative_shortfall', relative,
           'preferred_asset_id', preferred_asset_id, 'preferred_ticker', preferred_ticker, 'ord', ord)
           order by ord), '[]'::jsonb)
    into v_buckets from rows;

  if not exists (select 1 from core_sub_targets t where t.user_id = p_user) then
    select m.asset_id, m.ticker into v_asset, v_ticker
      from ui_pipeline_metrics m where m.user_id = p_user and m.layer_code = 'CORE'
     order by m.market_value_base desc nulls last limit 1;
    return jsonb_build_object('status', 'CORE_TARGETS_NOT_SET', 'route_bucket', null,
      'route_asset_id', v_asset, 'route_ticker', v_ticker,
      'reason', 'No Core sub-targets: largest Core holding', 'buckets', v_buckets,
      'unclassified', v_unclass, 'classified_core_value_base', round(v_class, 2));
  end if;

  select * into v_top
    from jsonb_to_recordset(v_buckets) as x(bucket text, target_pct numeric, shortfall_pts numeric,
                                            relative_shortfall numeric, preferred_asset_id uuid,
                                            preferred_ticker text, ord integer)
   where x.target_pct > 0 order by x.shortfall_pts desc, x.relative_shortfall desc, x.ord limit 1;
  select * into v_second
    from jsonb_to_recordset(v_buckets) as x(bucket text, target_pct numeric, shortfall_pts numeric,
                                            relative_shortfall numeric, preferred_asset_id uuid,
                                            preferred_ticker text, ord integer)
   where x.target_pct > 0 and x.bucket <> v_top.bucket
   order by x.shortfall_pts desc, x.relative_shortfall desc, x.ord limit 1;
  v_has_2nd := found;

  v_pick := v_top;
  v_reason := 'Largest shortfall vs target';
  if v_has_2nd and v_top.shortfall_pts - v_second.shortfall_pts < v_thr then
    if v_second.relative_shortfall > v_top.relative_shortfall
       or (v_second.relative_shortfall = v_top.relative_shortfall and v_second.ord < v_top.ord) then
      v_pick := v_second;
    end if;
    v_reason := format('Shortfalls within %s point: larger relative shortfall (shortfall / target)', v_thr);
  end if;

  v_asset := v_pick.preferred_asset_id;
  v_ticker := v_pick.preferred_ticker;
  if v_asset is null then
    select m.asset_id, m.ticker into v_asset, v_ticker
      from ui_pipeline_metrics m
     where m.user_id = p_user and m.layer_code = 'CORE' and m.exposure_bucket = v_pick.bucket
     order by m.market_value_base desc nulls last limit 1;
    v_status := case when v_asset is null then 'NO_FUND_IN_BUCKET' else 'PREFERRED_NOT_SET' end;
  end if;

  return jsonb_build_object('status', v_status, 'route_bucket', v_pick.bucket,
    'route_asset_id', v_asset, 'route_ticker', v_ticker, 'reason', v_reason,
    'shortfall_pts', v_pick.shortfall_pts, 'relative_shortfall', v_pick.relative_shortfall,
    'buckets', v_buckets, 'unclassified', v_unclass, 'classified_core_value_base', round(v_class, 2));
end;
$$;

-- ----------------------------------------------------------------------------
-- 3. USER ACTIONS (logged)
-- ----------------------------------------------------------------------------
create or replace function fn_set_exposure(p_asset uuid, p_bucket text, p_region text default null,
                                           p_benchmark text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user   uuid := auth.uid();
  v_pa     portfolio_assets%rowtype;
  v_bucket text := upper(nullif(btrim(p_bucket), ''));
  v_region text := upper(nullif(btrim(p_region), ''));
  v_bench  text := nullif(btrim(p_benchmark), '');
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in to classify an asset';
  end if;
  select * into v_pa from portfolio_assets where asset_id = p_asset and user_id = v_user;
  if not found then
    raise exception 'ASSET_NOT_FOUND: no such asset in your portfolio';
  end if;
  if v_bucket is null or v_bucket not in ('US_EQUITY', 'INTL_EQUITY', 'BONDS', 'HOME_EQUITY', 'LOCAL_BONDS') then
    raise exception 'INVALID_BUCKET: use US_EQUITY, INTL_EQUITY, BONDS, HOME_EQUITY or LOCAL_BONDS (what the fund holds, not where it is listed)';
  end if;
  if v_region is not null and v_region not in ('US', 'INTL', 'IL', 'GLOBAL') then
    raise exception 'INVALID_REGION: use US, INTL, IL or GLOBAL';
  end if;
  if v_bench is not null and length(v_bench) > 80 then
    raise exception 'INVALID_BENCHMARK: keep the benchmark under 80 characters';
  end if;

  update portfolio_assets set exposure_bucket = v_bucket,
                              underlying_region = coalesce(v_region, underlying_region),
                              benchmark = coalesce(v_bench, benchmark)
   where asset_id = p_asset;
  -- A fund that moves to another class stops being the preferred fund of the old one.
  update core_sub_targets set preferred_asset_id = null
   where user_id = v_user and preferred_asset_id = p_asset and bucket <> v_bucket;

  insert into rule_setting_changes (user_id, setting, asset_id, old_value, new_value, confirmed, detail)
  values (v_user, 'EXPOSURE', p_asset, v_pa.exposure_bucket, v_bucket, true,
          jsonb_build_object('ticker', v_pa.ticker, 'region', coalesce(v_region, v_pa.underlying_region),
                             'benchmark', coalesce(v_bench, v_pa.benchmark), 'trading_currency', v_pa.currency));
  return jsonb_build_object('ticker', v_pa.ticker, 'exposure_bucket', v_bucket,
                            'underlying_region', coalesce(v_region, v_pa.underlying_region),
                            'benchmark', coalesce(v_bench, v_pa.benchmark), 'trading_currency', v_pa.currency);
end;
$$;

create or replace function fn_set_core_targets(p_preset text, p_targets jsonb default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user    uuid := auth.uid();
  v_preset  text := upper(nullif(btrim(p_preset), ''));
  v_targets jsonb;
  v_old     jsonb;
  v_sum     numeric;
  k         text;
  v         jsonb;
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in to set Core targets';
  end if;
  if v_preset in ('GLOBAL_THREE_FUND', 'US_TILTED', 'EQUITY_ONLY', 'CAUTIOUS') then
    v_targets := fn_core_preset(v_preset);
  elsif v_preset = 'CUSTOM' then
    v_targets := p_targets;
    if v_targets is null or jsonb_typeof(v_targets) <> 'object' or v_targets = '{}'::jsonb then
      raise exception 'TARGETS_REQUIRED: a custom split needs targets, e.g. {"US_EQUITY": 65, "INTL_EQUITY": 25, "BONDS": 10}';
    end if;
  else
    raise exception 'INVALID_PRESET: use GLOBAL_THREE_FUND, US_TILTED, EQUITY_ONLY, CAUTIOUS or CUSTOM';
  end if;

  v_sum := 0;
  for k, v in select * from jsonb_each(v_targets) loop
    if upper(k) not in ('US_EQUITY', 'INTL_EQUITY', 'BONDS', 'HOME_EQUITY', 'LOCAL_BONDS') then
      raise exception 'INVALID_BUCKET: % is not a Core class (US_EQUITY, INTL_EQUITY, BONDS, HOME_EQUITY, LOCAL_BONDS)', k;
    end if;
    if jsonb_typeof(v) <> 'number' or v::numeric < 0 or v::numeric > 100 then
      raise exception 'INVALID_TARGET: % must be a number between 0 and 100', k;
    end if;
    v_sum := v_sum + v::numeric;
  end loop;
  if v_sum <> 100 then
    raise exception 'TARGETS_SUM: the Core targets add up to %, they must add up to exactly 100', v_sum;
  end if;

  select coalesce(jsonb_object_agg(bucket, target_pct), '{}'::jsonb) into v_old
    from core_sub_targets where user_id = v_user;

  -- Replace the split; keep the preferred fund of every class that stays.
  delete from core_sub_targets t
   where t.user_id = v_user
     and not exists (select 1 from jsonb_object_keys(v_targets) x where upper(x) = t.bucket);
  insert into core_sub_targets (user_id, bucket, target_pct)
  select v_user, upper(e.key), e.value::numeric from jsonb_each(v_targets) e
  on conflict (user_id, bucket) do update set target_pct = excluded.target_pct;

  update user_settings set core_preset = v_preset, updated_at = now() where user_id = v_user;
  insert into rule_setting_changes (user_id, setting, old_value, new_value, confirmed, detail)
  values (v_user, 'CORE_TARGETS', v_old::text, v_targets::text, true, jsonb_build_object('preset', v_preset));

  return jsonb_build_object('preset', v_preset, 'targets', v_targets, 'routing', fn_core_routing(v_user));
end;
$$;

create or replace function fn_set_preferred_fund(p_asset uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_pa   portfolio_assets%rowtype;
  v_old  uuid;
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in to choose a preferred fund';
  end if;
  select * into v_pa from portfolio_assets where asset_id = p_asset and user_id = v_user;
  if not found then
    raise exception 'ASSET_NOT_FOUND: no such asset in your portfolio';
  end if;
  if v_pa.layer_code <> 'CORE' then
    raise exception 'NOT_CORE: only a Core asset can receive Core money';
  end if;
  if v_pa.exposure_bucket is null then
    raise exception 'EXPOSURE_REQUIRED: classify % first (what it holds: US_EQUITY, INTL_EQUITY, BONDS ...)', v_pa.ticker;
  end if;
  select preferred_asset_id into v_old from core_sub_targets where user_id = v_user and bucket = v_pa.exposure_bucket;
  if not found then
    raise exception 'NO_TARGET_FOR_BUCKET: your Core targets have no % class - set the targets first', v_pa.exposure_bucket;
  end if;
  update core_sub_targets set preferred_asset_id = p_asset where user_id = v_user and bucket = v_pa.exposure_bucket;
  insert into rule_setting_changes (user_id, setting, asset_id, old_value, new_value, confirmed, detail)
  values (v_user, 'PREFERRED_FUND', p_asset, v_old::text, p_asset::text, true,
          jsonb_build_object('ticker', v_pa.ticker, 'bucket', v_pa.exposure_bucket));
  return jsonb_build_object('ticker', v_pa.ticker, 'bucket', v_pa.exposure_bucket, 'routing', fn_core_routing(v_user));
end;
$$;

-- ----------------------------------------------------------------------------
-- 4. UI_PIPELINE_METRICS v4e1 (+ Core Shield, exposure; new columns at the end)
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
    coalesce(s.industry_cap_pct, 40.00)                 as industry_cap_pct,
    coalesce(s.concentration_min_holdings, 3)           as min_holdings,
    coalesce(s.borderline_band_pts, 3.00)               as borderline_band_pts,
    coalesce(s.core_shield_trigger_pct, -5.00)          as core_shield_trigger_pct,
    coalesce(core.target_weight_pct, 0)                 as core_target_pct,
    pa.exposure_bucket,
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
    f.last_report_date,
    coalesce(f.data_suspect, false)                     as data_suspect,
    f.suspect_reasons,
    f.suspect_since,
    tpl.roic_floor_pct,
    -- I1: industry group (single stocks outside Core only)
    case when pa.asset_type = 'STOCK' and pa.layer_code <> 'CORE'
         then coalesce(nullif(btrim(pa.industry_override), ''), f.industry) end
                                                        as industry_group,
    case when pa.asset_type = 'STOCK' and pa.layer_code <> 'CORE'
         then fn_industry_key(pa.industry_override, f.industry, pa.asset_id) end
                                                        as industry_key,
    -- B1: the floor that applies
    case when pa.is_legacy then 8.0
         when al.audit_drawdown_pct is not null then tpl.roic_floor_pct
    end                                                 as borderline_floor_pct,
    br.roic_at_review                                   as br_roic,
    br.report_date_at_review                            as br_report_date,
    (br.review_id is not null)                          as br_exists,
    ds.suspect_since_at_review                          as ds_since
  from holdings h
  join portfolio_assets pa on pa.asset_id = h.asset_id
  join allocation_layers al on al.user_id = pa.user_id
                           and al.layer_code = pa.layer_code
  left join user_settings s on s.user_id = h.user_id
  left join risk_profiles rp on rp.asset_id = h.asset_id
  left join fundamentals f on f.symbol = pa.data_symbol
  cross join lateral fn_quality_template(h.user_id) tpl
  left join allocation_layers core on core.user_id = pa.user_id and core.layer_code = 'CORE'
  left join lateral (select r.review_id, r.roic_at_review, r.report_date_at_review
                       from rule_reviews r
                      where r.asset_id = h.asset_id and r.kind = 'BORDERLINE'
                      order by r.reviewed_at desc limit 1) br on true
  left join lateral (select r.suspect_since_at_review
                       from rule_reviews r
                      where r.asset_id = h.asset_id and r.kind = 'DATA_SUSPECT'
                      order by r.reviewed_at desc limit 1) ds on true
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
    sum(v.market_value_base) over w_layer               as layer_value_base,
    count(*) filter (where v.asset_type = 'STOCK') over w_layer
                                                        as layer_stock_count,
    sum(v.market_value_base) over w_industry            as industry_value_base,
    coalesce(sum(v.market_value_base) filter (where v.layer_code = 'CORE') over w_user, 0)
                                                        as core_value_base
  from valued v
  window
    w_user     as (partition by v.user_id),
    w_layer    as (partition by v.user_id, v.layer_code),
    w_industry as (partition by v.user_id, v.layer_code, v.industry_key)
),
flags as (
  select
    t.*,
    (t.market_value_base / nullif(t.total_capital_base, 0)) * 100      as weight_pct,
    (t.layer_value_base  / nullif(t.total_capital_base, 0)) * 100      as layer_pct,
    coalesce((t.core_value_base / nullif(t.total_capital_base, 0)) * 100, 0) as core_pct,
    case when t.industry_key is not null
         then (t.industry_value_base / nullif(t.layer_value_base, 0)) * 100 end
                                                                        as industry_share_pct,
    t.is_stale                                                          as f_stale,
    (t.stop_price is not null and t.normalized_price <= t.stop_price)   as f_sell,
    (t.audit_drawdown_pct is not null and t.audit_latched)              as f_audit,
    (t.is_legacy and (t.roic_ttm_pct < 8.0
                      or t.moat = 'NONE'
                      or t.last_audit_outcome = 'THESIS_BROKEN'))      as f_legacy_exit,
    (not t.is_legacy and t.audit_drawdown_pct is not null
       and t.roic_ttm_pct < t.roic_floor_pct)                          as f_degradation,
    coalesce(t.borderline_floor_pct is not null and t.roic_ttm_pct is not null
      and abs(t.roic_ttm_pct - t.borderline_floor_pct) <= t.borderline_band_pts
      and not (t.br_exists
               and abs(t.roic_ttm_pct - t.br_roic) <= 0.5
               and coalesce(t.last_report_date, date '1900-01-01')
                   <= coalesce(t.br_report_date, date '1900-01-01')), false)
                                                                        as f_borderline,
    (t.data_suspect and t.ds_since is distinct from t.suspect_since)    as f_suspect
  from totals t
),
locks as (
  select
    f.*,
    f.is_legacy                                                        as f_legacy_lock,
    (f.asset_type = 'STOCK' and f.weight_pct >= f.cap_pct)             as f_cap_lock,
    coalesce(f.industry_key is not null
             and f.layer_stock_count >= f.min_holdings
             and f.industry_share_pct >= f.industry_cap_pct, false)    as f_sector_lock,
    -- C4 Core Shield: Core more than |trigger| points under its target -> no buys elsewhere
    (f.layer_code <> 'CORE' and f.core_target_pct > 0
       and f.core_pct < f.core_target_pct + f.core_shield_trigger_pct)  as f_core_shield,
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

  -- C2 headline (alerts B1 / D1 never change it)
  case
    when l.f_stale                       then 'DATA_STALE'
    when l.f_sell                        then 'SELL_TRIGGERED'
    when l.f_audit                       then 'FUNDAMENTAL_AUDIT_REQUIRED'
    when coalesce(l.f_legacy_exit, false) then 'LEGACY_EXIT'
    when coalesce(l.f_degradation, false) then 'FUNDAMENTAL_DEGRADATION'
    else 'HOLD'
  end                                                   as defense_status,

  -- purchase permission: LEGACY_NO_ADD > CAP_LOCK > SECTOR_LOCK > CORE_SHIELD_LOCK > OVERWEIGHT_LOCK
  case
    when l.f_legacy_lock     then 'LEGACY_NO_ADD'
    when l.f_cap_lock        then 'CAP_LOCK'
    when l.f_sector_lock     then 'SECTOR_LOCK'
    when l.f_core_shield     then 'CORE_SHIELD_LOCK'
    when l.f_overweight_lock then 'OVERWEIGHT_LOCK'
  end                                                   as buy_lock,

  array_remove(array[
    case when l.f_stale           then 'DATA_STALE' end,
    case when l.f_sell            then 'SELL_TRIGGERED' end,
    case when l.f_audit           then 'FUNDAMENTAL_AUDIT_REQUIRED' end,
    case when l.f_legacy_exit     then 'LEGACY_EXIT' end,
    case when l.f_degradation     then 'FUNDAMENTAL_DEGRADATION' end,
    case when l.f_suspect         then 'DATA_SUSPECT' end,
    case when l.f_borderline      then 'BORDERLINE_REVIEW' end,
    case when l.f_legacy_lock     then 'LEGACY_NO_ADD' end,
    case when l.f_cap_lock        then 'CAP_LOCK' end,
    case when l.f_sector_lock     then 'SECTOR_LOCK' end,
    case when l.f_core_shield     then 'CORE_SHIELD_LOCK' end,
    case when l.f_overweight_lock then 'OVERWEIGHT_LOCK' end
  ], null)                                              as active_alerts,

  -- 4d-2 columns
  l.industry_group,
  l.industry_key,
  round(l.industry_share_pct, 2)                        as industry_share_pct,
  case when l.industry_key is not null then l.industry_cap_pct end
                                                        as industry_cap_pct,
  case when l.industry_key is not null then l.layer_stock_count end
                                                        as layer_stock_count,
  l.borderline_floor_pct,
  l.data_suspect,
  l.suspect_reasons,
  -- 4e-1 columns
  l.exposure_bucket,
  round(l.core_pct, 2)                                  as core_weight_pct,
  l.f_core_shield                                       as core_shield_active
from locks l;

-- ----------------------------------------------------------------------------
-- 5. UI_QUALITY_VALUE_ZONE v4e1 (+ core_shield_gate)
-- ----------------------------------------------------------------------------
create or replace view ui_quality_value_zone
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
    coalesce(f.data_suspect, false)            as data_suspect,
    sps.last_session_date,
    sps.sessions_504,
    sps.z_score_504,
    sps.last_close,
    sps.mean_504,
    sps.stddev_504,
    coalesce(m.current_weight_pct, 0)          as current_weight_pct,
    (m.asset_id is not null)                   as is_held,
    coalesce(s.single_stock_cap_pct, 5.00)     as cap_pct,
    coalesce(s.industry_cap_pct, 40.00)        as industry_cap_pct,
    coalesce(s.concentration_min_holdings, 3)  as min_holdings,
    coalesce(s.borderline_band_pts, 3.00)      as borderline_band_pts,
    coalesce(s.core_shield_trigger_pct, -5.00) as core_shield_trigger_pct,
    (select c.target_weight_pct from allocation_layers c
      where c.user_id = pa.user_id and c.layer_code = 'CORE') as core_target_pct,
    case when pa.asset_type = 'STOCK' and pa.layer_code <> 'CORE'
         then coalesce(nullif(btrim(pa.industry_override), ''), f.industry) end as industry_group,
    case when pa.asset_type = 'STOCK' and pa.layer_code <> 'CORE'
         then fn_industry_key(pa.industry_override, f.industry, pa.asset_id) end as industry_key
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
conc as (
  select
    b.*,
    lay.layer_value, lay.stock_count, grp.group_value, coalesce(cw.core_pct, 0) as core_pct,
    case when b.industry_key is not null
         then coalesce(grp.group_value, 0) / nullif(lay.layer_value, 0) * 100 end as industry_share_pct
  from base b
  left join lateral (select sum(m.market_value_base) as layer_value,
                            count(*) filter (where m.asset_type = 'STOCK') as stock_count
                       from ui_pipeline_metrics m
                      where m.user_id = b.user_id and m.layer_code = b.layer_code) lay on true
  left join lateral (select sum(m.market_value_base) as group_value
                       from ui_pipeline_metrics m
                      where m.user_id = b.user_id and m.layer_code = b.layer_code
                        and m.industry_key = b.industry_key) grp on true
  left join lateral (select max(m.core_weight_pct) as core_pct
                       from ui_pipeline_metrics m where m.user_id = b.user_id) cw on true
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
         when b.current_weight_pct < b.cap_pct then 'PASS' else 'FAIL' end            as position_cap_gate,
    case when b.industry_key is null then 'NOT_REQUIRED'
         when coalesce(b.stock_count, 0) < b.min_holdings then 'PASS'
         when b.industry_share_pct >= b.industry_cap_pct then 'FAIL' else 'PASS' end  as industry_cap_gate,
    case when coalesce(b.core_target_pct, 0) = 0 then 'NOT_REQUIRED'
         when b.core_pct < b.core_target_pct + b.core_shield_trigger_pct then 'FAIL' else 'PASS' end as core_shield_gate,
    case when b.sessions_504 = 504 and b.stddev_504 > 0
         then fn_normalize_price(b.asset_id, b.mean_504 - b.stddev_504) end           as z1_price,
    case when b.sessions_504 = 504 and b.stddev_504 > 0
         then fn_normalize_price(b.asset_id, b.mean_504 - 2 * b.stddev_504) end       as z2_price
  from conc b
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
    when g.roic_gate <> 'PASS' or g.moat_gate = 'FAIL'
         or g.capital_light_gate not in ('PASS', 'NOT_REQUIRED') then 'INVALIDATED'
    when g.moat_gate = 'UNKNOWN' then 'NEEDS_RATING'
    when g.valuation_gate <> 'PASS' or g.statistical_gate <> 'PASS'
         or g.position_cap_gate not in ('PASS', 'NOT_REQUIRED')
         or g.industry_cap_gate = 'FAIL' or g.core_shield_gate = 'FAIL' then 'WATCH'
    else 'VALUE_ZONE'
  end as classification,
  -- 4d-2 columns
  g.industry_group,
  round(g.industry_share_pct, 2)        as industry_share_pct,
  case when g.industry_key is not null then g.industry_cap_pct end as industry_cap_pct,
  g.industry_cap_gate,
  -- price gates pass while only the Moat rating is missing (CR-004 optional alert)
  (g.moat_gate = 'UNKNOWN' and not g.is_legacy and g.roic_gate = 'PASS'
   and g.capital_light_gate in ('PASS', 'NOT_REQUIRED')
   and g.valuation_gate = 'PASS' and g.statistical_gate = 'PASS'
   and g.position_cap_gate in ('PASS', 'NOT_REQUIRED')
   and g.industry_cap_gate <> 'FAIL' and g.core_shield_gate <> 'FAIL') as rating_would_open_value_zone,
  case when g.is_legacy then 8.0 else g.roic_floor_pct end as borderline_floor_pct,
  coalesce(g.roic_ttm_pct is not null
           and abs(g.roic_ttm_pct - case when g.is_legacy then 8.0 else g.roic_floor_pct end)
               <= g.borderline_band_pts, false) as roic_near_floor,
  g.data_suspect,
  round(g.z1_price, 4)                  as price_at_z_minus_1,
  round(g.z2_price, 4)                  as price_at_z_minus_2,
  case when g.z1_price > 0 and g.last_close is not null
       then round((g.last_close - (g.mean_504 - g.stddev_504)) / (g.mean_504 - g.stddev_504) * 100, 2)
  end                                   as last_close_vs_gate_pct,
  -- 4e-1
  g.core_shield_gate
from gates g;

-- ----------------------------------------------------------------------------
-- 6. LEDGER: Core Shield is a SOFT rule on BUY outside Core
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
  v_key           text;
  v_layer_value   numeric;
  v_group_value   numeric;
  v_stock_count   integer;
  v_post_share    numeric;
  v_core_value    numeric;
  v_all_value     numeric;
  v_core_target   numeric;
begin
  select * into v_settings from user_settings where user_id = new.user_id;
  v_has_settings := found;

  if new.transaction_type = 'RECONCILIATION' and new.reconciliation_category is null then
    new.reconciliation_category := 'UNEXPLAINED';
  end if;

  -- ---------------- HARD 1: zero margin (GR1, C3) ----------------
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

    if v_asset.is_legacy then
      v_violations := array_append(v_violations, 'LEGACY_NO_ADD');
    end if;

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
        v_post_weight := (v_asset_value + v_trade_base)
                         / nullif(v_invested + v_cash - v_fee_base, 0) * 100;
        if v_post_weight > coalesce(v_settings.single_stock_cap_pct, 5.00) then
          v_violations := array_append(v_violations, 'CAP_LOCK');
        end if;

        -- I2: industry group share of its layer, after the trade (non-Core layers).
        if v_asset.layer_code <> 'CORE' then
          v_key := fn_industry_key(v_asset.industry_override,
                                   (select f.industry from fundamentals f where f.symbol = v_asset.data_symbol),
                                   v_asset.asset_id);
          select coalesce(sum(market_value_base), 0),
                 coalesce(sum(market_value_base) filter (where industry_key = v_key), 0),
                 count(*) filter (where asset_type = 'STOCK')
                   + case when bool_or(asset_id = new.asset_id) then 0 else 1 end
            into v_layer_value, v_group_value, v_stock_count
            from ui_pipeline_metrics
           where user_id = new.user_id and layer_code = v_asset.layer_code;
          if v_stock_count is null then v_stock_count := 1; end if;
          v_post_share := (v_group_value + v_trade_base) / nullif(v_layer_value + v_trade_base, 0) * 100;
          if v_stock_count >= coalesce(v_settings.concentration_min_holdings, 3)
             and v_post_share > coalesce(v_settings.industry_cap_pct, 40.00) then
            v_violations := array_append(v_violations, 'SECTOR_LOCK');
          end if;
        end if;
      end if;
    end if;

    -- C4 Core Shield: Core more than |trigger| points under target -> no buys outside Core.
    if v_asset.layer_code <> 'CORE' then
      select coalesce(sum(market_value_base) filter (where layer_code = 'CORE'), 0), coalesce(sum(market_value_base), 0)
        into v_core_value, v_all_value
        from ui_pipeline_metrics where user_id = new.user_id;
      select target_weight_pct into v_core_target
        from allocation_layers where user_id = new.user_id and layer_code = 'CORE';
      if coalesce(v_core_target, 0) > 0
         and v_core_value / nullif(v_all_value + fn_available_cash_base(new.user_id), 0) * 100
             < v_core_target + coalesce(v_settings.core_shield_trigger_pct, -5.00) then
        v_violations := array_append(v_violations, 'CORE_SHIELD_LOCK');
      end if;
    end if;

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
-- 7. REVIEW, IMPORT, EXPORT: exposure fields and Core routing
-- ----------------------------------------------------------------------------
create or replace function fn_portfolio_review(p_user uuid)
returns jsonb
language plpgsql
stable
set search_path = public
as $$
declare
  v_template   text;
  v_base       char(3);
  v_drift_lim  numeric;
  v_buffer     numeric;
  v_buffer_ccy char(3);
  v_total      numeric;
  v_invested   numeric;
  v_cash       numeric;
  v_layers     jsonb;
  v_findings   jsonb;
begin
  select s.template, s.base_currency, coalesce(s.drift_threshold_pct, 2.5),
         s.operational_cash_buffer, s.operational_cash_buffer_currency
    into v_template, v_base, v_drift_lim, v_buffer, v_buffer_ccy
    from user_settings s where s.user_id = p_user;

  v_cash := coalesce(fn_available_cash_base(p_user), 0);
  select coalesce(sum(m.market_value_base), 0) into v_invested from ui_pipeline_metrics m where m.user_id = p_user;
  v_total := v_invested + v_cash;

  select coalesce(jsonb_agg(l.obj order by l.sort_order, l.layer_code), '[]'::jsonb) into v_layers
  from (
    select al.sort_order, al.layer_code,
      jsonb_build_object(
        'layer_code', al.layer_code,
        'display_name', al.display_name,
        'target_pct', al.target_weight_pct,
        'actual_pct', round(coalesce(sum(m.market_value_base), 0) / nullif(v_total, 0) * 100, 2),
        'drift_pct', round(coalesce(sum(m.market_value_base), 0) / nullif(v_total, 0) * 100 - al.target_weight_pct, 2),
        'value_base', round(coalesce(sum(m.market_value_base), 0), 2),
        'holdings', coalesce(jsonb_agg(jsonb_build_object(
            'asset_id', m.asset_id, 'ticker', m.ticker, 'exchange', m.exchange,
            'asset_type', m.asset_type, 'units', m.units_held,
            'price', m.normalized_price, 'currency', m.asset_currency,
            'value_base', m.market_value_base, 'weight_pct', m.current_weight_pct,
            'defense_status', m.defense_status, 'buy_lock', m.buy_lock, 'alerts', m.active_alerts,
            'moat', m.moat, 'is_legacy', m.is_legacy, 'roic_ttm_pct', m.roic_ttm_pct,
            'quality_peak_since_entry', m.quality_peak_since_entry,
            'audit_trigger_level', m.audit_trigger_level,
            'value_zone', vz.classification,
            'fundamentals_status', vz.fundamentals_status,
            'industry_group', m.industry_group,
            'industry_share_pct', m.industry_share_pct,
            'price_at_z_minus_1', vz.price_at_z_minus_1,
            'exposure_bucket', m.exposure_bucket
          ) order by m.market_value_base desc nulls last) filter (where m.asset_id is not null), '[]'::jsonb)
      ) as obj
    from allocation_layers al
    left join ui_pipeline_metrics m on m.user_id = al.user_id and m.layer_code = al.layer_code
    left join ui_quality_value_zone vz on vz.asset_id = m.asset_id
    where al.user_id = p_user
    group by al.layer_code, al.display_name, al.target_weight_pct, al.sort_order
  ) l;

  select coalesce(jsonb_agg(f.obj order by f.ord, f.ticker), '[]'::jsonb) into v_findings
  from (
    select 1 as ord, null::text as ticker, jsonb_build_object(
      'level', 'WARN', 'code', 'LAYER_DRIFT', 'layer', x->>'layer_code',
      'message', format('Layer %s is %s%% vs target %s%% (drift %s points)',
                        x->>'layer_code', x->>'actual_pct', x->>'target_pct', x->>'drift_pct')) as obj
    from jsonb_array_elements(v_layers) x
    where abs((x->>'drift_pct')::numeric) > v_drift_lim
    union all
    select 2, m.ticker, jsonb_build_object('level', 'WARN', 'code', 'ZERO_TARGET_LAYER', 'ticker', m.ticker,
      'layer', m.layer_code,
      'message', format('%s is held in layer %s, which has a 0%% target in this template: adding is blocked by rule',
                        m.ticker, m.layer_code))
    from ui_pipeline_metrics m where m.user_id = p_user and m.target_weight_pct = 0
    union all
    -- W1 (CR-005): watchlist asset in a closed layer
    select 2, pa.ticker, jsonb_build_object('level', 'WARN', 'code', 'WATCHLIST_ZERO_LAYER', 'ticker', pa.ticker,
      'layer', pa.layer_code,
      'message', format('%s is on the watchlist under %s, which has a 0%% target in your template: it is judged by %s rules and buying there is blocked - move it to the layer you meant',
                        pa.ticker, pa.layer_code, pa.layer_code))
    from portfolio_assets pa
    join allocation_layers al on al.user_id = pa.user_id and al.layer_code = pa.layer_code
    where pa.user_id = p_user and pa.is_active and al.target_weight_pct = 0
      and fn_units_held(p_user, pa.asset_id) = 0
    union all
    select 3, m.ticker, jsonb_build_object(
      'level', case when a in ('SELL_TRIGGERED', 'FUNDAMENTAL_AUDIT_REQUIRED', 'LEGACY_EXIT',
                               'FUNDAMENTAL_DEGRADATION', 'DATA_STALE', 'DATA_SUSPECT') then 'WARN' else 'INFO' end,
      'code', a, 'ticker', m.ticker,
      'message', case a
        when 'BORDERLINE_REVIEW' then format('%s: ROIC %s%% is within %s points of its %s%% floor - review and mark it reviewed',
                                             m.ticker, round(m.roic_ttm_pct, 2),
                                             (select s.borderline_band_pts from user_settings s where s.user_id = p_user),
                                             m.borderline_floor_pct)
        when 'DATA_SUSPECT' then format('%s: provider data looks inconsistent (%s) - rules keep running; check the values',
                                        m.ticker, array_to_string(m.suspect_reasons, ', '))
        when 'SECTOR_LOCK' then format('%s: industry "%s" is %s%% of the %s layer (cap %s%%) - adding is blocked by rule',
                                       m.ticker, coalesce(m.industry_group, 'Unclassified'), m.industry_share_pct,
                                       m.layer_code, m.industry_cap_pct)
        when 'CORE_SHIELD_LOCK' then format('%s: Core is %s%% vs its %s%% target (more than %s points short) - buying outside Core is blocked by rule until Core is topped up',
                                            m.ticker, m.core_weight_pct,
                                            (select c.target_weight_pct from allocation_layers c where c.user_id = p_user and c.layer_code = 'CORE'),
                                            abs((select coalesce(s.core_shield_trigger_pct, -5) from user_settings s where s.user_id = p_user)))
        else format('%s: %s', m.ticker, a) end)
    from ui_pipeline_metrics m, unnest(m.active_alerts) a
    where m.user_id = p_user
    union all
    -- N1 (CR-004)
    select 4, vz.ticker, jsonb_build_object('level', 'INFO', 'code', 'MOAT_UNRATED', 'ticker', vz.ticker,
      'message', format('%s: Moat is not rated yet - classified "Needs rating" until you rate it', vz.ticker))
    from ui_quality_value_zone vz where vz.user_id = p_user and vz.moat = 'UNRATED' and not vz.is_legacy
    union all
    select 4, vz.ticker, jsonb_build_object('level', 'WARN', 'code', 'MOAT_RATING_NEEDED', 'ticker', vz.ticker,
      'message', format('%s: every other entry rule passes - rate the Moat to evaluate it', vz.ticker))
    from ui_quality_value_zone vz where vz.user_id = p_user and vz.rating_would_open_value_zone
    union all
    select 5, vz.ticker, jsonb_build_object('level', 'INFO', 'code', 'DATA_UNAVAILABLE', 'ticker', vz.ticker,
      'message', format('%s: fundamentals are not available from the data provider (US listings only)', vz.ticker))
    from ui_quality_value_zone vz where vz.user_id = p_user and vz.fundamentals_status = 'NOT_COVERED'
    union all
    -- I1: stock without an industry group in a capped layer
    select 5, pa.ticker, jsonb_build_object('level', 'INFO', 'code', 'INDUSTRY_UNCLASSIFIED', 'ticker', pa.ticker,
      'message', format('%s: no industry from the data provider - counted as its own group; set a group if it belongs with others', pa.ticker))
    from portfolio_assets pa
    left join fundamentals f on f.symbol = pa.data_symbol
    where pa.user_id = p_user and pa.is_active and pa.asset_type = 'STOCK' and pa.layer_code <> 'CORE'
      and nullif(btrim(pa.industry_override), '') is null and nullif(btrim(f.industry), '') is null
    union all
    -- CR-012: Core exposure and sub-targets
    select 5, pa.ticker, jsonb_build_object('level', 'WARN', 'code', 'EXPOSURE_UNCLASSIFIED', 'ticker', pa.ticker,
      'message', format('%s: Core asset without an exposure class (US / international / bonds ...) - it gets no new money until you classify it; the listing or currency is never used to guess it', pa.ticker))
    from portfolio_assets pa
    where pa.user_id = p_user and pa.is_active and pa.layer_code = 'CORE' and pa.exposure_bucket is null
    union all
    select 1, null, jsonb_build_object('level', 'INFO', 'code', 'CORE_TARGETS_NOT_SET',
      'message', 'Core sub-targets are not set: new Core money goes to your largest Core holding until you choose a split')
    where exists (select 1 from ui_pipeline_metrics m where m.user_id = p_user and m.layer_code = 'CORE')
      and not exists (select 1 from core_sub_targets t where t.user_id = p_user)
    union all
    select 1, null, jsonb_build_object('level', 'INFO', 'code', 'PREFERRED_FUND_NOT_SET', 'bucket', t.bucket,
      'message', format('Core class %s has a %s%% target but no preferred fund: new money goes to its largest holding', t.bucket, t.target_pct))
    from core_sub_targets t where t.user_id = p_user and t.target_pct > 0 and t.preferred_asset_id is null
    union all
    select 6, vz.ticker, jsonb_build_object('level', 'INFO', 'code', 'QUALITY_GATES', 'ticker', vz.ticker,
      'classification', vz.classification,
      'failed_gates', to_jsonb(array_remove(array[
          case when vz.roic_gate <> 'PASS' then 'ROIC' end,
          case when vz.moat_gate <> 'PASS' then 'MOAT' end,
          case when vz.capital_light_gate not in ('PASS', 'NOT_REQUIRED') then 'CAPITAL_LIGHT' end,
          case when vz.valuation_gate <> 'PASS' then 'VALUATION' end,
          case when vz.statistical_gate <> 'PASS' then 'Z_SCORE' end,
          case when vz.position_cap_gate not in ('PASS', 'NOT_REQUIRED') then 'POSITION_CAP' end,
          case when vz.industry_cap_gate = 'FAIL' then 'INDUSTRY_CAP' end,
          case when vz.core_shield_gate = 'FAIL' then 'CORE_SHIELD' end], null)),
      'message', format('%s: Quality rules classification %s', vz.ticker, vz.classification))
    from ui_quality_value_zone vz where vz.user_id = p_user and vz.classification in ('INVALIDATED', 'WATCH')
    union all
    select 7, null, jsonb_build_object('level', 'WARN', 'code', 'CASH_BELOW_BUFFER',
      'message', format('Cash in %s (%s) is below the operational buffer of %s', v_buffer_ccy,
                        round(fn_cash_balance(p_user, v_buffer_ccy), 2), v_buffer))
    where v_buffer_ccy is not null and fn_cash_balance(p_user, v_buffer_ccy) < v_buffer
    union all
    select 0, null, jsonb_build_object('level', 'WARN', 'code', 'FX_MISSING', 'currency', x.c,
      'message', format('No exchange rate %s -> %s yet: holdings and cash in %s are not counted in the totals',
                        x.c, v_base, x.c))
    from (select distinct pa.currency::char(3) as c from portfolio_assets pa
           where pa.user_id = p_user and pa.is_active and fn_units_held(p_user, pa.asset_id) > 0
          union
          select distinct o.currency from ops_log o where o.user_id = p_user) x
    where fn_fx_rate(x.c, v_base) is null
  ) f;

  return jsonb_build_object(
    'template', v_template,
    'base_currency', v_base,
    'totals', jsonb_build_object(
      'portfolio_value_base', round(v_total, 2),
      'invested_value_base', round(v_invested, 2),
      'cash_base', round(v_cash, 2),
      'cash_weight_pct', round(v_cash / nullif(v_total, 0) * 100, 2)),
    'layers', v_layers,
    'concentration', fn_industry_concentration(p_user),
    'core_routing', fn_core_routing(p_user),
    'findings', v_findings);
end;
$$;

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
      raw_price numeric, raw_high_52w numeric, exposure_bucket text, underlying_region text, benchmark text)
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
    if h.exposure_bucket is not null and upper(h.exposure_bucket) not in ('US_EQUITY', 'INTL_EQUITY', 'BONDS', 'HOME_EQUITY', 'LOCAL_BONDS') then
      v_errors := v_errors || jsonb_build_object('row', h."row", 'field', 'exposure',
        'message', 'Exposure must be US_EQUITY, INTL_EQUITY, BONDS, HOME_EQUITY or LOCAL_BONDS (what the fund holds, not where it is listed)');
    end if;
    if h.underlying_region is not null and upper(h.underlying_region) not in ('US', 'INTL', 'IL', 'GLOBAL') then
      v_errors := v_errors || jsonb_build_object('row', h."row", 'field', 'region', 'message', 'Region must be US, INTL, IL or GLOBAL');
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
        raw_price numeric, raw_high_52w numeric, exposure_bucket text, underlying_region text, benchmark text)
      order by x."row"
    loop
      select pa.asset_id into v_asset from portfolio_assets pa
       where pa.user_id = v_user and pa.ticker = upper(btrim(h.ticker)) and pa.exchange = h.exchange::exchange_code;

      if v_asset is null then
        insert into portfolio_assets (user_id, ticker, exchange, layer_code, currency, asset_type, moat, is_legacy,
                                      exposure_bucket, underlying_region, benchmark)
        values (v_user, upper(btrim(h.ticker)), h.exchange::exchange_code, h.layer_code, h.currency,
                h.asset_type, coalesce(h.moat, 'UNRATED'), coalesce(h.is_legacy, false),
                upper(h.exposure_bucket), upper(h.underlying_region), nullif(btrim(h.benchmark), ''))
        returning asset_id into v_asset;
        v_created := v_created + 1;
      else
        update portfolio_assets set
          layer_code = h.layer_code,
          asset_type = h.asset_type,
          moat       = coalesce(h.moat, moat),
          is_legacy  = coalesce(h.is_legacy, is_legacy),
          exposure_bucket   = coalesce(upper(h.exposure_bucket), exposure_bucket),
          underlying_region = coalesce(upper(h.underlying_region), underlying_region),
          benchmark         = coalesce(nullif(btrim(h.benchmark), ''), benchmark),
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

create or replace function fn_export_portfolio(p_file_name text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user     uuid := auth.uid();
  v_holdings jsonb;
  v_cash     jsonb;
  v_log      jsonb;
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in to export';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'ticker', pa.ticker, 'exchange', pa.exchange, 'layer', pa.layer_code,
           'asset_type', pa.asset_type, 'currency', pa.currency,
           'units', coalesce(u.units, 0),
           'avg_cost', u.avg_cost,
           'purchase_date', case when coalesce(rp.purchase_date_unknown, false) then null
                                  else coalesce(rp.position_opened_at, u.first_at)::date end,
           'moat', pa.moat, 'legacy', pa.is_legacy,
           'exposure', pa.exposure_bucket, 'region', pa.underlying_region, 'benchmark', pa.benchmark
         ) order by pa.layer_code, pa.ticker), '[]'::jsonb)
    into v_holdings
    from portfolio_assets pa
    left join lateral (
      select fn_units_held(v_user, pa.asset_id) as units,
             round(sum(o.total_amount) filter (where o.transaction_type in ('BUY', 'OPENING_POSITION'))
                   / nullif(sum(o.quantity) filter (where o.transaction_type in ('BUY', 'OPENING_POSITION')), 0), 6)
                                                                                         as avg_cost,
             min(o.executed_at) filter (where o.transaction_type in ('BUY', 'OPENING_POSITION')) as first_at
        from ops_log o where o.asset_id = pa.asset_id
    ) u on true
    left join risk_profiles rp on rp.asset_id = pa.asset_id
   where pa.user_id = v_user and pa.is_active;

  select coalesce(jsonb_agg(jsonb_build_object('currency', x.ccy, 'amount', round(fn_cash_balance(v_user, x.ccy), 2))
                            order by x.ccy), '[]'::jsonb)
    into v_cash
    from (select distinct o.currency as ccy from ops_log o where o.user_id = v_user
          union select distinct o.asset_symbol from ops_log o
           where o.user_id = v_user and o.transaction_type = 'EXCHANGE') x;

  insert into data_transfers (user_id, kind, file_name, summary)
  values (v_user, 'EXPORT', p_file_name,
          jsonb_build_object('holdings', jsonb_array_length(v_holdings), 'cash_rows', jsonb_array_length(v_cash)));

  select coalesce(jsonb_agg(jsonb_build_object('occurred_at', t.occurred_at, 'kind', t.kind,
                                               'file_name', t.file_name, 'summary', t.summary)
                            order by t.occurred_at desc), '[]'::jsonb)
    into v_log
    from data_transfers t where t.user_id = v_user;

  return jsonb_build_object(
    'exported_at', now(),
    'template', (select template from user_settings where user_id = v_user),
    'holdings', v_holdings, 'cash', v_cash, 'log', v_log);
end;
$$;

-- ----------------------------------------------------------------------------
-- 8. PRIVILEGES
-- ----------------------------------------------------------------------------
revoke all on ui_pipeline_metrics, ui_quality_value_zone from anon;
revoke insert, update, delete, truncate, references, trigger
  on ui_pipeline_metrics, ui_quality_value_zone from authenticated;
grant select on ui_pipeline_metrics, ui_quality_value_zone to authenticated;

revoke execute on function public.fn_bucket_order(text)                          from public, anon;
revoke execute on function public.fn_core_preset(text)                           from public, anon;
revoke execute on function public.fn_core_routing(uuid)                          from public, anon;
revoke execute on function public.fn_set_exposure(uuid, text, text, text)        from public, anon;
revoke execute on function public.fn_set_core_targets(text, jsonb)               from public, anon;
revoke execute on function public.fn_set_preferred_fund(uuid)                    from public, anon;
revoke execute on function public.fn_portfolio_review(uuid)                      from public, anon;
revoke execute on function public.fn_import_portfolio(jsonb, boolean)            from public, anon;
revoke execute on function public.fn_export_portfolio(text)                      from public, anon;
grant  execute on function public.fn_bucket_order(text)                          to authenticated, service_role;
grant  execute on function public.fn_core_preset(text)                           to authenticated, service_role;
grant  execute on function public.fn_core_routing(uuid)                          to authenticated, service_role;
grant  execute on function public.fn_set_exposure(uuid, text, text, text)        to authenticated;
grant  execute on function public.fn_set_core_targets(text, jsonb)               to authenticated;
grant  execute on function public.fn_set_preferred_fund(uuid)                    to authenticated;
grant  execute on function public.fn_portfolio_review(uuid)                      to authenticated;
grant  execute on function public.fn_import_portfolio(jsonb, boolean)            to authenticated;
grant  execute on function public.fn_export_portfolio(text)                      to authenticated;

-- ============================================================================
-- END OF PHASE 4e-1
-- ============================================================================
