"""Import / export file handling (Phase 4a) - pure, no network, no database.

One fixed layout for both directions, so an exported file can be edited and
imported again:
  Instructions  how to fill the file (ignored on import)
  Holdings      one row per asset (units 0 = watchlist only)
  Cash          one row per currency
  Log           import / export history (written on export, ignored on import)

CSV is supported as a single sheet with a `row_type` column (HOLDING / CASH).
All business validation happens in the database (fn_import_portfolio); this
module only turns cells into typed values and reports cells it cannot read.
"""
from __future__ import annotations

import csv
import io
import json
from dataclasses import dataclass, field
from datetime import date, datetime
from typing import Any, Iterable, Optional

from openpyxl import Workbook, load_workbook
from openpyxl.styles import Alignment, Font, PatternFill
from openpyxl.worksheet.datavalidation import DataValidation

HOLDING_COLUMNS = ["ticker", "exchange", "layer", "asset_type", "currency", "units",
                   "avg_cost", "purchase_date", "moat", "legacy", "exposure", "region", "benchmark"]
CASH_COLUMNS = ["currency", "amount"]
LOG_COLUMNS = ["occurred_at", "kind", "file_name", "summary"]

EXCHANGES = ["NYSE", "NASDAQ", "ARCA", "TASE", "LSE", "OTHER"]
LAYERS = ["CORE", "SATELLITE", "QUALITY"]
ASSET_TYPES = ["STOCK", "ETF", "MUTUAL_FUND", "INDEX_FUND"]
MOATS = ["WIDE", "NARROW", "NONE", "UNRATED"]
YES_NO = ["YES", "NO"]
EXPOSURES = ["US_EQUITY", "INTL_EQUITY", "BONDS", "HOME_EQUITY", "LOCAL_BONDS"]
REGIONS = ["US", "INTL", "IL", "GLOBAL"]

MAX_ROWS = 1000

# Header aliases -> canonical column
_ALIASES = {"layer_code": "layer", "is_legacy": "legacy", "type": "asset_type",
            "average_cost": "avg_cost", "avg_price": "avg_cost", "date": "purchase_date",
            "symbol": "ticker", "quantity": "units", "exposure_bucket": "exposure", "bucket": "exposure",
            "underlying_region": "region"}

# Broker spellings of the same venue -> the Fortfolio exchange code
_EXCHANGE_ALIASES = {"AMEX": "ARCA", "NYSEARCA": "ARCA", "NYSE ARCA": "ARCA", "NYSE_ARCA": "ARCA",
                     "NYSEAMERICAN": "ARCA", "NYSE AMERICAN": "ARCA", "BATS": "ARCA", "CBOE": "ARCA",
                     "NASDAQGS": "NASDAQ", "NASDAQGM": "NASDAQ", "NASDAQCM": "NASDAQ", "NMS": "NASDAQ",
                     "TLV": "TASE", "TA": "TASE"}

_TRUE = {"YES", "Y", "TRUE", "1", "כן"}
_FALSE = {"NO", "N", "FALSE", "0", "לא"}

INSTRUCTIONS = [
    ("Fortfolio portfolio file", ""),
    ("", ""),
    ("How to use", "Fill the Holdings and Cash sheets, save, and upload the file. "
                   "You first get a preview (layers, holdings, findings); nothing is recorded until you confirm."),
    ("Template first", "Choose your template (Tactical Momentum, Hyper-Quality or Absolute Passive) before importing: "
                       "the layers CORE / SATELLITE / QUALITY come from it."),
    ("Existing holdings", "Importing never changes units already in your ledger. If the file differs, you get a "
                          "UNITS_MISMATCH finding: record the trade as a BUY or SELL. Cash differences after the first "
                          "import are reported as CASH_MISMATCH: record a reconciliation."),
    ("Export", "Export produces this same file with your current data and the Log sheet."),
    ("", ""),
    ("Holdings column", "Rules"),
    ("ticker", "Required. US: the symbol (MA, VOO, BRK-B). TASE: the security number without .TA (5127527)."),
    ("exchange", "Required. " + ", ".join(EXCHANGES) + ". Broker spellings are accepted: AMEX / NYSE Arca = ARCA."),
    ("layer", "Required. " + ", ".join(LAYERS) + "."),
    ("asset_type", "Required. " + ", ".join(ASSET_TYPES) + ". Single stocks are capped at 5% of the portfolio."),
    ("currency", "Required. 3 letters: USD, ILS. TASE assets are ILS."),
    ("units", "Units held. 0 or empty = watchlist only (no position). Stocks and ETFs: whole shares only."),
    ("avg_cost", "Required when units > 0. Your broker's average cost per unit in the asset currency. "
                 "TASE: in shekels (2.5275), not agorot."),
    ("purchase_date", "Optional. First purchase date, YYYY-MM-DD (or DD/MM/YYYY). Empty = today; the Quality "
                      "drawdown peak then starts from the 52-week close high."),
    ("moat", "Optional, Quality stocks. " + ", ".join(MOATS) + ". Empty = UNRATED (the Quality entry rule fails until rated)."),
    ("legacy", "Optional. YES = Legacy Hold (kept from before the template; no adds). Empty = NO."),
    ("exposure", "Core funds: what the fund HOLDS - " + ", ".join(EXPOSURES) + ". Decides which fund receives new "
                 "Core money. Never taken from where it is listed or its currency: a TASE fund tracking the S&P 500 "
                 "is US_EQUITY. Empty = keep the current class (unclassified Core funds get no new money)."),
    ("region", "Optional. " + ", ".join(REGIONS) + " - where the underlying assets are."),
    ("benchmark", "Optional. The index the fund tracks, e.g. S&P 500."),
    ("", ""),
    ("Cash column", "Rules"),
    ("currency", "One row per currency (USD, ILS)."),
    ("amount", "Cash balance at your broker. The broker credit line is NOT cash - do not include it."),
    ("", ""),
    ("Log sheet", "Rules"),
    ("written by Fortfolio", "Filled automatically on every export with the history of your imports and exports "
                             "(date, kind, file name, summary). The permanent log is kept in Fortfolio itself and "
                             "cannot be edited."),
    ("on import", "The Log sheet is ignored on import - you do not need to fill or update it. Anything typed there "
                  "is not read. For your own notes about a holding, keep them outside this file."),
    ("", ""),
    ("Wording", "Fortfolio enforces your rules; it does not give investment advice. Every finding is a prompt "
                "for your own decision."),
]


@dataclass
class ParsedFile:
    holdings: list[dict] = field(default_factory=list)
    cash: list[dict] = field(default_factory=list)
    errors: list[dict] = field(default_factory=list)

    def payload(self, file_name: str) -> dict:
        return {"file_name": file_name, "holdings": self.holdings, "cash": self.cash}


# --------------------------------------------------------------------------- #
# Cell conversion                                                             #
# --------------------------------------------------------------------------- #
def _norm_header(value: Any) -> str:
    key = str(value or "").strip().lower().replace(" ", "_").replace("-", "_")
    return _ALIASES.get(key, key)


def _text(value: Any) -> Optional[str]:
    if value is None:
        return None
    s = str(value).strip()
    if isinstance(value, float) and value.is_integer():
        s = str(int(value))            # 5127527.0 from Excel -> "5127527"
    return s or None


def _upper(value: Any) -> Optional[str]:
    s = _text(value)
    return s.upper() if s else None


def _number(value: Any, row: int, fld: str, errors: list, sheet: str) -> Optional[float]:
    if value is None or (isinstance(value, str) and not value.strip()):
        return None
    if isinstance(value, bool):
        errors.append({"row": row, "field": fld, "sheet": sheet, "message": "Expected a number"})
        return None
    if isinstance(value, (int, float)):
        return float(value)
    s = str(value).strip().replace(",", "").replace("₪", "").replace("$", "")
    try:
        return float(s)
    except ValueError:
        errors.append({"row": row, "field": fld, "sheet": sheet, "message": f"'{value}' is not a number"})
        return None


def _date(value: Any, row: int, errors: list) -> Optional[str]:
    if value is None or (isinstance(value, str) and not value.strip()):
        return None
    if isinstance(value, datetime):
        return value.date().isoformat()
    if isinstance(value, date):
        return value.isoformat()
    s = str(value).strip()
    for fmt in ("%Y-%m-%d", "%d/%m/%Y", "%d.%m.%Y"):
        try:
            return datetime.strptime(s, fmt).date().isoformat()
        except ValueError:
            continue
    errors.append({"row": row, "field": "purchase_date", "sheet": "Holdings",
                   "message": f"'{value}' is not a date (use YYYY-MM-DD)"})
    return None


def _bool(value: Any, row: int, errors: list) -> Optional[bool]:
    s = _upper(value)
    if s is None:
        return None
    if s in _TRUE:
        return True
    if s in _FALSE:
        return False
    errors.append({"row": row, "field": "legacy", "sheet": "Holdings", "message": "Use YES or NO"})
    return None


def _holding(rec: dict, row: int, errors: list) -> Optional[dict]:
    exchange = _upper(rec.get("exchange"))
    exchange = _EXCHANGE_ALIASES.get(exchange, exchange)
    ticker = _upper(rec.get("ticker"))
    if ticker and exchange == "TASE" and ticker.endswith(".TA"):
        ticker = ticker[:-3]
    units = _number(rec.get("units"), row, "units", errors, "Holdings")
    out = {
        "row": row,
        "ticker": ticker,
        "exchange": exchange,
        "layer_code": _upper(rec.get("layer")),
        "asset_type": _upper(rec.get("asset_type")),
        "currency": _upper(rec.get("currency")),
        "units": 0.0 if units is None else units,
        "avg_cost": _number(rec.get("avg_cost"), row, "avg_cost", errors, "Holdings"),
        "purchase_date": _date(rec.get("purchase_date"), row, errors),
        "moat": _upper(rec.get("moat")),
        "is_legacy": _bool(rec.get("legacy"), row, errors),
        "exposure_bucket": _upper(rec.get("exposure")),
        "underlying_region": _upper(rec.get("region")),
        "benchmark": _text(rec.get("benchmark")),
    }
    return out


def _cash(rec: dict, row: int, errors: list) -> dict:
    return {"row": row, "currency": _upper(rec.get("currency")),
            "amount": _number(rec.get("amount"), row, "amount", errors, "Cash")}


def _is_empty(values: Iterable[Any]) -> bool:
    return all(v is None or (isinstance(v, str) and not v.strip()) for v in values)


# --------------------------------------------------------------------------- #
# Parsing                                                                     #
# --------------------------------------------------------------------------- #
def _sheet_records(ws) -> list[tuple[int, dict]]:
    rows = ws.iter_rows(values_only=True)
    try:
        header = [_norm_header(h) for h in next(rows)]
    except StopIteration:
        return []
    out = []
    for idx, values in enumerate(rows, start=2):
        if _is_empty(values):
            continue
        out.append((idx, {header[i]: values[i] for i in range(min(len(header), len(values))) if header[i]}))
    return out


def parse_xlsx(data: bytes) -> ParsedFile:
    parsed = ParsedFile()
    try:
        wb = load_workbook(io.BytesIO(data), read_only=True, data_only=True)
    except Exception:
        parsed.errors.append({"row": None, "field": None, "sheet": None,
                              "message": "The file is not a readable Excel (.xlsx) workbook"})
        return parsed
    names = {n.strip().lower(): n for n in wb.sheetnames}
    if "holdings" not in names and "cash" not in names:
        parsed.errors.append({"row": None, "field": None, "sheet": None,
                              "message": "Sheets 'Holdings' and 'Cash' were not found - use the Fortfolio template"})
        return parsed
    if "holdings" in names:
        for row, rec in _sheet_records(wb[names["holdings"]]):
            parsed.holdings.append(_holding(rec, row, parsed.errors))
    if "cash" in names:
        for row, rec in _sheet_records(wb[names["cash"]]):
            parsed.cash.append(_cash(rec, row, parsed.errors))
    _check_size(parsed)
    return parsed


def parse_csv(data: bytes) -> ParsedFile:
    parsed = ParsedFile()
    try:
        text = data.decode("utf-8-sig")
    except UnicodeDecodeError:
        text = data.decode("cp1255", errors="replace")   # Hebrew Windows Excel default
    reader = csv.reader(io.StringIO(text))
    try:
        header = [_norm_header(h) for h in next(reader)]
    except StopIteration:
        parsed.errors.append({"row": None, "field": None, "sheet": None, "message": "The file is empty"})
        return parsed
    if "row_type" not in header:
        parsed.errors.append({"row": 1, "field": "row_type", "sheet": None,
                              "message": "CSV needs a row_type column (HOLDING or CASH) - use the Fortfolio template"})
        return parsed
    for idx, values in enumerate(reader, start=2):
        if _is_empty(values):
            continue
        rec = {header[i]: values[i] for i in range(min(len(header), len(values)))}
        kind = _upper(rec.get("row_type"))
        if kind == "HOLDING":
            parsed.holdings.append(_holding(rec, idx, parsed.errors))
        elif kind == "CASH":
            parsed.cash.append(_cash(rec, idx, parsed.errors))
        else:
            parsed.errors.append({"row": idx, "field": "row_type", "sheet": None, "message": "row_type must be HOLDING or CASH"})
    _check_size(parsed)
    return parsed


def parse_upload(data: bytes, file_name: str) -> ParsedFile:
    name = (file_name or "").lower()
    if name.endswith(".csv"):
        return parse_csv(data)
    if name.endswith(".xlsx") or data[:2] == b"PK":
        return parse_xlsx(data)
    return ParsedFile(errors=[{"row": None, "field": None, "sheet": None,
                               "message": "Unsupported file type - upload .xlsx or .csv"}])


def _check_size(parsed: ParsedFile) -> None:
    if len(parsed.holdings) + len(parsed.cash) > MAX_ROWS:
        parsed.errors.append({"row": None, "field": None, "sheet": None,
                              "message": f"Too many rows (max {MAX_ROWS})"})
    if not parsed.holdings and not parsed.cash and not parsed.errors:
        parsed.errors.append({"row": None, "field": None, "sheet": None, "message": "The file has no holdings or cash rows"})


# --------------------------------------------------------------------------- #
# Writing (template + export share one layout)                                #
# --------------------------------------------------------------------------- #
_HEADER_FILL = PatternFill("solid", fgColor="1F3A5F")
_HEADER_FONT = Font(bold=True, color="FFFFFF")


def _header(ws, columns: list[str], widths: list[int]) -> None:
    ws.append(columns)
    for i, cell in enumerate(ws[1], start=0):
        cell.fill, cell.font = _HEADER_FILL, _HEADER_FONT
        ws.column_dimensions[cell.column_letter].width = widths[i]
    ws.freeze_panes = "A2"


def _dropdown(ws, col_letter: str, values: list[str]) -> None:
    dv = DataValidation(type="list", formula1='"' + ",".join(values) + '"', allow_blank=True)
    dv.error, dv.errorTitle = "Pick a value from the list", "Fortfolio"
    ws.add_data_validation(dv)
    dv.add(f"{col_letter}2:{col_letter}{MAX_ROWS + 1}")


def build_workbook(holdings: list[dict] | None = None, cash: list[dict] | None = None,
                   log: list[dict] | None = None, exported_at: str | None = None) -> bytes:
    wb = Workbook()
    ins = wb.active
    ins.title = "Instructions"
    for left, right in INSTRUCTIONS:
        ins.append([left, right])
    ins["A1"].font = Font(bold=True, size=14)
    for r in range(1, ins.max_row + 1):
        if ins.cell(r, 2).value == "Rules":
            ins.cell(r, 1).font = ins.cell(r, 2).font = Font(bold=True)
        ins.cell(r, 2).alignment = Alignment(wrap_text=True, vertical="top")
    if exported_at:
        ins.append([])
        ins.append(["Exported at", exported_at])
    ins.column_dimensions["A"].width = 20
    ins.column_dimensions["B"].width = 110

    hs = wb.create_sheet("Holdings")
    _header(hs, HOLDING_COLUMNS, [12, 11, 12, 14, 10, 10, 12, 15, 11, 9, 14, 9, 24])
    for col, values in (("B", EXCHANGES), ("C", LAYERS), ("D", ASSET_TYPES), ("I", MOATS), ("J", YES_NO),
                        ("K", EXPOSURES), ("L", REGIONS)):
        _dropdown(hs, col, values)
    for h in holdings or []:
        hs.append([h.get("ticker"), h.get("exchange"), h.get("layer"), h.get("asset_type"), h.get("currency"),
                   h.get("units"), h.get("avg_cost"), h.get("purchase_date"), h.get("moat"),
                   "YES" if h.get("legacy") else "NO", h.get("exposure"), h.get("region"), h.get("benchmark")])

    cs = wb.create_sheet("Cash")
    _header(cs, CASH_COLUMNS, [10, 14])
    for c in cash or []:
        cs.append([c.get("currency"), c.get("amount")])

    ls = wb.create_sheet("Log")
    _header(ls, LOG_COLUMNS, [28, 9, 28, 60])
    for e in log or []:
        summary = e.get("summary")
        ls.append([str(e.get("occurred_at", "")), e.get("kind"), e.get("file_name"),
                   json.dumps(summary, ensure_ascii=False) if isinstance(summary, (dict, list)) else summary])

    out = io.BytesIO()
    wb.save(out)
    return out.getvalue()


def build_template() -> bytes:
    return build_workbook()


def build_export_xlsx(export: dict) -> bytes:
    return build_workbook(export.get("holdings"), export.get("cash"), export.get("log"), str(export.get("exported_at", "")))


def build_export_csv(export: dict) -> bytes:
    out = io.StringIO()
    w = csv.writer(out)
    w.writerow(["row_type"] + HOLDING_COLUMNS + ["amount"])
    for h in export.get("holdings") or []:
        w.writerow(["HOLDING", h.get("ticker"), h.get("exchange"), h.get("layer"), h.get("asset_type"),
                    h.get("currency"), h.get("units"), h.get("avg_cost"), h.get("purchase_date"),
                    h.get("moat"), "YES" if h.get("legacy") else "NO",
                    h.get("exposure"), h.get("region"), h.get("benchmark"), ""])
    for c in export.get("cash") or []:
        w.writerow(["CASH", "", "", "", "", c.get("currency"), "", "", "", "", "", "", "", "", c.get("amount")])
    return ("﻿" + out.getvalue()).encode("utf-8")   # BOM so Excel opens UTF-8 correctly
