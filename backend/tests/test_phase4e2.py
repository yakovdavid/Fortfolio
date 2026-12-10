"""Phase 4e-2 backend layer: deep-discount entry review and its thresholds.

The rules themselves are tested in SQL (database/tests/test_phase4e2.sql);
here: input validation, parameters sent to the database, error mapping.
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
_stub = types.ModuleType("app.supabase_client")
_stub.get_supabase = lambda: None
sys.modules.setdefault("app.supabase_client", _stub)
try:
    import pydantic_settings  # noqa: F401
except ImportError:
    _cfg = types.ModuleType("app.config")
    _cfg.get_settings = lambda: types.SimpleNamespace(market_data_ttl_minutes=15, quote_concurrency=4,
                                                      yahoo_max_retries=1)
    sys.modules.setdefault("app.config", _cfg)

from app.onboarding import (  # noqa: E402
    OnboardingError, mark_entry_review, set_rule_setting,
)


class _APIError(Exception):
    def __init__(self, message):
        super().__init__(message)
        self.message = message


class _FakeRpc:
    def __init__(self, error=None, data=None):
        self.error, self.data, self.calls = error, data, []

    def rpc(self, name, params):
        self.calls.append((name, params))
        return self

    def execute(self):
        if self.error:
            raise self.error
        return types.SimpleNamespace(data=self.data)


def run(coro):
    return asyncio.run(coro)


def test_entry_review_parameters():
    sb = _FakeRpc(data={"outcome": "PASSED"})
    run(mark_entry_review(sb, "asset-1", " AI-disruption fear ", "narrow", True, "same thesis"))
    assert sb.calls == [("fn_mark_entry_review", {"p_asset": "asset-1", "p_cause": "AI-disruption fear", "p_moat": "NARROW",
                                                  "p_roic_checked": True, "p_note": "same thesis"})]


def test_entry_review_validated_before_the_database():
    for args in (("", "WIDE", True), ("cause", "STRONG", True)):
        sb = _FakeRpc()
        with pytest.raises(OnboardingError) as err:
            run(mark_entry_review(sb, "asset-1", *args))
        assert err.value.status == 422 and sb.calls == []


def test_entry_review_database_errors():
    with pytest.raises(OnboardingError) as err:
        run(mark_entry_review(_FakeRpc(error=_APIError("ROIC_TREND_REQUIRED: check the ROIC trend")), "a", "x", "WIDE", False))
    assert err.value.status == 422
    with pytest.raises(OnboardingError) as err:
        run(mark_entry_review(_FakeRpc(error=_APIError("NOTHING_TO_REVIEW: NORM is not a deep-discount candidate")), "a", "x", "WIDE", True))
    assert err.value.status == 409


def test_deep_discount_thresholds_are_rule_settings():
    sb = _FakeRpc(data={"applied": True})
    run(set_rule_setting(sb, "deep_drawdown_pct", 45))
    run(set_rule_setting(sb, "DEEP_Z_THRESHOLD", -2.5))
    assert [c[1]["p_setting"] for c in sb.calls] == ["DEEP_DRAWDOWN_PCT", "DEEP_Z_THRESHOLD"]
