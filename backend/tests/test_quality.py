"""Phase 3b backend layer: mark-audit validation and database error mapping.

The rule logic itself is tested in SQL (database/tests/test_phase3b.sql).
"""
import asyncio
import sys
import types

import pytest

# Keep the test independent of the supabase package / network.
_stub = types.ModuleType("app.supabase_client")
_stub.get_supabase = lambda: None
sys.modules.setdefault("app.supabase_client", _stub)

from app.quality import QualityError, mark_audit  # noqa: E402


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


def test_invalid_outcome_rejected_before_database():
    fake = _FakeRpc()
    with pytest.raises(QualityError) as exc:
        run(mark_audit(fake, "a1", "MAYBE", None))
    assert exc.value.status == 422 and fake.calls == []


def test_success_passes_parameters():
    fake = _FakeRpc(data={"outcome": "THESIS_INTACT", "next_audit_level": 501.5})
    out = run(mark_audit(fake, "a1", "THESIS_INTACT", "dip"))
    assert out["next_audit_level"] == 501.5
    assert fake.calls == [("fn_mark_quality_audit",
                           {"p_asset": "a1", "p_outcome": "THESIS_INTACT", "p_note": "dip"})]


@pytest.mark.parametrize("message,status", [
    ("NO_PENDING_AUDIT: this asset has no FUNDAMENTAL_AUDIT_REQUIRED to close", 409),
    ("ASSET_NOT_FOUND: no such asset in your portfolio", 404),
    ("NOT_AUTHENTICATED: sign in to mark an audit", 401),
])
def test_database_errors_map_to_http(message, status):
    with pytest.raises(QualityError) as exc:
        run(mark_audit(_FakeRpc(error=_APIError(message)), "a1", "THESIS_BROKEN", None))
    assert exc.value.status == status and exc.value.message == message


def test_unknown_database_error_propagates():
    with pytest.raises(_APIError):
        run(mark_audit(_FakeRpc(error=_APIError("connection lost")), "a1", "THESIS_INTACT", None))
