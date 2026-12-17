"""Fortfolio 2.0 - FastAPI middleware server.

Endpoints:
  GET  /ping                            health check (cold-start prevention, no auth)

  End user (Authorization: Bearer <Supabase access token>; identity = JWT sub):
  GET  /me/metrics                      ui_pipeline_metrics rows (per asset)
  GET  /me/summary                      dashboard aggregate (layers, drift, alerts, cash)
  GET  /me/buying-power                 Golden Rule #1 read model
  GET  /me/quality/value-zone           R2 gate check per Quality asset
  GET  /me/quality/audits               audit log (?asset_id=)
  POST /me/quality/{asset_id}/audit     mark a pending audit (thesis intact / broken)
  GET  /me/onboarding                   onboarding steps and completion
  POST /me/template                     apply a template {"template": ...}
  GET  /me/settings                     settings + fee schedules
  PUT  /me/settings                     update liquidity / cap / fee-erosion settings
  PUT  /me/fees                         upsert fee schedules per market
  GET  /me/portfolio/review             layers, holdings, findings
  GET  /me/import/template              download the import template (.xlsx)
  POST /me/import/preview?filename=     upload a file (raw body) -> preview, nothing recorded
  POST /me/import/commit?filename=      upload the same file -> record (all-or-nothing)
  GET  /me/export?format=xlsx|csv       download the portfolio in the template layout
  PUT  /me/positions/{ticker}/purchase-date   set a first purchase date later {"date": "YYYY-MM-DD"}
  PUT  /me/positions/{ticker}/manual-price    mutual fund price fallback {"price": 2.513, "date": "YYYY-MM-DD"}
  PUT  /me/positions/{ticker}/industry        industry group override for the cap {"group": "..."} ("" clears)
  POST /me/positions/{ticker}/review          close BORDERLINE / DATA_SUSPECT {"kind": ..., "note": ...}
  PUT  /me/rules                        industry cap / borderline band {"setting", "value", "confirm"}
  PUT  /me/positions/{ticker}/exposure        Core class {"bucket", "region", "benchmark"} (never inferred)
  PUT  /me/positions/{ticker}/preferred       make this the fund that receives new money for its class
  PUT  /me/core/targets                 Core sub-targets {"preset": ..., "targets": {...}}
  GET  /me/core/routing                 where the next Core money goes and why
  POST /me/positions/{ticker}/entry-review    deep-discount review {"cause", "moat", "roic_checked", "note"}
  GET  /me/cash-plan                    today's cash plan (trades the rules allow, or why none)
  GET  /me/cash-plans                   stored daily plans (latest first)
  PUT  /me/cash-settings                {"schedule": OFF|DAILY|WEEKLY, "deposit_day", "wait_days", "clear_deposit_day"}
  POST /me/ledger                       record a broker event {"type": DEPOSIT|WITHDRAWAL|EXCHANGE|BUY|SELL|DIVIDEND|RECONCILIATION, ...}
  GET  /me/ledger                       latest ledger entries
  GET  /me/moat?ticker=                 data-based Moat evidence next to your rating (+ decision history for one ticker)
  GET  /me/moat-preview?symbols=MA,V    compute Moat evidence live from FMP, nothing stored (dry run / candidates)
  POST /me/positions/{ticker}/moat      set or re-confirm your Moat rating {"moat": WIDE|NARROW|NONE, "note"}

  Internal (X-API-Key, service-to-service only - never from the client):
  POST /internal/sync                   manual DSVE market-data sync
  POST /internal/sync/watermarks        manual weekly watermark run (?force=)
  GET  /internal/quotes/{symbol}        debug quote (raw + normalized display value)
  POST /internal/sync/fundamentals      FMP fundamentals refresh (?force=, ?symbol=)
  POST /internal/sync/closes            FMP completed daily closes (?force=, ?symbol=)
  GET  /internal/fundamentals/{symbol}  stored fundamentals + price statistics
  POST /internal/sync/quality           run the daily Quality job now

The background scheduler runs the DSVE sync every SYNC_INTERVAL_SECONDS and
attempts the weekly watermark job and the daily FMP jobs each cycle (all
self-guarded: weekday / completed-session / once-per-day checks).
"""
import asyncio
import hmac
from datetime import datetime, timezone
import logging
from contextlib import asynccontextmanager
from typing import Dict, Optional

from fastapi import Body, Depends, FastAPI, Header, HTTPException, Query, Request, Response
from pydantic import BaseModel
from fastapi.middleware.cors import CORSMiddleware

from .auth import AuthenticatedUser, AuthError, authenticate
from .config import get_settings
from .dsve import dsve
from .fmp import FMPNotConfigured, fmp
from .market_sync import market_sync
from .onboarding import (OnboardingError, apply_template, confirm_moat, export_data, find_asset, get_settings_bundle,
                         moat_evidence, moat_history,
                         cash_plan, cash_plan_history, core_routing, import_file, ledger, record_entry, mark_entry_review, mark_rule_review, onboarding_status, portfolio_review,
                         set_cash_settings, set_core_targets, set_exposure, set_industry_group, set_manual_price,
                         set_preferred_fund, set_purchase_date, set_rule_setting, update_settings, upsert_fees)
from .quality import QualityError, get_audits, get_value_zone, mark_audit, run_daily_quality
from .market_data import is_tase_symbol, market_data, normalize_price
from .transfer_files import build_export_csv, build_export_xlsx, build_template
from .supabase_client import get_user_supabase

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(message)s")
logger = logging.getLogger("fortfolio.main")


# --------------------------------------------------------------------------- #
# Auth                                                                        #
# --------------------------------------------------------------------------- #
def require_api_key(x_api_key: str = Header(default="")) -> None:
    """Internal service-to-service guard. Fails closed if no key is configured."""
    expected = get_settings().backend_api_key
    if not expected or not hmac.compare_digest(x_api_key.encode(), expected.encode()):
        raise HTTPException(status_code=401, detail="Invalid or missing X-API-Key")


async def current_user(authorization: Optional[str] = Header(default=None)) -> AuthenticatedUser:
    """End-user guard: verified Supabase JWT. The user_id comes from the token only."""
    settings = get_settings()
    try:
        # JWKS lookup may hit the network on a cold key cache - keep it off the loop.
        return await asyncio.to_thread(
            authenticate,
            authorization,
            supabase_url=settings.supabase_url,
            jwt_secret=settings.supabase_jwt_secret,
        )
    except AuthError as err:
        raise HTTPException(
            status_code=401, detail=str(err), headers={"WWW-Authenticate": "Bearer"}
        ) from err


# --------------------------------------------------------------------------- #
# Background scheduler                                                        #
# --------------------------------------------------------------------------- #
async def _scheduler_loop() -> None:
    settings = get_settings()
    while True:
        try:
            await dsve.sync_market_data()
        except Exception as err:
            logger.error("Scheduled DSVE sync failed: %s", err)
        try:
            await dsve.update_weekly_watermarks()  # self-guarded (weekday + freshness)
        except Exception as err:
            logger.error("Scheduled watermark run failed: %s", err)
        try:
            await market_sync.run_daily()  # self-guarded (completed session / once per day)
        except Exception as err:
            logger.error("Scheduled FMP daily run failed: %s", err)
        await asyncio.sleep(settings.sync_interval_seconds)


@asynccontextmanager
async def lifespan(app: FastAPI):
    task = asyncio.create_task(_scheduler_loop())
    logger.info("DSVE scheduler started (interval=%ss)", get_settings().sync_interval_seconds)
    try:
        yield
    finally:
        task.cancel()
        await fmp.aclose()


app = FastAPI(title="Fortfolio Backend", version="2.13.0", lifespan=lifespan)

if get_settings().cors_origins:
    app.add_middleware(
        CORSMiddleware,
        allow_origins=get_settings().cors_origins,
        allow_methods=["GET", "POST", "PUT"],
        allow_headers=["Authorization", "Content-Type"],
    )


# --------------------------------------------------------------------------- #
# Health (cold-start prevention - keep unauthenticated and cheap)             #
# --------------------------------------------------------------------------- #
@app.get("/ping")
async def ping() -> dict:
    return {"status": "ok", "service": "fortfolio-backend", "version": "2.6.0"}


# --------------------------------------------------------------------------- #
# End-user read models (JWT; RLS-scoped Supabase client)                      #
# --------------------------------------------------------------------------- #
@app.get("/me/metrics")
async def my_metrics(user: AuthenticatedUser = Depends(current_user)) -> list:
    return await dsve.get_metrics(get_user_supabase(user.access_token), user.user_id)


@app.get("/me/summary")
async def my_summary(user: AuthenticatedUser = Depends(current_user)) -> dict:
    return await dsve.get_summary(get_user_supabase(user.access_token), user.user_id)


@app.get("/me/buying-power")
async def my_buying_power(user: AuthenticatedUser = Depends(current_user)) -> dict:
    return await dsve.get_buying_power(get_user_supabase(user.access_token), user.user_id)


class AuditMark(BaseModel):
    outcome: str                 # THESIS_INTACT | THESIS_BROKEN
    note: Optional[str] = None


@app.get("/me/quality/value-zone")
async def my_value_zone(user: AuthenticatedUser = Depends(current_user)) -> list:
    return await get_value_zone(get_user_supabase(user.access_token), user.user_id)


@app.get("/me/quality/audits")
async def my_audits(asset_id: Optional[str] = Query(default=None),
                    user: AuthenticatedUser = Depends(current_user)) -> list:
    return await get_audits(get_user_supabase(user.access_token), user.user_id, asset_id)


@app.post("/me/quality/{asset_id}/audit")
async def my_mark_audit(asset_id: str, body: AuditMark = Body(...),
                        user: AuthenticatedUser = Depends(current_user)) -> dict:
    try:
        return await mark_audit(get_user_supabase(user.access_token), asset_id, body.outcome, body.note)
    except QualityError as err:
        raise HTTPException(status_code=err.status, detail=err.message) from err


# --------------------------------------------------------------------------- #
# Phase 4a: templates, settings, import / export                              #
# --------------------------------------------------------------------------- #
MAX_UPLOAD_BYTES = 2 * 1024 * 1024
XLSX_MEDIA = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


def _http(err: OnboardingError) -> HTTPException:
    return HTTPException(status_code=err.status, detail=err.message)


def _download(data: bytes, media_type: str, file_name: str) -> Response:
    return Response(content=data, media_type=media_type,
                    headers={"Content-Disposition": f'attachment; filename="{file_name}"'})


class TemplateChoice(BaseModel):
    template: str


class PurchaseDate(BaseModel):
    date: str   # YYYY-MM-DD


class RuleSetting(BaseModel):
    setting: str          # INDUSTRY_CAP_PCT | BORDERLINE_BAND_PTS | DEEP_* | EARNINGS_WINDOW_SESSIONS
    value: float
    confirm: bool = False  # required to loosen the industry cap


class IndustryGroup(BaseModel):
    group: str = ""        # empty = back to the data provider's industry


class Exposure(BaseModel):
    bucket: str                     # US_EQUITY | INTL_EQUITY | BONDS | HOME_EQUITY | LOCAL_BONDS
    region: Optional[str] = None    # US | INTL | IL | GLOBAL
    benchmark: Optional[str] = None


class CoreTargets(BaseModel):
    preset: str                                 # GLOBAL_THREE_FUND | US_TILTED | EQUITY_ONLY | CAUTIOUS | CUSTOM
    targets: Optional[Dict[str, float]] = None  # CUSTOM only, must add up to 100


class EntryReview(BaseModel):
    cause: str             # why the price fell
    moat: str              # WIDE | NARROW | NONE (NONE ends the review as Invalidated)
    roic_checked: bool     # ROIC trend of the last 3 years checked
    note: Optional[str] = None


class MoatRating(BaseModel):
    moat: str                    # WIDE | NARROW | NONE - your rating; the suggestion is evidence only
    note: Optional[str] = None


class CashSettings(BaseModel):
    schedule: Optional[str] = None       # OFF | DAILY | WEEKLY
    deposit_day: Optional[int] = None    # 1-28: day of the month a deposit usually arrives
    wait_days: Optional[int] = None      # 0-10: how many days before it the plan waits
    clear_deposit_day: bool = False


class LedgerEntry(BaseModel):
    type: str
    amount: Optional[float] = None
    currency: Optional[str] = None
    ticker: Optional[str] = None
    units: Optional[float] = None
    price: Optional[float] = None
    fee: Optional[float] = None
    date: Optional[str] = None          # YYYY-MM-DD, value / trade date
    memo: Optional[str] = None
    override: Optional[str] = None      # documented reason for a soft-rule BUY
    to_currency: Optional[str] = None   # EXCHANGE
    received: Optional[float] = None    # EXCHANGE: amount received, as the broker shows it
    direction: Optional[str] = None     # RECONCILIATION: IN | OUT
    category: Optional[str] = None      # RECONCILIATION: INTEREST | FEES | DIVIDEND_TAX | FX | UNEXPLAINED


class RuleReview(BaseModel):
    kind: str              # BORDERLINE | DATA_SUSPECT
    note: str


class ManualPrice(BaseModel):
    price: float  # shekels per unit (not agorot)
    date: str     # YYYY-MM-DD: the trading day the price belongs to


@app.get("/me/onboarding")
async def my_onboarding(user: AuthenticatedUser = Depends(current_user)) -> dict:
    try:
        return await onboarding_status(get_user_supabase(user.access_token))
    except OnboardingError as err:
        raise _http(err) from err


@app.post("/me/template")
async def my_template(body: TemplateChoice, user: AuthenticatedUser = Depends(current_user)) -> dict:
    try:
        return await apply_template(get_user_supabase(user.access_token), body.template)
    except OnboardingError as err:
        raise _http(err) from err


@app.get("/me/settings")
async def my_settings(user: AuthenticatedUser = Depends(current_user)) -> dict:
    return await get_settings_bundle(get_user_supabase(user.access_token), user.user_id)


@app.put("/me/settings")
async def my_settings_update(changes: dict = Body(...), user: AuthenticatedUser = Depends(current_user)) -> dict:
    try:
        return await update_settings(get_user_supabase(user.access_token), user.user_id, changes)
    except OnboardingError as err:
        raise _http(err) from err


@app.put("/me/fees")
async def my_fees(fees: list = Body(...), user: AuthenticatedUser = Depends(current_user)) -> dict:
    try:
        return await upsert_fees(get_user_supabase(user.access_token), user.user_id, fees)
    except OnboardingError as err:
        raise _http(err) from err


@app.get("/me/portfolio/review")
async def my_review(user: AuthenticatedUser = Depends(current_user)) -> dict:
    try:
        return await portfolio_review(get_user_supabase(user.access_token), user.user_id)
    except OnboardingError as err:
        raise _http(err) from err


@app.get("/me/import/template")
async def my_import_template(user: AuthenticatedUser = Depends(current_user)) -> Response:
    return _download(build_template(), XLSX_MEDIA, "fortfolio_template.xlsx")


async def _upload(request: Request, filename: str, user: AuthenticatedUser, commit: bool) -> dict:
    data = await request.body()
    if not data:
        raise HTTPException(status_code=422, detail="Empty upload: send the file as the request body")
    if len(data) > MAX_UPLOAD_BYTES:
        raise HTTPException(status_code=413, detail="File too large (max 2 MB)")
    try:
        return await import_file(get_user_supabase(user.access_token), user.user_id, data, filename, commit=commit)
    except OnboardingError as err:
        raise _http(err) from err


@app.post("/me/import/preview")
async def my_import_preview(request: Request, filename: str = Query(...),
                            user: AuthenticatedUser = Depends(current_user)) -> dict:
    return await _upload(request, filename, user, commit=False)


@app.post("/me/import/commit")
async def my_import_commit(request: Request, filename: str = Query(...),
                           user: AuthenticatedUser = Depends(current_user)) -> dict:
    return await _upload(request, filename, user, commit=True)


@app.get("/me/export")
async def my_export(format: str = Query(default="xlsx", pattern="^(xlsx|csv)$"),
                    user: AuthenticatedUser = Depends(current_user)) -> Response:
    stamp = datetime.now(timezone.utc).strftime("%Y%m%d_%H%M")
    file_name = f"fortfolio_export_{stamp}.{format}"
    try:
        export = await export_data(get_user_supabase(user.access_token), file_name)
    except OnboardingError as err:
        raise _http(err) from err
    if format == "csv":
        return _download(build_export_csv(export), "text/csv; charset=utf-8", file_name)
    return _download(build_export_xlsx(export), XLSX_MEDIA, file_name)


# --------------------------------------------------------------------------- #
# Internal controls (X-API-Key, service-to-service only)                      #
# --------------------------------------------------------------------------- #
@app.post("/internal/sync", dependencies=[Depends(require_api_key)])
async def trigger_sync() -> dict:
    return await dsve.sync_market_data()


@app.post("/internal/sync/watermarks", dependencies=[Depends(require_api_key)])
async def trigger_watermarks(force: bool = Query(default=False)) -> dict:
    return await dsve.update_weekly_watermarks(force=force)


@app.get("/internal/quotes/{symbol}", dependencies=[Depends(require_api_key)])
async def quote(symbol: str) -> dict:
    q = await market_data.get_quote(symbol)
    tase = is_tase_symbol(symbol)
    return {
        "symbol": q.symbol,
        "raw_price": q.price,
        "display_price": normalize_price(q.price, tase=tase),  # calibration applies per-asset in the view
        "high_52w_raw": q.high_52w,
        "currency": q.currency,
        "is_tase": tase,
        "fetched_at": q.fetched_at,
    }


def _fmp_not_configured(err: FMPNotConfigured) -> HTTPException:
    return HTTPException(status_code=503, detail=str(err))


@app.post("/internal/sync/fundamentals", dependencies=[Depends(require_api_key)])
async def trigger_fundamentals(force: bool = Query(default=False),
                               symbol: Optional[str] = Query(default=None)) -> dict:
    try:
        return await market_sync.sync_fundamentals(force=force, symbols=[symbol.upper()] if symbol else None)
    except FMPNotConfigured as err:
        raise _fmp_not_configured(err) from err


@app.post("/internal/sync/closes", dependencies=[Depends(require_api_key)])
async def trigger_closes(force: bool = Query(default=False),
                         symbol: Optional[str] = Query(default=None)) -> dict:
    try:
        return await market_sync.sync_daily_closes(force=force, symbols=[symbol.upper()] if symbol else None)
    except FMPNotConfigured as err:
        raise _fmp_not_configured(err) from err


@app.get("/internal/fundamentals/{symbol}", dependencies=[Depends(require_api_key)])
async def symbol_fundamentals(symbol: str) -> dict:
    return await market_sync.get_symbol_data(symbol.upper())


@app.post("/internal/sync/quality", dependencies=[Depends(require_api_key)])
async def trigger_quality() -> list:
    return await run_daily_quality()


@app.put("/me/positions/{ticker}/purchase-date")
async def my_purchase_date(ticker: str, body: PurchaseDate,
                           user: AuthenticatedUser = Depends(current_user)) -> dict:
    sb_user = get_user_supabase(user.access_token)
    asset_id = await find_asset(sb_user, user.user_id, ticker)
    if asset_id is None:
        raise HTTPException(status_code=404, detail=f"ASSET_NOT_FOUND: {ticker.upper()} is not in your portfolio")
    try:
        return await set_purchase_date(sb_user, asset_id, body.date)
    except OnboardingError as err:
        raise _http(err) from err


@app.put("/me/positions/{ticker}/manual-price")
async def my_manual_price(ticker: str, body: ManualPrice,
                          user: AuthenticatedUser = Depends(current_user)) -> dict:
    sb_user = get_user_supabase(user.access_token)
    asset_id = await find_asset(sb_user, user.user_id, ticker)
    if asset_id is None:
        raise HTTPException(status_code=404, detail=f"ASSET_NOT_FOUND: {ticker.upper()} is not in your portfolio")
    try:
        return await set_manual_price(sb_user, asset_id, body.price, body.date)
    except OnboardingError as err:
        raise _http(err) from err


async def _asset_or_404(sb_user, user: AuthenticatedUser, ticker: str) -> str:
    asset_id = await find_asset(sb_user, user.user_id, ticker)
    if asset_id is None:
        raise HTTPException(status_code=404, detail=f"ASSET_NOT_FOUND: {ticker.upper()} is not in your portfolio")
    return asset_id


@app.put("/me/rules")
async def my_rule_setting(body: RuleSetting, user: AuthenticatedUser = Depends(current_user)) -> dict:
    try:
        return await set_rule_setting(get_user_supabase(user.access_token), body.setting, body.value, body.confirm)
    except OnboardingError as err:
        raise _http(err) from err


@app.put("/me/positions/{ticker}/industry")
async def my_industry_group(ticker: str, body: IndustryGroup,
                            user: AuthenticatedUser = Depends(current_user)) -> dict:
    sb_user = get_user_supabase(user.access_token)
    asset_id = await _asset_or_404(sb_user, user, ticker)
    try:
        return await set_industry_group(sb_user, asset_id, body.group)
    except OnboardingError as err:
        raise _http(err) from err


@app.post("/me/positions/{ticker}/review")
async def my_rule_review(ticker: str, body: RuleReview,
                         user: AuthenticatedUser = Depends(current_user)) -> dict:
    sb_user = get_user_supabase(user.access_token)
    asset_id = await _asset_or_404(sb_user, user, ticker)
    try:
        return await mark_rule_review(sb_user, asset_id, body.kind, body.note)
    except OnboardingError as err:
        raise _http(err) from err


@app.put("/me/positions/{ticker}/exposure")
async def my_exposure(ticker: str, body: Exposure, user: AuthenticatedUser = Depends(current_user)) -> dict:
    sb_user = get_user_supabase(user.access_token)
    asset_id = await _asset_or_404(sb_user, user, ticker)
    try:
        return await set_exposure(sb_user, asset_id, body.bucket, body.region, body.benchmark)
    except OnboardingError as err:
        raise _http(err) from err


@app.put("/me/positions/{ticker}/preferred")
async def my_preferred_fund(ticker: str, user: AuthenticatedUser = Depends(current_user)) -> dict:
    sb_user = get_user_supabase(user.access_token)
    asset_id = await _asset_or_404(sb_user, user, ticker)
    try:
        return await set_preferred_fund(sb_user, asset_id)
    except OnboardingError as err:
        raise _http(err) from err


@app.put("/me/core/targets")
async def my_core_targets(body: CoreTargets, user: AuthenticatedUser = Depends(current_user)) -> dict:
    try:
        return await set_core_targets(get_user_supabase(user.access_token), body.preset, body.targets)
    except OnboardingError as err:
        raise _http(err) from err


@app.get("/me/core/routing")
async def my_core_routing(user: AuthenticatedUser = Depends(current_user)) -> dict:
    try:
        return await core_routing(get_user_supabase(user.access_token), user.user_id)
    except OnboardingError as err:
        raise _http(err) from err


@app.post("/me/positions/{ticker}/entry-review")
async def my_entry_review(ticker: str, body: EntryReview, user: AuthenticatedUser = Depends(current_user)) -> dict:
    sb_user = get_user_supabase(user.access_token)
    asset_id = await _asset_or_404(sb_user, user, ticker)
    try:
        return await mark_entry_review(sb_user, asset_id, body.cause, body.moat, body.roic_checked, body.note)
    except OnboardingError as err:
        raise _http(err) from err


@app.get("/me/cash-plan")
async def my_cash_plan(user: AuthenticatedUser = Depends(current_user)) -> dict:
    try:
        return await cash_plan(get_user_supabase(user.access_token), user.user_id)
    except OnboardingError as err:
        raise _http(err) from err


@app.get("/me/cash-plans")
async def my_cash_plans(limit: int = 30, user: AuthenticatedUser = Depends(current_user)) -> list:
    try:
        return await cash_plan_history(get_user_supabase(user.access_token), user.user_id, max(1, min(limit, 365)))
    except OnboardingError as err:
        raise _http(err) from err


@app.put("/me/cash-settings")
async def my_cash_settings(body: CashSettings, user: AuthenticatedUser = Depends(current_user)) -> dict:
    try:
        return await set_cash_settings(get_user_supabase(user.access_token), body.schedule, body.deposit_day,
                                       body.wait_days, body.clear_deposit_day)
    except OnboardingError as err:
        raise _http(err) from err


@app.post("/me/ledger")
async def my_ledger_entry(body: LedgerEntry, user: AuthenticatedUser = Depends(current_user)) -> dict:
    try:
        return await record_entry(get_user_supabase(user.access_token), body.model_dump()
                                  if hasattr(body, "model_dump") else body.dict())
    except OnboardingError as err:
        raise _http(err) from err


@app.get("/me/ledger")
async def my_ledger(limit: int = 20, user: AuthenticatedUser = Depends(current_user)) -> list:
    try:
        return await ledger(get_user_supabase(user.access_token), user.user_id, max(1, min(limit, 500)))
    except OnboardingError as err:
        raise _http(err) from err


@app.get("/me/moat")
async def my_moat(ticker: Optional[str] = None, user: AuthenticatedUser = Depends(current_user)) -> dict:
    sb_user = get_user_supabase(user.access_token)
    try:
        rows = await moat_evidence(sb_user, user.user_id, ticker)
        history = None
        if ticker:
            if not rows:
                raise HTTPException(status_code=404,
                                    detail=f"NO_MOAT_EVIDENCE: {ticker.upper()} is not a stock in your Quality or Satellite layers")
            history = await moat_history(sb_user, await _asset_or_404(sb_user, user, ticker))
        return {"items": rows, "history": history}
    except OnboardingError as err:
        raise _http(err) from err


@app.get("/me/moat-preview")
async def my_moat_preview(symbols: str = Query(..., description="comma-separated, e.g. MA,V,FICO"),
                          user: AuthenticatedUser = Depends(current_user)) -> list:
    wanted = sorted({s.strip().upper() for s in symbols.split(",") if s.strip()})
    if not wanted or len(wanted) > 20:
        raise HTTPException(status_code=422, detail="SYMBOLS_REQUIRED: give 1-20 symbols, comma-separated")
    try:
        return await market_sync.preview_moat(wanted)
    except FMPNotConfigured as err:
        raise HTTPException(status_code=503, detail=str(err)) from err


@app.post("/me/positions/{ticker}/moat")
async def my_moat_rating(ticker: str, body: MoatRating, user: AuthenticatedUser = Depends(current_user)) -> dict:
    sb_user = get_user_supabase(user.access_token)
    asset_id = await _asset_or_404(sb_user, user, ticker)
    try:
        return await confirm_moat(sb_user, asset_id, body.moat, body.note)
    except OnboardingError as err:
        raise _http(err) from err
