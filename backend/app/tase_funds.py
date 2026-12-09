"""Israeli mutual fund prices from Bizportal (CR-007, Phase 4d-1).

Yahoo Finance does not list Israeli mutual funds (kranot ne'emanut), so a
fund's 7-digit paper number never prices there. The fund's public quote page
on Bizportal is read instead - ported from the Pipeline app, where it has run
in production. Interim source, like Yahoo: replaced by a licensed feed at the
business-plan stage (spec §15).

A 7-digit TASE number is not proof of a fund (TASE stocks and ETFs use 7-digit
paper numbers too). Bizportal redirects non-fund numbers away from its fund
pages, which is the signal used to fall back to Yahoo (market_data.py).

Prices are returned RAW in agorot, exactly like Yahoo's .TA quotes, so the
SQL view divides by 100 once (golden rule #3).
"""
from __future__ import annotations

import re
from typing import Optional
from urllib.parse import urlparse

import httpx
from bs4 import BeautifulSoup

FUND_SYMBOL_PATTERN = re.compile(r"^(\d{7})\.TA$")
BIZPORTAL_FUND_URL = "https://www.bizportal.co.il/mutualfunds/quote/generalview/{fund_number}"
BIZPORTAL_FUND_PATH_PREFIX = "/mutualfunds/quote/"
REQUEST_TIMEOUT_SECONDS = 10.0

# Hebrew labels on the fund page. The redemption price is what a unit is worth
# when sold (the buy price may include a load), so it is the valuation price.
REDEMPTION_PRICE_LABEL = "מחיר פדיון"
CURRENCY_LABEL = "מטבע"
ILS_CURRENCY_VALUE = 'ש"ח'
RANGE_52W_LABEL = "טווח 52 שבועות"

BROWSER_HEADERS = {
    "User-Agent": ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                   "(KHTML, like Gecko) Chrome/131.0 Safari/537.36"),
    "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
    "Accept-Language": "he-IL,he;q=0.9,en-US;q=0.8,en;q=0.7",
}


class NotAMutualFundError(Exception):
    """Bizportal has no fund page for this number (404 or redirected away):
    it may be a TASE stock or ETF, so the caller tries Yahoo."""


class UnsupportedFundCurrencyError(Exception):
    """A fund priced in a currency other than ILS: not in agorot, so it is
    rejected instead of being mispriced by the agorot conversion."""


def fund_number(symbol: str) -> Optional[str]:
    match = FUND_SYMBOL_PATTERN.match((symbol or "").strip().upper())
    return match.group(1) if match else None


def _number(text: str) -> float:
    cleaned = (text or "").strip().replace(",", "")
    if not cleaned:
        raise ValueError("empty numeric value")
    return float(cleaned)


def parse_fund_page(html: bytes | str, number: str) -> tuple[float, Optional[float]]:
    """(redemption price in agorot, 52-week high in agorot or None)."""
    soup = BeautifulSoup(html, "html.parser")

    label = soup.find("div", class_="label", string=lambda t: t and t.strip() == REDEMPTION_PRICE_LABEL)
    if label is None:
        raise NotAMutualFundError(f"Bizportal page for {number} has no redemption price")
    cell = label.find_next_sibling("div", class_="num")
    if cell is None:
        raise ValueError(f"Bizportal redemption price cell missing for fund {number}")
    price = _number(cell.get_text())
    if price <= 0:
        raise ValueError(f"Bizportal returned a non-positive price ({price}) for fund {number}")

    currency_label = soup.find("dt", string=lambda t: t and t.strip() == CURRENCY_LABEL)
    if currency_label is not None:
        value_cell = currency_label.find_next_sibling("dd")
        value = value_cell.get_text(strip=True) if value_cell else ""
        if value and value != ILS_CURRENCY_VALUE:
            raise UnsupportedFundCurrencyError(f"Fund {number} is priced in '{value}', not ILS")

    high: Optional[float] = None
    range_label = soup.find("dt", string=lambda t: t and t.strip() == RANGE_52W_LABEL)
    if range_label is not None:
        range_cell = range_label.find_next_sibling("dd")
        if range_cell is not None:
            values = []
            for c in range_cell.find_all("div", class_="num"):
                try:
                    values.append(_number(c.get_text()))
                except ValueError:
                    continue
            high = max(values) if values else None
    return price, high


async def fetch_fund_price(number: str) -> tuple[float, Optional[float]]:
    """Fetch and parse one fund page. Raises NotAMutualFundError for non-funds."""
    url = BIZPORTAL_FUND_URL.format(fund_number=number)
    async with httpx.AsyncClient(timeout=REQUEST_TIMEOUT_SECONDS, follow_redirects=True,
                                 headers=BROWSER_HEADERS) as client:
        response = await client.get(url)
    if response.status_code == 404:
        raise NotAMutualFundError(f"Bizportal returned 404 for {number}")
    response.raise_for_status()
    if not urlparse(str(response.url)).path.startswith(BIZPORTAL_FUND_PATH_PREFIX):
        raise NotAMutualFundError(f"Bizportal redirected {number} away from the fund pages")
    # Raw bytes: BeautifulSoup reads the page's own charset (Hebrew labels).
    return parse_fund_page(response.content, number)
