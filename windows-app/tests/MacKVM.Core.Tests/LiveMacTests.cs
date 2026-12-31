using System.Collections.Concurrent;
using System.Diagnostics;
using MacKVM.Core;
using Xunit.Abstractions;

namespace MacKVM.Core.Tests;

/// <summary>
/// Runs against a real MacKVM host when MACKVM_TEST_PORT is set, e.g.
///   mac/.build/debug/MacKVM --test-pattern --no-inject --no-ui --port 7979
///   MACKVM_TEST_PORT=7979 dotnet test
/// Without it these tests return immediately.
/// </summary>
public class LiveMacTests(ITestOutputHelper output)
{
    private static int? Port => int.TryParse(Environment.GetEnvironmentVariable("MACKVM_TEST_PORT"), out var p) ? p : null;

    [Fact]
    public async Task FindsTheMacAndStreamsDecodableH264()
    {
        if (Port is not { } port) return;

        using var discovery = new MacDiscovery(port);
        var mac = await discovery.FindAsync(TimeSpan.FromSeconds(3), new[] { "127.0.0.1" });
        Assert.NotNull(mac);
        output.WriteLine($"Found {mac!.Name} at {mac.Address}:{mac.Port} via {mac.Via} (code required: {mac.CodeRequired})");

        await using var client = new KvmClient();
        var welcome = new TaskCompletionSource<string>();
        var config = new TaskCompletionSource<VideoConfig>();
        var frames = new ConcurrentQueue<VideoFrame>();
        string? error = null;
        client.Welcome += name => welcome.TrySetResult(name);
        client.VideoConfigReceived += c => config.TrySetResult(c);
        client.VideoFrameReceived += f => frames.Enqueue(f);
        client.ErrorReceived += (reason, message) => error = $"{reason}: {message}";

        await client.ConnectAsync(mac.WebSocketUri, null, new ClientScreen(1920, 1080, 1), "Windows app live test", mac.Via);
        Assert.Equal(mac.Name, await welcome.Task.WaitAsync(TimeSpan.FromSeconds(5)));
        var cfg = await config.Task.WaitAsync(TimeSpan.FromSeconds(5));
        output.WriteLine($"Video: {cfg.Codec} {cfg.Width}x{cfg.Height}");

        var clock = Stopwatch.StartNew();
        while (frames.Count < 60 && clock.Elapsed < TimeSpan.FromSeconds(5)) await Task.Delay(50);
        Assert.Null(error);
        Assert.True(frames.Count >= 30, $"only {frames.Count} frames in {clock.Elapsed.TotalSeconds:F1} s");
        output.WriteLine($"{frames.Count / clock.Elapsed.TotalSeconds:F1} fps received, RTT {client.RoundTripMs:F2} ms");

        // Everything the Windows decoder will be fed must be valid Annex B: SPS, PPS, IDR first.
        var avc = AvcConfig.Parse(cfg.AvcC);
        var all = frames.ToArray();
        Assert.True(all[0].IsKeyframe);
        var first = AnnexB.FromAvcc(all[0].Data.Span, avc.NalLengthSize, avc);
        var types = AnnexB.NalTypes(first);
        Assert.Equal(7, types[0]);
        Assert.Equal(8, types[1]);
        Assert.Contains(5, types);
        foreach (var f in all.Skip(1))
        {
            var nals = AnnexB.NalTypes(AnnexB.FromAvcc(f.Data.Span, avc.NalLengthSize, f.IsKeyframe ? avc : null));
            Assert.Contains(f.IsKeyframe ? 5 : 1, nals);
        }
    }

    [Fact]
    public async Task SendsInputTheMacUnderstands()
    {
        if (Port is not { } port) return;

        await using var client = new KvmClient();
        var streaming = new TaskCompletionSource<StreamInfo>();
        client.Streaming += s => streaming.TrySetResult(s);
        await client.ConnectAsync(new Uri($"ws://127.0.0.1:{port}/ws"), null, new ClientScreen(1280, 800, 1), "Windows app input test");
        var info = await streaming.Task.WaitAsync(TimeSpan.FromSeconds(5));
        output.WriteLine($"Streaming {info.Width}x{info.Height} @ {info.Fps}, injecting: {info.Injecting}");

        client.SendMouseMove(0x8000, 0x4000);
        client.SendMouseButton(MouseButtonId.Left, true, 0x8000, 0x4000);
        client.SendMouseButton(MouseButtonId.Left, false, 0x8000, 0x4000);
        client.SendKey(true, false, 0x28);
        client.SendKey(false, false, 0x28);
        client.SendWheel(0, 120);
        client.ReleaseAll();
        await Task.Delay(1500);
        Assert.True(client.IsOpen);
        Assert.NotNull(client.RoundTripMs);
    }
}
