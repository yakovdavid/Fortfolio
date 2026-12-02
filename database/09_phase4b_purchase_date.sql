-- ============================================================================
-- FORTFOLIO 2.0 - PHASE 4b FIX: PURCHASE DATE (unknown now, set later)
-- Target: Supabase (PostgreSQL 15+). Apply AFTER 08.
-- ============================================================================
-- D1  An imported holding without a purchase date is flagged
--     (risk_profiles.purchase_date_unknown). Only then does the Quality peak
--     start from the 52-week close high (spec R3). A known recent date with
--     no completed close yet starts from the entry price - fixes a false
--     AUDIT for stocks bought below their 52-week high (the P12 case).
-- D3  Export leaves the date empty while it is unknown.
-- D2  fn_set_purchase_date: the user sets the first purchase date later
--     (e.g. after checking broker statements). The ledger row is never edited
--     (append-only); the date lives in the position profile, the Quality peak
--     is recalculated from that date, and every change is logged.
-- ============================================================================

alter table risk_profiles
  add column if not exists purchase_date_unknown boolean not null default false;

comment on column risk_profiles.purchase_date_unknown is
  'D1: imported without a purchase date. Quality peak falls back to the 52-week close high until fn_set_purchase_date.';

create table if not exists position_date_changes (
  change_id   uuid        primary key default gen_random_uuid(),
  user_id     uuid        not null references auth.users (id) on delete cascade,
  asset_id    uuid        not null references portfolio_assets (asset_id) on delete cascade,
  changed_at  timestamptz not null default now(),
  old_date    date,
  new_date    date        not null,
  old_peak    numeric(18, 6),
  new_peak    numeric(18, 6)
);

create index if not exists idx_position_date_changes_asset on position_date_changes (asset_id, changed_at desc);

drop trigger if exists trg_position_date_changes_no_mutation on position_date_changes;
create trigger trg_position_date_changes_no_mutation
  before update or delete on position_date_changes
  for each row execute function fn_log_immutable();

alter table position_date_changes enable row level security;
drop policy if exists p_position_date_changes_select_own on position_date_changes;
create policy p_position_date_changes_select_own on position_date_changes
  for select to authenticated using (user_id = auth.uid());

revoke all on position_date_changes from anon;
revoke insert, update, delete, truncate, references, trigger on position_date_changes from authenticated;
grant select on position_date_changes to authenticated;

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
    -- Unknown purchase date (spec R3): the peak starts from the 52-week close high.
    -- A known recent date with no completed close yet starts from the entry price.
    if v_rp.purchase_date_unknown then
      select greatest(v_peak, fn_normalize_price(p_asset, s.high_close_252)) into v_peak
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
    quality_last_session     = null,
    purchase_date_unknown    = false;

  return null;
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
          update risk_profiles set purchase_date_unknown = true where asset_id = v_asset;
          v_findings := v_findings || jsonb_build_object('level', 'INFO', 'code', 'DATE_UNKNOWN',
            'ticker', upper(btrim(h.ticker)), 'row', h."row",
            'message', format('%s: no purchase date - recorded with today''s date; the Quality peak starts from the 52-week close high until you set the date',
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

create or replace function fn_set_purchase_date(p_asset uuid, p_date date)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user  uuid := auth.uid();
  v_pa    portfolio_assets%rowtype;
  v_rp    risk_profiles%rowtype;
  v_old   date;
  v_run   jsonb;
  v_new   numeric;
begin
  if v_user is null then
    raise exception 'NOT_AUTHENTICATED: sign in to change a purchase date';
  end if;
  if p_date is null or p_date > current_date then
    raise exception 'INVALID_DATE: the purchase date must be today or earlier';
  end if;
  select * into v_pa from portfolio_assets where asset_id = p_asset and user_id = v_user;
  if not found then
    raise exception 'ASSET_NOT_FOUND: no such asset in your portfolio';
  end if;
  if fn_units_held(v_user, p_asset) <= 0 then
    raise exception 'NOT_HELD: set a purchase date only for an asset you hold';
  end if;

  select * into v_rp from risk_profiles where asset_id = p_asset for update;
  if not found then
    insert into risk_profiles (asset_id) values (p_asset) returning * into v_rp;
  end if;
  v_old := v_rp.position_opened_at::date;

  -- A DRAWDOWN audit raised from the unknown-date fallback peak was based on a
  -- placeholder: clear it and re-evaluate against the real peak (it re-latches
  -- if the drawdown is real). Any other audit stays latched until marked.
  update risk_profiles set
    position_opened_at       = (p_date + time '12:00') at time zone 'UTC',
    purchase_date_unknown    = false,
    audit_latched            = case when v_rp.purchase_date_unknown and v_rp.audit_reason = 'DRAWDOWN'
                                    then false else audit_latched end,
    audit_reason             = case when v_rp.purchase_date_unknown and v_rp.audit_reason = 'DRAWDOWN'
                                    then null else audit_reason end,
    audit_triggered_session  = case when v_rp.purchase_date_unknown and v_rp.audit_reason = 'DRAWDOWN'
                                    then null else audit_triggered_session end,
    quality_peak_since_entry = null,   -- recalculated from the new date below
    quality_last_session     = null
  where asset_id = p_asset;

  v_run := fn_quality_daily(p_asset);  -- no-op outside a Quality layer
  select quality_peak_since_entry into v_new from risk_profiles where asset_id = p_asset;

  insert into position_date_changes (user_id, asset_id, old_date, new_date, old_peak, new_peak)
  values (v_user, p_asset, v_old, p_date, v_rp.quality_peak_since_entry, v_new);

  return jsonb_build_object('asset_id', p_asset, 'ticker', v_pa.ticker, 'old_date', v_old, 'new_date', p_date,
                            'old_peak', v_rp.quality_peak_since_entry, 'new_peak', v_new, 'quality_job', v_run);
end;
$$;

revoke execute on function public.fn_export_portfolio(text)          from public, anon;
grant  execute on function public.fn_export_portfolio(text)          to authenticated;
revoke execute on function public.fn_set_purchase_date(uuid, date) from public, anon;
grant  execute on function public.fn_set_purchase_date(uuid, date) to authenticated;
revoke execute on function public.fn_quality_daily(uuid)            from public, anon, authenticated;
revoke execute on function public.fn_open_position_cycle()          from public, anon, authenticated;
revoke execute on function public.fn_import_portfolio(jsonb, boolean) from public, anon;
grant  execute on function public.fn_quality_daily(uuid)            to service_role;
grant  execute on function public.fn_import_portfolio(jsonb, boolean) to authenticated;

-- ============================================================================
-- END OF PHASE 4b FIX
-- ============================================================================
