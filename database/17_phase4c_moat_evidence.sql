-- ============================================================================
-- FORTFOLIO 2.0 - PHASE 4c: MOAT EVIDENCE (level A)
-- Target: Supabase (PostgreSQL 15+). Apply AFTER 16.
-- Spec: docs/spec/FORTFOLIO_SPEC.md §6 R1, phase 4c. Approved 2026-12-13.
-- ============================================================================
-- R1  The Moat stays the user's own rating. Quantitative evidence from up to 10
--     fiscal years (backend/app/moat.py) produces a SUGGESTED rating
--     (WIDE / NARROW / NONE, score 0-10, ROIC gates: WIDE needs persistent and
--     non-declining ROIC; ROIC rarely >= 15% -> NONE; cap_reason says which). The suggestion never changes a
--     rating, never opens or closes a gate and never blocks anything.
--     Only a rating the user sets counts (fn_confirm_moat or a direct edit).
--     Every rating change - and every explicit confirmation - is logged in
--     moat_decisions (append-only) with the evidence in front of the user at
--     that moment. The portfolio review reports, as information only:
--       MOAT_SUGGESTION_AVAILABLE  unrated asset with a data-based suggestion
--       MOAT_DIFFERS               the user's rating differs from the suggestion
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. GLOBAL EVIDENCE (service-role writes, like fundamentals)
-- ----------------------------------------------------------------------------
create table if not exists moat_evidence (
  symbol                  text          primary key,         -- portfolio_assets.data_symbol
  method_version          text          not null,
  status                  text          not null
                          check (status in ('OK', 'PARTIAL', 'INSUFFICIENT_DATA', 'NOT_COVERED')),
  score                   integer       check (score between 0 and 10),
  max_score               integer       not null default 10,
  suggested_moat          text          check (suggested_moat in ('WIDE', 'NARROW', 'NONE')),
  cap_reason              text          check (cap_reason in ('ROIC_NOT_PERSISTENT', 'ROIC_TREND_DOWN', 'ROIC_RARELY_ABOVE_15')),
  years_used              integer       not null default 0,
  latest_fiscal_year_end  date,
  roic_years_above_15     integer,
  roic_window_avg_pct     numeric(10, 2),
  roic_3y_avg_pct         numeric(10, 2),
  roic_min_pct            numeric(10, 2),
  op_margin_5y_avg_pct    numeric(10, 2),
  op_margin_5y_std_pts    numeric(10, 2),
  revenue_up_years        integer,
  revenue_years_compared  integer,
  fcf_conversion_5y_pct   numeric(10, 2),
  points                  jsonb,
  missing                 text[],
  roic_by_year            jsonb,
  source                  text          not null default 'FMP',
  fetched_at              timestamptz   not null default now(),
  check (status in ('INSUFFICIENT_DATA', 'NOT_COVERED') or suggested_moat is not null)
);

comment on table moat_evidence is
  'Phase 4c: quantitative Moat evidence per symbol and a SUGGESTED rating. Evidence only - never the rating (R1).';

alter table moat_evidence enable row level security;
drop policy if exists p_moat_evidence_read on moat_evidence;
create policy p_moat_evidence_read on moat_evidence for select to authenticated using (true);
revoke all on moat_evidence from anon;
revoke insert, update, delete, truncate, references, trigger on moat_evidence from authenticated;
grant select on moat_evidence to authenticated;

-- ----------------------------------------------------------------------------
-- 2. DECISION LOG (append-only)
-- ----------------------------------------------------------------------------
create table if not exists moat_decisions (
  decision_id      uuid         primary key default gen_random_uuid(),
  user_id          uuid         not null references auth.users (id) on delete cascade,
  asset_id         uuid         not null references portfolio_assets (asset_id) on delete cascade,
  decided_at       timestamptz  not null default now(),
  source           text         not null check (source in ('CONFIRM', 'INITIAL', 'OTHER')),
  previous_moat    text,
  moat             text         not null check (moat in ('WIDE', 'NARROW', 'NONE', 'UNRATED')),
  suggested_moat   text,
  evidence_score   integer,
  agrees           boolean,
  evidence         jsonb,
  note             text
);
create index if not exists idx_moat_decisions_asset on moat_decisions (asset_id, decided_at desc);

comment on table moat_decisions is
  'Phase 4c: every Moat rating change or confirmation, with the evidence shown at that moment. Append-only.';

drop trigger if exists trg_moat_decisions_no_mutation on moat_decisions;
create trigger trg_moat_decisions_no_mutation
  before update or delete on moat_decisions
  for each row execute function fn_log_immutable();

alter table moat_decisions enable row level security;
drop policy if exists p_moat_decisions_select_own on moat_decisions;
create policy p_moat_decisions_select_own on moat_decisions
  for select to authenticated using (user_id = auth.uid());
revoke all on moat_decisions from anon;
revoke insert, update, delete, truncate, references, trigger on moat_decisions from authenticated;
grant select on moat_decisions to authenticated;

-- ----------------------------------------------------------------------------
-- 3. LOGGING TRIGGER: one place logs every rating change, whatever the path
-- ----------------------------------------------------------------------------
create or replace function fn_evidence_snapshot(p_symbol text)
returns jsonb
language sql
stable
set search_path = public
as $$
  select to_jsonb(e) - 'symbol' from moat_evidence e where e.symbol = p_symbol
$$;

create or replace function fn_log_moat_decision()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_source text := nullif(current_setting('fortfolio.moat_source', true), '');
  v_note   text := nullif(current_setting('fortfolio.moat_note', true), '');
  v_ev     moat_evidence%rowtype;
begin
  if tg_op = 'INSERT' then
    if new.moat = 'UNRATED' then return new; end if;
    v_source := 'INITIAL';
  elsif new.moat is not distinct from old.moat and v_source is distinct from 'CONFIRM' then
    return new;                                   -- no change and no explicit confirmation
  end if;
  select * into v_ev from moat_evidence e where e.symbol = new.data_symbol;
  insert into moat_decisions (user_id, asset_id, source, previous_moat, moat, suggested_moat,
                              evidence_score, agrees, evidence, note)
  values (new.user_id, new.asset_id, coalesce(v_source, 'OTHER'),
          case when tg_op = 'UPDATE' then old.moat end, new.moat,
          v_ev.suggested_moat, v_ev.score,
          case when v_ev.suggested_moat is not null and new.moat <> 'UNRATED'
               then new.moat = v_ev.suggested_moat end,
          fn_evidence_snapshot(new.data_symbol),
          case when v_source = 'CONFIRM' then v_note end);
  return new;
end;
$$;

drop trigger if exists trg_portfolio_assets_moat_log on portfolio_assets;
create trigger trg_portfolio_assets_moat_log
  after insert or update of moat on portfolio_assets
  for each row execute function fn_log_moat_decision();

-- ----------------------------------------------------------------------------
-- 4. USER ACTION: confirm or set the rating, with the evidence in view
-- ----------------------------------------------------------------------------
create or replace function fn_confirm_moat(p_asset uuid, p_moat text, p_note text default null)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_moat text := upper(nullif(btrim(p_moat), ''));
  v_pa   portfolio_assets%rowtype;
  v_ev   moat_evidence%rowtype;
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in first';
  end if;
  select * into v_pa from portfolio_assets pa where pa.asset_id = p_asset and pa.user_id = v_user;
  if not found then
    raise exception 'ASSET_NOT_FOUND: no such asset in your portfolio';
  end if;
  if v_pa.asset_type <> 'STOCK' then
    raise exception 'NOT_A_STOCK: %: a Moat is rated for individual stocks only', v_pa.ticker;
  end if;
  if v_moat is null or v_moat not in ('WIDE', 'NARROW', 'NONE') then
    raise exception 'INVALID_MOAT: rate the Moat as WIDE, NARROW or NONE';
  end if;

  perform set_config('fortfolio.moat_source', 'CONFIRM', true);
  perform set_config('fortfolio.moat_note', coalesce(btrim(p_note), ''), true);
  update portfolio_assets set moat = v_moat where asset_id = p_asset;
  perform set_config('fortfolio.moat_source', '', true);
  perform set_config('fortfolio.moat_note', '', true);

  select * into v_ev from moat_evidence e where e.symbol = v_pa.data_symbol;
  return jsonb_build_object(
    'ticker', v_pa.ticker, 'previous_moat', v_pa.moat, 'moat', v_moat,
    'suggested_moat', v_ev.suggested_moat, 'score', v_ev.score, 'evidence_status', v_ev.status,
    'agrees', case when v_ev.suggested_moat is not null then v_moat = v_ev.suggested_moat end,
    'message', case
      when v_ev.suggested_moat is null then format('%s: Moat set to %s (no data-based suggestion to compare)', v_pa.ticker, v_moat)
      when v_moat = v_ev.suggested_moat then format('%s: Moat set to %s - matches the data-based suggestion (%s/10)', v_pa.ticker, v_moat, v_ev.score)
      else format('%s: Moat set to %s - your rating; the data-based suggestion is %s (%s/10). Your rating is the one the rules use',
                  v_pa.ticker, v_moat, v_ev.suggested_moat, v_ev.score) end);
end;
$$;

-- ----------------------------------------------------------------------------
-- 5. VIEW: evidence next to the user's rating
-- ----------------------------------------------------------------------------
create or replace view ui_moat_evidence
with (security_invoker = true)
as
select
  pa.user_id, pa.asset_id, pa.ticker, pa.data_symbol, pa.layer_code, pa.is_legacy,
  (fn_units_held(pa.user_id, pa.asset_id) > 0)            as is_held,
  pa.moat,
  e.suggested_moat, e.cap_reason,
  e.score, e.max_score, e.status as evidence_status, e.method_version,
  e.years_used, e.latest_fiscal_year_end,
  e.roic_years_above_15, e.roic_window_avg_pct, e.roic_3y_avg_pct, e.roic_min_pct,
  e.op_margin_5y_avg_pct, e.op_margin_5y_std_pts,
  e.revenue_up_years, e.revenue_years_compared,
  e.fcf_conversion_5y_pct, e.points, e.missing, e.roic_by_year,
  e.fetched_at as evidence_fetched_at,
  case when e.suggested_moat is null then 'NO_SUGGESTION'
       when pa.moat = 'UNRATED' then 'UNRATED'
       when pa.moat = e.suggested_moat then 'MATCHES'
       else 'DIFFERS' end                                   as review_status,
  d.decided_at as last_decision_at, d.source as last_decision_source,
  d.suggested_moat as suggestion_at_last_decision, d.note as last_decision_note
from portfolio_assets pa
left join moat_evidence e on e.symbol = pa.data_symbol
left join lateral (select x.decided_at, x.source, x.suggested_moat, x.note from moat_decisions x
                    where x.asset_id = pa.asset_id order by x.decided_at desc limit 1) d on true
where pa.is_active and pa.asset_type = 'STOCK' and pa.layer_code <> 'CORE';

revoke all on ui_moat_evidence from anon;
revoke insert, update, delete, truncate, references, trigger on ui_moat_evidence from authenticated;
grant select on ui_moat_evidence to authenticated;

-- ----------------------------------------------------------------------------
-- 6. PORTFOLIO REVIEW v4c (= v4e2 + Moat evidence findings and holdings field)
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
            'exposure_bucket', m.exposure_bucket,
            'moat_suggested', (select e.suggested_moat from moat_evidence e where e.symbol = vz.data_symbol)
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
    select 4, me.ticker, jsonb_build_object('level', 'INFO', 'code', 'MOAT_SUGGESTION_AVAILABLE', 'ticker', me.ticker,
      'suggested_moat', me.suggested_moat, 'score', me.score,
      'message', format('%s: data-based evidence suggests a %s Moat (%s/10 over %s years) - review it and set your rating (the suggestion is not a rating)',
                        me.ticker, me.suggested_moat, me.score, me.years_used))
    from ui_moat_evidence me where me.user_id = p_user and me.review_status = 'UNRATED' and not me.is_legacy
    union all
    select 5, me.ticker, jsonb_build_object('level', 'INFO', 'code', 'MOAT_DIFFERS', 'ticker', me.ticker,
      'moat', me.moat, 'suggested_moat', me.suggested_moat, 'score', me.score,
      'message', format('%s: your Moat rating is %s; data-based evidence suggests %s (%s/10). Your rating stays in force - review the evidence and confirm or change it',
                        me.ticker, me.moat, me.suggested_moat, me.score))
    from ui_moat_evidence me where me.user_id = p_user and me.review_status = 'DIFFERS' and not me.is_legacy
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
-- 7. PRIVILEGES
-- ----------------------------------------------------------------------------
revoke execute on function public.fn_confirm_moat(uuid, text, text)   from public, anon;
revoke execute on function public.fn_portfolio_review(uuid)           from public, anon;
revoke execute on function public.fn_log_moat_decision()              from public, anon, authenticated;
revoke execute on function public.fn_evidence_snapshot(text)          from public, anon;
grant  execute on function public.fn_confirm_moat(uuid, text, text)   to authenticated;
grant  execute on function public.fn_portfolio_review(uuid)           to authenticated;
grant  execute on function public.fn_evidence_snapshot(text)          to authenticated;

-- ============================================================================
-- END OF PHASE 4c
-- ============================================================================
