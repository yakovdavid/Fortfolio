-- ============================================================================
-- FORTFOLIO 2.0 - PHASE 4f: LEDGER ENTRY + CLOSING-PRICE FRESHNESS FOR THE CASH PLAN
-- Target: Supabase (PostgreSQL 15+). Apply AFTER 15.
-- Approved 2026-12-11 (gaps found on Jake's first cash plans).
-- ============================================================================
-- L1  fn_record_entry: one entry point to record what happened at the broker
--     (DEPOSIT, WITHDRAWAL, EXCHANGE, BUY, SELL, DIVIDEND, RECONCILIATION).
--     Security invoker: the insert goes through RLS (own rows only) and the
--     existing ledger trigger, so every golden rule and soft rule applies
--     unchanged (zero margin, no ghost sells, cap, industry, Core Shield,
--     entry review, fee erosion -> override_reason). Append-only as before.
--     EXCHANGE takes the amount RECEIVED (as the broker shows it); the rate is
--     derived (received / paid), following the ledger convention.
-- F1  fn_plan_price_ok (cash plan only): a price is usable if it is fresh by
--     GR3 (15 minutes; daily NAV for mutual funds) OR its market is closed now
--     and the price was fetched after that market's last close (it IS the
--     closing price). Sessions: US 09:30-16:00 New York, TASE 09:59-17:25
--     Israel, Monday-Friday; exchange holidays are not modelled (a holiday
--     simply keeps the previous close). Defense rules keep GR3 unchanged.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. MARKET SESSIONS (F1)
-- ----------------------------------------------------------------------------
create or replace function fn_market_tz(p_market text)
returns text
language sql
immutable
set search_path = public
as $$
  select case p_market when 'TASE' then 'Asia/Jerusalem' else 'America/New_York' end;
$$;

-- Last session close (as a timestamp) at or before p_at.
create or replace function fn_last_close_at(p_market text, p_at timestamptz default now())
returns timestamptz
language sql
stable
set search_path = public
as $$
  select ((d + case p_market when 'TASE' then time '17:25' else time '16:00' end)
            at time zone fn_market_tz(p_market))
    from (select ((p_at at time zone fn_market_tz(p_market))::date - g) as d
            from generate_series(0, 7) g) x
   where extract(isodow from d) between 1 and 5
     and ((d + case p_market when 'TASE' then time '17:25' else time '16:00' end)
            at time zone fn_market_tz(p_market)) <= p_at
   order by d desc
   limit 1;
$$;

create or replace function fn_market_open(p_market text, p_at timestamptz default now())
returns boolean
language sql
stable
set search_path = public
as $$
  select extract(isodow from (p_at at time zone fn_market_tz(p_market))) between 1 and 5
     and (p_at at time zone fn_market_tz(p_market))::time
         between case p_market when 'TASE' then time '09:59' else time '09:30' end
             and case p_market when 'TASE' then time '17:25' else time '16:00' end;
$$;

create or replace function fn_plan_price_ok(p_asset_type text, p_exchange exchange_code, p_updated timestamptz,
                                            p_as_of date, p_ttl_minutes integer)
returns boolean
language sql
stable
set search_path = public
as $$
  select p_updated is not null
     and (not fn_price_is_stale(p_asset_type, p_updated, p_as_of, p_ttl_minutes)
          or (not fn_market_open(fn_market_for_exchange(p_exchange))
              and p_updated >= fn_last_close_at(fn_market_for_exchange(p_exchange))));
$$;

-- ----------------------------------------------------------------------------
-- 2. LEDGER ENTRY (L1) - security invoker: RLS + the ledger trigger apply
-- ----------------------------------------------------------------------------
create or replace function fn_record_entry(
  p_type          text,
  p_amount        numeric default null,   -- cash amount (DEPOSIT, WITHDRAWAL, EXCHANGE paid, DIVIDEND, RECONCILIATION)
  p_currency      text    default null,
  p_ticker        text    default null,   -- BUY, SELL, DIVIDEND
  p_units         numeric default null,
  p_price         numeric default null,   -- per unit, in the asset's trading currency (TASE: shekels)
  p_fee           numeric default 0,
  p_date          date    default null,   -- trade / value date; empty = now
  p_memo          text    default null,
  p_override      text    default null,   -- documented reason for a soft-rule BUY
  p_to_currency   text    default null,   -- EXCHANGE target
  p_received      numeric default null,   -- EXCHANGE amount received in the target currency
  p_direction     text    default null,   -- RECONCILIATION: IN / OUT
  p_category      text    default null    -- RECONCILIATION category
)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_user   uuid := auth.uid();
  v_type   text := upper(nullif(btrim(p_type), ''));
  v_ccy    text := upper(nullif(btrim(p_currency), ''));
  v_pa     portfolio_assets%rowtype;
  v_at     timestamptz;
  v_total  numeric;
  v_id     uuid;
  v_today  date := (now() at time zone 'Asia/Jerusalem')::date;
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in to record an entry';
  end if;
  if v_type is null or v_type not in ('DEPOSIT', 'WITHDRAWAL', 'EXCHANGE', 'BUY', 'SELL', 'DIVIDEND', 'RECONCILIATION') then
    raise exception 'INVALID_TYPE: use DEPOSIT, WITHDRAWAL, EXCHANGE, BUY, SELL, DIVIDEND or RECONCILIATION';
  end if;
  if p_date is not null and p_date > v_today then
    raise exception 'INVALID_DATE: the date cannot be in the future';
  end if;
  v_at := case when p_date is null or p_date = v_today then now()
               else (p_date + time '12:00') at time zone 'Asia/Jerusalem' end;
  if coalesce(p_fee, 0) < 0 then
    raise exception 'INVALID_FEE: the fee cannot be negative';
  end if;

  if v_type in ('BUY', 'SELL', 'DIVIDEND') then
    select * into v_pa from portfolio_assets
     where user_id = v_user and ticker = upper(btrim(p_ticker)) and is_active
     order by exchange limit 1;
    if not found then
      raise exception 'ASSET_NOT_FOUND: % is not in your portfolio - add it through the import file first', upper(btrim(p_ticker));
    end if;
    v_ccy := v_pa.currency;
  end if;

  if v_type in ('BUY', 'SELL') then
    if p_units is null or p_units <= 0 then
      raise exception 'INVALID_UNITS: units must be greater than 0';
    end if;
    if p_units <> trunc(p_units) and v_pa.asset_type in ('STOCK', 'ETF') then
      raise exception 'INVALID_UNITS: stocks and ETFs are whole shares only';
    end if;
    if p_price is null or p_price <= 0 then
      raise exception 'INVALID_PRICE: the price per unit must be greater than 0';
    end if;
    v_total := round(p_units * p_price, 2);
    -- Ledger convention (as the import): price and total in the trading currency (TASE: shekels).
    insert into ops_log (user_id, executed_at, transaction_type, asset_symbol, asset_id, quantity, price_per_unit,
                         total_amount, currency, fee, memo, override_reason)
    values (v_user, v_at, v_type::transaction_type, v_pa.ticker, v_pa.asset_id, p_units,
            p_price,
            v_total, v_ccy, coalesce(p_fee, 0), nullif(btrim(p_memo), ''), nullif(btrim(p_override), ''))
    returning entry_id into v_id;
  else
    if p_amount is null or p_amount <= 0 then
      raise exception 'INVALID_AMOUNT: the amount must be greater than 0';
    end if;
    if v_ccy is null or v_ccy !~ '^[A-Z]{3}$' then
      raise exception 'INVALID_CURRENCY: use a 3-letter currency code (USD, ILS)';
    end if;
    if v_type = 'EXCHANGE' then
      if upper(coalesce(p_to_currency, '')) !~ '^[A-Z]{3}$' or upper(p_to_currency) = v_ccy then
        raise exception 'INVALID_EXCHANGE: give the target currency (different from the source)';
      end if;
      if p_received is null or p_received <= 0 then
        raise exception 'INVALID_EXCHANGE: give the amount received in % as the broker shows it', upper(p_to_currency);
      end if;
      insert into ops_log (user_id, executed_at, transaction_type, asset_symbol, total_amount, currency, fx_rate, fee, memo)
      values (v_user, v_at, 'EXCHANGE', upper(p_to_currency), p_amount, v_ccy, round(p_received / p_amount, 6),
              coalesce(p_fee, 0), nullif(btrim(p_memo), ''))
      returning entry_id into v_id;
    elsif v_type = 'RECONCILIATION' then
      if upper(coalesce(p_direction, '')) not in ('IN', 'OUT') then
        raise exception 'INVALID_RECONCILIATION: direction must be IN or OUT';
      end if;
      if p_category is not null and upper(p_category) not in ('INTEREST', 'FEES', 'DIVIDEND_TAX', 'FX', 'UNEXPLAINED') then
        raise exception 'INVALID_RECONCILIATION: category must be INTEREST, FEES, DIVIDEND_TAX, FX or UNEXPLAINED';
      end if;
      insert into ops_log (user_id, executed_at, transaction_type, asset_symbol, total_amount, currency, memo,
                           reconciliation_direction, reconciliation_category)
      values (v_user, v_at, 'RECONCILIATION', v_ccy, p_amount, v_ccy, nullif(btrim(p_memo), ''),
              upper(p_direction), coalesce(upper(p_category), 'UNEXPLAINED'))
      returning entry_id into v_id;
    else
      insert into ops_log (user_id, executed_at, transaction_type, asset_symbol, asset_id, total_amount, currency, fee, memo)
      values (v_user, v_at, v_type::transaction_type,
              case when v_type = 'DIVIDEND' then v_pa.ticker else v_ccy end,
              case when v_type = 'DIVIDEND' then v_pa.asset_id end,
              p_amount, v_ccy, coalesce(p_fee, 0), nullif(btrim(p_memo), ''))
      returning entry_id into v_id;
    end if;
  end if;

  return jsonb_build_object(
    'entry_id', v_id, 'type', v_type, 'ticker', v_pa.ticker, 'units', p_units, 'amount', coalesce(v_total, p_amount),
    'currency', v_ccy, 'executed_at', v_at,
    'cash', (select jsonb_object_agg(x.c, round(fn_cash_balance(v_user, x.c), 2))
               from (select distinct o.currency as c from ops_log o where o.user_id = v_user
                     union select distinct o.asset_symbol from ops_log o
                      where o.user_id = v_user and o.transaction_type = 'EXCHANGE') x));
end;
$$;

-- ----------------------------------------------------------------------------
-- 3. CASH PLAN: closing prices count while the market is closed (F1)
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
-- 4. PRIVILEGES
-- ----------------------------------------------------------------------------
revoke execute on function public.fn_market_tz(text)                                              from public, anon;
revoke execute on function public.fn_last_close_at(text, timestamptz)                             from public, anon;
revoke execute on function public.fn_market_open(text, timestamptz)                               from public, anon;
revoke execute on function public.fn_plan_price_ok(text, exchange_code, timestamptz, date, integer) from public, anon;
revoke execute on function public.fn_record_entry(text, numeric, text, text, numeric, numeric, numeric, date, text, text, text, numeric, text, text) from public, anon;
revoke execute on function public.fn_cash_plan(uuid)                                              from public, anon;
grant  execute on function public.fn_market_tz(text)                                              to authenticated, service_role;
grant  execute on function public.fn_last_close_at(text, timestamptz)                             to authenticated, service_role;
grant  execute on function public.fn_market_open(text, timestamptz)                               to authenticated, service_role;
grant  execute on function public.fn_plan_price_ok(text, exchange_code, timestamptz, date, integer) to authenticated, service_role;
grant  execute on function public.fn_record_entry(text, numeric, text, text, numeric, numeric, numeric, date, text, text, text, numeric, text, text) to authenticated;
grant  execute on function public.fn_cash_plan(uuid)                                              to authenticated, service_role;

-- ============================================================================
-- END OF PHASE 4f
-- ============================================================================
