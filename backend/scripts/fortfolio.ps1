# Fortfolio - local command tool for templates, settings, import and export (Phase 4a).
#
# Requires the local server to be running (uvicorn app.main:app --port 8000).
# Files are saved to / read from your Downloads folder by default.
#
# Usage (one action per run):
#   $F = "C:\Users\Sivan\Documents\Fortfolio\backend\scripts\fortfolio.ps1"
#   powershell -ExecutionPolicy Bypass -File $F -Action status
#   powershell -ExecutionPolicy Bypass -File $F -Action template              (download the import template)
#   powershell -ExecutionPolicy Bypass -File $F -Action settings
#   powershell -ExecutionPolicy Bypass -File $F -Action set-template -Template HYPER_QUALITY
#   powershell -ExecutionPolicy Bypass -File $F -Action preview -File "C:\...\my_portfolio.xlsx"
#   powershell -ExecutionPolicy Bypass -File $F -Action commit  -File "C:\...\my_portfolio.xlsx"
#   powershell -ExecutionPolicy Bypass -File $F -Action review
#   powershell -ExecutionPolicy Bypass -File $F -Action export [-Format csv]
#   powershell -ExecutionPolicy Bypass -File $F -Action set-date -Ticker INTU -Date 2026-11-28
#   powershell -ExecutionPolicy Bypass -File $F -Action set-setting -Name operational_cash_buffer -Value 300
#   powershell -ExecutionPolicy Bypass -File $F -Action set-price -Ticker 5127527 -Value 2.513 -Date 2026-12-04
#   powershell -ExecutionPolicy Bypass -File $F -Action set-rule -Name INDUSTRY_CAP_PCT -Value 40     (or BORDERLINE_BAND_PTS)
#   powershell -ExecutionPolicy Bypass -File $F -Action set-industry -Ticker PAYX -Group "Software - Application"  (-Group "" clears)
#   powershell -ExecutionPolicy Bypass -File $F -Action mark-review -Ticker INTU -Kind BORDERLINE -Note "what you checked"
#   powershell -ExecutionPolicy Bypass -File $F -Action set-exposure -Ticker 5127527 -Bucket US_EQUITY -Region US -Benchmark "S&P 500"
#   powershell -ExecutionPolicy Bypass -File $F -Action set-core-targets -Preset CUSTOM -Targets "US_EQUITY=65,INTL_EQUITY=25,BONDS=10"
#   powershell -ExecutionPolicy Bypass -File $F -Action set-preferred -Ticker BND
#   powershell -ExecutionPolicy Bypass -File $F -Action core                    (where the next Core money goes)
#   powershell -ExecutionPolicy Bypass -File $F -Action entry-review -Ticker FICO -Cause "why it fell" -Moat NARROW -RoicChecked
#   powershell -ExecutionPolicy Bypass -File $F -Action set-rule -Name DEEP_DRAWDOWN_PCT -Value 40    (or DEEP_Z_THRESHOLD -2.0)
#   powershell -ExecutionPolicy Bypass -File $F -Action set-rule -Name EARNINGS_WINDOW_SESSIONS -Value 10   (0-20, 0 = off)
#   powershell -ExecutionPolicy Bypass -File $F -Action cash-plan                (today's plan: trades the rules allow, or why none)
#   powershell -ExecutionPolicy Bypass -File $F -Action set-cash -Schedule DAILY -DepositDay 11 -WaitDays 3
#   Ledger (what happened at the broker; every rule applies):
#   ... -Action deposit   -Amount 10000 -Currency ILS [-Date 2026-12-13] [-Note "monthly deposit"]
#   ... -Action exchange  -Amount 10000 -Currency ILS -ToCurrency USD -Received 3048.78 [-Fee 0]
#   ... -Action buy       -Ticker BND -Units 32 -Price 71.25 -Fee 7.5 [-Override "reason"] [-Date ...]
#   ... -Action sell      -Ticker BND -Units 10 -Price 72 -Fee 7.5
#   ... -Action dividend  -Ticker BND -Amount 12.5
#   ... -Action withdraw  -Amount 500 -Currency USD
#   ... -Action reconcile -Amount 3 -Currency ILS -Direction OUT -Category FEES [-Note "..."]
#   ... -Action ledger                     (latest 20 entries)
#   Moat evidence (data-based suggestion; your rating is the only one the rules use):
#   ... -Action moat                       (all your stocks: your rating vs the suggestion)
#   ... -Action moat -Ticker INTU          (full evidence + decision history)
#   ... -Action moat-preview -Ticker "MA,V,FICO,MCO"   (live from FMP, nothing stored - also for candidates)
#   ... -Action confirm-moat -Ticker INTU -Moat NARROW [-Note "why"]
#
# preview / commit / review also save the full result to Documents\Fortfolio\personal\reports
# (a readable .txt and the raw .json) - that folder is never committed to GitHub.

param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("status", "template", "settings", "set-template", "preview", "commit", "review", "export", "set-date", "set-setting", "set-price", "set-rule", "set-industry", "mark-review",
                 "set-exposure", "set-core-targets", "set-preferred", "core", "entry-review", "cash-plan", "set-cash",
                 "deposit", "withdraw", "exchange", "buy", "sell", "dividend", "reconcile", "ledger",
                 "moat", "moat-preview", "confirm-moat")]
    [string]$Action,
    [string]$File = "",
    [ValidateSet("TACTICAL_MOMENTUM", "HYPER_QUALITY", "ABSOLUTE_PASSIVE")]
    [string]$Template = "",
    [ValidateSet("xlsx", "csv")]
    [string]$Format = "xlsx",
    [string]$Ticker = "",
    [string]$Date = "",
    [string]$Name = "",
    [string]$Value = "",
    [string]$Group = "",
    [ValidateSet("", "BORDERLINE", "DATA_SUSPECT")]
    [string]$Kind = "",
    [string]$Note = "",
    [ValidateSet("", "US_EQUITY", "INTL_EQUITY", "BONDS", "HOME_EQUITY", "LOCAL_BONDS")]
    [string]$Bucket = "",
    [ValidateSet("", "US", "INTL", "IL", "GLOBAL")]
    [string]$Region = "",
    [string]$Benchmark = "",
    [ValidateSet("", "GLOBAL_THREE_FUND", "US_TILTED", "EQUITY_ONLY", "CAUTIOUS", "CUSTOM")]
    [string]$Preset = "",
    [string]$Targets = "",
    [string]$Cause = "",
    [ValidateSet("", "WIDE", "NARROW", "NONE")]
    [string]$Moat = "",
    [switch]$RoicChecked,
    [ValidateSet("", "OFF", "DAILY", "WEEKLY")]
    [string]$Schedule = "",
    [int]$DepositDay = 0,
    [int]$WaitDays = -1,
    [double]$Amount = 0,
    [string]$Currency = "",
    [string]$ToCurrency = "",
    [double]$Received = 0,
    [double]$Units = 0,
    [double]$Price = 0,
    [double]$Fee = -1,
    [string]$Override = "",
    [ValidateSet("", "IN", "OUT")]
    [string]$Direction = "",
    [ValidateSet("", "INTEREST", "FEES", "DIVIDEND_TAX", "FX", "UNEXPLAINED")]
    [string]$Category = ""
)

$ErrorActionPreference = "Stop"
$base = "http://localhost:8000"
$reports = Join-Path $PSScriptRoot "..\..\personal\reports"
$downloads = Join-Path $env:USERPROFILE "Downloads"
$envFile = Join-Path $PSScriptRoot "..\.env"

if (-not (Test-Path $envFile)) { Write-Host "ERROR: backend\.env was not found." -ForegroundColor Red; exit 1 }
$settings = @{}
Get-Content $envFile | ForEach-Object {
    if ($_ -match '^\s*([A-Z_]+)\s*=\s*(.*)\s*$') { $settings[$Matches[1]] = $Matches[2].Trim() }
}
# Note: PowerShell variable names ignore case - never reuse a parameter name ($Name, $File...) here.
foreach ($requiredKey in @("SUPABASE_URL", "SUPABASE_ANON_KEY")) {
    if (-not $settings[$requiredKey]) { Write-Host "ERROR: $requiredKey is missing in backend\.env." -ForegroundColor Red; exit 1 }
}
try { Invoke-RestMethod -Uri "$base/ping" -TimeoutSec 5 | Out-Null } catch {
    Write-Host "ERROR: the local Fortfolio server is not running." -ForegroundColor Red
    Write-Host "Start it in another terminal: .\.venv\Scripts\python.exe -m uvicorn app.main:app --port 8000"
    exit 1
}
if ($Action -in @("preview", "commit")) {
    if (-not $File -or -not (Test-Path $File)) {
        Write-Host "ERROR: give the file to import with -File ""full path"" (the file was not found)." -ForegroundColor Red; exit 1
    }
}
if ($Action -eq "set-date" -and (-not $Ticker -or $Date -notmatch '^\d{4}-\d{2}-\d{2}$')) {
    Write-Host "ERROR: add -Ticker INTU -Date 2026-11-28 (date as YYYY-MM-DD)" -ForegroundColor Red; exit 1
}
if ($Action -eq "set-price" -and (-not $Ticker -or $Value -eq "" -or $Date -notmatch '^\d{4}-\d{2}-\d{2}$')) {
    Write-Host "ERROR: add -Ticker 5127527 -Value 2.513 -Date 2026-12-04 (price in shekels, date as YYYY-MM-DD)" -ForegroundColor Red; exit 1
}
if ($Action -eq "set-setting" -and (-not $Name -or $Value -eq "")) {
    Write-Host "ERROR: add -Name <setting> -Value <value>, e.g. -Name operational_cash_buffer -Value 300" -ForegroundColor Red; exit 1
}
if ($Action -eq "set-rule" -and ($Name -notin @("INDUSTRY_CAP_PCT", "BORDERLINE_BAND_PTS", "DEEP_Z_THRESHOLD", "DEEP_DRAWDOWN_PCT", "EARNINGS_WINDOW_SESSIONS") -or $Value -eq "")) {
    Write-Host "ERROR: add -Name INDUSTRY_CAP_PCT (25-60), BORDERLINE_BAND_PTS (1-5), DEEP_Z_THRESHOLD (-3.0 to -1.5), DEEP_DRAWDOWN_PCT (25-60) or EARNINGS_WINDOW_SESSIONS (0-20), and -Value <number>" -ForegroundColor Red; exit 1
}
if ($Action -eq "entry-review" -and (-not $Ticker -or -not $Cause.Trim() -or -not $Moat -or -not $RoicChecked)) {
    Write-Host "ERROR: add -Ticker FICO -Cause ""why the price fell"" -Moat NARROW (WIDE / NARROW / NONE) -RoicChecked (only after you checked the ROIC trend; optional -Note)" -ForegroundColor Red; exit 1
}
if ($Action -eq "moat-preview" -and -not $Ticker) {
    Write-Host "ERROR: add -Ticker ""MA,V,FICO"" (1-20 US tickers, comma-separated)" -ForegroundColor Red; exit 1
}
if ($Action -eq "confirm-moat" -and (-not $Ticker -or -not $Moat)) {
    Write-Host "ERROR: add -Ticker INTU -Moat NARROW (WIDE / NARROW / NONE; optional -Note ""why"")" -ForegroundColor Red; exit 1
}
if ($Action -eq "set-industry" -and (-not $Ticker -or -not $PSBoundParameters.ContainsKey("Group"))) {
    Write-Host "ERROR: add -Ticker PAYX -Group ""industry name"" (use -Group """" to go back to the data provider's industry)" -ForegroundColor Red; exit 1
}
if ($Action -eq "mark-review" -and (-not $Ticker -or -not $Kind -or -not $Note.Trim())) {
    Write-Host "ERROR: add -Ticker INTU -Kind BORDERLINE (or DATA_SUSPECT) -Note ""what you checked""" -ForegroundColor Red; exit 1
}
if ($Action -eq "set-exposure" -and (-not $Ticker -or -not $Bucket)) {
    Write-Host "ERROR: add -Ticker 5127527 -Bucket US_EQUITY (what the fund HOLDS; optional -Region US -Benchmark ""S&P 500"")" -ForegroundColor Red; exit 1
}
if ($Action -eq "set-core-targets" -and (-not $Preset -or ($Preset -eq "CUSTOM" -and -not $Targets))) {
    Write-Host "ERROR: add -Preset US_TILTED (or GLOBAL_THREE_FUND, EQUITY_ONLY, CAUTIOUS), or -Preset CUSTOM -Targets ""US_EQUITY=65,INTL_EQUITY=25,BONDS=10""" -ForegroundColor Red; exit 1
}
if ($Action -eq "set-preferred" -and -not $Ticker) {
    Write-Host "ERROR: add -Ticker BND (a classified Core fund)" -ForegroundColor Red; exit 1
}
$ledgerNeeds = @{
    "deposit"   = { $Amount -gt 0 -and $Currency };
    "withdraw"  = { $Amount -gt 0 -and $Currency };
    "exchange"  = { $Amount -gt 0 -and $Currency -and $ToCurrency -and $Received -gt 0 };
    "buy"       = { $Ticker -and $Units -gt 0 -and $Price -gt 0 };
    "sell"      = { $Ticker -and $Units -gt 0 -and $Price -gt 0 };
    "dividend"  = { $Ticker -and $Amount -gt 0 };
    "reconcile" = { $Amount -gt 0 -and $Currency -and $Direction }
}
if ($ledgerNeeds.ContainsKey($Action) -and -not (& $ledgerNeeds[$Action])) {
    Write-Host "ERROR: missing values for '$Action'. Examples are at the top of this file (Amount, Currency, Ticker, Units, Price ...)." -ForegroundColor Red; exit 1
}
if ($Action -eq "set-template" -and -not $Template) {
    Write-Host "ERROR: add -Template TACTICAL_MOMENTUM, HYPER_QUALITY or ABSOLUTE_PASSIVE" -ForegroundColor Red; exit 1
}

# ---- Sign in ----
$email = Read-Host "Fortfolio user e-mail"
$securePassword = Read-Host "Password (hidden)" -AsSecureString
$password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR(
    [Runtime.InteropServices.Marshal]::SecureStringToBSTR($securePassword))
try {
    $body = @{ email = $email; password = $password } | ConvertTo-Json
    $session = Invoke-RestMethod -Method Post -Uri "$($settings['SUPABASE_URL'])/auth/v1/token?grant_type=password" `
        -Headers @{ apikey = $settings["SUPABASE_ANON_KEY"] } -ContentType "application/json" -Body $body
} catch {
    Write-Host "ERROR: sign-in failed. Check the e-mail and password." -ForegroundColor Red; exit 1
} finally { $password = $null }
$auth = @{ Authorization = "Bearer $($session.access_token)" }

function Call($method, $path, $bodyObj = $null) {
    try {
        if ($null -ne $bodyObj) {
            return Invoke-RestMethod -Method $method -Uri "$base$path" -Headers $auth -ContentType "application/json" `
                -Body ($bodyObj | ConvertTo-Json -Depth 6) -TimeoutSec 300
        }
        return Invoke-RestMethod -Method $method -Uri "$base$path" -Headers $auth -TimeoutSec 300
    } catch {
        Write-Host "ERROR calling $path" -ForegroundColor Red
        Write-Host $_.ErrorDetails.Message
        exit 1
    }
}

function Start-Report($kind) {
    New-Item -ItemType Directory -Force -Path $reports | Out-Null
    $script:reportBase = Join-Path (Resolve-Path $reports) ("{0}_{1}" -f $kind, (Get-Date -Format "yyyyMMdd_HHmmss"))
    Start-Transcript -Path "$($script:reportBase).txt" | Out-Null
}

function Stop-Report($result) {
    Stop-Transcript | Out-Null
    $result | ConvertTo-Json -Depth 12 | Out-File -Encoding utf8 "$($script:reportBase).json"
    Write-Host ""
    Write-Host "Full result saved: $($script:reportBase).txt (and .json)" -ForegroundColor Green
}

function Show-Review($review) {
    if ($null -eq $review) { return }
    $t = $review.totals
    Write-Host ""
    Write-Host "Template: $($review.template)   Base currency: $($review.base_currency)" -ForegroundColor Cyan
    Write-Host ("Portfolio: {0:N2}   Invested: {1:N2}   Cash: {2:N2} ({3}%)" -f `
        $t.portfolio_value_base, $t.invested_value_base, $t.cash_base, $t.cash_weight_pct)
    foreach ($layer in $review.layers) {
        Write-Host ""
        Write-Host ("== {0}: target {1}% | actual {2}% | drift {3} points" -f `
            $layer.layer_code, $layer.target_pct, $layer.actual_pct, $layer.drift_pct) -ForegroundColor Cyan
        foreach ($h in $layer.holdings) {
            $zone = if ($h.value_zone) { " | quality: $($h.value_zone)" } else { "" }
            $roic = if ($null -ne $h.roic_ttm_pct) { " | ROIC $($h.roic_ttm_pct)%" } else { "" }
            $lock = if ($h.buy_lock) { " | buy: $($h.buy_lock)" } else { "" }
            Write-Host ("   {0,-9} units {1,-9} price {2,-10} weight {3,6}% | {4}{5}{6}{7}" -f `
                $h.ticker, $h.units, $h.price, $h.weight_pct, $h.defense_status, $lock, $roic, $zone)
        }
    }
    $groups = @($review.concentration)
    if ($groups.Count -gt 0) {
        Write-Host ""
        Write-Host "== Industry concentration (share of the layer; single stocks)" -ForegroundColor Cyan
        foreach ($c in $groups) {
            $state = if ($c.locked) { "LOCKED" } elseif (-not $c.applies) { "cap not active (fewer than 3 stocks)" } else { "open" }
            $color = if ($c.locked) { "Yellow" } else { "Gray" }
            Write-Host ("   {0,-9} {1,-36} {2,6}% of layer (cap {3}%) - {4}  [{5}]" -f `
                $c.layer, $c.industry, $c.share_pct, $c.cap_pct, $state, (($c.tickers) -join ", ")) -ForegroundColor $color
        }
    }
}

function Show-Routing($routing) {
    if ($null -eq $routing) { return }
    Write-Host ""
    Write-Host "== Core: where the next Core money goes" -ForegroundColor Cyan
    foreach ($b in @($routing.buckets)) {
        $pref = if ($b.preferred_ticker) { "preferred $($b.preferred_ticker)" } else { "no preferred fund" }
        Write-Host ("   {0,-12} target {1,6}% | actual {2,6}% | short {3,6} points | {4}" -f `
            $b.bucket, $b.target_pct, $b.actual_pct, $b.shortfall_pts, $pref)
    }
    $un = @($routing.unclassified)
    if ($un.Count -gt 0) { Write-Host ("   Not classified (no new money): {0}" -f (($un | ForEach-Object { $_.ticker }) -join ", ")) -ForegroundColor Yellow }
    $color = if ($routing.status -eq "OK") { "Green" } else { "Yellow" }
    Write-Host ("   Next Core money -> {0} ({1}) - {2} [{3}]" -f $routing.route_ticker, $routing.route_bucket, $routing.reason, $routing.status) -ForegroundColor $color
}

function Show-CashPlan($p) {
    $colors = @{ DEPLOY = "Green"; CORE_ONLY = "Green"; HOLD_CASH = "Yellow"; WAIT_DEPOSIT = "Cyan" }
    Write-Host ""
    Write-Host ("== Cash plan {0}: {1}" -f $p.plan_date, $p.verdict) -ForegroundColor $colors[$p.verdict]
    Write-Host ("   {0}" -f $p.reason)
    $bp = ($p.buying_power.PSObject.Properties | ForEach-Object { "{0} {1}" -f $_.Value, $_.Name }) -join " | "
    Write-Host ("   Buying power (above your buffer): {0}   Minimum trade: US {1} USD, TASE {2} ILS" -f $bp, $p.minimum_trade.US, $p.minimum_trade.TASE)
    if ($p.buying_power_after_trades) {
        $after = ($p.buying_power_after_trades.PSObject.Properties | ForEach-Object { "{0} {1}" -f $_.Value, $_.Name }) -join " | "
        Write-Host ("   Left after the trades below: {0}" -f $after) -ForegroundColor Gray
    }
    foreach ($l in @($p.layers)) {
        Write-Host ("   {0,-10} target {1,5}% | actual {2,6}% | gap {3,6} points" -f $l.layer, $l.target_pct, $l.actual_pct, $l.gap_pts)
    }
    # @(...) around the whole if: Windows PowerShell unrolls a one-item array into a single object.
    $list = @(if ($p.verdict -eq "WAIT_DEPOSIT") { $p.alternative } else { $p.trades })
    if ($list.Count -gt 0) {
        $title = if ($p.verdict -eq "WAIT_DEPOSIT") { "If you do not want to wait, the rules allow:" } else { "Trades the rules allow (you decide):" }
        Write-Host ""; Write-Host ("   {0}" -f $title) -ForegroundColor Cyan
        foreach ($t in $list) {
            $ceiling = if ($t.price_ceiling) { " | price ceiling $($t.price_ceiling)" } else { "" }
            Write-Host ("   {0,-8} {1,-6} {2} units x {3} = {4} {5} (fee {6}, {7}%){8}" -f `
                $t.layer, $t.ticker, $t.units, $t.last_price, $t.amount, $t.currency, $t.est_fee, $t.fee_pct, $ceiling)
            Write-Host ("            {0}; layer after: {1}%" -f $t.why, $t.layer_after_pct) -ForegroundColor Gray
            if ($t.earnings -and $t.earnings.flag -eq "EARNINGS_SOON") {
                Write-Host ("            WARNING: quarterly report {0} (in {1} sessions) - allowed by rule, the report can move the price sharply" -f $t.earnings.report_date, $t.earnings.sessions) -ForegroundColor Yellow
            }
        }
    }
    foreach ($x in @($p.not_placed)) {
        if ($x.reason -eq "BELOW_MINIMUM_TRADE") {
            Write-Host ("   Not placed: {0} {1} - below the minimum trade (room {2} {3}, minimum {4})" -f $x.layer, $x.ticker, $x.max_amount, $x.currency, $x.minimum_trade) -ForegroundColor Yellow
        } else {
            Write-Host ("   Not placed: {0} {1} - {2}" -f $x.layer, $x.ticker, $x.reason) -ForegroundColor Yellow
        }
    }
    foreach ($r in @($p.requires_entry_review)) {
        Write-Host ("   Needs an entry review first: {0} ({1})" -f $r.ticker, (($r.reasons) -join " + ")) -ForegroundColor Yellow
    }
    if ($list.Count -eq 0) {
        foreach ($c in @($p.closest_candidates)) {
            $soon = if ($c.earnings -and $c.earnings.flag -eq "EARNINGS_SOON") { " | report {0} (in {1} sessions)" -f $c.earnings.report_date, $c.earnings.sessions } else { "" }
            Write-Host ("   Closest: {0} {1} Z {2} | Value Zone price gate {3}{4}" -f $c.ticker, $c.classification, $c.z, $c.price_at_z_minus_1, $soon)
        }
    }
    foreach ($n in @($p.notes)) { Write-Host ("   Note: {0}" -f $n) -ForegroundColor Yellow }
    Write-Host ("   {0}" -f $p.wording) -ForegroundColor Gray
}

function Show-Evidence($e, [switch]$Detail) {
    $name = if ($e.ticker) { $e.ticker } else { $e.symbol }
    $sugg = if ($e.suggested_moat) { "{0} ({1}/10)" -f $e.suggested_moat, $e.score } else { "no suggestion ($($e.evidence_status)$($e.status))" }
    $mine = if ($null -ne $e.moat) { "yours {0,-8} " -f $e.moat } else { "" }
    $tag = switch ($e.review_status) { "DIFFERS" { "  <- differs" } "UNRATED" { "  <- not rated yet" } default { "" } }
    Write-Host ("{0,-7} {1}data suggests {2}{3}" -f $name, $mine, $sugg, $tag) -ForegroundColor $(if ($e.review_status -eq "DIFFERS") { "Yellow" } else { "Gray" })
    if (-not $Detail) { return }
    $p = $e.points
    Write-Host ("   ROIC >= 15% in {0} of {1} years (avg {2}%, last 3 years {3}%, lowest {4}%)  -> {5} + trend {6}" -f `
        $e.roic_years_above_15, $e.years_used, $e.roic_window_avg_pct, $e.roic_3y_avg_pct, $e.roic_min_pct, $p.roic_persistence, $p.roic_trend)
    Write-Host ("   Operating margin 5y avg {0}% (spread {1} points)                       -> {2} + stability {3}" -f `
        $e.op_margin_5y_avg_pct, $e.op_margin_5y_std_pts, $p.margin_level, $p.margin_stability)
    Write-Host ("   Revenue grew in {0} of {1} years                                       -> {2}" -f $e.revenue_up_years, $e.revenue_years_compared, $p.revenue_consistency)
    Write-Host ("   Free cash flow / net income 5y avg {0}%                                 -> {1}" -f $e.fcf_conversion_5y_pct, $p.cash_conversion)
    if ($e.roic_by_year) {
        $years = ($e.roic_by_year.PSObject.Properties | Sort-Object Name | ForEach-Object { "{0}:{1}" -f $_.Name, $_.Value }) -join "  "
        Write-Host "   ROIC by year: $years"
    }
    $capText = @{ "ROIC_NOT_PERSISTENT" = "ROIC above 15% in fewer than 80% of years"; "ROIC_TREND_DOWN" = "ROIC of the last 3 years is falling";
                  "ROIC_RARELY_ABOVE_15" = "ROIC rarely above 15%" }
    if ($e.cap_reason) { Write-Host ("   Suggestion capped by the ROIC rule: {0}" -f $capText[$e.cap_reason]) -ForegroundColor DarkYellow }
    if ($e.missing) { Write-Host ("   Missing data (scored 0): {0}" -f ($e.missing -join ", ")) -ForegroundColor DarkYellow }
}

function Show-Findings($title, $findings) {
    $list = @($findings)
    if ($list.Count -eq 0) { return }
    Write-Host ""
    Write-Host "$title ($($list.Count)):" -ForegroundColor Yellow
    foreach ($f in $list) {
        $color = if ($f.level -eq "WARN") { "Yellow" } else { "Gray" }
        Write-Host ("   [{0}] {1}" -f $f.level, $f.message) -ForegroundColor $color
    }
}

function Upload($commit) {
    $fileName = Split-Path $File -Leaf
    $path = if ($commit) { "/me/import/commit" } else { "/me/import/preview" }
    $uri = "$base${path}?filename=$([uri]::EscapeDataString($fileName))"
    try {
        return Invoke-RestMethod -Method Post -Uri $uri -Headers $auth -InFile $File `
            -ContentType "application/octet-stream" -TimeoutSec 300
    } catch {
        Write-Host "ERROR uploading the file" -ForegroundColor Red
        Write-Host $_.ErrorDetails.Message
        exit 1
    }
}

switch ($Action) {
    "status" { (Call "Get" "/me/onboarding") | ConvertTo-Json -Depth 6 }
    "settings" { (Call "Get" "/me/settings") | ConvertTo-Json -Depth 6 }
    "set-template" {
        $r = Call "Post" "/me/template" @{ template = $Template }
        Write-Host "Template set: $($r.template) (previous: $($r.previous))" -ForegroundColor Green
        $r.layers | ConvertTo-Json
    }
    "template" {
        $out = Join-Path $downloads "fortfolio_template.xlsx"
        Invoke-WebRequest -Uri "$base/me/import/template" -Headers $auth -OutFile $out | Out-Null
        Write-Host "Template saved: $out" -ForegroundColor Green
    }
    "export" {
        $out = Join-Path $downloads ("fortfolio_export_{0}.{1}" -f (Get-Date -Format "yyyyMMdd_HHmm"), $Format)
        Invoke-WebRequest -Uri "$base/me/export?format=$Format" -Headers $auth -OutFile $out | Out-Null
        Write-Host "Export saved: $out" -ForegroundColor Green
    }
    "set-date" {
        $r = Call "Put" "/me/positions/$Ticker/purchase-date" @{ date = $Date }
        Write-Host ("{0}: purchase date {1} -> {2}" -f $r.ticker, $r.old_date, $r.new_date) -ForegroundColor Green
        if ($null -ne $r.new_peak) {
            Write-Host ("Quality peak since entry: {0} -> {1}" -f $r.old_peak, $r.new_peak)
            if ($r.quality_job.audit_latched) { Write-Host "AUDIT required on this holding (real drawdown from the recalculated peak)." -ForegroundColor Yellow }
        }
    }
    "review" {
        $rv = Call "Get" "/me/portfolio/review"
        Start-Report "review"; Show-Review $rv; Show-Routing $rv.core_routing; Show-Findings "Findings" $rv.findings; Stop-Report $rv
    }
    "set-price" {
        $r = Call "Put" "/me/positions/$Ticker/manual-price" @{ price = [double]$Value; date = $Date }
        Write-Host ("{0}: manual price {1} ILS as of {2}" -f $r.ticker, $r.price, $r.price_date) -ForegroundColor Green
        if ($r.stale) { Write-Host "Note: this date is older than the previous trading day, so the price still shows as not up to date." -ForegroundColor Yellow }
    }
    "set-rule" {
        $r = Call "Put" "/me/rules" @{ setting = $Name; value = [double]$Value; confirm = $false }
        if ($r.requires_confirmation) {
            Write-Host ("Loosening {0}: {1} -> {2}" -f $r.setting, $r.old_value, $r.new_value) -ForegroundColor Yellow
            $unlock = @($r.would_unlock)
            if ($unlock.Count -eq 0) { Write-Host "Nothing would unlock today." }
            foreach ($u in $unlock) {
                if ($r.setting -eq "EARNINGS_WINDOW_SESSIONS") {
                    Write-Host ("   warning would disappear: {0} (report {1}, in {2} sessions)" -f $u.ticker, $u.report_date, $u.sessions)
                } else {
                    Write-Host ("   would unlock: {0} {1} ({2}% of the layer) [{3}]" -f $u.layer, $u.industry, $u.share_pct, (($u.tickers) -join ", "))
                }
            }
            $answer = Read-Host "Type YES to confirm the looser rule (the change is logged)"
            if ($answer -ne "YES") { Write-Host "Cancelled - nothing changed."; exit 0 }
            $r = Call "Put" "/me/rules" @{ setting = $Name; value = [double]$Value; confirm = $true }
        }
        Write-Host ("Saved: {0} {1} -> {2}" -f $r.setting, $r.old_value, $r.new_value) -ForegroundColor Green
    }
    "set-industry" {
        $r = Call "Put" "/me/positions/$Ticker/industry" @{ group = $Group }
        Write-Host ("{0}: industry group for the cap = {1} (data provider: {2})" -f $r.ticker, $r.industry_group, $r.fmp_industry) -ForegroundColor Green
    }
    "mark-review" {
        $r = Call "Post" "/me/positions/$Ticker/review" @{ kind = $Kind; note = $Note }
        Write-Host ("{0}: {1} review recorded. It opens again if {2}." -f $r.ticker, $r.kind, $r.reopens_if) -ForegroundColor Green
    }
    "set-exposure" {
        $payload = @{ bucket = $Bucket }
        if ($Region) { $payload.region = $Region }
        if ($Benchmark) { $payload.benchmark = $Benchmark }
        $r = Call "Put" "/me/positions/$Ticker/exposure" $payload
        Write-Host ("{0}: holds {1} (region {2}, benchmark {3}); trades in {4}" -f `
            $r.ticker, $r.exposure_bucket, $r.underlying_region, $r.benchmark, $r.trading_currency) -ForegroundColor Green
    }
    "set-core-targets" {
        $payload = @{ preset = $Preset }
        if ($Preset -eq "CUSTOM") {
            $map = @{}
            foreach ($part in ($Targets -split "[,;]")) {
                if (-not $part.Trim()) { continue }
                $kv = $part -split "=", 2
                if ($kv.Count -ne 2) { Write-Host "ERROR: write CLASS=percent, e.g. BONDS=10" -ForegroundColor Red; exit 1 }
                $map[$kv[0].Trim().ToUpper()] = [double]($kv[1].Trim().TrimEnd("%"))
            }
            $payload.targets = $map
        }
        $r = Call "Put" "/me/core/targets" $payload
        Write-Host ("Core targets saved ({0})." -f $r.preset) -ForegroundColor Green
        Show-Routing $r.routing
    }
    "set-preferred" {
        $r = Call "Put" "/me/positions/$Ticker/preferred"
        Write-Host ("{0} now receives new money for {1}." -f $r.ticker, $r.bucket) -ForegroundColor Green
        Show-Routing $r.routing
    }
    "core" { Show-Routing (Call "Get" "/me/core/routing") }
    "cash-plan" {
        $p = Call "Get" "/me/cash-plan"
        Start-Report "cash_plan"; Show-CashPlan $p; Stop-Report $p
    }
    { $_ -in @("deposit", "withdraw", "exchange", "buy", "sell", "dividend", "reconcile") } {
        $types = @{ deposit = "DEPOSIT"; withdraw = "WITHDRAWAL"; exchange = "EXCHANGE"; buy = "BUY"; sell = "SELL";
                    dividend = "DIVIDEND"; reconcile = "RECONCILIATION" }
        $payload = @{ type = $types[$Action] }
        if ($Amount -gt 0) { $payload.amount = $Amount }
        if ($Currency) { $payload.currency = $Currency.ToUpper() }
        if ($Ticker) { $payload.ticker = $Ticker }
        if ($Units -gt 0) { $payload.units = $Units }
        if ($Price -gt 0) { $payload.price = $Price }
        if ($Fee -ge 0) { $payload.fee = $Fee }
        if ($Date) { $payload.date = $Date }
        if ($Note) { $payload.memo = $Note }
        if ($Override) { $payload.override = $Override }
        if ($ToCurrency) { $payload.to_currency = $ToCurrency.ToUpper() }
        if ($Received -gt 0) { $payload.received = $Received }
        if ($Direction) { $payload.direction = $Direction }
        if ($Category) { $payload.category = $Category }
        $r = Call "Post" "/me/ledger" $payload
        $what = if ($r.ticker) { "{0} {1} units {2}" -f $r.type, $r.ticker, $r.units } else { "{0} {1} {2}" -f $r.type, $r.amount, $r.currency }
        Write-Host ("Recorded: {0} ({1})" -f $what, $r.executed_at) -ForegroundColor Green
        $cash = ($r.cash.PSObject.Properties | ForEach-Object { "{0} {1}" -f $_.Value, $_.Name }) -join " | "
        Write-Host ("Cash in the ledger now: {0}" -f $cash)
    }
    "ledger" {
        $ledgerList = Call "Get" "/me/ledger?limit=20"   # PowerShell 5.1: a JSON array arrives as ONE object
        foreach ($e in $ledgerList) {
            $line = "{0}  {1,-14} {2,-8} {3,10} {4} {5}" -f ([datetime]$e.executed_at).ToString("yyyy-MM-dd HH:mm"), `
                $e.transaction_type, $e.asset_symbol, $e.total_amount, $e.currency, `
                $(if ($e.quantity) { "($($e.quantity) x $($e.price_per_unit))" } else { "" })
            if ($e.fee -gt 0) { $line += " fee $($e.fee)" }
            if ($e.override_reason) { $line += " | override: $($e.override_reason)" }
            if ($e.memo) { $line += " | $($e.memo)" }
            Write-Host $line
        }
    }
    "set-cash" {
        $payload = @{}
        if ($Schedule) { $payload.schedule = $Schedule }
        if ($DepositDay -gt 0) { $payload.deposit_day = $DepositDay }
        if ($WaitDays -ge 0) { $payload.wait_days = $WaitDays }
        if ($payload.Count -eq 0) { Write-Host "ERROR: add -Schedule DAILY and/or -DepositDay 11 and/or -WaitDays 3" -ForegroundColor Red; exit 1 }
        $r = Call "Put" "/me/cash-settings" $payload
        Write-Host ("Cash plan: {0}; deposit day {1}; waits {2} days before it." -f $r.schedule, $r.deposit_day, $r.wait_days) -ForegroundColor Green
    }
    "moat" {
        $path = if ($Ticker) { "/me/moat?ticker=$Ticker" } else { "/me/moat" }
        $r = Call "Get" $path
        Write-Host "Data-based Moat evidence (a suggestion only - your rating is what the rules use):" -ForegroundColor Cyan
        foreach ($e in @($r.items)) { if ($Ticker) { Show-Evidence $e -Detail } else { Show-Evidence $e } }
        if ($Ticker -and $r.history) {
            Write-Host ""; Write-Host "Your rating decisions:" -ForegroundColor Cyan
            foreach ($d in @($r.history)) {
                Write-Host ("  {0}  {1,-8} {2} -> {3}  (suggestion then: {4} {5}/10){6}" -f ([datetime]$d.decided_at).ToString("yyyy-MM-dd"),
                    $d.source, $d.previous_moat, $d.moat, $d.suggested_moat, $d.evidence_score, $(if ($d.note) { " | $($d.note)" } else { "" }))
            }
        }
        if (-not $Ticker) { Write-Host ""; Write-Host "Details for one stock: -Action moat -Ticker INTU" }
    }
    "moat-preview" {
        Write-Host "Computing live from FMP (nothing is stored)..." -ForegroundColor Cyan
        $previewList = Call "Get" "/me/moat-preview?symbols=$Ticker"   # PowerShell 5.1: a JSON array arrives as ONE object
        foreach ($e in $previewList) {
            if ($e.status -eq "ERROR") { Write-Host ("{0}: data provider error ({1})" -f $e.symbol, $e.error) -ForegroundColor Red; continue }
            Show-Evidence $e -Detail; Write-Host ""
        }
    }
    "confirm-moat" {
        $payload = @{ moat = $Moat }
        if ($Note) { $payload.note = $Note }
        $r = Call "Post" "/me/positions/$Ticker/moat" $payload
        Write-Host $r.message -ForegroundColor $(if ($r.agrees -eq $false) { "Yellow" } else { "Green" })
    }
    "entry-review" {
        $payload = @{ cause = $Cause; moat = $Moat; roic_checked = [bool]$RoicChecked }
        if ($Note) { $payload.note = $Note }
        $r = Call "Post" "/me/positions/$Ticker/entry-review" $payload
        if ($r.outcome -eq "PASSED") {
            Write-Host ("{0}: entry review recorded (Moat {1}), valid until {2}." -f $r.ticker, $r.moat, $r.valid_until) -ForegroundColor Green
            Write-Host ("ROIC TTM {0}% / last annual {1}%. It opens again if {2}." -f $r.roic_ttm_pct, $r.roic_annual_pct, $r.reopens_if)
        } else {
            Write-Host ("{0}: Moat re-rated NONE - the stock is now Invalidated by your rules." -f $r.ticker) -ForegroundColor Yellow
        }
    }
    "set-setting" {
        $num = 0.0
        $val = if ([double]::TryParse($Value, [ref]$num)) { $num } else { $Value }
        $r = Call "Put" "/me/settings" @{ $Name = $val }
        Write-Host "Saved: $Name = $($r.settings.$Name)" -ForegroundColor Green
    }
    "preview" {
        $r = Upload $false
        Start-Report "preview"
        if (-not $r.ok) { Show-Findings "The file has errors - nothing was recorded" ($r.errors | ForEach-Object {
            [pscustomobject]@{ level = "ERROR"; message = ("row {0} {1}: {2}" -f $_.row, $_.field, $_.message) } }); Stop-Report $r; exit 1 }
        Write-Host "PREVIEW ONLY - nothing was recorded." -ForegroundColor Green
        $c = $r.counts
        Write-Host ("Would record: {0} new assets, {1} updated, {2} opening positions, {3} opening cash rows" -f `
            $c.assets_created, $c.assets_updated, $c.opening_positions, $c.opening_cash_rows)
        if (@($r.market_data.quotes_failed).Count -gt 0) {
            Write-Host "No live price for: $($r.market_data.quotes_failed -join ', ')" -ForegroundColor Yellow
        }
        Show-Review $r.review
        Show-Findings "Import findings" $r.import_findings
        Show-Findings "Portfolio findings" $r.review.findings
        Write-Host ""
        Write-Host "If this looks right, run the same command with -Action commit." -ForegroundColor Green
        Stop-Report $r
    }
    "commit" {
        $answer = Read-Host "This RECORDS the file in your Fortfolio ledger. Type YES to continue"
        if ($answer -ne "YES") { Write-Host "Cancelled - nothing was recorded."; exit 0 }
        $r = Upload $true
        Start-Report "commit"
        if (-not $r.ok) { Show-Findings "The file has errors - nothing was recorded" ($r.errors | ForEach-Object {
            [pscustomobject]@{ level = "ERROR"; message = ("row {0} {1}: {2}" -f $_.row, $_.field, $_.message) } }); Stop-Report $r; exit 1 }
        $c = $r.counts
        Write-Host ("Recorded: {0} new assets, {1} updated, {2} opening positions, {3} opening cash rows" -f `
            $c.assets_created, $c.assets_updated, $c.opening_positions, $c.opening_cash_rows) -ForegroundColor Green
        Show-Review $r.review
        Show-Findings "Import findings" $r.import_findings
        Show-Findings "Portfolio findings" $r.review.findings
        Stop-Report $r
    }
}
