-- Phase 4a acceptance tests. Run on a scratch PostgreSQL 15+ after:
--   tests/00_supabase_stub.sql, 01 ... 08.   TEST ONLY - never on Supabase.
\set ON_ERROR_STOP 1
\set QUIET 1
create or replace function pg_temp.assert(cond boolean, label text) returns void language plpgsql as $$
begin
  if cond is not true then raise exception 'FAIL: %', label; end if;
  raise notice 'PASS: %', label;
end $$;
create or replace function pg_temp.act_as(u uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', u::text, false);
  execute 'set role authenticated';
end $$;
create or replace function pg_temp.expect_error(stmt text, prefix text, label text) returns void language plpgsql as $$
begin
  execute stmt;
  raise exception 'FAIL: % (statement succeeded)', label;
exception
  when raise_exception or check_violation or insufficient_privilege then
    if sqlerrm like prefix || '%' then raise notice 'PASS: %', label;
    else raise exception 'FAIL: % (got: %)', label, sqlerrm; end if;
end $$;

insert into fx_rates values ('USD', 'ILS', 3.7, now());
insert into auth.users values ('aaaaaaaa-0000-0000-0000-00000000000a'), ('bbbbbbbb-0000-0000-0000-00000000000b');

-- Import payload as the backend builds it from the template file.
create temp table t_payload as select $json${
  "file_name": "portfolio.xlsx",
  "holdings": [
    {"row": 2, "ticker": "VOO", "exchange": "ARCA", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD",
     "units": 10, "avg_cost": 400, "purchase_date": "2025-01-02", "raw_price": 500, "raw_high_52w": 520},
    {"row": 3, "ticker": "MA", "exchange": "NYSE", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD",
     "units": 5, "avg_cost": 495.55, "moat": "WIDE", "raw_price": 600, "raw_high_52w": 650},
    {"row": 4, "ticker": "DE", "exchange": "NYSE", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD",
     "units": 2, "avg_cost": 560.61, "purchase_date": "2024-03-01", "moat": "NARROW", "is_legacy": true, "raw_price": 500},
    {"row": 5, "ticker": "5127527", "exchange": "TASE", "layer_code": "CORE", "asset_type": "MUTUAL_FUND", "currency": "ILS",
     "units": 1000.5, "avg_cost": 2.5275, "purchase_date": "2025-06-01", "raw_price": 252.75},
    {"row": 6, "ticker": "ADBE", "exchange": "NASDAQ", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD",
     "units": 0, "moat": "NARROW"}
  ],
  "cash": [{"row": 2, "currency": "USD", "amount": 5000}, {"row": 3, "currency": "ILS", "amount": 3000}]
}$json$::jsonb as p;
grant select on t_payload to authenticated;

-- ============ Templates ============
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.expect_error($$select fn_import_portfolio((select p from t_payload), true)$$, 'TEMPLATE_REQUIRED',
  'import needs a template first');
select pg_temp.expect_error($$select fn_apply_template('YOLO')$$, 'INVALID_TEMPLATE', 'only the three templates exist');
select fn_apply_template('HYPER_QUALITY');
select pg_temp.assert((select array_agg(layer_code || '=' || target_weight_pct::int order by sort_order)
                         = array['CORE=80', 'SATELLITE=0', 'QUALITY=20']
                       from allocation_layers),
  'HYPER_QUALITY writes 80 / 0 / 20');
select pg_temp.assert((select trailing_stop_pct = 12 from allocation_layers where layer_code = 'SATELLITE')
                  and (select audit_drawdown_pct = 15 from allocation_layers where layer_code = 'QUALITY'),
  'layer defense DNA: Satellite 12% stop, Quality 15% audit');
select pg_temp.assert((select template = 'HYPER_QUALITY' from user_settings) and (select count(*) = 1 from template_changes),
  'template stored and the change logged');
select pg_temp.assert((select template = 'HYPER_QUALITY' and roic_floor_pct = 15 and capital_light_required
                       from fn_quality_template(auth.uid())),
  'Quality rules read the stored template');

-- Write paths
select pg_temp.expect_error($$insert into allocation_layers (user_id, layer_code, display_name, target_weight_pct)
  values (auth.uid(), 'X', 'X', 0)$$, 'permission denied', 'layers are written only through the template');
select pg_temp.expect_error($$update allocation_layers set target_weight_pct = 50$$, 'permission denied',
  'users cannot edit layer weights directly');
select pg_temp.expect_error($$update user_settings set template = 'ABSOLUTE_PASSIVE'$$, 'permission denied',
  'template column is not directly writable');
update user_settings set operational_cash_buffer = 2000, credit_line_amount = 30000;
select pg_temp.assert((select operational_cash_buffer = 2000 and credit_line_amount = 30000 from user_settings),
  'liquidity settings are user-editable');
update user_settings set operational_cash_buffer = 1500;

-- ============ Import validation ============
select pg_temp.assert((select (r->>'ok')::boolean = false and jsonb_array_length(r->'errors') = 9
  from (select fn_import_portfolio($json${
    "holdings": [
      {"row": 2, "ticker": "AAA", "exchange": "NYSEX", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 1, "avg_cost": 1},
      {"row": 3, "ticker": "BBB", "exchange": "NYSE", "layer_code": "GROWTH", "asset_type": "STOCK", "currency": "USD", "units": 1, "avg_cost": 1},
      {"row": 4, "ticker": "CCC", "exchange": "NYSE", "layer_code": "CORE", "asset_type": "STOCK", "currency": "USD", "units": 1.5, "avg_cost": 1},
      {"row": 5, "ticker": "DDD", "exchange": "NYSE", "layer_code": "CORE", "asset_type": "STOCK", "currency": "USD", "units": 3},
      {"row": 6, "ticker": "EEE", "exchange": "TASE", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 1, "avg_cost": 1},
      {"row": 7, "ticker": "FFF", "exchange": "NYSE", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 1, "avg_cost": 1, "purchase_date": "2999-01-01"},
      {"row": 8, "ticker": "GGG", "exchange": "NYSE", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 1, "avg_cost": 1, "moat": "HUGE"},
      {"row": 9, "ticker": "GGG", "exchange": "NYSE", "layer_code": "CORE", "asset_type": "ETF", "currency": "USD", "units": 1, "avg_cost": 1}
    ],
    "cash": [{"row": 2, "currency": "USD", "amount": -5}]
  }$json$::jsonb, false) r) q),
  'validation: bad exchange, layer, fractional stock, missing cost, TASE in USD, future date, moat, duplicate, negative cash');
select pg_temp.assert((select count(*) = 0 from portfolio_assets) and (select count(*) = 0 from ops_log),
  'a file with errors writes nothing');

-- ============ Dry run (preview) ============
create temp table t_preview as select fn_import_portfolio((select p from t_payload), true) as r;
select pg_temp.assert((select (r->>'ok')::boolean and (r->>'dry_run')::boolean
                              and r->'counts' = '{"assets_created": 5, "assets_updated": 0, "opening_positions": 4, "opening_cash_rows": 2}'::jsonb
                       from t_preview),
  'preview: 5 assets, 4 opening positions, 2 opening cash rows');
select pg_temp.assert((select count(*) = 0 from portfolio_assets) and (select count(*) = 0 from ops_log)
                  and (select count(*) = 0 from data_transfers),
  'preview writes nothing (rolled back)');
select pg_temp.assert((select r->'review'->>'template' = 'HYPER_QUALITY' and jsonb_array_length(r->'review'->'layers') = 3 from t_preview),
  'review: template and three layers');
-- VOO 10x500x3.7 = 18,500; 5127527 1000.5 x 2.5275 = 2,528.76; MA 11,100; DE 3,700; cash 5000x3.7 + 3000 = 21,500
select pg_temp.assert((select (r->'review'->'totals'->>'portfolio_value_base')::numeric = 57328.76 from t_preview),
  'review totals: invested + cash in base currency (57,328.76 ILS)');
select pg_temp.assert((select (x->>'value_base')::numeric = 21028.76 and jsonb_array_length(x->'holdings') = 2
                       from t_preview, jsonb_array_elements(r->'review'->'layers') x where x->>'layer_code' = 'CORE'),
  'review CORE: VOO + TASE fund (Agorot normalized once: 252.75 -> 2.5275)');
select pg_temp.assert((select jsonb_array_length(x->'holdings') = 2 and (x->>'target_pct')::numeric = 20
                       from t_preview, jsonb_array_elements(r->'review'->'layers') x where x->>'layer_code' = 'QUALITY'),
  'review QUALITY: MA and DE held (ADBE is watchlist only)');
select pg_temp.assert((select exists (select 1 from jsonb_array_elements(r->'import_findings') f
                                       where f->>'code' = 'DATE_UNKNOWN' and f->>'ticker' = 'MA') from t_preview),
  'finding: MA has no purchase date');
select pg_temp.assert((select exists (select 1 from jsonb_array_elements(r->'review'->'findings') f
                                       where f->>'code' = 'LAYER_DRIFT' and f->>'layer' = 'CORE') from t_preview),
  'finding: CORE drift beyond 2.5 points (36.7% vs 80%)');
select pg_temp.assert((select exists (select 1 from jsonb_array_elements(r->'review'->'findings') f
                                       where f->>'code' = 'CAP_LOCK' and f->>'ticker' = 'MA') from t_preview),
  'finding: MA above the 5% single-stock cap (CAP_LOCK)');
select pg_temp.assert((select exists (select 1 from jsonb_array_elements(r->'review'->'findings') f
                                       where f->>'code' = 'LEGACY_NO_ADD' and f->>'ticker' = 'DE') from t_preview),
  'finding: DE is Legacy (no adds)');

-- Missing FX is reported, never silently undercounted
reset role;
delete from fx_rates;
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert((select exists (select 1 from jsonb_array_elements(r->'review'->'findings') f
                                       where f->>'code' = 'FX_MISSING' and f->>'currency' = 'USD')
                       from (select fn_import_portfolio((select p from t_payload), true) r) q),
  'finding: no USD/ILS rate -> FX_MISSING (USD values not counted)');
reset role;
insert into fx_rates values ('USD', 'ILS', 3.7, now());
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select pg_temp.assert((select not exists (select 1 from jsonb_array_elements(r->'review'->'findings') f
                                           where f->>'code' = 'FX_MISSING') from t_preview),
  'no FX_MISSING when the rate exists');

-- ============ Commit ============
create temp table t_commit as select fn_import_portfolio((select p from t_payload), false) as r;
select pg_temp.assert((select (r->>'ok')::boolean and not (r->>'dry_run')::boolean from t_commit), 'commit succeeds');
select pg_temp.assert((select count(*) = 5 from portfolio_assets)
                  and (select count(*) = 4 from ops_log where transaction_type = 'OPENING_POSITION')
                  and (select count(*) = 2 from ops_log where transaction_type = 'DEPOSIT' and memo like 'Opening balance%'),
  'commit writes 5 assets, 4 OPENING_POSITION rows and 2 opening DEPOSITs');
select pg_temp.assert((select is_legacy and moat = 'NARROW' from portfolio_assets where ticker = 'DE')
                  and (select moat = 'UNRATED' from portfolio_assets where ticker = 'VOO'),
  'Moat / Legacy from the file; missing Moat defaults to UNRATED');
select pg_temp.assert((select executed_at::date = '2024-03-01' and price_per_unit = 560.61 and total_amount = 1121.22
                       from ops_log where asset_symbol = 'DE'),
  'opening position keeps the original date and the broker average cost');
select pg_temp.assert((select fn_units_held(auth.uid(), asset_id) = 0 from portfolio_assets where ticker = 'ADBE'),
  'units 0 registers a watchlist asset without a position');
select pg_temp.assert((select count(*) = 1 from data_transfers where kind = 'IMPORT' and file_name = 'portfolio.xlsx'),
  'committed import is logged');
select pg_temp.expect_error($$update data_transfers set file_name = 'x'$$, 'permission denied',
  'users cannot edit the transfer log');

-- ============ Re-import: registry updates, no silent ledger changes ============
create temp table t_reimport as select fn_import_portfolio($json${
  "file_name": "edited.xlsx",
  "holdings": [
    {"row": 2, "ticker": "MA", "exchange": "NYSE", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 6, "avg_cost": 495.55},
    {"row": 3, "ticker": "DE", "exchange": "NYSE", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 2, "avg_cost": 560.61, "moat": "NONE", "is_legacy": true}
  ],
  "cash": [{"row": 2, "currency": "USD", "amount": 4000}]
}$json$::jsonb, false) as r;
select pg_temp.assert((select exists (select 1 from jsonb_array_elements(r->'import_findings') f
                                       where f->>'code' = 'UNITS_MISMATCH' and f->>'ticker' = 'MA'
                                         and (f->>'ledger_units')::numeric = 5) from t_reimport)
                  and (select exists (select 1 from jsonb_array_elements(r->'import_findings') f
                                       where f->>'code' = 'CASH_MISMATCH' and f->>'currency' = 'USD') from t_reimport),
  're-import reports UNITS_MISMATCH and CASH_MISMATCH');
select pg_temp.assert((select count(*) = 6 from ops_log) and (select fn_units_held(auth.uid(), asset_id) = 5 from portfolio_assets where ticker = 'MA'),
  're-import never changes the ledger (trades are BUY / SELL, cash fixes are RECONCILIATION)');
select pg_temp.assert((select moat = 'NONE' from portfolio_assets where ticker = 'DE'), 're-import updates registry fields (Moat)');

-- ============ Export (same columns as the template) ============
create temp table t_export as select fn_export_portfolio('backup.xlsx') as r;
select pg_temp.assert((select jsonb_array_length(r->'holdings') = 5 and jsonb_array_length(r->'cash') = 2 from t_export),
  'export: 5 assets (incl. watchlist) and 2 cash rows');
select pg_temp.assert((select (h->>'units')::numeric = 5 and (h->>'avg_cost')::numeric = 495.55
                       from t_export, jsonb_array_elements(r->'holdings') h where h->>'ticker' = 'MA')
                  and (select h->>'purchase_date' = '2025-01-02'
                       from t_export, jsonb_array_elements(r->'holdings') h where h->>'ticker' = 'VOO')
                  and (select (h->>'units')::numeric = 0 and h->'avg_cost' = 'null'::jsonb
                       from t_export, jsonb_array_elements(r->'holdings') h where h->>'ticker' = 'ADBE'),
  'export values: units, average cost, purchase date; watchlist row with 0 units');
select pg_temp.assert((select (c->>'amount')::numeric = 5000 from t_export, jsonb_array_elements(r->'cash') c where c->>'currency' = 'USD'),
  'export cash balance');
select pg_temp.assert((select count(*) = 3 from data_transfers) and (select jsonb_array_length(r->'log') = 3 from t_export),
  'export logged; the log travels with the file');

-- Round trip: exported rows imported again -> nothing to change
create temp table t_round as select fn_import_portfolio(jsonb_build_object(
  'file_name', 'backup.xlsx',
  'holdings', (select jsonb_agg(jsonb_build_object('row', o.n + 1, 'ticker', h->>'ticker', 'exchange', h->>'exchange',
                 'layer_code', h->>'layer', 'asset_type', h->>'asset_type', 'currency', h->>'currency',
                 'units', (h->>'units')::numeric, 'avg_cost', (h->>'avg_cost')::numeric,
                 'purchase_date', h->>'purchase_date', 'moat', h->>'moat', 'is_legacy', (h->>'legacy')::boolean))
               from t_export, jsonb_array_elements(r->'holdings') with ordinality o(h, n)),
  'cash', (select jsonb_agg(jsonb_build_object('row', o.n + 1, 'currency', c->>'currency', 'amount', (c->>'amount')::numeric))
           from t_export, jsonb_array_elements(r->'cash') with ordinality o(c, n))), true) as r;
select pg_temp.assert((select (r->>'ok')::boolean and (r->'counts'->>'opening_positions')::int = 0
                              and jsonb_array_length(r->'import_findings') = 0 from t_round),
  'round trip: export -> import finds nothing to change');

-- ============ Template switch ============
reset role;
update portfolio_assets set current_price = case ticker when 'VOO' then 500 when 'MA' then 600 when 'DE' then 500
                                                         when '5127527' then 252.75 else 300 end,
                            price_updated_at = now();
select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select fn_apply_template('ABSOLUTE_PASSIVE');
select pg_temp.assert((select count(*) = 2 from template_changes), 'switch logged (HYPER_QUALITY -> ABSOLUTE_PASSIVE)');
select pg_temp.assert((select 'OVERWEIGHT_LOCK' = any(active_alerts) and buy_lock is not null and units_held = 5
                       from ui_pipeline_metrics where ticker = 'MA'),
  'switch never sells: MA kept, adding blocked (layer now 0%)');
select pg_temp.assert((select exists (select 1 from jsonb_array_elements(fn_portfolio_review(auth.uid())->'findings') f
                                       where f->>'code' = 'ZERO_TARGET_LAYER' and f->>'ticker' = 'MA')),
  'review flags holdings in a 0% layer');
select pg_temp.assert((select template = 'ABSOLUTE_PASSIVE' and roic_floor_pct is null from fn_quality_template(auth.uid())),
  'Absolute Passive: no ROIC floor');
select fn_apply_template('TACTICAL_MOMENTUM');
select pg_temp.assert((select roic_floor_pct = 8 and not capital_light_required from fn_quality_template(auth.uid()))
                  and (select target_weight_pct = 20 from allocation_layers where layer_code = 'SATELLITE'),
  'Tactical Momentum: 70 / 20 / 10, ROIC > 8%');

-- ============ Onboarding status ============
select pg_temp.assert((select (s->>'complete')::boolean and s->>'template' = 'TACTICAL_MOMENTUM'
                              and (s->'steps'->3->>'holdings')::int = 4
                       from (select fn_onboarding_status() s) q),
  'onboarding complete: template + portfolio');
reset role;

-- ============ Isolation ============
select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
select pg_temp.assert((select count(*) = 0 from data_transfers) and (select count(*) = 0 from template_changes),
  'user B sees none of user A logs');
select pg_temp.assert((select fn_portfolio_review('aaaaaaaa-0000-0000-0000-00000000000a')->'layers' = '[]'::jsonb),
  'user B cannot read user A review');
select pg_temp.assert((select not (s->>'complete')::boolean and s->>'template' is null from (select fn_onboarding_status() s) q),
  'new user: onboarding not complete');
reset role;
select pg_temp.expect_error($$update data_transfers set file_name = 'x'$$, 'APPEND_ONLY_VIOLATION', 'transfer log is append-only');
select pg_temp.expect_error($$delete from template_changes$$, 'APPEND_ONLY_VIOLATION', 'template log is append-only');
set role anon;
select pg_temp.expect_error($$select fn_import_portfolio('{}'::jsonb, true)$$, 'permission denied', 'anon cannot import');
reset role;

\echo 'Phase 4a tests: ALL PASS'
