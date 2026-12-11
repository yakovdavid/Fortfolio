-- ============================================================================
-- FORTFOLIO 2.0 - PHASE 4e-3: DAILY CASH PLAN (CR-011)
-- Target: Supabase (PostgreSQL 15+). Apply AFTER 13.
-- Spec: docs/spec/FORTFOLIO_SPEC.md §14 (CR-011). Approved 2026-12-09 / 2026-12-10.
-- ============================================================================
-- P1  Minimum trade per market, from the user's fee schedule: the smallest
--     amount whose expected fee stays within max_fee_erosion_pct
--     (fixed / (E - rate) and min_fee / E). IBI US $7.50 -> $1,500;
--     TASE 0.08% min 2.35 ILS -> 470 ILS. No schedule -> unknown (flagged).
-- P2  fn_cash_plan(user): one verdict on the last prices -
--       DEPLOY       trades the rules allow, Core and Quality
--       CORE_ONLY    only a Core trade is allowed (routed by fn_core_routing)
--       HOLD_CASH    nothing allowed today (reason + closest candidates)
--       WAIT_DEPOSIT a deposit is expected within deposit_wait_days and none
--                    has arrived this cycle; the trades stay as "alternative"
--     Trades: largest layer gap first; a layer may fill up to its target +
--     overweight tolerance; whole units; never under the minimum trade;
--     single-stock cap headroom respected; only Quality names classified
--     VALUE_ZONE (all R2 / cap / industry / Core Shield gates pass) and not
--     waiting for an entry review (those are listed apart). Price ceiling =
--     the Z = -1 gate price (CR-008). Wording (§12): the trades the rules
--     ALLOW, ordered by the gap they close - never a recommendation.
-- P3  cash_plans: one stored plan per user and day (append-only), written by
--     the daily job after the Quality job (cash_scan_schedule OFF / DAILY /
--     WEEKLY on Mondays).
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. SETTINGS AND PLAN LOG
-- ----------------------------------------------------------------------------
alter table user_settings
  add column if not exists cash_scan_schedule   text    not null default 'DAILY'
    check (cash_scan_schedule in ('OFF', 'DAILY', 'WEEKLY')),
  add column if not exists deposit_day_of_month integer
    check (deposit_day_of_month between 1 and 28),
  add column if not exists deposit_wait_days    integer not null default 3
    check (deposit_wait_days between 0 and 10);

alter table rule_setting_changes drop constraint if exists rule_setting_changes_setting_check;
alter table rule_setting_changes add constraint rule_setting_changes_setting_check
  check (setting in ('INDUSTRY_CAP_PCT', 'BORDERLINE_BAND_PTS', 'INDUSTRY_GROUP',
                     'EXPOSURE', 'CORE_TARGETS', 'PREFERRED_FUND',
                     'DEEP_Z_THRESHOLD', 'DEEP_DRAWDOWN_PCT', 'CASH_PLAN'));

create table if not exists cash_plans (
  plan_id    uuid        primary key default gen_random_uuid(),
  user_id    uuid        not null references auth.users (id) on delete cascade,
  plan_date  date        not null,
  created_at timestamptz not null default now(),
  verdict    text        not null check (verdict in ('DEPLOY', 'CORE_ONLY', 'HOLD_CASH', 'WAIT_DEPOSIT')),
  plan       jsonb       not null,
  unique (user_id, plan_date)
);

drop trigger if exists trg_cash_plans_no_mutation on cash_plans;
create trigger trg_cash_plans_no_mutation
  before update or delete on cash_plans
  for each row execute function fn_log_immutable();

alter table cash_plans enable row level security;
drop policy if exists p_cash_plans_select_own on cash_plans;
create policy p_cash_plans_select_own on cash_plans
  for select to authenticated using (user_id = auth.uid());
revoke all on cash_plans from anon;
revoke insert, update, delete, truncate, references, trigger on cash_plans from authenticated;
grant select on cash_plans to authenticated;

-- ----------------------------------------------------------------------------
-- 2. MINIMUM TRADE (P1)
-- ----------------------------------------------------------------------------
create or replace function fn_min_trade(p_user uuid, p_market text, p_currency char(3))
returns numeric
language sql
stable
set search_path = public
as $$
  select case when coalesce(s.max_fee_erosion_pct, 0.5) <= 0 or fs.rate_pct >= coalesce(s.max_fee_erosion_pct, 0.5) then null
              else round(greatest(fs.fixed_fee / ((coalesce(s.max_fee_erosion_pct, 0.5) - fs.rate_pct) / 100.0),
                                  fs.min_fee / (coalesce(s.max_fee_erosion_pct, 0.5) / 100.0))
                         * fn_fx_rate(fs.fee_currency, p_currency), 2) end
    from fee_schedules fs
    left join user_settings s on s.user_id = fs.user_id
   where fs.user_id = p_user and fs.market = p_market;
$$;

-- ----------------------------------------------------------------------------
-- 3. THE PLAN (P2) - security invoker: RLS applies for a signed-in user
-- ----------------------------------------------------------------------------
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
  v_bp         jsonb := '{}'::jsonb;      -- buying power per currency (local)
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
                 fn_price_is_stale(pa.asset_type, pa.price_updated_at, pa.price_as_of, coalesce(s.market_data_ttl_minutes, 15)) as stale,
                 null::numeric as ceiling, null::numeric as z, coalesce(m.current_weight_pct, 0) as weight
            from portfolio_assets pa
            left join ui_pipeline_metrics m on m.asset_id = pa.asset_id
           where l.layer = 'CORE' and pa.asset_id = (v_route->>'route_asset_id')::uuid
          union all
          -- Quality: Value Zone names that need no entry review, lowest Z first
          select 2, pa.asset_id, pa.ticker, pa.asset_type, pa.currency, pa.exchange,
                 fn_normalize_price(pa.asset_id, pa.current_price),
                 fn_price_is_stale(pa.asset_type, pa.price_updated_at, pa.price_as_of, coalesce(s.market_data_ttl_minutes, 15)),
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

  return jsonb_build_object(
    'plan_date', v_today,
    'verdict', v_verdict,
    'reason', v_reason,
    'base_currency', v_base,
    'buying_power', v_bp,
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
-- 4. SETTINGS AND THE DAILY JOB (P3)
-- ----------------------------------------------------------------------------
create or replace function fn_set_cash_settings(p_schedule text default null, p_deposit_day integer default null,
                                                p_wait_days integer default null, p_clear_deposit_day boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_old  user_settings%rowtype;
  v_new  user_settings%rowtype;
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in to change the cash plan settings';
  end if;
  if p_schedule is not null and upper(p_schedule) not in ('OFF', 'DAILY', 'WEEKLY') then
    raise exception 'INVALID_SCHEDULE: use OFF, DAILY or WEEKLY';
  end if;
  if p_deposit_day is not null and (p_deposit_day < 1 or p_deposit_day > 28) then
    raise exception 'OUT_OF_RANGE: the deposit day must be between 1 and 28';
  end if;
  if p_wait_days is not null and (p_wait_days < 0 or p_wait_days > 10) then
    raise exception 'OUT_OF_RANGE: the deposit wait must be between 0 and 10 days';
  end if;
  select * into v_old from user_settings where user_id = v_user;
  update user_settings set
    cash_scan_schedule   = coalesce(upper(p_schedule), cash_scan_schedule),
    deposit_day_of_month = case when p_clear_deposit_day then null else coalesce(p_deposit_day, deposit_day_of_month) end,
    deposit_wait_days    = coalesce(p_wait_days, deposit_wait_days),
    updated_at = now()
   where user_id = v_user
  returning * into v_new;
  insert into rule_setting_changes (user_id, setting, old_value, new_value, confirmed, detail)
  values (v_user, 'CASH_PLAN',
          jsonb_build_object('schedule', v_old.cash_scan_schedule, 'deposit_day', v_old.deposit_day_of_month,
                             'wait_days', v_old.deposit_wait_days)::text,
          jsonb_build_object('schedule', v_new.cash_scan_schedule, 'deposit_day', v_new.deposit_day_of_month,
                             'wait_days', v_new.deposit_wait_days)::text, true, '{}'::jsonb);
  return jsonb_build_object('schedule', v_new.cash_scan_schedule, 'deposit_day', v_new.deposit_day_of_month,
                            'wait_days', v_new.deposit_wait_days);
end;
$$;

-- Service role only: store today's plan for every user whose schedule is due.
create or replace function fn_cash_plans_daily()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_today date := (now() at time zone 'Asia/Jerusalem')::date;
  u       record;
  v_plan  jsonb;
  v_done  jsonb := '[]'::jsonb;
begin
  for u in
    select s.user_id from user_settings s
     where s.cash_scan_schedule = 'DAILY'
        or (s.cash_scan_schedule = 'WEEKLY' and extract(isodow from v_today) = 1)
  loop
    if exists (select 1 from ui_pipeline_metrics m where m.user_id = u.user_id)
       and not exists (select 1 from cash_plans p where p.user_id = u.user_id and p.plan_date = v_today) then
      v_plan := fn_cash_plan(u.user_id);
      insert into cash_plans (user_id, plan_date, verdict, plan)
      values (u.user_id, v_today, v_plan->>'verdict', v_plan)
      on conflict (user_id, plan_date) do nothing;
      v_done := v_done || jsonb_build_object('user_id', u.user_id, 'verdict', v_plan->>'verdict');
    end if;
  end loop;
  return jsonb_build_object('plan_date', v_today, 'stored', v_done);
end;
$$;

-- ----------------------------------------------------------------------------
-- 5. PRIVILEGES
-- ----------------------------------------------------------------------------
revoke execute on function public.fn_min_trade(uuid, text, char)                        from public, anon;
revoke execute on function public.fn_cash_plan(uuid)                                    from public, anon;
revoke execute on function public.fn_set_cash_settings(text, integer, integer, boolean) from public, anon;
revoke execute on function public.fn_cash_plans_daily()                                 from public, anon, authenticated;
grant  execute on function public.fn_min_trade(uuid, text, char)                        to authenticated, service_role;
grant  execute on function public.fn_cash_plan(uuid)                                    to authenticated, service_role;
grant  execute on function public.fn_set_cash_settings(text, integer, integer, boolean) to authenticated;
grant  execute on function public.fn_cash_plans_daily()                                 to service_role;

-- ============================================================================
-- END OF PHASE 4e-3
-- ============================================================================
