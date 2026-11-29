# Pipeline → Fortfolio 2.0: Rule Updates (handoff, 2026-11-29)

**Purpose.** Between 2026-11-27 and 2026-11-28 a set of investment-rule decisions was approved and implemented in the interim Pipeline app (backlog: `claude/pipeline-fixes-backlog.md`, P1–P13). Fortfolio 2.0 is a rewrite and does not reuse Pipeline code, so this document carries over **the approved rules only**, with their impact on Fortfolio and the decisions still open.

**How to use it.** These are spec updates for `docs/spec/`, not coding tasks. Phase discipline applies: each item is tagged with the Fortfolio phase it belongs to. Nothing here authorizes coding ahead of the current phase.

**Status of Fortfolio at handoff:** Phase 2.1 delivered and verified (2026-11-22). Next: Phase 3 (FMP in FastAPI).

---

## 1. Approved rules to carry over

### R1. Moat (from P1) — Phase 3/4 (schema + UI)
- Moat is a **manual** field per holding/watchlist ticker: `Wide | Narrow | None | Unrated`. Default `Unrated`. Never derived from data (FMP has no moat data; the old ROE/margin proxy produced wrong ratings).
- Entry rule: only `Wide` or `Narrow` pass. `Unrated` and `None` fail.
- Already consistent with the 2026-11-18 decision "Moat is a manual field"; the additions are the `Unrated` default and the pass rule.
- SaaS note: per-user data. Jake's approved ratings (MA/V Wide; DE/ECL/LIN/AMT/WM/FICO/ADBE/INTU Narrow) are his data, not product seeds.

### R2. Quality entry rules = VALUE ZONE (from P4, P9) — Phase 3 (FMP) + Phase 4 (templates)
A Quality ticker is in the VALUE ZONE only when **every** rule of the active template passes:

| Rule | Definition | Kind |
|---|---|---|
| ROIC | ROIC TTM (FMP, NOPAT-based) **>** template floor: 15% Hyper-Quality, 8% Tactical | Quality gate |
| Moat | Wide or Narrow (R1) | Quality gate |
| Capital Light (Hyper-Quality only) | 3y avg CapEx/Revenue ≤ 5% **and** 3y avg CapEx/OCF ≤ 20% | Quality gate |
| Valuation | P/E TTM < 5y avg annual P/E (loss years excluded from the average; P/E TTM ≤ 0 fails) | Price gate |
| Statistical | Z-Score ≤ -1.0 over the last **504 trading days** | Price gate |
| Position cap | Single stock below 5% of portfolio (R6) | Portfolio gate |

- Unknown data fails its rule (never a pass).
- Classification: fails a quality gate → **Invalidated**; passes all quality gates but fails a price or portfolio gate → **Watch**; passes all → **Value Zone**.
- The UI must show which rule failed (✓/✗ per rule with its value).
- Formulas (verified against FMP `/stable/ratios` annual): CapEx/Revenue = mean of yearly `capexPerShare / revenuePerShare` over the last 3 fiscal years; CapEx/OCF = mean of yearly `capexPerShare / operatingCashFlowPerShare`. A partial 3-year window = unknown. P/E TTM from `/stable/ratios-ttm`.
- **Test vector:** ZTS (FY2023–2025) → CapEx/Revenue 7.4%, CapEx/OCF 24.9% → fails Capital Light under Hyper-Quality; 5y avg P/E 35.78.
- Change vs. 2026-11-18 decisions: the "2y prices" Z-Score is now defined as 504 trading days; Capital Light and the position cap are new; ROIC is strictly greater than the floor.

### R3. FUNDAMENTAL AUDIT (from P5, P12, P13) — Phase 3 (data) + Phase 5 (alerts)
A held Quality position gets `FUNDAMENTAL_AUDIT_REQUIRED` on any of three triggers:

1. **Drawdown:** the last **completed daily close** is ≤ -15% from `quality_peak_since_entry`. Never the live price.
2. **Step (P13-A):** after an audit marked "thesis intact", a daily close ≤ `next_audit_level` = 0.85 × the last completed close at the moment it was marked. Repeats with every "intact" mark.
3. **Post-earnings (P13-B):** on the close of the **3rd completed trading session after a quarterly report** (FMP needs a few days to update TTM figures), regardless of price.

Reference peak (P12):
- `quality_peak_since_entry = max(highest daily close since the first BUY, first entry price)`, stored **normalized** in local currency, raised by each new daily close, never lowered. Add-on buys don't reset it.
- Why not the 52-week high: Quality entries require Z ≤ -1, so they are bought well below the 52w high; measured from it, AUDIT fired at purchase and then went blind.
- Initialization for existing holdings: highest close since the first BUY (from `ops_log`), else the current 52w high of daily closes.

Latch:
- Once triggered it stays until the user marks **"Audited"** with an outcome: **thesis intact** or **thesis broken**. Never auto-cleared by a price recovery.
- After "Audited": a daily close back above `peak × 0.85` re-arms the latch and cancels any step; the next breach is a new audit.
- "Thesis broken" sets no step; it is a LEGACY EXIT trigger (R5).
- Earnings: the first report seen for a holding is a baseline only (no back-dated audit); a report during a pending audit is covered by it.
- AUDIT never generates a sell. Rule-enforcement wording only.

Test vectors:
- FICO peak 706.50 → trigger 600.53. "Intact" at 590.00 → step 501.50 (≈ -29% from peak). "Intact" again at 500.00 → step 425.00.
- FICO report 2026-11-04 (after close) → sessions 11-05, 11-06, 11-09 → audit due on the 2026-11-09 close.

### R4. FUNDAMENTAL DEGRADATION (from P6) — Phase 5
- Unchanged trigger (ROIC TTM below the template floor). Approved action text (option C): **"Exit & redeploy only into template-qualifying names"**.
- Not applied to Legacy holdings (R5 replaces it).

### R5. Legacy Hold (from P10) — Phase 1 fix (schema) + Phase 5
- A per-holding `is_legacy` flag for positions kept from before the active template. **In Fortfolio: user-set per holding**, not a hardcoded list (in Pipeline it is DE and ECL).
- Legacy = no adds (every BUY blocked).
- HOLD while ROIC TTM ≥ 8% and Moat ≠ None.
- `LEGACY_EXIT` badge (never an automatic sell) when ROIC TTM < 8%, Moat = None, or the last AUDIT outcome = thesis broken.
- Replaces DEGRADATION and the VALUE ZONE signal for that holding.

### R6. Single-stock cap (from P9) — Phase 1 fix (validation layer)
- A single stock (not an ETF / index or mutual fund) may be at most **5%** of the portfolio denominator = invested value + cash (negative cash counts as 0; same denominator as layer weights).
- Purchase lock only (`CAP_LOCK`), never a forced sell.
- Two checks: CAP_LOCK when current weight ≥ 5% (no add at all); a BUY whose post-trade weight > 5% is rejected (exactly 5.00% allowed; the fee reduces the denominator).
- Fits the existing pattern of `fn_enforce_golden_rules()` (BEFORE INSERT on `ops_log`), like zero-margin.

### R7. Canonical units (from P2) — confirms an existing decision
- Every stored peak / watermark is in **normalized local currency** (TASE: Agorot ÷ 100 exactly once). USD only for display and USD math, at the current rate.
- Lesson from Pipeline: a peak stored in USD for a Shekel instrument mixes two moving quantities (price and FX) and produced an invalid peak (5127527.TA). Fortfolio's `risk_profiles.peak_price` is already stored normalized; keep it that way for the new Quality peak too.

---

## 2. Conflicts with existing Fortfolio decisions (need an explicit decision)

| # | Existing decision | New rule | Proposal |
|---|---|---|---|
| C1 | `risk_profiles.peak_price` updated by a **weekly** watermark job (Saturdays) | R3 needs a **daily** close peak since entry for Quality | Keep the weekly job for Satellite (Recovery State unchanged). Add a daily Quality job after the US close: update `quality_peak_since_entry`, evaluate the audit latch. |
| C2 | Defense precedence in the view: DATA_STALE > SELL_TRIGGERED > FUNDAMENTAL_AUDIT_REQUIRED > HOLD | New statuses: LEGACY_EXIT, FUNDAMENTAL_DEGRADATION, CAP_LOCK | Proposed order: DATA_STALE > SELL_TRIGGERED > FUNDAMENTAL_AUDIT_REQUIRED > LEGACY_EXIT > FUNDAMENTAL_DEGRADATION > CAP_LOCK > HOLD (same order Pipeline's collapsed card uses). |

## 3. Open decisions (from P7, P8)

| # | Question | Constraint | Options |
|---|---|---|---|
| D1 | Cash reconciliation to the broker (IBI is the source of truth) | `ops_log` is append-only; corrections = reversal entries | (a) a new `RECONCILIATION` transaction type carrying the difference; (b) a reversal + DEPOSIT/WITHDRAWAL pair. Either way the delta must stay visible. |
| D2 | Historical cost for holdings bought before logging | Holdings and cost derive only from `ops_log` BUYs (Golden Rule #2) | (a) opening BUY entries with the broker's average cost and date ("opening balance" import); (b) a separate manual cost field for P&L only (Pipeline's interim solution, conflicts with Golden Rule #2). Recommendation: (a). |

## 4. Data requirements for Phase 3 (FMP in FastAPI)

- `/stable/key-metrics-ttm` → `returnOnInvestedCapitalTTM` (already planned).
- `/stable/ratios-ttm` → `priceToEarningsRatioTTM`.
- `/stable/ratios?period=annual&limit=5` → `priceToEarningsRatio`, `capexPerShare`, `revenuePerShare`, `operatingCashFlowPerShare`.
- `/stable/earnings?symbol=` → report dates (`epsActual` null = upcoming). Verified on the Starter plan (FICO: 2026-11-04 reported, 2027-01-27 next).
- Daily closes (≥ 504 completed sessions) for the Z-Score, the 52w close high and `max(close since date)`. Exclude the in-progress session (the last bar is not a close until the exchange closes).

## 5. Not carried over

- **P3** (export headers hardcoded to 70/20/10): Pipeline bug; Fortfolio already reads targets from `allocation_layers`.
- **P11** (Ambush watchlist maintenance): Jake's personal data.
- **Implementation details:** on-device stores, AsyncStorage keys, file layout, collapsible cards (a UI idea for Phase 5 at most).
- **Satellite Recovery State:** unchanged by P1–P13.
