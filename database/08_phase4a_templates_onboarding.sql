-- ============================================================================
-- FORTFOLIO 2.0 - PHASE 4a: TEMPLATES, SETTINGS, IMPORT / EXPORT
-- Target: Supabase (PostgreSQL 15+). Apply AFTER 07.
-- Spec: docs/spec/FORTFOLIO_SPEC.md §2, §5, §6, §7, §13. Approved 2026-11-30.
-- ============================================================================
-- T1  Stored template per user: TACTICAL_MOMENTUM (70/20/10, ROIC > 8%),
--     HYPER_QUALITY (80/0/20, ROIC > 15% + Capital Light), ABSOLUTE_PASSIVE
--     (100/0/0). fn_apply_template writes the three layers atomically.
--     Switching is allowed (approved): holdings are never touched; a holding
--     in a layer that drops to 0% gets OVERWEIGHT_LOCK. Every switch is logged.
--     Layers are written only through the template (users no longer edit
--     allocation_layers directly), so the template and the layers never diverge.
-- T2  fn_quality_template reads the stored template (falls back to the
--     interim allocation-based rule only when no template is stored).
-- S1  user_settings: users update only the liquidity / fee / cap columns.
-- I1  fn_import_portfolio(payload, dry_run): one all-or-nothing import of
--     assets (registry), opening positions and opening cash.
--       * Units = 0 registers the asset only (watchlist).
--       * A held asset whose file units differ from the ledger is NOT
--         adjusted: real trades are BUY / SELL rows. Reported as UNITS_MISMATCH.
--       * Opening cash is a DEPOSIT "Opening balance" (approved) only while the
--         user has no cash history; afterwards a difference is CASH_MISMATCH
--         (record a RECONCILIATION).
--       * Unknown purchase date (approved): import date; the Quality peak then
--         starts from the 52-week close high (spec R3).
--       * dry_run: everything runs inside a sub-transaction that is rolled
--         back after the portfolio review is built - nothing is written.
-- I2  fn_portfolio_review: layers (target vs actual), holdings per layer with
--     their data and status, and findings - for the preview and afterwards.
-- E1  fn_export_portfolio: the same columns as the import template, so an
--     exported file can be edited and imported again.
-- L1  data_transfers: append-only log of committed imports and exports.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. TEMPLATE STATE + LOGS
-- ----------------------------------------------------------------------------
alter table user_settings
  add column if not exists template        text
    check (template in ('TACTICAL_MOMENTUM', 'HYPER_QUALITY', 'ABSOLUTE_PASSIVE')),
  add column if not exists template_set_at timestamptz;

comment on column user_settings.template is
  'Active template (spec §2). Written only by fn_apply_template, which also writes allocation_layers.';

create table if not exists template_changes (
  change_id     uuid        primary key default gen_random_uuid(),
  user_id       uuid        not null references auth.users (id) on delete cascade,
  changed_at    timestamptz not null default now(),
  from_template text,
  to_template   text        not null
);

create table if not exists data_transfers (
  transfer_id  uuid        primary key default gen_random_uuid(),
  user_id      uuid        not null references auth.users (id) on delete cascade,
  occurred_at  timestamptz not null default now(),
  kind         text        not null check (kind in ('IMPORT', 'EXPORT')),
  file_name    text,
  summary      jsonb       not null default '{}'::jsonb
);

create index if not exists idx_template_changes_user on template_changes (user_id, changed_at desc);
create index if not exists idx_data_transfers_user on data_transfers (user_id, occurred_at desc);

create or replace function fn_log_immutable()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  raise exception 'APPEND_ONLY_VIOLATION: % rows are never updated or deleted', tg_table_name;
end;
$$;

drop trigger if exists trg_template_changes_no_mutation on template_changes;
create trigger trg_template_changes_no_mutation
  before update or delete on template_changes
  for each row execute function fn_log_immutable();
drop trigger if exists trg_data_transfers_no_mutation on data_transfers;
create trigger trg_data_transfers_no_mutation
  before update or delete on data_transfers
  for each row execute function fn_log_immutable();

alter table template_changes enable row level security;
alter table data_transfers  enable row level security;
drop policy if exists p_template_changes_select_own on template_changes;
create policy p_template_changes_select_own on template_changes
  for select to authenticated using (user_id = auth.uid());
drop policy if exists p_data_transfers_select_own on data_transfers;
create policy p_data_transfers_select_own on data_transfers
  for select to authenticated using (user_id = auth.uid());

revoke all on template_changes, data_transfers from anon;
revoke insert, update, delete, truncate, references, trigger on template_changes, data_transfers from authenticated;
grant select on template_changes, data_transfers to authenticated;

-- ----------------------------------------------------------------------------
-- 2. WRITE PATHS: layers only via the template; settings column-limited
-- ----------------------------------------------------------------------------
revoke insert, update, delete, truncate on allocation_layers from anon, authenticated;

revoke insert, update, delete, truncate on user_settings from anon, authenticated;
grant update (base_currency, operational_cash_buffer, operational_cash_buffer_currency,
              credit_line_amount, credit_line_currency, single_stock_cap_pct,
              overweight_tolerance_pct, max_fee_erosion_pct, drift_threshold_pct,
              market_data_ttl_minutes)
  on user_settings to authenticated;

-- ----------------------------------------------------------------------------
-- 3. TEMPLATES
-- ----------------------------------------------------------------------------
create or replace function fn_apply_template(p_template text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_old  text;
  v_core numeric;
  v_sat  numeric;
  v_qual numeric;
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in to choose a template';
  end if;

  case p_template
    when 'TACTICAL_MOMENTUM' then v_core := 70;  v_sat := 20; v_qual := 10;
    when 'HYPER_QUALITY'     then v_core := 80;  v_sat := 0;  v_qual := 20;
    when 'ABSOLUTE_PASSIVE'  then v_core := 100; v_sat := 0;  v_qual := 0;
    else raise exception 'INVALID_TEMPLATE: choose TACTICAL_MOMENTUM, HYPER_QUALITY or ABSOLUTE_PASSIVE';
  end case;

  insert into user_settings (user_id) values (v_user) on conflict (user_id) do nothing;
  select template into v_old from user_settings where user_id = v_user for update;

  -- Layers outside the three presets keep their rows (assets may reference them) at 0%.
  update allocation_layers set target_weight_pct = 0
   where user_id = v_user and layer_code not in ('CORE', 'SATELLITE', 'QUALITY');

  insert into allocation_layers as al
    (user_id, layer_code, display_name, target_weight_pct, strategy,
     trailing_stop_pct, audit_drawdown_pct, sort_order)
  values
    (v_user, 'CORE',      'Core',      v_core, 'Buy and Hold',      null, null, 1),
    (v_user, 'SATELLITE', 'Satellite', v_sat,  'Recovery State',    12,   null, 2),
    (v_user, 'QUALITY',   'Quality',   v_qual, 'Value and Moat',    null, 15,   3)
  on conflict (user_id, layer_code) do update set
    display_name       = excluded.display_name,
    target_weight_pct  = excluded.target_weight_pct,
    strategy           = excluded.strategy,
    trailing_stop_pct  = excluded.trailing_stop_pct,
    audit_drawdown_pct = excluded.audit_drawdown_pct,
    sort_order         = excluded.sort_order;

  update user_settings set template = p_template, template_set_at = now() where user_id = v_user;

  if v_old is distinct from p_template then
    insert into template_changes (user_id, from_template, to_template) values (v_user, v_old, p_template);
  end if;

  return jsonb_build_object('template', p_template, 'previous', v_old,
                            'layers', jsonb_build_object('CORE', v_core, 'SATELLITE', v_sat, 'QUALITY', v_qual));
end;
$$;

create or replace function fn_quality_template(p_user uuid)
returns table (template text, roic_floor_pct numeric, capital_light_required boolean)
language sql
stable
set search_path = public
as $$
  with s as (select us.template from user_settings us where us.user_id = p_user),
       d as (select exists (select 1 from allocation_layers al
                            where al.user_id = p_user
                              and al.trailing_stop_pct is not null
                              and al.target_weight_pct > 0) as has_satellite),
       k as (
         select case
                  when s.template = 'TACTICAL_MOMENTUM' then 'TACTICAL'
                  when s.template = 'HYPER_QUALITY'     then 'HYPER_QUALITY'
                  when s.template = 'ABSOLUTE_PASSIVE'  then 'ABSOLUTE_PASSIVE'
                  when d.has_satellite                  then 'TACTICAL'
                  else 'HYPER_QUALITY'
                end as t
         from d left join s on true
       )
  select k.t,
         case k.t when 'TACTICAL' then 8.0 when 'HYPER_QUALITY' then 15.0 end::numeric,
         k.t = 'HYPER_QUALITY'
  from k;
$$;

-- ----------------------------------------------------------------------------
-- 4. PORTFOLIO REVIEW (layers, holdings, findings) - security invoker (RLS)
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

  -- Layers with their holdings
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
            'fundamentals_status', vz.fundamentals_status
          ) order by m.market_value_base desc nulls last) filter (where m.asset_id is not null), '[]'::jsonb)
      ) as obj
    from allocation_layers al
    left join ui_pipeline_metrics m on m.user_id = al.user_id and m.layer_code = al.layer_code
    left join ui_quality_value_zone vz on vz.asset_id = m.asset_id
    where al.user_id = p_user
    group by al.layer_code, al.display_name, al.target_weight_pct, al.sort_order
  ) l;

  -- Findings (rule language; prompts for the user's own decision)
  select coalesce(jsonb_agg(f.obj order by f.ord, f.ticker), '[]'::jsonb) into v_findings
  from (
    -- Layer drift beyond the threshold
    select 1 as ord, null::text as ticker, jsonb_build_object(
      'level', 'WARN', 'code', 'LAYER_DRIFT', 'layer', x->>'layer_code',
      'message', format('Layer %s is %s%% vs target %s%% (drift %s points)',
                        x->>'layer_code', x->>'actual_pct', x->>'target_pct', x->>'drift_pct')) as obj
    from jsonb_array_elements(v_layers) x
    where abs((x->>'drift_pct')::numeric) > v_drift_lim
    union all
    -- Holdings in a layer whose target is 0%
    select 2, m.ticker, jsonb_build_object('level', 'WARN', 'code', 'ZERO_TARGET_LAYER', 'ticker', m.ticker,
      'layer', m.layer_code,
      'message', format('%s is held in layer %s, which has a 0%% target in this template: adding is blocked by rule',
                        m.ticker, m.layer_code))
    from ui_pipeline_metrics m where m.user_id = p_user and m.target_weight_pct = 0
    union all
    -- Every active alert of every holding
    select 3, m.ticker, jsonb_build_object(
      'level', case when a in ('SELL_TRIGGERED', 'FUNDAMENTAL_AUDIT_REQUIRED', 'LEGACY_EXIT',
                               'FUNDAMENTAL_DEGRADATION', 'DATA_STALE') then 'WARN' else 'INFO' end,
      'code', a, 'ticker', m.ticker,
      'message', format('%s: %s', m.ticker, a))
    from ui_pipeline_metrics m, unnest(m.active_alerts) a
    where m.user_id = p_user
    union all
    -- Quality holdings: manual Moat still unrated / provider data unavailable / entry gates
    select 4, vz.ticker, jsonb_build_object('level', 'INFO', 'code', 'MOAT_UNRATED', 'ticker', vz.ticker,
      'message', format('%s: Moat is not rated yet - the Quality entry rule fails until it is', vz.ticker))
    from ui_quality_value_zone vz where vz.user_id = p_user and vz.moat = 'UNRATED' and not vz.is_legacy
    union all
    select 5, vz.ticker, jsonb_build_object('level', 'INFO', 'code', 'DATA_UNAVAILABLE', 'ticker', vz.ticker,
      'message', format('%s: fundamentals are not available from the data provider (US listings only)', vz.ticker))
    from ui_quality_value_zone vz where vz.user_id = p_user and vz.fundamentals_status = 'NOT_COVERED'
    union all
    select 6, vz.ticker, jsonb_build_object('level', 'INFO', 'code', 'QUALITY_GATES', 'ticker', vz.ticker,
      'classification', vz.classification,
      'failed_gates', to_jsonb(array_remove(array[
          case when vz.roic_gate <> 'PASS' then 'ROIC' end,
          case when vz.moat_gate <> 'PASS' then 'MOAT' end,
          case when vz.capital_light_gate not in ('PASS', 'NOT_REQUIRED') then 'CAPITAL_LIGHT' end,
          case when vz.valuation_gate <> 'PASS' then 'VALUATION' end,
          case when vz.statistical_gate <> 'PASS' then 'Z_SCORE' end,
          case when vz.position_cap_gate not in ('PASS', 'NOT_REQUIRED') then 'POSITION_CAP' end], null)),
      'message', format('%s: Quality rules classification %s', vz.ticker, vz.classification))
    from ui_quality_value_zone vz where vz.user_id = p_user and vz.classification in ('INVALIDATED', 'WATCH')
    union all
    -- Cash under the operational buffer
    select 7, null, jsonb_build_object('level', 'WARN', 'code', 'CASH_BELOW_BUFFER',
      'message', format('Cash in %s (%s) is below the operational buffer of %s', v_buffer_ccy,
                        round(fn_cash_balance(p_user, v_buffer_ccy), 2), v_buffer))
    where v_buffer_ccy is not null and fn_cash_balance(p_user, v_buffer_ccy) < v_buffer
    union all
    -- A currency without an exchange rate cannot be valued: never undercount silently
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
    'findings', v_findings);
end;
$$;

-- ----------------------------------------------------------------------------
-- 5. IMPORT (all-or-nothing; dry_run rolls everything back)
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
          v_findings := v_findings || jsonb_build_object('level', 'INFO', 'code', 'DATE_UNKNOWN',
            'ticker', upper(btrim(h.ticker)), 'row', h."row",
            'message', format('%s: no purchase date - recorded with today''s date; the Quality peak starts from the 52-week close high',
                              upper(btrim(h.ticker))));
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
-- 6. EXPORT (same columns as the import template)
-- ----------------------------------------------------------------------------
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
           'purchase_date', coalesce(rp.position_opened_at, u.first_at)::date,
           'moat', pa.moat, 'legacy', pa.is_legacy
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
-- 7. ONBOARDING STATUS - security invoker (RLS)
-- ----------------------------------------------------------------------------
create or replace function fn_onboarding_status()
returns jsonb
language sql
stable
set search_path = public
as $$
  with s as (select * from user_settings where user_id = auth.uid()),
       n as (select
               (select count(*) from fee_schedules f where f.user_id = auth.uid())                as fee_markets,
               (select count(*) from portfolio_assets pa where pa.user_id = auth.uid() and pa.is_active) as assets,
               (select count(*) from ui_pipeline_metrics m where m.user_id = auth.uid())            as holdings,
               exists (select 1 from ops_log o where o.user_id = auth.uid()
                        and o.transaction_type in ('DEPOSIT', 'RECONCILIATION'))                     as cash_recorded,
               exists (select 1 from data_transfers t where t.user_id = auth.uid() and t.kind = 'IMPORT') as imported)
  select jsonb_build_object(
    'template', s.template,
    'steps', jsonb_build_array(
      jsonb_build_object('step', 'TEMPLATE', 'done', s.template is not null),
      jsonb_build_object('step', 'SETTINGS', 'done', true,
                         'detail', jsonb_build_object('base_currency', s.base_currency,
                                                      'operational_cash_buffer', s.operational_cash_buffer,
                                                      'operational_cash_buffer_currency', s.operational_cash_buffer_currency,
                                                      'credit_line_amount', s.credit_line_amount)),
      jsonb_build_object('step', 'FEES', 'done', n.fee_markets > 0, 'markets', n.fee_markets),
      jsonb_build_object('step', 'PORTFOLIO', 'done', n.holdings > 0 or n.cash_recorded,
                         'assets', n.assets, 'holdings', n.holdings, 'imported', n.imported)),
    'complete', s.template is not null and (n.holdings > 0 or n.cash_recorded))
  from s, n;
$$;

-- ----------------------------------------------------------------------------
-- 8. PRIVILEGES
-- ----------------------------------------------------------------------------
revoke execute on function public.fn_log_immutable()                 from public, anon, authenticated;
revoke execute on function public.fn_apply_template(text)            from public, anon;
revoke execute on function public.fn_quality_template(uuid)          from public, anon;
revoke execute on function public.fn_portfolio_review(uuid)          from public, anon;
revoke execute on function public.fn_import_portfolio(jsonb, boolean) from public, anon;
revoke execute on function public.fn_export_portfolio(text)          from public, anon;
revoke execute on function public.fn_onboarding_status()             from public, anon;
grant  execute on function public.fn_apply_template(text)            to authenticated;
grant  execute on function public.fn_quality_template(uuid)          to authenticated, service_role;
grant  execute on function public.fn_portfolio_review(uuid)          to authenticated, service_role;
grant  execute on function public.fn_import_portfolio(jsonb, boolean) to authenticated;
grant  execute on function public.fn_export_portfolio(text)          to authenticated;
grant  execute on function public.fn_onboarding_status()             to authenticated;

-- ============================================================================
-- END OF PHASE 4a
-- ============================================================================
