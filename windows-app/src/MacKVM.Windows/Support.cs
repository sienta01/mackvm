using System.Diagnostics;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using MacKVM.Core;
using Microsoft.Win32;

namespace MacKVM.Windows;

/// <summary>Log file at %LOCALAPPDATA%\MacKVM\app.log (rotated at 1 MB).</summary>
internal static class Log
{
    private static readonly object Gate = new();
    public static readonly string Folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "MacKVM");
    public static readonly string FilePath = Path.Combine(Folder, "app.log");

    static Log()
    {
        try
        {
            Directory.CreateDirectory(Folder);
            var info = new FileInfo(FilePath);
            if (info.Exists && info.Length > 1_000_000) File.Move(FilePath, FilePath + ".1", overwrite: true);
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    public static void Info(string message) => Write("INFO", message);
    public static void Warn(string message) => Write("WARN", message);
    public static void Error(string message, Exception? e = null) => Write("ERROR", e == null ? message : $"{message}: {e.GetType().Name}: {e.Message} (0x{e.HResult:X8})");

    private static void Write(string level, string message)
    {
        var line = $"{DateTime.Now:yyyy-MM-dd HH:mm:ss.fff} [{level}] {message}{Environment.NewLine}";
        Debug.Write(line);
        lock (Gate)
        {
            try { File.AppendAllText(FilePath, line); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        }
    }
}

internal readonly record struct HookKey(int VirtualKey, int ScanCode, bool Extended, bool Down);

/// <summary>
/// A low-level keyboard hook. While the MacKVM window has the keyboard, keys such as Win,
/// Alt+Tab and Ctrl+Esc are swallowed here and sent to the Mac instead of acting on Windows.
/// The callback runs on the UI thread that installed the hook.
/// </summary>
internal sealed class KeyboardHook : IDisposable
{
    private readonly Func<HookKey, bool> handler;
    private readonly NativeMethods.LowLevelKeyboardProc proc;  // kept alive for the native side
    private IntPtr hook;

    public KeyboardHook(Func<HookKey, bool> handler)
    {
        this.handler = handler;
        proc = Callback;
        hook = NativeMethods.SetWindowsHookEx(NativeMethods.WH_KEYBOARD_LL, proc, NativeMethods.GetModuleHandle(null), 0);
        if (hook == IntPtr.Zero) Log.Warn($"Keyboard hook failed (error {Marshal.GetLastWin32Error()}); Win and Alt+Tab stay with Windows");
    }

    private IntPtr Callback(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode >= 0)
        {
            var data = Marshal.PtrToStructure<NativeMethods.KBDLLHOOKSTRUCT>(lParam);
            int message = (int)wParam;
            bool down = message == NativeMethods.WM_KEYDOWN || message == NativeMethods.WM_SYSKEYDOWN;
            if ((data.flags & NativeMethods.LLKHF_INJECTED) == 0)
            {
                try
                {
                    if (handler(new HookKey(data.vkCode, data.scanCode, (data.flags & NativeMethods.LLKHF_EXTENDED) != 0, down)))
                        return 1;  // the Mac has it; Windows never sees the key
                }
                catch (Exception e)
                {
                    Log.Error("Keyboard hook", e);
                }
            }
        }
        return NativeMethods.CallNextHookEx(hook, nCode, wParam, lParam);
    }

    public void Dispose()
    {
        if (hook != IntPtr.Zero) NativeMethods.UnhookWindowsHookEx(hook);
        hook = IntPtr.Zero;
    }
}

/// <summary>Two-way text clipboard sync with the Mac.</summary>
internal sealed class ClipboardWatcher : NativeWindow, IDisposable
{
    public event Action<string>? Changed;
    private string? lastText;

    public ClipboardWatcher()
    {
        CreateHandle(new CreateParams());
        NativeMethods.AddClipboardFormatListener(Handle);
    }

    /// <summary>Text copied on the Mac.</summary>
    public void SetText(string text)
    {
        if (text.Length == 0 || text == lastText) return;
        lastText = text;
        try { Clipboard.SetText(text); } catch (ExternalException e) { Log.Warn($"Clipboard busy: {e.Message}"); }
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == NativeMethods.WM_CLIPBOARDUPDATE)
        {
            try
            {
                if (Clipboard.ContainsText())
                {
                    var text = Clipboard.GetText();
                    if (text.Length > 0 && text != lastText && text.Length <= 1_000_000)
                    {
                        lastText = text;
                        Changed?.Invoke(text);
                    }
                }
            }
            catch (ExternalException) { }
        }
        base.WndProc(ref m);
    }

    public void Dispose()
    {
        if (Handle != IntPtr.Zero) NativeMethods.RemoveClipboardFormatListener(Handle);
        DestroyHandle();
    }
}

/// <summary>Plays the Mac's audio with a small buffer (WASAPI shared mode).</summary>
internal sealed class AudioPlayer : IDisposable
{
    private readonly object gate = new();
    private NAudio.Wave.WasapiPlayer? output;
    private NAudio.Wave.BufferedWaveProvider? buffer;
    private int rate, channels;
    private bool broken;

    public void Push(AudioChunk chunk)
    {
        lock (gate)
        {
            if (broken) return;
            try
            {
                if (buffer == null || rate != chunk.SampleRate || channels != chunk.Channels) Start(chunk.SampleRate, chunk.Channels);
                // Never let audio fall more than ~150 ms behind the picture.
                int bytesPerSecond = rate * channels * 2;
                if (buffer!.BufferedBytes > bytesPerSecond * 15 / 100) buffer.ClearBuffer();
                buffer.AddSamples(chunk.Pcm.Span);
            }
            catch (Exception e)
            {
                Log.Error("Audio playback stopped", e);
                broken = true;
                StopLocked();
            }
        }
    }

    private void Start(int sampleRate, int channelCount)
    {
        StopLocked();
        rate = sampleRate;
        channels = channelCount;
        buffer = new NAudio.Wave.BufferedWaveProvider(new NAudio.Wave.WaveFormat(rate, 16, channels), TimeSpan.FromSeconds(1))
        {
            DiscardOnBufferOverflow = true,
        };
        // Shared mode follows the default output device; Windows' low-latency path is used when available.
        output = new NAudio.Wave.WasapiPlayerBuilder()
            .WithSharedMode()
            .WithEventSync()
            .WithLatency(30)
            .WithLowLatency(false)
            .WithDefaultDeviceStreamRouting()
            .WithMmcssThreadPriority("Pro Audio")
            .Build();
        output.Init(buffer);
        output.Play();
        Log.Info($"Audio: {sampleRate} Hz, {channelCount} ch on {output.DeviceFriendlyName}, {output.LatencyMilliseconds} ms buffer{(output.LowLatencyActive ? ", low-latency mode" : "")}");
    }

    public void Stop()
    {
        lock (gate) StopLocked();
    }

    private void StopLocked()
    {
        try { output?.Stop(); } catch { }
        output?.Dispose();
        output = null;
        buffer = null;
    }

    public void Dispose() => Stop();
}

/// <summary>Starts MacKVM at Windows login (per user, no administrator rights).</summary>
internal static class Startup
{
    private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string ValueName = "MacKVM";

    public static void Apply(bool enabled)
    {
        try
        {
            using var key = Registry.CurrentUser.CreateSubKey(RunKey, writable: true);
            if (enabled && Environment.ProcessPath is { } exe)
                key.SetValue(ValueName, $"\"{exe}\" --background");
            else
                key.DeleteValue(ValueName, throwOnMissingValue: false);
        }
        catch (Exception e)
        {
            Log.Error("Could not update the login item", e);
        }
    }
}

/// <summary>Opens the Mac's own web client in an Edge app window, the tested fallback.</summary>
internal static class BrowserFallback
{
    public static void Open(MacEndpoint mac)
    {
        var origin = mac.PageUri.GetLeftPart(UriPartial.Authority);
        var profile = Path.Combine(Log.Folder, "Edge");
        var arguments = $"--app={origin}/ --unsafely-treat-insecure-origin-as-secure={origin} --user-data-dir=\"{profile}\" " +
                        "--autoplay-policy=no-user-gesture-required --no-first-run --no-default-browser-check";
        foreach (var browser in new[] { "msedge", "chrome" })
        {
            try
            {
                Process.Start(new ProcessStartInfo(browser, arguments) { UseShellExecute = true });
                Log.Info($"Opened the browser view with {browser} at {origin}");
                return;
            }
            catch (System.ComponentModel.Win32Exception) { }
        }
        MessageBox.Show("Microsoft Edge or Google Chrome is needed for the browser view.", "MacKVM");
    }
}

internal static class AppIcon
{
    private static Icon? icon;

    /// <summary>The icon embedded in MacKVM.exe, or a drawn one.</summary>
    public static Icon Get()
    {
        if (icon != null) return icon;
        try
        {
            if (Environment.ProcessPath is { } exe && Icon.ExtractAssociatedIcon(exe) is { } embedded) return icon = embedded;
        }
        catch (Exception) { }
        using var bitmap = new Bitmap(32, 32);
        using (var g = Graphics.FromImage(bitmap))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.Clear(Color.FromArgb(27, 34, 48));
            using var pen = new Pen(Color.FromArgb(76, 141, 255), 2.5f);
            g.DrawRectangle(pen, 6, 7, 20, 13);
            using var brush = new SolidBrush(Color.FromArgb(76, 141, 255));
            g.FillPolygon(brush, new[] { new Point(3, 23), new Point(29, 23), new Point(27, 26), new Point(5, 26) });
        }
        return icon = Icon.FromHandle(bitmap.GetHicon());
    }
}

/// <summary>Asks for the Mac's access code (only needed off a direct cable).</summary>
internal sealed class CodePrompt : Form
{
    private readonly TextBox box = new() { Width = 220, MaxLength = 12 };

    private CodePrompt(string message)
    {
        Text = "MacKVM";
        Icon = AppIcon.Get();
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = MinimizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        Padding = new Padding(16);
        var layout = new FlowLayoutPanel { FlowDirection = FlowDirection.TopDown, AutoSize = true, Dock = DockStyle.Fill };
        layout.Controls.Add(new Label { Text = message, AutoSize = true, MaximumSize = new Size(360, 0) });
        layout.Controls.Add(box);
        var ok = new Button { Text = "Connect", DialogResult = DialogResult.OK };
        var cancel = new Button { Text = "Cancel", DialogResult = DialogResult.Cancel };
        var buttons = new FlowLayoutPanel { AutoSize = true };
        buttons.Controls.Add(ok);
        buttons.Controls.Add(cancel);
        layout.Controls.Add(buttons);
        Controls.Add(layout);
        AcceptButton = ok;
        CancelButton = cancel;
    }

    public static string? Ask(IWin32Window? owner, string message)
    {
        using var prompt = new CodePrompt(message);
        return prompt.ShowDialog(owner) == DialogResult.OK && prompt.box.Text.Trim().Length > 0 ? prompt.box.Text.Trim() : null;
    }
}
