# mechrevo-mux

> Lightweight dark-mode GPU mode switcher & D3cold hot-unplug helper for MECHREVO (`GCUService`) laptops.

面向机械革命（MECHREVO）笔记本的轻量级深色显卡模式切换与独显 `D3cold` 热拔出清场工具。直接通过本机 `GCUService` MQTT 接口与 Windows `cfgmgr32.dll` 底层通信，无需打开臃肿的官方控制中心前端即可快速切换四种显卡工作模式。

![mechrevo-mux UI Preview](docs/screenshots/ui-preview.png)

---

## 核心特性

- **四种工作模式覆盖**
  - **仅核显（核显省电：开启）**：自动停用控制中心独显轮询、清理后台占用并等待 `RP11` 根端口进入 `D3cold`，免重启热拔出断电独显。
  - **混合输出（核显省电：关闭）**：免重启唤醒独显并恢复 NVIDIA 容器服务与 HDMI 音频控制器（从独显直连切回需重启）。
  - **混合输出 · 自动省电**：插电自动混合输出，拔电用电池时自动断电独显切入仅核显。
  - **独显直连（游戏满血）**：写入 BIOS `OemDisplayMode` 变量并重启进入直连模式。
- **彻底解决「热切仅核显反复超时」根因**
  - 官方控制中心前端打开首页后常残留 `System_ON` 状态，导致 `GCUService` 每 **2 秒**向独显发起一次 NVAPI 轮询（`System/GpuInfo`），不断打断 4 秒的 HDAudio / PCIe 根端口（`RP11`）`D3cold` 空闲窗口。
  - 本工具在清场与切换前自动向 `System/Control` 发送 `{"Action":"System_OFF"}`，使独显、NV 音频与 `RP11` 在约 **7 秒内**自然进入 `D3cold`，无需粗暴禁用音频设备。
- **毫秒级硬件状态查询且绝不唤醒休眠独显**
  - 使用内联 C# 直接调用 `cfgmgr32.dll`（`PnpFastHelper`）读取 PCIe 设备树电源状态（耗时 `<2 ms`），独显处于 `D3` 或离线时绝不调用 `nvidia-smi` 或 WMI 显卡查询。
  - 安装时自动通过 `HKCU:\Software\Microsoft\DirectX\UserGpuPreferences` 将启动器绑定到核显（`GpuPreference=1;`），保持 WPF 硬件加速丝滑流畅的同时绝不触发独显通电。
- **免打扰交互与暗色暖石界面**
  - Warm Obsidian (`#141210`) / Charcoal (`#1C1917`) 深色暖石排版、DWM 原生暗色标题栏、自定义极简胶囊滚动条、独立 WinEXE 宿主（无黑框闪烁、原生任务栏图标）。
  - 切换过程去除冗余确认框：后台监控/覆盖层进程（如 `NVIDIA Overlay`、`HWiNFO64`、`MSIAfterburner`、`RTSS` 等）自动静默关闭；仅对**可能丢失未保存数据的前台用户程序**、**外接显示器**以及**需要重启电脑的 MUX 切换**保留确认提示，并以 Windows 系统提示音反馈切换成功 / 超时。

---

## 环境要求与已验证机型

- **操作系统**：Windows 10 / Windows 11 (x64)
- **运行时**：Windows 内置 PowerShell 5.1 与 .NET Framework 4.x（**零外部依赖**，无需安装 .NET SDK 或第三方库）
- **驱动与服务**：已安装官方机械革命控制中心（后台需存在 `GCUBridge` 服务与 `GCUService` 进程）
- **实机验证平台**：MECHREVO YAOSHI Series（`YAOSHI Series-XxPTL5xx`，Intel Panther Lake + NVIDIA GeForce RTX 5060 Laptop GPU，BIOS `N.1.09MRO14`）

---

## 快速开始

### 1. 仅编译到仓库 `dist/` 目录

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\build.ps1
```

编译产物位于 `dist\MechrevoGpuSwitch.exe` 与 `dist\MechrevoGpuSwitch.ps1`，可直接双击 `dist\MechrevoGpuSwitch.exe` 运行。

### 2. 编译并安装到本机（推荐，含桌面快捷方式与核显绑定）

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1
```

`install.ps1` 会自动完成：
1. 校验 `src\MechrevoGpuSwitch.ps1` 语法；
2. 调用系统内置 `csc.exe` 编译 `MechrevoGpuSwitch.exe`（若存在官方控制中心图标则自动嵌入）；
3. 部署到 `%LOCALAPPDATA%\MechrevoGpuSwitch\`；
4. 在注册表 `HKCU:\Software\Microsoft\DirectX\UserGpuPreferences` 中绑定 `GpuPreference=1;`（省电核显渲染）；
5. 在桌面创建或更新 `机械革命显卡切换.lnk` 快捷方式（可加 `-NoShortcut` 跳过）。

---

## 项目结构

```text
mechrevo-mux/
├── src/
│   ├── MechrevoGpuSwitch.ps1     # 主界面 (WPF XAML)、cfgmgr32 探测、MQTT 客户端与热拔出清场逻辑
│   └── MechrevoGpuLauncher.cs    # 轻量 C# WinEXE 宿主（AUMID、图标、UAC 提权、STA Runspace）
├── scripts/
│   ├── build.ps1                 # 零依赖编译脚本（语法检查 + csc.exe 编译到 dist/）
│   └── install.ps1               # 一键编译部署到 %LOCALAPPDATA% 并配置核显偏好与桌面快捷方式
├── docs/
│   ├── ARCHITECTURE.md           # 底层原理、MQTT 协议、D3cold 根因分析与后续开发指南
│   └── screenshots/
│       └── ui-preview.png        # 界面预览图
├── .gitignore
├── LICENSE
└── README.md
```

---

## 开发与调试

- **免提权启动与离线截图验收**（不触发任何显卡切换，便于快速验证 UI 改动）：
  ```powershell
  .\scripts\build.ps1
  .\dist\MechrevoGpuSwitch.exe --no-elevate --capture .\preview.png
  ```
- **修改后同步到本机运行环境**：
  ```powershell
  .\scripts\install.ps1
  ```
- **PowerShell 5.1 编码注意**：含中文的 `.ps1` 文件必须保存为 **UTF-8 with BOM**（`EF BB BF`），否则 Windows PowerShell 5.1 会按系统 ANSI 编码读取导致乱码；同时避免在双引号字符串内直接使用中文弯引号（`“` / `”`），建议改用 `【】` 或 `「」`。

---

## 常见问题（FAQ）

### 1. 为什么从「独显直连」切回时黑屏重启特别慢（40–65 秒）？
从独显直连（`OemDisplayMode = 0x02`）切回混合输出（`0x04`）时，主板 BIOS 必须重新启用核显、切换硬件显示 MUX 并重划核显共享显存，会触发一次或多次 **EC/BIOS 冷复位与 DDR5 内存重训练（MRC Memory Training）**。这部分时间发生在操作系统关机之后的固件层，属于硬切 MUX 的正常硬件行为。

### 2. 为什么在「独显直连」下点「仅核显」，重启后会先停在「混合输出」？
本工具的「仅核显」当前采用 **混合输出（`0x04`）+ ACPI 热拔出（`IGPU_ONLY_CONNECT_RB_ON`）** 架构，以保留平时在「仅核显 ↔ 混合输出」之间**免重启秒切**的体验。在独显直连模式下核显处于硬件关闭状态，因此会先重启切回混合输出，开机后再热切仅核显即可。（详见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) 中关于双方案机制的说明。）

---

## 许可协议

本项目采用 [MIT License](LICENSE) 开源。NVIDIA 标志及机械革命控制中心图标归各自版权所有者所有，本项目仅用于个人硬件控制学习与工具辅助。
