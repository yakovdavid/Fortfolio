# Fortfolio 2.0 — Unified Specification

**Status:** canonical. Supersedes every earlier spec where they conflict (Master PRD, system_context.md, config.json, architecture_decisions.md, Where-do-I-stand, Pipeline docs).
**Last updated:** 2026-11-29 (rule handoff from Pipeline P1–P13 + decisions C1–C3, D1–D2; Phase 3 split 3a/3b; thesis-broken outcome; Phase 3 done; Phase 4a rules; 4b purchase-date fix; inbox triage 2026-12-02 / 12-09; 4e approved 2026-12-09; backlog §15; UX principle §16).
**Owner:** Jake (product decisions). Every rule below is an approved decision unless marked *Open*.

Phase discipline applies: this document defines *what* the system does; each section is tagged with the phase that implements it. Nothing here authorizes coding ahead of the current phase.

---

## 0. Phase plan

| Phase | Scope | Status |
|---|---|---|
| 1 | Foundation: schema, ledger, golden rules, `ui_pipeline_metrics` | Done |
| 2 | FastAPI + DSVE (market data sync, watermarks) | Done |
| 2.1 | 0% layers, cash in denominator, Recovery State latch, Supabase JWT auth, security hardening | Done, verified 2026-11-22 |
| 2.2 | Schema fixes from this spec: C3 liquidity rule, RECONCILIATION, OPENING_POSITION, asset type, Moat, Legacy flag, single-stock cap, status model, user_settings on signup | Done, 2026-11-29 |
| 3a | FMP data layer: `fundamentals`, `daily_closes`, `symbol_price_stats` (Z-Score, 252-session close high), daily sync job | Done, verified 2026-11-29 (ZTS live) |
| 3b | Quality rules: Value Zone gate check, peak since entry, AUDIT latch / step / post-earnings, audit log, DEGRADATION and LEGACY_EXIT statuses | Done, verified 2026-11-29 (ZTS rollback scenario on Supabase) |
| 4a | Stored templates (layers only via template, switches logged), settings, onboarding status, import / export (one workbook layout, preview with portfolio review, all-or-nothing commit) | Done, verified 2026-11-30 (rollback scenario on Supabase) |
| 4b | Jake's real portfolio imported through the 4a flow (13 holdings + opening cash, 2026-12-04; matches IBI within intraday price / FX timing); separate test user; purchase-date fix (09) | Done, 2026-12-04 |
| 4d-1 | Data: fund price source + manual price + daily-NAV freshness (CR-007), fundamentals anomaly inputs and industry (CR-003 / CR-006 data) - migration 10 | Done, verified 2026-12-09 (rollback scenario on Supabase; live server: 5127527 priced from Bizportal, 246.39 agorot = 2.4639 ILS, as of 2026-12-09) |
| **4d-2** | **Rules:** CR-002 borderline review, CR-003 alert in views + review, CR-004 Needs rating, CR-005 layer finding, CR-006 industry cap + `SECTOR_LOCK`, CR-008 band columns - migration 11 | Done, 2026-12-09 (rollback scenario on Supabase: Credit Services 50.39% and Software 44.23% of Quality -> SECTOR_LOCK; INTU and ECL BORDERLINE_REVIEW; loosening to 45% lists Software only) |
| 4e | Money routing (done 2026-12-10), in this order: CR-012 Core sub-allocation (exposure fields, bucket targets, buy-most-underweight), CR-009 deep-discount entry review, Core Shield (§4), CR-011 daily cash plan | 4e-1 (CR-012 + Core Shield, migration 12) done 2026-12-10: Jake's Core classified (US: VOO, 5127527, RSP, BRK-B, SCHD; Intl: VXUS; Bonds: BND), targets 65/25/10, preferred VOO / VXUS / BND -> next Core money to BND (5.04 vs 4.90 points, relative 20% vs 49%). 4e-2 (CR-009 entry review, migration 13) done 2026-12-10: FICO (-65%), INTU (-58%), ADBE (-42%) require an entry review (drawdown trigger); a BUY of ADBE is rejected for SECTOR_LOCK + ENTRY_REVIEW_REQUIRED. 4e-3 (CR-011 daily cash plan, migration 14) done 2026-12-10: IBI fees set (US $7.50 -> minimum $1,500; TASE 0.08% min 2.35 -> 470 ILS), deposit day 11 / wait 3 days -> first plan WAIT_DEPOSIT. Phase 4e done. |
| 4f | Ledger entry from the script (DEPOSIT, WITHDRAWAL, EXCHANGE with amount received, BUY, SELL, DIVIDEND, RECONCILIATION; every golden and soft rule through the ledger trigger) + closing-price freshness for the cash plan only (market closed and fetched after the last close: US 09:30-16:00 NY, TASE 09:59-17:25 IL, Mon-Fri, holidays not modelled) - migrations 15 (buying power before trades) and 16 | Done 2026-12-11; Jake's deposit day 14, wait 4 days. |
| 4c | Moat Evidence level A (approved 2026-12-13): up to 10 fiscal years from FMP (key-metrics, ratios, income-statement); score 0-10 = ROIC >= 15% persistence (3) + ROIC trend (1) + operating margin level (2) + margin stability (1) + revenue consistency (2) + FCF/net income (1); 8-10 WIDE, 5-7 NARROW, 0-4 NONE, < 5 years none. Gross margin not used (100% for payment networks). `moat_evidence` (global), `moat_decisions` (append-only, every rating change or confirmation with the evidence snapshot), `fn_confirm_moat`, `ui_moat_evidence`, review findings MOAT_SUGGESTION_AVAILABLE / MOAT_DIFFERS (INFO only). Live preview without storing (`moat-preview`) - migration 17 | Done 2026-12-14 (migration 17 applied; ROIC gates added after the first real run: WIDE needs ROIC >= 15% in >= 80% of years and a non-falling trend, ROIC rarely >= 15% -> NONE; `cap_reason`). **Next: Phase 5** |
| 4g | CR-013 earnings-proximity warning: `earnings_window_sessions` (default 10, 0-20, 0 = off, narrowing confirmed and logged), `ui_earnings_proximity`, `EARNINGS_SOON` / `EARNINGS_DATE_UNKNOWN` (warning only, never a lock), review finding, flag on cash-plan trades and candidates, `trade_earnings_flags` (append-only, every Quality BUY) - migration 18 | Done 2026-12-17 (live: PAYX and ACN flagged; looking back, both ADBE buys would have been flagged) |
| 5 | Frontend: Dashboard, OpsLog, alerts | Planned |

---

## 1. Golden rules (hard guardrails, enforced in the database)

**GR1 — Zero margin (revised by C3, 2026-11-29).**
- After any cash-consuming transaction, ledger cash in that currency must stay **≥ `operational_cash_buffer`** (default 1,500 ILS). Going into the broker's credit line is impossible.
- The broker credit line (Jake: 30,000 ILS at IBI) is stored as `credit_line_amount` for information only. It is **not cash** and enters **no** calculation: not buying power, not the allocation denominator.
- `margin_trading_allowed` stays structurally `false`.
- *Superseded:* the Phase 1 implementation subtracted the 30K from real cash. That was based on the assumption that the reserve is money in the account; it is a credit line.

**GR2 — No ghost assets.** Holdings and cost basis derive only from ledger rows that create units: `BUY` and `OPENING_POSITION` (D2), minus `SELL`. Nothing else can make an asset appear.

**GR3 — Data integrity.** Market data older than the user's TTL (default 15 min) puts the asset in `DATA_STALE`, which overrides every other status. TASE symbols get `.TA` automatically; Agorot are divided by 100 exactly once (see §10).

**GR4 — Append-only ledger.** `ops_log` rows are never updated or deleted. Corrections are new rows (reversal or `RECONCILIATION`).

---

## 2. Templates (Phase 4) and their rules

Users pick one of three templates; `allocation_layers` stores the result (generic storage, presets only in the UI).

| Template | Core / Satellite / Quality | Quality ROIC floor | Capital Light required |
|---|---|---|---|
| Tactical Momentum | 70 / 20 / 10 | ROIC TTM **> 8%** | No |
| Hyper-Quality | 80 / 0 / 20 | ROIC TTM **> 15%** | Yes |
| Absolute Passive | 100 / 0 / 0 | n/a (no Quality, no radar) | n/a |

---

## 3. Layers and defense rules

### 3.1 Core — eternal hold
No stops, no sells. Drift is corrected only with new deposits.

### 3.2 Satellite — Recovery State (unchanged since 2026-11-18)
- On opening a position cycle (first BUY or re-entry after a full exit) the 52-week high at that moment is captured as `entry_hwm`.
- **RECOVERY:** price < `entry_hwm` → Stop Market locked at `entry_price × 0.88`. It does not move.
- **TRAILING:** price ≥ `entry_hwm` → 12% trailing stop from the peak. One-way latch per cycle.
- Add-on buys inside an open cycle keep the first entry price and stop.
- **Stop evaluation:** against the **live** price (decision 2026-11-20).
- **Trailing peak update:** **weekly** (C1). Deliberate: a slower ratchet gives the volatile layer room and avoids whipsaw exits.
- Entry (radar): Kill Zone = pullback −3% to −7% from SMA50; deeper than −7% = Overshot; below SMA200 = Invalidated.
- Holding: pullback ≥ 11.5% from SMA50 = `STRUCTURAL_BREAKDOWN` warning.

### 3.3 Quality

**R1 — Moat (Phase 2.2 schema, Phase 5 UI).** Manual per user and ticker: `WIDE | NARROW | NONE | UNRATED`, default `UNRATED`. Never derived from data. Only Wide or Narrow pass the entry rule. Since 4c the system shows a data-based *suggestion* next to the rating; the suggestion never changes the rating, never opens or closes a gate, and every rating change is logged with the evidence of that moment.

**R2 — Value Zone entry (Phase 3 data, Phase 4 templates).** Every rule of the active template must pass; unknown data fails its rule.

| Rule | Definition | Kind |
|---|---|---|
| ROIC | ROIC TTM (FMP, NOPAT-based) **strictly greater** than the template floor | Quality gate |
| Moat | Wide or Narrow | Quality gate |
| Capital Light (Hyper-Quality only) | 3-year mean CapEx/Revenue ≤ 5% **and** 3-year mean CapEx/OCF ≤ 20% | Quality gate |
| Valuation | P/E TTM < 5-year mean annual P/E (loss years excluded; P/E TTM ≤ 0 fails) | Price gate |
| Statistical | Z-Score ≤ −1.0 over the last **504 completed trading sessions** | Price gate |
| Position cap | Post-trade weight ≤ 5% (§4) | Portfolio gate |

Classification: fails a quality gate → **Invalidated**; passes quality gates but fails a price/portfolio gate → **Watch**; passes all → **Value Zone**. The UI shows ✓/✗ with the value for every rule.

Formulas (verified on FMP `/stable/ratios` annual): CapEx/Revenue = mean of yearly `capexPerShare / revenuePerShare` over the last 3 fiscal years; CapEx/OCF = mean of yearly `capexPerShare / operatingCashFlowPerShare`; a partial window = unknown. P/E TTM from `/stable/ratios-ttm`.
Test vector: ZTS (FY2023–2025) → CapEx/Revenue 7.4%, CapEx/OCF 24.9% → fails Capital Light; 5y mean P/E 35.78.

**R3 — FUNDAMENTAL AUDIT (Phase 3 state, Phase 5 alerts).** A held Quality position gets `FUNDAMENTAL_AUDIT_REQUIRED` on any trigger:
1. **Drawdown:** last **completed daily close** ≤ −15% from `quality_peak_since_entry` (never the live price).
2. **Step:** after an audit marked *thesis intact*, a daily close ≤ `next_audit_level` = 0.85 × the last completed close at the moment of marking. Repeats with each *intact* mark.
3. **Post-earnings:** on the close of the 3rd completed session after a quarterly report, regardless of price.

Reference peak: `quality_peak_since_entry = max(highest daily close since the first unit-creating row, first entry price)`, stored normalized in local currency, raised by each new close, never lowered; add-on buys don't reset it. Initialization: highest close since the first BUY/OPENING_POSITION date, else the current 52-week close high. (Not the 52-week high: Quality entries are bought at Z ≤ −1, well below it.)

Latch: stays until the user marks **Audited** with an outcome (*thesis intact* / *thesis broken*); never cleared by price recovery. After Audited, a close back above `peak × 0.85` re-arms and cancels any step. *Thesis broken* sets no step, **automatically sets `is_legacy = true`** on the holding (decision 2026-11-29: no adds from then on) and puts it in `LEGACY_EXIT` ("consider exit"); the sell decision stays with the user. The first report seen for a holding is a baseline only; a report during a pending audit is covered by it. AUDIT never generates a sell.

Test vectors: FICO peak 706.50 → trigger 600.53; *intact* at 590.00 → step 501.50; *intact* at 500.00 → step 425.00. FICO report 2026-11-04 after close → sessions 11-05, 11-06, 11-09 → audit due on the 2026-11-09 close.

Storage (C1): current state (peak, latch, next level) in `risk_profiles`; every audit and its outcome in an **append-only audit log**.

**R4 — FUNDAMENTAL DEGRADATION (Phase 5).** ROIC TTM below the template floor. Action text: "Exit & redeploy only into template-qualifying names". Not applied to Legacy holdings.

**R5 — Legacy Hold (Phase 2.2 schema, Phase 5).** User-set `is_legacy` per holding (positions kept from before the active template; not a hardcoded list). No adds (every BUY blocked). HOLD while ROIC TTM ≥ 8% and Moat ≠ None. `LEGACY_EXIT` (never automatic) when ROIC TTM < 8%, Moat = None, or the last audit outcome = thesis broken. Replaces DEGRADATION and the Value Zone signal for that holding.

---

## 4. Portfolio-level locks

| Rule | Definition | Phase |
|---|---|---|
| **R6 — Single-stock cap** | A single stock (asset type `STOCK`; not ETF, index fund or mutual fund) ≤ **5%** of the denominator (§5). Purchase lock only: `CAP_LOCK` when current weight ≥ 5%; a BUY whose post-trade weight > 5% is rejected (exactly 5.00% allowed; the fee reduces the denominator). Enforced in the ledger trigger like zero margin. | 2.2 |
| Overweight lock | A layer above its target by more than 1 point → no buys in that layer | 5 |
| Rebalance | Only when a layer's absolute drift > 2.5 points | Post-MVP |
| Core Shield | Core deficit > 5 points → no buys in other layers (`CORE_SHIELD_LOCK` in `buy_lock` on Satellite / Quality, precedence LEGACY_NO_ADD > CAP_LOCK > SECTOR_LOCK > CORE_SHIELD_LOCK > OVERWEIGHT_LOCK; soft rule on BUY; never a sell) | Done 4e-1 (migration 12) |

---

## 5. Liquidity and the allocation denominator

- **Buying power** = ledger cash − `operational_cash_buffer`, per currency, never below 0.
- **Denominator** for every weight (layers, assets, cap) = invested value + cash converted to base currency; negative cash counts as 0. The credit line is never included.
- Whole shares only.

---

## 6. Fees (per-user parameters)

`broker_fee_per_trade`, `fee_rate_pct`, `fee_min_amount` (per market) and `max_fee_erosion_pct` (default 0.5%) are user settings. A BUY whose fee exceeds the erosion limit is rejected.
Jake's values (his data, not product defaults): IBI US $7.50 per trade → minimum trade $1,500; IBI TASE 0.08%, minimum 2.35 ILS → minimum trade 470 ILS.

---

## 7. Ledger transaction types

| Type | Cash effect | Units | Golden-rule check | Notes |
|---|---|---|---|---|
| DEPOSIT / WITHDRAWAL | + / − | — | WITHDRAWAL: GR1 | Real money in/out (used for performance) |
| EXCHANGE | source − / target + | — | GR1 on source | Existing convention |
| BUY / SELL | − / + | + / − | BUY: GR1, R6, Legacy; SELL: no ghost sells | |
| DIVIDEND | + | — | — | |
| **RECONCILIATION** (D1) | + or − | — | **Exempt from GR1** | Aligns ledger cash to the broker (source of truth). Columns: `direction` (IN/OUT), **required** `category` (`INTEREST`, `FEES`, `DIVIDEND_TAX`, `FX`, `UNEXPLAINED` — default), optional memo. Not counted as a deposit. The UI shows the cumulative unexplained total. Suggested routine: monthly, when the IBI statement arrives. |
| **OPENING_POSITION** (D2) | none | + | **Exempt from GR1** | Imports a holding bought before logging: units, broker average cost, original purchase date. Counts as a BUY for holdings, cost and peaks; not a deposit. |

---

## 8. Status model (C2)

Three outputs per held asset in `ui_pipeline_metrics`:

| Column | Meaning | Values (headline precedence, left wins) |
|---|---|---|
| `defense_status` | Health of the position | `DATA_STALE` > `SELL_TRIGGERED` > `FUNDAMENTAL_AUDIT_REQUIRED` > `LEGACY_EXIT` > `FUNDAMENTAL_DEGRADATION` > `HOLD` |
| `buy_lock` | Whether adding is allowed | `CAP_LOCK`, `OVERWEIGHT_LOCK`, `LEGACY_NO_ADD`, or null |
| `active_alerts` | Every alert currently active | Array, so the UI never hides a co-occurring alert |

---

## 9. Background jobs (C1)

| Job | Cadence | Keyed on |
|---|---|---|
| DSVE price sync | Every 15 min | Wall clock |
| Satellite trailing peak | Weekly | Last completed weekly bar |
| Quality job (peak, drawdown, step, post-earnings, latch) | Daily | **Last completed session per exchange**, idempotent by session date (TASE and US close at different times; an in-progress session is never treated as a close) |
| Fundamentals refresh (ROIC, ratios, earnings dates) | Daily check, refetch when stale | Per symbol |

---

## 10. Canonical units (R7)

Every stored price, peak and watermark is in **normalized local currency** (TASE: Agorot ÷ 100 exactly once, calibration applied). USD only for display and USD math, at the current rate. Never store a peak in USD for a Shekel instrument.

---

## 11. Data requirements (Phase 3, FMP Starter plan)

- `/stable/key-metrics-ttm` → `returnOnInvestedCapitalTTM`
- `/stable/ratios-ttm` → `priceToEarningsRatioTTM`
- `/stable/ratios?period=annual&limit=5` → `priceToEarningsRatio`, `capexPerShare`, `revenuePerShare`, `operatingCashFlowPerShare`
- `/stable/earnings?symbol=` → report dates (`epsActual` null = upcoming)
- Daily closes, ≥ 504 completed sessions (Z-Score, 52-week close high, max close since a date)
- Coverage: Starter = US symbols only. TASE holdings get no FMP fundamentals; their values come from the user.
- Keys stay server-side (FastAPI). Commercial launch requires a provider license that allows redistribution.

---

## 11b. Templates, import and export (Phase 4a, approved 2026-11-30)

- **Template switch** is allowed at any time. Holdings are never sold or moved; a holding whose layer drops to 0% gets `OVERWEIGHT_LOCK` (and a `ZERO_TARGET_LAYER` finding). Every switch is logged. Layers are written only by the template.
- **Import** (workbook: Instructions / Holdings / Cash / Log, or CSV with `row_type`): validated first, then a **preview** that runs the whole import in a rolled-back transaction and shows layers vs target, holdings with data and status, and findings. Nothing is recorded until the user confirms; the commit is all-or-nothing.
- Units 0 = watchlist asset. Stocks and ETFs: whole shares only. Unknown purchase date = import date (Quality peak from the 52-week close high).
- **Opening cash** = DEPOSIT "Opening balance", only while the user has no cash history.
- **Re-import never changes the ledger** (approved): a units difference is `UNITS_MISMATCH` (record a BUY / SELL), a cash difference is `CASH_MISMATCH` (record a RECONCILIATION). Registry fields (layer, type, Moat, Legacy) and new assets are updated.
- **Export** uses the same layout, so a file can be edited and imported again; the Log sheet is written on export and ignored on import. The permanent import / export log is append-only.
- A currency without an exchange rate is reported (`FX_MISSING`), never silently left out of the totals.

---

## 11c. Purchase date (Phase 4b fix, 2026-12-02)

- A holding imported without a purchase date is flagged; only then does the Quality peak start from the 52-week close high. A known date with no completed close since then starts from the entry price (no false AUDIT for a stock bought far below its 52-week high).
- The user can set the first purchase date later. The ledger row is never edited: the date is stored in the position profile, the Quality peak is recalculated from it, a DRAWDOWN audit raised from the placeholder peak is re-evaluated, and every change is logged. Export shows the date empty while it is unknown.
- Exchange spellings from brokers are accepted on import (AMEX / NYSE Arca = ARCA).

---

## 12. Product wording (regulatory)

Fortfolio is a portfolio **rule-enforcement engine**, not investment advice. No "Buy"/"Sell" recommendations; use rule language ("Allowed by rule", "Blocked by rule: …", "Target allocation gap identified"). Every alert is a prompt for the user's own decision.

---

## 13. Per-user data vs product defaults

Moat ratings, Legacy flags, fee values, the credit line amount and the watchlist are user data. Jake's values (e.g. MA/V Wide; DE, ECL, LIN, AMT, WM, FICO, ADBE, INTU Narrow; DE and ECL Legacy) are never seeded into the product.

---

## 14. Open items from the inbox (triaged 2026-12-02; last 2026-12-17)

Source: `claude/fortfolio-inbox.md`. *Open* = accepted into the spec, not built yet.

| CR | Item | Status | Phase |
|---|---|---|---|
| CR-002 | **Borderline review** (approved 2026-11-27, missing from R2): ROIC TTM within +/- `borderline_band_pts` (default 3.0, user setting) of the floor that applies (template floor; 8% for Legacy) adds `BORDERLINE_REVIEW` to `active_alerts`. Does not change the pass/fail outcome. User marks "Reviewed" with a note (latch, logged like AUDIT). Show the FMP TTM value and the last annual value side by side. | Open | 4d (state) + 5 (UI) |
| CR-003 | **Fundamental data anomaly** `DATA_SUSPECT` (alert; rules keep running, UI marks the value): TTM invested capital vs last annual > 50% apart; ROIC TTM vs last annual ROIC > 10 points; ROIC TTM moved > 5 points between refreshes without a new report. Thresholds are parameters; every event logged; clears when checks pass or the user marks "Reviewed". | Open | 4d (refresh checks) + 5 (UI) |
| CR-004 | **Needs rating**: Moat `UNRATED` with every data gate passing -> classification `NEEDS_RATING` (not Invalidated). Invalidated = a data gate fails (ROIC, Capital Light) or Moat `NONE`. Needs rating can never be Value Zone; optional alert when it passes all price gates. Supersedes the R2 classification text when built. | Open | 4d |
| CR-005 | **Layer guard**: adding an asset to a layer with 0% target warns and suggests the right layer; a held ticker defaults to its layer; mismatch warning; card shows the layer's rule set; move between layers. Backend: finding for watchlist assets in a 0% layer. FAQ entries (knowledge center, Hebrew first). | Open | 4d (backend finding) + 5 (UI) + knowledge center |
| CR-001 | **Portfolio Pulse** (movement report: market vs FX effect, contributions, concentration, rule proximity, events, rule verdict; formulas and test vector in the inbox). Decided 2026-12-02: default schedule daily after the US close, off on weekends (user can change: off / daily / weekly / monthly); no benchmark line in MVP (post-MVP: the user's template-weighted benchmark). | Open | 5 |
| CR-006 | **Industry concentration cap** (decided 2026-12-02, amended 2026-12-03): single stocks grouped by FMP `industry` (sector for display only; per-asset user override, logged; no industry = "Unclassified" group, flagged) <= `sector_cap_pct_of_layer` of their layer's value, **default 40%**, user-adjustable within 25-60% (tightening immediate; loosening needs a confirmation that lists what unlocks, logged append-only; never retroactive). Applies only when the layer holds >= `concentration_min_holdings` (default 3) single stocks; ETFs / funds excluded. Purchase lock only: `SECTOR_LOCK` in `buy_lock` (precedence LEGACY_NO_ADD > CAP_LOCK > SECTOR_LOCK > OVERWEIGHT_LOCK); a BUY whose post-trade share > cap is a soft-rule rejection (override reason allowed). Never a forced sell. Dry run on the real portfolio shown before go-live. **Theme tags**: post-MVP. | Open | 4d (industry cap) / post-MVP (themes) |
| CR-007 | **Price source for Israeli mutual funds** (decided 2026-12-04: A + B). Yahoo lists no Israeli mutual funds: DSVE prices TASE `MUTUAL_FUND` assets from Bizportal (ported from Pipeline; interim source like Yahoo, replaced by a licensed feed at the business-plan stage), with a user-entered manual price (value + date, shown as manual) as fallback. Freshness for `MUTUAL_FUND`: the price belongs to the latest TASE trading day (or the previous one before that day's NAV is published), not 15 minutes; GR3 unchanged for other assets. Agorot / 100 exactly once. | Open | 4d |
| CR-008 | **Z price band** (display only, no change to R2): on every Quality card show `price_at_z_minus_1 = mean_504 - std_504` (the Value Zone price gate) and the % distance from the current price; info line `mean_504 - 2 x std_504` ("deep discount, verify thesis"); 20-session drift of mean / std; the gate price on the Phase 5 trade screen. Leaving the Value Zone is an ordinary event with a reason label (price above the gate / average drifted down / other rule failed), never an alert of its own. Behind a "details" tap (§16). FAQ: "How low can Z go?", "When does a stock leave the Value Zone?". | Open | 4d-2 (band columns in the Value Zone view) + 5 (UI, drift history) |
| CR-009 | **Deep-discount entry review** (value-trap guard): Value Zone candidate with Z <= -2.0 or drawdown from the 52-week high >= 40% -> `ENTRY_REVIEW_REQUIRED`; a BUY needs a logged review (cause of the drop, Moat re-confirmed, ROIC trend checked), valid 90 days / until the next report / until a further 15% fall. Soft rule. Decided 2026-12-09: defaults accepted (user range Z -1.5 to -3.0, drawdown 25-60%, changes logged). | Open | 4e |
| CR-010 | **UX principle: progressive disclosure** - see §16. | Open | 5 (design constraint) |
| CR-011 | **Daily cash plan** while buying power >= the minimum trade. Decided 2026-12-09: built in 4e after CR-012 and CR-009; Core Shield in MVP; **wording (§12): the plan lists the trades allowed by the user's rules, ordered by the layer / bucket gap they close, with the constitution's price ceiling (CR-008 gate) - never a "recommended" limit price; the user picks.** Verdicts DEPLOY / CORE_ONLY / HOLD_CASH / WAIT_DEPOSIT, one stored plan per day (append-only). | Open | 4e + 5 (UI / notifications) |
| CR-012 | **Core sub-allocation** (decided 2026-12-09): explicit per-asset exposure fields `exposure_bucket` (US_EQUITY / INTL_EQUITY / BONDS / HOME_EQUITY / LOCAL_BONDS), `underlying_region`, `benchmark`, trading currency (FX and fees only) - user-editable, logged; **exposure is never inferred from the listing suffix or the trading currency**; an unclassified asset is "Needs classification" and excluded from routing. Per-user `core_sub_targets` by bucket (presets: Global three-fund 60/30/10, US-tilted 70/20/10, Equity only 75/25, Cautious 45/20/35; or a guarded custom split, logged, never retroactive). One preferred fund per bucket receives new money; each Core deposit goes 100% to the bucket with the largest shortfall (one trade, no sells); tie-breaker: shortfalls closer than 0.5 point -> larger relative shortfall (shortfall / target) -> preset order. No targets set -> largest Core holding, with a "Core targets not set" prompt. Timing engines (FTRE / ASO / BPE) rejected for MVP. Test vector: 65/25/10 vs 75.3/19.8/4.9 -> BND. Import template gains the exposure columns. | Open | 4e (proposed) |
| CR-013 | **Earnings-proximity warning** (triaged 2026-12-17): a Quality BUY candidate whose next report (`fundamentals.next_report_date`) is within `earnings_window_sessions` weekdays (default 10, user range 0-20, 0 = off; changes logged) gets `EARNINGS_SOON` with the date; the flag stays until the first close after `last_report_date`; no date and no recent report -> `EARNINGS_DATE_UNKNOWN` (info). **Warning only**: not in `buy_lock`, never blocks or creates a trade; shown in the Value Zone view, review findings and the cash plan; a recorded BUY stores the flag automatically (append-only) for post-mortems; confirmation dialog in the Phase 5 BUY form. Independent of CR-009. Dry run 2026-12-17: PAYX (report 2026-12-22) and ACN (reported 2026-12-17) flagged, nothing else. | Done (backend 2026-12-17, migration 18; UI Phase 5) | 4g + 5 (UI) |

---

## 15. Backlog (deferred items) and where things are documented

**Deferred items** - nothing here is in scope until its stage; kept so nothing is lost.

| Item | Source | Stage |
|---|---|---|
| Theme tags + `THEME_LOCK` (user-defined themes, e.g. "AI disruption risk") | CR-006 | Post-MVP |
| Benchmark line in Portfolio Pulse (user's template-weighted benchmark) | CR-001 | Post-MVP |
| Moat Evidence level B: AI-written qualitative moat analysis (API key, cost per run, advice-free wording) | 4c discussion 2026-11-30 | Post-MVP |
| Moat Evidence level A: quantitative moat indicators + suggested rating | 4c | Built 2026-12-13 (migration 17) |
| Alerts system: catalog (rules, rule-based opportunities, allocation, calendar, data, account / security), per-alert subscription and channel (in-app, push, e-mail) | 2026-11-30 | Phase 5 |
| Rebalance (> 2.5 points) | §4 | Post-MVP (Core Shield moved to 4e) |
| Timing tilts inside Core (FTRE: deepest below 52-week high; ASO: CAPE / equity risk premium; BPE: VOO-RSP breadth) - optional, clearly labelled | CR-012 amendment (rejected for MVP) | Post-MVP, if ever |
| Trade Journal and other non-MVP screens | 2026-11-18 | Post-MVP |
| Hebrew version of the import file instructions | 4a | Phase 5 (with UI localization) |
| Licensed market-data feed allowing redistribution (replaces Yahoo / FMP Starter for live prices) | §11 | Business-plan stage |
| Leaked-password protection (Supabase Pro) | security advisor | Before launch |
| Production Supabase project in an EU region | 2026-11-20 | Before launch |
| AI-agent company around Fortfolio; software house | `claude/parking-lot.md` PL-1, PL-2 | After Phase 5 / after Fortfolio |

**Where things are documented**

| What | Where |
|---|---|
| Product rules, phases, decisions (canonical, replaces the old PRD) | this spec: `docs/spec/FORTFOLIO_SPEC.md` in the repo, mirrored as project doc `claude/fortfolio-spec.md` |
| Change requests from the Analyst chat and their triage | project doc `claude/fortfolio-inbox.md` |
| Ideas for after Fortfolio | project doc `claude/parking-lot.md` |
| Rule handoff and Pipeline fixes (history) | project docs `claude/pipeline-to-fortfolio-rule-updates.md`, `claude/pipeline-fixes-backlog.md` |
| What each database change does | header comment of every migration in `database/` (01 ... 09) and its test file in `database/tests/` |
| Backend endpoints, jobs, how to run | `backend/README.md` and the endpoint list at the top of `backend/app/main.py` |

---

## 16. UX principle: progressive disclosure (Phase 5, from CR-010)

1. **Three levels per asset.** Level 1 (card face): name, one plain-Hebrew status word, the one number that matters for that status, at most one action. Level 2 (tap): the rule checklist with values in plain words. Level 3 ("details"): formulas, price bands (CR-008), history, data sources and dates.
2. **One "why?" button** on every status, lock and alert: a 2-3 sentence explanation linked to the matching FAQ.
3. **Home screen budget:** at most 3 items that need a decision, by severity; everything else one tap away.
4. **Plain language** with the term in parentheses on first use; built-in glossary; no mixed-language sentences.
5. **Simple / expert switch:** advanced metrics (Z, std, CapEx ratios, invested capital) hidden by default.
6. **Avoid Pipeline's lessons:** layer confusion (CR-005), "Invalidated" for unrated data (CR-004), raw English badges, many numbers on a collapsed card.
7. **Process:** every Phase 5 screen gets a one-page content inventory (what appears at each level), reviewed by Jake before it is built, then a usability check on Jake's real portfolio.

---

## Appendix A — Not carried over from Pipeline
P3 (hardcoded 70/20/10 export headers: Fortfolio reads `allocation_layers`), P11 (personal watchlist), on-device storage details, collapsible cards (Phase 5 UI idea at most).

## Appendix B — Superseded statements to remove elsewhere
- "Exclude 30,000 ILS from any Buying Power or Cash calculation" read as *subtract from cash* → replaced by GR1 (credit line is not cash).
- "Satellites: trailing stop evaluated on weekly close" → stop on live price; only the peak updates weekly.
- "Quality: 15% drawdown kill switch" with no anchor / from the 52-week high → R3 (daily close vs. peak since entry, plus step and post-earnings triggers).
- "Custom sum-to-100% allocation" in the UI → three templates only.
