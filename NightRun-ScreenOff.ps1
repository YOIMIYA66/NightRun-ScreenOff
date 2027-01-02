#Requires -Version 5.1
<#
.SYNOPSIS
    S0-Modern-Standby-safe overnight 100% physical screen-off & keep-awake runner (Parsec VDD + Overlay fallback).
.DESCRIPTION
    On Windows 11 S0 Modern Standby (Disconnected Standby) laptops, sending SC_MONITORPOWER=2 triggers
    Kernel-Power Event 506 (DisconnectedStandby=true) within ~0.13s, cutting Wi-Fi and DAM-suspending
    background browsers/scripts even when ES_SYSTEM_REQUIRED is held.

    This v3 runner NEVER calls SC_MONITORPOWER=2 and NEVER broadcasts HWND_BROADCAST (0xFFFF).
    Instead, it offers TWO S0-immune dark-room modes:

    [Mode 1: PhysicalOff (DEFAULT — True 100% Hardware Backlight Off, Zero Glow)]
      - Uses standalone Microsoft WHQL-signed Parsec Virtual Display Driver (IddCx, NO Parsec app, NO UAC at runtime).
      - Acquires dual S0-immune lock (PowerCreateRequest Display+System + SetThreadExecutionState ES_DISPLAY_REQUIRED).
      - Snapshots your exact active physical display topology (e.g. 2K@200Hz 10bpc HDR).
      - Hot-plugs 1 temporary virtual display via DeviceIoControl (with 50ms heartbeat thread).
      - Calls Win32 SetDisplayConfig() to switch active output to ONLY the virtual display -> ALL physical screens
        (laptop eDP + external DP) receive zero signal and completely cut hardware backlight (0.0 nits, zero glow!),
        while Windows still sees an active display so S0 Event 506 NEVER triggers and Wi-Fi/Colab stay 100% alive!
      - TRIPLE FAILSAFE RECOVERY (impossible to stay stuck black):
          (1) Global wake: Interactive mode wakes on Esc / Space / Enter / Q / Mouse Click / Ctrl+Alt+W;
              Task/Timer mode wakes automatically on completion OR manually via Ctrl+Alt+W or Esc x3.
          (2) Exact topology restore via SetDisplayConfig + explicit VDD_IOCTL_REMOVE + physical display verification.
          (3) Hardware-level 1-second watchdog inside Parsec VDD: even if this script crashes or is killed via taskkill,
              the driver auto-unplugs the virtual display after ~1s and Windows immediately lights up physical screens!

    [Mode 2: Overlay (Automatic Fallback / Optional -Mode Overlay)]
      - Pure-black TopMost overlay (#000000) + DDC/CI 0% + WMI 0% brightness dimming without touching display topology.
.EXAMPLE
    # 1. Double-click / interactive pitch-black mode (100% physical backlight off in 3s; press Esc/Space/Click/Ctrl+Alt+W to wake)
    powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1

    # 2. Wrap a Python / research job (auto-restores physical screen when training exits)
    powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -FilePath python -ArgString "train.py --epochs 50"

    # 3. 15-second or 90-second live PhysicalOff + S0 Event 506 acceptance test
    powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -SelfTestSeconds 15

    # 4. Keep-awake ONLY (no screen off)
    powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -NoBlackout

    # 5. Use legacy v2 Overlay + 0% brightness mode
    powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -Mode Overlay
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [ValidateSet('PhysicalOff', 'Overlay', 'Auto')]
    [string]$Mode = 'PhysicalOff',
    [string]$FilePath = '',
    [string]$ArgString = '',
    [string[]]$ArgumentList = @(),
    [string]$Command = '',
    [int]$WaitPid = 0,
    [int]$DurationMinutes = 0,
    [int]$DurationSeconds = 0,
    [int]$DelaySeconds = 3,
    [Alias('NoScreenOff')]
    [switch]$NoBlackout,
    [switch]$KeepBrightness,
    [switch]$InternalOnly,
    [switch]$StrictPhysical,
    [switch]$MuteAudio,
    [switch]$NoMute,
    [int]$SelfTestSeconds = 0,
    [int]$RestoreBrightness = -1
)

$ErrorActionPreference = 'Stop'

# Backward compatibility: if caller explicitly passed -InternalOnly without specifying -Mode, use Overlay mode
if ($InternalOnly -and -not $PSBoundParameters.ContainsKey('Mode')) {
    $Mode = 'Overlay'
}

$script:LogPath = Join-Path $PSScriptRoot 'nightrun-last.log'
try {
    Set-Content -Path $script:LogPath -Value ("[" + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff') + "] NightRun started | PID=$PID | Mode=$Mode | MuteAudio=$($MuteAudio.IsPresent) | NoMute=$($NoMute.IsPresent)") -Encoding UTF8
} catch {}

function Write-NightLog {
    param([string]$Message)
    try {
        Add-Content -Path $script:LogPath -Value ("[" + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff') + "] " + $Message) -Encoding UTF8
    } catch {}
}

Add-Type -ReferencedAssemblies @('System.Windows.Forms', 'System.Drawing', 'System.Management') -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Management;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

public static class NightSafeNative {
    public const uint ES_CONTINUOUS       = 0x80000000;
    public const uint ES_SYSTEM_REQUIRED  = 0x00000001;
    public const uint ES_DISPLAY_REQUIRED = 0x00000002;

    public const int POWER_REQUEST_CONTEXT_VERSION = 0;
    public const int POWER_REQUEST_CONTEXT_SIMPLE_STRING = 0x00000001;

    public enum POWER_REQUEST_TYPE {
        PowerRequestDisplayRequired = 0,
        PowerRequestSystemRequired = 1,
        PowerRequestAwayModeRequired = 2,
        PowerRequestExecutionRequired = 3
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct REASON_CONTEXT {
        public uint Version;
        public uint Flags;
        [MarshalAs(UnmanagedType.LPWStr)]
        public string SimpleReasonString;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern uint SetThreadExecutionState(uint esFlags);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern IntPtr PowerCreateRequest(ref REASON_CONTEXT Context);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool PowerSetRequest(IntPtr PowerRequest, POWER_REQUEST_TYPE RequestType);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool PowerClearRequest(IntPtr PowerRequest, POWER_REQUEST_TYPE RequestType);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr hObject);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetProcessDpiAwarenessContext(IntPtr value);

    public static void EnablePerMonitorDpi() {
        try { SetProcessDpiAwarenessContext(new IntPtr(-4)); } catch {}
    }

    // CCD DisplayConfig structures & APIs (verified exact layout on Windows 11 24H2 x64)
    public const uint QDC_ALL_PATHS         = 0x00000001;
    public const uint QDC_ONLY_ACTIVE_PATHS = 0x00000002;
    public const uint QDC_DATABASE_CURRENT  = 0x00000004;

    public const uint SDC_TOPOLOGY_INTERNAL           = 0x00000001;
    public const uint SDC_TOPOLOGY_CLONE              = 0x00000002;
    public const uint SDC_TOPOLOGY_EXTEND             = 0x00000004;
    public const uint SDC_TOPOLOGY_EXTERNAL           = 0x00000008;
    public const uint SDC_USE_SUPPLIED_DISPLAY_CONFIG = 0x00000020;
    public const uint SDC_APPLY                       = 0x00000080;
    public const uint SDC_NO_OPTIMIZATION             = 0x00000100;
    public const uint SDC_ALLOW_CHANGES               = 0x00000400;
    public const uint SDC_VIRTUAL_MODE_AWARE          = 0x00008000;
    public const uint SDC_FORCE_MODE_ENUMERATION      = 0x00001000;

    public const uint DISPLAYCONFIG_PATH_ACTIVE           = 0x00000001;
    public const uint DISPLAYCONFIG_PATH_MODE_IDX_INVALID = 0xFFFFFFFF;

    [StructLayout(LayoutKind.Sequential)]
    public struct LUID { public uint LowPart; public int HighPart; }

    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_RATIONAL { public uint Numerator; public uint Denominator; }

    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_PATH_SOURCE_INFO {
        public LUID adapterId;
        public uint id;
        public uint modeInfoIdx;
        public uint statusFlags;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_PATH_TARGET_INFO {
        public LUID adapterId;
        public uint id;
        public uint modeInfoIdx;
        public uint outputTechnology;
        public uint rotation;
        public uint scaling;
        public DISPLAYCONFIG_RATIONAL refreshRate;
        public uint scanLineOrdering;
        public bool targetAvailable;
        public uint statusFlags;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_PATH_INFO {
        public DISPLAYCONFIG_PATH_SOURCE_INFO sourceInfo;
        public DISPLAYCONFIG_PATH_TARGET_INFO targetInfo;
        public uint flags;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_MODE_INFO {
        public uint infoType; // 1=SOURCE, 2=TARGET
        public uint id;
        public LUID adapterId;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 48)]
        public byte[] data;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct DISPLAYCONFIG_DEVICE_INFO_HEADER {
        public int type;
        public uint size;
        public LUID adapterId;
        public uint id;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DISPLAYCONFIG_TARGET_DEVICE_NAME {
        public DISPLAYCONFIG_DEVICE_INFO_HEADER header;
        public uint flags;
        public uint outputTechnology;
        public ushort edidManufactureId;
        public ushort edidProductCodeId;
        public uint connectorInstance;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
        public string monitorFriendlyDeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string monitorDevicePath;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DISPLAYCONFIG_ADAPTER_NAME {
        public DISPLAYCONFIG_DEVICE_INFO_HEADER header;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string adapterDevicePath;
    }

    [DllImport("user32.dll")]
    public static extern int GetDisplayConfigBufferSizes(uint flags, out uint numPaths, out uint numModes);

    [DllImport("user32.dll")]
    public static extern int QueryDisplayConfig(uint flags, ref uint numPaths, [Out] DISPLAYCONFIG_PATH_INFO[] pathArray,
        ref uint numModes, [Out] DISPLAYCONFIG_MODE_INFO[] modeArray, IntPtr currentTopologyId);

    [DllImport("user32.dll")]
    public static extern int QueryDisplayConfig(uint flags, ref uint numPaths, [Out] DISPLAYCONFIG_PATH_INFO[] pathArray,
        ref uint numModes, [Out] DISPLAYCONFIG_MODE_INFO[] modeArray, out uint currentTopologyId);

    [DllImport("user32.dll")]
    public static extern int SetDisplayConfig(uint numPathArrayElements, [In] DISPLAYCONFIG_PATH_INFO[] pathArray,
        uint numModeInfoArrayElements, [In] DISPLAYCONFIG_MODE_INFO[] modeInfoArray, uint flags);

    [DllImport("user32.dll")]
    public static extern int DisplayConfigGetDeviceInfo(ref DISPLAYCONFIG_TARGET_DEVICE_NAME info);

    [DllImport("user32.dll")]
    public static extern int DisplayConfigGetDeviceInfo(ref DISPLAYCONFIG_ADAPTER_NAME info);

    public static uint GetCurrentTopology() {
        uint np = 0, nm = 0, topo = 0;
        if (GetDisplayConfigBufferSizes(QDC_DATABASE_CURRENT, out np, out nm) != 0) return 0;
        if (np == 0 || nm == 0) return 0;
        var paths = new DISPLAYCONFIG_PATH_INFO[np];
        var modes = new DISPLAYCONFIG_MODE_INFO[nm];
        if (QueryDisplayConfig(QDC_DATABASE_CURRENT, ref np, paths, ref nm, modes, out topo) == 0) {
            return topo;
        }
        return 0;
    }

    public static int SetDisplayTopology(uint topoFlag) {
        if (topoFlag != SDC_TOPOLOGY_INTERNAL && topoFlag != SDC_TOPOLOGY_CLONE &&
            topoFlag != SDC_TOPOLOGY_EXTEND && topoFlag != SDC_TOPOLOGY_EXTERNAL) {
            return -1;
        }
        return SetDisplayConfig(0, null, 0, null, SDC_APPLY | topoFlag);
    }

    public static void GetPathNames(DISPLAYCONFIG_PATH_INFO p, out string friendlyName, out string devicePath, out string adapterPath) {
        friendlyName = "";
        devicePath = "";
        adapterPath = "";
        var tn = new DISPLAYCONFIG_TARGET_DEVICE_NAME();
        tn.header.type = 2; // DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME
        tn.header.size = (uint)Marshal.SizeOf(typeof(DISPLAYCONFIG_TARGET_DEVICE_NAME));
        tn.header.adapterId = p.targetInfo.adapterId;
        tn.header.id = p.targetInfo.id;
        if (DisplayConfigGetDeviceInfo(ref tn) == 0) {
            friendlyName = tn.monitorFriendlyDeviceName ?? "";
            devicePath = tn.monitorDevicePath ?? "";
        }
        var an = new DISPLAYCONFIG_ADAPTER_NAME();
        an.header.type = 4; // DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME
        an.header.size = (uint)Marshal.SizeOf(typeof(DISPLAYCONFIG_ADAPTER_NAME));
        an.header.adapterId = p.targetInfo.adapterId;
        if (DisplayConfigGetDeviceInfo(ref an) == 0) {
            adapterPath = an.adapterDevicePath ?? "";
        }
    }

    public static bool IsParsecVddPath(DISPLAYCONFIG_PATH_INFO p) {
        string fn, dp, ap;
        GetPathNames(p, out fn, out dp, out ap);
        string combined = (fn + "|" + dp + "|" + ap).ToLowerInvariant();
        return combined.Contains("parsec") || combined.Contains("psccdd0");
    }

    public static bool QuerySnapshot(uint qdcFlags, out DISPLAYCONFIG_PATH_INFO[] paths, out DISPLAYCONFIG_MODE_INFO[] modes) {
        paths = null;
        modes = null;
        for (int attempt = 0; attempt < 4; attempt++) {
            uint np = 0, nm = 0;
            if (GetDisplayConfigBufferSizes(qdcFlags, out np, out nm) != 0) return false;
            var pArr = new DISPLAYCONFIG_PATH_INFO[np];
            var mArr = new DISPLAYCONFIG_MODE_INFO[nm];
            int st = QueryDisplayConfig(qdcFlags, ref np, pArr, ref nm, mArr, IntPtr.Zero);
            if (st == 0) {
                if (np < pArr.Length) Array.Resize(ref pArr, (int)np);
                if (nm < mArr.Length) Array.Resize(ref mArr, (int)nm);
                paths = pArr;
                modes = mArr;
                return true;
            }
            if (st != 122) return false; // 122 = ERROR_INSUFFICIENT_BUFFER (retry)
        }
        return false;
    }

    public static List<string> ListActiveDisplayNames() {
        var list = new List<string>();
        DISPLAYCONFIG_PATH_INFO[] paths;
        DISPLAYCONFIG_MODE_INFO[] modes;
        if (!QuerySnapshot(QDC_ONLY_ACTIVE_PATHS, out paths, out modes) || paths == null) return list;
        foreach (var p in paths) {
            string fn, dp, ap;
            GetPathNames(p, out fn, out dp, out ap);
            if (string.IsNullOrWhiteSpace(fn)) {
                if (dp.IndexOf("PSCCDD0", StringComparison.OrdinalIgnoreCase) >= 0 || ap.IndexOf("parsec", StringComparison.OrdinalIgnoreCase) >= 0) {
                    fn = "ParsecVDA";
                } else {
                    fn = string.Format("Display(Tech={0},Tgt=0x{1:X})", p.targetInfo.outputTechnology, p.targetInfo.id);
                }
            }
            list.Add(fn);
        }
        return list;
    }

    // DDC/CI monitor brightness (VCP 0x10 via dxva2; never uses VCP 0xD6 power-off)
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    public struct MONITORINFOEX {
        public int cbSize;
        public RECT rcMonitor;
        public RECT rcWork;
        public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string szDevice;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct PHYSICAL_MONITOR {
        public IntPtr hPhysicalMonitor;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string szPhysicalMonitorDescription;
    }

    public delegate bool MonitorEnumDelegate(IntPtr hMonitor, IntPtr hdcMonitor, ref RECT lprcMonitor, IntPtr dwData);

    [DllImport("user32.dll")]
    public static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr lprcClip, MonitorEnumDelegate lpfnEnum, IntPtr dwData);

    [DllImport("user32.dll", CharSet = CharSet.Auto)]
    public static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFOEX lpmi);

    [DllImport("dxva2.dll", SetLastError = true)]
    public static extern bool GetNumberOfPhysicalMonitorsFromHMONITOR(IntPtr hMonitor, out uint pdwNumberOfPhysicalMonitors);

    [DllImport("dxva2.dll", SetLastError = true)]
    public static extern bool GetPhysicalMonitorsFromHMONITOR(IntPtr hMonitor, uint dwPhysicalMonitorArraySize, [Out] PHYSICAL_MONITOR[] pPhysicalMonitorArray);

    [DllImport("dxva2.dll", SetLastError = true)]
    public static extern bool DestroyPhysicalMonitors(uint dwPhysicalMonitorArraySize, PHYSICAL_MONITOR[] pPhysicalMonitorArray);

    [DllImport("dxva2.dll", SetLastError = true)]
    public static extern bool GetMonitorBrightness(IntPtr hMonitor, out uint pdwMinimumBrightness, out uint pdwCurrentBrightness, out uint pdwMaximumBrightness);

    [DllImport("dxva2.dll", SetLastError = true)]
    public static extern bool SetMonitorBrightness(IntPtr hMonitor, uint dwNewBrightness);

    public class SavedMonitorBrightness {
        public string DeviceName;
        public int Index;
        public uint OriginalBrightness;
        public uint MinBrightness;
    }

    public static List<SavedMonitorBrightness> GetAndSetDdcBrightness(bool applyTarget, uint targetBrightness) {
        var saved = new List<SavedMonitorBrightness>();
        EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, (IntPtr hMon, IntPtr hdc, ref RECT r, IntPtr data) => {
            MONITORINFOEX mi = new MONITORINFOEX();
            mi.cbSize = Marshal.SizeOf(mi);
            GetMonitorInfo(hMon, ref mi);
            uint count = 0;
            if (GetNumberOfPhysicalMonitorsFromHMONITOR(hMon, out count) && count > 0) {
                var arr = new PHYSICAL_MONITOR[count];
                if (GetPhysicalMonitorsFromHMONITOR(hMon, count, arr)) {
                    for (int i = 0; i < count; i++) {
                        uint minB = 0, curB = 0, maxB = 0;
                        if (GetMonitorBrightness(arr[i].hPhysicalMonitor, out minB, out curB, out maxB)) {
                            saved.Add(new SavedMonitorBrightness {
                                DeviceName = mi.szDevice,
                                Index = i,
                                OriginalBrightness = curB,
                                MinBrightness = minB
                            });
                            if (applyTarget) {
                                uint val = targetBrightness < minB ? minB : (targetBrightness > maxB ? maxB : targetBrightness);
                                SetMonitorBrightness(arr[i].hPhysicalMonitor, val);
                            }
                        }
                    }
                    DestroyPhysicalMonitors(count, arr);
                }
            }
            return true;
        }, IntPtr.Zero);
        return saved;
    }

    public static void RestoreDdcBrightness(List<SavedMonitorBrightness> savedList, int overrideValue) {
        EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, (IntPtr hMon, IntPtr hdc, ref RECT r, IntPtr data) => {
            MONITORINFOEX mi = new MONITORINFOEX();
            mi.cbSize = Marshal.SizeOf(mi);
            GetMonitorInfo(hMon, ref mi);
            uint count = 0;
            if (GetNumberOfPhysicalMonitorsFromHMONITOR(hMon, out count) && count > 0) {
                var arr = new PHYSICAL_MONITOR[count];
                if (GetPhysicalMonitorsFromHMONITOR(hMon, count, arr)) {
                    for (int i = 0; i < count; i++) {
                        uint minB = 0, curB = 0, maxB = 0;
                        if (GetMonitorBrightness(arr[i].hPhysicalMonitor, out minB, out curB, out maxB)) {
                            if (overrideValue >= 0) {
                                uint ov = (uint)overrideValue;
                                if (ov < minB) ov = minB;
                                if (ov > maxB) ov = maxB;
                                SetMonitorBrightness(arr[i].hPhysicalMonitor, ov);
                            } else if (savedList != null) {
                                foreach (var item in savedList) {
                                    if (item.DeviceName == mi.szDevice && item.Index == i) {
                                        SetMonitorBrightness(arr[i].hPhysicalMonitor, item.OriginalBrightness);
                                        break;
                                    }
                                }
                            }
                        }
                    }
                    DestroyPhysicalMonitors(count, arr);
                }
            }
            return true;
        }, IntPtr.Zero);
    }

    public static IntPtr AcquirePowerRequest(string reason) {
        var ctx = new REASON_CONTEXT {
            Version = POWER_REQUEST_CONTEXT_VERSION,
            Flags = POWER_REQUEST_CONTEXT_SIMPLE_STRING,
            SimpleReasonString = reason
        };
        IntPtr handle = PowerCreateRequest(ref ctx);
        if (handle != IntPtr.Zero && handle != new IntPtr(-1)) {
            PowerSetRequest(handle, POWER_REQUEST_TYPE.PowerRequestDisplayRequired);
            PowerSetRequest(handle, POWER_REQUEST_TYPE.PowerRequestSystemRequired);
            return handle;
        }
        return IntPtr.Zero;
    }

    public static void ReleasePowerRequest(IntPtr handle) {
        if (handle != IntPtr.Zero && handle != new IntPtr(-1)) {
            PowerClearRequest(handle, POWER_REQUEST_TYPE.PowerRequestDisplayRequired);
            PowerClearRequest(handle, POWER_REQUEST_TYPE.PowerRequestSystemRequired);
            CloseHandle(handle);
        }
    }

    public static bool SetWmiBrightnessNative(byte level) {
        try {
            using (var mc = new ManagementClass("root\\wmi", "WmiMonitorBrightnessMethods", null)) {
                foreach (ManagementObject mo in mc.GetInstances()) {
                    mo.InvokeMethod("WmiSetBrightness", new object[] { (uint)1, level });
                    mo.Dispose();
                    return true;
                }
            }
        } catch {}
        return false;
    }

    [Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioEndpointVolume {
        int RegisterControlChangeNotify(IntPtr pNotify);
        int UnregisterControlChangeNotify(IntPtr pNotify);
        int GetChannelCount(out int pnChannelCount);
        int SetMasterVolumeLevel(float fLevelDB, ref Guid pguidEventContext);
        int SetMasterVolumeLevelScalar(float fLevel, ref Guid pguidEventContext);
        int GetMasterVolumeLevel(out float pfLevelDB);
        int GetMasterVolumeLevelScalar(out float pfLevel);
        int SetChannelVolumeLevel(uint nChannel, float fLevelDB, ref Guid pguidEventContext);
        int SetChannelVolumeLevelScalar(uint nChannel, float fLevel, ref Guid pguidEventContext);
        int GetChannelVolumeLevel(uint nChannel, out float pfLevelDB);
        int GetChannelVolumeLevelScalar(uint nChannel, out float pfLevel);
        int SetMute([MarshalAs(UnmanagedType.Bool)] bool bMute, ref Guid pguidEventContext);
        int GetMute([MarshalAs(UnmanagedType.Bool)] out bool pbMute);
    }

    [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDevice {
        int Activate(ref Guid iid, int dwClsCtx, IntPtr pActivationParams, [MarshalAs(UnmanagedType.IUnknown)] out object ppInterface);
        int OpenPropertyStore(int stgmAccess, out IntPtr ppProperties);
        int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId);
    }

    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDeviceEnumerator {
        int EnumAudioEndpoints(int dataFlow, int dwStateMask, out IntPtr ppDevices);
        int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice ppEndpoint);
        int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string pwstrId, out IMMDevice ppDevice);
    }

    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    private class MMDeviceEnumeratorCom {}

    public class SavedMuteState {
        public string DeviceId;
        public bool WasMuted;
        public int SetMuteHr;
    }

    public static List<SavedMuteState> MuteAllRenderRoles(out string errorMsg) {
        errorMsg = "";
        var saved = new List<SavedMuteState>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        try {
            var enumerator = (IMMDeviceEnumerator)(new MMDeviceEnumeratorCom());
            Guid iid = typeof(IAudioEndpointVolume).GUID;
            Guid empty = Guid.Empty;
            for (int role = 0; role <= 2; role++) {
                IMMDevice dev;
                if (enumerator.GetDefaultAudioEndpoint(0, role, out dev) != 0 || dev == null) continue;
                string id = "";
                try { dev.GetId(out id); } catch {}
                if (string.IsNullOrEmpty(id)) id = "role:" + role;
                if (!seen.Add(id)) continue;

                object obj;
                int hrAct = dev.Activate(ref iid, 23, IntPtr.Zero, out obj);
                if (hrAct != 0 || obj == null) {
                    errorMsg += "role" + role + ":Activate=0x" + hrAct.ToString("X") + ";";
                    continue;
                }
                var vol = (IAudioEndpointVolume)obj;
                bool before = false;
                vol.GetMute(out before);
                int hrSet = vol.SetMute(true, ref empty);
                saved.Add(new SavedMuteState { DeviceId = id, WasMuted = before, SetMuteHr = hrSet });
                if (hrSet != 0) {
                    errorMsg += "role" + role + ":SetMute=0x" + hrSet.ToString("X") + ";";
                }
            }
        } catch (Exception ex) {
            errorMsg = ex.Message;
        }
        return saved;
    }

    public static int RestoreRenderRolesMute(List<SavedMuteState> saved) {
        int restored = 0;
        if (saved == null || saved.Count == 0) return 0;
        try {
            var enumerator = (IMMDeviceEnumerator)(new MMDeviceEnumeratorCom());
            Guid iid = typeof(IAudioEndpointVolume).GUID;
            Guid empty = Guid.Empty;
            foreach (var item in saved) {
                if (item.WasMuted) continue;
                IMMDevice dev = null;
                if (!string.IsNullOrEmpty(item.DeviceId) && !item.DeviceId.StartsWith("role:")) {
                    enumerator.GetDevice(item.DeviceId, out dev);
                }
                if (dev == null) {
                    enumerator.GetDefaultAudioEndpoint(0, 1, out dev);
                }
                if (dev == null) continue;
                object obj;
                if (dev.Activate(ref iid, 23, IntPtr.Zero, out obj) == 0 && obj != null) {
                    var vol = (IAudioEndpointVolume)obj;
                    if (vol.SetMute(false, ref empty) == 0) restored++;
                }
            }
        } catch {}
        return restored;
    }

    public static int SetSystemMute(bool mute) {
        try {
            var enumerator = (IMMDeviceEnumerator)(new MMDeviceEnumeratorCom());
            IMMDevice dev;
            if (enumerator.GetDefaultAudioEndpoint(0, 1, out dev) != 0 || dev == null) return -1;
            Guid iid = typeof(IAudioEndpointVolume).GUID;
            Guid empty = Guid.Empty;
            object obj;
            if (dev.Activate(ref iid, 23, IntPtr.Zero, out obj) != 0 || obj == null) return -1;
            var vol = (IAudioEndpointVolume)obj;
            bool before;
            vol.GetMute(out before);
            vol.SetMute(mute, ref empty);
            return before ? 1 : 0;
        } catch {
            return -1;
        }
    }
}

public static class ParsecVddApi {
    public static readonly Guid VDD_ADAPTER_GUID = new Guid("00b41627-04c4-429e-a26e-0265cf50c8fa");
    public const uint VDD_IOCTL_ADD     = 0x0022e004;
    public const uint VDD_IOCTL_REMOVE  = 0x0022a008;
    public const uint VDD_IOCTL_UPDATE  = 0x0022a00c;
    public const uint VDD_IOCTL_VERSION = 0x0022e010;

    private const uint DIGCF_PRESENT         = 0x00000002;
    private const uint DIGCF_DEVICEINTERFACE = 0x00000010;
    private const uint GENERIC_READ          = 0x80000000;
    private const uint GENERIC_WRITE         = 0x40000000;
    private const uint FILE_SHARE_READ       = 0x00000001;
    private const uint FILE_SHARE_WRITE      = 0x00000002;
    private const uint OPEN_EXISTING         = 3;
    private const uint FILE_FLAGS            = 0x00000080 | 0x20000000 | 0x40000000 | 0x80000000; // NORMAL | NO_BUFFERING | OVERLAPPED | WRITE_THROUGH

    [StructLayout(LayoutKind.Sequential)]
    private struct SP_DEVICE_INTERFACE_DATA {
        public uint cbSize;
        public Guid InterfaceClassGuid;
        public uint Flags;
        public IntPtr Reserved;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct NATIVE_OVERLAPPED {
        public IntPtr Internal;
        public IntPtr InternalHigh;
        public uint Offset;
        public uint OffsetHigh;
        public IntPtr hEvent;
    }

    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr SetupDiGetClassDevs(ref Guid classGuid, string enumerator, IntPtr hwndParent, uint flags);

    [DllImport("setupapi.dll", SetLastError = true)]
    private static extern bool SetupDiEnumDeviceInterfaces(IntPtr devInfoSet, IntPtr devInfoData, ref Guid interfaceClassGuid, uint memberIndex, ref SP_DEVICE_INTERFACE_DATA deviceInterfaceData);

    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool SetupDiGetDeviceInterfaceDetail(IntPtr devInfoSet, ref SP_DEVICE_INTERFACE_DATA deviceInterfaceData, IntPtr deviceInterfaceDetailData, uint detailDataSize, out uint requiredSize, IntPtr devInfoData);

    [DllImport("setupapi.dll", SetLastError = true)]
    private static extern bool SetupDiDestroyDeviceInfoList(IntPtr devInfoSet);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateFile(string fileName, uint desiredAccess, uint shareMode, IntPtr securityAttrs, uint creationDisp, uint flagsAndAttrs, IntPtr templateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DeviceIoControl(IntPtr hDevice, uint ioControlCode, IntPtr inBuffer, uint inBufferSize, IntPtr outBuffer, uint outBufferSize, IntPtr bytesReturned, IntPtr overlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr CreateEvent(IntPtr eventAttrs, bool manualReset, bool initialState, string name);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(IntPtr hHandle, uint milliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetOverlappedResult(IntPtr hFile, IntPtr overlapped, out uint bytesTransferred, bool wait);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CancelIoEx(IntPtr hFile, IntPtr overlapped);

    public static IntPtr OpenHandle(out string errMsg) {
        errMsg = "";
        Guid g = VDD_ADAPTER_GUID;
        IntPtr devInfo = SetupDiGetClassDevs(ref g, null, IntPtr.Zero, DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
        if (devInfo == IntPtr.Zero || devInfo == new IntPtr(-1)) {
            errMsg = "SetupDiGetClassDevs failed: Win32=" + Marshal.GetLastWin32Error();
            return IntPtr.Zero;
        }
        try {
            var ifData = new SP_DEVICE_INTERFACE_DATA();
            ifData.cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVICE_INTERFACE_DATA));
            for (uint i = 0; SetupDiEnumDeviceInterfaces(devInfo, IntPtr.Zero, ref g, i, ref ifData); i++) {
                uint reqSize = 0;
                SetupDiGetDeviceInterfaceDetail(devInfo, ref ifData, IntPtr.Zero, 0, out reqSize, IntPtr.Zero);
                if (reqSize == 0) continue;
                IntPtr detailBuf = Marshal.AllocHGlobal((int)reqSize);
                try {
                    // SP_DEVICE_INTERFACE_DETAIL_DATA_W cbSize: 8 on x64, 6 on x86
                    Marshal.WriteInt32(detailBuf, 0, IntPtr.Size == 8 ? 8 : 6);
                    uint dummy;
                    if (SetupDiGetDeviceInterfaceDetail(devInfo, ref ifData, detailBuf, reqSize, out dummy, IntPtr.Zero)) {
                        string devPath = Marshal.PtrToStringUni(IntPtr.Add(detailBuf, 4));
                        IntPtr h = CreateFile(devPath, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
                            IntPtr.Zero, OPEN_EXISTING, FILE_FLAGS, IntPtr.Zero);
                        if (h != IntPtr.Zero && h != new IntPtr(-1)) {
                            return h;
                        }
                        errMsg = "CreateFile failed on " + devPath + ": Win32=" + Marshal.GetLastWin32Error();
                    }
                } finally {
                    Marshal.FreeHGlobal(detailBuf);
                }
            }
            if (string.IsNullOrEmpty(errMsg)) errMsg = "Parsec VDD device interface not found (driver not installed or disabled).";
            return IntPtr.Zero;
        } finally {
            SetupDiDestroyDeviceInfoList(devInfo);
        }
    }

    public static int IoControl(IntPtr hVdd, uint code, byte[] payload, bool expectOutput) {
        if (hVdd == IntPtr.Zero || hVdd == new IntPtr(-1)) return -1;
        IntPtr pIn = Marshal.AllocHGlobal(32);
        IntPtr pOut = expectOutput ? Marshal.AllocHGlobal(4) : IntPtr.Zero;
        uint outSz = expectOutput ? 4u : 0u;
        IntPtr pOv = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(NATIVE_OVERLAPPED)));
        IntPtr hEvent = IntPtr.Zero;
        try {
            byte[] zeros = new byte[32];
            Marshal.Copy(zeros, 0, pIn, 32);
            if (payload != null && payload.Length > 0) {
                Marshal.Copy(payload, 0, pIn, Math.Min(payload.Length, 32));
            }
            if (pOut != IntPtr.Zero) Marshal.WriteInt32(pOut, 0, 0);

            hEvent = CreateEvent(IntPtr.Zero, true, false, null);
            var ov = new NATIVE_OVERLAPPED { hEvent = hEvent };
            Marshal.StructureToPtr(ov, pOv, false);

            bool ok = DeviceIoControl(hVdd, code, pIn, 32, pOut, outSz, IntPtr.Zero, pOv);
            if (!ok) {
                int err = Marshal.GetLastWin32Error();
                if (err != 997) return -1; // 997 = ERROR_IO_PENDING
            }
            uint wait = WaitForSingleObject(hEvent, 5000);
            if (wait != 0) {
                CancelIoEx(hVdd, pOv);
                return -1;
            }
            uint transferred = 0;
            if (!GetOverlappedResult(hVdd, pOv, out transferred, false)) {
                return -1;
            }
            return pOut != IntPtr.Zero ? Marshal.ReadInt32(pOut, 0) : 0;
        } finally {
            if (hEvent != IntPtr.Zero) NightSafeNative.CloseHandle(hEvent);
            Marshal.FreeHGlobal(pOv);
            if (pOut != IntPtr.Zero) Marshal.FreeHGlobal(pOut);
            Marshal.FreeHGlobal(pIn);
        }
    }

    public static int GetVersion(IntPtr hVdd) { return IoControl(hVdd, VDD_IOCTL_VERSION, null, true); }
    public static int AddDisplay(IntPtr hVdd) {
        int idx = IoControl(hVdd, VDD_IOCTL_ADD, null, true);
        if (idx >= 0) IoControl(hVdd, VDD_IOCTL_UPDATE, null, false);
        return idx;
    }
    public static bool Update(IntPtr hVdd) { return IoControl(hVdd, VDD_IOCTL_UPDATE, null, false) == 0; }
    public static void RemoveDisplay(IntPtr hVdd, int idx) {
        if (idx < 0) return;
        // 16-bit big-endian index per core/parsec-vdd.h
        byte[] data = new byte[] { (byte)((idx >> 8) & 0xFF), (byte)(idx & 0xFF) };
        IoControl(hVdd, VDD_IOCTL_REMOVE, data, false);
        IoControl(hVdd, VDD_IOCTL_UPDATE, null, false);
    }
}

public sealed class PhysicalOffController : IDisposable {
    private readonly object _lock = new object();
    private IntPtr _hVdd = IntPtr.Zero;
    private int _vddIndex = -1;
    private Thread _hbThread;
    private ManualResetEventSlim _hbStop;
    private long _hbOkCount = 0;
    private long _hbFailCount = 0;
    private NightSafeNative.DISPLAYCONFIG_PATH_INFO[] _savedPaths;
    private NightSafeNative.DISPLAYCONFIG_MODE_INFO[] _savedModes;
    private uint _savedTopo = 0;
    private bool _engaged = false;
    private bool _restored = false;
    private readonly List<string> _trace = new List<string>();

    public string LastError { get; private set; }
    public int DriverMinorVersion { get; private set; }
    public bool IsEngaged { get { return _engaged; } }
    public List<string> SavedDisplayNames { get; private set; }
    public string TraceSummary { get { return string.Join("\r\n", _trace); } }

    public PhysicalOffController() {
        LastError = "";
        DriverMinorVersion = -1;
        SavedDisplayNames = new List<string>();
    }

    private void Log(string msg) {
        _trace.Add(DateTime.Now.ToString("HH:mm:ss.fff") + " " + msg);
    }

    private bool StartVddAndWait(int waitMs, out string err) {
        err = "";
        string openErr;
        _hVdd = ParsecVddApi.OpenHandle(out openErr);
        if (_hVdd == IntPtr.Zero) {
            err = openErr;
            Log("OpenHandle failed: " + openErr);
            return false;
        }
        DriverMinorVersion = ParsecVddApi.GetVersion(_hVdd);
        _vddIndex = ParsecVddApi.AddDisplay(_hVdd);
        if (_vddIndex < 0) {
            err = "Parsec VDD_IOCTL_ADD failed (returned " + _vddIndex + ").";
            Log(err);
            CleanupVddOnly();
            return false;
        }
        Log("VDD added idx=" + _vddIndex + " ver=0." + DriverMinorVersion);

        _hbOkCount = 0;
        _hbFailCount = 0;
        _hbStop = new ManualResetEventSlim(false);
        _hbThread = new Thread(HeartbeatLoop);
        _hbThread.IsBackground = true;
        _hbThread.Priority = ThreadPriority.Highest;
        _hbThread.Start();

        var sw = Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < waitMs) {
            Thread.Sleep(150);
            NightSafeNative.DISPLAYCONFIG_PATH_INFO tmpPath;
            NightSafeNative.DISPLAYCONFIG_MODE_INFO[] tmpModes;
            if (FindParsecPath(out tmpPath, out tmpModes)) {
                bool isAct = (tmpPath.flags & NightSafeNative.DISPLAYCONFIG_PATH_ACTIVE) != 0;
                Log("ParsecVDA appeared in " + sw.ElapsedMilliseconds + "ms (active=" + isAct + ", src=" + tmpPath.sourceInfo.id + ", tgt=0x" + tmpPath.targetInfo.id.ToString("X") + ")");
                return true;
            }
        }
        err = "ParsecVDA virtual monitor did not appear in QueryDisplayConfig within " + waitMs + "ms (hbOk=" + _hbOkCount + ", hbFail=" + _hbFailCount + ").";
        Log(err);
        CleanupVddOnly();
        return false;
    }

    public bool Engage() {
        lock (_lock) {
            if (_engaged) return true;
            _restored = false;
            _trace.Clear();

            // 1. Snapshot exact pre-blackout physical display topology
            _savedTopo = NightSafeNative.GetCurrentTopology();
            SavedDisplayNames = NightSafeNative.ListActiveDisplayNames();
            if (!NightSafeNative.QuerySnapshot(NightSafeNative.QDC_ONLY_ACTIVE_PATHS, out _savedPaths, out _savedModes) ||
                _savedPaths == null || _savedPaths.Length == 0) {
                LastError = "Failed to snapshot active physical display topology.";
                Log(LastError);
                return false;
            }
            Log("Snapshot saved: topo=" + _savedTopo + " active=[" + string.Join(", ", SavedDisplayNames) + "]");

            // 2. Open Parsec VDD handle, add virtual display, start 50ms heartbeat, wait for arrival
            string startErr;
            if (!StartVddAndWait(6000, out startErr)) {
                LastError = startErr;
                return false;
            }

            // Let Windows PnP / CCD monitor-arrival persistence settle before first switch
            Thread.Sleep(700);

            // 3. Switch active topology to ONLY ParsecVDA with re-add recovery & sustained verification
            string lastAttemptErr = "";
            for (int attempt = 1; attempt <= 5; attempt++) {
                NightSafeNative.DISPLAYCONFIG_PATH_INFO vddPath;
                NightSafeNative.DISPLAYCONFIG_MODE_INFO[] allModes;
                if (!FindParsecPath(out vddPath, out allModes)) {
                    Log("Attempt " + attempt + ": ParsecVDA missing (hbOk=" + _hbOkCount + ", hbFail=" + _hbFailCount + "); re-adding VDD...");
                    CleanupVddOnly();
                    Thread.Sleep(400);
                    string reErr;
                    if (!StartVddAndWait(5000, out reErr) || !FindParsecPath(out vddPath, out allModes)) {
                        lastAttemptErr = "ParsecVDA disappeared and re-add failed on attempt " + attempt + ": " + reErr;
                        Thread.Sleep(500);
                        continue;
                    }
                    Thread.Sleep(600);
                }

                // If ParsecVDA is not yet active (e.g. external DP monitor held exclusive output), warm it up in extended topology first
                if ((vddPath.flags & NightSafeNative.DISPLAYCONFIG_PATH_ACTIVE) == 0) {
                    int extRc = ActivateParsecAlongsidePhysical(vddPath);
                    Log("Attempt " + attempt + ": warm-up extend ParsecVDA rc=" + extRc);
                    if (extRc == 0) {
                        Thread.Sleep(500);
                        FindParsecPath(out vddPath, out allModes);
                    }
                }

                var swSwitch = Stopwatch.StartNew();
                string usedStrategy;
                int rc = ApplyVirtualOnly(vddPath, allModes, out usedStrategy);
                swSwitch.Stop();
                Log("Attempt " + attempt + ": ApplyVirtualOnly(" + usedStrategy + ") rc=" + rc + " elapsed=" + swSwitch.ElapsedMilliseconds + "ms hbOk=" + _hbOkCount + " hbFail=" + _hbFailCount);
                if (rc != 0) {
                    lastAttemptErr = "SetDisplayConfig(virtual-only) failed with Win32 error=" + rc + " (attempt " + attempt + ", " + usedStrategy + ")";
                    Thread.Sleep(600);
                    continue;
                }

                // Verify 0 physical displays remain active AND stay off across 1.2s stabilization window
                Thread.Sleep(450);
                var active1 = NightSafeNative.ListActiveDisplayNames();
                bool onlyParsec1 = (active1.Count == 1 && active1[0].IndexOf("Parsec", StringComparison.OrdinalIgnoreCase) >= 0);
                Log("Attempt " + attempt + ": verify-1 active=[" + string.Join(", ", active1) + "]");
                if (!onlyParsec1) {
                    lastAttemptErr = "Attempt " + attempt + " verify-1 mismatch; active=" + string.Join(", ", active1);
                    Thread.Sleep(700);
                    continue;
                }

                Thread.Sleep(750);
                var active2 = NightSafeNative.ListActiveDisplayNames();
                bool onlyParsec2 = (active2.Count == 1 && active2[0].IndexOf("Parsec", StringComparison.OrdinalIgnoreCase) >= 0);
                Log("Attempt " + attempt + ": verify-2 active=[" + string.Join(", ", active2) + "]");
                if (onlyParsec2) {
                    _engaged = true;
                    return true;
                }
                lastAttemptErr = "Attempt " + attempt + " PnP snapback detected after 1.2s; active=" + string.Join(", ", active2);
                Thread.Sleep(700);
            }

            LastError = "Verification mismatch after 5 switch attempts: " + lastAttemptErr;
            Log("ENGAGE FAILED: " + LastError);
            RestoreTopologyInternal();
            CleanupVddOnly();
            return false;
        }
    }

    private int ActivateParsecAlongsidePhysical(NightSafeNative.DISPLAYCONFIG_PATH_INFO vddPath) {
        NightSafeNative.DISPLAYCONFIG_PATH_INFO[] activePaths;
        NightSafeNative.DISPLAYCONFIG_MODE_INFO[] activeModes;
        if (!NightSafeNative.QuerySnapshot(NightSafeNative.QDC_ONLY_ACTIVE_PATHS, out activePaths, out activeModes) || activePaths == null) {
            return -1;
        }
        var combined = new List<NightSafeNative.DISPLAYCONFIG_PATH_INFO>();
        foreach (var p in activePaths) {
            var cp = p;
            cp.flags = NightSafeNative.DISPLAYCONFIG_PATH_ACTIVE;
            cp.sourceInfo.modeInfoIdx = NightSafeNative.DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
            cp.targetInfo.modeInfoIdx = NightSafeNative.DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
            combined.Add(cp);
        }
        var vp = vddPath;
        vp.flags = NightSafeNative.DISPLAYCONFIG_PATH_ACTIVE;
        vp.sourceInfo.id = 0;
        vp.sourceInfo.modeInfoIdx = NightSafeNative.DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
        vp.targetInfo.modeInfoIdx = NightSafeNative.DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
        vp.targetInfo.rotation = 1;
        vp.targetInfo.scaling = 128;
        vp.targetInfo.refreshRate = new NightSafeNative.DISPLAYCONFIG_RATIONAL { Numerator = 0, Denominator = 0 };
        vp.targetInfo.scanLineOrdering = 0;
        combined.Add(vp);

        uint flags = NightSafeNative.SDC_APPLY | NightSafeNative.SDC_USE_SUPPLIED_DISPLAY_CONFIG |
                     NightSafeNative.SDC_ALLOW_CHANGES | NightSafeNative.SDC_NO_OPTIMIZATION;
        return NightSafeNative.SetDisplayConfig((uint)combined.Count, combined.ToArray(), 0, null, flags);
    }

    private bool FindParsecPath(out NightSafeNative.DISPLAYCONFIG_PATH_INFO vddPath, out NightSafeNative.DISPLAYCONFIG_MODE_INFO[] allModes) {
        vddPath = default(NightSafeNative.DISPLAYCONFIG_PATH_INFO);
        allModes = null;
        NightSafeNative.DISPLAYCONFIG_PATH_INFO[] allPaths;
        if (!NightSafeNative.QuerySnapshot(NightSafeNative.QDC_ALL_PATHS, out allPaths, out allModes) || allPaths == null) {
            return false;
        }
        bool haveCandidate = false;
        foreach (var p in allPaths) {
            if (!p.targetInfo.targetAvailable) continue;
            if (!NightSafeNative.IsParsecVddPath(p)) continue;
            if ((p.flags & NightSafeNative.DISPLAYCONFIG_PATH_ACTIVE) != 0) {
                vddPath = p;
                return true;
            }
            if (!haveCandidate || p.sourceInfo.id == 0) {
                vddPath = p;
                haveCandidate = true;
            }
        }
        return haveCandidate;
    }

    private int ApplyVirtualOnly(NightSafeNative.DISPLAYCONFIG_PATH_INFO rawPath, NightSafeNative.DISPLAYCONFIG_MODE_INFO[] allModes, out string strategy) {
        uint flagsClean = NightSafeNative.SDC_APPLY | NightSafeNative.SDC_USE_SUPPLIED_DISPLAY_CONFIG |
                          NightSafeNative.SDC_ALLOW_CHANGES | NightSafeNative.SDC_NO_OPTIMIZATION;

        // Strategy 1: Reuse existing active ParsecVDA source/target modes at (0,0) WITHOUT SDC_FORCE_MODE_ENUMERATION
        if (allModes != null && rawPath.sourceInfo.modeInfoIdx < allModes.Length && rawPath.targetInfo.modeInfoIdx < allModes.Length) {
            strategy = "ReuseModes-NoForceEnum";
            var p1 = rawPath;
            p1.flags = NightSafeNative.DISPLAYCONFIG_PATH_ACTIVE;
            var srcMode = allModes[rawPath.sourceInfo.modeInfoIdx];
            var tgtMode = allModes[rawPath.targetInfo.modeInfoIdx];
            if (srcMode.data != null && srcMode.data.Length >= 20) {
                BitConverter.GetBytes(0).CopyTo(srcMode.data, 12);
                BitConverter.GetBytes(0).CopyTo(srcMode.data, 16);
            }
            p1.sourceInfo.modeInfoIdx = 0;
            p1.targetInfo.modeInfoIdx = 1;
            var arrP = new NightSafeNative.DISPLAYCONFIG_PATH_INFO[] { p1 };
            var arrM = new NightSafeNative.DISPLAYCONFIG_MODE_INFO[] { srcMode, tgtMode };
            int rc1 = NightSafeNative.SetDisplayConfig(1, arrP, 2, arrM, flagsClean);
            if (rc1 == 0) return 0;
        }

        // Strategy 2: Clean single-path switch WITHOUT SDC_FORCE_MODE_ENUMERATION (avoids DP/UMDF re-enum drop)
        strategy = "CleanPath-NoForceEnum";
        var cleanPath = rawPath;
        cleanPath.flags = NightSafeNative.DISPLAYCONFIG_PATH_ACTIVE;
        cleanPath.sourceInfo.id = 0;
        cleanPath.sourceInfo.modeInfoIdx = NightSafeNative.DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
        cleanPath.targetInfo.modeInfoIdx = NightSafeNative.DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
        cleanPath.targetInfo.rotation = 1;  // IDENTITY
        cleanPath.targetInfo.scaling = 128; // PREFERRED
        cleanPath.targetInfo.refreshRate = new NightSafeNative.DISPLAYCONFIG_RATIONAL { Numerator = 0, Denominator = 0 };
        cleanPath.targetInfo.scanLineOrdering = 0;

        var onePath = new NightSafeNative.DISPLAYCONFIG_PATH_INFO[] { cleanPath };
        int rc = NightSafeNative.SetDisplayConfig(1, onePath, 0, null, flagsClean);
        if (rc == 0) return 0;

        // Strategy 3: Explicit 1920x1080 ARGB8888 source mode at (0,0) without force re-enum
        strategy = "Explicit1080p-NoForceEnum";
        var p3 = cleanPath;
        p3.sourceInfo.modeInfoIdx = 0;
        p3.targetInfo.modeInfoIdx = NightSafeNative.DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
        var sMode = new NightSafeNative.DISPLAYCONFIG_MODE_INFO {
            infoType = 1, // DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE
            id = p3.sourceInfo.id,
            adapterId = p3.sourceInfo.adapterId,
            data = new byte[48]
        };
        BitConverter.GetBytes(1920).CopyTo(sMode.data, 0);
        BitConverter.GetBytes(1080).CopyTo(sMode.data, 4);
        BitConverter.GetBytes(4).CopyTo(sMode.data, 8); // DISPLAYCONFIG_PIXELFORMAT_32BPP
        rc = NightSafeNative.SetDisplayConfig(1, new NightSafeNative.DISPLAYCONFIG_PATH_INFO[] { p3 },
            1, new NightSafeNative.DISPLAYCONFIG_MODE_INFO[] { sMode }, flagsClean);
        if (rc == 0) return 0;

        // Strategy 4: Last resort with SDC_FORCE_MODE_ENUMERATION
        strategy = "CleanPath-ForceEnum";
        uint flagsForce = flagsClean | NightSafeNative.SDC_FORCE_MODE_ENUMERATION;
        rc = NightSafeNative.SetDisplayConfig(1, onePath, 0, null, flagsForce);
        return rc;
    }

    private void HeartbeatLoop() {
        while (_hbStop != null && !_hbStop.IsSet) {
            try {
                if (_hVdd != IntPtr.Zero) {
                    if (ParsecVddApi.Update(_hVdd)) {
                        Interlocked.Increment(ref _hbOkCount);
                    } else {
                        Interlocked.Increment(ref _hbFailCount);
                    }
                }
            } catch {
                Interlocked.Increment(ref _hbFailCount);
            }
            if (_hbStop.Wait(50)) break;
        }
    }

    private void RestoreTopologyInternal() {
        uint flags = NightSafeNative.SDC_APPLY | NightSafeNative.SDC_USE_SUPPLIED_DISPLAY_CONFIG | NightSafeNative.SDC_ALLOW_CHANGES;
        int rc = -1;
        if (_savedPaths != null && _savedPaths.Length > 0) {
            if (_savedModes != null && _savedModes.Length > 0) {
                rc = NightSafeNative.SetDisplayConfig((uint)_savedPaths.Length, _savedPaths, (uint)_savedModes.Length, _savedModes, flags);
            }
            if (rc != 0) {
                var stripped = (NightSafeNative.DISPLAYCONFIG_PATH_INFO[])_savedPaths.Clone();
                for (int i = 0; i < stripped.Length; i++) {
                    stripped[i].flags = NightSafeNative.DISPLAYCONFIG_PATH_ACTIVE;
                    stripped[i].sourceInfo.modeInfoIdx = NightSafeNative.DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                    stripped[i].targetInfo.modeInfoIdx = NightSafeNative.DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                }
                rc = NightSafeNative.SetDisplayConfig((uint)stripped.Length, stripped, 0, null, flags);
            }
        }
        if (rc != 0 && (_savedTopo == 1 || _savedTopo == 2 || _savedTopo == 4 || _savedTopo == 8)) {
            NightSafeNative.SetDisplayTopology(_savedTopo);
        }
    }

    private void CleanupVddOnly() {
        if (_hbStop != null) {
            try { _hbStop.Set(); } catch {}
        }
        if (_hbThread != null && _hbThread.IsAlive) {
            try { _hbThread.Join(1000); } catch {}
        }
        if (_hVdd != IntPtr.Zero) {
            try {
                if (_vddIndex >= 0) {
                    ParsecVddApi.RemoveDisplay(_hVdd, _vddIndex);
                    Thread.Sleep(150);
                }
            } catch {}
            try { NightSafeNative.CloseHandle(_hVdd); } catch {}
            _hVdd = IntPtr.Zero;
            _vddIndex = -1;
        }
        if (_hbStop != null) {
            try { _hbStop.Dispose(); } catch {}
            _hbStop = null;
        }
    }

    public List<string> StopAndRestore() {
        lock (_lock) {
            if (_restored) return NightSafeNative.ListActiveDisplayNames();
            _restored = true;
            _engaged = false;

            // Step 1: Restore exact saved physical topology first
            RestoreTopologyInternal();

            // Step 2: Unplug Parsec virtual display & close handle
            CleanupVddOnly();

            // Step 3: Verify physical display is actually active; fallback cascade if needed
            Thread.Sleep(500);
            var active = NightSafeNative.ListActiveDisplayNames();
            bool hasPhysical = false;
            foreach (var nm in active) {
                if (nm.IndexOf("Parsec", StringComparison.OrdinalIgnoreCase) < 0) {
                    hasPhysical = true;
                    break;
                }
            }
            if (!hasPhysical) {
                uint[] fallbacks = { _savedTopo, NightSafeNative.SDC_TOPOLOGY_EXTERNAL, NightSafeNative.SDC_TOPOLOGY_CLONE, NightSafeNative.SDC_TOPOLOGY_INTERNAL };
                foreach (uint fb in fallbacks) {
                    if (fb == 0) continue;
                    if (NightSafeNative.SetDisplayTopology(fb) == 0) {
                        Thread.Sleep(500);
                        active = NightSafeNative.ListActiveDisplayNames();
                        if (active.Count > 0) break;
                    }
                }
            }
            return active;
        }
    }

    public void Dispose() {
        StopAndRestore();
    }
}

public sealed class GlobalWakeListener : IDisposable {
    private const int WH_KEYBOARD_LL = 13;
    private const int WH_MOUSE_LL    = 14;
    private const int WM_KEYDOWN     = 0x0100;
    private const int WM_SYSKEYDOWN  = 0x0104;
    private const int WM_LBUTTONDOWN = 0x0201;
    private const int WM_RBUTTONDOWN = 0x0204;
    private const int WM_HOTKEY      = 0x0312;
    private const int WM_QUIT        = 0x0012;
    private const uint MOD_ALT       = 0x0001;
    private const uint MOD_CONTROL   = 0x0002;
    private const uint VK_W          = 0x57;
    private const int VK_ESCAPE      = 0x1B;
    private const int VK_RETURN      = 0x0D;
    private const int VK_SPACE       = 0x20;
    private const int VK_Q           = 0x51;
    private const int HOTKEY_ID      = 0x7A01;

    private delegate IntPtr HookProc(int nCode, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    private struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam; public IntPtr lParam; public uint time; public int ptX; public int ptY; }

    [DllImport("user32.dll", SetLastError = true)] private static extern IntPtr SetWindowsHookEx(int idHook, HookProc lpfn, IntPtr hMod, uint dwThreadId);
    [DllImport("user32.dll", SetLastError = true)] private static extern bool UnhookWindowsHookEx(IntPtr hhk);
    [DllImport("user32.dll")] private static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", SetLastError = true)] private static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);
    [DllImport("user32.dll", SetLastError = true)] private static extern bool UnregisterHotKey(IntPtr hWnd, int id);
    [DllImport("user32.dll")] private static extern int GetMessage(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax);
    [DllImport("user32.dll")] private static extern bool PostThreadMessage(uint idThread, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll", CharSet = CharSet.Auto)] private static extern IntPtr GetModuleHandle(string lpModuleName);

    private readonly bool _interactiveMode;
    private readonly int _graceMs;
    private Thread _thread;
    private uint _threadId = 0;
    private IntPtr _kbHook = IntPtr.Zero;
    private IntPtr _msHook = IntPtr.Zero;
    private HookProc _kbDelegate;
    private HookProc _msDelegate;
    private readonly ManualResetEventSlim _ready = new ManualResetEventSlim(false);
    private Stopwatch _sw;
    private int _escTapCount = 0;
    private long _lastEscMs = 0;
    private volatile bool _wakeTriggered = false;
    private volatile string _wakeReason = "";

    public bool WakeTriggered { get { return _wakeTriggered; } }
    public string WakeReason { get { return _wakeReason; } }

    public GlobalWakeListener(bool interactiveMode, int graceMs) {
        _interactiveMode = interactiveMode;
        _graceMs = graceMs;
    }

    public void Start() {
        _wakeTriggered = false;
        _wakeReason = "";
        _ready.Reset();
        _sw = Stopwatch.StartNew();
        _thread = new Thread(MessageLoop);
        _thread.IsBackground = true;
        _thread.Start();
        _ready.Wait(3000);
    }

    private void TriggerWake(string reason) {
        if (!_wakeTriggered) {
            _wakeReason = reason;
            _wakeTriggered = true;
        }
    }

    private IntPtr KbHookCallback(int nCode, IntPtr wParam, IntPtr lParam) {
        if (nCode >= 0 && !_wakeTriggered && _sw.ElapsedMilliseconds >= _graceMs) {
            int msg = wParam.ToInt32();
            if (msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN) {
                // Ignore software-injected keystrokes (SendInput / auto-compact / automation):
                // KBDLLHOOKSTRUCT.flags at offset 8 -> LLKHF_INJECTED (0x10) | LLKHF_LOWER_IL_INJECTED (0x02)
                uint kFlags = (uint)Marshal.ReadInt32(lParam, 8);
                if ((kFlags & 0x12u) == 0) {
                    int vk = Marshal.ReadInt32(lParam, 0);
                    if (_interactiveMode) {
                        if (vk == VK_ESCAPE || vk == VK_SPACE || vk == VK_RETURN || vk == VK_Q) {
                            TriggerWake("Key(0x" + vk.ToString("X") + ")");
                        }
                    } else {
                        if (vk == VK_ESCAPE) {
                            long now = _sw.ElapsedMilliseconds;
                            if (now - _lastEscMs <= 1500) _escTapCount++; else _escTapCount = 1;
                            _lastEscMs = now;
                            if (_escTapCount >= 3) {
                                TriggerWake("Esc x3");
                            }
                        }
                    }
                }
            }
        }
        return CallNextHookEx(_kbHook, nCode, wParam, lParam);
    }

    private IntPtr MsHookCallback(int nCode, IntPtr wParam, IntPtr lParam) {
        if (nCode >= 0 && _interactiveMode && !_wakeTriggered && _sw.ElapsedMilliseconds >= _graceMs) {
            int msg = wParam.ToInt32();
            if (msg == WM_LBUTTONDOWN || msg == WM_RBUTTONDOWN) {
                // Ignore software-injected mouse clicks (SendInput / automation):
                // MSLLHOOKSTRUCT.flags at offset 12 -> LLMHF_INJECTED (0x01) | LLMHF_LOWER_IL_INJECTED (0x02)
                uint mFlags = (uint)Marshal.ReadInt32(lParam, 12);
                if ((mFlags & 0x03u) == 0) {
                    TriggerWake("MouseClick");
                }
            }
        }
        return CallNextHookEx(_msHook, nCode, wParam, lParam);
    }

    private void MessageLoop() {
        _threadId = GetCurrentThreadId();
        IntPtr hMod = GetModuleHandle(null);
        RegisterHotKey(IntPtr.Zero, HOTKEY_ID, MOD_CONTROL | MOD_ALT, VK_W);
        _kbDelegate = KbHookCallback;
        _kbHook = SetWindowsHookEx(WH_KEYBOARD_LL, _kbDelegate, hMod, 0);
        if (_interactiveMode) {
            _msDelegate = MsHookCallback;
            _msHook = SetWindowsHookEx(WH_MOUSE_LL, _msDelegate, hMod, 0);
        }
        _ready.Set();

        MSG msg;
        while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0) {
            if (msg.message == WM_HOTKEY && msg.wParam.ToInt32() == HOTKEY_ID) {
                TriggerWake("HotKey(Ctrl+Alt+W)");
            }
        }

        if (_kbHook != IntPtr.Zero) { UnhookWindowsHookEx(_kbHook); _kbHook = IntPtr.Zero; }
        if (_msHook != IntPtr.Zero) { UnhookWindowsHookEx(_msHook); _msHook = IntPtr.Zero; }
        UnregisterHotKey(IntPtr.Zero, HOTKEY_ID);
    }

    public void Stop() {
        if (_threadId != 0) {
            PostThreadMessage(_threadId, WM_QUIT, IntPtr.Zero, IntPtr.Zero);
        }
        if (_thread != null && _thread.IsAlive) {
            _thread.Join(1500);
        }
    }

    public void Dispose() {
        Stop();
        _ready.Dispose();
    }
}

public sealed class BlackoutOverlayController : IDisposable {
    private Thread _uiThread;
    private ApplicationContext _ctx;
    private readonly List<Form> _forms = new List<Form>();
    private readonly ManualResetEventSlim _ready = new ManualResetEventSlim(false);
    private volatile bool _closedByUser = false;
    private volatile bool _exitAppRequested = false;
    private volatile bool _running = false;
    private readonly bool _interactiveMode;
    private readonly bool _dimWmiOnDisplayChange;
    private readonly string _fallbackWarning;
    private bool _cursorHidden = false;

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    public bool IsRunning { get { return _running; } }
    public bool ClosedByUser { get { return _closedByUser; } }
    public bool ExitAppRequested { get { return _exitAppRequested; } }

    public BlackoutOverlayController(bool interactiveMode, bool dimWmiOnDisplayChange, string fallbackWarning) {
        _interactiveMode = interactiveMode;
        _dimWmiOnDisplayChange = dimWmiOnDisplayChange;
        _fallbackWarning = fallbackWarning ?? "";
    }

    public void Start() {
        if (_running) return;
        _closedByUser = false;
        _exitAppRequested = false;
        _ready.Reset();
        _uiThread = new Thread(RunUiLoop);
        _uiThread.SetApartmentState(ApartmentState.STA);
        _uiThread.IsBackground = true;
        _uiThread.Start();
        _ready.Wait(5000);
    }

    private void RunUiLoop() {
        try {
            NightSafeNative.EnablePerMonitorDpi();
            Application.EnableVisualStyles();
            _ctx = new ApplicationContext();
            _running = true;
            BuildForms();
            SystemEvents.DisplaySettingsChanged += OnDisplaySettingsChanged;
            _ready.Set();
            Application.Run(_ctx);
        } finally {
            SystemEvents.DisplaySettingsChanged -= OnDisplaySettingsChanged;
            RestoreCursor();
            ClearForms();
            _running = false;
            _ready.Set();
        }
    }

    private void OnDisplaySettingsChanged(object sender, EventArgs e) {
        if (_dimWmiOnDisplayChange) {
            NightSafeNative.SetWmiBrightnessNative(0);
        }
        if (_forms.Count > 0 && !_forms[0].IsDisposed) {
            try {
                _forms[0].BeginInvoke((Action)(() => RebuildForms()));
            } catch {}
        }
    }

    private void RestoreCursor() {
        if (_cursorHidden) {
            try { Cursor.Show(); } catch {}
            _cursorHidden = false;
        }
    }

    private void ClearForms() {
        foreach (var f in _forms) {
            try {
                if (!f.IsDisposed) f.Close();
                f.Dispose();
            } catch {}
        }
        _forms.Clear();
    }

    private void RebuildForms() {
        ClearForms();
        BuildForms();
    }

    private void BuildForms() {
        bool first = true;
        foreach (var scr in Screen.AllScreens) {
            var f = new Form();
            f.FormBorderStyle = FormBorderStyle.None;
            f.StartPosition = FormStartPosition.Manual;
            f.Bounds = scr.Bounds;
            f.BackColor = Color.Black;
            f.Opacity = 1.0;
            f.TopMost = true;
            f.ShowInTaskbar = false;
            f.KeyPreview = true;
            f.KeyDown += (s, e) => {
                if (e.KeyCode == Keys.Escape) {
                    _closedByUser = true;
                    if (_interactiveMode) _exitAppRequested = true;
                    ExitLoopInternal();
                } else if (e.KeyCode == Keys.Q) {
                    _closedByUser = true;
                    _exitAppRequested = true;
                    ExitLoopInternal();
                }
            };

            if (first) {
                var lbl = new Label();
                bool isFallback = !string.IsNullOrEmpty(_fallbackWarning);
                lbl.Text = isFallback
                    ? ("[降级提醒] 物理灭背光失败，已回退到软件纯黑遮罩（背光未彻底断电）| 按 ESC/Q 退出 | 详情见 nightrun-last.log")
                    : (_interactiveMode
                        ? "NightRun Overlay 纯黑防断网挂机中  |  按 ESC 或 Q 恢复亮屏并退出"
                        : "NightRun Overlay 纯黑挂机中  |  按 ESC 暂时亮屏查看进度 (不中断任务)  |  按 Q 恢复亮屏");
                lbl.ForeColor = isFallback ? Color.FromArgb(180, 90, 60) : Color.FromArgb(36, 36, 36);
                lbl.BackColor = Color.Black;
                lbl.AutoSize = true;
                lbl.Font = new Font("Microsoft YaHei UI", 10f);
                lbl.Location = new Point(24, scr.Bounds.Height - 44);
                f.Controls.Add(lbl);

                var hideTimer = new System.Windows.Forms.Timer();
                hideTimer.Interval = isFallback ? 5000 : 2000;
                hideTimer.Tick += (ts, te) => {
                    hideTimer.Stop();
                    hideTimer.Dispose();
                    if (!lbl.IsDisposed) lbl.Visible = false;
                };
                hideTimer.Start();
                first = false;
            }

            f.Show();
            try {
                SetWindowPos(f.Handle, new IntPtr(-1), scr.Bounds.X, scr.Bounds.Y, scr.Bounds.Width, scr.Bounds.Height, 0x0040);
            } catch {}
            _forms.Add(f);
        }

        if (_forms.Count > 0) {
            _forms[0].Activate();
            if (!_cursorHidden) {
                try { Cursor.Hide(); _cursorHidden = true; } catch {}
            }
        }
    }

    private void ExitLoopInternal() {
        RestoreCursor();
        ClearForms();
        if (_ctx != null) _ctx.ExitThread();
    }

    public void Stop() {
        if (!_running) return;
        if (_forms.Count > 0 && !_forms[0].IsDisposed) {
            try {
                _forms[0].BeginInvoke((Action)(() => ExitLoopInternal()));
            } catch {}
        } else if (_ctx != null) {
            try { _ctx.ExitThread(); } catch {}
        }
        if (_uiThread != null && _uiThread.IsAlive) {
            _uiThread.Join(2000);
        }
    }

    public void Dispose() {
        Stop();
        _ready.Dispose();
    }
}
"@

function Get-WmiLaptopBrightness {
    try {
        $b = Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBrightness -ErrorAction Stop | Select-Object -First 1
        if ($null -ne $b) { return [int]$b.CurrentBrightness }
    } catch {}
    return -1
}

function Set-WmiLaptopBrightness {
    param([int]$Level)
    if ($Level -lt 0 -or $Level -gt 100) { return $false }
    try {
        $m = Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBrightnessMethods -ErrorAction Stop | Select-Object -First 1
        if ($null -ne $m) {
            Invoke-CimMethod -InputObject $m -MethodName WmiSetBrightness -Arguments @{ Timeout = [uint32]1; Brightness = [byte]$Level } -ErrorAction Stop | Out-Null
            return $true
        }
    } catch {}
    return $false
}

function Get-KernelPower506Count {
    param([datetime]$Since)
    try {
        $ev = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 506; StartTime = $Since } -ErrorAction SilentlyContinue
        if ($null -eq $ev) { return 0 }
        return @($ev).Count
    } catch { return 0 }
}

function Test-QuickConnectivity {
    $upAdapters = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
        $_.Status -eq 'Up' -and $_.InterfaceDescription -notmatch 'Loopback'
    })
    if ($upAdapters.Count -eq 0) { return $false }
    foreach ($ep in @('223.5.5.5', '119.29.29.29')) {
        try {
            $tcp = New-Object System.Net.Sockets.TcpClient
            $iar = $tcp.BeginConnect($ep, 443, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(1500, $false) -and $tcp.Connected) {
                $tcp.Close()
                return $true
            }
            $tcp.Close()
        } catch {}
    }
    return $false
}

# Emergency manual brightness restore mode
if ($RestoreBrightness -ge 0) {
    $lvl = [math]::Max(0, [math]::Min(100, $RestoreBrightness))
    [NightSafeNative]::RestoreDdcBrightness($null, $lvl)
    Set-WmiLaptopBrightness -Level $lvl | Out-Null
    Write-Host "[NightRun] 已将外接屏(DDC/CI)与笔记本内屏(WMI)亮度恢复为 $lvl%。" -ForegroundColor Green
    exit 0
}

$exitCode = 0
$startTime = Get-Date
$powerReqHandle = [IntPtr]::Zero
$savedDdc = $null
$savedWmi = -1
$brightnessDimmed = $false
$savedTopology = [uint32]0
$topologySwitched = $false
$overlay = $null
$physOff = $null
$wakeListener = $null
$activeScreenMode = 'None'
$audioMutedByScript = $false
$savedAudioMuteList = $null

$Host.UI.RawUI.WindowTitle = "NightRun v3 S0-Safe - 物理灭背光防断网挂机"

function Get-TopologyLabel {
    param([uint32]$Topo)
    switch ($Topo) {
        1 { return 'InternalOnly (仅电脑屏幕)' }
        2 { return 'Clone (复制)' }
        4 { return 'Extend (扩展)' }
        8 { return 'ExternalOnly (仅外接屏)' }
        default { return "Unknown($Topo)" }
    }
}

function Switch-ToInternalTopologyIfRequested {
    if (-not $InternalOnly -or $NoBlackout) { return }
    $curTopo = [NightSafeNative]::GetCurrentTopology()
    $script:savedTopology = $curTopo
    if ($curTopo -eq 1) { return }
    $rc = [NightSafeNative]::SetDisplayTopology([NightSafeNative]::SDC_TOPOLOGY_INTERNAL)
    if ($rc -ne 0) {
        try {
            Start-Process -FilePath "$env:WINDIR\System32\DisplaySwitch.exe" -ArgumentList '/internal' -WindowStyle Hidden -Wait -ErrorAction SilentlyContinue
            $rc = 0
        } catch {}
    }
    if ($rc -eq 0) {
        $script:topologySwitched = $true
        Start-Sleep -Milliseconds 1200
    }
}

function Restore-AllDisplays {
    if ($null -ne $script:wakeListener) {
        try { $script:wakeListener.Dispose() } catch {}
        $script:wakeListener = $null
    }
    if ($null -ne $script:physOff) {
        $restoredNames = $script:physOff.StopAndRestore()
        $script:physOff = $null
        $script:activeScreenMode = 'None'
        Write-Host ("[NightRun] 已恢复物理显示器输出并卸载临时虚拟屏 -> 活动屏: " + ($restoredNames -join ', ')) -ForegroundColor Green
    }
    if ($null -ne $script:overlay) {
        try { $script:overlay.Dispose() } catch {}
        $script:overlay = $null
    }
    if ($script:topologySwitched -and $script:savedTopology -in @(2, 4, 8)) {
        $rc = [NightSafeNative]::SetDisplayTopology($script:savedTopology)
        if ($rc -ne 0) {
            $arg = switch ($script:savedTopology) { 2 { '/clone' } 4 { '/extend' } 8 { '/external' } default { '' } }
            if ($arg) {
                try { Start-Process -FilePath "$env:WINDIR\System32\DisplaySwitch.exe" -ArgumentList $arg -WindowStyle Hidden -Wait -ErrorAction SilentlyContinue } catch {}
            }
        }
        $script:topologySwitched = $false
        Start-Sleep -Milliseconds 1000
    }
    if ($script:brightnessDimmed) {
        if ($null -ne $script:savedDdc -and $script:savedDdc.Count -gt 0) {
            [NightSafeNative]::RestoreDdcBrightness($script:savedDdc, -1)
        }
        if ($script:savedWmi -ge 0) {
            Set-WmiLaptopBrightness -Level $script:savedWmi | Out-Null
        }
        $script:brightnessDimmed = $false
        Write-Host "[NightRun] 已自动恢复原显示器硬件亮度。" -ForegroundColor Green
    }
    if ($script:audioMutedByScript) {
        $restoredAudio = [NightSafeNative]::RestoreRenderRolesMute($script:savedAudioMuteList)
        Write-NightLog "Audio restored count=$restoredAudio"
        if ($restoredAudio -gt 0) {
            Write-Host "[NightRun] 已自动取消系统静音，恢复原音频状态。" -ForegroundColor Green
        }
        $script:audioMutedByScript = $false
        $script:savedAudioMuteList = $null
    }
}

function Engage-OverlayMode {
    param(
        [bool]$InteractiveMode,
        [string]$FallbackWarning = ''
    )
    if (-not $KeepBrightness) {
        $script:savedDdc = [NightSafeNative]::GetAndSetDdcBrightness((-not $InternalOnly), 0)
    }
    Switch-ToInternalTopologyIfRequested
    if (-not $KeepBrightness) {
        $script:savedWmi = Get-WmiLaptopBrightness
        if ($script:savedWmi -ge 0) { Set-WmiLaptopBrightness -Level 0 | Out-Null }
        $script:brightnessDimmed = $true
    }
    $script:overlay = New-Object BlackoutOverlayController($InteractiveMode, (-not $KeepBrightness), $FallbackWarning)
    $script:overlay.Start()
    $script:activeScreenMode = 'Overlay'
    Write-NightLog "Overlay engaged (Interactive=$InteractiveMode, Fallback='$FallbackWarning')"
}

function Engage-ScreenOff {
    param([bool]$InteractiveMode)
    if ($NoBlackout) {
        Write-Host "[NightRun] -NoBlackout 模式: 仅锁定 S0 防待机防断网，不息屏。" -ForegroundColor Yellow
        return
    }

    $wantPhysical = ($Mode -eq 'PhysicalOff' -or $Mode -eq 'Auto')
    if ($DelaySeconds -gt 0) {
        if ($wantPhysical) {
            $wakeHint = if ($InteractiveMode) { "按 Esc / 空格 / 回车 / 鼠标点击 / Ctrl+Alt+W 随时秒亮屏" } else { "任务结束自动亮屏，或按 Ctrl+Alt+W / 连按3次Esc 提前亮屏" }
            Write-Host "[NightRun] $DelaySeconds 秒后切断全部物理显示器信号 (100% 物理灭背光，不断网)..." -ForegroundColor Cyan
            Write-Host "           唤醒方式: $wakeHint" -ForegroundColor Yellow
        } else {
            Write-Host "[NightRun] $DelaySeconds 秒后进入 Overlay 纯黑+0%背光模式 (按 ESC 随时恢复)..." -ForegroundColor Cyan
        }
        Start-Sleep -Seconds $DelaySeconds
    }

    $fallbackReason = ''
    if ($wantPhysical) {
        $ctrl = New-Object PhysicalOffController
        if ($ctrl.Engage()) {
            $script:physOff = $ctrl
            $script:activeScreenMode = 'PhysicalOff'
            $script:wakeListener = New-Object GlobalWakeListener($InteractiveMode, 2500)
            $script:wakeListener.Start()
            Write-NightLog ("PhysicalOff SUCCESS:`r`n" + $ctrl.TraceSummary)
            Write-Host ("[NightRun] [PhysicalOff 已生效] Parsec VDD v0." + $ctrl.DriverMinorVersion + " 虚拟屏接管成功；全部物理显示器已断信号灭背光！") -ForegroundColor Green
            return
        } else {
            $fallbackReason = $ctrl.LastError
            Write-NightLog ("PhysicalOff FAILED: " + $ctrl.LastError + "`r`n" + $ctrl.TraceSummary)
            Write-Host ("[NightRun] [WARN] PhysicalOff 启动失败: " + $ctrl.LastError) -ForegroundColor Yellow
            try { $ctrl.Dispose() } catch {}
            if ($StrictPhysical) {
                throw "StrictPhysical enabled and PhysicalOff failed: $($ctrl.LastError)"
            }
            Write-Host "[NightRun] 自动回退至 Overlay (纯黑遮罩 + 0% 背光) 模式..." -ForegroundColor Yellow
        }
    }

    Engage-OverlayMode -InteractiveMode $InteractiveMode -FallbackWarning $fallbackReason
}

function Test-UserRequestedWake {
    if ($null -ne $script:wakeListener -and $script:wakeListener.WakeTriggered) { return $true }
    if ($null -ne $script:overlay -and $script:overlay.ClosedByUser) { return $true }
    return $false
}

try {
    $powerLine = [System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus
    if ($powerLine -ne [System.Windows.Forms.PowerLineStatus]::Online) {
        Write-Host "[WARN] 当前未接通交流电源 (AC)！Windows 11 S0 现代待机在纯电池模式下会于约 5 分钟后强制忽略防休眠锁，请插上电源适配器！" -ForegroundColor Red
    }

    $powerReqHandle = [NightSafeNative]::AcquirePowerRequest("NightRun v3 S0-Safe PhysicalOff Keep-Awake")
    $prev = [NightSafeNative]::SetThreadExecutionState(
        [NightSafeNative]::ES_CONTINUOUS -bor [NightSafeNative]::ES_SYSTEM_REQUIRED -bor [NightSafeNative]::ES_DISPLAY_REQUIRED
    )
    if ($prev -eq 0) {
        throw "SetThreadExecutionState(ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED) failed."
    }
    $isInteractiveRun = ($SelfTestSeconds -le 0 -and [string]::IsNullOrWhiteSpace($FilePath) -and [string]::IsNullOrWhiteSpace($Command) -and $WaitPid -le 0 -and $DurationMinutes -le 0 -and $DurationSeconds -le 0)
    $shouldMute = (-not $NoMute) -and ($MuteAudio.IsPresent -or $isInteractiveRun)
    if ($shouldMute) {
        $muteErr = ''
        $muteSaved = [NightSafeNative]::MuteAllRenderRoles([ref]$muteErr)
        if ($null -ne $muteSaved -and $muteSaved.Count -gt 0) {
            $script:savedAudioMuteList = $muteSaved
            $script:audioMutedByScript = $true
            Write-NightLog ("Audio muted endpoints=" + $muteSaved.Count + " err='" + $muteErr + "'")
            Write-Host ("[NightRun] 已自动静音系统音频 (" + $muteSaved.Count + " 个输出端点)，唤醒后自动恢复。") -ForegroundColor Green
        } else {
            Write-NightLog ("Audio mute failed: " + $muteErr)
            Write-Host ("[NightRun] [WARN] 自动静音失败: " + $muteErr) -ForegroundColor Yellow
        }
    }

    Write-Host "=======================================================================" -ForegroundColor Cyan
    Write-Host "  NightRun v3 S0-Safe 物理灭背光防断网挂机  ($(Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))" -ForegroundColor Cyan
    Write-Host "  模式: $Mode | 防待机锁: PowerRequest(Display+System) + ES_DISPLAY_REQUIRED" -ForegroundColor Green
    Write-Host "  电源状态: $powerLine | 安全兜底: Parsec VDD 1秒断心跳自动亮屏 + 热键 Ctrl+Alt+W" -ForegroundColor Gray
    Write-Host "=======================================================================" -ForegroundColor Cyan

    if ($SelfTestSeconds -gt 0) {
        $testStart = Get-Date
        $ev506Before = Get-KernelPower506Count -Since $testStart.AddSeconds(-5)
        Write-Host "[SelfTest] 开始 $SelfTestSeconds 秒真机验收 (Mode=$Mode, NoBlackout=$($NoBlackout.IsPresent))..." -ForegroundColor Yellow
        Engage-ScreenOff -InteractiveMode $false

        $activeDuringTest = ([NightSafeNative]::ListActiveDisplayNames() -join ', ')
        $endAt = (Get-Date).AddSeconds($SelfTestSeconds)
        $ticks = 0
        $netFail = 0
        $maxGap = 0.0
        $lastTick = Get-Date
        $wokeEarly = $false

        while ((Get-Date) -lt $endAt) {
            [NightSafeNative]::SetThreadExecutionState(
                [NightSafeNative]::ES_CONTINUOUS -bor [NightSafeNative]::ES_SYSTEM_REQUIRED -bor [NightSafeNative]::ES_DISPLAY_REQUIRED
            ) | Out-Null
            if (-not $wokeEarly -and (Test-UserRequestedWake)) {
                $wokeEarly = $true
                Restore-AllDisplays
                Write-Host "[SelfTest] 收到手动唤醒指令，提前亮屏并继续完成剩余网络检测..." -ForegroundColor Yellow
            }
            $now = Get-Date
            $gap = ($now - $lastTick).TotalSeconds
            if ($ticks -gt 0 -and $gap -gt $maxGap) { $maxGap = $gap }
            $lastTick = $now
            $ticks++
            if (-not (Test-QuickConnectivity)) { $netFail++ }
            Start-Sleep -Seconds 2
        }

        $usedMode = $activeScreenMode
        Restore-AllDisplays
        $activeAfterTest = ([NightSafeNative]::ListActiveDisplayNames() -join ', ')
        $ev506After = Get-KernelPower506Count -Since $testStart
        $passed = ($netFail -eq 0 -and $ev506After -eq 0 -and $maxGap -lt 6.0)
        Write-Host "-----------------------------------------------------------------------" -ForegroundColor Cyan
        Write-Host "[SelfTest RESULT] Pass=$passed | ActiveMode=$usedMode | Ticks=$ticks | NetFail=$netFail | MaxLoopGap=$([math]::Round($maxGap,2))s | KernelPower506_New=$ev506After (Before=$ev506Before)" -ForegroundColor $(if ($passed) { 'Green' } else { 'Red' })
        Write-Host "[SelfTest DISPLAYS] During=[$activeDuringTest] -> Restored=[$activeAfterTest]" -ForegroundColor Cyan
        Write-Host "-----------------------------------------------------------------------" -ForegroundColor Cyan
        if (-not $passed) { $exitCode = 2 }
    }
    elseif (-not [string]::IsNullOrWhiteSpace($FilePath)) {
        $displayArgs = if (-not [string]::IsNullOrWhiteSpace($ArgString)) { $ArgString } else { $ArgumentList -join ' ' }
        Write-Host "[NightRun] Mode=Process: $FilePath $displayArgs" -ForegroundColor Yellow
        Engage-ScreenOff -InteractiveMode $false
        $pArgs = @{ FilePath = $FilePath; NoNewWindow = $true; PassThru = $true }
        if (-not [string]::IsNullOrWhiteSpace($ArgString)) {
            $pArgs['ArgumentList'] = $ArgString
        } elseif ($ArgumentList.Count -gt 0) {
            $pArgs['ArgumentList'] = $ArgumentList
        }
        $child = Start-Process @pArgs
        $null = $child.Handle
        while (-not $child.HasExited) {
            [NightSafeNative]::SetThreadExecutionState(
                [NightSafeNative]::ES_CONTINUOUS -bor [NightSafeNative]::ES_SYSTEM_REQUIRED -bor [NightSafeNative]::ES_DISPLAY_REQUIRED
            ) | Out-Null
            if (Test-UserRequestedWake) {
                Restore-AllDisplays
            }
            Start-Sleep -Seconds 1
        }
        $child.WaitForExit()
        $exitCode = if ($null -ne $child.ExitCode) { [int]$child.ExitCode } else { 0 }
        Write-Host "[NightRun] 进程已结束 (ExitCode=$exitCode, 耗时 $([math]::Round(((Get-Date)-$startTime).TotalMinutes, 2)) min)." -ForegroundColor Cyan
    }
    elseif (-not [string]::IsNullOrWhiteSpace($Command)) {
        Write-Host "[NightRun] Mode=PowerShellCommand: $Command" -ForegroundColor Yellow
        Engage-ScreenOff -InteractiveMode $false
        $sb = [scriptblock]::Create($Command)
        $global:LASTEXITCODE = 0
        & $sb
        if ($null -ne $LASTEXITCODE) { $exitCode = $LASTEXITCODE }
        Write-Host "[NightRun] 命令已结束 (ExitCode=$exitCode, 耗时 $([math]::Round(((Get-Date)-$startTime).TotalMinutes, 2)) min)." -ForegroundColor Cyan
    }
    elseif ($WaitPid -gt 0) {
        $proc = Get-Process -Id $WaitPid -ErrorAction SilentlyContinue
        if (-not $proc) {
            Write-Host "[NightRun] PID $WaitPid 未在运行。" -ForegroundColor Red
            $exitCode = 1
        } else {
            Write-Host "[NightRun] Mode=WaitPid: 守护 $($proc.ProcessName) (PID=$WaitPid)..." -ForegroundColor Yellow
            Engage-ScreenOff -InteractiveMode $false
            while (Get-Process -Id $WaitPid -ErrorAction SilentlyContinue) {
                [NightSafeNative]::SetThreadExecutionState(
                    [NightSafeNative]::ES_CONTINUOUS -bor [NightSafeNative]::ES_SYSTEM_REQUIRED -bor [NightSafeNative]::ES_DISPLAY_REQUIRED
                ) | Out-Null
                if (Test-UserRequestedWake) {
                    Restore-AllDisplays
                }
                Start-Sleep -Seconds 2
            }
            Write-Host "[NightRun] 守护进程 PID $WaitPid 已退出 (耗时 $([math]::Round(((Get-Date)-$startTime).TotalMinutes, 2)) min)." -ForegroundColor Cyan
        }
    }
    elseif ($DurationMinutes -gt 0 -or $DurationSeconds -gt 0) {
        $totalSec = ($DurationMinutes * 60) + $DurationSeconds
        $endTime = $startTime.AddSeconds($totalSec)
        Write-Host "[NightRun] Mode=Timer: 挂机 $totalSec 秒 (至 $($endTime.ToString('HH:mm:ss')))." -ForegroundColor Yellow
        Engage-ScreenOff -InteractiveMode $false
        while ((Get-Date) -lt $endTime) {
            [NightSafeNative]::SetThreadExecutionState(
                [NightSafeNative]::ES_CONTINUOUS -bor [NightSafeNative]::ES_SYSTEM_REQUIRED -bor [NightSafeNative]::ES_DISPLAY_REQUIRED
            ) | Out-Null
            if (Test-UserRequestedWake) {
                Restore-AllDisplays
            }
            $rem = [math]::Ceiling(($endTime - (Get-Date)).TotalSeconds)
            if ($rem -le 0) { break }
            Start-Sleep -Milliseconds ([math]::Min(1000, $rem * 1000))
        }
        Write-Host "[NightRun] 定时挂机已完成。" -ForegroundColor Cyan
    }
    else {
        Write-Host "[NightRun] Mode=Interactive: 物理灭屏后按 [Esc / 空格 / 回车 / 鼠标点击 / Ctrl+Alt+W] 随时秒亮屏退出。" -ForegroundColor Yellow
        Engage-ScreenOff -InteractiveMode $true
        while ($true) {
            [NightSafeNative]::SetThreadExecutionState(
                [NightSafeNative]::ES_CONTINUOUS -bor [NightSafeNative]::ES_SYSTEM_REQUIRED -bor [NightSafeNative]::ES_DISPLAY_REQUIRED
            ) | Out-Null
            if ($null -ne $wakeListener -and $wakeListener.WakeTriggered) {
                Write-NightLog ("Wake triggered: " + $wakeListener.WakeReason)
                Write-Host ("[NightRun] 收到全局唤醒事件: " + $wakeListener.WakeReason) -ForegroundColor Cyan
                break
            }
            if ($null -ne $overlay -and $overlay.ExitAppRequested) {
                Write-NightLog "Wake triggered: OverlayExitRequested"
                Write-Host "[NightRun] 收到暗屏界面退出指令。" -ForegroundColor Cyan
                break
            }
            if ([Console]::KeyAvailable) {
                $k = [Console]::ReadKey($true)
                if ($k.Key -eq [ConsoleKey]::Q -or $k.Key -eq [ConsoleKey]::Escape) {
                    Write-NightLog ("Wake triggered: ConsoleKey(" + $k.Key + ")")
                    Write-Host "[NightRun] 收到控制台退出指令。" -ForegroundColor Cyan
                    break
                }
            }
            Start-Sleep -Milliseconds 150
        }
    }
}
finally {
    Restore-AllDisplays
    if ($powerReqHandle -ne [IntPtr]::Zero) {
        [NightSafeNative]::ReleasePowerRequest($powerReqHandle)
    }
    [NightSafeNative]::SetThreadExecutionState([NightSafeNative]::ES_CONTINUOUS) | Out-Null
    Write-Host "[NightRun] 已安全释放 S0 防待机锁并恢复显示器设置。" -ForegroundColor Green
}

exit $exitCode
