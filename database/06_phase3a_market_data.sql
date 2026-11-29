-- ============================================================================
-- FORTFOLIO 2.0 - PHASE 3a: MARKET DATA LAYER (FMP)
-- Target: Supabase (PostgreSQL 15+). Apply AFTER 05.
-- Spec: docs/spec/FORTFOLIO_SPEC.md §3.3 (R2, R3), §9, §11.
-- ============================================================================
-- Global reference data (not per user), written ONLY by the backend service
-- role, readable by every signed-in user - same model as fx_rates:
--   fundamentals       one row per symbol: ROIC TTM, P/E TTM, 5y mean P/E,
--                      3y Capital Light ratios, last/next report dates.
--   daily_closes       completed daily sessions (split-adjusted close, RAW
--                      provider units). Never contains an in-progress session.
--   symbol_price_stats view: last close, 504-session mean/stddev/Z-Score,
--                      252-session close high.
-- Coverage (FMP Starter): US listings only. Non-covered symbols get a
-- fundamentals row with status NOT_COVERED, so "unknown" is explicit and
-- fails every rule that needs the value (spec R2).
-- ============================================================================

create table if not exists fundamentals (
  symbol               text         primary key,          -- portfolio_assets.data_symbol
  roic_ttm_pct         numeric(10, 4),                    -- returnOnInvestedCapitalTTM x 100
  pe_ttm               numeric(12, 4),                    -- priceToEarningsRatioTTM
  pe_5y_avg            numeric(12, 4),                    -- mean of positive annual P/E, last 5 FY
  capex_to_revenue_3y  numeric(10, 6),                    -- ratio, mean of last 3 FY
  capex_to_ocf_3y      numeric(10, 6),                    -- ratio, mean of last 3 FY
  last_report_date     date,                              -- latest report with an actual EPS
  next_report_date     date,                              -- earliest upcoming report
  status               text         not null
                       check (status in ('OK', 'PARTIAL', 'NOT_COVERED', 'ERROR')),
  status_detail        text,
  source               text         not null default 'FMP',
  fetched_at           timestamptz  not null default now()
);

comment on table fundamentals is
  'Global FMP fundamentals per symbol (service-role writes only). A null value = unknown and fails its rule (spec R2).';

create table if not exists daily_closes (
  symbol        text           not null,                  -- portfolio_assets.data_symbol
  session_date  date           not null,
  close         numeric(18, 6) not null check (close > 0), -- RAW provider units, split-adjusted
  source        text           not null default 'FMP',
  primary key (symbol, session_date)
);

comment on table daily_closes is
  'Completed daily sessions only (spec §9: an in-progress session is never a close). RAW provider units; normalize like current_price.';

create index if not exists idx_daily_closes_symbol_date on daily_closes (symbol, session_date desc);

-- Per-symbol statistics over the most recent completed sessions.
create or replace view symbol_price_stats
with (security_invoker = true)
as
with ranked as (
  select
    dc.symbol,
    dc.session_date,
    dc.close,
    row_number() over (partition by dc.symbol order by dc.session_date desc) as rn
  from daily_closes dc
),
windowed as (
  select
    r.symbol,
    max(r.session_date)        filter (where r.rn = 1)    as last_session_date,
    max(r.close)               filter (where r.rn = 1)    as last_close,
    count(*)                   filter (where r.rn <= 504) as sessions_504,
    avg(r.close)               filter (where r.rn <= 504) as mean_504,
    stddev_pop(r.close)        filter (where r.rn <= 504) as stddev_504,
    max(r.close)               filter (where r.rn <= 252) as high_close_252
  from ranked r
  group by r.symbol
)
select
  w.symbol,
  w.last_session_date,
  w.last_close,
  w.sessions_504,
  round(w.mean_504,   6) as mean_504,
  round(w.stddev_504, 6) as stddev_504,
  -- Z-Score only on a FULL 504-session window (a partial window = unknown).
  case when w.sessions_504 = 504 and w.stddev_504 > 0
       then round((w.last_close - w.mean_504) / w.stddev_504, 4)
  end                    as z_score_504,
  w.high_close_252
from windowed w;

-- Access: read for signed-in users, writes only through the service role.
alter table fundamentals enable row level security;
alter table daily_closes enable row level security;

drop policy if exists p_fundamentals_read on fundamentals;
create policy p_fundamentals_read on fundamentals for select to authenticated using (true);
drop policy if exists p_daily_closes_read on daily_closes;
create policy p_daily_closes_read on daily_closes for select to authenticated using (true);

revoke insert, update, delete, truncate on fundamentals from anon, authenticated;
revoke insert, update, delete, truncate on daily_closes from anon, authenticated;
revoke all on fundamentals, daily_closes, symbol_price_stats from anon;
grant select on fundamentals, daily_closes, symbol_price_stats to authenticated;
-- Supabase default privileges also grant write/trigger rights on new objects: strip them.
revoke insert, update, delete, truncate, references, trigger on symbol_price_stats from anon, authenticated;
revoke references, trigger on fundamentals, daily_closes from anon, authenticated;

-- ============================================================================
-- END OF PHASE 3a
-- ============================================================================
