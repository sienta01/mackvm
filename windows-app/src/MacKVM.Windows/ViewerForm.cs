using MacKVM.Core;

namespace MacKVM.Windows;

/// <summary>The surface the video is presented on. Opaque so WinForms never paints over it.</summary>
internal sealed class VideoPanel : Control
{
    public event Action<int>? HorizontalWheel;

    public VideoPanel()
    {
        SetStyle(ControlStyles.Opaque | ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.Selectable, true);
        BackColor = Color.Black;
        TabStop = true;
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == NativeMethods.WM_MOUSEHWHEEL)
        {
            HorizontalWheel?.Invoke((short)((long)m.WParam >> 16 & 0xFFFF));
            m.Result = IntPtr.Zero;
            return;
        }
        base.WndProc(ref m);
    }

    protected override bool IsInputKey(Keys keyData) => true;
}

/// <summary>
/// The Mac's screen. Fullscreen by default; while it is the active window the keyboard
/// (including Win, Alt+Tab, Ctrl+Esc) and mouse go to the Mac. Ctrl+Alt+Shift+M opens the
/// menu, Ctrl+Alt+Shift+W goes back to Windows, and Ctrl+Alt+Shift+M from Windows comes back.
/// </summary>
internal sealed class ViewerForm : Form
{
    private const int HotkeyShowId = 0x4D4B;
    private const string ClientName = "Windows · MacKVM app";

    private readonly ClientSettings settings;
    private readonly string settingsPath;
    private readonly VideoPanel video = new() { Dock = DockStyle.Fill };
    private readonly Label overlay;
    private readonly ContextMenuStrip menu = new();
    private readonly AudioPlayer audio = new();
    private readonly System.Windows.Forms.Timer reconnectTimer = new();
    private readonly Cursor blankCursor;
    private readonly Dictionary<int, ushort> keysDown = new();   // physical key id -> Mac keycode sent
    private readonly HashSet<MouseButtonId> buttonsDown = new();

    private VideoPipeline? pipeline;
    private VideoConfig? lastConfig;
    private KeyboardHook? hook;
    private ClipboardWatcher? clipboard;
    private KvmClient? client;
    private MacEndpoint? endpoint;
    private StreamInfo? info;
    private int videoW = 16, videoH = 10;
    private bool streaming, pictureVisible, stopReconnecting, menuOpen, keyboardHasAltGr;
    private double wheelRestX, wheelRestY;
    private string macName = "Mac";

    public bool IsStreaming => streaming;
    public string StatusText { get; private set; } = "Looking for your Mac…";

    public ViewerForm(ClientSettings settings, string settingsPath)
    {
        this.settings = settings;
        this.settingsPath = settingsPath;
        Text = "MacKVM";
        Icon = AppIcon.Get();
        BackColor = Color.Black;
        StartPosition = FormStartPosition.Manual;
        blankCursor = CreateBlankCursor();

        overlay = new Label
        {
            Dock = DockStyle.Fill,
            TextAlign = ContentAlignment.MiddleCenter,
            ForeColor = Color.FromArgb(232, 234, 237),
            BackColor = Color.FromArgb(13, 15, 18),
            Font = new Font("Segoe UI", 15f),
            Text = StatusText,
        };
        overlay.MouseUp += (_, e) => { if (e.Button == MouseButtons.Right) ShowMenu(); };
        Controls.Add(video);
        Controls.Add(overlay);
        overlay.BringToFront();

        menu.Opening += (_, _) => { menuOpen = true; ReleaseAllInput(); RebuildMenu(); };
        menu.Closed += (_, _) => { menuOpen = false; video.Focus(); };

        video.MouseMove += OnVideoMouseMove;
        video.MouseDown += OnVideoMouseDown;
        video.MouseUp += OnVideoMouseUp;
        video.MouseWheel += OnVideoMouseWheel;
        video.HorizontalWheel += OnHorizontalWheel;
        video.Resize += (_, _) => pipeline?.Resize(video.ClientSize.Width, video.ClientSize.Height);

        reconnectTimer.Tick += (_, _) => { reconnectTimer.Stop(); StartSession(null); };
        Deactivate += (_, _) => ReleaseAllInput();
        Activated += (_, _) => video.Focus();
        ApplyWindowMode(Screen.PrimaryScreen ?? Screen.AllScreens[0]);
    }

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        // Ctrl+Alt+Shift+M brings the Mac back from anywhere in Windows.
        if (!NativeMethods.RegisterHotKey(Handle, HotkeyShowId, NativeMethods.MOD_CONTROL | NativeMethods.MOD_ALT | NativeMethods.MOD_SHIFT | NativeMethods.MOD_NOREPEAT, 'M'))
            Log.Warn("Ctrl+Alt+Shift+M is taken by another app");
    }

    protected override void OnLoad(EventArgs e)
    {
        base.OnLoad(e);
        CreatePipeline();
        // Changing the border style (fullscreen <-> window) can recreate the window, and the
        // swap chain belongs to the old one: start the video pipeline over on the new one.
        video.HandleCreated += (_, _) => { if (pipeline != null) CreatePipeline(); };
        hook = new KeyboardHook(OnHookKey);
        clipboard = new ClipboardWatcher();
        clipboard.Changed += text => { if (settings.Clipboard && streaming) client?.SendClipboard(text); };
    }

    private void CreatePipeline()
    {
        pipeline?.Dispose();
        var p = new VideoPipeline(video.Handle, video.ClientSize.Width, video.ClientSize.Height);
        p.FirstPicture += () => Ui(ShowPicture);
        p.KeyframeNeeded += () => client?.RequestKeyframe();
        p.Failed += message => Ui(() => OnVideoFailed(message));
        pipeline = p;
        if (lastConfig != null)
        {
            p.Configure(lastConfig);
            client?.RequestKeyframe();
        }
    }

    // ------------------------------------------------------------------ session

    /// <summary>Find the Mac (unless given) and connect. Retries by itself until it works.</summary>
    public async void StartSession(MacEndpoint? known)
    {
        stopReconnecting = false;
        reconnectTimer.Stop();
        var mac = known ?? await FindMacAsync();
        if (IsDisposed) return;
        if (mac == null)
        {
            ShowStatus("Looking for your Mac…\n\nConnect the USB-C cable and make sure MacKVM is running on the Mac.");
            ScheduleReconnect(2000);
            return;
        }
        await ConnectAsync(mac);
    }

    private async Task<MacEndpoint?> FindMacAsync()
    {
        if (!string.IsNullOrWhiteSpace(settings.ManualAddress))
        {
            var parts = settings.ManualAddress.Trim().Split(':');
            int port = parts.Length > 1 && int.TryParse(parts[1], out var p) ? p : Wire.DefaultPort;
            return new MacEndpoint(parts[0], port, parts[0], parts[0], false);
        }
        using var discovery = new MacDiscovery();
        return await discovery.FindAsync(TimeSpan.FromSeconds(3), settings.KnownAddresses);
    }

    private async Task ConnectAsync(MacEndpoint mac)
    {
        await DisconnectAsync();
        endpoint = mac;
        macName = mac.Name;
        ShowStatus($"Connecting to {mac.Name}…");
        var c = new KvmClient();
        client = c;
        c.Welcome += name => Ui(() => { macName = name; Text = $"{name} · MacKVM"; ShowStatus($"Starting the stream from {name}…"); });
        c.Streaming += s => Ui(() => { info = s; streaming = true; videoW = s.Width; videoH = s.Height; StatusText = $"Connected to {macName}"; });
        c.VideoConfigReceived += cfg => { lastConfig = cfg; pipeline?.Configure(cfg); Ui(() => { videoW = cfg.Width; videoH = cfg.Height; }); };
        c.VideoFrameReceived += frame => pipeline?.Enqueue(frame);
        c.AudioReceived += chunk => { if (settings.Audio) audio.Push(chunk); };
        c.ClipboardReceived += text => Ui(() => { if (settings.Clipboard) clipboard?.SetText(text); });
        c.StatusReceived += (level, message) => Ui(() => { if (level == "error") ShowStatus(message); else Log.Info($"Mac: {message}"); });
        c.ErrorReceived += (reason, message) => Ui(() => OnServerError(reason, message));
        c.Closed += failure => Ui(() => OnClosed(c, failure));
        var from = mac.Via == null ? "" : $" from {mac.Via}; self-assigned adapters: {MacDiscovery.SelfAssignedAdapters()}";
        try
        {
            await c.ConnectAsync(mac.WebSocketUri, settings.AccessCode, CurrentScreen(), ClientName, mac.Via);
            settings.LastAddress = mac.Address;
            settings.LastPort = mac.Port;
            if (!string.IsNullOrEmpty(mac.Host)) settings.LastHost = mac.Host;
            settings.Save(settingsPath);
            Log.Info($"Connected to {mac.Name} at {mac.Address}:{mac.Port}{from}");
        }
        catch (Exception e)
        {
            Log.Error($"Could not connect to {mac.Address}:{mac.Port}{from}", e);
            if (client == c) client = null;
            await c.DisposeAsync();
            ShowStatus($"Could not connect to {mac.Name}. Trying again…");
            ScheduleReconnect(2000);
        }
    }

    private async Task DisconnectAsync()
    {
        var old = client;
        client = null;
        streaming = false;
        keysDown.Clear();
        buttonsDown.Clear();
        audio.Stop();
        if (old != null) await old.DisposeAsync();
    }

    private void OnServerError(string? reason, string message)
    {
        Log.Warn($"Mac refused the session: {reason} {message}");
        if (reason is "code-required" or "wrong-code")
        {
            stopReconnecting = true;
            var code = CodePrompt.Ask(this, message);
            if (code != null)
            {
                settings.AccessCode = code;
                settings.Save(settingsPath);
                if (endpoint != null) _ = ConnectAsync(endpoint);
            }
            else
            {
                ShowStatus(message);
            }
            return;
        }
        // e.g. "Another computer connected to this Mac." Don't fight over the Mac.
        stopReconnecting = true;
        ShowStatus($"{message}\n\nRight-click or press Ctrl+Alt+Shift+M and choose Reconnect.");
    }

    private void OnClosed(KvmClient closed, Exception? failure)
    {
        if (closed != client) return;
        client = null;
        streaming = false;
        ReleaseAllInput();
        audio.Stop();
        if (failure != null) Log.Warn($"Connection closed: {failure.Message}");
        if (stopReconnecting || IsDisposed) return;
        ShowStatus("Connection to the Mac lost. Reconnecting…");
        ScheduleReconnect(1500);
    }

    private void ScheduleReconnect(int milliseconds)
    {
        if (stopReconnecting || IsDisposed) return;
        reconnectTimer.Interval = milliseconds;
        reconnectTimer.Start();
    }

    private void OnVideoFailed(string message)
    {
        Log.Error($"Native video failed: {message}");
        stopReconnecting = true;
        ShowStatus($"{message}\n\nUse the browser view instead (menu: Ctrl+Alt+Shift+M).");
        var target = endpoint;
        if (target != null && MessageBox.Show(this, $"{message}\n\nOpen the Mac in the browser view instead?", "MacKVM",
                MessageBoxButtons.YesNo, MessageBoxIcon.Warning) == DialogResult.Yes)
        {
            _ = DisconnectAsync();
            BrowserFallback.Open(target);
            Close();
        }
    }

    private ClientScreen CurrentScreen()
    {
        var screen = Screen.FromControl(this);
        return new ClientScreen(screen.Bounds.Width, screen.Bounds.Height, Math.Max(1, DeviceDpi / 96.0));
    }

    // ------------------------------------------------------------------ window

    private void ShowStatus(string text)
    {
        StatusText = text.Split('\n')[0];
        overlay.Text = text + "\n\n\nCtrl+Alt+Shift+M: MacKVM menu";
        if (!pictureVisible) return;
        pictureVisible = false;
        overlay.Visible = true;
        overlay.BringToFront();
        video.Cursor = Cursors.Default;
    }

    private void ShowPicture()
    {
        if (pictureVisible) return;
        pictureVisible = true;
        overlay.Visible = false;
        video.Cursor = blankCursor;  // the Mac draws its own cursor into the picture
        video.Focus();
    }

    public void ShowAndActivate()
    {
        if (!Visible) Show();
        if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
        ApplyWindowMode(Screen.FromControl(this));
        Activate();
        BringToFront();
        video.Focus();
    }

    private void BackToWindows()
    {
        ReleaseAllInput();
        WindowState = FormWindowState.Minimized;
    }

    private void ApplyWindowMode(Screen screen)
    {
        if (settings.Fullscreen)
        {
            FormBorderStyle = FormBorderStyle.None;
            WindowState = FormWindowState.Normal;
            Bounds = screen.Bounds;
        }
        else
        {
            FormBorderStyle = FormBorderStyle.Sizable;
            WindowState = FormWindowState.Normal;
            var area = screen.WorkingArea;
            int w = area.Width * 4 / 5, h = area.Height * 4 / 5;
            Bounds = new Rectangle(area.X + (area.Width - w) / 2, area.Y + (area.Height - h) / 2, w, h);
        }
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == NativeMethods.WM_HOTKEY && (int)m.WParam == HotkeyShowId)
        {
            ShowAndActivate();
            return;
        }
        base.WndProc(ref m);
    }

    private void Ui(Action action)
    {
        if (IsDisposed || !IsHandleCreated) return;
        try { BeginInvoke(action); } catch (InvalidOperationException) { }
    }

    // ------------------------------------------------------------------ keyboard

    private bool HasKeyboard =>
        client != null && streaming && !menuOpen && WindowState != FormWindowState.Minimized &&
        NativeMethods.GetForegroundWindow() == Handle;

    private bool IsHeld(params int[] ids) => ids.Any(keysDown.ContainsKey);

    /// <summary>Called by the low-level hook for every key; true means "the Mac took it".</summary>
    private bool OnHookKey(HookKey key)
    {
        if (!HasKeyboard) return false;
        var c = client!;

        // AltGr sends a fake Left Ctrl first; drop it and treat Right Alt as Option.
        if (key.ScanCode == KeyMap.AltGrFakeControl)
        {
            keyboardHasAltGr = true;
            return true;
        }

        bool ctrl = IsHeld(0x1D, 0xE01D), alt = IsHeld(0x38, 0xE038), shift = IsHeld(0x2A, 0x36);
        if (key.Down && ctrl && alt && shift && (key.VirtualKey == 'M' || key.VirtualKey == 'W'))
        {
            ReleaseAllInput();
            if (key.VirtualKey == 'M') BeginInvoke(ShowMenu); else BeginInvoke(BackToWindows);
            return true;
        }

        if (KeyMap.MediaKey(key.VirtualKey) is { } media)
        {
            c.SendMediaKey(key.Down, media);
            return true;
        }

        int id = KeyMap.PhysicalId(key.ScanCode, key.Extended);
        if (key.Down)
        {
            if (KeyMap.FromWindows(key.ScanCode, key.Extended, key.VirtualKey) is not { } mapped) return true;
            var mac = KeyMap.ApplyLayout(mapped, settings.Layout, keyboardHasAltGr);
            bool repeat = keysDown.ContainsKey(id);
            keysDown[id] = mac;
            c.SendKey(true, repeat, mac);
        }
        else if (keysDown.Remove(id, out var mac))
        {
            c.SendKey(false, false, mac);
        }
        return true;  // while the Mac has the keyboard, Windows sees no keys at all
    }

    private void ReleaseAllInput()
    {
        var c = client;
        if (c != null)
        {
            foreach (var mac in keysDown.Values) c.SendKey(false, false, mac);
            c.ReleaseAll();
        }
        keysDown.Clear();
        buttonsDown.Clear();
    }

    private void SendCombo(params ushort[] keys)
    {
        var c = client;
        if (c == null) return;
        foreach (var k in keys) c.SendKey(true, false, k);
        foreach (var k in keys.Reverse()) c.SendKey(false, false, k);
    }

    // ------------------------------------------------------------------ mouse

    private Rectangle PictureRect()
    {
        var size = video.ClientSize;
        double scale = Math.Min((double)size.Width / videoW, (double)size.Height / videoH);
        int w = (int)Math.Round(videoW * scale), h = (int)Math.Round(videoH * scale);
        return new Rectangle((size.Width - w) / 2, (size.Height - h) / 2, Math.Max(1, w), Math.Max(1, h));
    }

    private (ushort, ushort) Normalize(Point p)
    {
        var r = PictureRect();
        double x = Math.Clamp((p.X - r.X + 0.5) / r.Width, 0, 1), y = Math.Clamp((p.Y - r.Y + 0.5) / r.Height, 0, 1);
        return ((ushort)Math.Round(x * 65535), (ushort)Math.Round(y * 65535));
    }

    private static MouseButtonId? ButtonId(MouseButtons b) => b switch
    {
        MouseButtons.Left => MouseButtonId.Left,
        MouseButtons.Right => MouseButtonId.Right,
        MouseButtons.Middle => MouseButtonId.Middle,
        MouseButtons.XButton1 => MouseButtonId.Back,
        MouseButtons.XButton2 => MouseButtonId.Forward,
        _ => null,
    };

    private bool CanSendMouse => client != null && streaming && pictureVisible && !menuOpen;

    private void OnVideoMouseMove(object? sender, MouseEventArgs e)
    {
        if (!CanSendMouse) return;
        var (x, y) = Normalize(e.Location);
        client!.SendMouseMove(x, y);
    }

    private void OnVideoMouseDown(object? sender, MouseEventArgs e)
    {
        video.Focus();
        if (!CanSendMouse || ButtonId(e.Button) is not { } button) return;
        var (x, y) = Normalize(e.Location);
        buttonsDown.Add(button);
        client!.SendMouseButton(button, true, x, y);
    }

    private void OnVideoMouseUp(object? sender, MouseEventArgs e)
    {
        if (client == null || ButtonId(e.Button) is not { } button || !buttonsDown.Remove(button)) return;
        var (x, y) = Normalize(e.Location);
        client.SendMouseButton(button, false, x, y);
    }

    private void OnVideoMouseWheel(object? sender, MouseEventArgs e)
    {
        if (!CanSendMouse) return;
        // 120 per notch; browsers scroll 100 px per notch, which the Mac side is tuned for.
        wheelRestY += -e.Delta * 100.0 / 120 * settings.ScrollSpeed;
        FlushWheel();
    }

    private void OnHorizontalWheel(int delta)
    {
        if (!CanSendMouse) return;
        wheelRestX += delta * 100.0 / 120 * settings.ScrollSpeed;
        FlushWheel();
    }

    private void FlushWheel()
    {
        int dx = (int)Math.Truncate(wheelRestX), dy = (int)Math.Truncate(wheelRestY);
        if (dx == 0 && dy == 0) return;
        wheelRestX -= dx;
        wheelRestY -= dy;
        client!.SendWheel((short)Math.Clamp(dx, short.MinValue, short.MaxValue), (short)Math.Clamp(dy, short.MinValue, short.MaxValue));
    }

    // ------------------------------------------------------------------ menu

    private void ShowMenu()
    {
        if (IsDisposed) return;
        var at = PointToScreen(new Point(ClientSize.Width / 2 - 140, ClientSize.Height / 3));
        menu.Show(at);
    }

    private void RebuildMenu()
    {
        menu.Items.Clear();
        var header = info != null
            ? $"{macName} · {info.Width}×{info.Height} · {info.Fps} fps"
            : StatusText;
        menu.Items.Add(new ToolStripMenuItem(header) { Enabled = false });
        var c = client;
        var stats = $"{pipeline?.Description ?? "video starting"}" + (c?.RoundTripMs is { } rtt ? $" · round trip {rtt:F1} ms" : "");
        menu.Items.Add(new ToolStripMenuItem(stats) { Enabled = false });
        menu.Items.Add(new ToolStripSeparator());

        menu.Items.Add("Back to Windows\tCtrl+Alt+Shift+W", null, (_, _) => BackToWindows());
        menu.Items.Add(new ToolStripMenuItem("Fullscreen", null, (_, _) =>
        {
            settings.Fullscreen = !settings.Fullscreen;
            settings.Save(settingsPath);
            ApplyWindowMode(Screen.FromControl(this));
        }) { Checked = settings.Fullscreen });

        var send = new ToolStripMenuItem("Send to the Mac");
        send.DropDownItems.Add("Force Quit…  ⌘⌥⎋", null, (_, _) => SendCombo(KeyMap.Command, KeyMap.Option, KeyMap.Escape));
        send.DropDownItems.Add("Lock Screen  ⌃⌘Q", null, (_, _) => SendCombo(KeyMap.Control, KeyMap.Command, KeyMap.Q));
        send.DropDownItems.Add("Spotlight  ⌘Space", null, (_, _) => SendCombo(KeyMap.Command, KeyMap.Space));
        send.DropDownItems.Add("Mission Control  ⌃↑", null, (_, _) => SendCombo(KeyMap.Control, KeyMap.UpArrow));
        send.DropDownItems.Add("App Switcher  ⌘⇥", null, (_, _) => SendCombo(KeyMap.Command, KeyMap.Tab));
        send.DropDownItems.Add("Screenshot  ⌘⇧4", null, (_, _) => SendCombo(KeyMap.Command, KeyMap.Shift, KeyMap.Four));
        menu.Items.Add(send);

        var layouts = new ToolStripMenuItem("Modifier keys");
        foreach (var layout in Enum.GetValues<ModifierLayout>())
        {
            layouts.DropDownItems.Add(new ToolStripMenuItem(KeyMap.Describe(layout), null, (_, _) =>
            {
                settings.Layout = layout;
                settings.Save(settingsPath);
            }) { Checked = settings.Layout == layout });
        }
        menu.Items.Add(layouts);

        var scroll = new ToolStripMenuItem("Scroll speed");
        foreach (var speed in new[] { 0.5, 1.0, 1.5, 2.0, 3.0 })
        {
            scroll.DropDownItems.Add(new ToolStripMenuItem($"{speed:0.#}×", null, (_, _) =>
            {
                settings.ScrollSpeed = speed;
                settings.Save(settingsPath);
            }) { Checked = Math.Abs(settings.ScrollSpeed - speed) < 0.01 });
        }
        menu.Items.Add(scroll);

        menu.Items.Add(new ToolStripMenuItem("Play the Mac's audio", null, (_, _) =>
        {
            settings.Audio = !settings.Audio;
            settings.Save(settingsPath);
            if (!settings.Audio) audio.Stop();
        }) { Checked = settings.Audio });
        menu.Items.Add(new ToolStripMenuItem("Sync clipboard (text)", null, (_, _) =>
        {
            settings.Clipboard = !settings.Clipboard;
            settings.Save(settingsPath);
        }) { Checked = settings.Clipboard });
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("Reconnect", null, (_, _) => { stopReconnecting = false; _ = ReconnectAsync(); });
        if (endpoint is { } target)
            menu.Items.Add("Open in the browser view instead", null, (_, _) => { _ = DisconnectAsync(); BrowserFallback.Open(target); Close(); });
        menu.Items.Add("Close MacKVM window", null, (_, _) => Close());
    }

    private async Task ReconnectAsync()
    {
        await DisconnectAsync();
        StartSession(null);
    }

    // ------------------------------------------------------------------ cleanup

    protected override void OnFormClosed(FormClosedEventArgs e)
    {
        stopReconnecting = true;
        reconnectTimer.Stop();
        NativeMethods.UnregisterHotKey(Handle, HotkeyShowId);
        hook?.Dispose();
        clipboard?.Dispose();
        _ = DisconnectAsync();
        pipeline?.Dispose();
        audio.Dispose();
        base.OnFormClosed(e);
    }

    private static Cursor CreateBlankCursor()
    {
        using var bitmap = new Bitmap(16, 16);
        using (var g = Graphics.FromImage(bitmap)) g.Clear(Color.Transparent);
        return new Cursor(bitmap.GetHicon());
    }
}
