"""Phase 3a daily market-data jobs: FMP fundamentals + completed daily closes.

Both jobs are idempotent and safe to call every scheduler cycle:
  - fundamentals: refreshed at most once per UTC day per symbol (force= overrides).
  - daily closes: fetched only when a newer completed session should exist;
    upserts on (symbol, session_date), so re-runs never duplicate.
Writes use the service-role client (global reference tables, spec §11).
"""
from __future__ import annotations

import asyncio
import logging
from datetime import date, datetime, timedelta, timezone
from typing import Any, Dict, List, Optional

from .config import get_settings
from .fmp import FMPError, FMPNotConfigured, fmp
from .fundamentals import (
    build_fundamentals_row,
    data_suspect_reasons,
    completed_closes,
    is_fmp_covered,
    last_completed_us_session,
    not_covered_row,
)
from .moat import WINDOW_YEARS, compute_moat_evidence, not_covered_evidence
from .quality import run_daily_cash_plans, run_daily_quality
from .supabase_client import get_supabase

logger = logging.getLogger("fortfolio.market_sync")

UPSERT_CHUNK = 500
# Assets whose rules read fundamentals (Quality gates / degradation).
FUNDAMENTALS_ASSET_TYPES = ("STOCK",)


def _utcnow() -> datetime:
    return datetime.now(timezone.utc)


async def _db(fn):
    return await asyncio.to_thread(fn)


class MarketSync:
    def __init__(self) -> None:
        # symbol -> expected session already checked (avoids refetching on holidays)
        self._closes_checked: Dict[str, date] = {}

    # ------------------------------------------------------------------ #
    async def _active_assets(self, sb) -> List[dict]:
        return await _db(lambda: (
            sb.table("portfolio_assets")
              .select("data_symbol,asset_type")
              .eq("is_active", True)
              .execute().data
        )) or []

    # ------------------------------------------------------------------ #
    # Fundamentals                                                       #
    # ------------------------------------------------------------------ #
    async def sync_fundamentals(self, force: bool = False, symbols: Optional[List[str]] = None) -> Dict[str, Any]:
        sb = get_supabase()
        report: Dict[str, Any] = {"updated": [], "skipped_fresh": [], "not_covered": [], "failed": [],
                                  "started_at": _utcnow().isoformat()}
        if symbols is None:
            assets = await self._active_assets(sb)
            symbols = sorted({a["data_symbol"] for a in assets if a.get("asset_type") in FUNDAMENTALS_ASSET_TYPES})
        if not symbols:
            report["finished_at"] = _utcnow().isoformat()
            return report

        today_utc = _utcnow().date()
        existing = await _db(lambda: (
            sb.table("fundamentals")
              .select("symbol,fetched_at,status,roic_ttm_pct,last_report_date,data_suspect,suspect_reasons,suspect_since")
              .in_("symbol", symbols).execute().data
        )) or []
        previous = {r["symbol"]: r for r in existing}
        settings = get_settings()
        events: List[dict] = []
        fresh = {
            r["symbol"] for r in existing
            if r.get("status") in ("OK", "PARTIAL", "NOT_COVERED")
            and str(r.get("fetched_at", ""))[:10] == today_utc.isoformat()
        }

        rows: List[dict] = []
        evidence: List[dict] = []
        for symbol in symbols:
            if not force and symbol in fresh:
                report["skipped_fresh"].append(symbol)
                continue
            if not is_fmp_covered(symbol):
                rows.append(not_covered_row(symbol))
                evidence.append(not_covered_evidence(symbol))
                report["not_covered"].append(symbol)
                continue
            try:
                km, rt, annual, earn, km_annual, profile = await asyncio.gather(
                    fmp.key_metrics_ttm(symbol),
                    fmp.ratios_ttm(symbol),
                    fmp.ratios_annual(symbol, limit=WINDOW_YEARS),
                    fmp.earnings(symbol),
                    fmp.key_metrics_annual(symbol, limit=WINDOW_YEARS),
                    fmp.profile(symbol),
                )
            except FMPNotConfigured:
                raise
            except FMPError as err:
                # Keep the last good row: values and fetched_at stay as they were.
                logger.error("Fundamentals fetch failed for %s: %s", symbol, err)
                report["failed"].append({"symbol": symbol, "error": str(err)})
                continue
            row = build_fundamentals_row(
                symbol, key_metrics_ttm=km, ratios_ttm=rt,
                annual_ratios=annual or [], earnings=earn or [], today=today_utc,
                key_metrics_annual=km_annual or [], profile=profile or [],
            )
            prev = previous.get(symbol) or {}
            reasons = data_suspect_reasons(
                ic_ttm=row["invested_capital_ttm"], ic_annual=row["invested_capital_annual"],
                roic_ttm_pct=row["roic_ttm_pct"], roic_annual_pct=row["roic_annual_pct"],
                prev_roic_ttm_pct=prev.get("roic_ttm_pct"),
                prev_last_report=prev.get("last_report_date"), last_report=row["last_report_date"],
                ic_gap_pct=settings.suspect_ic_gap_pct, roic_gap_pts=settings.suspect_roic_gap_pts,
                roic_jump_pts=settings.suspect_roic_jump_pts,
            )
            was_suspect = bool(prev.get("data_suspect"))
            row["data_suspect"] = bool(reasons)
            row["suspect_reasons"] = reasons or None
            row["suspect_since"] = (prev.get("suspect_since") if was_suspect and reasons else
                                    (_utcnow().isoformat() if reasons else None))
            if reasons and (not was_suspect or sorted(reasons) != sorted(prev.get("suspect_reasons") or [])):
                events.append({"symbol": symbol, "kind": "SUSPECT", "reasons": reasons, "details": {
                    k: row[k] for k in ("roic_ttm_pct", "roic_annual_pct", "invested_capital_ttm",
                                        "invested_capital_annual", "annual_period_end", "last_report_date")}
                    | {"prev_roic_ttm_pct": prev.get("roic_ttm_pct")}})
            elif was_suspect and not reasons:
                events.append({"symbol": symbol, "kind": "CLEARED", "reasons": None,
                               "details": {"roic_ttm_pct": row["roic_ttm_pct"]}})
            if reasons:
                report.setdefault("data_suspect", []).append({"symbol": symbol, "reasons": reasons})
            rows.append(row)
            report["updated"].append({"symbol": symbol, "status": row["status"]})
            evidence.append(await self._moat_evidence(symbol, km_annual, annual))

        if rows:
            now_iso = _utcnow().isoformat()
            for r in rows:
                r["fetched_at"] = now_iso
                r["source"] = "FMP"
            await _db(lambda: sb.table("fundamentals").upsert(rows, on_conflict="symbol").execute())
        if events:
            await _db(lambda: sb.table("fundamentals_events").insert(events).execute())
        if evidence:
            report["moat_evidence"] = await self._store_moat_evidence(sb, evidence)

        report["finished_at"] = _utcnow().isoformat()
        return report

    # ------------------------------------------------------------------ #
    # Moat evidence (phase 4c) - evidence only, never the rating (R1)    #
    # ------------------------------------------------------------------ #
    async def _moat_evidence(self, symbol: str, km_annual: Any, ratios_annual: Any) -> dict:
        """Evidence from payloads already fetched + one income-statement call.

        A failed income-statement call only drops the revenue indicator
        (evidence PARTIAL); it never fails the fundamentals refresh.
        """
        try:
            income = await fmp.income_statement_annual(symbol, limit=WINDOW_YEARS)
        except FMPNotConfigured:
            raise
        except FMPError as err:
            logger.warning("Income statement fetch failed for %s: %s", symbol, err)
            income = []
        return compute_moat_evidence(symbol, key_metrics_annual=km_annual or [],
                                     ratios_annual=ratios_annual or [], income_annual=income or [])

    async def _store_moat_evidence(self, sb, evidence: List[dict]) -> Dict[str, Any]:
        now_iso = _utcnow().isoformat()
        for e in evidence:
            e["fetched_at"] = now_iso
            e["source"] = "FMP"
        try:
            await _db(lambda: sb.table("moat_evidence").upsert(evidence, on_conflict="symbol").execute())
        except Exception as err:   # e.g. migration 17 not applied yet: fundamentals must still sync
            logger.warning("Moat evidence not stored: %s", err)
            return {"stored": 0, "error": str(err)[:200]}
        return {"stored": len(evidence)}

    async def preview_moat(self, symbols: List[str]) -> List[dict]:
        """Compute evidence live from FMP without writing anything (dry run / candidate check)."""
        out: List[dict] = []
        for symbol in symbols:
            if not is_fmp_covered(symbol):
                out.append(not_covered_evidence(symbol))
                continue
            try:
                km_annual, ratios_annual = await asyncio.gather(
                    fmp.key_metrics_annual(symbol, limit=WINDOW_YEARS),
                    fmp.ratios_annual(symbol, limit=WINDOW_YEARS))
                out.append(await self._moat_evidence(symbol, km_annual, ratios_annual))
            except FMPNotConfigured:
                raise
            except FMPError as err:
                out.append({"symbol": symbol, "status": "ERROR", "error": str(err)})
        return out

    # ------------------------------------------------------------------ #
    # Daily closes                                                       #
    # ------------------------------------------------------------------ #
    async def sync_daily_closes(self, force: bool = False, symbols: Optional[List[str]] = None) -> Dict[str, Any]:
        sb = get_supabase()
        settings = get_settings()
        now = _utcnow()
        expected = last_completed_us_session(now)
        report: Dict[str, Any] = {"expected_session": expected.isoformat(), "inserted": {},
                                  "up_to_date": [], "not_covered": [], "failed": [],
                                  "started_at": now.isoformat()}
        if symbols is None:
            assets = await self._active_assets(sb)
            symbols = sorted({a["data_symbol"] for a in assets})
        if not symbols:
            report["finished_at"] = _utcnow().isoformat()
            return report

        stats = await _db(lambda: (
            sb.table("symbol_price_stats").select("symbol,last_session_date").in_("symbol", symbols).execute().data
        )) or []
        last_by_symbol = {r["symbol"]: date.fromisoformat(r["last_session_date"])
                          for r in stats if r.get("last_session_date")}

        for symbol in symbols:
            if not is_fmp_covered(symbol):
                report["not_covered"].append(symbol)
                continue
            last = last_by_symbol.get(symbol)
            if not force and (
                (last is not None and last >= expected) or self._closes_checked.get(symbol) == expected
            ):
                report["up_to_date"].append(symbol)
                continue
            start = (last + timedelta(days=1)) if (last and not force) else (
                now.date() - timedelta(days=settings.closes_history_days))
            try:
                payload = await fmp.eod_full(symbol, start, expected)
            except FMPNotConfigured:
                raise
            except FMPError as err:
                logger.error("Daily closes fetch failed for %s: %s", symbol, err)
                report["failed"].append({"symbol": symbol, "error": str(err)})
                continue
            rows = completed_closes(payload or [], symbol, now)
            for i in range(0, len(rows), UPSERT_CHUNK):
                chunk = rows[i:i + UPSERT_CHUNK]
                await _db(lambda chunk=chunk: (
                    sb.table("daily_closes").upsert(chunk, on_conflict="symbol,session_date").execute()
                ))
            self._closes_checked[symbol] = expected
            report["inserted"][symbol] = len(rows)

        report["finished_at"] = _utcnow().isoformat()
        return report

    # ------------------------------------------------------------------ #
    async def run_daily(self) -> Dict[str, Any]:
        """Scheduler entry point: both jobs, self-guarded. No-op without a key."""
        if not get_settings().fmp_api_key:
            return {"skipped": "FMP_API_KEY not set"}
        closes = await self.sync_daily_closes()
        fundamentals = await self.sync_fundamentals()
        # Quality rules run after the data they read (self-guarded per session in SQL).
        quality = await run_daily_quality()
        # The cash plan reads the Quality state, so it runs last (one stored plan per user per day).
        cash_plans = await run_daily_cash_plans()
        return {"closes": closes, "fundamentals": fundamentals, "quality": quality, "cash_plans": cash_plans}

    # ------------------------------------------------------------------ #
    async def get_symbol_data(self, symbol: str) -> Dict[str, Any]:
        sb = get_supabase()
        fund = await _db(lambda: sb.table("fundamentals").select("*").eq("symbol", symbol).execute().data)
        stats = await _db(lambda: sb.table("symbol_price_stats").select("*").eq("symbol", symbol).execute().data)
        return {"symbol": symbol, "fundamentals": fund[0] if fund else None,
                "price_stats": stats[0] if stats else None}


market_sync = MarketSync()
