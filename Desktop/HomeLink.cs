using System;
using System.Diagnostics;
using System.IO;
using System.Windows.Forms;

internal static class HomeLink
{
    [STAThread]
    private static int Main(string[] args)
    {
        string folder = AppDomain.CurrentDomain.BaseDirectory;
        string launcher = Path.Combine(folder, "Launcher.ps1");
        try
        {
            if (!File.Exists(launcher))
                throw new FileNotFoundException("请将更新包完整解压到 HomeLink 客户端目录。");
            var start = new ProcessStartInfo
            {
                FileName = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"),
                WorkingDirectory = folder,
                Arguments = "-NoProfile -STA -ExecutionPolicy Bypass -File \"" + launcher + "\"" +
                    (args.Length == 1 && args[0] == "--tray" ? " -Tray" : ""),
                UseShellExecute = false,
                CreateNoWindow = true
            };
            using (var process = Process.Start(start))
            {
                process.WaitForExit();
                return process.ExitCode;
            }
        }
        catch (Exception error)
        {
            MessageBox.Show(error.Message, "HomeLink", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }
}
