using System.Net;
using System.Net.Sockets;
using System.Text;
using MacKVM.Core;

namespace MacKVM.Core.Tests;

public class WireTests
{
    // The same bytes the web client (client/app.js) sends, which the Mac's InputInjector parses.
    [Fact]
    public void EncodesInputMessagesLikeTheWebClient()
    {
        Assert.Equal(new byte[] { 0x10, 0xFF, 0x7F, 0xFF, 0x3F }, Wire.MouseMoveMessage(0x7FFF, 0x3FFF));
        Assert.Equal(new byte[] { 0x11, 2, 1, 0x34, 0x12, 0x78, 0x56 }, Wire.MouseButtonMessage(MouseButtonId.Right, true, 0x1234, 0x5678));
        Assert.Equal(new byte[] { 0x12, 0xFF, 0xFF, 100, 0 }, Wire.WheelMessage(-1, 100));
        Assert.Equal(new byte[] { 0x13, 1, 1, 0x28, 0x00 }, Wire.KeyMessage(true, true, 0x28));
        Assert.Equal(new byte[] { 0x14, 0, 16 }, Wire.MediaKeyMessage(false, 16));
        Assert.Equal(new byte[] { 0x20, 0x04, 0x03, 0x02, 0x01 }, Wire.AckMessage(0x01020304));
    }

    [Fact]
    public void ParsesVideoAndAudioHeaders()
    {
        var video = new byte[14 + 3];
        video[0] = Wire.Video;
        video[1] = 1;
        BitConverter.TryWriteBytes(video.AsSpan(2), 42u);
        BitConverter.TryWriteBytes(video.AsSpan(6), 123456.0);
        video[14] = 9;
        Assert.True(Wire.TryParseVideo(video, out var frame));
        Assert.True(frame.IsKeyframe);
        Assert.Equal(42u, frame.Sequence);
        Assert.Equal(123456.0, frame.TimestampMicros);
        Assert.Equal(3, frame.Data.Length);

        var audio = new byte[10 + 8];
        audio[0] = Wire.Audio;
        audio[1] = 2;
        BitConverter.TryWriteBytes(audio.AsSpan(2), 48000u);
        Assert.True(Wire.TryParseAudio(audio, out var chunk));
        Assert.Equal(48000, chunk.SampleRate);
        Assert.Equal(8, chunk.Pcm.Length);
    }
}

public class H264Tests
{
    private static readonly byte[] Sps = { 0x67, 0x64, 0x0C, 0x28, 0xAC };
    private static readonly byte[] Pps = { 0x68, 0xEE, 0x3C, 0x80 };

    private static byte[] AvcC() =>
        new byte[] { 1, 0x64, 0x0C, 0x28, 0xFF, 0xE1, 0, (byte)Sps.Length }.Concat(Sps)
            .Concat(new byte[] { 1, 0, (byte)Pps.Length }).Concat(Pps).ToArray();

    [Fact]
    public void ParsesAvcConfiguration()
    {
        var config = AvcConfig.Parse(AvcC());
        Assert.Equal(4, config.NalLengthSize);
        Assert.Equal(Sps, config.Sps.Single());
        Assert.Equal(Pps, config.Pps.Single());
    }

    [Fact]
    public void ConvertsLengthPrefixedNalsToStartCodes()
    {
        byte[] idr = { 0x65, 1, 2, 3 }, sei = { 0x06, 9 };
        var avcc = new byte[] { 0, 0, 0, (byte)sei.Length }.Concat(sei).Concat(new byte[] { 0, 0, 0, (byte)idr.Length }).Concat(idr).ToArray();

        var withSets = AnnexB.FromAvcc(avcc, 4, AvcConfig.Parse(AvcC()));
        Assert.Equal(new[] { 7, 8, 6, 5 }, AnnexB.NalTypes(withSets));
        Assert.Equal(4 * 4 + Sps.Length + Pps.Length + sei.Length + idr.Length, withSets.Length);

        var plain = AnnexB.FromAvcc(avcc, 4, null);
        Assert.Equal(new byte[] { 0, 0, 0, 1, 0x06, 9, 0, 0, 0, 1, 0x65, 1, 2, 3 }, plain);
    }

    [Fact]
    public void RejectsTruncatedData()
    {
        Assert.Throws<FormatException>(() => AnnexB.FromAvcc(new byte[] { 0, 0, 0, 9, 1, 2 }, 4, null));
        Assert.Throws<FormatException>(() => AvcConfig.Parse(new byte[] { 1, 2, 3 }));
    }
}

public class KeyMapTests
{
    [Theory]
    [InlineData(0x1E, false, 0x41, 0x00)]  // A
    [InlineData(0x10, false, 0x51, 0x0C)]  // Q (by position: an AZERTY "A" key is still kVK_ANSI_Q)
    [InlineData(0x1C, false, 0x0D, 0x24)]  // Enter
    [InlineData(0x1C, true, 0x0D, 0x4C)]   // Numpad Enter
    [InlineData(0x48, true, 0x26, 0x7E)]   // Up arrow
    [InlineData(0x48, false, 0x68, 0x5B)]  // Numpad 8
    [InlineData(0x5B, true, 0x5B, 0x37)]   // Left Win
    [InlineData(0x38, false, 0x12, 0x3A)]  // Left Alt
    [InlineData(0x56, false, 0xE2, 0x0A)]  // ISO key next to Left Shift
    [InlineData(0x45, false, 0x13, 0x71)]  // Pause (by virtual key) -> F15
    [InlineData(0x37, true, 0x2C, 0x69)]   // Print Screen -> F13
    public void MapsPhysicalKeys(int scan, bool extended, int vk, int expected)
    {
        Assert.Equal((ushort)expected, KeyMap.FromWindows(scan, extended, vk));
    }

    [Fact]
    public void AppliesModifierLayouts()
    {
        Assert.Equal(KeyMap.Command, KeyMap.ApplyLayout(KeyMap.Option, ModifierLayout.Mac));    // Alt -> Command
        Assert.Equal(KeyMap.Option, KeyMap.ApplyLayout(KeyMap.Command, ModifierLayout.Mac));    // Win -> Option
        Assert.Equal(KeyMap.Command, KeyMap.ApplyLayout(KeyMap.Command, ModifierLayout.PC));
        Assert.Equal(KeyMap.Command, KeyMap.ApplyLayout(KeyMap.Control, ModifierLayout.Windows)); // Ctrl -> Command
        Assert.Equal(KeyMap.Control, KeyMap.ApplyLayout(KeyMap.Command, ModifierLayout.Windows));
        Assert.Equal((ushort)0x00, KeyMap.ApplyLayout(0x00, ModifierLayout.Mac));
        // AltGr stays Option even with the Mac layout, so special characters keep working.
        Assert.Equal(KeyMap.RightOption, KeyMap.ApplyLayout(KeyMap.RightOption, ModifierLayout.Mac, rightAltIsAltGr: true));
    }

    [Fact]
    public void MapsMediaKeys()
    {
        Assert.Equal((byte)0, KeyMap.MediaKey(0xAF));
        Assert.Equal((byte)16, KeyMap.MediaKey(0xB3));
        Assert.Null(KeyMap.MediaKey(0x41));
    }
}

public class DiscoveryTests
{
    [Fact]
    public void ParsesTheMacsReply()
    {
        var json = Encoding.UTF8.GetBytes("{\"codeRequired\":false,\"host\":\"macmini.local\",\"name\":\"macmini\",\"port\":7878,\"service\":\"mackvm\",\"version\":1}");
        var mac = MacDiscovery.ParseReply(json, IPAddress.Parse("169.254.88.106"));
        Assert.NotNull(mac);
        Assert.Equal("169.254.88.106", mac!.Address);
        Assert.Equal(7878, mac.Port);
        Assert.Equal("macmini", mac.Name);
        Assert.False(mac.CodeRequired);
        Assert.Equal(new Uri("ws://169.254.88.106:7878/ws"), mac.WebSocketUri);
        Assert.Null(MacDiscovery.ParseReply(Encoding.UTF8.GetBytes("{\"service\":\"other\"}"), IPAddress.Loopback));
        Assert.Null(MacDiscovery.ParseReply(Encoding.UTF8.GetBytes("not json"), IPAddress.Loopback));
    }

    [Fact]
    public void PrefersTheDirectCable()
    {
        var lan = new MacEndpoint("192.168.1.5", 7878, "mac", "", true);
        var cable = new MacEndpoint("169.254.3.4", 7878, "mac", "", false);
        Assert.Same(cable, MacDiscovery.SelectBest(new[] { lan, cable }));
        Assert.Same(lan, MacDiscovery.SelectBest(new[] { lan }));
    }

    [Fact]
    public void ProbesEveryBroadcastAddressAndKnownAddresses()
    {
        var targets = MacDiscovery.ProbeTargets(new[] { "10.1.2.3" });
        Assert.Contains(IPAddress.Broadcast, targets);
        Assert.Contains(IPAddress.Parse("10.1.2.3"), targets);
    }

    [Fact]
    public async Task RemembersWhereTheMacsAnswerArrived()
    {
        using var mac = new UdpClient(new IPEndPoint(IPAddress.Loopback, 0));
        using var discovery = new MacDiscovery(((IPEndPoint)mac.Client.LocalEndPoint!).Port);
        var find = discovery.FindAsync(TimeSpan.FromSeconds(3), new[] { "127.0.0.1" });
        var probe = await mac.ReceiveAsync().WaitAsync(TimeSpan.FromSeconds(3));
        await mac.SendAsync(Encoding.UTF8.GetBytes("{\"service\":\"mackvm\",\"port\":7878}"), probe.RemoteEndPoint);

        var via = (await find)?.Via;
        Assert.NotNull(via);
        Assert.Equal(IPAddress.Loopback, via!.Address);
        Assert.True(via.Interface > 0);
    }

    [Fact]
    public async Task ConnectsFromWhereTheAnswerArrived()
    {
        using var mac = new TcpListener(IPAddress.Loopback, 0);
        mac.Start();
        var uri = new Uri($"ws://127.0.0.1:{((IPEndPoint)mac.LocalEndpoint).Port}/ws");
        var screen = new ClientScreen(1920, 1080, 1);

        // 192.0.2.1 (reserved for documentation) is never an address of this computer.
        await using var elsewhere = new KvmClient();
        await Assert.ThrowsAnyAsync<Exception>(() => elsewhere.ConnectAsync(uri, null, screen, "test", new LocalLink(IPAddress.Parse("192.0.2.1"), 1)));
        Assert.False(mac.Pending());

        using var stop = new CancellationTokenSource();
        await using var client = new KvmClient();
        var loopback = System.Net.NetworkInformation.NetworkInterface.LoopbackInterfaceIndex;
        var connect = client.ConnectAsync(uri, null, screen, "test", new LocalLink(IPAddress.Loopback, loopback), stop.Token);
        using var accepted = await mac.AcceptTcpClientAsync().WaitAsync(TimeSpan.FromSeconds(3));
        Assert.Equal(IPAddress.Loopback, ((IPEndPoint)accepted.Client.RemoteEndPoint!).Address);
        stop.Cancel();
        await Assert.ThrowsAnyAsync<Exception>(() => connect);
    }
}

public class SettingsTests
{
    [Fact]
    public void RoundTripsThroughJson()
    {
        var path = Path.Combine(Path.GetTempPath(), $"mackvm-settings-{Guid.NewGuid():N}.json");
        try
        {
            var s = new ClientSettings { Layout = ModifierLayout.Windows, ScrollSpeed = 1.5, LastAddress = "169.254.1.2" };
            s.Save(path);
            var loaded = ClientSettings.Load(path);
            Assert.Equal(ModifierLayout.Windows, loaded.Layout);
            Assert.Equal(1.5, loaded.ScrollSpeed);
            Assert.Contains("169.254.1.2", loaded.KnownAddresses);
            Assert.Contains("\"Windows\"", File.ReadAllText(path));
        }
        finally
        {
            File.Delete(path);
        }
    }
}
