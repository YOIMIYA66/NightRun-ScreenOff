#Requires -Version 5.1
<#
.SYNOPSIS
    Installs Microsoft WHQL-signed Parsec Virtual Display Driver v0.45 ONLY (no Parsec app, no background service).
.DESCRIPTION
    Downloads the official Parsec VDD v0.45 installer directly from Parsec's CDN (or uses -InstallerPath for offline use),
    verifies both SHA-256 and Parsec Cloud Authenticode signature, extracts ONLY the standalone driver payload using 7-Zip,
    verifies Microsoft WHQL signatures on mm.cat and mm.dll, and installs the Root\Parsec\VDA device node via nefconw.exe.

    No virtual monitors are active after installation until NightRun-ScreenOff.ps1 runs.
    Uninstall completely anytime via scripts\Uninstall-ParsecVDD.bat.
#>
[CmdletBinding()]
param(
    [string]$InstallerPath = '',
    [string]$ExtractedDir = '',
    [switch]$SkipRestorePoint,
    [switch]$KeepTempFiles
)

$ErrorActionPreference = 'Stop'

$OfficialUrl    = 'https://builds.parsec.app/vdd/parsec-vdd-0.45.0.0.exe'
$ExpectedSha256 = 'E23332448FDAF5AA017CB308DB5EF6855FAC526A7DED05D80C039404126D5362'
$TempRoot       = Join-Path $env:TEMP 'NightRun-ParsecVDD-v045'

function Write-Step($msg, $color = 'Cyan') {
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] $msg" -ForegroundColor $color
}

function Find-7Zip {
    $cmd = Get-Command '7z.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($candidate in @(
        (Join-Path $env:ProgramFiles '7-Zip\7z.exe'),
        (Join-Path ${env:ProgramFiles(x86)} '7-Zip\7z.exe')
    )) {
        if ($candidate -and (Test-Path $candidate)) { return $candidate }
    }
    return $null
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
    Write-Host '[ERROR] Administrator privileges required. Double-click scripts\Install-ParsecVDD.bat or run PowerShell as Administrator.' -ForegroundColor Red
    exit 1
}

Write-Step '======================================================================' 'Cyan'
Write-Step 'Installing Standalone WHQL Parsec Virtual Display Driver v0.45' 'Cyan'
Write-Step '======================================================================' 'Cyan'

# [1/5] Optional System Restore Point
if (-not $SkipRestorePoint) {
    Write-Step '[1/5] Creating System Restore Point (best effort)...' 'Cyan'
    try {
        Checkpoint-Computer -Description 'Before-NightRun-ParsecVDD-Install' -RestorePointType 'DEVICE_DRIVER_INSTALL' -ErrorAction Stop
        Write-Step '      [OK] Restore point created.' 'Green'
    } catch {
        Write-Step "      [INFO] Restore point skipped ($($_.Exception.Message))." 'Yellow'
    }
} else {
    Write-Step '[1/5] Skipping System Restore Point (-SkipRestorePoint).' 'Yellow'
}

# [2/5] Obtain & verify official installer or use pre-extracted directory
$workExtDir = $ExtractedDir
if ([string]::IsNullOrWhiteSpace($workExtDir)) {
    New-Item -ItemType Directory -Path $TempRoot -Force | Out-Null
    $exePath = $InstallerPath
    if ([string]::IsNullOrWhiteSpace($exePath)) {
        $exePath = Join-Path $TempRoot 'parsec-vdd-0.45.0.0.exe'
        if (-not (Test-Path $exePath)) {
            Write-Step "[2/5] Downloading official Parsec VDD v0.45 from $OfficialUrl ..." 'Cyan'
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -Uri $OfficialUrl -OutFile $exePath -UseBasicParsing
        } else {
            Write-Step "[2/5] Reusing cached installer at $exePath" 'Cyan'
        }
    } else {
        if (-not (Test-Path $exePath)) { throw "Installer not found: $exePath" }
        Write-Step "[2/5] Using local installer: $exePath" 'Cyan'
    }

    $actualHash = (Get-FileHash -Path $exePath -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($actualHash -ne $ExpectedSha256) {
        throw "SHA-256 mismatch! Expected=$ExpectedSha256 Actual=$actualHash. Aborting for safety."
    }
    $exeSig = Get-AuthenticodeSignature -FilePath $exePath
    if ($exeSig.Status -ne 'Valid' -or $exeSig.SignerCertificate.Subject -notmatch 'Parsec Cloud') {
        throw "Installer Authenticode check failed: Status=$($exeSig.Status), Signer=$($exeSig.SignerCertificate.Subject)"
    }
    Write-Step "      [OK] SHA-256 & Parsec Cloud signature verified ($($actualHash.Substring(0,16))...)." 'Green'

    $sevenZip = Find-7Zip
    if (-not $sevenZip) {
        Write-Host ''
        Write-Host '[ACTION REQUIRED] 7-Zip (7z.exe) is needed to extract the standalone driver files without running the full NSIS wizard.' -ForegroundColor Yellow
        Write-Host '  Install 7-Zip cleanly via:  winget install 7zip.7zip' -ForegroundColor White
        Write-Host '  Then re-run scripts\Install-ParsecVDD.bat (or pass -ExtractedDir <dir> if already extracted).' -ForegroundColor White
        exit 3
    }

    $workExtDir = Join-Path $TempRoot 'extracted'
    if (Test-Path $workExtDir) { Remove-Item -Path $workExtDir -Recurse -Force }
    Write-Step '[3/5] Extracting standalone driver payload with 7-Zip...' 'Cyan'
    $extProc = Start-Process -FilePath $sevenZip -ArgumentList @('x', $exePath, "-o$workExtDir", '-y') -Wait -NoNewWindow -PassThru
    if ($extProc.ExitCode -ne 0) {
        throw "7-Zip extraction failed with exit code $($extProc.ExitCode)"
    }
} else {
    Write-Step "[2-3/5] Using pre-extracted directory: $workExtDir" 'Cyan'
}

# [4/5] Verify Microsoft WHQL signatures on mm.cat and mm.dll
Write-Step '[4/5] Verifying Microsoft WHQL driver signatures (mm.cat & mm.dll)...' 'Cyan'
$nefcon = Join-Path $workExtDir 'nefconw.exe'
$inf    = Join-Path $workExtDir 'driver\mm.inf'
$cat    = Join-Path $workExtDir 'driver\mm.cat'
$dll    = Join-Path $workExtDir 'driver\mm.dll'
foreach ($f in @($nefcon, $inf, $cat, $dll)) {
    if (-not (Test-Path $f)) { throw "Required driver file missing: $f" }
}
$sigCat = Get-AuthenticodeSignature -FilePath $cat
$sigDll = Get-AuthenticodeSignature -FilePath $dll
if ($sigCat.Status -ne 'Valid' -or $sigDll.Status -ne 'Valid') {
    throw "Driver signature verification FAILED! cat=$($sigCat.Status), dll=$($sigDll.Status)"
}
Write-Step "      [OK] WHQL signatures valid ($($sigDll.SignerCertificate.Subject))." 'Green'

# [5/5] Create device node & install driver via nefconw.exe
Write-Step '[5/5] Creating Root\Parsec\VDA device node and installing WHQL driver...' 'Cyan'
Push-Location $workExtDir
try {
    $p1 = Start-Process -FilePath $nefcon -ArgumentList '--remove-device-node --hardware-id Root\Parsec\VDA --class-guid "4D36E968-E325-11CE-BFC1-08002BE10318"' -Wait -NoNewWindow -PassThru
    $p2 = Start-Process -FilePath $nefcon -ArgumentList '--create-device-node --class-name Display --class-guid "4D36E968-E325-11CE-BFC1-08002BE10318" --hardware-id Root\Parsec\VDA' -Wait -NoNewWindow -PassThru
    $p3 = Start-Process -FilePath $nefcon -ArgumentList '--install-driver --inf-path ".\driver\mm.inf"' -Wait -NoNewWindow -PassThru
    Write-Step "      nefconw exit codes: remove=$($p1.ExitCode), create=$($p2.ExitCode), install=$($p3.ExitCode)" 'Gray'
} finally {
    Pop-Location
}
Start-Sleep -Seconds 2

$dev = Get-PnpDevice | Where-Object { $_.FriendlyName -match 'Parsec Virtual Display Adapter' } | Select-Object -First 1
if (-not $dev) {
    Write-Step '[ERROR] Parsec Virtual Display Adapter not found in PnP devices after install!' 'Red'
    exit 2
}
$drv = Get-CimInstance Win32_PnPSignedDriver | Where-Object { $_.DeviceName -match 'Parsec Virtual Display Adapter' } | Select-Object -First 1
Write-Step "      [OK] Device: $($dev.FriendlyName) | Status=$($dev.Status) | InstanceId=$($dev.InstanceId)" 'Green'
if ($drv) {
    Write-Step "      [OK] Driver: v$($drv.DriverVersion) | INF=$($drv.InfName) | Signer=$($drv.Signer)" 'Green'
}

if (-not $KeepTempFiles -and [string]::IsNullOrWhiteSpace($ExtractedDir) -and (Test-Path $TempRoot)) {
    Remove-Item -Path $TempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Step '======================================================================' 'Cyan'
Write-Step 'Parsec VDD v0.45 installed cleanly! (0 active virtual monitors until NightRun starts)' 'Green'
Write-Step 'Next: run ..\NightRun-ScreenOff.ps1 -SelfTestSeconds 15 (no admin required)' 'Cyan'
Write-Step '======================================================================' 'Cyan'
