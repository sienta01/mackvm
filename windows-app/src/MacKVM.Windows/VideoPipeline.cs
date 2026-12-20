using System.Collections.Concurrent;
using MacKVM.Core;
using Vortice.MediaFoundation;

namespace MacKVM.Windows;

/// <summary>
/// Decodes and shows video on its own thread, so neither the network nor the window waits
/// for the GPU. Frames are decoded in order (H.264 needs every one), but when several are
/// queued only the newest is shown.
/// </summary>
internal sealed class VideoPipeline : IDisposable
{
    private abstract record Work;
    private sealed record ConfigWork(VideoConfig Config) : Work;
    private sealed record FrameWork(VideoFrame Frame) : Work;
    private sealed record ResizeWork(int Width, int Height) : Work;

    /// <summary>
    /// The first picture of a video stream is on screen. Raised again for every new stream
    /// (each connection or reconnection sends a new configuration), so the window can take
    /// down its status screen after a reconnect.
    /// </summary>
    public event Action? FirstPicture;
    /// <summary>The decoder was rebuilt and needs a keyframe.</summary>
    public event Action? KeyframeNeeded;
    /// <summary>Native video can't work on this PC (message for the user).</summary>
    public event Action<string>? Failed;

    public int PicturesShown => Volatile.Read(ref picturesShown);
    public string Description { get; private set; } = "starting";

    private readonly BlockingCollection<Work> queue = new();
    private readonly Thread thread;
    private readonly IntPtr hwnd;
    private readonly int initialWidth, initialHeight;
    private D3DPresenter? presenter;
    private MfH264Decoder? decoder;
    private VideoConfig? config;
    private AvcConfig? avc;
    private bool waitingForKeyframe = true;
    private bool shownFirst;
    private int picturesShown;
    private readonly Queue<DateTime> recentFailures = new();
    private bool givenUp;

    public VideoPipeline(IntPtr hwnd, int width, int height)
    {
        this.hwnd = hwnd;
        initialWidth = width;
        initialHeight = height;
        thread = new Thread(Run) { Name = "MacKVM video", IsBackground = true, Priority = ThreadPriority.AboveNormal };
        thread.Start();
    }

    public void Configure(VideoConfig config) => Add(new ConfigWork(config));
    public void Enqueue(VideoFrame frame) => Add(new FrameWork(frame));
    public void Resize(int width, int height) => Add(new ResizeWork(width, height));

    private void Add(Work work)
    {
        if (!queue.IsAddingCompleted) queue.TryAdd(work);
    }

    private void Run()
    {
        try
        {
            presenter = new D3DPresenter(hwnd, initialWidth, initialHeight);
            presenter.Clear();
        }
        catch (Exception e)
        {
            Log.Error("Direct3D could not start", e);
            Failed?.Invoke($"Direct3D 11 could not start ({e.Message}).");
            return;
        }

        foreach (var work in queue.GetConsumingEnumerable())
        {
            if (givenUp) continue;
            try
            {
                switch (work)
                {
                    case ConfigWork c:
                        StartDecoder(c.Config);
                        break;
                    case FrameWork f:
                        Decode(f.Frame);
                        break;
                    case ResizeWork r:
                        presenter.Resize(r.Width, r.Height);
                        presenter.Clear();
                        KeyframeNeeded?.Invoke();  // the Mac resends the current picture
                        break;
                }
            }
            catch (Exception e)
            {
                OnFailure(e);
            }
        }

        decoder?.Dispose();
        presenter.Dispose();
    }

    private void StartDecoder(VideoConfig newConfig)
    {
        decoder?.Dispose();
        decoder = null;
        presenter!.ClearInputViews();
        config = newConfig;
        avc = AvcConfig.Parse(newConfig.AvcC);
        presenter.SetVideoSize(newConfig.Width, newConfig.Height);
        decoder = new MfH264Decoder(presenter.DeviceManager, newConfig.Width, newConfig.Height);
        Description = $"{newConfig.Codec} {newConfig.Width}x{newConfig.Height}, {(decoder.UsesGpu ? "GPU" : "software")} decoding on {presenter.AdapterName}";
        waitingForKeyframe = true;
        shownFirst = false;
    }

    private void Decode(VideoFrame frame)
    {
        if (decoder == null || avc == null) return;
        if (waitingForKeyframe && !frame.IsKeyframe) return;
        if (frame.IsKeyframe) waitingForKeyframe = false;

        var annexB = AnnexB.FromAvcc(frame.Data.Span, avc.NalLengthSize, frame.IsKeyframe ? avc : null);
        var pictures = decoder.Decode(annexB, (long)(frame.TimestampMicros * 10));
        try
        {
            // More frames already waiting: skip showing this one, the next is newer.
            bool behind = queue.Count > 0;
            for (int i = 0; i < pictures.Count; i++)
            {
                if (i == pictures.Count - 1 && !behind) Show(pictures[i]);
            }
        }
        finally
        {
            foreach (var picture in pictures) picture.Dispose();
        }
        if (recentFailures.Count > 0 && frame.IsKeyframe) recentFailures.Clear();
    }

    private void Show(IMFSample picture)
    {
        if (MfH264Decoder.TryGetTexture(picture, out var texture, out var slice))
        {
            using (texture) presenter!.Present(texture!, slice);
        }
        else
        {
            using var buffer = picture.GetBufferByIndex(0);
            using var buffer2D = buffer.QueryInterfaceOrNull<IMF2DBuffer>();
            if (buffer2D != null)
            {
                buffer2D.Lock2D(out var scanline0, out var pitch);
                try { presenter!.PresentNv12(scanline0, pitch, decoder!.SurfaceWidth, decoder.SurfaceHeight); }
                finally { buffer2D.Unlock2D(); }
            }
            else
            {
                buffer.Lock(out var data, out _, out _);
                try { presenter!.PresentNv12(data, decoder!.SurfaceWidth, decoder.SurfaceWidth, decoder.SurfaceHeight); }
                finally { buffer.Unlock(); }
            }
        }
        Interlocked.Increment(ref picturesShown);
        if (!shownFirst)
        {
            shownFirst = true;
            FirstPicture?.Invoke();
        }
    }

    private void OnFailure(Exception e)
    {
        Log.Error("Video pipeline", e);
        var now = DateTime.UtcNow;
        recentFailures.Enqueue(now);
        while (recentFailures.Count > 0 && now - recentFailures.Peek() > TimeSpan.FromSeconds(15)) recentFailures.Dequeue();
        if (recentFailures.Count >= 5)
        {
            givenUp = true;
            Failed?.Invoke($"Windows could not decode the Mac's video ({e.Message}).");
            return;
        }
        // Start over with a fresh decoder and a fresh keyframe.
        try
        {
            if (config != null) StartDecoder(config);
        }
        catch (Exception again)
        {
            Log.Error("Decoder restart failed", again);
        }
        KeyframeNeeded?.Invoke();
    }

    public void Dispose()
    {
        queue.CompleteAdding();
        thread.Join(TimeSpan.FromSeconds(2));
    }
}
