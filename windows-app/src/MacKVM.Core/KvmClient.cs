using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;

namespace MacKVM.Core;

/// <summary>
/// One connection to the MacKVM host: sends the hello, receives video/audio/control messages
/// and sends input. Events are raised on a background thread.
/// </summary>
public sealed class KvmClient : IAsyncDisposable
{
    public event Action<string>? Welcome;                  // the Mac's name
    public event Action<StreamInfo>? Streaming;
    public event Action<VideoConfig>? VideoConfigReceived;
    public event Action<VideoFrame>? VideoFrameReceived;
    public event Action<AudioChunk>? AudioReceived;
    public event Action<string>? ClipboardReceived;
    public event Action<string, string>? StatusReceived;    // level, message
    public event Action<string?, string>? ErrorReceived;    // reason ("code-required", ...), message
    public event Action<Exception?>? Closed;

    public double? RoundTripMs { get; private set; }
    public long BytesReceived => Interlocked.Read(ref bytesReceived);
    public bool IsOpen => socket.State == WebSocketState.Open;

    private readonly ClientWebSocket socket = new();
    private readonly Channel<Outgoing> outgoing = Channel.CreateUnbounded<Outgoing>(new UnboundedChannelOptions { SingleReader = true });
    private readonly CancellationTokenSource cts = new();
    private readonly Stopwatch clock = Stopwatch.StartNew();
    private HttpMessageInvoker? invoker;
    private Task? receiveTask, sendTask, pingTask;
    private long bytesReceived;
    private int closedRaised;

    private const SocketOptionName IpUnicastIf = (SocketOptionName)31;  // ws2ipdef.h; not named in .NET

    private readonly record struct Outgoing(byte[] Data, WebSocketMessageType Type);

    /// <param name="via">The adapter to connect from (see <see cref="MacEndpoint.Via"/>); null lets the system choose.</param>
    public async Task ConnectAsync(Uri uri, string? accessCode, ClientScreen screen, string clientName, LocalLink? via = null, CancellationToken ct = default)
    {
        // Our own TCP connect: no proxy for a cable address, and Nagle off for low latency.
        invoker = new HttpMessageInvoker(new SocketsHttpHandler
        {
            UseProxy = false,
            ConnectCallback = (context, token) => ConnectWithNoDelayAsync(context, via, token),
        });
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromSeconds(8));
        await socket.ConnectAsync(uri, invoker, timeout.Token).ConfigureAwait(false);

        sendTask = Task.Run(SendLoopAsync);
        receiveTask = Task.Run(ReceiveLoopAsync);
        pingTask = Task.Run(PingLoopAsync);
        SendJson(new Dictionary<string, object?>
        {
            ["t"] = "hello",
            ["v"] = Wire.ProtocolVersion,
            ["code"] = accessCode ?? "",
            ["width"] = screen.PixelWidth,
            ["height"] = screen.PixelHeight,
            ["scale"] = screen.Scale,
            ["name"] = clientName,
        });
    }

    private static async ValueTask<Stream> ConnectWithNoDelayAsync(SocketsHttpConnectionContext context, LocalLink? via, CancellationToken ct)
    {
        var tcp = via == null
            ? new Socket(SocketType.Stream, ProtocolType.Tcp)
            : new Socket(via.Address.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
        try
        {
            tcp.NoDelay = true;
            if (via != null)
            {
                // The address picks the source, IP_UNICAST_IF the adapter it leaves from.
                if (OperatingSystem.IsWindows())
                    tcp.SetSocketOption(SocketOptionLevel.IP, IpUnicastIf, IPAddress.HostToNetworkOrder(via.Interface));
                tcp.Bind(new IPEndPoint(via.Address, 0));
            }
            await tcp.ConnectAsync(context.DnsEndPoint, ct).ConfigureAwait(false);
            return new NetworkStream(tcp, ownsSocket: true);
        }
        catch
        {
            tcp.Dispose();
            throw;
        }
    }

    // ------------------------------------------------------------------ sending

    public void SendMouseMove(ushort x, ushort y) => Send(Wire.MouseMoveMessage(x, y));
    public void SendMouseButton(MouseButtonId button, bool down, ushort x, ushort y) => Send(Wire.MouseButtonMessage(button, down, x, y));
    public void SendWheel(short dx, short dy) => Send(Wire.WheelMessage(dx, dy));
    public void SendKey(bool down, bool repeat, ushort macKey) => Send(Wire.KeyMessage(down, repeat, macKey));
    public void SendMediaKey(bool down, byte nxKey) => Send(Wire.MediaKeyMessage(down, nxKey));
    public void RequestKeyframe() => SendJson(new Dictionary<string, object?> { ["t"] = "keyframe" });
    public void ReleaseAll() => SendJson(new Dictionary<string, object?> { ["t"] = "release-all" });
    public void SendClipboard(string text) => SendJson(new Dictionary<string, object?> { ["t"] = "clipboard", ["text"] = text });

    private void Send(byte[] data) => outgoing.Writer.TryWrite(new Outgoing(data, WebSocketMessageType.Binary));

    private void SendJson(Dictionary<string, object?> message) =>
        outgoing.Writer.TryWrite(new Outgoing(JsonSerializer.SerializeToUtf8Bytes(message), WebSocketMessageType.Text));

    private async Task SendLoopAsync()
    {
        try
        {
            await foreach (var item in outgoing.Reader.ReadAllAsync(cts.Token).ConfigureAwait(false))
            {
                await socket.SendAsync(item.Data, item.Type, true, cts.Token).ConfigureAwait(false);
            }
        }
        catch (OperationCanceledException) { }
        catch (WebSocketException) { }
        catch (ObjectDisposedException) { }
    }

    private async Task PingLoopAsync()
    {
        try
        {
            while (!cts.IsCancellationRequested)
            {
                await Task.Delay(1000, cts.Token).ConfigureAwait(false);
                SendJson(new Dictionary<string, object?> { ["t"] = "ping", ["ts"] = clock.Elapsed.TotalMilliseconds });
            }
        }
        catch (OperationCanceledException) { }
    }

    // ------------------------------------------------------------------ receiving

    private async Task ReceiveLoopAsync()
    {
        Exception? failure = null;
        var buffer = new byte[1 << 20];
        int count = 0;
        try
        {
            while (!cts.IsCancellationRequested)
            {
                if (count == buffer.Length) Array.Resize(ref buffer, buffer.Length * 2);
                var result = await socket.ReceiveAsync(buffer.AsMemory(count), cts.Token).ConfigureAwait(false);
                if (result.MessageType == WebSocketMessageType.Close) break;
                count += result.Count;
                if (!result.EndOfMessage) continue;
                Interlocked.Add(ref bytesReceived, count);
                if (result.MessageType == WebSocketMessageType.Text)
                    HandleText(Encoding.UTF8.GetString(buffer, 0, count));
                else
                    HandleBinary(buffer.AsSpan(0, count).ToArray());
                count = 0;
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception e)
        {
            failure = e;
        }
        RaiseClosed(failure);
    }

    private void HandleBinary(byte[] message)
    {
        if (message.Length == 0) return;
        if (message[0] == Wire.Video && Wire.TryParseVideo(message, out var frame))
        {
            // Acknowledge on arrival: the Mac pauses encoding when frames pile up unacknowledged.
            Send(Wire.AckMessage(frame.Sequence));
            VideoFrameReceived?.Invoke(frame);
        }
        else if (message[0] == Wire.Audio && Wire.TryParseAudio(message, out var chunk))
        {
            AudioReceived?.Invoke(chunk);
        }
    }

    private void HandleText(string text)
    {
        JsonDocument doc;
        try { doc = JsonDocument.Parse(text); } catch (JsonException) { return; }
        using (doc)
        {
            var m = doc.RootElement;
            string Str(string name) => m.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() ?? "" : "";
            int Int(string name) => m.TryGetProperty(name, out var v) && v.TryGetInt32(out var i) ? i : 0;
            bool Bool(string name) => m.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.True;

            switch (Str("t"))
            {
                case "welcome":
                    Welcome?.Invoke(Str("host") is { Length: > 0 } host ? host : "Mac");
                    break;
                case "streaming":
                    Streaming?.Invoke(new StreamInfo(Int("width"), Int("height"), Int("fps"), Str("source"), Bool("audio"),
                        !m.TryGetProperty("injecting", out var inj) || inj.ValueKind != JsonValueKind.False));
                    break;
                case "video-config":
                    VideoConfigReceived?.Invoke(new VideoConfig(Str("codec"), Int("width"), Int("height"), Convert.FromBase64String(Str("description"))));
                    break;
                case "status":
                    StatusReceived?.Invoke(Str("level"), Str("message"));
                    break;
                case "error":
                    ErrorReceived?.Invoke(Str("reason") is { Length: > 0 } reason ? reason : null, Str("message"));
                    break;
                case "pong":
                    if (m.TryGetProperty("ts", out var ts) && ts.TryGetDouble(out var sent))
                        RoundTripMs = clock.Elapsed.TotalMilliseconds - sent;
                    break;
                case "clipboard":
                    ClipboardReceived?.Invoke(Str("text"));
                    break;
            }
        }
    }

    private void RaiseClosed(Exception? failure)
    {
        if (Interlocked.Exchange(ref closedRaised, 1) == 0) Closed?.Invoke(failure);
    }

    public async ValueTask DisposeAsync()
    {
        cts.Cancel();
        outgoing.Writer.TryComplete();
        try
        {
            if (socket.State == WebSocketState.Open)
            {
                using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(1));
                await socket.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "bye", timeout.Token).ConfigureAwait(false);
            }
        }
        catch { /* already gone */ }
        socket.Dispose();
        foreach (var task in new[] { receiveTask, sendTask, pingTask })
        {
            if (task != null) { try { await task.ConfigureAwait(false); } catch { } }
        }
        invoker?.Dispose();
        cts.Dispose();
        RaiseClosed(null);
    }
}
