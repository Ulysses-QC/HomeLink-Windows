using System;
using System.Drawing;
using System.IO;
using System.Windows.Forms;
using Microsoft.Web.WebView2.WinForms;

// The public site runs its own validation, requests and calculations. Read just the final result.
internal sealed class Meter : Form
{
    private const string SiteUrl = "https://test.ustc.edu.cn/";
    private const string Snapshot = @"(() => {
        if (location.origin !== 'https://test.ustc.edu.cn') return null;
        const row = window.uiData;
        if (row && row.testState === 5) return false;
        if (!row || row.testState !== 4) return null;
        const read = value => /^[0-9]+(\.[0-9]+)?$/.test(String(value)) ? Number(value) : null;
        const ip = String(row.clientIp || '').match(/\b(?:\d{1,3}\.){3}\d{1,3}\b/);
        return { down:read(row.dlStatus), up:read(row.ulStatus),
                 latency:read(row.pingStatus), ip:ip ? ip[0] : '' };
    })()";

    private readonly WebView2 browser = new WebView2();
    private readonly Timer poll = new Timer { Interval = 400 };
    private readonly Timer timeout = new Timer { Interval = 60000 };
    private string result = "CANCEL";

    private Meter(int port)
    {
        Text = "HomeLink  |  USTC · 远端出口测速";
        StartPosition = FormStartPosition.CenterScreen;
        ClientSize = new Size(740, 640);
        MinimumSize = new Size(480, 420);
        AutoScaleMode = AutoScaleMode.Dpi;
        browser.Dock = DockStyle.Fill;
        browser.CreationProperties = new CoreWebView2CreationProperties {
            UserDataFolder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                                          "HomeLinkDesktop", "UstcMeter"),
            IsInPrivateModeEnabled = true,
            AdditionalBrowserArguments = "--proxy-server=socks5://127.0.0.1:" + port + " --disable-quic"
        };
        Controls.Add(browser);
        Shown += Start;
        poll.Tick += ReadResult;
        timeout.Tick += delegate { Finish("TIMEOUT"); };
    }

    private async void Start(object sender, EventArgs args)
    {
        timeout.Start();
        try
        {
            await browser.EnsureCoreWebView2Async(null);
            if (IsDisposed) return;
            var core = browser.CoreWebView2;
            core.Settings.AreHostObjectsAllowed = false;
            core.Settings.IsWebMessageEnabled = false;
            core.Settings.AreDevToolsEnabled = false;
            core.NewWindowRequested += (s, e) => e.Handled = true;
            core.NavigationStarting += (s, e) => {
                if (e.Uri != SiteUrl) e.Cancel = true;
            };
            core.NavigationCompleted += (s, e) => {
                if (IsDisposed) return;
                if (!e.IsSuccess) Finish("LOAD");
                else poll.Start();
            };
            core.ProcessFailed += (s, e) => {
                if (e.ProcessFailedKind.ToString() == "BrowserProcessExited") Finish("RUNTIME");
            };
            core.Navigate(SiteUrl);
        }
        catch { Finish("RUNTIME"); }
    }

    private async void ReadResult(object sender, EventArgs args)
    {
        poll.Stop();
        try
        {
            string json = await browser.ExecuteScriptAsync(Snapshot);
            if (IsDisposed) return;
            if (json == "false")
                Finish("CANCEL");
            else if (json != null && json.StartsWith("{") && json.Length < 400)
                Finish(json);
            else
                poll.Start();
        }
        catch { Finish("LOAD"); }
    }

    private void Finish(string value)
    {
        if (IsDisposed || Disposing) return;
        result = value;
        Close();
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) { poll.Dispose(); timeout.Dispose(); }
        base.Dispose(disposing);
    }

    [STAThread]
    private static void Main(string[] args)
    {
        int port;
        if (args.Length != 1 || !int.TryParse(args[0], out port) || port < 1024 || port > 65535) return;
        try
        {
            Application.EnableVisualStyles();
            using (Meter form = new Meter(port))
            {
                Application.Run(form);
                Console.WriteLine(form.result);
            }
        }
        catch { Console.WriteLine("RUNTIME"); }
    }
}
