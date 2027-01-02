# NightRun-ScreenOff

**True 100% physical backlight-off overnight runner for Windows 11 S0 Modern Standby laptops — zero Wi-Fi drop, zero UAC at runtime, triple failsafe recovery.**

<p align="center">
  <a href="./README.md"><strong>English</strong></a> ·
  <a href="./README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Windows-11%20S0%20Modern%20Standby-0078D4?logo=windows&logoColor=white" alt="Windows 11" />
  <img src="https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?logo=powershell&logoColor=white" alt="PowerShell 5.1+" />
  <img src="https://img.shields.io/badge/Runtime_Elevation-No_Admin_%2F_0_UAC-2EA043" alt="Zero UAC at Runtime" />
  <img src="https://img.shields.io/badge/Binaries_in_Repo-0_(Pure_Scripts)-24292F" alt="Zero Binaries" />
  <img src="https://img.shields.io/badge/License-MIT-blue" alt="MIT License" />
</p>

---

## Why This Exists

On modern Windows 11 laptops with **S0 Low Power Idle (Modern Standby / Disconnected Standby)**, turning off the display the classic way (`SendMessage(HWND_BROADCAST, WM_SYSCOMMAND, SC_MONITORPOWER, 2)` or letting the screen idle timer expire) triggers **`Kernel-Power Event 506 (DisconnectedStandby = true)`** within ~130 ms — **even when your script holds `ES_SYSTEM_REQUIRED`**. The result:

- Wi-Fi drops or throttles mid-run
- Chrome / Google Colab / SSH / long-running API & training scripts get suspended by Desktop Activity Moderator (DAM)
- Meanwhile, pure-black fullscreen overlays still leak IPS/LCD backlight glow in a dark bedroom

**`NightRun-ScreenOff`** fixes the root cause cleanly without disabling Modern Standby, without running remote-desktop apps, and without requiring Administrator privileges at runtime.

---

## How It Works

```mermaid
flowchart LR
    A["1. Hold S0-Immune Lock<br/>PowerCreateRequest(Display+System)<br/>+ ES_DISPLAY_REQUIRED"] --> B["2. Snapshot Exact Topology<br/>Win32 QueryDisplayConfig<br/>(Refresh Rate / Scaling / HDR)"]
    B --> C["3. Hot-Plug 1 Virtual Display<br/>Parsec WHQL VDD (IddCx)<br/>50ms IOCTL Heartbeat"]
    C --> D["4. Switch Output to VDD Only<br/>Win32 SetDisplayConfig"]
    D --> E["Physical Screens: 0 Signal<br/>100% Hardware Backlight Off<br/>(0.0 nits, Zero Glow)"]
    D --> F["Windows Sees Active Display<br/>Kernel-Power 506 = 0<br/>Wi-Fi & Jobs 100% Alive"]
    E & F --> G["5. Wake / Task Exit / Crash<br/>Exact Topology Restore<br/>+ Unplug VDD (1s HW Watchdog)"]
```

### Mode Comparison

| Mode | Backlight | S0 Event 506 / Wi-Fi Drop | Runtime UAC | Driver Required | Best For |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **`PhysicalOff` (default)** | **0.0 nits (100% hardware off)** | **0 (S0-immune)** | **None** | One-time WHQL Parsec VDD v0.45 | Dark-room overnight training, Colab, API batch runs, multi-monitor setups |
| **`Overlay`** (`-Mode Overlay`) | 0% WMI/DDC-CI + `#000000` TopMost | **0 (S0-immune)** | **None** | **None** | Quick zero-driver fallback, or when you prefer not to switch display topology |
| **`Auto`** (`-Mode Auto`) | PhysicalOff → Overlay fallback | **0 (S0-immune)** | **None** | Optional | Portable automation across machines with or without VDD |

---

## Triple Failsafe Recovery (Impossible to Get Stuck Black)

1. **Global Wake Input (Zero Accidental Mouse-Bump Wakes):**
   - **Interactive mode**: Wakes immediately on `Esc`, `Space`, `Enter`, `Q`, mouse click, or `Ctrl+Alt+W` (ignores slight mouse jitter so bumping the desk while sleeping won't light up the room).
   - **Task / PID / Timer mode**: Restores displays automatically when your job exits or timer ends, or press `Ctrl+Alt+W` / triple-press `Esc` within 1.5s to wake early **without stopping your job**.
2. **Exact Topology Snapshot, Anti-PnP-Snapback Retry & Verification:**
   - Captures your exact `DISPLAYCONFIG_PATH_INFO` / `DISPLAYCONFIG_MODE_INFO` before switching (preserving high refresh rates like 200 Hz, scaling, and HDR).
   - Uses `SDC_NO_OPTIMIZATION` (without `SDC_FORCE_MODE_ENUMERATION` on the primary path) with warm-up extend activation, automatic VDD re-add if `ParsecVDA` drops mid-switch, up to 5 retry attempts, a 1.2s dual-point lock check, and persistent per-run diagnostics in `nightrun-last.log`.
   - On exit, restores via `SetDisplayConfig`, explicitly removes the virtual monitor via `VDD_IOCTL_REMOVE`, and verifies physical display recovery.
   - If `PhysicalOff` ever degrades to `Overlay`, the fallback form renders at true `Opacity = 1.0` (`HWND_TOPMOST`) and shows a 5-second warning banner instead of silently hiding the failure.
3. **1-Second Hardware-Level Driver Watchdog:**
   - Parsec VDD requires a periodic IOCTL heartbeat. Even if PowerShell crashes or is force-killed (`taskkill /F`), the driver automatically unplugs the virtual display after ~1 second and Windows immediately lights up your physical screens.

---

## Quick Start

### Step 1: One-Time Driver Setup (Only Needed for `PhysicalOff`)

> **Zero binaries are bundled in this repository.** The installer downloads the official Microsoft WHQL-signed Parsec Virtual Display Driver v0.45 (`parsec-vdd-0.45.0.0.exe`) directly from Parsec's official CDN, verifies its exact **SHA-256** (`E23332448FDAF5AA017CB308DB5EF6855FAC526A7DED05D80C039404126D5362`) and **Authenticode signatures** (`Parsec Cloud, Inc.` + `Microsoft Windows Hardware Compatibility Publisher`), and installs **only the standalone IddCx driver** (no Parsec app, no background daemon, zero active ghost monitors until `NightRun-ScreenOff.ps1` runs).

1. Ensure [7-Zip](https://www.7-zip.org/) is installed (`winget install 7zip.7zip`) so the installer can extract the driver payload cleanly without launching an interactive wizard.
2. Double-click **`scripts\Install-ParsecVDD.bat`** (accept UAC once).
3. *(Optional)* Create a one-click Desktop shortcut (no admin required):
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Create-DesktopShortcut.ps1
   ```

*(Prefer zero driver installation? Skip Step 1 and run with `-Mode Overlay`.)*

### Step 2: Run the Built-In 15-Second Acceptance Self-Test (No Admin Required)

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -SelfTestSeconds 15
```

This turns off all physical displays for 15 seconds, monitors network connectivity and `Kernel-Power Event 506`, restores your exact display topology, and prints a pass/fail summary:

```text
[SelfTest RESULT] Pass=True | ActiveMode=PhysicalOff | Ticks=8 | NetFail=0 | MaxLoopGap=2.01s | KernelPower506_New=0 (Before=0)
[SelfTest DISPLAYS] During=[ParsecVDA] -> Restored=[Your Physical Monitor(s)]
```

### Step 3: Daily & Automated Usage

```powershell
# 1. Overnight interactive sleep mode (3s countdown -> physical off + auto-mute; Esc/Space/Click/Ctrl+Alt+W to wake; add -NoMute to keep audio)
powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1

# 2. Wrap a training / evaluation script (auto-restores displays on exit and forwards exact exit code)
powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -FilePath python -ArgString "train.py --epochs 50"

# 3. Attach to an already-running background process by PID (strict hardware off + auto-mute audio until exit)
powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -WaitPid 12345 -StrictPhysical -MuteAudio

# 4. Timed screen-off (e.g., 8 hours)
powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -DurationMinutes 480

# 5. Keep-awake only (no screen off)
powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -NoBlackout

# 6. Overlay fallback (pure-black TopMost + 0% WMI/DDC-CI brightness, no display topology switch)
powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -Mode Overlay
```

---

## CLI Reference

| Parameter | Type / Default | Description |
| :--- | :--- | :--- |
| `-Mode` | `PhysicalOff` \| `Overlay` \| `Auto` (`PhysicalOff`) | Screen-off backend (`PhysicalOff` uses Parsec VDD; `Overlay` uses pure-black TopMost + 0% brightness). |
| `-FilePath` / `-ArgString` / `-ArgumentList` | `string` / `string[]` | Launch a child process, keep screens off while it runs, restore displays on exit, and propagate its exit code. |
| `-Command` | `string` | Execute an inline PowerShell script block under screen-off protection. |
| `-WaitPid` | `int` (`0`) | Watch an already-running PID and restore displays automatically when it exits. |
| `-DurationMinutes` / `-DurationSeconds` | `int` (`0`) | Keep screens off for a fixed duration. |
| `-DelaySeconds` | `int` (`3`) | Countdown seconds before engaging screen-off. |
| `-SelfTestSeconds` | `int` (`0`) | Run an automated live verification checking `Kernel-Power 506`, network health, and display restoration. |
| `-NoBlackout` (alias `-NoScreenOff`) | `switch` | Hold S0-safe keep-awake locks only without turning off displays. |
| `-StrictPhysical` | `switch` | Fail loudly instead of falling back to `Overlay` if Parsec VDD is unavailable. |
| `-MuteAudio` | `switch` | Mute all active Windows audio render roles (`eConsole` / `eMultimedia` / `eCommunications`) via Core Audio during the run and restore originally unmuted endpoints on exit. Enabled automatically in interactive mode unless `-NoMute` is specified. |
| `-NoMute` | `switch` | Disable automatic audio muting (overrides the interactive-mode default and `-MuteAudio`). |
| `-KeepBrightness` | `switch` | In `Overlay` mode, keep current backlight level instead of dimming to 0%. |
| `-RestoreBrightness` | `int` (`-1`) | Explicit WMI brightness (0–100) to restore on exit (`-1` restores pre-run snapshot). |

---

## Clean Uninstall

Double-click **`scripts\Uninstall-ParsecVDD.bat`** (accept UAC once). It removes the `Root\Parsec\VDA` PnP device node and purges the OEM INF package from Windows DriverStore via built-in `pnputil.exe`.

---

## Requirements & Compatibility

- **OS**: Windows 11 (verified on Windows 11 24H2 x64 with S0 Modern Standby, hybrid GPU laptops, and high-refresh external monitors) / Windows 10 1903+
- **Shell**: Windows PowerShell 5.1+ (built into Windows; zero external PowerShell modules)
- **Driver (for `PhysicalOff`)**: Standalone Microsoft WHQL-signed Parsec Virtual Display Driver v0.45

---

## Security & Trust Model

- **100% pure readable scripts**: No compiled `.exe` or `.dll` files exist anywhere in this repository.
- **Cryptographic verification**: `Install-ParsecVDD.ps1` pins the exact SHA-256 hash and verifies both the Parsec Cloud installer signature and Microsoft WHQL signatures on `mm.cat` / `mm.dll` before installing.
- **No runtime elevation**: Once the driver is installed, `NightRun-ScreenOff.ps1` runs purely as a standard user with zero UAC prompts.

---

## Credits & License

- Built on Win32 `PowerCreateRequest`, `SetThreadExecutionState`, CCD `QueryDisplayConfig` / `SetDisplayConfig`, and the Parsec Virtual Display Driver IddCx IOCTL interface documented by [nomi-san/parsec-vdd](https://github.com/nomi-san/parsec-vdd).
- Released under the [MIT License](./LICENSE). Parsec Virtual Display Driver is copyright Parsec Cloud, Inc. and is fetched directly from Parsec's official CDN at install time.
