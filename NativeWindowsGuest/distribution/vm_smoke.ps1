<#
.SYNOPSIS
Installs the built Windows Velopack Setup.exe silently and launches RockNRoll in interactive Session 1 via Task Scheduler.
#>
param(
    [ValidateSet("stable", "beta")][string]$Channel = "stable",
    [ValidateSet("win-arm64", "win-x64")][string]$Runtime = "win-arm64",
    [switch]$LeaveRunning
)

$ErrorActionPreference = "Stop"

$sessionInfo = quser 2>&1
if ($LASTEXITCODE -ne 0 -or ($sessionInfo | Out-String) -notmatch "Active") {
    throw "No active interactive Windows session found (`quser`). Unlock console Session 1 via qmp-helper.py before running GUI smoke."
}

$setup = "C:\rocknroll-dist\$Runtime\RockNRoll-$Channel-$Runtime-Setup.exe"
if (-not (Test-Path $setup)) {
    throw "Installer missing: $setup"
}

Get-Process -Name RockNRoll -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 1

Write-Host "=== Silent install ($setup) ==="
$p = Start-Process -FilePath $setup -ArgumentList "--silent" -Wait -PassThru
if ($p.ExitCode -ne 0) {
    throw "Setup exited with $($p.ExitCode)"
}

$appDir = Join-Path $env:LOCALAPPDATA "RockNRoll"
$exe = Join-Path $appDir "current\RockNRoll.exe"
if (-not (Test-Path $exe)) {
    throw "Installed exe missing: $exe"
}

$startupLog = Join-Path $appDir "startup.log"
if (Test-Path $startupLog) {
    Remove-Item $startupLog -Force
}

$since = Get-Date
Write-Host "=== Launching RockNRoll via Task Scheduler (/IT Session 1) ==="
schtasks /Create /TN RockNRollGuiSmoke /TR "`"$exe`"" /SC ONCE /ST 23:59 /IT /F | Out-Null
schtasks /Run /TN RockNRollGuiSmoke | Out-Null
Start-Sleep -Seconds 8

$proc = Get-Process -Name RockNRoll -ErrorAction SilentlyContinue
if (-not $proc) {
    throw "RockNRoll process is not running"
}
$proc | Select-Object Id, ProcessName, Responding, MainWindowTitle | Format-List

$errs = Get-WinEvent -FilterHashtable @{ LogName = 'Application'; Level = 2; StartTime = $since } -ErrorAction SilentlyContinue |
    Where-Object { $_.Message -match 'RockNRoll|rocknroll' }
if ($errs) {
    $errs | Select-Object TimeCreated, Id, ProviderName, Message | Format-List
    throw "Application crash/error events detected!"
}
Write-Host "ZERO_CRASH_EVENTS"

if (Test-Path $startupLog) {
    Write-Host "=== startup.log ==="
    Get-Content $startupLog -Tail 40
} else {
    Write-Host "WARNING: startup.log not found at $startupLog"
}

if (-not $LeaveRunning) {
    Get-Process -Name RockNRoll -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    schtasks /Delete /TN RockNRollGuiSmoke /F 2>$null | Out-Null
}
