#Requires -Version 5.1
<#
.SYNOPSIS
    Completely uninstalls Parsec Virtual Display Driver v0.45 (removes Root\Parsec\VDA device node + DriverStore OEM INF).
#>
$ErrorActionPreference = 'Continue'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
    Write-Host '[ERROR] Administrator privileges required. Double-click scripts\Uninstall-ParsecVDD.bat or run PowerShell as Administrator.' -ForegroundColor Red
    exit 1
}

Write-Host '======================================================================' -ForegroundColor Cyan
Write-Host 'Uninstalling Parsec Virtual Display Driver v0.45...' -ForegroundColor Cyan
Write-Host '======================================================================' -ForegroundColor Cyan

# 1. Remove active PnP device instance(s) via built-in pnputil
$devs = Get-PnpDevice | Where-Object {
    $_.FriendlyName -match 'Parsec Virtual Display' -or $_.HardwareID -match 'Root\\Parsec\\VDA'
}
foreach ($dev in $devs) {
    Write-Host "[1/2] Removing device: $($dev.FriendlyName) ($($dev.InstanceId))" -ForegroundColor Cyan
    & pnputil.exe /remove-device $dev.InstanceId /subtree
}

# 2. Purge all OEM INF packages in DriverStore referencing Parsec VDA
$drvs = Get-CimInstance Win32_PnPSignedDriver | Where-Object {
    $_.DeviceName -match 'Parsec Virtual Display Adapter' -or $_.Manufacturer -match 'Parsec Cloud'
}
foreach ($d in $drvs) {
    if ($d.InfName -match '^oem\d+\.inf$') {
        Write-Host "[2/2] Removing DriverStore package: $($d.InfName) ($($d.DeviceName))" -ForegroundColor Cyan
        & pnputil.exe /delete-driver $d.InfName /uninstall /force
    }
}

Start-Sleep -Seconds 1
$rem = Get-PnpDevice | Where-Object { $_.FriendlyName -match 'Parsec Virtual Display' }
if (-not $rem) {
    Write-Host '[OK] Parsec Virtual Display Adapter completely removed!' -ForegroundColor Green
} else {
    Write-Host "[WARN] Device still listed (will clear after reboot): $($rem.FriendlyName) ($($rem.Status))" -ForegroundColor Yellow
}
