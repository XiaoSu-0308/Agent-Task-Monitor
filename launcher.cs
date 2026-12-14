// Agent Task Monitor — 桌面小组件启动器
// 把 widget.ps1 打包进 exe，双击即启动卡片：先清暂停标记，再隐藏窗口拉起 PowerShell。
// 构建：build.cmd（需要 C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe）

using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;

namespace AgentTaskMonitor
{
    internal static class Program
    {
        private const string ResourceName = "WidgetScript";

        [STAThread]
        private static int Main(string[] args)
        {
            try
            {
                string script = EnsureScript();
                ClearPauseMarker();

                var psi = new ProcessStartInfo
                {
                    FileName = "powershell.exe",
                    Arguments = string.Format(
                        "-NoLogo -NoProfile -NonInteractive -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{0}\"",
                        script),
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    WorkingDirectory = Path.GetDirectoryName(script)
                };
                Process.Start(psi);
                return 0;
            }
            catch (Exception ex)
            {
                Log("launcher error: " + ex);
                return 1;
            }
        }

        // 把内嵌的 widget.ps1 同步到 %LOCALAPPDATA%\DshTaskWidget\app\widget.ps1（内容不同才覆盖）
        private static string EnsureScript()
        {
            string dir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "DshTaskWidget", "app");
            Directory.CreateDirectory(dir);
            string target = Path.Combine(dir, "widget.ps1");

            Assembly asm = Assembly.GetExecutingAssembly();
            using (Stream res = asm.GetManifestResourceStream(ResourceName))
            {
                if (res == null)
                {
                    Log("embedded widget.ps1 missing, fallback to project copy");
                    string fallback = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "app", "widget.ps1");
                    if (File.Exists(fallback)) return fallback;
                    throw new FileNotFoundException("widget.ps1 not found (embedded nor next to exe)");
                }

                byte[] bytes;
                using (var ms = new MemoryStream())
                {
                    res.CopyTo(ms);
                    bytes = ms.ToArray();
                }

                if (File.Exists(target) && SameContent(target, bytes)) return target;

                string tmp = target + ".tmp";
                File.WriteAllBytes(tmp, bytes);
                if (File.Exists(target)) File.Delete(target);
                File.Move(tmp, target);
                return target;
            }
        }

        private static bool SameContent(string path, byte[] bytes)
        {
            try
            {
                var info = new FileInfo(path);
                if (info.Length != bytes.Length) return false;
                using (var md5 = MD5.Create())
                {
                    byte[] a = md5.ComputeHash(bytes);
                    byte[] b;
                    using (FileStream fs = File.OpenRead(path)) b = md5.ComputeHash(fs);
                    return BitConverter.ToString(a) == BitConverter.ToString(b);
                }
            }
            catch
            {
                return false;
            }
        }

        private static void ClearPauseMarker()
        {
            string marker = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "DshTaskWidget", "disabled");
            try
            {
                if (File.Exists(marker)) File.Delete(marker);
            }
            catch
            {
            }
        }

        private static void Log(string message)
        {
            try
            {
                string dir = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "DshTaskWidget");
                Directory.CreateDirectory(dir);
                File.AppendAllText(Path.Combine(dir, "launcher.log"),
                    DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + message + Environment.NewLine,
                    Encoding.UTF8);
            }
            catch
            {
            }
        }
    }
}
