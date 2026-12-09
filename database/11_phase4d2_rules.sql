-- ============================================================================
-- FORTFOLIO 2.0 - PHASE 4d-2: INBOX RULES (industry cap, borderline review,
-- data suspect alert, Needs rating, zero-layer watchlist, Z price band)
-- Target: Supabase (PostgreSQL 15+). Apply AFTER 10.
-- Spec: docs/spec/FORTFOLIO_SPEC.md §14 (CR-002 ... CR-006, CR-008). Approved 2026-12-09.
-- ============================================================================
-- I1  CR-006 industry cap: single stocks in a non-Core layer are grouped by
--     the user's override, else the FMP industry, else "unclassified" (each
--     unclassified stock is its own group, so missing data never locks others).
--     A group holding >= industry_cap_pct (default 40, user range 25-60) of
--     its layer's value -> SECTOR_LOCK, only while the layer holds >=
--     concentration_min_holdings (3) single stocks. Precedence of buy_lock:
--     LEGACY_NO_ADD > CAP_LOCK > SECTOR_LOCK > OVERWEIGHT_LOCK.
-- I2  Ledger: a BUY that ends with the group above the cap is a SOFT violation
--     (override_reason), like the single-stock cap. Never a sell.
-- I3  Settings changed only through fn_set_rule_setting: tightening applies at
--     once; loosening the cap first returns what would unlock and needs
--     p_confirm. Every change (and every industry override) is logged.
-- B1  CR-002 BORDERLINE_REVIEW: ROIC TTM within +/- borderline_band_pts
--     (default 3, user range 1-5) of the floor that applies (8% for Legacy,
--     the template floor in a Quality layer; Core: none). Alert only, no
--     pass/fail change. Closed by a review with a note; it comes back only if
--     ROIC moves more than 0.5 point or a new report is published.
-- D1  CR-003 DATA_SUSPECT becomes an alert (rules keep running). A review
--     closes it for the current episode (suspect_since).
-- N1  CR-004 NEEDS_RATING: data gates pass, Moat UNRATED -> not INVALIDATED.
-- W1  CR-005 finding: watchlist asset in a layer with a 0% target.
-- Z1  CR-008: Value Zone gate price (Z = -1), deep-discount price (Z = -2) and
--     the distance of the last close from the gate. Display only.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. SETTINGS, OVERRIDE, LOGS
-- ----------------------------------------------------------------------------
alter table user_settings
  add column if not exists industry_cap_pct           numeric(5, 2) not null default 40.00
    check (industry_cap_pct between 25 and 60),
  add column if not exists concentration_min_holdings integer       not null default 3
    check (concentration_min_holdings >= 2),
  add column if not exists borderline_band_pts        numeric(4, 2) not null default 3.00
    check (borderline_band_pts between 1 and 5);

comment on column user_settings.industry_cap_pct is
  'I1 (CR-006): max share of one industry group in a non-Core layer. Changed only via fn_set_rule_setting (logged).';
comment on column user_settings.borderline_band_pts is
  'B1 (CR-002): ROIC distance from its floor that asks for a manual review. Changed only via fn_set_rule_setting.';

alter table portfolio_assets
  add column if not exists industry_override text;
comment on column portfolio_assets.industry_override is
  'I1: user-chosen industry group (replaces the FMP industry for the cap). Set via fn_set_industry_group (logged).';

create table if not exists rule_setting_changes (
  change_id  uuid        primary key default gen_random_uuid(),
  user_id    uuid        not null references auth.users (id) on delete cascade,
  changed_at timestamptz not null default now(),
  setting    text        not null check (setting in ('INDUSTRY_CAP_PCT', 'BORDERLINE_BAND_PTS', 'INDUSTRY_GROUP')),
  asset_id   uuid        references portfolio_assets (asset_id) on delete cascade,
  old_value  text,
  new_value  text,
  confirmed  boolean     not null default false,
  detail     jsonb       not null default '{}'::jsonb
);
create index if not exists idx_rule_setting_changes_user on rule_setting_changes (user_id, changed_at desc);

create table if not exists rule_reviews (
  review_id               uuid        primary key default gen_random_uuid(),
  user_id                 uuid        not null references auth.users (id) on delete cascade,
  asset_id                uuid        not null references portfolio_assets (asset_id) on delete cascade,
  reviewed_at             timestamptz not null default now(),
  kind                    text        not null check (kind in ('BORDERLINE', 'DATA_SUSPECT')),
  roic_at_review          numeric(10, 4),
  floor_at_review         numeric(10, 4),
  report_date_at_review   date,
  suspect_since_at_review timestamptz,
  suspect_reasons         text[],
  note                    text        not null check (btrim(note) <> '')
);
create index if not exists idx_rule_reviews_asset on rule_reviews (asset_id, kind, reviewed_at desc);

drop trigger if exists trg_rule_setting_changes_no_mutation on rule_setting_changes;
create trigger trg_rule_setting_changes_no_mutation
  before update or delete on rule_setting_changes
  for each row execute function fn_log_immutable();
drop trigger if exists trg_rule_reviews_no_mutation on rule_reviews;
create trigger trg_rule_reviews_no_mutation
  before update or delete on rule_reviews
  for each row execute function fn_log_immutable();

alter table rule_setting_changes enable row level security;
alter table rule_reviews         enable row level security;
drop policy if exists p_rule_setting_changes_select_own on rule_setting_changes;
create policy p_rule_setting_changes_select_own on rule_setting_changes
  for select to authenticated using (user_id = auth.uid());
drop policy if exists p_rule_reviews_select_own on rule_reviews;
create policy p_rule_reviews_select_own on rule_reviews
  for select to authenticated using (user_id = auth.uid());
revoke all on rule_setting_changes, rule_reviews from anon;
revoke insert, update, delete, truncate, references, trigger on rule_setting_changes, rule_reviews from authenticated;
grant select on rule_setting_changes, rule_reviews to authenticated;

-- Group key used for the cap: override, else FMP industry, else the asset itself.
create or replace function fn_industry_key(p_override text, p_industry text, p_asset uuid)
returns text
language sql
immutable
set search_path = public
as $$
  select coalesce(nullif(btrim(p_override), ''), nullif(btrim(p_industry), ''), 'UNCLASSIFIED:' || p_asset::text);
$$;

-- ----------------------------------------------------------------------------
-- 2. UI_PIPELINE_METRICS v4d2 (same columns + new ones at the end)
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
    sum(v.market_value_base) over w_industry            as industry_value_base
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

  -- C2 purchase permission: LEGACY_NO_ADD > CAP_LOCK > SECTOR_LOCK > OVERWEIGHT_LOCK
  case
    when l.f_legacy_lock     then 'LEGACY_NO_ADD'
    when l.f_cap_lock        then 'CAP_LOCK'
    when l.f_sector_lock     then 'SECTOR_LOCK'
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
  l.suspect_reasons
from locks l;

-- ----------------------------------------------------------------------------
-- 3. UI_QUALITY_VALUE_ZONE v4d2 (same columns + new ones at the end)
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
    lay.layer_value, lay.stock_count, grp.group_value,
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
         or g.industry_cap_gate = 'FAIL' then 'WATCH'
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
   and g.industry_cap_gate <> 'FAIL')   as rating_would_open_value_zone,
  case when g.is_legacy then 8.0 else g.roic_floor_pct end as borderline_floor_pct,
  coalesce(g.roic_ttm_pct is not null
           and abs(g.roic_ttm_pct - case when g.is_legacy then 8.0 else g.roic_floor_pct end)
               <= g.borderline_band_pts, false) as roic_near_floor,
  g.data_suspect,
  round(g.z1_price, 4)                  as price_at_z_minus_1,
  round(g.z2_price, 4)                  as price_at_z_minus_2,
  case when g.z1_price > 0 and g.last_close is not null
       then round((g.last_close - (g.mean_504 - g.stddev_504)) / (g.mean_504 - g.stddev_504) * 100, 2)
  end                                   as last_close_vs_gate_pct
from gates g;

-- ----------------------------------------------------------------------------
-- 4. LEDGER: industry cap is a SOFT rule on BUY (I2)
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
-- 5. USER ACTIONS: rule settings, industry override, reviews
-- ----------------------------------------------------------------------------
create or replace function fn_industry_concentration(p_user uuid)
returns jsonb
language sql
stable
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'layer', x.layer_code, 'industry', x.grp, 'tickers', x.tickers,
           'share_pct', x.share, 'cap_pct', x.cap, 'layer_stocks', x.stocks,
           'applies', x.stocks >= x.min_h, 'locked', x.stocks >= x.min_h and x.share >= x.cap)
         order by x.layer_code, x.share desc), '[]'::jsonb)
  from (
    select m.layer_code, max(m.industry_key) as key,
           coalesce(max(m.industry_group), 'Unclassified') as grp,
           to_jsonb(array_agg(m.ticker order by m.ticker)) as tickers,
           round(max(m.industry_share_pct), 2) as share,
           max(m.industry_cap_pct) as cap,
           max(m.layer_stock_count) as stocks,
           coalesce((select s.concentration_min_holdings from user_settings s where s.user_id = p_user), 3) as min_h
      from ui_pipeline_metrics m
     where m.user_id = p_user and m.industry_key is not null
     group by m.layer_code, m.industry_key
  ) x;
$$;

create or replace function fn_set_rule_setting(p_setting text, p_value numeric, p_confirm boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user   uuid := auth.uid();
  v_old    numeric;
  v_unlock jsonb;
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in to change a rule setting';
  end if;
  if p_setting = 'INDUSTRY_CAP_PCT' then
    if p_value is null or p_value < 25 or p_value > 60 then
      raise exception 'OUT_OF_RANGE: the industry cap must be between 25%% and 60%% of the layer';
    end if;
    select industry_cap_pct into v_old from user_settings where user_id = v_user;
    if p_value > v_old then
      -- Loosening: show what would unlock, apply only after confirmation.
      select coalesce(jsonb_agg(c), '[]'::jsonb) into v_unlock
        from jsonb_array_elements(fn_industry_concentration(v_user)) c
       where (c->>'applies')::boolean
         and (c->>'share_pct')::numeric >= v_old and (c->>'share_pct')::numeric < p_value;
      if not coalesce(p_confirm, false) then
        return jsonb_build_object('applied', false, 'requires_confirmation', true, 'setting', p_setting,
                                  'old_value', v_old, 'new_value', p_value, 'would_unlock', v_unlock);
      end if;
    end if;
    update user_settings set industry_cap_pct = p_value, updated_at = now() where user_id = v_user;
  elsif p_setting = 'BORDERLINE_BAND_PTS' then
    if p_value is null or p_value < 1 or p_value > 5 then
      raise exception 'OUT_OF_RANGE: the borderline band must be between 1 and 5 points';
    end if;
    select borderline_band_pts into v_old from user_settings where user_id = v_user;
    update user_settings set borderline_band_pts = p_value, updated_at = now() where user_id = v_user;
  else
    raise exception 'INVALID_SETTING: use INDUSTRY_CAP_PCT or BORDERLINE_BAND_PTS';
  end if;

  if v_old is distinct from p_value then
    insert into rule_setting_changes (user_id, setting, old_value, new_value, confirmed, detail)
    values (v_user, p_setting, v_old::text, p_value::text, coalesce(p_confirm, false),
            coalesce(jsonb_build_object('unlocked', v_unlock), '{}'::jsonb));
  end if;
  return jsonb_build_object('applied', true, 'setting', p_setting, 'old_value', v_old, 'new_value', p_value,
                            'unlocked', coalesce(v_unlock, '[]'::jsonb));
end;
$$;

create or replace function fn_set_industry_group(p_asset uuid, p_group text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_pa   portfolio_assets%rowtype;
  v_new  text := nullif(btrim(p_group), '');
  v_fmp  text;
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in to classify an asset';
  end if;
  select * into v_pa from portfolio_assets where asset_id = p_asset and user_id = v_user;
  if not found then
    raise exception 'ASSET_NOT_FOUND: no such asset in your portfolio';
  end if;
  if v_pa.asset_type <> 'STOCK' then
    raise exception 'NOT_A_STOCK: the industry cap applies to single stocks only';
  end if;
  if v_new is not null and length(v_new) > 80 then
    raise exception 'INVALID_GROUP: keep the group name under 80 characters';
  end if;
  select f.industry into v_fmp from fundamentals f where f.symbol = v_pa.data_symbol;
  if v_pa.industry_override is not distinct from v_new then
    return jsonb_build_object('ticker', v_pa.ticker, 'industry_group', coalesce(v_new, v_fmp), 'changed', false);
  end if;
  update portfolio_assets set industry_override = v_new where asset_id = p_asset;
  insert into rule_setting_changes (user_id, setting, asset_id, old_value, new_value, confirmed, detail)
  values (v_user, 'INDUSTRY_GROUP', p_asset, v_pa.industry_override, v_new, true,
          jsonb_build_object('ticker', v_pa.ticker, 'fmp_industry', v_fmp));
  return jsonb_build_object('ticker', v_pa.ticker, 'industry_group', coalesce(v_new, v_fmp),
                            'fmp_industry', v_fmp, 'override', v_new, 'changed', true);
end;
$$;

create or replace function fn_mark_rule_review(p_asset uuid, p_kind text, p_note text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user  uuid := auth.uid();
  v_pa    portfolio_assets%rowtype;
  v_f     fundamentals%rowtype;
  v_floor numeric;
  v_band  numeric;
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in to record a review';
  end if;
  if p_kind is null or p_kind not in ('BORDERLINE', 'DATA_SUSPECT') then
    raise exception 'INVALID_KIND: use BORDERLINE or DATA_SUSPECT';
  end if;
  if p_note is null or btrim(p_note) = '' then
    raise exception 'NOTE_REQUIRED: write what you checked (one line is enough)';
  end if;
  select * into v_pa from portfolio_assets where asset_id = p_asset and user_id = v_user;
  if not found then
    raise exception 'ASSET_NOT_FOUND: no such asset in your portfolio';
  end if;
  select * into v_f from fundamentals where symbol = v_pa.data_symbol;

  if p_kind = 'BORDERLINE' then
    select case when v_pa.is_legacy then 8.0
                when al.audit_drawdown_pct is not null then tpl.roic_floor_pct end,
           coalesce(s.borderline_band_pts, 3)
      into v_floor, v_band
      from allocation_layers al
      cross join lateral fn_quality_template(v_user) tpl
      left join user_settings s on s.user_id = v_user
     where al.user_id = v_user and al.layer_code = v_pa.layer_code;
    if v_floor is null or v_f.roic_ttm_pct is null or abs(v_f.roic_ttm_pct - v_floor) > v_band then
      raise exception 'NOTHING_TO_REVIEW: % is not near its ROIC floor', v_pa.ticker;
    end if;
    insert into rule_reviews (user_id, asset_id, kind, roic_at_review, floor_at_review, report_date_at_review, note)
    values (v_user, p_asset, 'BORDERLINE', v_f.roic_ttm_pct, v_floor, v_f.last_report_date, btrim(p_note));
    return jsonb_build_object('ticker', v_pa.ticker, 'kind', p_kind, 'roic_ttm_pct', v_f.roic_ttm_pct,
                              'floor_pct', v_floor, 'reopens_if', 'ROIC moves more than 0.5 point or a new report is published');
  end if;

  if not coalesce(v_f.data_suspect, false) then
    raise exception 'NOTHING_TO_REVIEW: % has no data check open', v_pa.ticker;
  end if;
  insert into rule_reviews (user_id, asset_id, kind, roic_at_review, report_date_at_review,
                            suspect_since_at_review, suspect_reasons, note)
  values (v_user, p_asset, 'DATA_SUSPECT', v_f.roic_ttm_pct, v_f.last_report_date,
          v_f.suspect_since, v_f.suspect_reasons, btrim(p_note));
  return jsonb_build_object('ticker', v_pa.ticker, 'kind', p_kind, 'reasons', v_f.suspect_reasons,
                            'reopens_if', 'the data check clears and fails again');
end;
$$;

-- ----------------------------------------------------------------------------
-- 6. PORTFOLIO REVIEW: new findings + concentration table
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
            'price_at_z_minus_1', vz.price_at_z_minus_1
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
    select 6, vz.ticker, jsonb_build_object('level', 'INFO', 'code', 'QUALITY_GATES', 'ticker', vz.ticker,
      'classification', vz.classification,
      'failed_gates', to_jsonb(array_remove(array[
          case when vz.roic_gate <> 'PASS' then 'ROIC' end,
          case when vz.moat_gate <> 'PASS' then 'MOAT' end,
          case when vz.capital_light_gate not in ('PASS', 'NOT_REQUIRED') then 'CAPITAL_LIGHT' end,
          case when vz.valuation_gate <> 'PASS' then 'VALUATION' end,
          case when vz.statistical_gate <> 'PASS' then 'Z_SCORE' end,
          case when vz.position_cap_gate not in ('PASS', 'NOT_REQUIRED') then 'POSITION_CAP' end,
          case when vz.industry_cap_gate = 'FAIL' then 'INDUSTRY_CAP' end], null)),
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
    'findings', v_findings);
end;
$$;

-- ----------------------------------------------------------------------------
-- 7. PRIVILEGES
-- ----------------------------------------------------------------------------
revoke all on ui_pipeline_metrics, ui_quality_value_zone from anon;
revoke insert, update, delete, truncate, references, trigger
  on ui_pipeline_metrics, ui_quality_value_zone from authenticated;
grant select on ui_pipeline_metrics, ui_quality_value_zone to authenticated;

revoke execute on function public.fn_industry_key(text, text, uuid)             from public, anon;
revoke execute on function public.fn_industry_concentration(uuid)                from public, anon;
revoke execute on function public.fn_set_rule_setting(text, numeric, boolean)    from public, anon;
revoke execute on function public.fn_set_industry_group(uuid, text)              from public, anon;
revoke execute on function public.fn_mark_rule_review(uuid, text, text)          from public, anon;
revoke execute on function public.fn_portfolio_review(uuid)                      from public, anon;
grant  execute on function public.fn_industry_key(text, text, uuid)             to authenticated, service_role;
grant  execute on function public.fn_industry_concentration(uuid)                to authenticated, service_role;
grant  execute on function public.fn_set_rule_setting(text, numeric, boolean)    to authenticated;
grant  execute on function public.fn_set_industry_group(uuid, text)              to authenticated;
grant  execute on function public.fn_mark_rule_review(uuid, text, text)          to authenticated;
grant  execute on function public.fn_portfolio_review(uuid)                      to authenticated;

-- ============================================================================
-- END OF PHASE 4d-2
-- ============================================================================
