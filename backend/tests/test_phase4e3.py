"""Phase 4e-3 backend layer: daily cash plan, its settings and the daily job.

The rules themselves are tested in SQL (database/tests/test_phase4e3.sql);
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
    OnboardingError, cash_plan, set_cash_settings,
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


def test_cash_plan_parameters():
    sb = _FakeRpc(data={"verdict": "WAIT_DEPOSIT"})
    assert run(cash_plan(sb, "user-1")) == {"verdict": "WAIT_DEPOSIT"}
    assert sb.calls == [("fn_cash_plan", {"p_user": "user-1"})]


def test_cash_settings_normalized_and_validated():
    sb = _FakeRpc(data={"schedule": "DAILY"})
    run(set_cash_settings(sb, " daily ", 11, 3))
    assert sb.calls == [("fn_set_cash_settings", {"p_schedule": "DAILY", "p_deposit_day": 11, "p_wait_days": 3,
                                                  "p_clear_deposit_day": False})]
    with pytest.raises(OnboardingError) as err:
        run(set_cash_settings(_FakeRpc(), "HOURLY"))
    assert err.value.status == 422


def test_cash_settings_database_range_error():
    with pytest.raises(OnboardingError) as err:
        run(set_cash_settings(_FakeRpc(error=_APIError("OUT_OF_RANGE: the deposit day must be between 1 and 28")), None, 31))
    assert err.value.status == 422
