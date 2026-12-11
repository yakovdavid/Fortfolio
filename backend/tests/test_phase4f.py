"""Phase 4f backend layer: recording broker events in the ledger.

The rules themselves are tested in SQL (database/tests/test_phase4f.sql);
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
    OnboardingError, record_entry,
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


def test_entry_sends_only_given_fields():
    sb = _FakeRpc(data={"type": "BUY"})
    run(record_entry(sb, {"type": "buy", "ticker": "BND", "units": 32, "price": 71.25, "fee": 7.5,
                          "memo": None, "override": "", "date": None}))
    assert sb.calls == [("fn_record_entry", {"p_type": "BUY", "p_ticker": "BND", "p_units": 32, "p_price": 71.25,
                                             "p_fee": 7.5})]


def test_exchange_parameters():
    sb = _FakeRpc(data={"type": "EXCHANGE"})
    run(record_entry(sb, {"type": "EXCHANGE", "amount": 9000, "currency": "ILS", "to_currency": "USD", "received": 2744}))
    assert sb.calls[0][1] == {"p_type": "EXCHANGE", "p_amount": 9000, "p_currency": "ILS", "p_to_currency": "USD",
                              "p_received": 2744}


def test_unknown_type_rejected_before_the_database():
    sb = _FakeRpc()
    with pytest.raises(OnboardingError) as err:
        run(record_entry(sb, {"type": "GIFT", "amount": 1}))
    assert err.value.status == 422 and sb.calls == []


@pytest.mark.parametrize("message, status", [
    ("ZERO_MARGIN_VIOLATION: transaction requires 1800 USD but only 1599 USD is available", 409),
    ("RULE_VIOLATION: SECTOR_LOCK - this BUY breaks the constitution", 409),
    ("NO_GHOST_ASSETS_VIOLATION: attempting to sell 200 units", 409),
    ("INVALID_EXCHANGE: give the amount received", 422),
])
def test_rule_errors_map_to_http_status(message, status):
    with pytest.raises(OnboardingError) as err:
        run(record_entry(_FakeRpc(error=_APIError(message)), {"type": "BUY", "ticker": "X", "units": 1, "price": 1}))
    assert err.value.status == status and err.value.message == message
