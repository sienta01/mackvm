using System.Diagnostics;
using MacKVM.Core;

namespace MacKVM.Windows;

/// <summary>
/// Lives in the notification area. Probes for the Mac every 3 seconds and opens the Mac's
/// window by itself when the Mac appears, which happens when the cable is plugged in.
/// </summary>
internal sealed class TrayApp : ApplicationContext
{
    private readonly ClientSettings settings;
    private readonly string settingsPath;
    private readonly NotifyIcon tray;
    private readonly MacDiscovery discovery = new();
    private readonly System.Windows.Forms.Timer probeTimer = new() { Interval = 3000 };
    private readonly System.Windows.Forms.Timer pollTimer = new() { Interval = 200 };
    private readonly Control invoker = new();
    private readonly RegisteredWaitHandle showWait;
    private ViewerForm? viewer;
    private MacEndpoint? lastSeen;
    private DateTime lastSeenAt = DateTime.MinValue;
    private bool present;

    public TrayApp(ClientSettings settings, string settingsPath, bool background, EventWaitHandle showSignal)
    {
        this.settings = settings;
        this.settingsPath = settingsPath;
        invoker.CreateControl();
        _ = invoker.Handle;

        tray = new NotifyIcon
        {
            Icon = AppIcon.Get(),
            Text = "MacKVM: looking for your Mac",
            Visible = true,
            ContextMenuStrip = new ContextMenuStrip(),
        };
        tray.ContextMenuStrip.Opening += (_, _) => BuildMenu(tray.ContextMenuStrip);
        tray.MouseClick += (_, e) => { if (e.Button == MouseButtons.Left) OpenViewer(); };

        probeTimer.Tick += (_, _) => discovery.SendProbe(settings.KnownAddresses);
        pollTimer.Tick += (_, _) => Poll();
        probeTimer.Start();
        pollTimer.Start();
        discovery.SendProbe(settings.KnownAddresses);

        // A second launch (Start menu, desktop) just opens the window of this one.
        showWait = ThreadPool.RegisterWaitForSingleObject(showSignal, (_, _) =>
        {
            try { invoker.BeginInvoke(OpenViewer); } catch (InvalidOperationException) { }
        }, null, -1, false);

        Startup.Apply(settings.StartWithWindows);
        if (!background) OpenViewer();
    }

    private void Poll()
    {
        var replies = discovery.ReadReplies();
        var now = DateTime.UtcNow;
        if (replies.Count > 0)
        {
            lastSeen = MacDiscovery.SelectBest(replies);
            lastSeenAt = now;
        }
        if (viewer?.IsStreaming == true) lastSeenAt = now;

        bool isPresent = now - lastSeenAt < TimeSpan.FromSeconds(8);
        if (isPresent && !present)
        {
            present = true;
            Log.Info($"Mac connected: {lastSeen?.Name} at {lastSeen?.Address}");
            tray.Text = Truncate($"MacKVM: {lastSeen?.Name ?? "Mac"} connected");
            if (settings.OpenWhenConnected && viewer == null) OpenViewer();
        }
        else if (!isPresent && present)
        {
            present = false;
            Log.Info("Mac disconnected");
            tray.Text = "MacKVM: looking for your Mac";
        }
    }

    private void OpenViewer()
    {
        if (viewer != null && !viewer.IsDisposed)
        {
            viewer.ShowAndActivate();
            return;
        }
        viewer = new ViewerForm(settings, settingsPath);
        viewer.FormClosed += (_, _) => viewer = null;
        viewer.Show();
        viewer.Activate();
        viewer.StartSession(present ? lastSeen : null);
    }

    private void BuildMenu(ContextMenuStrip menu)
    {
        menu.Items.Clear();
        var open = new ToolStripMenuItem("Open MacKVM", null, (_, _) => OpenViewer()) { Font = new Font(menu.Font, FontStyle.Bold) };
        menu.Items.Add(open);
        var status = viewer?.StatusText ?? (present ? $"{lastSeen?.Name ?? "Mac"} is connected by cable" : "Looking for your Mac…");
        menu.Items.Add(new ToolStripMenuItem(status) { Enabled = false });
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(new ToolStripMenuItem("Open when the cable is connected", null, (_, _) =>
        {
            settings.OpenWhenConnected = !settings.OpenWhenConnected;
            settings.Save(settingsPath);
        }) { Checked = settings.OpenWhenConnected });
        menu.Items.Add(new ToolStripMenuItem("Start with Windows", null, (_, _) =>
        {
            settings.StartWithWindows = !settings.StartWithWindows;
            settings.Save(settingsPath);
            Startup.Apply(settings.StartWithWindows);
        }) { Checked = settings.StartWithWindows });
        if (lastSeen is { } mac)
            menu.Items.Add("Open in the browser view", null, (_, _) => BrowserFallback.Open(mac));
        menu.Items.Add("Open log folder", null, (_, _) => Process.Start(new ProcessStartInfo(Log.Folder) { UseShellExecute = true }));
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("Exit MacKVM", null, (_, _) => Exit());
    }

    private void Exit()
    {
        viewer?.Close();
        tray.Visible = false;
        ExitThread();
    }

    private static string Truncate(string text) => text.Length > 63 ? text[..63] : text;

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            showWait.Unregister(null);
            probeTimer.Dispose();
            pollTimer.Dispose();
            discovery.Dispose();
            tray.Dispose();
            invoker.Dispose();
        }
        base.Dispose(disposing);
    }
}
