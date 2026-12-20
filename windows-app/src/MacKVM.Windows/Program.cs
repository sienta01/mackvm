using MacKVM.Core;
using Vortice.MediaFoundation;

namespace MacKVM.Windows;

internal static class Program
{
    /// <summary>
    /// MacKVM for Windows. Runs once per user: starting it again only brings up the window.
    /// <c>--background</c> starts in the notification area (used at login).
    /// </summary>
    [STAThread]
    private static void Main(string[] args)
    {
        bool background = args.Any(a => a.Equals("--background", StringComparison.OrdinalIgnoreCase));
        using var instance = new Mutex(true, @"Local\MacKVM.Windows.Instance", out bool first);
        using var showSignal = new EventWaitHandle(false, EventResetMode.AutoReset, @"Local\MacKVM.Windows.Show");
        if (!first)
        {
            if (!background) showSignal.Set();
            return;
        }

        ApplicationConfiguration.Initialize();
        Application.ThreadException += (_, e) => Log.Error("Unhandled UI error", e.Exception);
        AppDomain.CurrentDomain.UnhandledException += (_, e) => Log.Error("Unhandled error", e.ExceptionObject as Exception);

        Log.Info($"MacKVM for Windows {typeof(Program).Assembly.GetName().Version} starting ({(background ? "at login" : "opened")}), {Environment.OSVersion}");
        try
        {
            MediaFactory.MFStartup(true).CheckError();
        }
        catch (Exception e)
        {
            Log.Error("Media Foundation is not available (Windows N edition without the Media Feature Pack?)", e);
        }

        var settingsPath = Path.Combine(Log.Folder, "settings.json");
        var settings = ClientSettings.Load(settingsPath);
        using (var app = new TrayApp(settings, settingsPath, background, showSignal))
        {
            Application.Run(app);
        }
        try { MediaFactory.MFShutdown(); } catch { }
    }
}
