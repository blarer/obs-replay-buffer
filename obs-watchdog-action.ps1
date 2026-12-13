# Handles toast button clicks via the obs-watchdog: protocol (HKCU), and the
# tray icon's menu (obs-tray.exe passes -Tray).
#   -Uri  obs-watchdog:relaunch | obs-watchdog:snooze
#   -Tray pause:<minutes> | off | resume
param([string]$Uri, [string]$Tray)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'obs-watchdog-common.ps1')

try {
    if ($Tray) { Invoke-TrayAction $Tray } else { Invoke-ToastAction $Uri }
} catch {
    $src = if ($Tray) { 'tray' } else { 'button' }
    Write-Log $src "ERROR: $($_.Exception.Message)"
    exit 1
}
