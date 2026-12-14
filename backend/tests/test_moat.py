"""Phase 4c - Moat Evidence scoring (pure, no network).

Vectors use real FMP annual values (verified 2026-12-13): INTU ROIC, MA operating
margins, FICO revenue. The suggestion is evidence only - never the rating (R1).
"""
from app.moat import compute_moat_evidence, not_covered_evidence, suggestion_for

YEARS = list(range(2026, 2016, -1))   # newest first, 10 fiscal years

INTU_ROIC = [0.1597, 0.1483, 0.1202, 0.1040, 0.0846, 0.1560, 0.2058, 0.3514, 0.3779, 0.4622]
MA_MARGIN = [0.5763, 0.5532, 0.5581, 0.5515, 0.5339, 0.5281, 0.5724, 0.4871, 0.5299, 0.5346]
FICO_REVENUE = [2534873000, 1990869000, 1717526000, 1513557000, 1377270000,
                1316536000, 1294562000, 1160083000, 1032475000, 932169000]


def km(roics):
    return [{"date": f"{y}-12-31", "returnOnInvestedCapital": r} for y, r in zip(YEARS, roics)]


def ratios(margins, fcf_ni=None):
    rows = []
    for i, (y, m) in enumerate(zip(YEARS, margins)):
        row = {"date": f"{y}-12-31", "operatingProfitMargin": m}
        if fcf_ni is not None:
            row["freeCashFlowPerShare"], row["netIncomePerShare"] = fcf_ni[i]
        rows.append(row)
    return rows


def income(revenues):
    return [{"date": f"{y}-12-31", "revenue": r} for y, r in zip(YEARS, revenues)]


def test_suggestion_bands():
    assert [suggestion_for(s) for s in (10, 8, 7, 5, 4, 0)] == ["WIDE", "WIDE", "NARROW", "NARROW", "NONE", "NONE"]


def test_strong_compounder_is_wide():
    ev = compute_moat_evidence("X", key_metrics_annual=km([0.40] * 10),
                               ratios_annual=ratios(MA_MARGIN, [(1.1, 1.0)] * 10),
                               income_annual=income(FICO_REVENUE))
    assert ev["status"] == "OK"
    assert ev["points"] == {"roic_persistence": 3, "roic_trend": 1, "margin_level": 2,
                            "margin_stability": 1, "revenue_consistency": 2, "cash_conversion": 1}
    assert ev["score"] == 10 and ev["suggested_moat"] == "WIDE"
    assert ev["revenue_up_years"] == 9 and ev["revenue_years_compared"] == 9


def test_intu_roic_history():
    ev = compute_moat_evidence("INTU", key_metrics_annual=km(INTU_ROIC), ratios_annual=[], income_annual=[])
    assert ev["roic_years_above_15"] == 6           # 2026, 2021, 2020, 2019, 2018, 2017
    assert ev["points"]["roic_persistence"] == 2     # 60%
    assert ev["roic_3y_avg_pct"] == 14.27
    assert ev["roic_window_avg_pct"] == 21.7
    assert ev["points"]["roic_trend"] == 0           # 14.27 < 80% of 21.70
    assert ev["roic_min_pct"] == 8.46
    assert ev["roic_by_year"]["2022"] == 8.46
    # margins / revenue / cash missing -> 0 points, listed, status PARTIAL but a suggestion exists
    assert ev["status"] == "PARTIAL"
    assert set(ev["missing"]) == {"margin_level", "margin_stability", "revenue_consistency", "cash_conversion"}
    assert ev["score"] == 2 and ev["suggested_moat"] == "NONE"


def test_ma_margins_stable_and_high():
    ev = compute_moat_evidence("MA", key_metrics_annual=km([0.45] * 10), ratios_annual=ratios(MA_MARGIN),
                               income_annual=[])
    assert ev["op_margin_5y_avg_pct"] == 55.46       # last 5 fiscal years only
    assert ev["op_margin_5y_std_pts"] <= 3
    assert ev["points"]["margin_level"] == 2 and ev["points"]["margin_stability"] == 1


def test_margin_steps_and_instability():
    ev = compute_moat_evidence("Y", key_metrics_annual=km([0.10] * 10),
                               ratios_annual=ratios([0.13, 0.05, 0.20, 0.10, 0.17] + [0.1] * 5), income_annual=[])
    assert ev["op_margin_5y_avg_pct"] == 13.0
    assert ev["points"]["margin_level"] == 1 and ev["points"]["margin_stability"] == 0
    assert ev["points"]["roic_persistence"] == 0


def test_revenue_steps():
    falling_twice = [10, 9, 8.5, 8, 7, 7.2, 5, 5.5, 4, 3.8]          # newest first: 2 declines in 9 pairs
    ev = compute_moat_evidence("Z", key_metrics_annual=km([0.2] * 10), ratios_annual=[],
                               income_annual=income(falling_twice))
    assert ev["revenue_up_years"] == 7 and ev["points"]["revenue_consistency"] == 1
    choppy = [10, 9, 10, 9, 10, 9, 10, 9, 10, 9]
    ev = compute_moat_evidence("Z", key_metrics_annual=km([0.2] * 10), ratios_annual=[], income_annual=income(choppy))
    assert ev["points"]["revenue_consistency"] == 0


def test_cash_conversion_skips_loss_years_and_needs_three():
    rows = ratios([0.3] * 10, [(0.95, 1.0), (0.5, -1.0), (0.9, 1.0), (1.0, 1.0), (None, 1.0)] + [(1, 1)] * 5)
    ev = compute_moat_evidence("C", key_metrics_annual=km([0.2] * 10), ratios_annual=rows, income_annual=[])
    assert ev["fcf_conversion_5y_pct"] == 95.0       # (95 + 90 + 100) / 3, loss and null years skipped
    assert ev["points"]["cash_conversion"] == 1
    rows = ratios([0.3] * 10, [(1, 1), (1, -1), (1, -1), (None, 1), (1, 0)] + [(1, 1)] * 5)
    ev = compute_moat_evidence("C", key_metrics_annual=km([0.2] * 10), ratios_annual=rows, income_annual=[])
    assert ev["fcf_conversion_5y_pct"] is None and "cash_conversion" in ev["missing"]


def test_insufficient_history_gives_no_suggestion():
    ev = compute_moat_evidence("NEW", key_metrics_annual=km([0.5] * 4), ratios_annual=ratios([0.5] * 4),
                               income_annual=income([4, 3, 2, 1]))
    assert ev["status"] == "INSUFFICIENT_DATA" and ev["suggested_moat"] is None
    assert ev["years_used"] == 4


def test_unknown_values_never_pass():
    rows = [{"date": "2026-12-31", "returnOnInvestedCapital": None}, {"date": "bad"}, "junk"]
    ev = compute_moat_evidence("Q", key_metrics_annual=rows, ratios_annual=None, income_annual={"x": 1})
    assert ev["score"] == 0 and ev["suggested_moat"] is None and ev["status"] == "INSUFFICIENT_DATA"
    assert ev["roic_years_above_15"] is None


def test_negative_roic_window_has_no_trend_point():
    ev = compute_moat_evidence("L", key_metrics_annual=km([-0.05] * 10), ratios_annual=[], income_annual=[])
    assert ev["points"]["roic_trend"] == 0 and "roic_trend" in ev["missing"]


def test_duplicate_dates_counted_once():
    rows = km([0.2] * 10) + [{"date": "2026-12-31", "returnOnInvestedCapital": 0.01}]
    ev = compute_moat_evidence("D", key_metrics_annual=rows, ratios_annual=[], income_annual=[])
    assert ev["years_used"] == 10 and ev["roic_years_above_15"] == 10


def test_not_covered():
    ev = not_covered_evidence("5127527.TA")
    assert ev["status"] == "NOT_COVERED" and ev["suggested_moat"] is None


# ---- ROIC gates (approved 2026-12-14, from the first real run) ----------------
from app.moat import gated_suggestion  # noqa: E402

FULL = {"margin_level": 2, "margin_stability": 1, "revenue_consistency": 2, "cash_conversion": 1}


def test_gate_wide_needs_persistent_roic():
    # INTU 2026-12-14: 6/10 years -> persistence 2, trend 0, score 8 -> capped NARROW
    assert gated_suggestion(8, {**FULL, "roic_persistence": 2, "roic_trend": 0}) == ("NARROW", "ROIC_NOT_PERSISTENT")


def test_gate_wide_needs_trend():
    # ACN: 10/10 years but ROIC 31.8% -> 16.4%, score 8 -> NARROW
    assert gated_suggestion(8, {**FULL, "roic_persistence": 3, "roic_trend": 0, "margin_level": 1}) == ("NARROW", "ROIC_TREND_DOWN")


def test_gate_no_roic_evidence_is_none():
    # ECL: ROIC never >= 15%, score 5 -> NONE
    assert gated_suggestion(5, {"roic_persistence": 0, "roic_trend": 1, "margin_level": 1, "margin_stability": 1,
                                "revenue_consistency": 1, "cash_conversion": 1}) == ("NONE", "ROIC_RARELY_ABOVE_15")


def test_gate_leaves_clean_cases_alone():
    assert gated_suggestion(10, {**FULL, "roic_persistence": 3, "roic_trend": 1}) == ("WIDE", None)
    assert gated_suggestion(6, {"roic_persistence": 1, "roic_trend": 1}) == ("NARROW", None)
    assert gated_suggestion(3, {"roic_persistence": 0}) == ("NONE", None)


def test_intu_real_run_end_to_end():
    ev = compute_moat_evidence("INTU", key_metrics_annual=km(INTU_ROIC),
                               ratios_annual=ratios([0.24] * 10, [(1.8, 1.0)] * 10),
                               income_annual=income(FICO_REVENUE))
    assert ev["score"] == 8 and ev["suggested_moat"] == "NARROW" and ev["cap_reason"] == "ROIC_NOT_PERSISTENT"
