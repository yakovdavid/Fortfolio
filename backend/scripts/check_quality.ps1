# Fortfolio - local check of the Phase 3b Quality endpoints.
#
# What it does:
#   1. Runs the daily Quality job once (internal endpoint, X-API-Key from backend\.env).
#   2. Signs in a Supabase test user and shows the Value Zone check and the audit log.
#
# Requires the local server to be running (uvicorn app.main:app --port 8000).
# Usage:
#   powershell -ExecutionPolicy Bypass -File "C:\Users\Sivan\Documents\Fortfolio\backend\scripts\check_quality.ps1"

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
foreach ($name in @("SUPABASE_URL", "SUPABASE_ANON_KEY", "BACKEND_API_KEY")) {
    if (-not $settings[$name]) {
        Write-Host "ERROR: $name is missing in backend\.env." -ForegroundColor Red
        exit 1
    }
}

try {
    Invoke-RestMethod -Uri "http://localhost:8000/ping" -TimeoutSec 5 | Out-Null
} catch {
    Write-Host "ERROR: the local Fortfolio server is not running." -ForegroundColor Red
    Write-Host "Start it in another terminal: .\.venv\Scripts\python.exe -m uvicorn app.main:app --port 8000"
    exit 1
}

Write-Host "1/3 Running the daily Quality job ..." -ForegroundColor Green
try {
    $job = Invoke-RestMethod -Method Post -Uri "http://localhost:8000/internal/sync/quality" `
        -Headers @{ "X-API-Key" = $settings["BACKEND_API_KEY"] } -TimeoutSec 120
    Write-Host "Quality assets visited: $(@($job).Count)"
    if (@($job).Count -gt 0) { $job | ConvertTo-Json -Depth 6 }
} catch {
    Write-Host "ERROR running the Quality job:" -ForegroundColor Red
    Write-Host $_.ErrorDetails.Message
    exit 1
}

Write-Host ""
$email = Read-Host "Test user e-mail"
$securePassword = Read-Host "Test user password (hidden)" -AsSecureString
$password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR(
    [Runtime.InteropServices.Marshal]::SecureStringToBSTR($securePassword))
try {
    $body = @{ email = $email; password = $password } | ConvertTo-Json
    $session = Invoke-RestMethod -Method Post `
        -Uri "$($settings['SUPABASE_URL'])/auth/v1/token?grant_type=password" `
        -Headers @{ apikey = $settings["SUPABASE_ANON_KEY"] } `
        -ContentType "application/json" -Body $body
} catch {
    Write-Host "ERROR: sign-in failed. Check the test user's e-mail and password." -ForegroundColor Red
    exit 1
} finally {
    $password = $null
}
$auth = @{ Authorization = "Bearer $($session.access_token)" }

Write-Host ""
Write-Host "2/3 Value Zone check (your Quality assets):" -ForegroundColor Green
$vz = Invoke-RestMethod -Uri "http://localhost:8000/me/quality/value-zone" -Headers $auth
Write-Host "Quality assets: $(@($vz).Count)"
if (@($vz).Count -gt 0) { $vz | ConvertTo-Json -Depth 6 }

Write-Host ""
Write-Host "3/3 Audit log:" -ForegroundColor Green
$audits = Invoke-RestMethod -Uri "http://localhost:8000/me/quality/audits" -Headers $auth
Write-Host "Audit entries: $(@($audits).Count)"
if (@($audits).Count -gt 0) { $audits | ConvertTo-Json -Depth 6 }
