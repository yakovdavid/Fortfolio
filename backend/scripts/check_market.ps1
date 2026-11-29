# Fortfolio - local check of the Phase 3a market-data layer (FMP).
#
# What it does:
#   1. Reads BACKEND_API_KEY from backend\.env and checks FMP_API_KEY is present
#      (keys are never printed).
#   2. Asks the local server to fetch daily closes + fundamentals for one symbol.
#   3. Prints what was stored: fundamentals and price statistics.
#
# Requires the local server to be running (uvicorn app.main:app --port 8000).
# Usage (from the backend folder):
#   powershell -ExecutionPolicy Bypass -File .\scripts\check_market.ps1
#   powershell -ExecutionPolicy Bypass -File .\scripts\check_market.ps1 -Symbol FICO

param(
    [string]$Symbol = "ZTS"
)

$ErrorActionPreference = "Stop"
$envFile = Join-Path $PSScriptRoot "..\.env"
if (-not (Test-Path $envFile)) {
    Write-Host "ERROR: backend\.env was not found." -ForegroundColor Red
    exit 1
}

$settings = @{}
Get-Content $envFile | ForEach-Object {
    if ($_ -match '^\s*([A-Z_]+)\s*=\s*(.*)\s*$') { $settings[$Matches[1]] = $Matches[2].Trim() }
}
$apiKey = $settings["BACKEND_API_KEY"]
if (-not $apiKey) {
    Write-Host "ERROR: BACKEND_API_KEY is missing in backend\.env." -ForegroundColor Red
    exit 1
}
if (-not $settings["FMP_API_KEY"]) {
    Write-Host "ERROR: FMP_API_KEY is missing in backend\.env (add the line FMP_API_KEY=... and save)." -ForegroundColor Red
    exit 1
}

try {
    Invoke-RestMethod -Uri "http://localhost:8000/ping" -TimeoutSec 5 | Out-Null
} catch {
    Write-Host "ERROR: the local Fortfolio server is not running." -ForegroundColor Red
    Write-Host "Start it in another terminal: .\.venv\Scripts\python.exe -m uvicorn app.main:app --port 8000"
    exit 1
}

$headers = @{ "X-API-Key" = $apiKey }
$base = "http://localhost:8000/internal"

function Call($method, $uri) {
    try {
        return Invoke-RestMethod -Method $method -Uri $uri -Headers $headers -TimeoutSec 120
    } catch {
        Write-Host "ERROR calling $uri" -ForegroundColor Red
        Write-Host $_.ErrorDetails.Message
        exit 1
    }
}

Write-Host "1/3 Fetching daily closes for $Symbol (first run downloads ~3 years) ..." -ForegroundColor Green
(Call "Post" "$base/sync/closes?symbol=$Symbol") | ConvertTo-Json -Depth 6

Write-Host ""
Write-Host "2/3 Fetching fundamentals for $Symbol ..." -ForegroundColor Green
(Call "Post" "$base/sync/fundamentals?symbol=$Symbol&force=true") | ConvertTo-Json -Depth 6

Write-Host ""
Write-Host "3/3 What is stored for $Symbol :" -ForegroundColor Green
(Call "Get" "$base/fundamentals/$Symbol") | ConvertTo-Json -Depth 6
