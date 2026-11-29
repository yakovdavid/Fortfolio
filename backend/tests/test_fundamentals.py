"""Phase 3a: pure fundamentals / daily-close computations.

Fixtures are trimmed copies of real FMP Starter responses (verified 2026-11-29):
ZTS annual ratios FY2021-FY2025, CNI key-metrics-ttm, FICO ratios-ttm,
FICO earnings and FICO EOD bars.
"""
from datetime import date, datetime, timezone

import pytest

from app.fundamentals import (
    build_fundamentals_row,
    capital_light_3y,
    completed_closes,
    is_fmp_covered,
    last_completed_us_session,
    not_covered_row,
    pe_5y_avg,
    pe_ttm,
    report_dates,
    roic_ttm_pct,
)

# --- ZTS /stable/ratios?period=annual&limit=5 (only the fields we read) ---
ZTS_ANNUAL = [
    {"date": "2025-12-31", "fiscalYear": "2025", "priceToEarningsRatio": 20.865671641791042,
     "revenuePerShare": 21.348854305964917, "operatingCashFlowPerShare": 6.5487559844218985,
     "capexPerShare": 1.4004054636108811},
    {"date": "2024-12-31", "fiscalYear": "2024", "priceToEarningsRatio": 29.786106032906766,
     "revenuePerShare": 20.378687802730074, "operatingCashFlowPerShare": 6.501541171290181,
     "capexPerShare": 1.4420959929546455},
    {"date": "2023-12-31", "fiscalYear": "2023", "priceToEarningsRatio": 38.85236220472441,
     "revenuePerShare": 18.526710207905076, "operatingCashFlowPerShare": 5.102217827621798,
     "capexPerShare": 1.5872602846660249},
    {"date": "2022-12-31", "fiscalYear": "2022", "priceToEarningsRatio": 32.49445676274945,
     "revenuePerShare": 17.232149902642618, "operatingCashFlowPerShare": 4.077706759140184,
     "capexPerShare": 1.2497574063055166},
    {"date": "2021-12-31", "fiscalYear": "2021", "priceToEarningsRatio": 56.883449883449885,
     "revenuePerShare": 16.393027903564473, "operatingCashFlowPerShare": 4.665351176773171,
     "capexPerShare": 1.0055908320473577},
]
CNI_KEY_METRICS_TTM = [{"symbol": "CNI", "returnOnInvestedCapitalTTM": 0.08888}]
FICO_RATIOS_TTM = [{"symbol": "FICO", "priceToEarningsRatioTTM": 19.418}]
FICO_EARNINGS = [
    {"symbol": "FICO", "date": "2027-01-27", "epsActual": None},
    {"symbol": "FICO", "date": "2026-11-04", "epsActual": 11.1},
]
FICO_EOD = [  # newest first, as FMP returns it
    {"symbol": "FICO", "date": "2026-11-27", "close": 708.57},
    {"symbol": "FICO", "date": "2026-11-25", "close": 699.81},
    {"symbol": "FICO", "date": "2026-11-24", "close": 703.33},
    {"symbol": "FICO", "date": "2026-11-23", "close": 723.35},
    {"symbol": "FICO", "date": "2026-11-20", "close": 694.31},
]


# --------------------------------------------------------------------------- #
def test_coverage_us_only():
    assert is_fmp_covered("ZTS")
    assert is_fmp_covered("fico")
    assert not is_fmp_covered("5127527.TA")
    assert not is_fmp_covered("^GSPC")
    assert not is_fmp_covered("USDILS=X")
    assert not is_fmp_covered("")


def test_roic_is_roic_not_roe():
    # CNI: ROIC 8.89% (its ROE was 22.3% - the Pipeline bug this replaces)
    assert roic_ttm_pct(CNI_KEY_METRICS_TTM) == pytest.approx(8.888)
    assert roic_ttm_pct([]) is None
    assert roic_ttm_pct([{"returnOnInvestedCapitalTTM": None}]) is None


def test_pe_ttm():
    assert pe_ttm(FICO_RATIOS_TTM) == pytest.approx(19.418)
    assert pe_ttm([{"priceToEarningsRatioTTM": "n/a"}]) is None


def test_pe_5y_avg_zts():
    assert pe_5y_avg(ZTS_ANNUAL) == pytest.approx(35.7764, abs=1e-3)


def test_pe_5y_avg_excludes_loss_years_and_order():
    rows = [dict(r) for r in reversed(ZTS_ANNUAL)]          # oldest first - must not matter
    rows[0]["priceToEarningsRatio"] = -12.0                 # FY2021 loss year
    expected = (20.865671641791042 + 29.786106032906766 + 38.85236220472441 + 32.49445676274945) / 4
    assert pe_5y_avg(rows) == pytest.approx(expected, abs=1e-4)


def test_pe_5y_avg_uses_only_last_five_years():
    older = {"date": "2020-12-31", "priceToEarningsRatio": 1000.0}
    assert pe_5y_avg(ZTS_ANNUAL + [older]) == pytest.approx(35.7764, abs=1e-3)


def test_pe_5y_avg_all_losses_unknown():
    assert pe_5y_avg([{"date": "2025-12-31", "priceToEarningsRatio": -3}]) is None


def test_capital_light_zts():
    cl = capital_light_3y(ZTS_ANNUAL)
    assert cl.capex_to_revenue == pytest.approx(0.0740, abs=5e-4)   # 7.4% -> fails 5% gate
    assert cl.capex_to_ocf == pytest.approx(0.2489, abs=5e-4)       # 24.9% -> fails 20% gate


def test_capital_light_needs_three_full_years():
    assert capital_light_3y(ZTS_ANNUAL[:2]).capex_to_revenue is None
    broken = [dict(r) for r in ZTS_ANNUAL[:3]]
    broken[1]["operatingCashFlowPerShare"] = -0.5           # negative OCF year
    cl = capital_light_3y(broken)
    assert cl.capex_to_ocf is None
    assert cl.capex_to_revenue is not None


def test_capital_light_negative_capex_sign():
    rows = [dict(r, capexPerShare=-r["capexPerShare"]) for r in ZTS_ANNUAL]
    assert capital_light_3y(rows).capex_to_revenue == pytest.approx(0.0740, abs=5e-4)


def test_report_dates_fico():
    rd = report_dates(FICO_EARNINGS, today=date(2026, 11, 29))
    assert rd.last_report == date(2026, 11, 4)
    assert rd.next_report == date(2027, 1, 27)


def test_fundamentals_row_status():
    ok = build_fundamentals_row(
        "ZTS", key_metrics_ttm=CNI_KEY_METRICS_TTM, ratios_ttm=FICO_RATIOS_TTM,
        annual_ratios=ZTS_ANNUAL, earnings=FICO_EARNINGS, today=date(2026, 11, 29),
    )
    assert ok["status"] == "OK" and ok["status_detail"] is None
    assert ok["last_report_date"] == "2026-11-04"

    partial = build_fundamentals_row(
        "ZTS", key_metrics_ttm=[], ratios_ttm=FICO_RATIOS_TTM,
        annual_ratios=ZTS_ANNUAL[:2], earnings=[], today=date(2026, 11, 29),
    )
    assert partial["status"] == "PARTIAL"
    assert "roic_ttm_pct" in partial["status_detail"]
    assert "capex_to_revenue_3y" in partial["status_detail"]


def test_not_covered_row():
    row = not_covered_row("5127527.TA")
    assert row["status"] == "NOT_COVERED" and row["roic_ttm_pct"] is None


# --------------------------------------------------------------------------- #
# Completed sessions (spec §9: an in-progress session is never a close)       #
# --------------------------------------------------------------------------- #
def _utc(y, m, d, hh, mm):
    return datetime(y, m, d, hh, mm, tzinfo=timezone.utc)


def test_last_completed_session():
    # Fri 2026-11-27 15:00 ET (20:00 UTC), still trading -> previous weekday.
    # (Thu 11-26 is Thanksgiving; holidays are ignored - FMP just has no bar for it.)
    assert last_completed_us_session(_utc(2026, 11, 27, 20, 0)) == date(2026, 11, 26)
    # Fri 16:45 ET (21:45 UTC) -> Friday itself
    assert last_completed_us_session(_utc(2026, 11, 27, 21, 45)) == date(2026, 11, 27)
    # Sunday -> Friday
    assert last_completed_us_session(_utc(2026, 11, 29, 12, 0)) == date(2026, 11, 27)
    # Monday morning -> previous Friday
    assert last_completed_us_session(_utc(2026, 11, 30, 14, 0)) == date(2026, 11, 27)


def test_completed_closes_drops_in_progress_bar():
    bars = [{"symbol": "FICO", "date": "2026-11-30", "close": 712.0}] + FICO_EOD
    rows = completed_closes(bars, "FICO", now=_utc(2026, 11, 30, 18, 0))  # Mon 13:00 ET
    dates = [r["session_date"] for r in rows]
    assert "2026-11-30" not in dates
    assert dates == sorted(dates)                     # oldest first
    assert rows[-1] == {"symbol": "FICO", "session_date": "2026-11-27", "close": 708.57, "source": "FMP"}


def test_completed_closes_after_settle_keeps_today():
    bars = [{"symbol": "FICO", "date": "2026-11-30", "close": 712.0}] + FICO_EOD
    rows = completed_closes(bars, "FICO", now=_utc(2026, 11, 30, 22, 0))  # Mon 17:00 ET
    assert rows[-1]["session_date"] == "2026-11-30"


def test_completed_closes_filters_bad_rows():
    bars = FICO_EOD + [
        {"date": "2026-11-19", "close": 0},
        {"date": "2026-11-18", "close": None},
        {"date": "bad", "close": 5},
        {"date": "2026-11-20", "close": 694.31},       # duplicate
    ]
    rows = completed_closes(bars, "FICO", now=_utc(2026, 11, 29, 12, 0))
    assert len(rows) == 5
