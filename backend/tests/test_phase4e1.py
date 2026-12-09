"""Phase 4e-1 backend layer: Core exposure classes, sub-targets, preferred fund, routing.

The rules themselves are tested in SQL (database/tests/test_phase4e1.sql);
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
    OnboardingError, core_routing, parse_targets, set_core_targets, set_exposure, set_preferred_fund,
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


def test_parse_targets_text():
    assert parse_targets("US_EQUITY=65, intl_equity=25; BONDS=10%") == {"US_EQUITY": 65.0, "INTL_EQUITY": 25.0, "BONDS": 10.0}
    with pytest.raises(OnboardingError) as err:
        parse_targets("US_EQUITY 65")
    assert err.value.status == 422
    with pytest.raises(OnboardingError):
        parse_targets("BONDS=ten")


def test_core_targets_preset_and_custom_parameters():
    sb = _FakeRpc(data={"preset": "US_TILTED"})
    run(set_core_targets(sb, "us_tilted"))
    run(set_core_targets(sb, "CUSTOM", {"US_EQUITY": 65, "INTL_EQUITY": 25, "BONDS": 10}))
    assert sb.calls == [("fn_set_core_targets", {"p_preset": "US_TILTED", "p_targets": None}),
                        ("fn_set_core_targets", {"p_preset": "CUSTOM",
                                                 "p_targets": {"US_EQUITY": 65, "INTL_EQUITY": 25, "BONDS": 10}})]
    with pytest.raises(OnboardingError) as err:
        run(set_core_targets(_FakeRpc(), "AGGRESSIVE"))
    assert err.value.status == 422


@pytest.mark.parametrize("message, status", [
    ("TARGETS_SUM: the Core targets add up to 90, they must add up to exactly 100", 422),
    ("EXPOSURE_REQUIRED: classify SCHD first", 409),
    ("NOT_CORE: only a Core asset can receive Core money", 409),
    ("INVALID_BUCKET: use US_EQUITY, ...", 422),
])
def test_core_errors_map_to_http_status(message, status):
    with pytest.raises(OnboardingError) as err:
        run(set_preferred_fund(_FakeRpc(error=_APIError(message)), "asset-1"))
    assert err.value.status == status


def test_exposure_and_routing_parameters():
    sb = _FakeRpc(data={"route_ticker": "BND"})
    run(set_exposure(sb, "asset-1", "US_EQUITY", "US", "S&P 500"))
    assert run(core_routing(sb, "user-1")) == {"route_ticker": "BND"}
    assert sb.calls == [("fn_set_exposure", {"p_asset": "asset-1", "p_bucket": "US_EQUITY", "p_region": "US",
                                             "p_benchmark": "S&P 500"}),
                        ("fn_core_routing", {"p_user": "user-1"})]
