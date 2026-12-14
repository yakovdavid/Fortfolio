"""Phase 4c - Moat Evidence (level A): quantitative moat indicators + a suggested rating.

Pure computation (no network, no database). The suggestion is EVIDENCE, never
the rating: the Moat stays the user's own rating (spec R1). The database only
uses a rating the user confirmed (fn_confirm_moat); this module never writes it.

Inputs are FMP stable annual payloads (fiscal-year rows, newest first or not):
  key-metrics      -> returnOnInvestedCapital           (ROIC, ratio)
  ratios           -> operatingProfitMargin, freeCashFlowPerShare, netIncomePerShare
  income-statement -> revenue                            (total, not per share)

Scoring (0-10 points), approved 2026-12-13:
  ROIC persistence    share of years with ROIC >= 15%: >=80% -> 3, >=60% -> 2, >=40% -> 1
  ROIC trend          mean of the last 3 years >= 80% of the window mean -> 1
  Operating margin    5-year mean: >=20% -> 2, >=12% -> 1
  Margin stability    5-year standard deviation <= 3 points -> 1
  Revenue consistency share of year-over-year increases: >=85% -> 2, >=65% -> 1
  Cash conversion     5-year mean FCF / net income >= 90% -> 1
Suggestion: 8-10 WIDE, 5-7 NARROW, 0-4 NONE. Fewer than 5 years of ROIC -> no suggestion.
ROIC gates (approved 2026-12-14 after the first real run - returns on capital are the core
moat evidence, the other indicators cannot buy a rating without them):
  WIDE needs ROIC persistence 3 (>= 80% of years) AND the trend point, else at most NARROW;
  ROIC persistence 0 (< 40% of years >= 15%) -> NONE whatever the other indicators say.
Gross margin is deliberately not used: FMP reports 100% for companies without a
cost of revenue (payment networks), which would read as a false moat signal.

A missing indicator scores 0 and is listed in `missing` (unknown is never a pass).
"""
from __future__ import annotations

from datetime import date
from statistics import fmean, pstdev
from typing import Any, Iterable, Optional

from .fundamentals import _num, _parse_date

METHOD_VERSION = "4c-2"
WINDOW_YEARS = 10
MIN_YEARS = 5
SHORT_YEARS = 5           # margin / cash-conversion window
TREND_YEARS = 3

ROIC_LINE_PCT = 15.0
ROIC_PERSISTENCE_STEPS = ((0.80, 3), (0.60, 2), (0.40, 1))
ROIC_TREND_RATIO = 0.80
MARGIN_LEVEL_STEPS = ((20.0, 2), (12.0, 1))
MARGIN_STABILITY_PTS = 3.0
REVENUE_STEPS = ((0.85, 2), (0.65, 1))
CASH_CONVERSION_PCT = 90.0
MIN_CASH_YEARS = 3
WIDE_MIN, NARROW_MIN = 8, 5
MAX_SCORE = 10

INDICATORS = ("roic_persistence", "roic_trend", "margin_level", "margin_stability",
              "revenue_consistency", "cash_conversion")


def _by_year(rows: Any) -> dict[date, dict]:
    """Fiscal-year rows keyed by period end date (one per date)."""
    out: dict[date, dict] = {}
    for r in rows if isinstance(rows, list) else []:
        if isinstance(r, dict):
            d = _parse_date(r.get("date"))
            if d is not None and d not in out:
                out[d] = r
    return out


def _series(rows: Any, field: str, years: int, scale: float = 1.0) -> list[tuple[date, float]]:
    """(date, value) for the newest `years` rows that carry `field`, newest first."""
    by = _by_year(rows)
    values = []
    for d in sorted(by, reverse=True)[:years]:
        v = _num(by[d].get(field))
        if v is not None:
            values.append((d, v * scale))
    return values


def _step(value: Optional[float], steps) -> int:
    if value is None:
        return 0
    for threshold, points in steps:
        if value >= threshold:
            return points
    return 0


def _r(value: Optional[float], digits: int = 2) -> Optional[float]:
    return None if value is None else round(value, digits)


def suggestion_for(score: int) -> str:
    if score >= WIDE_MIN:
        return "WIDE"
    if score >= NARROW_MIN:
        return "NARROW"
    return "NONE"


def gated_suggestion(score: int, points: dict) -> tuple[str, Optional[str]]:
    """Score band, then the ROIC gates. Returns (suggestion, cap reason or None)."""
    band = suggestion_for(score)
    if points.get("roic_persistence", 0) == 0:
        return "NONE", None if band == "NONE" else "ROIC_RARELY_ABOVE_15"
    if band == "WIDE" and points.get("roic_persistence", 0) < 3:
        return "NARROW", "ROIC_NOT_PERSISTENT"
    if band == "WIDE" and points.get("roic_trend", 0) == 0:
        return "NARROW", "ROIC_TREND_DOWN"
    return band, None


def compute_moat_evidence(symbol: str, *, key_metrics_annual: Any, ratios_annual: Any,
                          income_annual: Any) -> dict:
    """One `moat_evidence` row (without fetched_at / source)."""
    roic = _series(key_metrics_annual, "returnOnInvestedCapital", WINDOW_YEARS, 100.0)
    margins = _series(ratios_annual, "operatingProfitMargin", SHORT_YEARS, 100.0)
    revenue = _series(income_annual, "revenue", WINDOW_YEARS)

    missing: list[str] = []
    points = dict.fromkeys(INDICATORS, 0)

    # ROIC persistence + trend ------------------------------------------------
    roic_values = [v for _, v in roic]
    years_above = sum(1 for v in roic_values if v >= ROIC_LINE_PCT)
    roic_share = years_above / len(roic_values) if roic_values else None
    roic_window_avg = fmean(roic_values) if roic_values else None
    roic_3y_avg = fmean(roic_values[:TREND_YEARS]) if len(roic_values) >= TREND_YEARS else None
    if roic_values:
        points["roic_persistence"] = _step(roic_share, ROIC_PERSISTENCE_STEPS)
    else:
        missing.append("roic_persistence")
    trend_ok = None
    if len(roic_values) >= MIN_YEARS and roic_window_avg is not None and roic_window_avg > 0:
        trend_ok = roic_3y_avg >= ROIC_TREND_RATIO * roic_window_avg
        points["roic_trend"] = 1 if trend_ok else 0
    else:
        missing.append("roic_trend")

    # Operating margin level + stability --------------------------------------
    margin_values = [v for _, v in margins]
    margin_avg = fmean(margin_values) if len(margin_values) >= MIN_YEARS else None
    margin_std = pstdev(margin_values) if len(margin_values) >= MIN_YEARS else None
    if margin_avg is None:
        missing += ["margin_level", "margin_stability"]
    else:
        points["margin_level"] = _step(margin_avg, MARGIN_LEVEL_STEPS)
        points["margin_stability"] = 1 if margin_std <= MARGIN_STABILITY_PTS else 0

    # Revenue consistency (oldest -> newest pairs) ----------------------------
    rev_values = [v for _, v in sorted(revenue)]
    pairs = list(zip(rev_values, rev_values[1:]))
    up_years = sum(1 for a, b in pairs if b > a)
    rev_share = up_years / len(pairs) if len(pairs) >= MIN_YEARS - 1 else None
    if rev_share is None:
        missing.append("revenue_consistency")
    else:
        points["revenue_consistency"] = _step(rev_share, REVENUE_STEPS)

    # Cash conversion: FCF / net income per share, profitable years only -------
    by_ratio = _by_year(ratios_annual)
    conversions = []
    for d in sorted(by_ratio, reverse=True)[:SHORT_YEARS]:
        fcf = _num(by_ratio[d].get("freeCashFlowPerShare"))
        ni = _num(by_ratio[d].get("netIncomePerShare"))
        if fcf is not None and ni is not None and ni > 0:
            conversions.append(fcf / ni * 100)
    cash_conv = fmean(conversions) if len(conversions) >= MIN_CASH_YEARS else None
    if cash_conv is None:
        missing.append("cash_conversion")
    else:
        points["cash_conversion"] = 1 if cash_conv >= CASH_CONVERSION_PCT else 0

    score = sum(points.values())
    sufficient = len(roic_values) >= MIN_YEARS
    status = "OK" if sufficient and not missing else ("PARTIAL" if sufficient else "INSUFFICIENT_DATA")
    newest = max((d for d, _ in roic), default=None)
    suggestion, cap_reason = gated_suggestion(score, points) if sufficient else (None, None)

    return {
        "symbol": symbol,
        "method_version": METHOD_VERSION,
        "status": status,
        "score": score,
        "max_score": MAX_SCORE,
        "suggested_moat": suggestion,
        "cap_reason": cap_reason,
        "years_used": len(roic_values),
        "latest_fiscal_year_end": newest.isoformat() if newest else None,
        "roic_years_above_15": years_above if roic_values else None,
        "roic_window_avg_pct": _r(roic_window_avg),
        "roic_3y_avg_pct": _r(roic_3y_avg),
        "roic_min_pct": _r(min(roic_values)) if roic_values else None,
        "op_margin_5y_avg_pct": _r(margin_avg),
        "op_margin_5y_std_pts": _r(margin_std),
        "revenue_up_years": up_years if rev_share is not None else None,
        "revenue_years_compared": len(pairs) if rev_share is not None else None,
        "fcf_conversion_5y_pct": _r(cash_conv),
        "points": points,
        "missing": missing or None,
        "roic_by_year": {d.isoformat()[:4]: round(v, 2) for d, v in roic},
    }


def not_covered_evidence(symbol: str) -> dict:
    return {
        "symbol": symbol, "method_version": METHOD_VERSION, "status": "NOT_COVERED",
        "score": None, "max_score": MAX_SCORE, "suggested_moat": None, "cap_reason": None, "years_used": 0,
        "latest_fiscal_year_end": None, "roic_years_above_15": None, "roic_window_avg_pct": None,
        "roic_3y_avg_pct": None, "roic_min_pct": None, "op_margin_5y_avg_pct": None,
        "op_margin_5y_std_pts": None, "revenue_up_years": None, "revenue_years_compared": None,
        "fcf_conversion_5y_pct": None, "points": None, "missing": None, "roic_by_year": None,
    }
