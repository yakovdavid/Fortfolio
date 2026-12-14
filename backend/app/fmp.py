"""Financial Modeling Prep (FMP) client - fetch only, no business logic.

Plan: FMP Starter (US listings only). Live prices stay on Yahoo (market_data.py);
FMP supplies fundamentals and completed daily closes.

Security: the API key travels as a query parameter (FMP's documented scheme),
so URLs are never logged or put into error messages, and the httpx request
logger is silenced.
"""
from __future__ import annotations

import asyncio
import logging
from datetime import date
from typing import Any, Optional

import httpx

from .config import get_settings

logger = logging.getLogger("fortfolio.fmp")
logging.getLogger("httpx").setLevel(logging.WARNING)   # would log full URLs incl. apikey

RETRY_STATUS = {429, 500, 502, 503, 504}


class FMPError(Exception):
    """FMP request failed. Message carries the endpoint path only - never the key."""


class FMPNotConfigured(FMPError):
    pass


class FMPClient:
    def __init__(self) -> None:
        self._semaphore: Optional[asyncio.Semaphore] = None
        self._client: Optional[httpx.AsyncClient] = None

    def _ensure(self) -> httpx.AsyncClient:
        settings = get_settings()
        if not settings.fmp_api_key:
            raise FMPNotConfigured("FMP_API_KEY is not set in backend/.env")
        if self._client is None:
            self._client = httpx.AsyncClient(base_url=settings.fmp_base_url, timeout=20.0)
            self._semaphore = asyncio.Semaphore(settings.fmp_concurrency)
        return self._client

    async def aclose(self) -> None:
        if self._client is not None:
            await self._client.aclose()
            self._client = None

    async def _get(self, path: str, **params: Any) -> Any:
        client = self._ensure()
        settings = get_settings()
        query = {k: v for k, v in params.items() if v is not None}
        query["apikey"] = settings.fmp_api_key
        attempts = max(1, settings.fmp_max_retries)
        for attempt in range(1, attempts + 1):
            try:
                async with self._semaphore:
                    resp = await client.get(path, params=query)
            except httpx.HTTPError as err:
                status, detail = None, type(err).__name__
            else:
                if resp.status_code == 200:
                    try:
                        data = resp.json()
                    except ValueError:
                        raise FMPError(f"{path}: invalid JSON") from None
                    # FMP reports plan/limit problems as 200 + {"Error Message": ...}
                    if isinstance(data, dict) and ("Error Message" in data or "error" in data):
                        raise FMPError(f"{path}: provider error")
                    return data
                status, detail = resp.status_code, f"HTTP {resp.status_code}"
                if status not in RETRY_STATUS:
                    raise FMPError(f"{path}: {detail}")
            if attempt < attempts:
                await asyncio.sleep(2 ** (attempt - 1))
        raise FMPError(f"{path}: {detail} after {attempts} attempts")

    # ---- Endpoints (all verified against the Starter plan) ---------------- #
    async def key_metrics_ttm(self, symbol: str) -> Any:
        return await self._get("/key-metrics-ttm", symbol=symbol)

    async def ratios_ttm(self, symbol: str) -> Any:
        return await self._get("/ratios-ttm", symbol=symbol)

    async def ratios_annual(self, symbol: str, limit: int = 5) -> Any:
        return await self._get("/ratios", symbol=symbol, period="annual", limit=limit)

    async def key_metrics_annual(self, symbol: str, limit: int = 1) -> Any:
        return await self._get("/key-metrics", symbol=symbol, period="annual", limit=limit)

    async def income_statement_annual(self, symbol: str, limit: int = 10) -> Any:
        return await self._get("/income-statement", symbol=symbol, period="annual", limit=limit)

    async def profile(self, symbol: str) -> Any:
        return await self._get("/profile", symbol=symbol)

    async def earnings(self, symbol: str) -> Any:
        return await self._get("/earnings", symbol=symbol)

    async def eod_full(self, symbol: str, date_from: date, date_to: Optional[date] = None) -> Any:
        return await self._get(
            "/historical-price-eod/full",
            symbol=symbol,
            **{"from": date_from.isoformat(), "to": date_to.isoformat() if date_to else None},
        )


fmp = FMPClient()
