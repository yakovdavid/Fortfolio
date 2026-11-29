# Fortfolio - local check of the user endpoints (/me/...).
#
# What it does:
#   1. Reads SUPABASE_URL and SUPABASE_ANON_KEY from backend\.env (no keys typed by hand).
#   2. Asks for the e-mail and password of a Supabase test user.
#   3. Signs in to Supabase and calls the local Fortfolio server.
#
# Requires the local server to be running (uvicorn app.main:app --port 8000).
# Usage (from the backend folder):
#   powershell -ExecutionPolicy Bypass -File .\scripts\check_me.ps1
#   powershell -ExecutionPolicy Bypass -File .\scripts\check_me.ps1 -Endpoint summary

param(
    [ValidateSet("buying-power", "summary", "metrics")]
    [string]$Endpoint = "buying-power"
)

$ErrorActionPreference = "Stop"
$envFile = Join-Path $PSScriptRoot "..\.env"
if (-not (Test-Path $envFile)) {
    Write-Host "ERROR: backend\.env was not found." -ForegroundColor Red
    exit 1
}

# Read KEY=VALUE pairs from .env
$settings = @{}
Get-Content $envFile | ForEach-Object {
    if ($_ -match '^\s*([A-Z_]+)\s*=\s*(.*)\s*$') { $settings[$Matches[1]] = $Matches[2].Trim() }
}
$url = $settings["SUPABASE_URL"]
$publishable = $settings["SUPABASE_ANON_KEY"]
if (-not $url -or -not $publishable) {
    Write-Host "ERROR: SUPABASE_URL or SUPABASE_ANON_KEY is missing in backend\.env." -ForegroundColor Red
    exit 1
}

# Is the local server up?
try {
    Invoke-RestMethod -Uri "http://localhost:8000/ping" -TimeoutSec 5 | Out-Null
} catch {
    Write-Host "ERROR: the local Fortfolio server is not running." -ForegroundColor Red
    Write-Host "Start it in another terminal: uvicorn app.main:app --port 8000"
    exit 1
}

$email = Read-Host "Test user e-mail"
$securePassword = Read-Host "Test user password (hidden)" -AsSecureString
$password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR(
    [Runtime.InteropServices.Marshal]::SecureStringToBSTR($securePassword))

try {
    $body = @{ email = $email; password = $password } | ConvertTo-Json
    $session = Invoke-RestMethod -Method Post `
        -Uri "$url/auth/v1/token?grant_type=password" `
        -Headers @{ apikey = $publishable } `
        -ContentType "application/json" -Body $body
} catch {
    Write-Host "ERROR: sign-in failed. Check the e-mail and password of the test user in Supabase (Authentication > Users)." -ForegroundColor Red
    exit 1
} finally {
    $password = $null
}

Write-Host ""
Write-Host "Signed in. Calling /me/$Endpoint ..." -ForegroundColor Green
$result = Invoke-RestMethod -Uri "http://localhost:8000/me/$Endpoint" `
    -Headers @{ Authorization = "Bearer $($session.access_token)" }
$result | ConvertTo-Json -Depth 6
