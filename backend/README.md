# Fortfolio Backend (Phase 2.1 - Core Engines + SaaS Auth)

FastAPI middleware + DSVE (Data Sync & Valuation Engine).

## Architecture

```
Yahoo Finance ──► MarketDataService ──► DSVE ──► Supabase (raw prices + fx_rates)
                                                  │  (latch trigger: RECOVERY -> TRAILING)
   (yfinance)     (15-min TTL cache,              │
                   single-flight,                 ▼
                   429 backoff)          ui_pipeline_metrics VIEW
                                         (normalization, weights,
                                          defense statuses)
                                                  │
                                                  ▼
                                         FastAPI read endpoints
```

Division of responsibility: the backend writes **RAW** provider prices
(Agorot for TASE). All normalization (Agorot/100, calibration factor,
FX, weights, defense statuses) happens once, in the SQL view. The single
exception is `risk_profiles.peak_price`, stored normalized by the weekly
watermark job.

## Run

```bash
cd backend
python -m venv .venv && source .venv/bin/activate   # Windows: .venv\Scripts\activate
pip install -r requirements.txt
cp .env.example .env                                 # fill in Supabase credentials
uvicorn app.main:app --host 0.0.0.0 --port 8000
```

## Auth model (Phase 2.1)

| Caller | Credential | Identity |
| --- | --- | --- |
| End user (Expo client) | `Authorization: Bearer <Supabase access token>` | `sub` claim of the verified JWT - never the URL |
| Internal jobs / admin | `X-API-Key` (`BACKEND_API_KEY`) | service |

* JWT verification: issuer `{SUPABASE_URL}/auth/v1`, audience `authenticated`,
  role `authenticated`, expiry. Asymmetric keys via JWKS (default); legacy
  HS256 only if `SUPABASE_JWT_SECRET` is set. `alg=none` is rejected.
* User reads go through a per-request Supabase client built from the
  publishable key + the user's JWT, so Row Level Security applies (defense in
  depth on top of the explicit `user_id` filter).
* The service-role client is used only by the DSVE sync and watermark jobs.
* `X-API-Key` fails closed when `BACKEND_API_KEY` is empty.

## Endpoints

| Method | Path | Auth | Purpose |
| --- | --- | --- | --- |
| GET | `/ping` | none | Health check / cold-start prevention |
| GET | `/me/metrics` | Bearer JWT | Per-asset rows from ui_pipeline_metrics |
| GET | `/me/summary` | Bearer JWT | Layers, drift, alerts, cash, buying power |
| GET | `/me/buying-power` | Bearer JWT | Golden Rule #1 read model: cash − buffer per currency; credit line informational only |
| GET | `/me/quality/value-zone` | Bearer JWT | R2 gate check per Quality asset (PASS / FAIL / UNKNOWN + classification) |
| GET | `/me/quality/audits?asset_id=` | Bearer JWT | Audit log (append-only) |
| POST | `/me/quality/{asset_id}/audit` | Bearer JWT | Close a pending audit: `{"outcome": "THESIS_INTACT" or "THESIS_BROKEN", "note": "..."}` |
| POST | `/internal/sync` | X-API-Key | Manual DSVE market-data sync |
| POST | `/internal/sync/watermarks?force=` | X-API-Key | Manual weekly watermark run (TRAILING positions only) |
| GET | `/internal/quotes/{symbol}` | X-API-Key | Debug quote (raw + normalized) |
| POST | `/internal/sync/fundamentals?force=&symbol=` | X-API-Key | FMP fundamentals refresh (STOCK assets; once per day unless force) |
| POST | `/internal/sync/closes?force=&symbol=` | X-API-Key | FMP completed daily closes (US only; first run backfills ~3 years) |
| GET | `/internal/fundamentals/{symbol}` | X-API-Key | Stored fundamentals + price statistics (Z-Score, 252-session high) |
| POST | `/internal/sync/quality` | X-API-Key | Run the daily Quality job now (idempotent per session) |

Removed in 2.1: `/portfolio/{user_id}/*` (identity from the URL is not
acceptable in a multi-tenant system).

The scheduler runs a sync every `SYNC_INTERVAL_SECONDS` (default 15 min)
and attempts the weekly watermark job each cycle (executes only on
`WATERMARK_UPDATE_WEEKDAY`, skips watermarks already updated this week).

## Market data (Phase 3a)

- Live prices: Yahoo (`market_data.py`, 15-min freshness).
- Fundamentals + completed daily closes: FMP Starter, US listings only (`fmp.py` fetches,
  `fundamentals.py` computes - pure and unit-tested, `market_sync.py` persists).
- Non-US symbols get `status = NOT_COVERED`; an unknown value fails its rule (spec R2).
- Requires `FMP_API_KEY` in `backend/.env`. Without it the daily job is skipped.

## Quality rules (Phase 3b)

Rule logic lives in SQL (`database/07_phase3b_quality_rules.sql`); `quality.py` is a thin layer.
The daily job runs after the FMP sync: peak since entry, DRAWDOWN / STEP / POST_EARNINGS
audit triggers with a latch, cleared only by marking the audit. "Thesis broken" sets the
holding to Legacy (no adds) and LEGACY_EXIT. Nothing ever sells automatically.

## Templates, settings, import / export (Phase 4a)

- Templates: `POST /me/template` writes the three layers (users never edit layers directly; every switch is logged).
- Import: one workbook layout (Instructions / Holdings / Cash / Log) or CSV with `row_type`.
  `preview` runs the whole import inside a rolled-back transaction and returns the portfolio review
  (layers vs target, holdings with data and status, findings); `commit` records it all-or-nothing.
  Units already in the ledger are never changed by a file (UNITS_MISMATCH / CASH_MISMATCH findings).
- Export: the same layout, so a file can be edited and imported again; the Log sheet travels with it.
- Command tool: `scripts/fortfolio.ps1 -Action status|template|settings|set-template|preview|commit|review|export`.

## Tests

```bash
pip install -r requirements.txt -r requirements-dev.txt
pytest -q                      # JWT verification suite
```

Database: migrations run in order `01` → `05` (`04` must be its own
transaction: it adds enum values that `05` uses). `database/tests/` holds a
local Supabase stub and acceptance suites: `test_phase2_1.sql` (state after
01–03) and `test_phase2_2.sql` (state after 01–05). Run them against a
scratch PostgreSQL 15+, never against Supabase.
