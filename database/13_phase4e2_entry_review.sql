-- ============================================================================
-- FORTFOLIO 2.0 - PHASE 4e-2: DEEP-DISCOUNT ENTRY REVIEW (CR-009)
-- Target: Supabase (PostgreSQL 15+). Apply AFTER 12.
-- Spec: docs/spec/FORTFOLIO_SPEC.md §14 (CR-009). Approved 2026-12-09 / 2026-12-10.
-- ============================================================================
-- R9  A Quality asset (not Legacy) is a DEEP DISCOUNT when its Z-Score <=
--     deep_z_threshold (default -2.0, user range -3.0 to -1.5) OR its last
--     completed close is >= deep_drawdown_pct (default 40%, range 25-60%)
--     below the 52-week closing high. Then entry_review_status = REQUIRED
--     until the user records an entry review: cause of the drop, Moat
--     re-confirmed (WIDE / NARROW; NONE ends it as INVALIDATED and rates the
--     Moat NONE), ROIC trend checked. The review is valid for
--     entry_review_days (90) days, until the next quarterly report, or until
--     the close falls a further entry_review_extra_drop_pct (15%) below the
--     close at review - whichever comes first.
--     A BUY without a valid review is a SOFT violation (override_reason).
--     Never blocks a SELL, never generates one. Reviews are append-only.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. SETTINGS AND REVIEW LOG
-- ----------------------------------------------------------------------------
alter table user_settings
  add column if not exists deep_z_threshold            numeric(4, 2) not null default -2.00
    check (deep_z_threshold between -3 and -1.5),
  add column if not exists deep_drawdown_pct           numeric(5, 2) not null default 40.00
    check (deep_drawdown_pct between 25 and 60),
  add column if not exists entry_review_days           integer       not null default 90
    check (entry_review_days between 1 and 365),
  add column if not exists entry_review_extra_drop_pct numeric(5, 2) not null default 15.00
    check (entry_review_extra_drop_pct > 0 and entry_review_extra_drop_pct <= 50);

alter table rule_setting_changes drop constraint if exists rule_setting_changes_setting_check;
alter table rule_setting_changes add constraint rule_setting_changes_setting_check
  check (setting in ('INDUSTRY_CAP_PCT', 'BORDERLINE_BAND_PTS', 'INDUSTRY_GROUP',
                     'EXPOSURE', 'CORE_TARGETS', 'PREFERRED_FUND',
                     'DEEP_Z_THRESHOLD', 'DEEP_DRAWDOWN_PCT'));

create table if not exists entry_reviews (
  review_id             uuid         primary key default gen_random_uuid(),
  user_id               uuid         not null references auth.users (id) on delete cascade,
  asset_id              uuid         not null references portfolio_assets (asset_id) on delete cascade,
  reviewed_at           timestamptz  not null default now(),
  outcome               text         not null check (outcome in ('PASSED', 'INVALIDATED')),
  drop_cause            text         not null check (btrim(drop_cause) <> ''),
  moat_confirmed        text         not null check (moat_confirmed in ('WIDE', 'NARROW', 'NONE')),
  roic_trend_checked    boolean      not null check (roic_trend_checked),
  roic_ttm_pct          numeric(10, 4),
  roic_annual_pct       numeric(10, 4),
  z_at_review           numeric(10, 4),
  drawdown_at_review    numeric(7, 2),
  close_at_review       numeric(18, 6),
  report_date_at_review date,
  trigger_reasons       text[],
  valid_until           date,
  note                  text
);
create index if not exists idx_entry_reviews_asset on entry_reviews (asset_id, reviewed_at desc);

drop trigger if exists trg_entry_reviews_no_mutation on entry_reviews;
create trigger trg_entry_reviews_no_mutation
  before update or delete on entry_reviews
  for each row execute function fn_log_immutable();

alter table entry_reviews enable row level security;
drop policy if exists p_entry_reviews_select_own on entry_reviews;
create policy p_entry_reviews_select_own on entry_reviews
  for select to authenticated using (user_id = auth.uid());
revoke all on entry_reviews from anon;
revoke insert, update, delete, truncate, references, trigger on entry_reviews from authenticated;
grant select on entry_reviews to authenticated;

-- ----------------------------------------------------------------------------
-- 2. UI_QUALITY_VALUE_ZONE v4e2 (+ deep discount and entry review status at the end)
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
    coalesce(s.deep_z_threshold, -2.00)        as deep_z_threshold,
    coalesce(s.deep_drawdown_pct, 40.00)       as deep_drawdown_pct,
    coalesce(s.entry_review_extra_drop_pct, 15.00) as entry_review_extra_drop_pct,
    sps.high_close_252,
    f.last_report_date,
    er.outcome                                 as er_outcome,
    er.valid_until                             as er_valid_until,
    er.close_at_review                         as er_close,
    er.report_date_at_review                   as er_report_date,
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
  left join lateral (select r.outcome, r.valid_until, r.close_at_review, r.report_date_at_review
                       from entry_reviews r where r.asset_id = pa.asset_id
                      order by r.reviewed_at desc limit 1) er on true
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
         then fn_normalize_price(b.asset_id, b.mean_504 - 2 * b.stddev_504) end       as z2_price,
    -- R9 deep discount (CR-009): Z <= threshold or drawdown from the 52-week close high >= threshold
    array_remove(array[
      case when b.z_score_504 <= b.deep_z_threshold then 'Z_SCORE' end,
      case when b.high_close_252 > 0 and b.last_close is not null
                and (1 - b.last_close / b.high_close_252) * 100 >= b.deep_drawdown_pct then 'DRAWDOWN' end
    ], null)                                                                         as deep_reasons,
    case when b.high_close_252 > 0 and b.last_close is not null
         then round((1 - b.last_close / b.high_close_252) * 100, 2) end               as drawdown_252_pct,
    (b.er_outcome = 'PASSED'
     and (now() at time zone 'Asia/Jerusalem')::date <= b.er_valid_until
     and coalesce(b.last_report_date, date '1900-01-01') <= coalesce(b.er_report_date, date '1900-01-01')
     and (b.last_close is null or b.er_close is null
          or b.last_close > b.er_close * (1 - b.entry_review_extra_drop_pct / 100.0))) as er_valid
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
  g.core_shield_gate,
  -- 4e-2
  g.deep_reasons,
  g.drawdown_252_pct,
  case when g.is_legacy or cardinality(g.deep_reasons) = 0 then 'NOT_REQUIRED'
       when coalesce(g.er_valid, false) then 'VALID'
       else 'REQUIRED' end              as entry_review_status,
  case when coalesce(g.er_valid, false) then g.er_valid_until end as entry_review_valid_until
from gates g;

-- ----------------------------------------------------------------------------
-- 3. LEDGER: a deep-discount BUY without a valid review is a SOFT violation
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

    -- R9 (CR-009): a deep-discount Quality entry needs a valid entry review.
    if exists (select 1 from ui_quality_value_zone q
                where q.asset_id = new.asset_id and q.entry_review_status = 'REQUIRED') then
      v_violations := array_append(v_violations, 'ENTRY_REVIEW_REQUIRED');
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
-- 5. SETTINGS + REVIEW FINDING
-- ----------------------------------------------------------------------------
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
  elsif p_setting = 'DEEP_Z_THRESHOLD' then
    if p_value is null or p_value < -3 or p_value > -1.5 then
      raise exception 'OUT_OF_RANGE: the deep-discount Z threshold must be between -3.0 and -1.5';
    end if;
    select deep_z_threshold into v_old from user_settings where user_id = v_user;
    update user_settings set deep_z_threshold = p_value, updated_at = now() where user_id = v_user;
  elsif p_setting = 'DEEP_DRAWDOWN_PCT' then
    if p_value is null or p_value < 25 or p_value > 60 then
      raise exception 'OUT_OF_RANGE: the deep-discount drawdown must be between 25%% and 60%%';
    end if;
    select deep_drawdown_pct into v_old from user_settings where user_id = v_user;
    update user_settings set deep_drawdown_pct = p_value, updated_at = now() where user_id = v_user;
  elsif p_setting = 'BORDERLINE_BAND_PTS' then
    if p_value is null or p_value < 1 or p_value > 5 then
      raise exception 'OUT_OF_RANGE: the borderline band must be between 1 and 5 points';
    end if;
    select borderline_band_pts into v_old from user_settings where user_id = v_user;
    update user_settings set borderline_band_pts = p_value, updated_at = now() where user_id = v_user;
  else
    raise exception 'INVALID_SETTING: use INDUSTRY_CAP_PCT, BORDERLINE_BAND_PTS, DEEP_Z_THRESHOLD or DEEP_DRAWDOWN_PCT';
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
    -- R9 (CR-009)
    select 4, vz.ticker, jsonb_build_object('level', 'WARN', 'code', 'ENTRY_REVIEW_REQUIRED', 'ticker', vz.ticker,
      'reasons', to_jsonb(vz.deep_reasons),
      'message', format('%s: deep discount (%s; Z %s, %s%% below its 52-week closing high) - record an entry review (cause of the drop, Moat, ROIC trend) before buying more',
                        vz.ticker, array_to_string(vz.deep_reasons, ' + '), vz.z_score_504, vz.drawdown_252_pct))
    from ui_quality_value_zone vz where vz.user_id = p_user and vz.entry_review_status = 'REQUIRED'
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

-- ----------------------------------------------------------------------------
-- 4. USER ACTION: record an entry review
-- ----------------------------------------------------------------------------
create or replace function fn_mark_entry_review(p_asset uuid, p_cause text, p_moat text,
                                                p_roic_checked boolean, p_note text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user    uuid := auth.uid();
  v_pa      portfolio_assets%rowtype;
  v_vz      record;
  v_f       fundamentals%rowtype;
  v_moat    text := upper(nullif(btrim(p_moat), ''));
  v_days    integer;
  v_close   numeric;
  v_outcome text;
  v_until   date;
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in to record an entry review';
  end if;
  select * into v_pa from portfolio_assets where asset_id = p_asset and user_id = v_user;
  if not found then
    raise exception 'ASSET_NOT_FOUND: no such asset in your portfolio';
  end if;
  select q.entry_review_status, q.deep_reasons, q.z_score_504, q.drawdown_252_pct
    into v_vz from ui_quality_value_zone q where q.asset_id = p_asset;
  if not found or v_vz.entry_review_status = 'NOT_REQUIRED' then
    raise exception 'NOTHING_TO_REVIEW: % is not a deep-discount Quality candidate today', v_pa.ticker;
  end if;
  if p_cause is null or btrim(p_cause) = '' then
    raise exception 'CAUSE_REQUIRED: write why the price fell (one or two lines, or a link)';
  end if;
  if v_moat is null or v_moat not in ('WIDE', 'NARROW', 'NONE') then
    raise exception 'INVALID_MOAT: re-confirm the Moat as WIDE, NARROW or NONE';
  end if;
  if not coalesce(p_roic_checked, false) then
    raise exception 'ROIC_TREND_REQUIRED: check the ROIC trend of the last 3 years before confirming';
  end if;

  select * into v_f from fundamentals where symbol = v_pa.data_symbol;
  select fn_normalize_price(p_asset, dc.close) into v_close
    from daily_closes dc where dc.symbol = v_pa.data_symbol order by dc.session_date desc limit 1;
  select coalesce(s.entry_review_days, 90) into v_days from user_settings s where s.user_id = v_user;

  if v_moat = 'NONE' then
    v_outcome := 'INVALIDATED';
    v_until := null;
  else
    v_outcome := 'PASSED';
    v_until := (now() at time zone 'Asia/Jerusalem')::date + coalesce(v_days, 90);
  end if;
  -- The re-confirmed Moat is the user's current rating.
  update portfolio_assets set moat = v_moat where asset_id = p_asset;

  insert into entry_reviews (user_id, asset_id, outcome, drop_cause, moat_confirmed, roic_trend_checked,
                             roic_ttm_pct, roic_annual_pct, z_at_review, drawdown_at_review, close_at_review,
                             report_date_at_review, trigger_reasons, valid_until, note)
  values (v_user, p_asset, v_outcome, btrim(p_cause), v_moat, true,
          v_f.roic_ttm_pct, v_f.roic_annual_pct, v_vz.z_score_504, v_vz.drawdown_252_pct,
          (select dc.close from daily_closes dc where dc.symbol = v_pa.data_symbol order by dc.session_date desc limit 1),
          v_f.last_report_date, v_vz.deep_reasons, v_until, nullif(btrim(p_note), ''));

  return jsonb_build_object('ticker', v_pa.ticker, 'outcome', v_outcome, 'moat', v_moat,
    'valid_until', v_until, 'reasons', to_jsonb(v_vz.deep_reasons),
    'roic_ttm_pct', v_f.roic_ttm_pct, 'roic_annual_pct', v_f.roic_annual_pct,
    'close_at_review', round(v_close, 4),
    'reopens_if', format('%s days pass, a new quarterly report is published, or the close falls below %s',
                         coalesce(v_days, 90),
                         round(v_close * (1 - (select coalesce(s.entry_review_extra_drop_pct, 15) from user_settings s
                                               where s.user_id = v_user) / 100.0), 2)));
end;
$$;

-- ----------------------------------------------------------------------------
-- 6. PRIVILEGES
-- ----------------------------------------------------------------------------
revoke all on ui_quality_value_zone from anon;
revoke insert, update, delete, truncate, references, trigger on ui_quality_value_zone from authenticated;
grant select on ui_quality_value_zone to authenticated;

revoke execute on function public.fn_mark_entry_review(uuid, text, text, boolean, text) from public, anon;
revoke execute on function public.fn_set_rule_setting(text, numeric, boolean)          from public, anon;
revoke execute on function public.fn_portfolio_review(uuid)                            from public, anon;
grant  execute on function public.fn_mark_entry_review(uuid, text, text, boolean, text) to authenticated;
grant  execute on function public.fn_set_rule_setting(text, numeric, boolean)          to authenticated;
grant  execute on function public.fn_portfolio_review(uuid)                            to authenticated;

-- ============================================================================
-- END OF PHASE 4e-2
-- ============================================================================
