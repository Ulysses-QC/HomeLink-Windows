using System;
using System.IO;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows.Forms;

// Keep the worker and network core in a single lifetime group. If Task Scheduler
// ends the launcher, Windows also tears down the temporary TUN process.
static class Launcher {
    [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr CreateJobObject(IntPtr attributes, string name);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool SetInformationJobObject(IntPtr job,int type,IntPtr info,uint length);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool AssignProcessToJobObject(IntPtr job,IntPtr process);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    static IntPtr StartJob() {
        IntPtr job=CreateJobObject(IntPtr.Zero,null);
        if(job==IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
        // JOBOBJECT_EXTENDED_LIMIT_INFORMATION, x64, LimitFlags at offset 16.
        byte[] limits = new byte[144];
        BitConverter.GetBytes(0x2000u).CopyTo(limits,16);
        GCHandle pinned=GCHandle.Alloc(limits,GCHandleType.Pinned);
        try {
            if(!SetInformationJobObject(job,9,pinned.AddrOfPinnedObject(),(uint)limits.Length))
                throw new System.ComponentModel.Win32Exception();
            if(!AssignProcessToJobObject(job,Process.GetCurrentProcess().Handle))
                throw new System.ComponentModel.Win32Exception();
            return job;
        } catch { CloseHandle(job); throw; }
        finally { pinned.Free(); }
    }
    [STAThread]
    static int Main(string[] args) {
        bool worker=args.Length==1 && args[0]=="--worker";
        bool tray=args.Length==1 && args[0]=="--tray";
        try {
            string root=AppDomain.CurrentDomain.BaseDirectory;
            string file=Path.Combine(root,worker ? "Worker.ps1" : "Panel.ps1");
            if(!File.Exists(file)) throw new FileNotFoundException("请先完整解压 HomeLink 文件夹。");
            string shell=Path.Combine(Environment.SystemDirectory,@"WindowsPowerShell\v1.0\powershell.exe");
            var info=new ProcessStartInfo(shell,"-NoLogo -NoProfile -STA -NonInteractive -ExecutionPolicy Bypass -File \""+file+"\"");
            if(tray) info.Arguments+=" -Tray";
            info.UseShellExecute=false;
            info.CreateNoWindow=true;
            info.WorkingDirectory=root;
            info.RedirectStandardError=true;
            // The kernel closes this job handle on exit, including on forced termination.
            if(worker) StartJob();
            using(var child=Process.Start(info)) {
                string error=child.StandardError.ReadToEnd();
                child.WaitForExit();
                if(!worker && child.ExitCode!=0) MessageBox.Show(error.Length>0 ? error : "设置窗口打开失败。","HomeLink");
                return child.ExitCode;
            }
        } catch(Exception ex) {
            if(!worker) MessageBox.Show(ex.Message,"HomeLink");
            return 1;
        }
    }
}
