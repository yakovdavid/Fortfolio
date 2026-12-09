"""Phase 4a: import template, file parsing and export round trip (no network)."""
import io
from datetime import date

from openpyxl import Workbook, load_workbook

from app.transfer_files import (
    HOLDING_COLUMNS,
    build_export_csv,
    build_export_xlsx,
    build_template,
    parse_csv,
    parse_upload,
    parse_xlsx,
)

EXPORT = {
    "exported_at": "2026-11-30T20:00:00+00:00",
    "holdings": [
        {"ticker": "MA", "exchange": "NYSE", "layer": "QUALITY", "asset_type": "STOCK", "currency": "USD",
         "units": 5, "avg_cost": 495.55, "purchase_date": "2025-01-02", "moat": "WIDE", "legacy": False},
        {"ticker": "5127527", "exchange": "TASE", "layer": "CORE", "asset_type": "MUTUAL_FUND", "currency": "ILS",
         "units": 1000.5, "avg_cost": 2.5275, "purchase_date": None, "moat": "UNRATED", "legacy": False},
        {"ticker": "DE", "exchange": "NYSE", "layer": "QUALITY", "asset_type": "STOCK", "currency": "USD",
         "units": 2, "avg_cost": 560.61, "purchase_date": "2024-03-01", "moat": "NARROW", "legacy": True},
    ],
    "cash": [{"currency": "ILS", "amount": 3000}, {"currency": "USD", "amount": 5000}],
    "log": [{"occurred_at": "2026-11-30T19:00:00+00:00", "kind": "IMPORT", "file_name": "p.xlsx",
             "summary": {"assets_created": 3}}],
}


def _wb_bytes(holdings_rows, cash_rows=None, holdings_header=None):
    wb = Workbook()
    hs = wb.active
    hs.title = "Holdings"
    hs.append(holdings_header or HOLDING_COLUMNS)
    for r in holdings_rows:
        hs.append(r)
    cs = wb.create_sheet("Cash")
    cs.append(["currency", "amount"])
    for r in cash_rows or []:
        cs.append(r)
    out = io.BytesIO()
    wb.save(out)
    return out.getvalue()


def test_template_layout():
    wb = load_workbook(io.BytesIO(build_template()))
    assert wb.sheetnames == ["Instructions", "Holdings", "Cash", "Log"]
    assert [c.value for c in wb["Holdings"][1]] == HOLDING_COLUMNS
    assert [c.value for c in wb["Cash"][1]] == ["currency", "amount"]
    assert len(wb["Holdings"].data_validations.dataValidation) == 7      # dropdowns (incl. exposure, region)
    first_col = [wb["Instructions"].cell(r, 1).value for r in range(1, 60)]
    assert "avg_cost" in first_col and "Log sheet" in first_col and "on import" in first_col
    assert wb["Holdings"].max_row == 1                                    # no example rows to import by mistake


def test_empty_template_is_rejected_with_a_clear_message():
    parsed = parse_xlsx(build_template())
    assert parsed.errors and "no holdings or cash" in parsed.errors[0]["message"]


def test_export_round_trip_xlsx():
    parsed = parse_xlsx(build_export_xlsx(EXPORT))
    assert parsed.errors == []
    ma = parsed.holdings[0]
    assert ma == {"row": 2, "ticker": "MA", "exchange": "NYSE", "layer_code": "QUALITY", "asset_type": "STOCK",
                  "currency": "USD", "units": 5.0, "avg_cost": 495.55, "purchase_date": "2025-01-02",
                  "moat": "WIDE", "is_legacy": False,
                  "exposure_bucket": None, "underlying_region": None, "benchmark": None}
    assert parsed.holdings[1]["ticker"] == "5127527" and parsed.holdings[1]["purchase_date"] is None
    assert parsed.holdings[2]["is_legacy"] is True
    assert parsed.cash == [{"row": 2, "currency": "ILS", "amount": 3000.0}, {"row": 3, "currency": "USD", "amount": 5000.0}]
    wb = load_workbook(io.BytesIO(build_export_xlsx(EXPORT)))
    assert wb["Log"].max_row == 2 and wb["Log"]["B2"].value == "IMPORT"


def test_export_round_trip_csv():
    parsed = parse_csv(build_export_csv(EXPORT))
    assert parsed.errors == []
    assert [h["ticker"] for h in parsed.holdings] == ["MA", "5127527", "DE"]
    assert parsed.cash[1]["amount"] == 5000.0


def test_cell_conversion_and_aliases():
    data = _wb_bytes(
        [["5127527.ta", "tase", "core", "mutual_fund", "ils", "1,000.5", "₪2.5275", "01/06/2025", None, "כן"],
         [5127528.0, "TASE", "CORE", "ETF", "ILS", 10, 3, date(2025, 6, 2), "", "no"]],
        [["usd", "5,000"]],
    )
    parsed = parse_xlsx(data)
    assert parsed.errors == []
    a, b = parsed.holdings
    assert (a["ticker"], a["exchange"], a["units"], a["avg_cost"], a["purchase_date"], a["is_legacy"]) == \
           ("5127527", "TASE", 1000.5, 2.5275, "2025-06-01", True)
    assert b["ticker"] == "5127528" and b["purchase_date"] == "2025-06-02" and b["is_legacy"] is False
    assert parsed.cash[0] == {"row": 2, "currency": "USD", "amount": 5000.0}


def test_empty_units_mean_watchlist_and_empty_rows_are_skipped():
    data = _wb_bytes([["ADBE", "NASDAQ", "QUALITY", "STOCK", "USD", None, None, None, "NARROW", None],
                      [None] * 10,
                      ["MA", "NYSE", "QUALITY", "STOCK", "USD", 5, 495.55, None, None, None]])
    parsed = parse_xlsx(data)
    assert parsed.holdings[0]["units"] == 0.0
    assert [h["row"] for h in parsed.holdings] == [2, 4]       # Excel row numbers kept for error messages


def test_unreadable_cells_are_reported_by_row():
    data = _wb_bytes([["MA", "NYSE", "QUALITY", "STOCK", "USD", "five", 495.55, "yesterday", None, "maybe"]])
    errors = parse_xlsx(data).errors
    assert {(e["row"], e["field"]) for e in errors} == {(2, "units"), (2, "purchase_date"), (2, "legacy")}


def test_wrong_files():
    assert "not a readable Excel" in parse_upload(b"PK-garbage", "x.xlsx").errors[0]["message"]
    assert "Unsupported" in parse_upload(b"hello", "x.pdf").errors[0]["message"]
    assert "row_type" in parse_csv(b"ticker,units\nMA,5\n").errors[0]["message"]
    wb = Workbook()
    wb.active.title = "Sheet1"
    out = io.BytesIO()
    wb.save(out)
    assert "were not found" in parse_xlsx(out.getvalue()).errors[0]["message"]


def test_hebrew_windows_csv_encoding():
    text = "row_type,ticker,exchange,layer,asset_type,currency,units,avg_cost,purchase_date,moat,legacy,amount\n" \
           "HOLDING,DE,NYSE,QUALITY,STOCK,USD,2,560.61,,NARROW,כן,\n"
    parsed = parse_csv(text.encode("cp1255"))
    assert parsed.errors == [] and parsed.holdings[0]["is_legacy"] is True


def test_broker_exchange_spellings():
    data = _wb_bytes([["VOO", "AMEX", "CORE", "ETF", "USD", 93, 682.27, None, None, None],
                      ["SCHD", "NYSE Arca", "CORE", "ETF", "USD", 5, 30.98, None, None, None]])
    assert [h["exchange"] for h in parse_xlsx(data).holdings] == ["ARCA", "ARCA"]


def test_exposure_columns_round_trip_and_case():
    rows = [["5127527", "TASE", "CORE", "MUTUAL_FUND", "ILS", 11347, 2.5275, None, None, "NO",
             "us_equity", "us", "S&P 500"]]
    parsed = parse_upload(_wb_bytes(rows), "p.xlsx")
    h = parsed.holdings[0]
    assert (h["exposure_bucket"], h["underlying_region"], h["benchmark"]) == ("US_EQUITY", "US", "S&P 500")
    assert h["currency"] == "ILS"      # trading currency is kept apart from exposure
