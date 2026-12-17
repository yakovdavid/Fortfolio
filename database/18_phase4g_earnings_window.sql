-- ============================================================================
-- FORTFOLIO 2.0 - PHASE 4g: EARNINGS-PROXIMITY WARNING (CR-013)
-- Target: Supabase (PostgreSQL 15+). Apply AFTER 17.
-- Spec: docs/spec/FORTFOLIO_SPEC.md §14 CR-013. Approved 2026-12-17.
-- ============================================================================
-- A Quality stock (held or watchlist, not Legacy) whose next quarterly report
-- is within `earnings_window_sessions` weekdays gets EARNINGS_SOON, with the
-- date and the number of sessions. After a report the flag stays until the
-- first completed close after the report date. No next date and no recent
-- report -> EARNINGS_DATE_UNKNOWN (information only).
-- WARNING ONLY: never in buy_lock, never blocks a ledger entry, never creates
-- a trade. Shown in ui_earnings_proximity, the portfolio review (finding) and
-- the cash plan (each trade / candidate carries it). Every recorded Quality
-- BUY stores the status as of its trade date in trade_earnings_flags
-- (append-only) for post-mortems.
-- Sessions are counted as weekdays (exchange holidays are not modelled).
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. SETTING
-- ----------------------------------------------------------------------------
alter table user_settings
  add column if not exists earnings_window_sessions integer not null default 10
    check (earnings_window_sessions between 0 and 20);

comment on column user_settings.earnings_window_sessions is
  'CR-013: warn before a Quality BUY when the next report is within this many weekdays (0 = off). Changes logged.';

alter table rule_setting_changes drop constraint if exists rule_setting_changes_setting_check;
alter table rule_setting_changes add constraint rule_setting_changes_setting_check
  check (setting in ('INDUSTRY_CAP_PCT', 'BORDERLINE_BAND_PTS', 'INDUSTRY_GROUP',
                     'EXPOSURE', 'CORE_TARGETS', 'PREFERRED_FUND',
                     'DEEP_Z_THRESHOLD', 'DEEP_DRAWDOWN_PCT', 'CASH_PLAN',
                     'EARNINGS_WINDOW_SESSIONS'));

-- ----------------------------------------------------------------------------
-- 2. STATUS FUNCTIONS
-- ----------------------------------------------------------------------------
-- Weekdays in (p_from, p_to]; 0 when p_to <= p_from.
create or replace function fn_weekdays_between(p_from date, p_to date)
returns integer
language sql
immutable
set search_path = public
as $$
  select case when p_to is null or p_from is null or p_to <= p_from then 0
              else (select count(*)::int from generate_series(p_from + 1, p_to, interval '1 day') d
                     where extract(isodow from d) < 6) end
$$;

-- {flag, report_date, sessions} for one symbol as of a date.
create or replace function fn_earnings_status(p_symbol text, p_as_of date, p_window integer)
returns jsonb
language plpgsql
stable
set search_path = public
as $$
declare
  v_last   date;
  v_next   date;
  v_report date;
  v_sess   integer;
begin
  if coalesce(p_window, 0) <= 0 then
    return jsonb_build_object('flag', null, 'report_date', null, 'sessions', null);
  end if;
  select f.last_report_date, f.next_report_date into v_last, v_next from fundamentals f where f.symbol = p_symbol;

  -- A report on or before the date with no completed close after it yet: the market has not priced it.
  if v_last is not null and v_last <= p_as_of and v_last >= p_as_of - 7
     and not exists (select 1 from daily_closes d where d.symbol = p_symbol
                       and d.session_date > v_last and d.session_date <= p_as_of) then
    return jsonb_build_object('flag', 'EARNINGS_SOON', 'report_date', v_last, 'sessions', 0);
  end if;

  -- First known report on or after the date (a back-dated BUY looks at the report that followed it).
  v_report := case when v_last is not null and v_last >= p_as_of then v_last
                   when v_next is not null and v_next >= p_as_of then v_next end;
  if v_report is null then
    return jsonb_build_object('flag', 'EARNINGS_DATE_UNKNOWN', 'report_date', null, 'sessions', null);
  end if;
  v_sess := fn_weekdays_between(p_as_of, v_report);
  return jsonb_build_object('flag', case when v_sess <= p_window then 'EARNINGS_SOON' end,
                            'report_date', v_report, 'sessions', v_sess);
end;
$$;

-- ----------------------------------------------------------------------------
-- 3. VIEW
-- ----------------------------------------------------------------------------
create or replace view ui_earnings_proximity
with (security_invoker = true)
as
select pa.user_id, pa.asset_id, pa.ticker, pa.data_symbol, pa.is_legacy,
       (fn_units_held(pa.user_id, pa.asset_id) > 0)               as is_held,
       s.earnings_window_sessions                                  as window_sessions,
       f.last_report_date, f.next_report_date,
       st->>'flag'                                                 as earnings_flag,
       (st->>'report_date')::date                                  as report_date,
       (st->>'sessions')::integer                                  as sessions_to_report
from portfolio_assets pa
join user_settings s on s.user_id = pa.user_id
left join fundamentals f on f.symbol = pa.data_symbol
cross join lateral (select fn_earnings_status(pa.data_symbol, (now() at time zone 'America/New_York')::date,
                                              s.earnings_window_sessions) as st) x
where pa.is_active and pa.asset_type = 'STOCK' and pa.layer_code = 'QUALITY';

revoke all on ui_earnings_proximity from anon;
revoke insert, update, delete, truncate, references, trigger on ui_earnings_proximity from authenticated;
grant select on ui_earnings_proximity to authenticated;

-- ----------------------------------------------------------------------------
-- 4. BUY LOG (append-only): the status at the moment of every Quality BUY
-- ----------------------------------------------------------------------------
create table if not exists trade_earnings_flags (
  entry_id           uuid         primary key references ops_log (entry_id) on delete cascade,
  user_id            uuid         not null references auth.users (id) on delete cascade,
  asset_id           uuid         not null references portfolio_assets (asset_id) on delete cascade,
  trade_date         date         not null,
  earnings_flag      text         not null check (earnings_flag in ('EARNINGS_SOON', 'EARNINGS_DATE_UNKNOWN', 'NONE', 'OFF')),
  report_date        date,
  sessions_to_report integer,
  window_sessions    integer      not null,
  recorded_at        timestamptz  not null default now()
);
create index if not exists idx_trade_earnings_flags_user on trade_earnings_flags (user_id, trade_date desc);

comment on table trade_earnings_flags is
  'CR-013: earnings proximity as of the trade date for every recorded Quality BUY. Append-only, written by trigger.';

drop trigger if exists trg_trade_earnings_flags_no_mutation on trade_earnings_flags;
create trigger trg_trade_earnings_flags_no_mutation
  before update or delete on trade_earnings_flags
  for each row execute function fn_log_immutable();

alter table trade_earnings_flags enable row level security;
drop policy if exists p_trade_earnings_flags_select_own on trade_earnings_flags;
create policy p_trade_earnings_flags_select_own on trade_earnings_flags
  for select to authenticated using (user_id = auth.uid());
revoke all on trade_earnings_flags from anon;
revoke insert, update, delete, truncate, references, trigger on trade_earnings_flags from authenticated;
grant select on trade_earnings_flags to authenticated;

create or replace function fn_log_trade_earnings_flag()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_pa     portfolio_assets%rowtype;
  v_window integer;
  v_date   date;
  v_st     jsonb;
begin
  if new.transaction_type <> 'BUY' or new.asset_id is null then
    return new;
  end if;
  select * into v_pa from portfolio_assets where asset_id = new.asset_id;
  if not found or v_pa.layer_code <> 'QUALITY' or v_pa.asset_type <> 'STOCK' then
    return new;
  end if;
  select coalesce(earnings_window_sessions, 10) into v_window from user_settings where user_id = new.user_id;
  v_date := (new.executed_at at time zone 'America/New_York')::date;
  v_st := fn_earnings_status(v_pa.data_symbol, v_date, v_window);
  insert into trade_earnings_flags (entry_id, user_id, asset_id, trade_date, earnings_flag, report_date,
                                    sessions_to_report, window_sessions)
  values (new.entry_id, new.user_id, new.asset_id, v_date,
          case when v_window = 0 then 'OFF' else coalesce(v_st->>'flag', 'NONE') end,
          (v_st->>'report_date')::date, (v_st->>'sessions')::integer, v_window);
  return new;
end;
$$;

drop trigger if exists trg_ops_log_earnings_flag on ops_log;
create trigger trg_ops_log_earnings_flag
  after insert on ops_log
  for each row execute function fn_log_trade_earnings_flag();

-- Earnings object for one ticker of the user (cash plan helper).
create or replace function fn_earnings_json(p_user uuid, p_ticker text)
returns jsonb
language sql
stable
set search_path = public
as $$
  select jsonb_build_object('flag', e.earnings_flag, 'report_date', e.report_date, 'sessions', e.sessions_to_report)
    from ui_earnings_proximity e
   where e.user_id = p_user and e.ticker = p_ticker and e.earnings_flag is not null
   limit 1
$$;

-- Adds an "earnings" key to every element (by ticker) that has a flag.
create or replace function fn_attach_earnings(p_user uuid, p_items jsonb)
returns jsonb
language sql
stable
set search_path = public
as $$
  select coalesce(jsonb_agg(case when fn_earnings_json(p_user, t->>'ticker') is not null
                                 then t || jsonb_build_object('earnings', fn_earnings_json(p_user, t->>'ticker'))
                                 else t end order by o), '[]'::jsonb)
    from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) with ordinality as x(t, o)
$$;

-- ----------------------------------------------------------------------------
-- 5. RULE SETTING, PORTFOLIO REVIEW AND CASH PLAN (= previous versions + CR-013)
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
  elsif p_setting = 'EARNINGS_WINDOW_SESSIONS' then
    if p_value is null or p_value < 0 or p_value > 20 or p_value <> trunc(p_value) then
      raise exception 'OUT_OF_RANGE: the earnings window must be a whole number of sessions between 0 and 20 (0 = off)';
    end if;
    select earnings_window_sessions into v_old from user_settings where user_id = v_user;
    if p_value < v_old then
      -- Narrowing (or switching off): show which warnings would disappear, apply only after confirmation.
      select coalesce(jsonb_agg(jsonb_build_object('ticker', e.ticker, 'report_date', e.report_date,
                                                   'sessions', e.sessions_to_report) order by e.ticker), '[]'::jsonb)
        into v_unlock
        from ui_earnings_proximity e
       where e.user_id = v_user and e.earnings_flag = 'EARNINGS_SOON'
         and (p_value = 0 or e.sessions_to_report > p_value);
      if not coalesce(p_confirm, false) then
        return jsonb_build_object('applied', false, 'requires_confirmation', true, 'setting', p_setting,
                                  'old_value', v_old, 'new_value', p_value, 'would_unlock', v_unlock);
      end if;
    end if;
    update user_settings set earnings_window_sessions = p_value::integer, updated_at = now() where user_id = v_user;
  else
    raise exception 'INVALID_SETTING: use INDUSTRY_CAP_PCT, BORDERLINE_BAND_PTS, DEEP_Z_THRESHOLD, DEEP_DRAWDOWN_PCT or EARNINGS_WINDOW_SESSIONS';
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
            'exposure_bucket', m.exposure_bucket,
            'moat_suggested', (select e.suggested_moat from moat_evidence e where e.symbol = vz.data_symbol),
            'earnings_flag', (select ep.earnings_flag from ui_earnings_proximity ep where ep.asset_id = m.asset_id),
            'next_report_date', (select ep.report_date from ui_earnings_proximity ep where ep.asset_id = m.asset_id)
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
    select 4, ep.ticker, jsonb_build_object('level', 'INFO', 'code', 'EARNINGS_SOON', 'ticker', ep.ticker,
      'report_date', ep.report_date, 'sessions', ep.sessions_to_report,
      'message', case when ep.sessions_to_report = 0
                      then format('%s: reported on %s - wait for the first close after the report before a BUY decision (warning, not a lock)',
                                  ep.ticker, ep.report_date)
                      else format('%s: quarterly report on %s, in %s sessions - a BUY now is allowed by rule, but the report can move the price sharply (warning, not a lock)',
                                  ep.ticker, ep.report_date, ep.sessions_to_report) end)
    from ui_earnings_proximity ep where ep.user_id = p_user and ep.earnings_flag = 'EARNINGS_SOON' and not ep.is_legacy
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

create or replace function fn_cash_plan(p_user uuid)
returns jsonb
language plpgsql
stable
set search_path = public
as $$
declare
  s            user_settings%rowtype;
  v_today      date := (now() at time zone 'Asia/Jerusalem')::date;
  v_base       char(3);
  v_cash_base  numeric;
  v_invested   numeric;
  v_total      numeric;
  v_bp         jsonb := '{}'::jsonb;      -- buying power per currency (local), decremented as trades are placed
  v_bp_start   jsonb;                     -- buying power before any trade (what the user has)
  v_min        jsonb := '{}'::jsonb;      -- minimum trade per market (local)
  v_layers     jsonb := '[]'::jsonb;
  v_trades     jsonb := '[]'::jsonb;
  v_below      jsonb := '[]'::jsonb;
  v_review     jsonb;
  v_closest    jsonb;
  v_route      jsonb;
  v_notes      jsonb := '[]'::jsonb;
  v_verdict    text;
  v_reason     text;
  v_bp_base    numeric := 0;
  v_min_base   numeric;
  v_next_dep   date;
  v_waiting    boolean := false;
  l            record;
  c            record;
  v_head       numeric;
  v_fx         numeric;
  v_room       numeric;
  v_units      numeric;
  v_amount     numeric;
  v_mt         numeric;
  v_fee        numeric;
  v_placed     boolean;
  r            record;
begin
  select * into s from user_settings where user_id = p_user;
  v_base := coalesce(s.base_currency, 'ILS');
  v_cash_base := coalesce(fn_available_cash_base(p_user), 0);
  select coalesce(sum(m.market_value_base), 0) into v_invested from ui_pipeline_metrics m where m.user_id = p_user;
  v_total := v_invested + v_cash_base;

  -- Buying power per currency = ledger cash - operational buffer (GR1), never below 0.
  for r in select distinct o.currency as ccy from ops_log o where o.user_id = p_user loop
    v_bp := v_bp || jsonb_build_object(r.ccy, round(greatest(fn_cash_balance(p_user, r.ccy)
              - case when r.ccy = s.operational_cash_buffer_currency then coalesce(s.operational_cash_buffer, 0) else 0 end, 0), 2));
    v_bp_base := v_bp_base + greatest(fn_cash_balance(p_user, r.ccy)
              - case when r.ccy = s.operational_cash_buffer_currency then coalesce(s.operational_cash_buffer, 0) else 0 end, 0)
              * coalesce(fn_fx_rate(r.ccy, v_base), 0);
  end loop;
  v_bp_start := v_bp;
  v_min := jsonb_build_object('US', fn_min_trade(p_user, 'US', 'USD'), 'TASE', fn_min_trade(p_user, 'TASE', 'ILS'));
  select min(x.v) into v_min_base from (
    select fn_min_trade(p_user, 'US', 'USD') * fn_fx_rate('USD', v_base) as v
    union all select fn_min_trade(p_user, 'TASE', 'ILS') * fn_fx_rate('ILS', v_base)) x where x.v is not null;
  if v_min_base is null then
    v_notes := v_notes || to_jsonb('Fee schedule not set: the minimum trade is unknown, trades are sized without it'::text);
  end if;

  -- Layer gaps (cash is in the denominator; the credit line never is).
  select coalesce(jsonb_agg(jsonb_build_object(
           'layer', al.layer_code, 'target_pct', al.target_weight_pct,
           'actual_pct', round(coalesce(v.val, 0) / nullif(v_total, 0) * 100, 2),
           'gap_pts', round(al.target_weight_pct - coalesce(v.val, 0) / nullif(v_total, 0) * 100, 2),
           'room_base', round(greatest((al.target_weight_pct + coalesce(s.overweight_tolerance_pct, 1)) / 100.0 * v_total
                                       - coalesce(v.val, 0), 0), 2))
           order by al.target_weight_pct - coalesce(v.val, 0) / nullif(v_total, 0) * 100 desc), '[]'::jsonb)
    into v_layers
    from allocation_layers al
    left join (select m.layer_code, sum(m.market_value_base) as val from ui_pipeline_metrics m
                where m.user_id = p_user group by m.layer_code) v on v.layer_code = al.layer_code
   where al.user_id = p_user;

  v_route := fn_core_routing(p_user);

  -- Fill the largest gap first, within buying power and the layer's room.
  for l in select * from jsonb_to_recordset(v_layers) as x(layer text, target_pct numeric, actual_pct numeric,
                                                            gap_pts numeric, room_base numeric)
           where x.gap_pts > 0 and x.target_pct > 0 loop
    v_head := l.room_base;
    v_placed := false;
    for c in
      select q.*
        from (
          -- Core: the asset chosen by the Core routing (CR-012)
          select 1 as ord, pa.asset_id, pa.ticker, pa.asset_type, pa.currency, pa.exchange,
                 fn_normalize_price(pa.asset_id, pa.current_price) as price,
                 not fn_plan_price_ok(pa.asset_type, pa.exchange, pa.price_updated_at, pa.price_as_of, coalesce(s.market_data_ttl_minutes, 15)) as stale,
                 null::numeric as ceiling, null::numeric as z, coalesce(m.current_weight_pct, 0) as weight
            from portfolio_assets pa
            left join ui_pipeline_metrics m on m.asset_id = pa.asset_id
           where l.layer = 'CORE' and pa.asset_id = (v_route->>'route_asset_id')::uuid
          union all
          -- Quality: Value Zone names that need no entry review, lowest Z first
          select 2, pa.asset_id, pa.ticker, pa.asset_type, pa.currency, pa.exchange,
                 fn_normalize_price(pa.asset_id, pa.current_price),
                 not fn_plan_price_ok(pa.asset_type, pa.exchange, pa.price_updated_at, pa.price_as_of, coalesce(s.market_data_ttl_minutes, 15)),
                 vz.price_at_z_minus_1, vz.z_score_504, vz.current_weight_pct
            from ui_quality_value_zone vz
            join portfolio_assets pa on pa.asset_id = vz.asset_id
           where vz.user_id = p_user and vz.layer_code = l.layer and vz.classification = 'VALUE_ZONE'
             and vz.entry_review_status <> 'REQUIRED'
        ) q
       order by q.ord, q.z nulls last
    loop
      exit when v_placed;
      if c.stale or c.price is null or c.price <= 0 then
        v_below := v_below || jsonb_build_object('layer', l.layer, 'ticker', c.ticker, 'reason', 'DATA_STALE');
        continue;
      end if;
      v_fx := fn_fx_rate(c.currency, v_base);
      if v_fx is null then
        v_below := v_below || jsonb_build_object('layer', l.layer, 'ticker', c.ticker, 'reason', 'FX_MISSING');
        continue;
      end if;
      v_room := least(v_head / v_fx, coalesce((v_bp->>c.currency)::numeric, 0));
      if c.asset_type = 'STOCK' then
        v_room := least(v_room, greatest((coalesce(s.single_stock_cap_pct, 5) - c.weight) / 100.0 * v_total, 0) / v_fx);
      end if;
      v_units := floor(v_room / c.price);
      v_amount := round(v_units * c.price, 2);
      v_mt := (v_min->>fn_market_for_exchange(c.exchange))::numeric;
      if v_units < 1 or v_amount < coalesce(v_mt, 0) then
        v_below := v_below || jsonb_build_object('layer', l.layer, 'ticker', c.ticker, 'reason', 'BELOW_MINIMUM_TRADE',
                     'max_amount', round(v_room, 2), 'currency', c.currency, 'minimum_trade', v_mt);
        continue;
      end if;
      v_fee := fn_expected_fee(p_user, c.asset_id, v_amount, c.currency);
      v_trades := v_trades || jsonb_build_object(
        'layer', l.layer, 'ticker', c.ticker, 'asset_id', c.asset_id, 'order_type', 'LIMIT',
        'units', v_units, 'last_price', round(c.price, 4), 'price_ceiling', round(c.ceiling, 4),
        'amount', v_amount, 'currency', c.currency, 'est_fee', round(v_fee, 2),
        'fee_pct', round(v_fee / nullif(v_amount, 0) * 100, 3),
        'layer_gap_pts', l.gap_pts,
        'layer_after_pct', round(l.actual_pct + v_amount * v_fx / nullif(v_total, 0) * 100, 2),
        'why', case when l.layer = 'CORE' then 'Core gap; class ' || coalesce(v_route->>'route_bucket', 'n/a') || ' - ' || (v_route->>'reason')
                    else format('Quality gap; Value Zone (Z %s), entry rules pass', c.z) end);
      v_bp := jsonb_set(v_bp, array[c.currency::text],
                        to_jsonb(round((v_bp->>c.currency)::numeric - v_amount - coalesce(v_fee, 0), 2)));
      v_placed := true;
    end loop;
  end loop;

  select coalesce(jsonb_agg(jsonb_build_object('ticker', vz.ticker, 'reasons', to_jsonb(vz.deep_reasons),
                                               'z', vz.z_score_504, 'drawdown_pct', vz.drawdown_252_pct)
                            order by vz.ticker), '[]'::jsonb)
    into v_review
    from ui_quality_value_zone vz
   where vz.user_id = p_user and vz.entry_review_status = 'REQUIRED' and vz.classification = 'VALUE_ZONE';

  select coalesce(jsonb_agg(x.o order by x.z), '[]'::jsonb) into v_closest
    from (select vz.z_score_504 as z,
                 jsonb_build_object('ticker', vz.ticker, 'classification', vz.classification, 'z', vz.z_score_504,
                                    'price_at_z_minus_1', vz.price_at_z_minus_1,
                                    'last_close_vs_gate_pct', vz.last_close_vs_gate_pct) as o
            from ui_quality_value_zone vz
           where vz.user_id = p_user and not vz.is_legacy and vz.classification in ('WATCH', 'VALUE_ZONE', 'NEEDS_RATING')
             and vz.z_score_504 is not null
           order by vz.z_score_504 limit 3) x;

  -- Expected deposit (P2, WAIT_DEPOSIT)
  if s.deposit_day_of_month is not null then
    v_next_dep := make_date(extract(year from v_today)::int, extract(month from v_today)::int, s.deposit_day_of_month);
    if v_next_dep < v_today then v_next_dep := (v_next_dep + interval '1 month')::date; end if;
    v_waiting := v_next_dep - v_today <= s.deposit_wait_days
      and not exists (select 1 from ops_log o where o.user_id = p_user and o.transaction_type = 'DEPOSIT'
                        and (o.executed_at at time zone 'Asia/Jerusalem')::date >= v_next_dep - s.deposit_wait_days);
  end if;

  if v_waiting then
    v_verdict := 'WAIT_DEPOSIT';
    v_reason := format('A deposit is expected by %s: one larger trade after it costs fewer fees than splitting now', v_next_dep);
  elsif jsonb_array_length(v_trades) > 0 then
    v_verdict := case when not exists (select 1 from jsonb_array_elements(v_trades) t where t->>'layer' <> 'CORE')
                      then 'CORE_ONLY' else 'DEPLOY' end;
    v_reason := case when v_verdict = 'CORE_ONLY' then 'Only a Core purchase is allowed by the rules today'
                     else 'The rules allow the trades below' end;
  else
    v_verdict := 'HOLD_CASH';
    v_reason := case when coalesce((v_bp->>'USD')::numeric, 0) < coalesce((v_min->>'US')::numeric, 0.01)
                          and coalesce((v_bp->>'ILS')::numeric, 0) < coalesce((v_min->>'TASE')::numeric, 0.01)
                       then 'Buying power is below the minimum trade in every market (USD for US, ILS for TASE)'
                     else 'No purchase is allowed by the rules today' end;
  end if;

  -- CR-013: earnings proximity on every listed name (warning only, nothing is removed).
  v_trades  := fn_attach_earnings(p_user, v_trades);
  v_review  := fn_attach_earnings(p_user, v_review);
  v_closest := fn_attach_earnings(p_user, v_closest);
  select v_notes || coalesce(jsonb_agg(to_jsonb(
           case when (t->'earnings'->>'sessions')::int = 0
                then format('%s: reported on %s - the market has not closed on the report yet (warning, not a lock)',
                            t->>'ticker', t->'earnings'->>'report_date')
                else format('%s: quarterly report on %s, in %s sessions - the trade is allowed by rule; the report can move the price sharply (warning, not a lock)',
                            t->>'ticker', t->'earnings'->>'report_date', t->'earnings'->>'sessions') end)), '[]'::jsonb)
    into v_notes
    from jsonb_array_elements(v_trades) t
   where t->'earnings'->>'flag' = 'EARNINGS_SOON';

  return jsonb_build_object(
    'plan_date', v_today,
    'verdict', v_verdict,
    'reason', v_reason,
    'base_currency', v_base,
    'buying_power', v_bp_start,
    'buying_power_after_trades', v_bp,
    'buying_power_base', round(v_bp_base, 2),
    'minimum_trade', v_min,
    'layers', v_layers,
    'trades', case when v_verdict = 'WAIT_DEPOSIT' then '[]'::jsonb else v_trades end,
    'alternative', case when v_verdict = 'WAIT_DEPOSIT' then v_trades else '[]'::jsonb end,
    'requires_entry_review', v_review,
    'not_placed', v_below,
    'closest_candidates', v_closest,
    'core_routing', v_route,
    'next_deposit', v_next_dep,
    'notes', v_notes,
    'wording', 'Trades the constitution allows, ordered by the gap they close. Not a recommendation: the decision is yours.');
end;
$$;

-- ----------------------------------------------------------------------------
-- 6. PRIVILEGES
-- ----------------------------------------------------------------------------
revoke execute on function public.fn_weekdays_between(date, date)                 from public, anon;
revoke execute on function public.fn_earnings_status(text, date, integer)         from public, anon;
revoke execute on function public.fn_log_trade_earnings_flag()                    from public, anon, authenticated;
revoke execute on function public.fn_earnings_json(uuid, text)                    from public, anon;
revoke execute on function public.fn_attach_earnings(uuid, jsonb)                 from public, anon;
revoke execute on function public.fn_set_rule_setting(text, numeric, boolean)     from public, anon;
revoke execute on function public.fn_portfolio_review(uuid)                       from public, anon;
revoke execute on function public.fn_cash_plan(uuid)                              from public, anon;
grant  execute on function public.fn_weekdays_between(date, date)                 to authenticated, service_role;
grant  execute on function public.fn_earnings_status(text, date, integer)         to authenticated, service_role;
grant  execute on function public.fn_earnings_json(uuid, text)                    to authenticated, service_role;
grant  execute on function public.fn_attach_earnings(uuid, jsonb)                 to authenticated, service_role;
grant  execute on function public.fn_set_rule_setting(text, numeric, boolean)     to authenticated;
grant  execute on function public.fn_portfolio_review(uuid)                       to authenticated;
grant  execute on function public.fn_cash_plan(uuid)                              to authenticated, service_role;

-- ============================================================================
-- END OF PHASE 4g
-- ============================================================================
