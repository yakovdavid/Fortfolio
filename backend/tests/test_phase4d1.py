"""Phase 4d-1: Israeli fund page parsing + quote routing (CR-007) and the
fundamentals data checks (CR-003) / industry (CR-006 data). No network."""
import asyncio
import sys
import types
from datetime import date

import pytest

# Keep these tests independent of optional network packages.
for _name in ("httpx", "yfinance"):
    try:
        __import__(_name)
    except ImportError:
        sys.modules[_name] = types.ModuleType(_name)

try:
    import pydantic_settings  # noqa: F401
except ImportError:  # sandbox without the backend dependencies: minimal settings stub
    _cfg = types.ModuleType("app.config")
    _cfg.get_settings = lambda: types.SimpleNamespace(market_data_ttl_minutes=15, quote_concurrency=4,
                                                      yahoo_max_retries=1)
    sys.modules["app.config"] = _cfg

from app import market_data as md                             # noqa: E402
from app.fundamentals import (                                # noqa: E402
    SUSPECT_IC_GAP, SUSPECT_ROIC_GAP, SUSPECT_ROIC_JUMP,
    annual_metrics, build_fundamentals_row, classification, data_suspect_reasons, invested_capital_ttm,
)
from app.tase_funds import (                                  # noqa: E402
    NotAMutualFundError, UnsupportedFundCurrencyError, fund_number, parse_fund_page,
)

FUND_PAGE = """<html><head><meta charset="utf-8"></head><body>
<div class="top-area-cube"><div class="label">מחיר קנייה</div><div class="num">255.10</div></div>
<div class="top-area-cube"><div class="label">מחיר פדיון</div><div class="num">251.31</div></div>
<dl>
  <dt>מטבע</dt><dd>ש"ח</dd>
  <dt>טווח 52 שבועות</dt><dd><div class="num">266.08</div><div class="num">201.40</div></dd>
</dl></body></html>""".encode("utf-8")


# --------------------------------------------------------------------------- #
# CR-007: fund page                                                           #
# --------------------------------------------------------------------------- #
def test_fund_number_only_for_7_digit_tase():
    assert fund_number("5127527.TA") == "5127527"
    assert fund_number("5127527.ta") == "5127527"
    assert fund_number("MA") is None
    assert fund_number("1081124") is None          # no .TA suffix
    assert fund_number("12345.TA") is None


def test_parse_redemption_price_not_buy_price():
    price, high = parse_fund_page(FUND_PAGE, "5127527")
    assert price == 251.31                          # agorot, redemption (not the 255.10 buy price)
    assert high == 266.08                           # max of the two range cells (RTL order)


def test_page_without_redemption_price_is_not_a_fund():
    with pytest.raises(NotAMutualFundError):
        parse_fund_page(b"<html><body><div class='label'>other</div></body></html>", "1081124")


def test_non_ils_fund_rejected():
    page = FUND_PAGE.replace('ש"ח'.encode("utf-8"), "דולר".encode("utf-8"))
    with pytest.raises(UnsupportedFundCurrencyError):
        parse_fund_page(page, "5127527")


def test_missing_range_is_optional():
    page = b'<div class="label">\xd7\x9e\xd7\x97\xd7\x99\xd7\xa8 \xd7\xa4\xd7\x93\xd7\x99\xd7\x95\xd7\x9f</div><div class="num">1,234.5</div>'
    assert parse_fund_page(page, "5127527") == (1234.5, None)


# --------------------------------------------------------------------------- #
# CR-007: routing (Bizportal first for funds, Yahoo otherwise)                #
# --------------------------------------------------------------------------- #
def _service(monkeypatch, *, fund=None, fund_error=None, yahoo_price=100.0):
    calls = []

    async def fake_fund(number):
        calls.append(("bizportal", number))
        if fund_error:
            raise fund_error
        return fund

    def fake_yahoo(symbol):
        calls.append(("yahoo", symbol))
        return md.Quote(symbol=symbol, price=yahoo_price, high_52w=None, currency="ILA", fetched_at="t")

    monkeypatch.setattr(md, "fetch_fund_price", fake_fund)
    monkeypatch.setattr(md, "_fetch_quote_sync", fake_yahoo)
    return md.MarketDataService(), calls


def test_fund_priced_from_bizportal(monkeypatch):
    svc, calls = _service(monkeypatch, fund=(251.31, 266.08))
    q = asyncio.run(svc.get_quote("5127527.TA"))
    assert (q.price, q.high_52w, q.source, q.currency) == (251.31, 266.08, "BIZPORTAL", "ILA")
    assert calls == [("bizportal", "5127527")]


def test_tase_stock_falls_back_to_yahoo(monkeypatch):
    svc, calls = _service(monkeypatch, fund_error=NotAMutualFundError("redirected"))
    q = asyncio.run(svc.get_quote("1081124.TA"))
    assert q.source == "MARKET" and calls == [("bizportal", "1081124"), ("yahoo", "1081124.TA")]


def test_us_symbol_never_hits_bizportal(monkeypatch):
    svc, calls = _service(monkeypatch)
    asyncio.run(svc.get_quote("MA"))
    assert calls == [("yahoo", "MA")]


def test_bizportal_down_tries_yahoo(monkeypatch):
    svc, calls = _service(monkeypatch, fund_error=RuntimeError("timeout"))
    q = asyncio.run(svc.get_quote("5127527.TA"))
    assert q.source == "MARKET" and calls[-1] == ("yahoo", "5127527.TA")


# --------------------------------------------------------------------------- #
# CR-003: data checks (verified FMP fields, 2026-12-04)                       #
# --------------------------------------------------------------------------- #
DE_TTM = [{"investedCapitalTTM": 12294000000, "returnOnInvestedCapitalTTM": 0.07622877390344603}]
DE_ANNUAL = [{"date": "2026-11-01", "investedCapital": 12294000000, "returnOnInvestedCapital": 0.07632590613126836}]
MA_TTM = [{"investedCapitalTTM": 19434000000, "returnOnInvestedCapitalTTM": 0.48295873565349895}]
MA_ANNUAL = [{"date": "2025-12-31", "investedCapital": 18213000000, "returnOnInvestedCapital": 0.47365023772612}]


def _reasons(**kw):
    base = dict(ic_ttm=None, ic_annual=None, roic_ttm_pct=None, roic_annual_pct=None,
                prev_roic_ttm_pct=None, prev_last_report=None, last_report=None)
    base.update(kw)
    return data_suspect_reasons(**base)


def test_annual_and_ttm_fields():
    am = annual_metrics(DE_ANNUAL)
    assert (am.invested_capital, am.roic_pct, am.period_end) == (12294000000, pytest.approx(7.6326, abs=1e-4), date(2026, 11, 1))
    assert invested_capital_ttm(DE_TTM) == 12294000000
    assert annual_metrics([]).invested_capital is None


def test_de_2026_11_27_is_suspect():
    # FMP 2026-11-27: TTM IC 4.8B vs annual 64.1B, ROIC TTM 22.1% vs annual 7.1%
    assert _reasons(ic_ttm=4.8e9, ic_annual=64.1e9, roic_ttm_pct=22.1, roic_annual_pct=7.1) == [SUSPECT_IC_GAP, SUSPECT_ROIC_GAP]


def test_current_values_pass():
    # DE after its FY2026 report and MA today: consistent
    assert _reasons(ic_ttm=12294000000, ic_annual=12294000000, roic_ttm_pct=7.6229, roic_annual_pct=7.6326) == []
    assert _reasons(ic_ttm=19434000000, ic_annual=18213000000, roic_ttm_pct=48.296, roic_annual_pct=47.365) == []


def test_roic_jump_without_report():
    assert _reasons(roic_ttm_pct=13.0, prev_roic_ttm_pct=7.62,
                    prev_last_report="2026-11-25", last_report="2026-11-25") == [SUSPECT_ROIC_JUMP]
    # Same move after a new report is expected
    assert _reasons(roic_ttm_pct=13.0, prev_roic_ttm_pct=7.62,
                    prev_last_report="2026-08-14", last_report="2026-11-25") == []


def test_edge_thresholds_and_missing_inputs():
    assert _reasons(ic_ttm=150, ic_annual=100) == []                # exactly 50% is not above 50%
    assert _reasons(ic_ttm=150.1, ic_annual=100) == [SUSPECT_IC_GAP]
    assert _reasons(ic_ttm=1, ic_annual=0) == []                    # no valid annual base -> no flag
    assert _reasons(roic_ttm_pct=20.0) == []                        # nothing to compare


def test_industry_from_profile():
    assert classification([{"sector": "Technology", "industry": "Software - Application"}]) == \
        ("Technology", "Software - Application")
    assert classification([{"sector": "", "industry": None}]) == (None, None)


def test_row_carries_new_fields():
    row = build_fundamentals_row("MA", key_metrics_ttm=MA_TTM, ratios_ttm=[], annual_ratios=[], earnings=[],
                                 today=date(2026, 12, 4), key_metrics_annual=MA_ANNUAL,
                                 profile=[{"sector": "Financial Services", "industry": "Financial - Credit Services"}])
    assert row["invested_capital_annual"] == 18213000000 and row["annual_period_end"] == "2025-12-31"
    assert row["industry"] == "Financial - Credit Services" and row["roic_annual_pct"] == pytest.approx(47.365, abs=1e-3)
