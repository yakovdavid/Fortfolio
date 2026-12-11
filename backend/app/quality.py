"""Phase 3b Quality rules - thin backend layer over the database engine.

All rule logic lives in SQL (07_phase3b_quality_rules.sql), the single
calculation engine, so the app, the jobs and the tests read the same truth:
  - ui_quality_value_zone   R2 gate check per Quality asset (RLS, per user)
  - fn_quality_daily_all    R3 daily job: peak, drawdown, step, post-earnings
  - fn_mark_quality_audit   close a pending audit (user JWT, own assets only)
"""
from __future__ import annotations

import asyncio
from typing import Any, Dict, List, Optional

from .supabase_client import get_supabase

OUTCOMES = ("THESIS_INTACT", "THESIS_BROKEN")

# Database error prefix -> HTTP status for the mark-audit endpoint.
AUDIT_ERRORS = {
    "NOT_AUTHENTICATED": 401,
    "ASSET_NOT_FOUND": 404,
    "NO_PENDING_AUDIT": 409,
    "INVALID_OUTCOME": 422,
}


class QualityError(Exception):
    def __init__(self, status: int, message: str) -> None:
        super().__init__(message)
        self.status = status
        self.message = message


async def _db(fn):
    return await asyncio.to_thread(fn)


def _error_message(err: Exception) -> str:
    return str(getattr(err, "message", None) or err)


async def run_daily_quality() -> List[Dict[str, Any]]:
    """Service role: advance every Quality holding by its new completed sessions."""
    sb = get_supabase()
    result = await _db(lambda: sb.rpc("fn_quality_daily_all").execute())
    return result.data or []


async def run_daily_cash_plans() -> Dict[str, Any]:
    """Service role: store today's cash plan (CR-011) for every user whose schedule is due."""
    sb = get_supabase()
    result = await _db(lambda: sb.rpc("fn_cash_plans_daily").execute())
    return result.data or {}


async def get_value_zone(sb_user, user_id: str) -> List[dict]:
    return await _db(lambda: (
        sb_user.table("ui_quality_value_zone").select("*").eq("user_id", user_id)
               .order("ticker").execute().data
    )) or []


async def get_audits(sb_user, user_id: str, asset_id: Optional[str] = None) -> List[dict]:
    def query():
        q = sb_user.table("quality_audits").select("*").eq("user_id", user_id)
        if asset_id:
            q = q.eq("asset_id", asset_id)
        return q.order("audited_at", desc=True).execute().data
    return await _db(query) or []


async def mark_audit(sb_user, asset_id: str, outcome: str, note: Optional[str]) -> Dict[str, Any]:
    if outcome not in OUTCOMES:
        raise QualityError(422, f"INVALID_OUTCOME: outcome must be one of {', '.join(OUTCOMES)}")
    try:
        result = await _db(lambda: sb_user.rpc(
            "fn_mark_quality_audit",
            {"p_asset": asset_id, "p_outcome": outcome, "p_note": note},
        ).execute())
    except Exception as err:   # postgrest APIError carries the database message
        message = _error_message(err)
        for prefix, status in AUDIT_ERRORS.items():
            if message.startswith(prefix):
                raise QualityError(status, message) from None
        raise
    return result.data
