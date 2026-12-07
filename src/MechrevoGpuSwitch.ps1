#requires -Version 5.1
param(
    [switch]$NoElevate,
    [string]$CaptureTo = ""
)

# --- Auto-elevate to Administrator (required for pnputil / stopping NV services) ---
$currentPrincipal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -and -not $NoElevate) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`""
    $psi.Verb = "RunAs"
    try {
        [System.Diagnostics.Process]::Start($psi) | Out-Null
    } catch {
        Add-Type -AssemblyName PresentationFramework
        [System.Windows.MessageBox]::Show(
            "需要管理员权限才能释放独显占用及停启 NVIDIA 服务。",
            "机械革命显卡切换",
            [System.Windows.MessageBoxButton]::OK,
            [System.Windows.MessageBoxImage]::Warning
        ) | Out-Null
    }
    exit
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms
# Ensure this GUI runs on the power-saving Intel iGPU (full hardware acceleration, smooth UI, never wakes RTX 5060)
try {
    $gpuPrefKey = "HKCU:\Software\Microsoft\DirectX\UserGpuPreferences"
    if (-not (Test-Path $gpuPrefKey)) { New-Item -Path $gpuPrefKey -Force | Out-Null }
    $exeSelf = Join-Path $PSScriptRoot "MechrevoGpuSwitch.exe"
    if (Test-Path $exeSelf) {
        $curPref = (Get-ItemProperty -Path $gpuPrefKey -Name $exeSelf -ErrorAction SilentlyContinue).$exeSelf
        if ($curPref -ne "GpuPreference=1;") {
            Set-ItemProperty -Path $gpuPrefKey -Name $exeSelf -Value "GpuPreference=1;" -Type String -ErrorAction SilentlyContinue
        }
    }
} catch {}

# --- Seamless Warm-Gray Native Title Bar (DWM) + Zero-Dependency MQTT 3.1.1 Client ---
$csharpCode = @"
using System;
using System.Collections.Generic;
using System.IO;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32;

namespace MechrevoGpuTool
{
    public static class DwmHelper
    {
        [DllImport("dwmapi.dll", PreserveSig = true)]
        private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

        [DllImport("shell32.dll", SetLastError = true)]
        public static extern int SetCurrentProcessExplicitAppUserModelID([MarshalAs(UnmanagedType.LPWStr)] string AppID);

        [DllImport("user32.dll", CharSet = CharSet.Auto)]
        private static extern IntPtr SendMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);

        [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
        private static extern IntPtr LoadImage(IntPtr hinst, string lpszName, uint uType, int cxDesired, int cyDesired, uint fuLoad);

        public static void ApplyWarmDarkTitleBar(IntPtr hwnd, string icoPath)
        {
            if (hwnd == IntPtr.Zero) return;
            try
            {
                int dark = 1;
                DwmSetWindowAttribute(hwnd, 20, ref dark, sizeof(int));         // DWMWA_USE_IMMERSIVE_DARK_MODE
                int borderColor = 0x00272A2E;                                    // BGR for #2E2A27
                DwmSetWindowAttribute(hwnd, 34, ref borderColor, sizeof(int));  // DWMWA_BORDER_COLOR
                int captionColor = 0x00101214;                                   // BGR for #141210
                DwmSetWindowAttribute(hwnd, 35, ref captionColor, sizeof(int)); // DWMWA_CAPTION_COLOR
                int textColor = 0x00E4E5E7;                                      // BGR for #E7E5E4
                DwmSetWindowAttribute(hwnd, 36, ref textColor, sizeof(int));    // DWMWA_TEXT_COLOR

                if (!string.IsNullOrEmpty(icoPath) && File.Exists(icoPath))
                {
                    // IMAGE_ICON = 1, LR_LOADFROMFILE = 0x0010, WM_SETICON = 0x0080
                    IntPtr hSmall = LoadImage(IntPtr.Zero, icoPath, 1, 16, 16, 0x0010);
                    IntPtr hBig   = LoadImage(IntPtr.Zero, icoPath, 1, 48, 48, 0x0010);
                    if (hSmall != IntPtr.Zero) SendMessage(hwnd, 0x0080, (IntPtr)0, hSmall);
                    if (hBig != IntPtr.Zero)   SendMessage(hwnd, 0x0080, (IntPtr)1, hBig);
                }
            }
            catch { }
        }
    }

    public static class MqttClientHelper
    {
        private static void WriteStr(MemoryStream ms, string s)
        {
            byte[] b = Encoding.UTF8.GetBytes(s ?? "");
            ms.WriteByte((byte)((b.Length >> 8) & 0xFF));
            ms.WriteByte((byte)(b.Length & 0xFF));
            ms.Write(b, 0, b.Length);
        }

        private static byte[] BuildPacket(byte header, byte[] body)
        {
            using (var ms = new MemoryStream())
            {
                ms.WriteByte(header);
                int len = body.Length;
                do
                {
                    byte d = (byte)(len % 128);
                    len /= 128;
                    if (len > 0) d |= 0x80;
                    ms.WriteByte(d);
                } while (len > 0);
                ms.Write(body, 0, body.Length);
                return ms.ToArray();
            }
        }

        private static bool ReadExact(NetworkStream ns, byte[] buf, int count)
        {
            int off = 0;
            while (off < count)
            {
                int r = ns.Read(buf, off, count - off);
                if (r <= 0) return false;
                off += r;
            }
            return true;
        }

        private static bool ReadPacket(NetworkStream ns, out byte header, out byte[] payload)
        {
            header = 0;
            payload = null;
            int h = ns.ReadByte();
            if (h < 0) return false;
            header = (byte)h;

            int mult = 1;
            int rem = 0;
            byte digit;
            do
            {
                int b = ns.ReadByte();
                if (b < 0) return false;
                digit = (byte)b;
                rem += (digit & 127) * mult;
                mult *= 128;
            } while ((digit & 128) != 0);

            payload = new byte[rem];
            if (rem > 0 && !ReadExact(ns, payload, rem)) return false;
            return true;
        }

        public static string QueryOrPublish(string actionJson, string waitContains, int timeoutMs, bool waitForStatus)
        {
            return QueryOrPublishTopic("Setting/Control", actionJson, waitContains, timeoutMs, waitForStatus);
        }

        public static string QueryOrPublishTopic(string pubTopic, string actionJson, string waitContains, int timeoutMs, bool waitForStatus)
        {
            string[] clientIds = new[] { "UWPClient_9", "UWPClient_8", "UWPClient_7" };
            Exception lastEx = null;

            foreach (var cid in clientIds)
            {
                string idx = cid.Substring(cid.LastIndexOf('_') + 1);
                string user = "UWPClient_User_" + idx;
                string pass = "UWPClient_Pwd888881772688_" + idx;

                try
                {
                    using (var tcp = new TcpClient())
                    {
                        var ar = tcp.BeginConnect("127.0.0.1", 13688, null, null);
                        if (!ar.AsyncWaitHandle.WaitOne(1500))
                            throw new TimeoutException("连接 GCUBridge (13688) 超时");
                        tcp.EndConnect(ar);
                        tcp.ReceiveTimeout = Math.Min(timeoutMs, 1500);
                        tcp.SendTimeout = 2000;

                        using (var ns = tcp.GetStream())
                        {
                            byte[] connBody;
                            using (var ms = new MemoryStream())
                            {
                                WriteStr(ms, "MQTT");
                                ms.WriteByte(4);
                                ms.WriteByte(0xC2);
                                ms.WriteByte(0);
                                ms.WriteByte(30);
                                WriteStr(ms, cid);
                                WriteStr(ms, user);
                                WriteStr(ms, pass);
                                connBody = ms.ToArray();
                            }
                            byte[] pkt = BuildPacket(0x10, connBody);
                            ns.Write(pkt, 0, pkt.Length);

                            byte hdr; byte[] pl;
                            if (!ReadPacket(ns, out hdr, out pl) || (hdr & 0xF0) != 0x20 || pl.Length < 2)
                                throw new IOException("MQTT CONNACK 无效");
                            if (pl[1] != 0)
                            {
                                lastEx = new Exception("CONNACK rc=" + pl[1] + " (" + cid + ")");
                                continue;
                            }

                            if (waitForStatus)
                            {
                                byte[] subBody;
                                using (var ms = new MemoryStream())
                                {
                                    ms.WriteByte(0); ms.WriteByte(1);
                                    WriteStr(ms, "Setting/Status");
                                    ms.WriteByte(0);
                                    subBody = ms.ToArray();
                                }
                                byte[] spkt = BuildPacket(0x82, subBody);
                                ns.Write(spkt, 0, spkt.Length);
                                ReadPacket(ns, out hdr, out pl);
                            }

                            if (!string.IsNullOrEmpty(actionJson))
                            {
                                byte[] pubBody;
                                using (var ms = new MemoryStream())
                                {
                                    WriteStr(ms, string.IsNullOrEmpty(pubTopic) ? "Setting/Control" : pubTopic);
                                    byte[] msg = Encoding.UTF8.GetBytes(actionJson);
                                    ms.Write(msg, 0, msg.Length);
                                    pubBody = ms.ToArray();
                                }
                                byte[] ppkt = BuildPacket(0x30, pubBody);
                                ns.Write(ppkt, 0, ppkt.Length);
                            }

                            if (!waitForStatus)
                            {
                                try { byte[] dp = new byte[] { 0xE0, 0x00 }; ns.Write(dp, 0, 2); } catch { }
                                return "OK";
                            }

                            var sw = System.Diagnostics.Stopwatch.StartNew();
                            string lastMsg = null;
                            while (sw.ElapsedMilliseconds < timeoutMs)
                            {
                                try
                                {
                                    if (!ReadPacket(ns, out hdr, out pl)) break;
                                    if ((hdr & 0xF0) == 0x30 && pl.Length >= 2)
                                    {
                                        int tlen = (pl[0] << 8) | pl[1];
                                        int qos = (hdr >> 1) & 0x03;
                                        int off = 2 + tlen + (qos > 0 ? 2 : 0);
                                        if (off <= pl.Length)
                                        {
                                            string msg = Encoding.UTF8.GetString(pl, off, pl.Length - off);
                                            lastMsg = msg;
                                            if (string.IsNullOrEmpty(waitContains) || msg.Contains(waitContains))
                                            {
                                                try { byte[] dp = new byte[] { 0xE0, 0x00 }; ns.Write(dp, 0, 2); } catch { }
                                                return msg;
                                            }
                                        }
                                    }
                                }
                                catch (IOException)
                                {
                                    if (lastMsg != null && string.IsNullOrEmpty(waitContains)) break;
                                }
                            }
                            try { byte[] dp = new byte[] { 0xE0, 0x00 }; ns.Write(dp, 0, 2); } catch { }
                            return lastMsg;
                        }
                    }
                }
                catch (Exception ex)
                {
                    lastEx = ex;
                }
            }
            if (lastEx != null) throw lastEx;
            return null;
        }
    }

    public class NvidiaSubtreeInfo
    {
        public bool Found;
        public bool Online;
        public string InstanceId;
        public string FriendlyName;
        public int GpuPowerState = -1;
        public uint GpuProblem;

        public string RootPortId;
        public int RootPortPowerState = -1;

        public string HdaInstanceId;
        public string HdaName;
        public bool HdaOnline;
        public bool HdaDisabled;
        public int HdaPowerState = -1;
        public int HdaIdleInWorkingState = -1;

        public string HdaFuncInstanceId;
        public int HdaFuncPowerState = -1;
        public bool HdaFuncDisabled;
    }

    public static class PnpFastHelper
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct DEVPROPKEY { public Guid fmtid; public uint pid; }

        [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
        private static extern uint CM_Get_Device_ID_List_SizeW(out uint pulLen, string pszFilter, uint ulFlags);

        [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
        private static extern uint CM_Get_Device_ID_ListW(string pszFilter, char[] Buffer, uint BufferLen, uint ulFlags);

        [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
        private static extern uint CM_Locate_DevNodeW(out uint pdnDevInst, string pDeviceID, uint ulFlags);

        [DllImport("cfgmgr32.dll")]
        private static extern uint CM_Get_Parent(out uint pdnDevInst, uint dnDevInst, uint ulFlags);

        [DllImport("cfgmgr32.dll")]
        private static extern uint CM_Get_Child(out uint pdnDevInst, uint dnDevInst, uint ulFlags);

        [DllImport("cfgmgr32.dll")]
        private static extern uint CM_Get_Sibling(out uint pdnDevInst, uint dnDevInst, uint ulFlags);

        [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
        private static extern uint CM_Get_Device_IDW(uint dnDevInst, StringBuilder Buffer, uint BufferLen, uint ulFlags);

        [DllImport("cfgmgr32.dll")]
        private static extern uint CM_Get_DevNode_Status(out uint pulStatus, out uint pulProblemNumber, uint dnDevInst, uint ulFlags);

        [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
        private static extern uint CM_Get_DevNode_PropertyW(uint dnDevInst, ref DEVPROPKEY PropertyKey, out uint PropertyType, byte[] PropertyBuffer, ref uint PropertyBufferSize, uint ulFlags);

        private const uint CM_GETIDLIST_FILTER_ENUMERATOR = 0x00000001;
        private const uint CM_GETIDLIST_FILTER_PRESENT    = 0x00000100;
        private const uint DN_HAS_PROBLEM                 = 0x00000400;
        private const uint CM_PROB_DISABLED               = 22;

        private static readonly DEVPROPKEY K_DeviceDesc   = new DEVPROPKEY { fmtid = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"), pid = 2 };
        private static readonly DEVPROPKEY K_ClassGuid    = new DEVPROPKEY { fmtid = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"), pid = 10 };
        private static readonly DEVPROPKEY K_FriendlyName = new DEVPROPKEY { fmtid = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"), pid = 14 };
        private static readonly DEVPROPKEY K_PowerData    = new DEVPROPKEY { fmtid = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"), pid = 32 };
        private static readonly Guid DisplayClassGuid     = new Guid("4d36e968-e325-11ce-bfc1-08002be10318");

        private static int GetPowerState(uint dn)
        {
            uint t, sz = 128;
            byte[] b = new byte[128];
            var k = K_PowerData;
            if (CM_Get_DevNode_PropertyW(dn, ref k, out t, b, ref sz, 0) == 0 && sz >= 8)
                return BitConverter.ToInt32(b, 4);
            return -1;
        }

        private static string GetName(uint dn)
        {
            uint t, sz = 512;
            byte[] b = new byte[512];
            var k = K_FriendlyName;
            if (CM_Get_DevNode_PropertyW(dn, ref k, out t, b, ref sz, 0) == 0 && sz > 2)
                return Encoding.Unicode.GetString(b, 0, (int)sz - 2).TrimEnd('\0');
            sz = 512;
            k = K_DeviceDesc;
            if (CM_Get_DevNode_PropertyW(dn, ref k, out t, b, ref sz, 0) == 0 && sz > 2)
                return Encoding.Unicode.GetString(b, 0, (int)sz - 2).TrimEnd('\0');
            return "";
        }

        private static Guid GetClassGuid(uint dn)
        {
            uint t, sz = 32;
            byte[] b = new byte[32];
            var k = K_ClassGuid;
            if (CM_Get_DevNode_PropertyW(dn, ref k, out t, b, ref sz, 0) == 0 && sz >= 16)
            {
                byte[] g = new byte[16];
                Array.Copy(b, g, 16);
                return new Guid(g);
            }
            return Guid.Empty;
        }

        private static string GetDeviceId(uint dn)
        {
            var sb = new StringBuilder(260);
            if (CM_Get_Device_IDW(dn, sb, 260, 0) == 0) return sb.ToString();
            return null;
        }

        private static int ReadWdfIdleInWorkingState(string instanceId)
        {
            if (string.IsNullOrEmpty(instanceId)) return -1;
            try
            {
                string keyPath = @"HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Enum\" + instanceId + @"\Device Parameters\WDF";
                object v = Registry.GetValue(keyPath, "IdleInWorkingState", null);
                if (v != null) return Convert.ToInt32(v);
            }
            catch { }
            return -1;
        }

        public static NvidiaSubtreeInfo QueryNvidiaSubtree()
        {
            var info = new NvidiaSubtreeInfo();
            uint len = 0;
            uint flags = CM_GETIDLIST_FILTER_ENUMERATOR | CM_GETIDLIST_FILTER_PRESENT;
            if (CM_Get_Device_ID_List_SizeW(out len, "PCI", flags) != 0 || len < 2) return info;

            char[] buf = new char[len];
            if (CM_Get_Device_ID_ListW("PCI", buf, len, flags) != 0) return info;

            var pciIds = new List<string>();
            int start = 0;
            for (int i = 0; i < buf.Length; i++)
            {
                if (buf[i] == '\0')
                {
                    if (i > start)
                    {
                        string id = new string(buf, start, i - start);
                        if (id.StartsWith(@"PCI\VEN_10DE&", StringComparison.OrdinalIgnoreCase))
                            pciIds.Add(id);
                    }
                    start = i + 1;
                    if (start < buf.Length && buf[start] == '\0') break;
                }
            }

            uint gpuDn = 0;
            uint hdaDn = 0;
            foreach (var id in pciIds)
            {
                uint dn;
                if (CM_Locate_DevNodeW(out dn, id, 0) != 0) continue;
                Guid cls = GetClassGuid(dn);
                if (cls == DisplayClassGuid && gpuDn == 0)
                {
                    gpuDn = dn;
                    info.Found = true;
                    info.InstanceId = id;
                    info.FriendlyName = GetName(dn);
                    uint st, pr;
                    if (CM_Get_DevNode_Status(out st, out pr, dn, 0) == 0)
                    {
                        info.GpuProblem = pr;
                        info.Online = ((st & DN_HAS_PROBLEM) == 0 && pr == 0);
                    }
                    if (info.Online) info.GpuPowerState = GetPowerState(dn);
                }
                else if (hdaDn == 0)
                {
                    hdaDn = dn;
                    info.HdaInstanceId = id;
                    info.HdaName = GetName(dn);
                    uint st, pr;
                    if (CM_Get_DevNode_Status(out st, out pr, dn, 0) == 0)
                    {
                        info.HdaOnline = ((st & DN_HAS_PROBLEM) == 0 && pr == 0);
                        info.HdaDisabled = (pr == CM_PROB_DISABLED);
                    }
                    info.HdaPowerState = info.HdaOnline ? GetPowerState(dn) : 4;
                    info.HdaIdleInWorkingState = ReadWdfIdleInWorkingState(id);
                }
            }

            if (gpuDn != 0)
            {
                uint rpDn;
                if (CM_Get_Parent(out rpDn, gpuDn, 0) == 0)
                {
                    info.RootPortId = GetDeviceId(rpDn);
                    info.RootPortPowerState = GetPowerState(rpDn);
                }
            }

            if (hdaDn != 0)
            {
                uint childDn;
                if (CM_Get_Child(out childDn, hdaDn, 0) == 0)
                {
                    info.HdaFuncInstanceId = GetDeviceId(childDn);
                    uint st, pr;
                    if (CM_Get_DevNode_Status(out st, out pr, childDn, 0) == 0)
                    {
                        info.HdaFuncDisabled = (pr == CM_PROB_DISABLED);
                        info.HdaFuncPowerState = ((st & DN_HAS_PROBLEM) == 0 && pr == 0) ? GetPowerState(childDn) : 4;
                    }
                }
            }

            return info;
        }
    }
}
"@

Add-Type -TypeDefinition $csharpCode -Language CSharp
try { [MechrevoGpuTool.DwmHelper]::SetCurrentProcessExplicitAppUserModelID("Mechrevo.GpuSwitch.Editorial") | Out-Null } catch {}

# --- Hardware / Service Helpers ---
function Ensure-GCUServicesRunning {
    $svc = Get-Service -Name 'GCUBridge' -ErrorAction SilentlyContinue
    if (-not $svc) { return "未检测到 GCUBridge 服务，请确认已安装机械革命控制中心。" }
    if ($svc.Status -ne 'Running') {
        try { Start-Service -Name 'GCUBridge' -ErrorAction Stop; Start-Sleep -Seconds 2 }
        catch { return "GCUBridge 服务未运行且启动失败: $($_.Exception.Message)" }
    }
    $gcu = Get-Process -Name 'GCUService' -ErrorAction SilentlyContinue
    if (-not $gcu) {
        Start-Sleep -Seconds 2
        $gcu = Get-Process -Name 'GCUService' -ErrorAction SilentlyContinue
        if (-not $gcu) { return "GCUService 后台进程未启动，请先打开一次官方控制中心或重启 GCUBridge 服务。" }
    }
    return $null
}

function Get-ControlCenterStatus {
    $err = Ensure-GCUServicesRunning
    if ($err) { return @{ Error = $err } }
    try {
        $json = [MechrevoGpuTool.MqttClientHelper]::QueryOrPublish('{"Action":"GETSTATUS"}', 'DiscreteGpuDirectConnectionSwitch_Status', 3500, $true)
        if (-not $json) { return @{ Error = "未收到 GCUService 状态响应。" } }
        return @{ Error = $null; Data = ($json | ConvertFrom-Json) }
    } catch {
        return @{ Error = "读取控制中心状态失败: $($_.Exception.Message)" }
    }
}

function Send-ControlAction {
    param([string]$Action, [string]$SetToWMIEC = $null)
    if ($SetToWMIEC) {
        $payload = (@{ Action = $Action; SetToWMIEC = $SetToWMIEC } | ConvertTo-Json -Compress)
    } else {
        $payload = (@{ Action = $Action } | ConvertTo-Json -Compress)
    }
    [MechrevoGpuTool.MqttClientHelper]::QueryOrPublish($payload, $null, 2000, $false) | Out-Null
}

function Send-ControlActionRaw {
    param([string]$PayloadJson)
    [MechrevoGpuTool.MqttClientHelper]::QueryOrPublish($PayloadJson, $null, 2000, $false) | Out-Null
}

function Stop-GCUGpuTelemetry {
    # Critical root-cause fix: GCUService runs a 2-second NVAPI monitor timer (System/GpuInfo) whenever
    # the official Control Center HomePage sent System_ON and never sent System_OFF. That 2s timer wakes
    # RTX 5060 every 2.0s, resetting the 4s HDAudio/RP11 D3cold idle window forever.
    # Publishing {"Action":"System_OFF"} to System/Control immediately stops the 2s timer so GPU/HDA/RP11 enter D3cold in ~7s.
    try {
        [MechrevoGpuTool.MqttClientHelper]::QueryOrPublishTopic("System/Control", '{"Action":"System_OFF"}', $null, 2000, $false) | Out-Null
        return $true
    } catch {
        return $false
    }
}

function Test-BiosCanSwitchToIgpu {
    # Read-only official query: triggers GCUService -> WMIEC::WMIGetECDGPUStatusForIGPUonly -> ACPI EC0_.DGPS() -> RP11.PXP_._STA()
    # Returns $true if BIOS confirms RP11 is in D3cold (IGpuCannotBeSwitchNowVisibility == false), $false if blocked, $null on error
    try {
        $json = [MechrevoGpuTool.MqttClientHelper]::QueryOrPublish('{"Action":"IGPU_CANNOT_BE_SWITCH_NOW_VISIBILITY"}', 'IGpuCannotBeSwitchNowVisibility', 2500, $true)
        if (-not $json) { return $null }
        $obj = $json | ConvertFrom-Json
        return (-not [bool]$obj.IGpuCannotBeSwitchNowVisibility)
    } catch {
        return $null
    }
}

function Invoke-PnpUtil {
    param([string]$Arguments, [int]$TimeoutMs = 12000)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "pnputil.exe"
    $psi.Arguments = $Arguments
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.WaitForExit($TimeoutMs) | Out-Null
    return $p.ExitCode
}

function Get-NvidiaGpuInfo {
    $raw = [MechrevoGpuTool.PnpFastHelper]::QueryNvidiaSubtree()
    if (-not $raw.Found) {
        return @{
            Found = $false; Online = $false; ReadyForHotSwap = $true
            PowerState = -1; GpuPowerState = -1; RootPortPowerState = -1; HdaPowerState = -1
            HdaOnline = $false; HdaDisabled = $false; HdaInstanceId = $null; HdaName = $null
            HdaIdleInWorkingState = -1; HdaFuncInstanceId = $null; HdaFuncPowerState = -1; HdaFuncDisabled = $false
            RootPortId = $null; PowerText = "已断电离线（仅核显生效）"; FriendlyName = "NVIDIA GPU"; InstanceId = $null
        }
    }

    $online = [bool]$raw.Online
    $gpuPs = [int]$raw.GpuPowerState
    $rpPs = [int]$raw.RootPortPowerState
    $hdaPs = [int]$raw.HdaPowerState
    $hdaOnline = [bool]$raw.HdaOnline
    $hdaDisabled = [bool]$raw.HdaDisabled
    $hdaIdle = [int]$raw.HdaIdleInWorkingState

    $ready = (-not $online)
    $ptext = "已断电离线（仅核显生效）"

    if ($online) {
        if ($rpPs -gt 0) {
            $ready = ($rpPs -eq 4 -and $gpuPs -eq 4)
        } else {
            $ready = ($gpuPs -eq 4 -and $hdaPs -eq 4)
        }

        if ($ready) {
            $ptext = "D3cold 深度休眠（RP11 已下电，可随时热切核显）"
        } elseif ($gpuPs -eq 4 -and $hdaDisabled) {
            $ptext = "独显已 D3，但 NV 音频已被禁用导致 RP11 无法进 D3cold（点仅核显将自动恢复）"
        } elseif ($gpuPs -eq 4 -and $hdaOnline -and $hdaPs -ne 4) {
            $ptext = "独显已 D3，等待 NV 音频控制器与 RP11 进 D3cold（若反复唤醒，点清场或仅核显可停止控制中心轮询）"
        } elseif ($gpuPs -eq 4 -and $rpPs -eq 1) {
            $ptext = "独显与音频已 D3，正在等待 PCIe 根端口 RP11 下电进 D3cold"
        } elseif ($gpuPs -eq 1) {
            $ptext = "D0 通电运行中（有程序或控制中心监控轮询唤醒）"
        } else {
            $ptext = "在线（GPU=D$($gpuPs-1), HDA=D$($hdaPs-1), RP11=D$($rpPs-1)）"
        }
    }

    return @{
        Found                 = $true
        Online                = $online
        ReadyForHotSwap       = $ready
        PowerState            = if ($ready) { 4 } else { 1 }
        GpuPowerState         = $gpuPs
        RootPortPowerState    = $rpPs
        RootPortId            = $raw.RootPortId
        HdaPowerState         = $hdaPs
        HdaOnline             = $hdaOnline
        HdaDisabled           = $hdaDisabled
        HdaInstanceId         = $raw.HdaInstanceId
        HdaName               = if ($raw.HdaName) { $raw.HdaName } else { "High Definition Audio 控制器" }
        HdaIdleInWorkingState = $hdaIdle
        HdaFuncInstanceId     = $raw.HdaFuncInstanceId
        HdaFuncPowerState     = [int]$raw.HdaFuncPowerState
        HdaFuncDisabled       = [bool]$raw.HdaFuncDisabled
        PowerText             = $ptext
        FriendlyName          = if ($raw.FriendlyName) { $raw.FriendlyName } else { "NVIDIA RTX 5060" }
        InstanceId            = $raw.InstanceId
    }
}

function Get-DGpuUsingProcesses {
    param([switch]$SkipWatchFallback)
    $results = New-Object System.Collections.Generic.List[object]
    $seenPids = @{}

    # Critical Windows / Control Center processes that must never be force-killed
    $systemSafeNames = @(
        'System','Idle','Registry','smss','csrss','wininit','winlogon','services','lsass','svchost',
        'dwm','fontdrvhost','sihost','explorer','audiodg','SearchHost','StartMenuExperienceHost',
        'ShellExperienceHost','TextInputHost','RuntimeBroker','ApplicationFrameHost','SystemSettings',
        'GCUService','GCUBridge','CCUWinUI','SystrayComponent','MechrevoGpuSwitch'
    )
    # Safe background monitors/overlays/wallpapers that hold no unsaved user documents
    $bgAutoCloseNames = @(
        'HWiNFO64','HWiNFO32','MSIAfterburner','RTSS','RTSSHooksLoader64','EncoderServer','EncoderServer64',
        'GPU-Z','AIDA64','aida64','GamePP','PresentMon','PresentMon_x64','Fraps',
        'wallpaper64','wallpaper32','NVIDIA Overlay','nvcontainer','NVIDIA Web Helper',
        'NVDisplay.Container','nvidia-smi'
    )

    $nvsmi = "$env:SystemRoot\System32\nvidia-smi.exe"
    if (Test-Path $nvsmi) {
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $nvsmi
            $psi.Arguments = "-q -x"
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $p = [System.Diagnostics.Process]::Start($psi)
            $xmlText = $p.StandardOutput.ReadToEnd()
            $p.WaitForExit(3500) | Out-Null
            if ($p.ExitCode -eq 0 -and $xmlText -match '<process_info>') {
                [xml]$xml = $xmlText
                foreach ($pi in $xml.nvidia_smi_log.gpu.processes.process_info) {
                    $procId = 0
                    if ([int]::TryParse($pi.pid, [ref]$procId) -and $procId -gt 4 -and -not $seenPids.ContainsKey($procId)) {
                        $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
                        $pname = if ($proc) { $proc.ProcessName } else { [System.IO.Path]::GetFileNameWithoutExtension($pi.process_name) }
                        if ($systemSafeNames -contains $pname) { continue }
                        $seenPids[$procId] = $true
                        $isBg = ($bgAutoCloseNames -contains $pname)
                        $results.Add([pscustomobject]@{
                            PID          = $procId
                            Name         = $pname
                            Type         = $pi.type
                            IsForeground = (-not $isBg)
                        })
                    }
                }
            }
        } catch {}
    }

    if (-not $SkipWatchFallback) {
        $watchNames = @('HWiNFO64','HWiNFO32','MSIAfterburner','RTSS','GPU-Z','AIDA64','aida64','GamePP','wallpaper64','wallpaper32','NVIDIA Overlay','nvcontainer')
        foreach ($wn in $watchNames) {
            foreach ($proc in (Get-Process -Name $wn -ErrorAction SilentlyContinue)) {
                if (-not $seenPids.ContainsKey($proc.Id)) {
                    $seenPids[$proc.Id] = $true
                    $results.Add([pscustomobject]@{
                        PID          = $proc.Id
                        Name         = $proc.ProcessName
                        Type         = '监控/驻留'
                        IsForeground = $false
                    })
                }
            }
        }
    }
    return $results
}

function Get-ExternalMonitorCount {
    try {
        $conns = Get-CimInstance -Namespace root\WMI -ClassName WmiMonitorConnectionParams -ErrorAction SilentlyContinue | Where-Object { $_.Active -eq $true }
        $ext = @($conns | Where-Object { $_.VideoOutputTechnology -notin @(11, 2147483648, -2147483648) })
        return $ext.Count
    } catch { return 0 }
}

function Enable-NvidiaAudioIfDisabled {
    param([scriptblock]$LogFn = $null)
    $hw = Get-NvidiaGpuInfo
    if ($hw.HdaInstanceId -and $hw.HdaDisabled) {
        if ($LogFn) { & $LogFn "恢复独显 HDMI 音频控制器: $($hw.HdaName)..." }
        Invoke-PnpUtil "/enable-device `"$($hw.HdaInstanceId)`"" | Out-Null
    }
    if ($hw.HdaFuncInstanceId -and $hw.HdaFuncDisabled) {
        if ($LogFn) { & $LogFn "恢复 NVIDIA High Definition Audio 功能设备..." }
        Invoke-PnpUtil "/enable-device `"$($hw.HdaFuncInstanceId)`"" | Out-Null
    }
}

function Stop-NVServicesAndTelemetry {
    param([scriptblock]$LogFn)
    & $LogFn "向控制中心发送 System_OFF，停止 GCUService 每 2 秒一次的独显 NVAPI 轮询..."
    Stop-GCUGpuTelemetry | Out-Null

    & $LogFn "正在停止 NVIDIA 容器服务 (NVDisplay / NvContainer)..."
    foreach ($svcName in @('NVDisplay.ContainerLocalSystem', 'NvContainerLocalSystem')) {
        $s = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if ($s -and $s.Status -eq 'Running') {
            try { Stop-Service -Name $svcName -Force -ErrorAction SilentlyContinue } catch {}
        }
    }

    # If NV audio was previously disabled, re-enable it so Windows pci.sys can transition RP11 to D3cold
    Enable-NvidiaAudioIfDisabled -LogFn $LogFn
}

function Release-DGpuHandles {
    param([scriptblock]$LogFn, [bool]$ForHotUnplug = $false, [switch]$SkipPreWait)
    Stop-NVServicesAndTelemetry -LogFn $LogFn

    if (-not $SkipPreWait) {
        # Give RTX 5060 3 seconds after System_OFF + service stop to drop to D3 naturally (avoids unnecessary screen flash)
        for ($w = 0; $w -lt 3; $w++) {
            $hwCheck = Get-NvidiaGpuInfo
            if (-not $hwCheck.Online -or $hwCheck.GpuPowerState -eq 4) { break }
            Wait-Ui 1000
        }
    }

    # Only restart RTX 5060 display node when the GPU core itself is STILL stuck in D0 after System_OFF
    $hw = Get-NvidiaGpuInfo
    if ($hw.Online -and $hw.InstanceId -and $hw.GpuPowerState -ne 4) {
        & $LogFn "独显仍处于 D0，重启独显设备以释放句柄: $($hw.FriendlyName)..."
        Invoke-PnpUtil "/restart-device `"$($hw.InstanceId)`"" | Out-Null
    } elseif ($hw.Online -and $hw.GpuPowerState -eq 4) {
        & $LogFn "RTX 5060 已进入 D3，等待 HDAudio 与 RP11 根端口完成 D3cold 下电（约 5-8 秒）..."
    }
}

function Start-NVServicesIfNeeded {
    foreach ($svcName in @('NVDisplay.ContainerLocalSystem', 'NvContainerLocalSystem')) {
        $s = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if ($s -and $s.Status -ne 'Running') {
            try { Start-Service -Name $svcName -ErrorAction SilentlyContinue } catch {}
        }
    }
}

# --- Warm Obsidian (#141210) + Charcoal Sheet (#1C1917) + Warm Stone Dark Editorial WPF UI ---
[xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="显卡模式切换"
        Width="690" SizeToContent="Height"
        ResizeMode="CanMinimize"
        WindowStartupLocation="CenterScreen"
        Background="#141210"
        FontFamily="Segoe UI Variable Text, Microsoft YaHei UI"
        TextOptions.TextFormattingMode="Ideal"
        TextOptions.TextRenderingMode="ClearType"
        UseLayoutRounding="True"
        SnapsToDevicePixels="True">
    <Window.Resources>
        <!-- Editorial Mode Row Button (Dark warm stone surface, flat hierarchy) -->
        <Style x:Key="ModeRowBtn" TargetType="Button">
            <Setter Property="Background" Value="#1F1C19"/>
            <Setter Property="BorderBrush" Value="Transparent"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Foreground" Value="#F5F5F4"/>
            <Setter Property="Padding" Value="16,13"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
            <Setter Property="VerticalContentAlignment" Value="Center"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="RowBg"
                                Background="{TemplateBinding Background}"
                                Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}"
                                              VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="RowBg" Property="Background" Value="#272320"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="RowBg" Property="Background" Value="#2F2A26"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="RowBg" Property="Opacity" Value="0.5"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Secondary Dark Stone Outline Button -->
        <Style x:Key="PaperBtn" TargetType="Button">
            <Setter Property="Background" Value="#24211E"/>
            <Setter Property="BorderBrush" Value="#3D3834"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Foreground" Value="#E7E5E4"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="FontWeight" Value="Medium"/>
            <Setter Property="Padding" Value="14,8"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Bd"
                                Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}"
                                CornerRadius="8"
                                Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#2E2A26"/>
                                <Setter TargetName="Bd" Property="BorderBrush" Value="#57534E"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#36312D"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="Bd" Property="Opacity" Value="0.45"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Primary Warm Ivory Button (Editorial dark-mode inversion of InkBtn) -->
        <Style x:Key="InkBtn" TargetType="Button">
            <Setter Property="Background" Value="#E7E5E4"/>
            <Setter Property="BorderBrush" Value="#E7E5E4"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Foreground" Value="#1C1917"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Padding" Value="14,8"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Bd"
                                Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}"
                                CornerRadius="8"
                                Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#F5F5F4"/>
                                <Setter TargetName="Bd" Property="BorderBrush" Value="#F5F5F4"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#D6D3D1"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="Bd" Property="Opacity" Value="0.45"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Minimal Warm Stone Dark Scrollbar -->
        <Style x:Key="DarkScrollPageBtn" TargetType="RepeatButton">
            <Setter Property="OverridesDefaultStyle" Value="True"/>
            <Setter Property="Focusable" Value="False"/>
            <Setter Property="IsTabStop" Value="False"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="RepeatButton">
                        <Border Background="Transparent"/>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="DarkScrollThumb" TargetType="Thumb">
            <Setter Property="OverridesDefaultStyle" Value="True"/>
            <Setter Property="IsTabStop" Value="False"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Thumb">
                        <Border x:Name="ThumbPill" Background="#3D3834" CornerRadius="3" Margin="1,2"/>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="ThumbPill" Property="Background" Value="#57534E"/>
                            </Trigger>
                            <Trigger Property="IsDragging" Value="True">
                                <Setter TargetName="ThumbPill" Property="Background" Value="#78716C"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style TargetType="ScrollBar">
            <Setter Property="OverridesDefaultStyle" Value="True"/>
            <Setter Property="SnapsToDevicePixels" Value="True"/>
            <Setter Property="Width" Value="7"/>
            <Setter Property="MinWidth" Value="7"/>
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ScrollBar">
                        <Grid Background="Transparent">
                            <Track x:Name="PART_Track" IsDirectionReversed="True">
                                <Track.DecreaseRepeatButton>
                                    <RepeatButton Style="{StaticResource DarkScrollPageBtn}" Command="ScrollBar.PageUpCommand"/>
                                </Track.DecreaseRepeatButton>
                                <Track.Thumb>
                                    <Thumb Style="{StaticResource DarkScrollThumb}"/>
                                </Track.Thumb>
                                <Track.IncreaseRepeatButton>
                                    <RepeatButton Style="{StaticResource DarkScrollPageBtn}" Command="ScrollBar.PageDownCommand"/>
                                </Track.IncreaseRepeatButton>
                            </Track>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>

    <!-- Warm-Obsidian Desk Canvas (#141210) holding Centered Charcoal Editorial Sheet (#1C1917) -->
    <Border Background="#141210" Padding="20,14,20,20">
        <Border Background="#1C1917"
                BorderBrush="#2E2A27"
                BorderThickness="1"
                CornerRadius="14"
                Padding="28,24,28,22">
            <Border.Effect>
                <DropShadowEffect Color="#000000" Direction="270" ShadowDepth="4" BlurRadius="22" Opacity="0.45"/>
            </Border.Effect>

            <StackPanel>
                <!-- Masthead with Official NVIDIA Vector Symbol -->
                <Grid Margin="0,0,0,16">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>

                        <StackPanel Grid.Column="0" VerticalAlignment="Center">
                            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                                <Viewbox Width="34" Height="22" Margin="0,1,11,0" VerticalAlignment="Center" Stretch="Uniform">
                                    <Canvas Width="46.881" Height="31">
                                        <Path Fill="#76B900" Data="M17.4901 9.24739V6.44821C17.7601 6.42798 18.0369 6.41449 18.3136 6.40775C25.9753 6.16493 31.0043 12.9909 31.0043 12.9909C31.0043 12.9909 25.5702 20.525 19.7515 20.525C18.9144 20.525 18.1651 20.3901 17.4834 20.1608V11.6688C20.467 12.0263 21.0678 13.3483 22.8634 16.3364L26.8528 12.9774C26.8528 12.9774 23.9434 9.1597 19.0292 9.1597C18.5026 9.1597 17.9964 9.19343 17.4901 9.24739ZM17.4901 0V4.1819C17.7669 4.16166 18.0436 4.14143 18.3136 4.13468C28.9792 3.7772 35.9253 12.8695 35.9253 12.8695C35.9253 12.8695 27.9464 22.562 19.6367 22.562C18.8739 22.562 18.1651 22.4946 17.4901 22.3732V24.9565C18.0639 25.0307 18.6579 25.0711 19.2789 25.0711C27.0148 25.0711 32.6041 21.1253 38.0179 16.4578C38.9156 17.1728 42.5878 18.9265 43.3439 19.6886C38.1934 23.9919 26.198 27.4656 19.3937 27.4656C18.7389 27.4656 18.1044 27.4252 17.4901 27.3644V31H46.881V0H17.4901ZM17.4901 20.1608V22.3664C10.3348 21.0916 8.35016 13.6654 8.35016 13.6654C8.35016 13.6654 11.7861 9.86118 17.4901 9.24739V11.6688C17.4834 11.6688 17.4833 11.6688 17.4766 11.6688C14.4862 11.3114 12.1438 14.1038 12.1438 14.1038C12.1438 14.1038 13.4602 18.8118 17.4901 20.1608ZM4.79273 13.3483C4.79273 13.3483 9.03194 7.09573 17.4969 6.45496V4.18864C8.12065 4.93059 0 12.8695 0 12.8695C0 12.8695 4.59697 26.1503 17.4901 27.3644V24.9565C8.02614 23.7626 4.79273 13.3483 4.79273 13.3483Z"/>
                                    </Canvas>
                                </Viewbox>
                                <TextBlock Text="显卡模式切换"
                                           FontFamily="Noto Serif SC, STSong, SimSun"
                                           FontSize="20" FontWeight="Bold" Foreground="#F5F5F4"
                                           VerticalAlignment="Center"/>
                            </StackPanel>
                            <TextBlock Text="MECHREVO YAOSHI · RTX 5060 热拔出清场与显示链路控制"
                                       FontSize="12" Foreground="#A8A29E" Margin="0,5,0,0"/>
                        </StackPanel>

                        <!-- Status Pill -->
                        <Border x:Name="BadgeStatus" Grid.Column="1" VerticalAlignment="Center"
                                Background="#24211E" BorderBrush="#38332E" BorderThickness="1"
                                CornerRadius="14" Padding="11,5">
                            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                                <Ellipse x:Name="DotBadge" Width="7.5" Height="7.5" Fill="#10B981" Margin="0,0,7,0" VerticalAlignment="Center"/>
                                <TextBlock x:Name="TxtBadgeStatus" Text="读取中..." FontSize="12" FontWeight="SemiBold" Foreground="#F5F5F4" VerticalAlignment="Center"/>
                            </StackPanel>
                        </Border>
                    </Grid>

                <!-- Three-Line Editorial Status Ledger (深色暖石三线表) -->
                <Border BorderBrush="#8A837C" BorderThickness="0,1.5,0,1.2" Margin="0,0,0,20">
                    <StackPanel>
                        <!-- Row 1 -->
                        <Border BorderBrush="#2C2825" BorderThickness="0,0,0,1" Padding="4,8">
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="104"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <TextBlock Grid.Column="0" Text="底层显示模式" FontSize="12.5" Foreground="#A8A29E" VerticalAlignment="Center"/>
                                <TextBlock x:Name="TxtBaseMode" Grid.Column="1" Text="读取中..." FontSize="13" FontWeight="SemiBold" Foreground="#F5F5F4" TextWrapping="Wrap"/>
                            </Grid>
                        </Border>
                        <!-- Row 2 -->
                        <Border BorderBrush="#2C2825" BorderThickness="0,0,0,1" Padding="4,8">
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="104"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <TextBlock Grid.Column="0" Text="核显省电设置" FontSize="12.5" Foreground="#A8A29E" VerticalAlignment="Center"/>
                                <TextBlock x:Name="TxtEcoMode" Grid.Column="1" Text="读取中..." FontSize="13" Foreground="#D6D3D1" TextWrapping="Wrap"/>
                            </Grid>
                        </Border>
                        <!-- Row 3 -->
                        <Border BorderBrush="#2C2825" BorderThickness="0,0,0,1" Padding="4,8">
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="104"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <TextBlock Grid.Column="0" Text="RTX 5060 硬件" FontSize="12.5" Foreground="#A8A29E" VerticalAlignment="Center"/>
                                <TextBlock x:Name="TxtHwState" Grid.Column="1" Text="读取中..." FontSize="13" FontWeight="SemiBold" Foreground="#34D399" TextWrapping="Wrap"/>
                            </Grid>
                        </Border>
                        <!-- Row 4 -->
                        <Border Padding="4,8">
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="104"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <TextBlock Grid.Column="0" Text="供电与占用" FontSize="12.5" Foreground="#A8A29E" VerticalAlignment="Center"/>
                                <TextBlock x:Name="TxtProcHint" Grid.Column="1" Text="读取中..." FontSize="12" Foreground="#D6D3D1" TextWrapping="Wrap"/>
                            </Grid>
                        </Border>
                    </StackPanel>
                </Border>

                <!-- Section Heading -->
                <DockPanel Margin="0,0,0,10">
                    <TextBlock Text="目标工作模式"
                               FontFamily="Noto Serif SC, STSong, SimSun"
                               FontSize="15" FontWeight="Bold" Foreground="#F5F5F4" VerticalAlignment="Center"/>
                    <TextBlock DockPanel.Dock="Right" HorizontalAlignment="Right"
                               Text="点击任意条目即可切换"
                               FontSize="11.5" Foreground="#A8A29E" VerticalAlignment="Center"/>
                </DockPanel>

                <!-- Clean Unified Editorial Selector List (1 dark charcoal container, subtle hairlines) -->
                <Border BorderBrush="#332E2A" BorderThickness="1" CornerRadius="10" Background="#1F1C19" Padding="0,4" Margin="0,0,0,18">
                    <StackPanel>
                        <!-- Mode 1: iGPU Eco ON -->
                        <Button x:Name="BtnIgpuEcoOn" Style="{StaticResource ModeRowBtn}">
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="22"/>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="Auto"/>
                                </Grid.ColumnDefinitions>
                                <Ellipse x:Name="IndEcoOn" Grid.Column="0" Width="10" Height="10" Stroke="#78716C" StrokeThickness="1.5" Fill="Transparent" HorizontalAlignment="Left" VerticalAlignment="Center"/>
                                <StackPanel Grid.Column="1" Margin="4,0,14,0">
                                    <TextBlock Text="仅核显（核显省电：开启）" FontFamily="Noto Serif SC, STSong, SimSun" FontSize="14.5" FontWeight="Bold" Foreground="#F5F5F4"/>
                                    <TextBlock Text="自动释放句柄并等 D3 休眠，断电 RTX 5060，插电/离电均锁定纯核显。" FontSize="12" Foreground="#A8A29E" TextWrapping="Wrap" Margin="0,3,0,0"/>
                                </StackPanel>
                                <Border x:Name="TagEcoOn" Grid.Column="2" VerticalAlignment="Center" Background="#292524" BorderBrush="#3D3834" BorderThickness="1" CornerRadius="6" Padding="8,3">
                                    <TextBlock x:Name="TxtTagEcoOn" Text="免重启 · 自动清场" FontSize="11" FontWeight="Medium" Foreground="#D6D3D1"/>
                                </Border>
                            </Grid>
                        </Button>
                        <Border Height="1" Background="#2C2825" Margin="16,0"/>

                        <!-- Mode 2: Hybrid Eco OFF -->
                        <Button x:Name="BtnHybridOff" Style="{StaticResource ModeRowBtn}">
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="22"/>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="Auto"/>
                                </Grid.ColumnDefinitions>
                                <Ellipse x:Name="IndHybridOff" Grid.Column="0" Width="10" Height="10" Stroke="#78716C" StrokeThickness="1.5" Fill="Transparent" HorizontalAlignment="Left" VerticalAlignment="Center"/>
                                <StackPanel Grid.Column="1" Margin="4,0,14,0">
                                    <TextBlock Text="混合输出（核显省电：关闭）" FontFamily="Noto Serif SC, STSong, SimSun" FontSize="14.5" FontWeight="Bold" Foreground="#F5F5F4"/>
                                    <TextBlock Text="唤醒 RTX 5060 待命，日常走核显、负载自动调用独显（从直连切回需重启）。" FontSize="12" Foreground="#A8A29E" TextWrapping="Wrap" Margin="0,3,0,0"/>
                                </StackPanel>
                                <Border x:Name="TagHybridOff" Grid.Column="2" VerticalAlignment="Center" Background="#292524" BorderBrush="#3D3834" BorderThickness="1" CornerRadius="6" Padding="8,3">
                                    <TextBlock x:Name="TxtTagHybridOff" Text="双卡调度" FontSize="11" FontWeight="Medium" Foreground="#D6D3D1"/>
                                </Border>
                            </Grid>
                        </Button>
                        <Border Height="1" Background="#2C2825" Margin="16,0"/>

                        <!-- Mode 3: Hybrid Eco AUTO -->
                        <Button x:Name="BtnEcoAuto" Style="{StaticResource ModeRowBtn}">
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="22"/>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="Auto"/>
                                </Grid.ColumnDefinitions>
                                <Ellipse x:Name="IndEcoAuto" Grid.Column="0" Width="10" Height="10" Stroke="#78716C" StrokeThickness="1.5" Fill="Transparent" HorizontalAlignment="Left" VerticalAlignment="Center"/>
                                <StackPanel Grid.Column="1" Margin="4,0,14,0">
                                    <TextBlock Text="混合输出 · 自动省电" FontFamily="Noto Serif SC, STSong, SimSun" FontSize="14.5" FontWeight="Bold" Foreground="#F5F5F4"/>
                                    <TextBlock Text="插电时自动恢复双卡混合输出，拔电用电池时自动断电独显切入仅核显。" FontSize="12" Foreground="#A8A29E" TextWrapping="Wrap" Margin="0,3,0,0"/>
                                </StackPanel>
                                <Border x:Name="TagEcoAuto" Grid.Column="2" VerticalAlignment="Center" Background="#292524" BorderBrush="#3D3834" BorderThickness="1" CornerRadius="6" Padding="8,3">
                                    <TextBlock x:Name="TxtTagEcoAuto" Text="按电源切换" FontSize="11" FontWeight="Medium" Foreground="#D6D3D1"/>
                                </Border>
                            </Grid>
                        </Button>
                        <Border Height="1" Background="#2C2825" Margin="16,0"/>

                        <!-- Mode 4: dGPU Direct -->
                        <Button x:Name="BtnDgpuOnly" Style="{StaticResource ModeRowBtn}">
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="22"/>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="Auto"/>
                                </Grid.ColumnDefinitions>
                                <Ellipse x:Name="IndDgpuOnly" Grid.Column="0" Width="10" Height="10" Stroke="#78716C" StrokeThickness="1.5" Fill="Transparent" HorizontalAlignment="Left" VerticalAlignment="Center"/>
                                <StackPanel Grid.Column="1" Margin="4,0,14,0">
                                    <TextBlock Text="独显直连（游戏满血）" FontFamily="Noto Serif SC, STSong, SimSun" FontSize="14.5" FontWeight="Bold" Foreground="#F5F5F4"/>
                                    <TextBlock Text="关闭 Optimus 画面直连 RTX 5060 输出，性能最高延迟最低，需重启生效。" FontSize="12" Foreground="#A8A29E" TextWrapping="Wrap" Margin="0,3,0,0"/>
                                </StackPanel>
                                <Border x:Name="TagDgpuOnly" Grid.Column="2" VerticalAlignment="Center" Background="#292524" BorderBrush="#3D3834" BorderThickness="1" CornerRadius="6" Padding="8,3">
                                    <TextBlock x:Name="TxtTagDgpuOnly" Text="需重启电脑" FontSize="11" FontWeight="Medium" Foreground="#D6D3D1"/>
                                </Border>
                            </Grid>
                        </Button>
                    </StackPanel>
                </Border>

                <!-- Utility Action Row (Dark Stone outline buttons + Primary Ivory button) -->
                <Grid Margin="0,0,0,14">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="10"/>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>

                    <Button x:Name="BtnRefresh" Grid.Column="0" Style="{StaticResource PaperBtn}">
                        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                            <Path Data="M4,12 A8,8 0 1,1 6.3,17.7 M4,17 L4,12 L9,12" Width="13" Height="13" Stretch="Uniform" Stroke="#D6D3D1" StrokeThickness="1.8" StrokeStartLineCap="Round" StrokeEndLineCap="Round" Margin="0,0,6,0" VerticalAlignment="Center"/>
                            <TextBlock Text="刷新状态" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>

                    <Button x:Name="BtnOpenCC" Grid.Column="2" Style="{StaticResource PaperBtn}">
                        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                            <Path Data="M4,4 H10 V10 H4 Z M14,4 H20 V10 H14 Z M4,14 H10 V20 H4 Z M14,14 H20 V20 H14 Z" Width="12" Height="12" Stretch="Uniform" Stroke="#D6D3D1" StrokeThickness="1.7" Margin="0,0,6,0" VerticalAlignment="Center"/>
                            <TextBlock Text="打开官方控制中心" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>

                    <Button x:Name="BtnRelease" Grid.Column="4" Style="{StaticResource InkBtn}">
                        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                            <Path Data="M13,2 L4,14 H11 L10,22 L20,10 H13 Z" Width="12" Height="12" Stretch="Uniform" Stroke="#1C1917" StrokeThickness="1.8" StrokeLineJoin="Round" Margin="0,0,6,0" VerticalAlignment="Center"/>
                            <TextBlock Text="释放独显句柄（踢回 D3）" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>
                </Grid>

                <!-- Minimal Progress Bar -->
                <ProgressBar x:Name="Progress" Height="3" Minimum="0" Maximum="100" Value="0"
                             Background="#2C2825" Foreground="#E7E5E4" BorderThickness="0" Margin="0,0,0,10"/>

                <!-- Recessed Warm Obsidian Log Ledger -->
                <Border Background="#161412" BorderBrush="#2C2825" BorderThickness="1" CornerRadius="8" Padding="10,7">
                    <TextBox x:Name="TxtLog" Height="64"
                             Background="Transparent" Foreground="#A8A29E" BorderThickness="0"
                             SelectionBrush="#44403C" SelectionTextBrush="#F5F5F4"
                             IsReadOnly="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto"
                             FontFamily="Cascadia Mono, Consolas, Microsoft YaHei UI" FontSize="11"/>
                </Border>
            </StackPanel>
        </Border>
    </Border>
</Window>
"@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)

$icoPath = "C:\Program Files\OEM\机械革命控制中心\logo\gamingcenter_STD.ico"
if (Test-Path $icoPath) {
    try { $window.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create([Uri]$icoPath) } catch {}
}

# Bind controls
$BadgeStatus    = $window.FindName("BadgeStatus")
$DotBadge       = $window.FindName("DotBadge")
$TxtBadgeStatus = $window.FindName("TxtBadgeStatus")
$TxtBaseMode    = $window.FindName("TxtBaseMode")
$TxtEcoMode     = $window.FindName("TxtEcoMode")
$TxtHwState     = $window.FindName("TxtHwState")
$TxtProcHint    = $window.FindName("TxtProcHint")

$BtnIgpuEcoOn   = $window.FindName("BtnIgpuEcoOn")
$BtnHybridOff   = $window.FindName("BtnHybridOff")
$BtnEcoAuto     = $window.FindName("BtnEcoAuto")
$BtnDgpuOnly    = $window.FindName("BtnDgpuOnly")

$IndEcoOn       = $window.FindName("IndEcoOn")
$IndHybridOff   = $window.FindName("IndHybridOff")
$IndEcoAuto     = $window.FindName("IndEcoAuto")
$IndDgpuOnly    = $window.FindName("IndDgpuOnly")

$TagEcoOn       = $window.FindName("TagEcoOn")
$TagHybridOff   = $window.FindName("TagHybridOff")
$TagEcoAuto     = $window.FindName("TagEcoAuto")
$TagDgpuOnly    = $window.FindName("TagDgpuOnly")

$TxtTagEcoOn     = $window.FindName("TxtTagEcoOn")
$TxtTagHybridOff = $window.FindName("TxtTagHybridOff")
$TxtTagEcoAuto   = $window.FindName("TxtTagEcoAuto")
$TxtTagDgpuOnly  = $window.FindName("TxtTagDgpuOnly")

$BtnRefresh     = $window.FindName("BtnRefresh")
$BtnRelease     = $window.FindName("BtnRelease")
$BtnOpenCC      = $window.FindName("BtnOpenCC")
$Progress       = $window.FindName("Progress")
$TxtLog         = $window.FindName("TxtLog")

$script:isBusy = $false
$script:lastDirectMode = ""
$script:lastEcoMode = ""

function New-Brush([string]$hex) {
    return (New-Object System.Windows.Media.BrushConverter).ConvertFromString($hex)
}

function Pump-Wpf {
    $frame = New-Object System.Windows.Threading.DispatcherFrame
    $window.Dispatcher.BeginInvoke(
        [System.Windows.Threading.DispatcherPriority]::Background,
        [System.Windows.Threading.DispatcherOperationCallback]{ param($f) $f.Continue = $false; return $null },
        $frame
    ) | Out-Null
    [System.Windows.Threading.Dispatcher]::PushFrame($frame)
}

function Write-UiLog {
    param([string]$Msg)
    $ts = (Get-Date).ToString("HH:mm:ss")
    $TxtLog.AppendText("[$ts] $Msg`r`n")
    $TxtLog.ScrollToEnd()
    Pump-Wpf
}

function Wait-Ui {
    param([int]$Ms)
    $steps = [Math]::Max(1, [int]($Ms / 100))
    for ($i = 0; $i -lt $steps; $i++) {
        Start-Sleep -Milliseconds 100
        Pump-Wpf
    }
}

function Set-UiBusy {
    param([bool]$Busy)
    $script:isBusy = $Busy
    foreach ($b in @($BtnIgpuEcoOn, $BtnHybridOff, $BtnEcoAuto, $BtnDgpuOnly, $BtnRefresh, $BtnRelease, $BtnOpenCC)) {
        $b.IsEnabled = (-not $Busy)
    }
    if (-not $Busy) { $Progress.Value = 0 }
    Pump-Wpf
}

function Set-RowActiveStyle {
    param($Btn, $Ind, $Tag, $TxtTag, [bool]$Active, [string]$DefaultTagText, [string]$ActiveTagText = "当前生效")
    if ($Active) {
        $Btn.Background = New-Brush "#2A2623"
        $Ind.Fill = New-Brush "#F5F5F4"
        $Ind.Stroke = New-Brush "#F5F5F4"
        $Tag.Background = New-Brush "#E7E5E4"
        $Tag.BorderBrush = New-Brush "#E7E5E4"
        $TxtTag.Foreground = New-Brush "#1C1917"
        $TxtTag.Text = $ActiveTagText
    } else {
        $Btn.Background = New-Brush "#1F1C19"
        $Ind.Fill = [System.Windows.Media.Brushes]::Transparent
        $Ind.Stroke = New-Brush "#78716C"
        $Tag.Background = New-Brush "#292524"
        $Tag.BorderBrush = New-Brush "#3D3834"
        $TxtTag.Foreground = New-Brush "#D6D3D1"
        $TxtTag.Text = $DefaultTagText
    }
}

function Update-RowHighlights {
    param($HwInfo = $null)
    if (-not $HwInfo) { $HwInfo = Get-NvidiaGpuInfo }
    $isDgpu = ($script:lastDirectMode -eq "DGPU_DIRECT_CONNECT_TOGGLE_ON")
    $isHyb  = ($script:lastDirectMode -eq "DGPU_DIRECT_CONNECT_TOGGLE_OFF")

    # Always highlight the REAL active working mode based on hardware truth + base mode:
    # - Direct dGPU -> Row 4
    # - Hybrid + Auto eco -> Row 3
    # - Hybrid + dGPU hardware OFFLINE -> Row 1 (iGPU only)
    # - Hybrid + dGPU hardware ONLINE (even if GCUService has a stale ON flag) -> Row 2 (Hybrid)
    $autoActive       = ($isHyb -and $script:lastEcoMode -eq "IGPU_ONLY_CONNECT_RB_AUTO")
    $igpuReallyActive = ($isHyb -and (-not $HwInfo.Online) -and (-not $autoActive))
    $hybridActive     = ($isHyb -and $HwInfo.Online -and (-not $autoActive))
    $hybridActiveText = if ($script:lastEcoMode -eq "IGPU_ONLY_CONNECT_RB_ON") { "当前生效 · 待同步" } else { "当前生效" }

    Set-RowActiveStyle $BtnIgpuEcoOn $IndEcoOn     $TagEcoOn     $TxtTagEcoOn     $igpuReallyActive "免重启 · 自动清场" "当前生效"
    Set-RowActiveStyle $BtnHybridOff $IndHybridOff $TagHybridOff $TxtTagHybridOff $hybridActive     "双卡调度"         $hybridActiveText
    Set-RowActiveStyle $BtnEcoAuto   $IndEcoAuto   $TagEcoAuto   $TxtTagEcoAuto   $autoActive       "按电源切换"       "当前生效"
    Set-RowActiveStyle $BtnDgpuOnly  $IndDgpuOnly  $TagDgpuOnly  $TxtTagDgpuOnly  $isDgpu           "需重启电脑"       "当前生效"
}

function Refresh-AllStatus {
    $st = Get-ControlCenterStatus
    $hw = Get-NvidiaGpuInfo

    if ($st.Error) {
        $TxtBaseMode.Text = "控制中心连接异常"
        $TxtBaseMode.Foreground = New-Brush "#F87171"
        $TxtEcoMode.Text = $st.Error
        $TxtBadgeStatus.Text = "服务异常"
        $DotBadge.Fill = New-Brush "#EF4444"
        $script:lastDirectMode = ""
        $script:lastEcoMode = ""
    } else {
        $d = $st.Data
        $script:lastDirectMode = $d.DiscreteGpuDirectConnectionSwitch_Status
        $script:lastEcoMode = $d.IGpuOnlyConnectionSwitch_Status

        $TxtBaseMode.Foreground = New-Brush "#F5F5F4"
        $TxtBaseMode.Text = switch ($script:lastDirectMode) {
            "DGPU_DIRECT_CONNECT_TOGGLE_ON"   { "独显直连（仅使用 RTX 5060）" }
            "DGPU_DIRECT_CONNECT_TOGGLE_OFF"  { "混合输出（Optimus 核显 + 独显）" }
            "DGPU_DIRECT_CONNECT_TOGGLE_IGPU" { "仅核显（BIOS 模式）" }
            default { "未知 ($($script:lastDirectMode))" }
        }

        if ($script:lastDirectMode -eq "DGPU_DIRECT_CONNECT_TOGGLE_ON") {
            $TxtEcoMode.Text = "不可用（独显直连模式下已禁用）"
            $TxtEcoMode.Foreground = New-Brush "#A8A29E"
        } elseif ($script:lastEcoMode -eq "IGPU_ONLY_CONNECT_RB_ON" -and $hw.Online) {
            $TxtEcoMode.Text = "开启（未生效 · 独显仍在线，请重切或恢复混合）"
            $TxtEcoMode.Foreground = New-Brush "#FBBF24"
        } else {
            $TxtEcoMode.Text = switch ($script:lastEcoMode) {
                "IGPU_ONLY_CONNECT_RB_ON"   { "开启（锁定仅核显供电）" }
                "IGPU_ONLY_CONNECT_RB_OFF"  { "关闭（双卡智能调度）" }
                "IGPU_ONLY_CONNECT_RB_AUTO" { "自动（插电混合 / 离电仅核显）" }
                default { "未知 ($($script:lastEcoMode))" }
            }
            $TxtEcoMode.Foreground = if ($script:lastEcoMode -eq "IGPU_ONLY_CONNECT_RB_ON") { New-Brush "#34D399" } else { New-Brush "#D6D3D1" }
        }
    }

    $TxtHwState.Text = $hw.PowerText
    $isAC = ([System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus -eq [System.Windows.Forms.PowerLineStatus]::Online)
    $pwrStr = if ($isAC) { "已插电 (AC)" } else { "电池供电 (DC)" }

    if (-not $hw.Online) {
        $TxtHwState.Foreground = New-Brush "#34D399"
        $TxtProcHint.Text = "$pwrStr · 无进程占用（独显已彻底断电离线）"
        $TxtBadgeStatus.Text = "仅核显运行"
        $DotBadge.Fill = New-Brush "#10B981"
    } elseif ($hw.ReadyForHotSwap) {
        $TxtHwState.Foreground = New-Brush "#38BDF8"
        $TxtProcHint.Text = "$pwrStr · RP11 已进 D3cold，随时可热切核显"
        $TxtBadgeStatus.Text = "混合 · 独显休眠"
        $DotBadge.Fill = New-Brush "#0EA5E9"
    } elseif ($hw.GpuPowerState -eq 4) {
        # GPU core is ALREADY in D3: do NOT run nvidia-smi here (it would wake RTX 5060 back to D0!)
        $TxtHwState.Foreground = New-Brush "#FBBF24"
        if ($hw.HdaDisabled) {
            $TxtProcHint.Text = "$pwrStr · NV 音频控制器被禁用会阻碍 RP11 进入 D3cold，点【仅核显】将自动恢复"
            $TxtBadgeStatus.Text = "混合 · 音频异常"
        } elseif ($hw.HdaOnline -and $hw.HdaPowerState -ne 4) {
            $TxtProcHint.Text = "$pwrStr · 独显已休眠，等待 NV 音频与 RP11 下电（若反复唤醒，点【释放独显句柄】可停用控制中心轮询）"
            $TxtBadgeStatus.Text = "混合 · 等待 D3cold"
        } else {
            $TxtProcHint.Text = "$pwrStr · 独显与音频均已休眠，等待 PCIe 根端口 RP11 进入 D3cold（数秒内完成）"
            $TxtBadgeStatus.Text = "混合 · 等待 D3cold"
        }
        $DotBadge.Fill = New-Brush "#F59E0B"
    } else {
        $TxtHwState.Foreground = New-Brush "#FBBF24"
        $procs = Get-DGpuUsingProcesses
        if ($procs.Count -gt 0) {
            $names = ($procs | ForEach-Object { "$($_.Name)($($_.PID))" }) -join ", "
            $TxtProcHint.Text = "$pwrStr · 占用：$names"
        } else {
            $TxtProcHint.Text = "$pwrStr · 可能被容器服务或隐式句柄唤醒"
        }
        if ($script:lastDirectMode -eq "DGPU_DIRECT_CONNECT_TOGGLE_ON") {
            $TxtBadgeStatus.Text = "独显直连"
            $DotBadge.Fill = New-Brush "#F59E0B"
        } else {
            $TxtBadgeStatus.Text = "混合 · 独显活跃"
            $DotBadge.Fill = New-Brush "#F59E0B"
        }
    }

    Update-RowHighlights -HwInfo $hw
    Pump-Wpf
}

function Clear-DGpuBackgroundProcesses {
    param([object[]]$Procs)
    $killed = 0
    foreach ($p in @($Procs | Where-Object { -not $_.IsForeground })) {
        try {
            Write-UiLog "自动关闭后台驻留/监控进程: $($p.Name) (PID=$($p.PID))..."
            Stop-Process -Id $p.PID -Force -ErrorAction SilentlyContinue
            $killed++
        } catch {}
    }
    return $killed
}

function Play-SwitchSound {
    param([ValidateSet("Success","Warning")][string]$Kind = "Success")
    try {
        if ($Kind -eq "Success") { [System.Media.SystemSounds]::Asterisk.Play() }
        else { [System.Media.SystemSounds]::Exclamation.Play() }
    } catch {}
}

function Ensure-DGpuReadyForEco {
    $extCount = Get-ExternalMonitorCount
    if ($extCount -gt 0) {
        $ans = [System.Windows.MessageBox]::Show(
            "检测到当前连接了 $extCount 台外接显示器。`r`n如果外接显示器接在直连独显的视频口（HDMI / 独显直出 Type-C），BIOS 将禁止切入核显省电。`r`n`r`n是否仍继续尝试切换？",
            "外接显示器提示",
            [System.Windows.MessageBoxButton]::YesNo,
            [System.Windows.MessageBoxImage]::Question
        )
        if ($ans -ne [System.Windows.MessageBoxResult]::Yes) { return $false }
    }

    # Always stop GCUService's 2-second System/GpuInfo NVAPI polling first so it won't wake RTX 5060 mid-switch!
    Stop-GCUGpuTelemetry | Out-Null

    $hw = Get-NvidiaGpuInfo
    if (-not $hw.Online) { return $true }
    if ($hw.ReadyForHotSwap) {
        Write-UiLog "RTX 5060 与 PCIe 根端口 (RP11) 均已进入 D3cold，直接切换。"
        return $true
    }

    $Progress.Value = 12
    Stop-NVServicesAndTelemetry -LogFn { param($m) Write-UiLog $m }

    # Wait briefly to see if GPU drops to D3 naturally after System_OFF + service stop
    for ($w = 0; $w -lt 3; $w++) {
        Wait-Ui 1000
        $hw = Get-NvidiaGpuInfo
        if (-not $hw.Online -or $hw.ReadyForHotSwap) {
            Write-UiLog "独显与 RP11 根端口已进入 D3cold 深度休眠！"
            return $true
        }
        if ($hw.GpuPowerState -eq 4) { break }
    }

    # Check GPU-using processes BEFORE restarting the GPU node so we never crash unsaved foreground work
    if ($hw.GpuPowerState -ne 4) {
        $procs = @(Get-DGpuUsingProcesses)
        $bgKilled = Clear-DGpuBackgroundProcesses -Procs $procs
        if ($bgKilled -gt 0) {
            Wait-Ui 2000
            $hw = Get-NvidiaGpuInfo
            if (-not $hw.Online -or $hw.ReadyForHotSwap) { return $true }
            if ($hw.GpuPowerState -ne 4) {
                $procs = @(Get-DGpuUsingProcesses)
            } else {
                $procs = @()
            }
        }

        $fgProcs = @($procs | Where-Object { $_.IsForeground })
        if ($fgProcs.Count -gt 0) {
            $listStr = ($fgProcs | ForEach-Object { "• $($_.Name) (PID $($_.PID), $($_.Type))" }) -join "`r`n"
            $res = [System.Windows.MessageBox]::Show(
                "以下前台用户程序正在占用 RTX 5060，直接切换可能导致未保存的工作或画面丢失：`r`n`r`n$listStr`r`n`r`n[是] 强制结束以上程序并继续切换`r`n[否] 取消切换（先手动保存关闭）",
                "前台程序正在使用独显",
                [System.Windows.MessageBoxButton]::YesNo,
                [System.Windows.MessageBoxImage]::Warning
            )
            if ($res -ne [System.Windows.MessageBoxResult]::Yes) {
                return $false
            }
            foreach ($p in $fgProcs) {
                try {
                    Write-UiLog "结束前台占用程序 $($p.Name) (PID=$($p.PID))..."
                    Stop-Process -Id $p.PID -Force -ErrorAction SilentlyContinue
                } catch {}
            }
            Wait-Ui 2000
        }
    }

    # Restart GPU device only if GPU core is STILL stuck in D0
    $Progress.Value = 22
    $hw = Get-NvidiaGpuInfo
    if ($hw.Online -and $hw.InstanceId -and $hw.GpuPowerState -ne 4) {
        Write-UiLog "独显仍处于 D0，重启独显设备以释放句柄: $($hw.FriendlyName)..."
        Invoke-PnpUtil "/restart-device `"$($hw.InstanceId)`"" | Out-Null
    } else {
        Write-UiLog "RTX 5060 已进入 D3，等待 HDAudio 与 RP11 根端口完成 D3cold 下电..."
    }

    # Wait up to 14s silently for RP11 D3cold (usually completes in ~4-7s)
    for ($i = 1; $i -le 14; $i++) {
        $Progress.Value = [Math]::Min(55, 22 + $i * 2)
        Wait-Ui 1000
        $hw = Get-NvidiaGpuInfo
        if (-not $hw.Online -or $hw.ReadyForHotSwap) {
            Write-UiLog "独显与 RP11 根端口已进入 D3cold 深度休眠！"
            return $true
        }
    }

    # One silent automatic cleanup + short wait if still transitioning; never nag with retry dialogs
    Write-UiLog "根端口尚未就绪，自动补发一轮静默清场后直接执行切换..."
    Stop-GCUGpuTelemetry | Out-Null
    $hw = Get-NvidiaGpuInfo
    if ($hw.Online -and $hw.GpuPowerState -ne 4) {
        $bgOnly = @(Get-DGpuUsingProcesses -SkipWatchFallback | Where-Object { -not $_.IsForeground })
        Clear-DGpuBackgroundProcesses -Procs $bgOnly | Out-Null
    }
    for ($j = 1; $j -le 5; $j++) {
        Wait-Ui 1000
        $hw = Get-NvidiaGpuInfo
        if (-not $hw.Online -or $hw.ReadyForHotSwap) {
            Write-UiLog "独显与 RP11 根端口已进入 D3cold 深度休眠！"
            return $true
        }
    }
    Write-UiLog "当前状态：$($hw.PowerText)，直接向 BIOS 下发切换指令..."
    return $true
}

function Invoke-SwitchRebootMode {
    param([string]$TargetMode, [string]$Label)
    $st = Get-ControlCenterStatus
    if ($st.Error) {
        [System.Windows.MessageBox]::Show($st.Error, "错误", "OK", "Error") | Out-Null
        return
    }
    if ($TargetMode -eq "DGPU") {
        $confirm = [System.Windows.MessageBox]::Show(
            "切换到【独显直连】需要重启电脑才能生效。`r`n确认写入该设置吗？",
            "切换确认",
            [System.Windows.MessageBoxButton]::YesNo,
            [System.Windows.MessageBoxImage]::Question
        )
        if ($confirm -ne [System.Windows.MessageBoxResult]::Yes) { return }

        Set-UiBusy $true
        try {
            Write-UiLog "下发独显直连指令（并关闭核显省电）..."
            Send-ControlAction "DGPU_DIRECT_CONNECT_TOGGLE_ON"
            Wait-Ui 200
            Send-ControlAction "IGPU_ONLY_CONNECT_RB_OFF" "OK"
            Wait-Ui 200
            Send-ControlAction "DGPU_DIRECT_CONNECT_TOGGLE_ON"
            Wait-Ui 800
            $Progress.Value = 100
            Write-UiLog "BIOS 变量写入指令已发送，等待重启生效。"
        } finally { Set-UiBusy $false }
    } elseif ($TargetMode -eq "HYBRID") {
        Set-UiBusy $true
        try {
            Write-UiLog "下发切换到【混合输出】指令..."
            Send-ControlAction "DGPU_DIRECT_CONNECT_TOGGLE_OFF"
            Wait-Ui 800
            $Progress.Value = 100
            Write-UiLog "BIOS 变量写入指令已发送，等待重启生效。"
        } finally { Set-UiBusy $false }
    }

    $rb = [System.Windows.MessageBox]::Show(
        "已写入【$Label】模式，必须重启电脑才会生效。`r`n`r`n是否现在立即重启电脑？（请先保存未保存的工作）",
        "需要重启以生效",
        [System.Windows.MessageBoxButton]::YesNo,
        [System.Windows.MessageBoxImage]::Information
    )
    if ($rb -eq [System.Windows.MessageBoxResult]::Yes) {
        try { Send-ControlAction "DGPU_DIRECT_CONNECT_RESTART" } catch { shutdown.exe /r /t 0 }
    } else {
        Refresh-AllStatus
    }
}

# --- Wire Events ---
$BtnRefresh.Add_Click({
    if ($script:isBusy) { return }
    Write-UiLog "刷新硬件与控制中心状态..."
    Refresh-AllStatus
})

$BtnRelease.Add_Click({
    if ($script:isBusy) { return }
    Set-UiBusy $true
    try {
        $hw = Get-NvidiaGpuInfo
        if (-not $hw.Online) {
            [System.Windows.MessageBox]::Show("当前 RTX 5060 已处于断电离线状态，无需释放。", "提示", "OK", "Information") | Out-Null
            return
        }
        # If GCUService was previously stuck on IGPU_ONLY_CONNECT_RB_ON while GPU is still online,
        # clear its stuck flag first so its background keep-timer won't unexpectedly hot-unplug the GPU.
        if ($script:lastEcoMode -eq "IGPU_ONLY_CONNECT_RB_ON") {
            Write-UiLog "检测到控制中心残留未生效的仅核显状态，先重置为混合输出以防后台误触发..."
            try {
                Send-ControlActionRaw (@{ Action = "IGPUONLYCONNECTIONSWITCH_STATUS"; Status = 0 } | ConvertTo-Json -Compress)
                Wait-Ui 200
                Send-ControlAction "IGPU_ONLY_CONNECT_RB_OFF" "OK"
                Wait-Ui 600
            } catch {}
        }
        Release-DGpuHandles -ForHotUnplug $false -LogFn { param($m) Write-UiLog $m }
        for ($i = 1; $i -le 12; $i++) {
            $Progress.Value = [Math]::Min(100, $i * 8)
            Wait-Ui 1000
            $hw = Get-NvidiaGpuInfo
            if (-not $hw.Online -or $hw.ReadyForHotSwap) { break }
        }
        Refresh-AllStatus
        $hw = Get-NvidiaGpuInfo
        if (-not $hw.Online) {
            [System.Windows.MessageBox]::Show("RTX 5060 已断电离线（仅核显生效）。", "完成", "OK", "Information") | Out-Null
        } elseif ($hw.ReadyForHotSwap) {
            [System.Windows.MessageBox]::Show("已释放句柄，RTX 5060 与 RP11 均已进入 D3cold 深度休眠！", "完成", "OK", "Information") | Out-Null
        } else {
            [System.Windows.MessageBox]::Show("已完成常规句柄释放，当前状态：$($hw.PowerText)。", "提示", "OK", "Warning") | Out-Null
        }
    } finally { Set-UiBusy $false }
})

$BtnOpenCC.Add_Click({
    try { Start-Process "shell:AppsFolder\CCU.WinUI_wrbgcf7aesyd8!App" }
    catch { [System.Windows.MessageBox]::Show("启动官方控制中心失败: $($_.Exception.Message)", "错误", "OK", "Error") | Out-Null }
})

$BtnIgpuEcoOn.Add_Click({
    if ($script:isBusy) { return }
    Refresh-AllStatus
    if ($script:lastDirectMode -eq "DGPU_DIRECT_CONNECT_TOGGLE_ON") {
        $ans = [System.Windows.MessageBox]::Show(
            "当前处于【独显直连】，必须先切回【混合输出】并重启一次，之后即可免重启热切仅核显。`r`n`r`n是否现在先切换到【混合输出】？",
            "需要先切换到混合输出",
            [System.Windows.MessageBoxButton]::YesNo,
            [System.Windows.MessageBoxImage]::Information
        )
        if ($ans -eq [System.Windows.MessageBoxResult]::Yes) {
            Invoke-SwitchRebootMode -TargetMode "HYBRID" -Label "混合输出"
        }
        return
    }
    $hw = Get-NvidiaGpuInfo
    if (-not $hw.Online -and $script:lastEcoMode -eq "IGPU_ONLY_CONNECT_RB_ON") {
        Write-UiLog "当前已处于【仅核显（省电开启）】，RTX 5060 已断电离线。"
        return
    }
    # Remember true previous eco mode for rollback on failure (never roll back to stuck ON while hardware is online)
    $rollbackEcoInt = if ($script:lastEcoMode -eq "IGPU_ONLY_CONNECT_RB_AUTO") { 2 } else { 0 }

    Set-UiBusy $true
    try {
        Write-UiLog "=== 开始切换到【仅核显（省电开启）】 ==="
        if (-not (Ensure-DGpuReadyForEco)) {
            Write-UiLog "已取消切换。"
            Refresh-AllStatus
            return
        }
        Stop-GCUGpuTelemetry | Out-Null
        Write-UiLog "发送 IGPU_ONLY_CONNECT_RB_ON 指令到 GCUService..."
        $switched = $false
        for ($try = 0; $try -lt 20; $try++) {
            if ($try % 5 -eq 0) {
                Send-ControlAction "IGPU_ONLY_CONNECT_RB_ON" "OK"
            }
            $Progress.Value = [Math]::Min(95, 55 + $try * 2)
            Wait-Ui 2000
            $hw = Get-NvidiaGpuInfo
            if (-not $hw.Online) { $switched = $true; break }
            Write-UiLog "等待 BIOS 热拔出独显完成 (第 $($try+1)/20 轮，状态：$($hw.PowerText))..."
        }
        if ($switched) {
            $Progress.Value = 100
            Refresh-AllStatus
            Write-UiLog "切换成功！RTX 5060 已彻底断电离线，仅核显运行。"
            Play-SwitchSound "Success"
        } else {
            Write-UiLog "等待超时，独显未能下线。正在回滚控制中心状态..."
            try {
                Send-ControlActionRaw (@{ Action = "IGPUONLYCONNECTIONSWITCH_STATUS"; Status = $rollbackEcoInt } | ConvertTo-Json -Compress)
                Wait-Ui 250
                if ($rollbackEcoInt -eq 2) { Send-ControlAction "IGPU_ONLY_CONNECT_RB_AUTO" }
                else { Send-ControlAction "IGPU_ONLY_CONNECT_RB_OFF" "OK" }
            } catch {}
            Enable-NvidiaAudioIfDisabled -LogFn { param($m) Write-UiLog $m }
            Start-NVServicesIfNeeded
            Wait-Ui 800
            $Progress.Value = 100
            Refresh-AllStatus
            Write-UiLog "切换未完成：RTX 5060 仍在线，已自动回滚设置（$($hw.PowerText)）。请检查是否外接独显显示器。"
            Play-SwitchSound "Warning"
        }
    } finally { Set-UiBusy $false }
})

$BtnHybridOff.Add_Click({
    if ($script:isBusy) { return }
    Refresh-AllStatus
    if ($script:lastDirectMode -eq "DGPU_DIRECT_CONNECT_TOGGLE_ON") {
        Invoke-SwitchRebootMode -TargetMode "HYBRID" -Label "混合输出"
        return
    }
    $hw = Get-NvidiaGpuInfo
    if ($hw.Online -and $script:lastEcoMode -eq "IGPU_ONLY_CONNECT_RB_OFF" -and (-not $hw.HdaDisabled)) {
        Start-NVServicesIfNeeded
        Refresh-AllStatus
        Write-UiLog "当前已处于【混合输出（省电关闭）】。"
        return
    }
    Set-UiBusy $true
    try {
        Write-UiLog "=== 开始切换到【混合输出（唤醒 RTX 5060）】 ==="
        for ($try = 0; $try -lt 10; $try++) {
            if ($try % 3 -eq 0) { Send-ControlAction "IGPU_ONLY_CONNECT_RB_OFF" "OK" }
            $Progress.Value = [Math]::Min(90, 20 + $try * 8)
            Wait-Ui 2500
            $hw = Get-NvidiaGpuInfo
            if ($hw.Online) {
                Write-UiLog "RTX 5060 已上线，正在恢复 HDMI 音频控制器与 NVIDIA 服务..."
                Enable-NvidiaAudioIfDisabled -LogFn { param($m) Write-UiLog $m }
                Start-NVServicesIfNeeded
                Wait-Ui 1500
                $Progress.Value = 100
                Refresh-AllStatus
                Write-UiLog "切换成功！已恢复【混合输出（双卡待命）】。"
                Play-SwitchSound "Success"
                return
            }
            Write-UiLog "等待 RTX 5060 恢复上线 (第 $($try+1)/10 轮)..."
        }
        Refresh-AllStatus
        Write-UiLog "等待独显重新上线超时，请检查设备管理器或再点一次混合输出。"
        Play-SwitchSound "Warning"
    } finally { Set-UiBusy $false }
})

$BtnEcoAuto.Add_Click({
    if ($script:isBusy) { return }
    Refresh-AllStatus
    if ($script:lastDirectMode -eq "DGPU_DIRECT_CONNECT_TOGGLE_ON") {
        $ans = [System.Windows.MessageBox]::Show(
            "当前处于【独显直连】，需先切回【混合输出】并重启后，才能设置自动省电。`r`n是否现在先切换到【混合输出】？",
            "需要先切换到混合输出",
            [System.Windows.MessageBoxButton]::YesNo,
            [System.Windows.MessageBoxImage]::Information
        )
        if ($ans -eq [System.Windows.MessageBoxResult]::Yes) {
            Invoke-SwitchRebootMode -TargetMode "HYBRID" -Label "混合输出"
        }
        return
    }
    Set-UiBusy $true
    try {
        Write-UiLog "=== 开始切换到【混合输出 · 自动省电】 ==="
        $isOnBattery = ([System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus -eq [System.Windows.Forms.PowerLineStatus]::Offline)
        if ($isOnBattery) {
            Write-UiLog "当前使用电池供电，先释放独显与 RP11 占用以便自动切入仅核显..."
            if (-not (Ensure-DGpuReadyForEco)) {
                Write-UiLog "已取消切换。"
                Refresh-AllStatus
                return
            }
        }
        for ($try = 0; $try -lt 12; $try++) {
            if ($try % 4 -eq 0) { Send-ControlAction "IGPU_ONLY_CONNECT_RB_AUTO" }
            $Progress.Value = [Math]::Min(95, 50 + $try * 4)
            Wait-Ui 2500
            $hw = Get-NvidiaGpuInfo
            if ($isOnBattery -and -not $hw.Online) { break }
            if (-not $isOnBattery -and $hw.Online) {
                Enable-NvidiaAudioIfDisabled -LogFn { param($m) Write-UiLog $m }
                Start-NVServicesIfNeeded
                break
            }
        }
        $Progress.Value = 100
        Refresh-AllStatus
        if ($script:lastEcoMode -eq "IGPU_ONLY_CONNECT_RB_AUTO") {
            Write-UiLog "切换成功！已设为【混合输出 · 自动省电】（插电混合 / 离电仅核显）。"
            Play-SwitchSound "Success"
        } else {
            Write-UiLog "自动省电指令已发送，当前设置：$($TxtEcoMode.Text)。"
            Play-SwitchSound "Warning"
        }
    } finally { Set-UiBusy $false }
})

$BtnDgpuOnly.Add_Click({
    if ($script:isBusy) { return }
    Refresh-AllStatus
    if ($script:lastDirectMode -eq "DGPU_DIRECT_CONNECT_TOGGLE_ON") {
        Write-UiLog "当前已处于【独显直连】模式。"
        return
    }
    Invoke-SwitchRebootMode -TargetMode "DGPU" -Label "独显直连"
})

$window.Add_SourceInitialized({
    $helper = New-Object System.Windows.Interop.WindowInteropHelper($window)
    [MechrevoGpuTool.DwmHelper]::ApplyWarmDarkTitleBar($helper.Handle, $icoPath)
})

$window.Add_ContentRendered({
    Refresh-AllStatus
    Write-UiLog "就绪。已连接本机控制中心服务。"
    if (-not [string]::IsNullOrEmpty($CaptureTo)) {
        Pump-Wpf
        Start-Sleep -Milliseconds 180
        $root = $window.Content
        $w = [int][Math]::Ceiling($root.ActualWidth)
        $h = [int][Math]::Ceiling($root.ActualHeight)
        $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($w, $h, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
        $rtb.Render($root)
        $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
        $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
        $fs = [System.IO.File]::Create($CaptureTo)
        $enc.Save($fs)
        $fs.Close()
        $window.Close()
    }
})

[void]$window.ShowDialog()
