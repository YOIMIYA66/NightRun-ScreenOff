#Requires -Version 5.1
<#
.SYNOPSIS
    Creates a one-click Desktop shortcut for NightRun-ScreenOff.ps1 (no admin required).
#>
[CmdletBinding()]
param(
    [string]$ShortcutName = 'NightRun - Screen Off',
    [ValidateSet('PhysicalOff', 'Overlay', 'Auto')]
    [string]$Mode = 'PhysicalOff',
    [int]$DelaySeconds = 3,
    [switch]$NoMute
)

$ErrorActionPreference = 'Stop'
$repoRoot   = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $repoRoot 'NightRun-ScreenOff.ps1'
if (-not (Test-Path $scriptPath)) {
    throw "NightRun-ScreenOff.ps1 not found at $scriptPath"
}

$desktop = [Environment]::GetFolderPath('Desktop')
$lnkPath = Join-Path $desktop "$ShortcutName.lnk"

$wsh = New-Object -ComObject WScript.Shell
$sc  = $wsh.CreateShortcut($lnkPath)
$sc.TargetPath       = 'powershell.exe'
$muteFlag = if ($NoMute) { ' -NoMute' } else { ' -MuteAudio' }
$sc.Arguments        = "-NoProfile -ExecutionPolicy Bypass -File `"$scriptPath`" -Mode $Mode -DelaySeconds $DelaySeconds$muteFlag"
$sc.WorkingDirectory = $repoRoot
$sc.WindowStyle      = 1
$sc.Description      = 'S0-Modern-Standby-safe 100% physical screen-off & keep-awake runner'
$sc.IconLocation     = 'shell32.dll,27'
$sc.Save()

Write-Host "[OK] Created Desktop shortcut: $lnkPath" -ForegroundColor Green
