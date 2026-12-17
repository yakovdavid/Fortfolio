"""Phase 4g (CR-013) backend layer: the earnings window is an accepted rule setting.

The rule itself is tested in database/tests/test_phase4g.sql.
"""
import asyncio
import types

import pytest

from app.onboarding import RULE_SETTINGS, OnboardingError, set_rule_setting


class _Fake:
    def __init__(self):
        self.calls = []

    def rpc(self, name, params):
        self.calls.append((name, params))
        return self

    def execute(self):
        return types.SimpleNamespace(data={"applied": True})


def test_earnings_window_is_a_rule_setting():
    assert "EARNINGS_WINDOW_SESSIONS" in RULE_SETTINGS


def test_earnings_window_reaches_the_database():
    sb = _Fake()
    asyncio.run(set_rule_setting(sb, "EARNINGS_WINDOW_SESSIONS", 10, False))
    assert sb.calls and sb.calls[0][0] == "fn_set_rule_setting"
    assert sb.calls[0][1]["p_setting"] == "EARNINGS_WINDOW_SESSIONS"


def test_unknown_setting_rejected_before_the_database():
    sb = _Fake()
    with pytest.raises(OnboardingError):
        asyncio.run(set_rule_setting(sb, "EARNINGS_WINDOW", 10, False))
    assert sb.calls == []
