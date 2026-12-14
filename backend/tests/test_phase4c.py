"""Phase 4c backend layer: Moat Evidence storage, preview and the user's rating.

Scoring is tested in tests/test_moat.py, the rules in database/tests/test_phase4c.sql;
here: parameters sent to the database, validation, and that evidence problems
never break the fundamentals refresh.
"""
import asyncio
import sys
import types

import pytest

for _name in ("httpx", "yfinance"):
    try:
        __import__(_name)
    except ImportError:
        sys.modules[_name] = types.ModuleType(_name)
if not hasattr(sys.modules["httpx"], "AsyncClient"):
    sys.modules["httpx"].AsyncClient = object
    sys.modules["httpx"].HTTPError = Exception
_stub = types.ModuleType("app.supabase_client")
_stub.get_supabase = lambda: None
sys.modules.setdefault("app.supabase_client", _stub)
try:
    import pydantic_settings  # noqa: F401
except ImportError:
    _cfg = types.ModuleType("app.config")
    _cfg.get_settings = lambda: types.SimpleNamespace(market_data_ttl_minutes=15, quote_concurrency=4,
                                                      yahoo_max_retries=1, fmp_api_key="k")
    sys.modules.setdefault("app.config", _cfg)

from app import market_sync as ms  # noqa: E402
from app.fmp import FMPError  # noqa: E402
from app.onboarding import OnboardingError, confirm_moat, moat_evidence  # noqa: E402


class _APIError(Exception):
    def __init__(self, message):
        super().__init__(message)
        self.message = message


class _Fake:
    """Minimal chainable stand-in for the supabase client."""
    def __init__(self, error=None, data=None):
        self.error, self.data, self.calls = error, data, []

    def rpc(self, name, params):
        self.calls.append(("rpc", name, params))
        return self

    def table(self, name):
        self.calls.append(("table", name))
        return self

    def __getattr__(self, name):      # select / eq / order / upsert ...
        def chain(*args, **kwargs):
            self.calls.append((name, args, kwargs))
            return self
        return chain

    def execute(self):
        if self.error:
            raise self.error
        return types.SimpleNamespace(data=self.data)


def run(coro):
    return asyncio.run(coro)


def test_confirm_moat_parameters():
    sb = _Fake(data={"agrees": True})
    run(confirm_moat(sb, "asset-1", " narrow ", "  network effect  "))
    assert sb.calls == [("rpc", "fn_confirm_moat", {"p_asset": "asset-1", "p_moat": "NARROW",
                                                    "p_note": "network effect"})]
    sb = _Fake(data={})
    run(confirm_moat(sb, "asset-1", "WIDE", "   "))
    assert sb.calls[0][2]["p_note"] is None


@pytest.mark.parametrize("moat", ["UNRATED", "", None, "wide-ish"])
def test_confirm_moat_rejects_non_ratings(moat):
    sb = _Fake()
    with pytest.raises(OnboardingError) as err:
        run(confirm_moat(sb, "asset-1", moat))
    assert err.value.status == 422 and sb.calls == []


def test_confirm_moat_error_mapping():
    with pytest.raises(OnboardingError) as err:
        run(confirm_moat(_Fake(error=_APIError("NOT_A_STOCK: VOO: a Moat is rated for individual stocks only")),
                         "a", "WIDE"))
    assert err.value.status == 409
    with pytest.raises(OnboardingError) as err:
        run(confirm_moat(_Fake(error=_APIError("ASSET_NOT_FOUND: no such asset")), "a", "WIDE"))
    assert err.value.status == 404


def test_moat_evidence_filters_by_user_and_ticker():
    sb = _Fake(data=[{"ticker": "MA"}])
    assert run(moat_evidence(sb, "user-1", " ma ")) == [{"ticker": "MA"}]
    eqs = [c[1] for c in sb.calls if c[0] == "eq"]
    assert eqs == [("user_id", "user-1"), ("ticker", "MA")]
    assert ("table", "ui_moat_evidence") in sb.calls


KM = [{"date": f"{y}-12-31", "returnOnInvestedCapital": 0.3} for y in range(2026, 2016, -1)]
RATIOS = [{"date": f"{y}-12-31", "operatingProfitMargin": 0.3, "freeCashFlowPerShare": 1, "netIncomePerShare": 1}
          for y in range(2026, 2016, -1)]


def test_income_failure_only_drops_revenue(monkeypatch):
    async def boom(symbol, limit=10):
        raise FMPError("/income-statement: HTTP 429 after 3 attempts")
    monkeypatch.setattr(ms.fmp, "income_statement_annual", boom)
    ev = run(ms.MarketSync()._moat_evidence("MA", KM, RATIOS))
    assert ev["status"] == "PARTIAL" and ev["missing"] == ["revenue_consistency"]
    assert ev["score"] == 8 and ev["suggested_moat"] == "WIDE"


def test_store_evidence_never_breaks_the_refresh():
    sb = _Fake(error=_APIError('relation "moat_evidence" does not exist'))
    result = run(ms.MarketSync()._store_moat_evidence(sb, [{"symbol": "MA"}]))
    assert result["stored"] == 0 and "does not exist" in result["error"]
    sb = _Fake(data=[])
    rows = [{"symbol": "MA"}]
    assert run(ms.MarketSync()._store_moat_evidence(sb, rows)) == {"stored": 1}
    assert rows[0]["source"] == "FMP" and rows[0]["fetched_at"]
    assert any(c[0] == "upsert" and c[2] == {"on_conflict": "symbol"} for c in sb.calls)


def test_preview_writes_nothing_and_skips_tase(monkeypatch):
    calls = []

    async def km(symbol, limit=1):
        calls.append(("km", symbol, limit))
        return KM

    async def ratios(symbol, limit=5):
        calls.append(("ratios", symbol, limit))
        return RATIOS

    async def income(symbol, limit=10):
        calls.append(("income", symbol, limit))
        return [{"date": f"{y}-12-31", "revenue": 100 + y} for y in range(2026, 2016, -1)]

    monkeypatch.setattr(ms.fmp, "key_metrics_annual", km)
    monkeypatch.setattr(ms.fmp, "ratios_annual", ratios)
    monkeypatch.setattr(ms.fmp, "income_statement_annual", income)
    monkeypatch.setattr(ms, "get_supabase", lambda: pytest.fail("preview must not touch the database"))
    out = run(ms.MarketSync().preview_moat(["MA", "5127527.TA"]))
    assert out[0]["symbol"] == "MA" and out[0]["score"] == 10 and out[0]["suggested_moat"] == "WIDE"
    assert out[1]["status"] == "NOT_COVERED"
    assert sorted(calls) == [("income", "MA", 10), ("km", "MA", 10), ("ratios", "MA", 10)]
