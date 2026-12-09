"""Phase 4d-2 backend layer: rule settings, industry override and rule reviews.

The rules themselves are tested in SQL (database/tests/test_phase4d2.sql);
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
    OnboardingError, mark_rule_review, set_industry_group, set_rule_setting,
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


def test_rule_setting_sends_normalized_name_and_confirm_flag():
    sb = _FakeRpc(data={"applied": False, "requires_confirmation": True})
    result = run(set_rule_setting(sb, " industry_cap_pct ", 45, confirm=False))
    assert result["requires_confirmation"] is True
    assert sb.calls == [("fn_set_rule_setting", {"p_setting": "INDUSTRY_CAP_PCT", "p_value": 45, "p_confirm": False})]


def test_unknown_rule_setting_is_rejected_before_the_database():
    sb = _FakeRpc()
    with pytest.raises(OnboardingError) as err:
        run(set_rule_setting(sb, "SINGLE_STOCK_CAP", 10))
    assert err.value.status == 422 and sb.calls == []


@pytest.mark.parametrize("message, status", [
    ("OUT_OF_RANGE: the industry cap must be between 25% and 60% of the layer", 422),
    ("NOT_A_STOCK: the industry cap applies to single stocks only", 409),
    ("NOTE_REQUIRED: write what you checked", 422),
    ("NOTHING_TO_REVIEW: MA is not near its ROIC floor", 409),
])
def test_database_errors_map_to_http_status(message, status):
    sb = _FakeRpc(error=_APIError(message))
    with pytest.raises(OnboardingError) as err:
        run(set_rule_setting(sb, "INDUSTRY_CAP_PCT", 30))
    assert err.value.status == status and err.value.message == message


def test_industry_override_empty_clears():
    sb = _FakeRpc(data={"changed": True})
    run(set_industry_group(sb, "asset-1", None))
    assert sb.calls == [("fn_set_industry_group", {"p_asset": "asset-1", "p_group": ""})]


def test_review_kind_validated_and_normalized():
    sb = _FakeRpc(data={"kind": "BORDERLINE"})
    run(mark_rule_review(sb, "asset-1", "borderline", "Annual ROIC 15.97%, thesis intact"))
    assert sb.calls[0] == ("fn_mark_rule_review",
                           {"p_asset": "asset-1", "p_kind": "BORDERLINE", "p_note": "Annual ROIC 15.97%, thesis intact"})
    with pytest.raises(OnboardingError) as err:
        run(mark_rule_review(_FakeRpc(), "asset-1", "AUDIT", "x"))
    assert err.value.status == 422
