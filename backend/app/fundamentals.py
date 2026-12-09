"""Pure fundamentals / daily-close computations (no network, no database).

Everything here is deterministic and unit-tested against verified FMP
payloads (tests/test_fundamentals.py). The FMP client (fmp.py) only fetches;
the sync job (market_sync.py) only persists. Spec: FORTFOLIO_SPEC.md R2, R3, §9.

Unknown is explicit: any value that cannot be computed is None, and a None
fails the rule that needs it (spec R2: "unknown = not passed").
"""
from __future__ import annotations

from dataclasses import dataclass
from datetime import date, datetime, time, timedelta
from statistics import fmean
from typing import Any, Iterable, Optional
from zoneinfo import ZoneInfo

US_TZ = ZoneInfo("America/New_York")
# A US session counts as completed only after the close plus a settle buffer,
# so a provider's in-progress daily bar is never stored as a close (spec §9).
US_SESSION_SETTLED = time(16, 30)

PE_YEARS = 5
CAPITAL_LIGHT_YEARS = 3


# --------------------------------------------------------------------------- #
# Coverage                                                                    #
# --------------------------------------------------------------------------- #
def is_fmp_covered(symbol: str) -> bool:
    """FMP Starter covers US listings only.

    US data symbols carry no exchange suffix (TASE uses ".TA") and are not
    indices ("^GSPC") or FX pairs ("USDILS=X").
    """
    s = (symbol or "").strip().upper()
    return bool(s) and "." not in s and not s.startswith("^") and "=" not in s


# --------------------------------------------------------------------------- #
# Helpers                                                                     #
# --------------------------------------------------------------------------- #
def _num(value: Any) -> Optional[float]:
    """Finite float or None (FMP sends null, strings or NaN-like values)."""
    if value is None or isinstance(value, bool):
        return None
    try:
        f = float(value)
    except (TypeError, ValueError):
        return None
    if f != f or f in (float("inf"), float("-inf")):
        return None
    return f


def _first(payload: Any) -> dict:
    """FMP stable endpoints return a list; take the single TTM row."""
    if isinstance(payload, list):
        return payload[0] if payload and isinstance(payload[0], dict) else {}
    return payload if isinstance(payload, dict) else {}


def _parse_date(value: Any) -> Optional[date]:
    if not value:
        return None
    try:
        return date.fromisoformat(str(value)[:10])
    except ValueError:
        return None


def _latest_annual(annual: Iterable[dict], years: int) -> list[dict]:
    """Most recent `years` fiscal-year rows, newest first, one row per date."""
    rows = [r for r in (annual or []) if isinstance(r, dict) and _parse_date(r.get("date"))]
    rows.sort(key=lambda r: _parse_date(r["date"]), reverse=True)
    seen, out = set(), []
    for r in rows:
        d = _parse_date(r["date"])
        if d in seen:
            continue
        seen.add(d)
        out.append(r)
    return out[:years]


# --------------------------------------------------------------------------- #
# Individual metrics                                                          #
# --------------------------------------------------------------------------- #
def roic_ttm_pct(key_metrics_ttm: Any) -> Optional[float]:
    """returnOnInvestedCapitalTTM (a ratio) as a percent. Never ROE (spec R1)."""
    v = _num(_first(key_metrics_ttm).get("returnOnInvestedCapitalTTM"))
    return None if v is None else round(v * 100, 4)


def pe_ttm(ratios_ttm: Any) -> Optional[float]:
    v = _num(_first(ratios_ttm).get("priceToEarningsRatioTTM"))
    return None if v is None else round(v, 4)


def pe_5y_avg(annual_ratios: Iterable[dict]) -> Optional[float]:
    """Mean annual P/E of the last 5 fiscal years, loss years excluded (spec R2).

    A loss year (P/E <= 0) is skipped, not replaced. Needs at least one
    profitable year in the window; otherwise unknown.
    """
    values = [
        v for v in (_num(r.get("priceToEarningsRatio")) for r in _latest_annual(annual_ratios, PE_YEARS))
        if v is not None and v > 0
    ]
    return round(fmean(values), 4) if values else None


@dataclass(frozen=True)
class CapitalLight:
    capex_to_revenue: Optional[float]   # ratio, 3y mean
    capex_to_ocf: Optional[float]       # ratio, 3y mean


def capital_light_3y(annual_ratios: Iterable[dict]) -> CapitalLight:
    """3-year mean CapEx/Revenue and CapEx/OCF from per-share annual ratios.

    Each ratio needs all 3 fiscal years with positive revenue / OCF;
    otherwise it is unknown (a partial window is not a 3-year mean).
    CapEx is taken as an absolute value (FMP signs it inconsistently).
    """
    rows = _latest_annual(annual_ratios, CAPITAL_LIGHT_YEARS)
    if len(rows) < CAPITAL_LIGHT_YEARS:
        return CapitalLight(None, None)

    to_rev, to_ocf = [], []
    for r in rows:
        capex = _num(r.get("capexPerShare"))
        rev = _num(r.get("revenuePerShare"))
        ocf = _num(r.get("operatingCashFlowPerShare"))
        if capex is not None and rev is not None and rev > 0:
            to_rev.append(abs(capex) / rev)
        if capex is not None and ocf is not None and ocf > 0:
            to_ocf.append(abs(capex) / ocf)

    def mean_if_full(values: list[float]) -> Optional[float]:
        return round(fmean(values), 6) if len(values) == CAPITAL_LIGHT_YEARS else None

    return CapitalLight(mean_if_full(to_rev), mean_if_full(to_ocf))


@dataclass(frozen=True)
class ReportDates:
    last_report: Optional[date]   # latest report with an actual EPS
    next_report: Optional[date]   # earliest report still without an actual EPS


def report_dates(earnings: Iterable[dict], today: date) -> ReportDates:
    last, nxt = None, None
    for r in earnings or []:
        if not isinstance(r, dict):
            continue
        d = _parse_date(r.get("date"))
        if d is None:
            continue
        if r.get("epsActual") is not None and d <= today:
            last = d if last is None or d > last else last
        elif r.get("epsActual") is None and d >= today:
            nxt = d if nxt is None or d < nxt else nxt
    return ReportDates(last, nxt)


# --------------------------------------------------------------------------- #
# Fundamentals row                                                            #
# --------------------------------------------------------------------------- #
@dataclass(frozen=True)
class AnnualMetrics:
    invested_capital: Optional[float]
    roic_pct: Optional[float]
    period_end: Optional[date]


def invested_capital_ttm(key_metrics_ttm: Any) -> Optional[float]:
    return _num(_first(key_metrics_ttm).get("investedCapitalTTM"))


def annual_metrics(key_metrics_annual: Any) -> AnnualMetrics:
    """Latest fiscal year from /stable/key-metrics?period=annual."""
    rows = _latest_annual(key_metrics_annual if isinstance(key_metrics_annual, list) else [key_metrics_annual], 1)
    if not rows:
        return AnnualMetrics(None, None, None)
    r = rows[0]
    roic = _num(r.get("returnOnInvestedCapital"))
    return AnnualMetrics(_num(r.get("investedCapital")),
                         None if roic is None else round(roic * 100, 4),
                         _parse_date(r.get("date")))


def classification(profile: Any) -> tuple[Optional[str], Optional[str]]:
    """(sector, industry) from /stable/profile (CR-006: the cap groups by industry)."""
    p = _first(profile)
    sector = (p.get("sector") or "").strip() or None
    industry = (p.get("industry") or "").strip() or None
    return sector, industry


SUSPECT_IC_GAP = "IC_TTM_VS_ANNUAL"
SUSPECT_ROIC_GAP = "ROIC_TTM_VS_ANNUAL"
SUSPECT_ROIC_JUMP = "ROIC_JUMP_WITHOUT_REPORT"


def data_suspect_reasons(
    *,
    ic_ttm: Optional[float],
    ic_annual: Optional[float],
    roic_ttm_pct: Optional[float],
    roic_annual_pct: Optional[float],
    prev_roic_ttm_pct: Optional[float],
    prev_last_report: Optional[str],
    last_report: Optional[str],
    ic_gap_pct: float = 50.0,
    roic_gap_pts: float = 10.0,
    roic_jump_pts: float = 5.0,
) -> list[str]:
    """CR-003 checks. A missing input never raises a flag (nothing to compare)."""
    reasons = []
    if ic_ttm is not None and ic_annual is not None and ic_annual > 0:
        if abs(ic_ttm - ic_annual) / ic_annual * 100 > ic_gap_pct:
            reasons.append(SUSPECT_IC_GAP)
    if roic_ttm_pct is not None and roic_annual_pct is not None:
        if abs(roic_ttm_pct - roic_annual_pct) > roic_gap_pts:
            reasons.append(SUSPECT_ROIC_GAP)
    if roic_ttm_pct is not None and prev_roic_ttm_pct is not None and last_report == prev_last_report:
        if abs(roic_ttm_pct - prev_roic_ttm_pct) > roic_jump_pts:
            reasons.append(SUSPECT_ROIC_JUMP)
    return reasons


REQUIRED_FIELDS = ("roic_ttm_pct", "pe_ttm", "pe_5y_avg", "capex_to_revenue_3y", "capex_to_ocf_3y")


def build_fundamentals_row(
    symbol: str,
    *,
    key_metrics_ttm: Any,
    ratios_ttm: Any,
    annual_ratios: Iterable[dict],
    earnings: Iterable[dict],
    today: date,
    key_metrics_annual: Any = None,
    profile: Any = None,
) -> dict:
    """One `fundamentals` table row. status OK only when every rule input is known."""
    annual = list(annual_ratios or [])
    cl = capital_light_3y(annual)
    rd = report_dates(earnings, today)
    am = annual_metrics(key_metrics_annual or [])
    sector, industry = classification(profile or [])
    row = {
        "symbol": symbol,
        "roic_ttm_pct": roic_ttm_pct(key_metrics_ttm),
        "pe_ttm": pe_ttm(ratios_ttm),
        "pe_5y_avg": pe_5y_avg(annual),
        "capex_to_revenue_3y": cl.capex_to_revenue,
        "capex_to_ocf_3y": cl.capex_to_ocf,
        "last_report_date": rd.last_report.isoformat() if rd.last_report else None,
        "next_report_date": rd.next_report.isoformat() if rd.next_report else None,
        "invested_capital_ttm": invested_capital_ttm(key_metrics_ttm),
        "invested_capital_annual": am.invested_capital,
        "roic_annual_pct": am.roic_pct,
        "annual_period_end": am.period_end.isoformat() if am.period_end else None,
        "sector": sector,
        "industry": industry,
    }
    missing = [f for f in REQUIRED_FIELDS if row[f] is None]
    row["status"] = "PARTIAL" if missing else "OK"
    row["status_detail"] = ("missing: " + ", ".join(missing)) if missing else None
    return row


def not_covered_row(symbol: str) -> dict:
    return {
        "symbol": symbol,
        "roic_ttm_pct": None, "pe_ttm": None, "pe_5y_avg": None,
        "capex_to_revenue_3y": None, "capex_to_ocf_3y": None,
        "last_report_date": None, "next_report_date": None,
        "invested_capital_ttm": None, "invested_capital_annual": None, "roic_annual_pct": None,
        "annual_period_end": None, "sector": None, "industry": None,
        "data_suspect": False, "suspect_reasons": None, "suspect_since": None,
        "status": "NOT_COVERED",
        "status_detail": "Data provider plan covers US listings only",
    }


# --------------------------------------------------------------------------- #
# Daily closes                                                                #
# --------------------------------------------------------------------------- #
def last_completed_us_session(now: datetime) -> date:
    """Most recent US weekday session that has fully closed (holidays ignored:
    on a holiday the provider simply returns no new bar)."""
    local = now.astimezone(US_TZ)
    d = local.date()
    if d.weekday() < 5 and local.time() >= US_SESSION_SETTLED:
        return d
    d -= timedelta(days=1)
    while d.weekday() >= 5:
        d -= timedelta(days=1)
    return d


def completed_closes(eod_rows: Iterable[dict], symbol: str, now: datetime) -> list[dict]:
    """`daily_closes` rows from an FMP EOD payload, completed sessions only.

    Drops bars after the last completed session (an in-progress day),
    non-positive / missing closes and duplicates. Oldest first.
    """
    cutoff = last_completed_us_session(now)
    by_date: dict[date, float] = {}
    for r in eod_rows or []:
        if not isinstance(r, dict):
            continue
        d = _parse_date(r.get("date"))
        close = _num(r.get("close"))
        if d is None or close is None or close <= 0 or d > cutoff:
            continue
        by_date[d] = close
    return [
        {"symbol": symbol, "session_date": d.isoformat(), "close": round(c, 6), "source": "FMP"}
        for d, c in sorted(by_date.items())
    ]
