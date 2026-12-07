using System;
using System.Diagnostics;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Threading;
using System.Windows.Forms;

namespace MechrevoGpuLauncher
{
    internal static class Program
    {
        [DllImport("shell32.dll", SetLastError = true)]
        private static extern int SetCurrentProcessExplicitAppUserModelID([MarshalAs(UnmanagedType.LPWStr)] string AppID);

        private static bool IsAdmin()
        {
            using (var id = WindowsIdentity.GetCurrent())
            {
                var p = new WindowsPrincipal(id);
                return p.IsInRole(WindowsBuiltInRole.Administrator);
            }
        }

        [STAThread]
        private static void Main(string[] args)
        {
            try { SetCurrentProcessExplicitAppUserModelID("Mechrevo.GpuSwitch.Editorial"); } catch { }

            bool noElevate = false;
            string captureTo = "";
            for (int i = 0; i < args.Length; i++)
            {
                if (string.Equals(args[i], "--no-elevate", StringComparison.OrdinalIgnoreCase))
                    noElevate = true;
                else if (string.Equals(args[i], "--capture", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
                    captureTo = args[++i];
            }

            string exePath = Process.GetCurrentProcess().MainModule.FileName;
            string baseDir = Path.GetDirectoryName(exePath);
            string scriptPath = Path.Combine(baseDir, "MechrevoGpuSwitch.ps1");

            if (!File.Exists(scriptPath))
            {
                MessageBox.Show("未找到脚本文件：\n" + scriptPath, "显卡模式切换", MessageBoxButtons.OK, MessageBoxIcon.Error);
                return;
            }

            if (!noElevate && !IsAdmin())
            {
                try
                {
                    var psi = new ProcessStartInfo
                    {
                        FileName = exePath,
                        WorkingDirectory = baseDir,
                        UseShellExecute = true,
                        Verb = "runas"
                    };
                    Process.Start(psi);
                }
                catch
                {
                    MessageBox.Show("需要管理员权限才能释放独显句柄及停启 NVIDIA 服务。", "显卡模式切换", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                }
                return;
            }

            try
            {
                var iss = InitialSessionState.CreateDefault();
                using (var rs = RunspaceFactory.CreateRunspace(iss))
                {
                    rs.ApartmentState = ApartmentState.STA;
                    rs.ThreadOptions = PSThreadOptions.UseCurrentThread;
                    rs.Open();

                    using (var ps = PowerShell.Create())
                    {
                        ps.Runspace = rs;
                        ps.AddCommand("Set-ExecutionPolicy")
                          .AddParameter("Scope", "Process")
                          .AddParameter("ExecutionPolicy", "Bypass")
                          .AddParameter("Force");
                        ps.Invoke();
                        ps.Commands.Clear();

                        ps.AddCommand(scriptPath);
                        ps.AddParameter("NoElevate", true);
                        if (!string.IsNullOrEmpty(captureTo))
                            ps.AddParameter("CaptureTo", captureTo);

                        ps.Invoke();

                        if (ps.HadErrors && ps.Streams.Error.Count > 0)
                        {
                            string errMsg = "";
                            foreach (var e in ps.Streams.Error) errMsg += e.ToString() + "\n";
                            if (!string.IsNullOrEmpty(errMsg.Trim()))
                                MessageBox.Show(errMsg, "显卡模式切换 - 运行错误", MessageBoxButtons.OK, MessageBoxIcon.Error);
                        }
                    }
                }
            }
            catch (Exception ex)
            {
                MessageBox.Show(ex.ToString(), "显卡模式切换 - 启动异常", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
        }
    }
}
