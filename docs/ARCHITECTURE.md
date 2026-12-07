# 架构与底层技术文档（Architecture）

本文档记录 `mechrevo-mux` 的核心架构、与机械革命控制中心（`GCUService` / `GCUBridge`）的通信协议、独显 `D3cold` 热拔出根因结论，以及后续功能开发的约束与路线参考。

---

## 1. 整体架构

```text
Desktop Shortcut (.lnk)
        │
        ▼
MechrevoGpuSwitch.exe  (src/MechrevoGpuLauncher.cs, .NET 4.x WinEXE, x64)
  ├─ SetCurrentProcessExplicitAppUserModelID("Mechrevo.GpuSwitch.Editorial")
  ├─ 嵌入 Win32 图标（无控制台黑窗、独立任务栏图标）
  ├─ 检查管理员权限（默认 RunAs 提权；支持 --no-elevate / --capture 调试参数）
  └─ 创建 STA PowerShell Runspace 托管执行同目录 MechrevoGpuSwitch.ps1
        │
        ▼
MechrevoGpuSwitch.ps1  (src/MechrevoGpuSwitch.ps1, PowerShell 5.1 + WPF + Inline C#)
  ├─ DwmHelper        : DWM 暗色标题栏颜色 (#141210)、边框色 (#2E2A27) 与窗口图标绑定
  ├─ PnpFastHelper    : 直接 P/Invoke cfgmgr32.dll (<2ms 扫描 PCI\VEN_10DE 子树与父根端口 RP11)
  ├─ MqttClientHelper : 零依赖手写 MQTT 3.1.1 TCP 客户端（直连 127.0.0.1:13688）
  └─ WPF UI           : Dark Warm Stone 界面，通过 DirectX UserGpuPreferences 固定在 Intel 核显渲染
```

### 为什么不直接运行 `.ps1`？
1. 直接用 `powershell.exe` 启动会让任务栏显示默认蓝色 PowerShell 图标，且易闪出控制台窗口。
2. 封装一层约 110 行的 C# `WinEXE` 宿主后，可拥有独立可执行路径，从而在 `HKCU:\Software\Microsoft\DirectX\UserGpuPreferences` 中仅对本工具精准写入 `GpuPreference=1;`（强制核显硬件渲染），避免影响其他 PowerShell 进程，同时不唤醒 RTX 5060。

---

## 2. GCUService MQTT 协议参考

本机 `GCUBridge` / `GCUService` 在 `127.0.0.1:13688` 暴露内置 MQTT Broker（QoS 0，JSON 负载）。

### 2.1 主要 Topic

| 方向 | Topic | 说明 |
| :--- | :--- | :--- |
| 发送指令 | `Setting/Control` | 下发显卡模式切换、状态查询与重启指令 |
| 订阅状态 | `Setting/Status` | 接收当前显卡配置与开关状态 JSON |
| 遥测控制 | `System/Control` | 启停 `GCUService` 后台硬件监控定时器 |
| 遥测推送 | `System/GpuInfo` | 开启 `System_ON` 后由 `GCUService` 每 ~2.0s 推送一次 GPU 温度/频率/P-State |

### 2.2 常用 Payload

- **查询全部设置状态**：
  - Topic: `Setting/Control`
  - Payload: `{"Action":"GETSTATUS"}`
  - 关键返回字段：
    - `DiscreteGpuDirectConnectionSwitch_Status`:
      - `DGPU_DIRECT_CONNECT_TOGGLE_ON`（独显直连，`OemDisplayMode = 0x02`）
      - `DGPU_DIRECT_CONNECT_TOGGLE_OFF`（混合输出，`OemDisplayMode = 0x04`）
      - `DGPU_DIRECT_CONNECT_TOGGLE_IGPU`（BIOS 级纯核显）
    - `IGpuOnlyConnectionSwitch_Status`:
      - `IGPU_ONLY_CONNECT_RB_ON`（仅核显 / 核显省电开启）
      - `IGPU_ONLY_CONNECT_RB_OFF`（混合输出 / 核显省电关闭）
      - `IGPU_ONLY_CONNECT_RB_AUTO`（自动省电：插电混合 / 离电仅核显）
- **停止 2 秒独显 NVAPI 轮询（关键修复）**：
  - Topic: `System/Control`
  - Payload: `{"Action":"System_OFF"}`
- **热切仅核显 / 混合 / 自动**：
  - `{"Action":"IGPU_ONLY_CONNECT_RB_ON","SetToWMIEC":"OK"}`
  - `{"Action":"IGPU_ONLY_CONNECT_RB_OFF","SetToWMIEC":"OK"}`
  - `{"Action":"IGPU_ONLY_CONNECT_RB_AUTO"}`
  - 状态回滚：`{"Action":"IGPUONLYCONNECTIONSWITCH_STATUS","Status":0}`（`0=OFF`, `2=AUTO`）
- **BIOS 底层切换与重启**：
  - 切独显直连：`DGPU_DIRECT_CONNECT_TOGGLE_ON` -> `IGPU_ONLY_CONNECT_RB_OFF (OK)` -> `DGPU_DIRECT_CONNECT_TOGGLE_ON`
  - 切混合输出：`DGPU_DIRECT_CONNECT_TOGGLE_OFF`
  - 切 BIOS 纯核显：`DGPU_DIRECT_CONNECT_TOGGLE_IGPU`（需重启；切出也需重启）
  - 触发重启：`{"Action":"DGPU_DIRECT_CONNECT_RESTART"}`

---

## 3. PCIe `D3cold` 热拔出根因与设备树

在已验证平台（`YAOSHI Series-XxPTL5xx`）上，独显 PCIe 拓扑如下：

```text
PCI\VEN_8086&DEV_E365... (PCIe Root Port RP11)
  ├── PCI\VEN_10DE&DEV_2D19... (NVIDIA GeForce RTX 5060 Laptop GPU, fn0)
  └── PCI\VEN_10DE&DEV_22EB... (NVIDIA High Definition Audio Controller, fn1, HDAudBus)
        └── HDAUDIO\FUNC_01&VEN_10DE&DEV_00AD... (NVIDIA HDA Function)
```

### 热拔出成功的必要条件
BIOS ACPI 路径（`EC0_.DGPS` / `RP11.PXP_._STA`）要求 **`GPU (fn0)`、`HDA (fn1)`、`HDA FUNC` 与父根端口 `RP11` 全部进入 `D3` / `D3cold`（`DEVPKEY_Device_PowerData` 状态值 `4`）**，否则热拔出断电会被阻止并最终超时。

### 根因复盘（踩坑记录）
1. **真凶：`GCUService` 2 秒 NVAPI 轮询**
   - 当官方控制中心打开过首页并发送过 `System_ON`，关闭前端后常常未发送 `System_OFF`。
   - `GCUService` 持续每 `2.006s` 发布 `System/GpuInfo`，导致 `GPU` 周期性在 `D3 (4) <-> D0 (1)` 间抖动，反复重置 `HDAudBus` 的 4 秒空闲休眠计时器，使 `HDA` 和 `RP11` 永远停在 `D0 (1)`。
   - 向 `System/Control` 发布 `{"Action":"System_OFF"}` 后，轮询立刻停止：`+2s` 时 `GPU/HDA/FUNC` 全部进入 `D3 (4)`，`+7s` 时 `RP11` 稳定进入 `D3cold (4)`。
2. **无效或有害方案（已废弃，切勿恢复）**
   - ❌ `pnputil /disable-device` 禁用 `DEV_22EB`：禁用后 `pci.sys` 失去子设备电源状态管理，反而导致 `RP11` 无法转入 `D3cold`。工具中保留 `Enable-NvidiaAudioIfDisabled` 用于自动修复误禁用状态。
   - ❌ 修改注册表 `DEV_22EB\Device Parameters\WDF\IdleInWorkingState = 1` 并重启音频节点：重启 `HDAUDIO\FUNC_01` 会立刻将该键值重置回 `0`，且发送 `System_OFF` 后在默认 `IdleInWorkingState = 0` 下即可正常休眠。
   - ❌ 在轮询状态时调用 `nvidia-smi`、`Win32_VideoController` 或 `Win32_PerfFormattedData_GPU*`：这些接口会直接唤醒处于 `D3` 的独显。

---

## 4. 非侵入式进程分级与交互策略

在 `Ensure-DGpuReadyForEco` 中，为保证“无感直切、不误杀未保存工作”：

1. **外接显示器检查**：若 `WmiMonitorConnectionParams` 检测到外接显示器，弹窗提醒确认（直连独显口的外接屏会导致 BIOS 禁止断电）。
2. **优先静默清场**：先发送 `System_OFF` 并停止 `NVDisplay.ContainerLocalSystem` / `NvContainerLocalSystem`，等待最多 3 秒观察 GPU 是否自然落回 `D3`（自然休眠则完全跳过 `nvidia-smi` 与设备重启，零闪屏）。
3. **仅在 GPU 仍为 `D0` 时分级扫描进程（`Get-DGpuUsingProcesses`）**：
   - **系统关键进程**（`dwm`、`explorer`、`csrss`、`GCUService` 等）：绝不强杀。
   - **后台监控/覆盖层进程**（`NVIDIA Overlay`、`nvcontainer`、`HWiNFO64`、`MSIAfterburner`、`RTSS`、`GPU-Z`、`AIDA64`、`GamePP`、`wallpaper64` 等）：由 `Clear-DGpuBackgroundProcesses` 静默结束，不弹窗。
   - **前台用户软件**（游戏、渲染/剪辑软件、浏览器、计算任务等）：在调用 `pnputil /restart-device` 之前弹出唯一一次确认框，防止丢失未保存进度。
4. **结果反馈**：热切换成功与超时不弹出阻塞窗口，通过日志框、状态标签与 `Play-SwitchSound`（`Asterisk` / `Exclamation`）反馈。

---

## 5. 两种「仅核显」模式与后续演进方向

本机注册表 `HKLM\SOFTWARE\OEM\GamingCenter2` 确认同时具备两套机制：
- `ItemSupport\iGPUModeOnlySupport = 1`（支持 BIOS 级纯核显 `DGPU_DIRECT_CONNECT_TOGGLE_IGPU`）
- `MySetting\GpuConfig\GpuHotSwapSwitchSupport = 1`、`lgpuHotSwapSwitchStatus = 1`（支持混合模式下 ACPI 热插拔）

后续若要实现「从独显直连直接点仅核显一步到位」，有两条清晰路线：
1. **热插拔续接方案（推荐保留免重启优势）**：独显直连点「仅核显」时，写入一次性重启续接标记并切到 `0x04` 混合输出重启；开机后自动等 `GCUService` 就绪并完成热拔出。优点是后续切回混合输出仍可免重启。
2. **BIOS 级纯核显直切方案**：直接发送 `DGPU_DIRECT_CONNECT_TOGGLE_IGPU` + 重启，开机即 BIOS 层彻底屏蔽独显（不依赖开机脚本），代价是后续切回混合输出时需再次重启。
