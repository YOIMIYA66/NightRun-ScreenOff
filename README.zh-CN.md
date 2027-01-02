# NightRun-ScreenOff

**专为 Windows 11 S0 现代待机（Modern Standby）笔记本打造的 100% 物理灭背光防断网挂机工具——零 UAC 运行、不断网、三重兜底秒亮屏。**

<p align="center">
  <a href="./README.md">English</a> ·
  <a href="./README.zh-CN.md"><strong>简体中文</strong></a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Windows-11%20S0%20Modern%20Standby-0078D4?logo=windows&logoColor=white" alt="Windows 11" />
  <img src="https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?logo=powershell&logoColor=white" alt="PowerShell 5.1+" />
  <img src="https://img.shields.io/badge/%E8%BF%90%E8%A1%8C%E6%9D%83%E9%99%90-%E5%85%8D%E7%AE%A1%E7%90%86%E5%91%98_%2F_0_UAC-2EA043" alt="免管理员运行" />
  <img src="https://img.shields.io/badge/%E4%BB%93%E5%BA%93%E4%BA%8C%E8%BF%9B%E5%88%B6-0_(%E7%BA%AF%E8%84%9A%E6%9C%AC)-24292F" alt="零二进制" />
  <img src="https://img.shields.io/badge/License-MIT-blue" alt="MIT License" />
</p>

---

## 为什么需要这个工具？

在现代 Windows 11 笔记本（启用 **S0 现代待机 / Disconnected Standby**）上，用传统方式熄屏（发送 `SC_MONITORPOWER=2` 或等待系统超时关屏）会在约 **0.13 秒** 内触发 **`Kernel-Power 事件 506（DisconnectedStandby=true）`**——即使脚本已经持有 `ES_SYSTEM_REQUIRED` 锁也挡不住：

- Wi-Fi 自动断连或限速
- Chrome / Google Colab / SSH / 后台 Python 训练与 API 批处理任务被系统 DAM 挂起
- 而单纯的“全黑遮罩层”在深夜卧室里仍然会让 IPS/LCD 屏幕漏出明显背光

**`NightRun-ScreenOff`** 从底层原理解决这一痛点：**不禁用现代待机、不装远程控制软件、运行时零 UAC 弹窗、所有物理屏 100% 断信号灭背光（0.0 nits 一丝光不透），同时让 Wi-Fi 与后台任务满血跑通宵。**

---

## 核心原理

```mermaid
flowchart LR
    A["1. 持有 S0 免疫双锁<br/>PowerCreateRequest(Display+System)<br/>+ ES_DISPLAY_REQUIRED"] --> B["2. 快照精确显示拓扑<br/>Win32 QueryDisplayConfig<br/>(分辨率 / 高刷 / 缩放 / HDR)"]
    B --> C["3. 热插拔 1 块虚拟屏<br/>微软 WHQL Parsec VDD (IddCx)<br/>50ms IOCTL 心跳维持"]
    C --> D["4. 切换仅虚拟屏输出<br/>Win32 SetDisplayConfig"]
    D --> E["所有物理屏彻底断信号<br/>100% 硬件灭背光<br/>(0.0 nits · 零漏光)"]
    D --> F["Windows 仍见活动显示<br/>Kernel-Power 506 = 0<br/>Wi-Fi / 后台任务 100% 在线"]
    E & F --> G["5. 唤醒 / 任务结束 / 异常崩溃<br/>无损还原物理显示拓扑<br/>+ 拔除虚拟屏 (1秒硬件看门狗)"]
```

### 双模式对比

| 模式 | 屏幕黑度 | S0 事件 506 / 断网 | 运行时 UAC | 是否需装驱动 | 适用场景 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **`PhysicalOff`（默认）** | **0.0 nits（100% 硬件断信号灭背光）** | **0（完全免疫）** | **无需** | 仅首次装 WHQL Parsec VDD v0.45 | 卧室夜间挂机、Colab/本地训练、通宵跑 API、多屏笔记本 |
| **`Overlay`**（`-Mode Overlay`） | WMI/DDC-CI 0% 亮度 + `#000000` 顶层黑幕 | **0（完全免疫）** | **无需** | **无需** | 零驱动临时方案，或不想切换显示拓扑时 |
| **`Auto`**（`-Mode Auto`） | 优先 PhysicalOff，无驱动自动降级 Overlay | **0（完全免疫）** | **无需** | 可选 | 跨机器通用自动化脚本 |

---

## 三重安全兜底（绝不会黑屏卡死）

1. **全局唤醒（防睡觉碰桌子误亮屏）**：
   - **交互挂机模式**：按 `Esc` / `空格` / `回车` / `Q` / 鼠标点击 / `Ctrl+Alt+W` 任意一个 1 秒内无损亮屏退出，**特意忽略轻微鼠标抖动**。
   - **任务 / PID / 定时模式**：目标进程结束或倒计时到期后自动亮屏；中途想提前亮屏看一眼，按 **`Ctrl+Alt+W`** 或 **1.5 秒内连按 3 次 `Esc`** 即可恢复屏幕，**不会中断后台任务**。
2. **精确拓扑快照、抗 Windows PnP 回弹重试与双点复验**：
   - 熄屏前完整记录当前 `DISPLAYCONFIG_PATH_INFO` / `DISPLAYCONFIG_MODE_INFO`（原样保留 2K@200Hz、缩放比例、HDR 等）。
   - 切屏优先采用不带 `SDC_FORCE_MODE_ENUMERATION` 的 `SDC_NO_OPTIMIZATION` 复用模式切换（避免外接高刷 DP 屏强制重枚举触发 `ParsecVDA` 闪退），支持先温和扩展激活再切单虚拟屏、虚拟屏消失时自动重新 `AddDisplay()`、最多 5 次重试及 1.2 秒双点稳态复验，并将详细诊断轨迹写入 `nightrun-last.log`。
   - 退出时通过 `SetDisplayConfig` 精确还原、显式下发 `VDD_IOCTL_REMOVE` 拔掉虚拟屏，并复验物理屏恢复状态。
   - 若因驱动异常降级至 `Overlay`，遮罩采用真正 `Opacity = 1.0`（`HWND_TOPMOST`）并在左下角显示 5 秒降级提醒，不再静默掩盖失败。
3. **驱动层 1 秒硬件看门狗**：
   - Parsec VDD 依赖 50ms IOCTL 心跳维持虚拟屏存在。即便脚本意外崩溃或被 `taskkill /F` 强杀，驱动会在约 **1 秒后自动拔除虚拟屏**，Windows 立即点亮所有物理显示器。

---

## 快速上手

### 第一步：一次性安装独立 WHQL 虚拟屏驱动（仅 `PhysicalOff` 模式需要）

> **本仓库不含任何编译后的 `.exe` / `.dll` 二进制文件。** 安装脚本会直接从 Parsec 官方 CDN 拉取微软 WHQL 签名的 `parsec-vdd-0.45.0.0.exe`，严格校验 **SHA-256**（`E23332448FDAF5AA017CB308DB5EF6855FAC526A7DED05D80C039404126D5362`）与 **Authenticode 数字签名**（`Parsec Cloud, Inc.` 及 `Microsoft Windows Hardware Compatibility Publisher`），**只安装纯驱动本身**（不装 Parsec 客户端、无常驻后台进程、平时 0 块幽灵虚拟屏）。

1. 确保本机已安装 [7-Zip](https://www.7-zip.org/)（`winget install 7zip.7zip`），用于静默提取纯驱动文件。
2. 双击 **`scripts\Install-ParsecVDD.bat`**（仅此一次授权 UAC）。
3. *（可选）* 一键在桌面生成免 UAC 快捷方式：
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Create-DesktopShortcut.ps1
   ```

*（如果暂时不想装任何驱动，可跳过第一步，直接用 `-Mode Overlay` 模式。）*

### 第二步：运行内置 15 秒真机物理灭屏自检（免管理员权限）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -SelfTestSeconds 15
```

脚本会真实切断所有物理屏信号 15 秒，期间每 2 秒巡检联网与 `Kernel-Power 506` 事件，结束后自动无损恢复物理屏并输出验收结果：

```text
[SelfTest RESULT] Pass=True | ActiveMode=PhysicalOff | Ticks=8 | NetFail=0 | MaxLoopGap=2.01s | KernelPower506_New=0 (Before=0)
[SelfTest DISPLAYS] During=[ParsecVDA] -> Restored=[你的物理显示器]
```

### 第三步：日常与科研自动化用法

```powershell
# 1. 晚上睡觉一键息屏挂机（3 秒倒计时后全物理屏灭背光 + 默认全角色静音，唤醒自动恢复；如不想静音可加 -NoMute）
powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1

# 2. 包裹 Python 训练 / 评测脚本（跑完自动恢复物理屏，并原样透传退出码）
powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -FilePath python -ArgString "train.py --epochs 50"

# 3. 挂载守护已在后台运行的进程 PID（强制真硬件灭背光 + 自动静音，任务结束自动亮屏并恢复声音）
powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -WaitPid 12345 -StrictPhysical -MuteAudio

# 4. 定时息屏挂机（例如 8 小时）
powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -DurationMinutes 480

# 5. 仅保活不断网（不关屏）
powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -NoBlackout

# 6. 切换至无驱动纯黑遮罩 + 0% 背光模式
powershell -NoProfile -ExecutionPolicy Bypass -File .\NightRun-ScreenOff.ps1 -Mode Overlay
```

---

## 一键彻底卸载

随时双击 **`scripts\Uninstall-ParsecVDD.bat`**（授权一次 UAC），脚本会通过 Windows 内置 `pnputil.exe` 彻底卸载 `Root\Parsec\VDA` 设备节点并清除 DriverStore 中的 OEM INF 驱动包，不留残留。

---

## 致谢与许可

- 核心基于 Win32 `PowerCreateRequest`、`SetThreadExecutionState`、CCD `QueryDisplayConfig` / `SetDisplayConfig` 与 [nomi-san/parsec-vdd](https://github.com/nomi-san/parsec-vdd) 公开的 Parsec VDD IddCx IOCTL 协议实现。
- 本仓库脚本以 [MIT License](./LICENSE) 开源；Parsec Virtual Display Driver 版权归 Parsec Cloud, Inc. 所有，仅在安装时由用户直接从 Parsec 官方 CDN 拉取。
