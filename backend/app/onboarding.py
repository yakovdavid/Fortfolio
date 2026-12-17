"""Phase 4a: templates, settings, import / export - thin backend layer.

Business rules live in SQL (08_phase4a_templates_onboarding.sql). The backend
parses files, enriches the preview with live market data, and calls the
database as the signed-in user (RLS) - except for global market data
(fx_rates, fundamentals, daily closes), which the service role writes.
"""
from __future__ import annotations

import asyncio
import logging
from datetime import datetime, timezone
from typing import Any, Dict, List, Optional

from .config import get_settings
from .fundamentals import is_fmp_covered
from .market_data import market_data
from .supabase_client import get_supabase
from .transfer_files import ParsedFile, parse_upload

logger = logging.getLogger("fortfolio.onboarding")

TEMPLATES = ("TACTICAL_MOMENTUM", "HYPER_QUALITY", "ABSOLUTE_PASSIVE")
SETTINGS_FIELDS = ("base_currency", "operational_cash_buffer", "operational_cash_buffer_currency",
                   "credit_line_amount", "credit_line_currency", "single_stock_cap_pct",
                   "overweight_tolerance_pct", "max_fee_erosion_pct", "drift_threshold_pct",
                   "market_data_ttl_minutes")
FEE_MARKETS = ("US", "TASE", "OTHER")

# Database error prefix -> HTTP status
DB_ERRORS = {"NOT_AUTHENTICATED": 401, "TEMPLATE_REQUIRED": 409, "INVALID_TEMPLATE": 422,
             "ASSET_NOT_FOUND": 404, "NOT_HELD": 409, "INVALID_DATE": 422,
             "NOT_A_FUND": 409, "INVALID_PRICE": 422, "AUTOMATIC_PRICE_NEWER": 409,
             "OUT_OF_RANGE": 422, "INVALID_SETTING": 422, "NOT_A_STOCK": 409, "INVALID_GROUP": 422,
             "INVALID_KIND": 422, "NOTE_REQUIRED": 422, "NOTHING_TO_REVIEW": 409,
             "INVALID_BUCKET": 422, "INVALID_REGION": 422, "INVALID_BENCHMARK": 422, "INVALID_PRESET": 422,
             "TARGETS_REQUIRED": 422, "INVALID_TARGET": 422, "TARGETS_SUM": 422, "NOT_CORE": 409,
             "EXPOSURE_REQUIRED": 409, "NO_TARGET_FOR_BUCKET": 409,
             "CAUSE_REQUIRED": 422, "INVALID_MOAT": 422, "ROIC_TREND_REQUIRED": 422,
             "INVALID_SCHEDULE": 422, "INVALID_TYPE": 422, "INVALID_AMOUNT": 422, "INVALID_CURRENCY": 422,
             "INVALID_UNITS": 422, "INVALID_FEE": 422, "INVALID_EXCHANGE": 422, "INVALID_RECONCILIATION": 422,
             "ZERO_MARGIN_VIOLATION": 409, "NO_GHOST_ASSETS_VIOLATION": 409, "RULE_VIOLATION": 409}
RULE_SETTINGS = ("INDUSTRY_CAP_PCT", "BORDERLINE_BAND_PTS", "DEEP_Z_THRESHOLD", "DEEP_DRAWDOWN_PCT",
                 "EARNINGS_WINDOW_SESSIONS")
ENTRY_MOATS = ("WIDE", "NARROW", "NONE")
CASH_SCHEDULES = ("OFF", "DAILY", "WEEKLY")
ENTRY_TYPES = ("DEPOSIT", "WITHDRAWAL", "EXCHANGE", "BUY", "SELL", "DIVIDEND", "RECONCILIATION")
ENTRY_FIELDS = ("amount", "currency", "ticker", "units", "price", "fee", "date", "memo", "override",
                "to_currency", "received", "direction", "category")
REVIEW_KINDS = ("BORDERLINE", "DATA_SUSPECT")
CORE_BUCKETS = ("US_EQUITY", "INTL_EQUITY", "BONDS", "HOME_EQUITY", "LOCAL_BONDS")
CORE_PRESETS = ("GLOBAL_THREE_FUND", "US_TILTED", "EQUITY_ONLY", "CAUTIOUS", "CUSTOM")


class OnboardingError(Exception):
    def __init__(self, status: int, message: str, body: Any = None) -> None:
        super().__init__(message)
        self.status, self.message, self.body = status, message, body


async def _db(fn):
    return await asyncio.to_thread(fn)


def _raise_db(err: Exception):
    message = str(getattr(err, "message", None) or err)
    for prefix, status in DB_ERRORS.items():
        if message.startswith(prefix):
            raise OnboardingError(status, message) from None
    raise OnboardingError(400, message) from None


async def _rpc(sb, name: str, params: Optional[dict] = None):
    try:
        result = await _db(lambda: sb.rpc(name, params or {}).execute())
    except Exception as err:
        _raise_db(err)
    return result.data


# --------------------------------------------------------------------------- #
# Template / settings / status                                                #
# --------------------------------------------------------------------------- #
async def apply_template(sb_user, template: str) -> dict:
    if template not in TEMPLATES:
        raise OnboardingError(422, f"INVALID_TEMPLATE: choose one of {', '.join(TEMPLATES)}")
    return await _rpc(sb_user, "fn_apply_template", {"p_template": template})


async def get_settings_bundle(sb_user, user_id: str) -> dict:
    settings = await _db(lambda: sb_user.table("user_settings").select("*").eq("user_id", user_id).execute().data)
    fees = await _db(lambda: sb_user.table("fee_schedules").select("*").eq("user_id", user_id).execute().data)
    return {"settings": settings[0] if settings else None, "fees": fees or []}


async def update_settings(sb_user, user_id: str, changes: Dict[str, Any]) -> dict:
    unknown = sorted(set(changes) - set(SETTINGS_FIELDS))
    if unknown:
        raise OnboardingError(422, f"Not editable here: {', '.join(unknown)}")
    if not changes:
        raise OnboardingError(422, "Nothing to update")
    try:
        await _db(lambda: sb_user.table("user_settings").update(changes).eq("user_id", user_id).execute())
    except Exception as err:
        _raise_db(err)
    return await get_settings_bundle(sb_user, user_id)


async def upsert_fees(sb_user, user_id: str, fees: List[Dict[str, Any]]) -> dict:
    rows = []
    for f in fees:
        market = str(f.get("market", "")).upper()
        if market not in FEE_MARKETS:
            raise OnboardingError(422, f"market must be one of {', '.join(FEE_MARKETS)}")
        rows.append({"user_id": user_id, "market": market,
                     "fixed_fee": f.get("fixed_fee", 0), "rate_pct": f.get("rate_pct", 0),
                     "min_fee": f.get("min_fee", 0), "fee_currency": str(f.get("fee_currency", "")).upper()})
    try:
        await _db(lambda: sb_user.table("fee_schedules").upsert(rows, on_conflict="user_id,market").execute())
    except Exception as err:
        _raise_db(err)
    return await get_settings_bundle(sb_user, user_id)


async def onboarding_status(sb_user) -> dict:
    return await _rpc(sb_user, "fn_onboarding_status")


async def portfolio_review(sb_user, user_id: str) -> dict:
    return await _rpc(sb_user, "fn_portfolio_review", {"p_user": user_id})


# --------------------------------------------------------------------------- #
# Import                                                                      #
# --------------------------------------------------------------------------- #
def _data_symbol(h: dict) -> str:
    return f"{h['ticker']}.TA" if h.get("exchange") == "TASE" else h["ticker"]


async def _enrich_preview(parsed: ParsedFile, base_currency: str) -> Dict[str, Any]:
    """Live quotes for the preview + global market data the review reads."""
    notes: Dict[str, Any] = {"quotes_failed": [], "fx": [], "fmp": None}
    holdings = [h for h in parsed.holdings if h.get("ticker")]

    symbols = sorted({_data_symbol(h) for h in holdings})
    quotes = await asyncio.gather(*(market_data.get_quote(s) for s in symbols), return_exceptions=True)
    by_symbol = {}
    for sym, q in zip(symbols, quotes):
        if isinstance(q, Exception):
            notes["quotes_failed"].append(sym)
        else:
            by_symbol[sym] = q
    for h in holdings:
        q = by_symbol.get(_data_symbol(h))
        if q is not None:
            h["raw_price"], h["raw_high_52w"] = q.price, q.high_52w

    sb = get_supabase()
    pairs = sorted({(h["currency"], base_currency) for h in holdings
                    if h.get("currency") and h["currency"] != base_currency})
    for src, dst in pairs:
        try:
            rate = await market_data.get_fx_rate(src, dst)
            await _db(lambda s=src, d=dst, r=rate: sb.table("fx_rates").upsert({
                "base_currency": s, "quote_currency": d, "rate": r,
                "fetched_at": datetime.now(timezone.utc).isoformat()}).execute())
            notes["fx"].append(f"{src}/{dst}")
        except Exception as err:
            logger.error("Preview FX %s/%s failed: %s", src, dst, err)

    us_stocks = sorted({h["ticker"] for h in holdings
                        if h.get("asset_type") == "STOCK" and h.get("exchange") != "TASE" and is_fmp_covered(h["ticker"])})
    if us_stocks and get_settings().fmp_api_key:
        from .market_sync import market_sync          # local import: avoids a cycle at startup
        try:
            await market_sync.sync_daily_closes(symbols=us_stocks)
            await market_sync.sync_fundamentals(symbols=us_stocks)
            notes["fmp"] = us_stocks
        except Exception as err:
            logger.error("Preview FMP sync failed: %s", err)
    return notes


async def import_file(sb_user, user_id: str, data: bytes, file_name: str, *, commit: bool) -> dict:
    parsed = parse_upload(data, file_name)
    if parsed.errors:
        return {"ok": False, "dry_run": not commit, "errors": parsed.errors}

    payload = parsed.payload(file_name)
    notes: Dict[str, Any] = {}
    if not commit:
        bundle = await get_settings_bundle(sb_user, user_id)
        base = (bundle["settings"] or {}).get("base_currency") or "ILS"
        notes = await _enrich_preview(parsed, base)
        payload = parsed.payload(file_name)            # now carries raw prices

    result = await _rpc(sb_user, "fn_import_portfolio", {"p_payload": payload, "p_dry_run": not commit})

    if commit and result and result.get("ok"):
        # Bring the new holdings to live data right away, then review the real state.
        from .dsve import dsve
        from .market_sync import market_sync
        from .quality import run_daily_quality
        try:
            await dsve.sync_market_data()
            if get_settings().fmp_api_key:
                await market_sync.run_daily()
            else:
                await run_daily_quality()
        except Exception as err:
            logger.error("Post-import sync failed: %s", err)
        result["review"] = await portfolio_review(sb_user, user_id)
    if notes:
        result["market_data"] = notes
    return result


async def set_purchase_date(sb_user, asset_id: str, purchase_date: str) -> dict:
    """Set a holding's first purchase date later; recalculates the Quality peak (09)."""
    return await _rpc(sb_user, "fn_set_purchase_date", {"p_asset": asset_id, "p_date": purchase_date})


async def set_manual_price(sb_user, asset_id: str, price: float, price_date: str) -> dict:
    """Manual mutual fund price (shekels) as a fallback to the automatic source (CR-007)."""
    return await _rpc(sb_user, "fn_set_manual_price", {"p_asset": asset_id, "p_price": price, "p_date": price_date})


async def set_rule_setting(sb_user, setting: str, value: float, confirm: bool = False) -> dict:
    """Industry cap / borderline band (11). Loosening the cap returns what would unlock until confirmed."""
    setting = setting.upper().strip()
    if setting not in RULE_SETTINGS:
        raise OnboardingError(422, f"INVALID_SETTING: use one of {', '.join(RULE_SETTINGS)}")
    return await _rpc(sb_user, "fn_set_rule_setting", {"p_setting": setting, "p_value": value, "p_confirm": confirm})


async def set_industry_group(sb_user, asset_id: str, group: Optional[str]) -> dict:
    """User override of a stock's industry group for the cap (CR-006); empty clears it."""
    return await _rpc(sb_user, "fn_set_industry_group", {"p_asset": asset_id, "p_group": group or ""})


async def mark_rule_review(sb_user, asset_id: str, kind: str, note: str) -> dict:
    """Close a BORDERLINE_REVIEW (CR-002) or DATA_SUSPECT (CR-003) alert with a note."""
    kind = kind.upper().strip()
    if kind not in REVIEW_KINDS:
        raise OnboardingError(422, f"INVALID_KIND: use one of {', '.join(REVIEW_KINDS)}")
    return await _rpc(sb_user, "fn_mark_rule_review", {"p_asset": asset_id, "p_kind": kind, "p_note": note})


async def set_exposure(sb_user, asset_id: str, bucket: str, region: Optional[str] = None,
                       benchmark: Optional[str] = None) -> dict:
    """What a fund holds (CR-012). Never inferred from the listing or the currency."""
    return await _rpc(sb_user, "fn_set_exposure", {"p_asset": asset_id, "p_bucket": bucket,
                                                   "p_region": region, "p_benchmark": benchmark})


def parse_targets(text: str) -> Dict[str, float]:
    """'US_EQUITY=65, INTL_EQUITY=25, BONDS=10' -> {"US_EQUITY": 65.0, ...} (validated in SQL too)."""
    out: Dict[str, float] = {}
    for part in (text or "").replace(";", ",").split(","):
        if not part.strip():
            continue
        if "=" not in part:
            raise OnboardingError(422, f"INVALID_TARGET: '{part.strip()}' - write CLASS=percent, e.g. BONDS=10")
        key, value = (x.strip() for x in part.split("=", 1))
        try:
            out[key.upper()] = float(value.rstrip("%"))
        except ValueError:
            raise OnboardingError(422, f"INVALID_TARGET: '{value}' is not a number") from None
    return out


async def set_core_targets(sb_user, preset: str, targets: Optional[Dict[str, float]] = None) -> dict:
    """Core sub-targets: a preset or a custom split summing to 100 (logged, never a sell)."""
    preset = (preset or "").upper().strip()
    if preset not in CORE_PRESETS:
        raise OnboardingError(422, f"INVALID_PRESET: use one of {', '.join(CORE_PRESETS)}")
    return await _rpc(sb_user, "fn_set_core_targets", {"p_preset": preset, "p_targets": targets})


async def set_preferred_fund(sb_user, asset_id: str) -> dict:
    """The fund of a Core class that receives new money."""
    return await _rpc(sb_user, "fn_set_preferred_fund", {"p_asset": asset_id})


async def core_routing(sb_user, user_id: str) -> dict:
    return await _rpc(sb_user, "fn_core_routing", {"p_user": user_id})


async def mark_entry_review(sb_user, asset_id: str, cause: str, moat: str, roic_checked: bool,
                            note: Optional[str] = None) -> dict:
    """Deep-discount entry review (CR-009): cause of the drop, Moat re-confirmed, ROIC trend checked."""
    moat = (moat or "").upper().strip()
    if moat not in ENTRY_MOATS:
        raise OnboardingError(422, "INVALID_MOAT: re-confirm the Moat as WIDE, NARROW or NONE")
    if not (cause or "").strip():
        raise OnboardingError(422, "CAUSE_REQUIRED: write why the price fell (one or two lines, or a link)")
    return await _rpc(sb_user, "fn_mark_entry_review", {"p_asset": asset_id, "p_cause": cause.strip(), "p_moat": moat,
                                                        "p_roic_checked": bool(roic_checked), "p_note": note})


MOAT_RATINGS = ("WIDE", "NARROW", "NONE")
MOAT_EVIDENCE_COLUMNS = ("ticker,layer_code,is_held,is_legacy,moat,suggested_moat,cap_reason,score,max_score,evidence_status,"
                         "years_used,latest_fiscal_year_end,roic_years_above_15,roic_window_avg_pct,roic_3y_avg_pct,"
                         "roic_min_pct,op_margin_5y_avg_pct,op_margin_5y_std_pts,revenue_up_years,"
                         "revenue_years_compared,fcf_conversion_5y_pct,points,missing,roic_by_year,"
                         "evidence_fetched_at,review_status,last_decision_at,last_decision_source,last_decision_note")


async def confirm_moat(sb_user, asset_id: str, moat: str, note: Optional[str] = None) -> dict:
    """Set or re-confirm the user's own Moat rating (R1). Logged with the evidence shown."""
    moat = (moat or "").upper().strip()
    if moat not in MOAT_RATINGS:
        raise OnboardingError(422, "INVALID_MOAT: rate the Moat as WIDE, NARROW or NONE")
    return await _rpc(sb_user, "fn_confirm_moat", {"p_asset": asset_id, "p_moat": moat,
                                                   "p_note": (note or "").strip() or None})


async def moat_evidence(sb_user, user_id: str, ticker: Optional[str] = None) -> List[dict]:
    """Data-based Moat evidence next to the user's rating (Quality / Satellite stocks)."""
    def query():
        q = sb_user.table("ui_moat_evidence").select(MOAT_EVIDENCE_COLUMNS).eq("user_id", user_id)
        if ticker:
            q = q.eq("ticker", ticker.upper().strip())
        return q.order("ticker").execute().data
    try:
        return await _db(query) or []
    except Exception as err:
        _raise_db(err)


async def moat_history(sb_user, asset_id: str, limit: int = 20) -> List[dict]:
    try:
        return await _db(lambda: (sb_user.table("moat_decisions")
                                  .select("decided_at,source,previous_moat,moat,suggested_moat,evidence_score,agrees,note")
                                  .eq("asset_id", asset_id).order("decided_at", desc=True).limit(limit)
                                  .execute().data)) or []
    except Exception as err:
        _raise_db(err)


async def cash_plan(sb_user, user_id: str) -> dict:
    """Today's cash plan on the latest prices (CR-011): trades the rules allow, or why none."""
    return await _rpc(sb_user, "fn_cash_plan", {"p_user": user_id})


async def cash_plan_history(sb_user, user_id: str, limit: int = 30) -> List[dict]:
    try:
        return await _db(lambda: (sb_user.table("cash_plans").select("plan_date,verdict,plan").eq("user_id", user_id)
                                  .order("plan_date", desc=True).limit(limit).execute().data)) or []
    except Exception as err:
        _raise_db(err)


async def set_cash_settings(sb_user, schedule: Optional[str] = None, deposit_day: Optional[int] = None,
                            wait_days: Optional[int] = None, clear_deposit_day: bool = False) -> dict:
    if schedule is not None:
        schedule = schedule.upper().strip()
        if schedule not in CASH_SCHEDULES:
            raise OnboardingError(422, f"INVALID_SCHEDULE: use one of {', '.join(CASH_SCHEDULES)}")
    return await _rpc(sb_user, "fn_set_cash_settings", {"p_schedule": schedule, "p_deposit_day": deposit_day,
                                                        "p_wait_days": wait_days,
                                                        "p_clear_deposit_day": clear_deposit_day})


async def record_entry(sb_user, entry: Dict[str, Any]) -> dict:
    """Record what happened at the broker. The ledger trigger enforces every golden and soft rule."""
    entry_type = str(entry.get("type") or "").upper().strip()
    if entry_type not in ENTRY_TYPES:
        raise OnboardingError(422, f"INVALID_TYPE: use one of {', '.join(ENTRY_TYPES)}")
    params = {"p_type": entry_type}
    for field in ENTRY_FIELDS:
        value = entry.get(field)
        if value is not None and value != "":
            params[f"p_{field}"] = value
    return await _rpc(sb_user, "fn_record_entry", params)


async def ledger(sb_user, user_id: str, limit: int = 20) -> List[dict]:
    try:
        return await _db(lambda: (sb_user.table("ops_log")
                                  .select("executed_at,transaction_type,asset_symbol,quantity,price_per_unit,total_amount,"
                                          "currency,fx_rate,fee,memo,override_reason")
                                  .eq("user_id", user_id).order("executed_at", desc=True).limit(limit).execute().data)) or []
    except Exception as err:
        _raise_db(err)


async def find_asset(sb_user, user_id: str, ticker: str) -> Optional[str]:
    rows = await _db(lambda: sb_user.table("portfolio_assets").select("asset_id")
                     .eq("user_id", user_id).eq("ticker", ticker.upper().strip()).execute().data)
    return rows[0]["asset_id"] if rows else None


async def export_data(sb_user, file_name: str) -> dict:
    return await _rpc(sb_user, "fn_export_portfolio", {"p_file_name": file_name})
