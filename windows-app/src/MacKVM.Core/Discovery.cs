using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;

namespace MacKVM.Core;

/// <summary>This computer's end of the link to the Mac: its address there, and that adapter's index.</summary>
public sealed record LocalLink(IPAddress Address, int Interface)
{
    public override string ToString() => $"{Address} (interface {Interface})";
}

/// <summary>A Mac that answered discovery.</summary>
public sealed record MacEndpoint(string Address, int Port, string Name, string Host, bool CodeRequired)
{
    /// <summary>
    /// Where the answer arrived, or null for an address typed by the user. Connect from here:
    /// several adapters can have a 169.254.x.x address (Tailscale's does while it is offline),
    /// and Windows may otherwise pick one that doesn't lead to the Mac.
    /// </summary>
    public LocalLink? Via { get; init; }

    public Uri WebSocketUri => new($"ws://{(Address.Contains(':') ? $"[{Address}]" : Address)}:{Port}/ws");
    public Uri PageUri => new($"http://{(Address.Contains(':') ? $"[{Address}]" : Address)}:{Port}/");
}

/// <summary>
/// Finds the Mac on a freshly plugged cable without knowing its address: broadcasts
/// "MACKVM-DISCOVER 1" (UDP, port 7878) on every interface, including 169.254.255.255 for a
/// cable with self-assigned addresses, plus unicast to addresses the Mac had before. The Mac
/// answers with a small JSON record, but only to senders on a direct link.
/// </summary>
public sealed class MacDiscovery : IDisposable
{
    private static readonly byte[] Probe = Encoding.ASCII.GetBytes("MACKVM-DISCOVER 1");
    private readonly UdpClient udp;

    public int Port { get; }

    public MacDiscovery(int port = Wire.DefaultPort)
    {
        Port = port;
        udp = new UdpClient(new IPEndPoint(IPAddress.Any, 0)) { EnableBroadcast = true };
        udp.Client.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.PacketInformation, true);
    }

    /// <summary>Sends one round of probes. Never blocks for long.</summary>
    public void SendProbe(IEnumerable<string>? knownAddresses = null)
    {
        foreach (var address in ProbeTargets(knownAddresses))
        {
            try { udp.Send(Probe, Probe.Length, new IPEndPoint(address, Port)); }
            catch (SocketException) { /* interface without a route, etc. */ }
        }
    }

    /// <summary>Answers received so far, without blocking.</summary>
    public List<MacEndpoint> ReadReplies()
    {
        var replies = new List<MacEndpoint>();
        var buffer = new byte[2048];
        while (udp.Available > 0)
        {
            try
            {
                var flags = SocketFlags.None;
                EndPoint from = new IPEndPoint(IPAddress.Any, 0);
                int count = udp.Client.ReceiveMessageFrom(buffer, 0, buffer.Length, ref flags, ref from, out var arrival);
                if (ParseReply(buffer[..count], ((IPEndPoint)from).Address) is { } mac)
                    replies.Add(mac with { Via = new LocalLink(arrival.Address, arrival.Interface) });
            }
            catch (SocketException) { break; }
        }
        return replies;
    }

    /// <summary>Probes until a Mac answers or the timeout passes.</summary>
    public async Task<MacEndpoint?> FindAsync(TimeSpan timeout, IEnumerable<string>? knownAddresses = null, CancellationToken ct = default)
    {
        var known = knownAddresses?.ToList();
        var deadline = DateTime.UtcNow + timeout;
        var nextSend = DateTime.MinValue;
        while (DateTime.UtcNow < deadline && !ct.IsCancellationRequested)
        {
            if (DateTime.UtcNow >= nextSend)
            {
                SendProbe(known);
                nextSend = DateTime.UtcNow.AddMilliseconds(600);
            }
            var replies = ReadReplies();
            if (replies.Count > 0)
            {
                await Task.Delay(150, ct).ConfigureAwait(false); // answers from other interfaces
                replies.AddRange(ReadReplies());
                return SelectBest(replies);
            }
            try { await Task.Delay(40, ct).ConfigureAwait(false); } catch (TaskCanceledException) { break; }
        }
        return null;
    }

    public static MacEndpoint? ParseReply(byte[] data, IPAddress from)
    {
        try
        {
            using var doc = JsonDocument.Parse(data);
            var root = doc.RootElement;
            if (!root.TryGetProperty("service", out var service) || service.GetString() != "mackvm") return null;
            var address = from.IsIPv4MappedToIPv6 ? from.MapToIPv4() : from;
            return new MacEndpoint(
                address.ToString(),
                root.TryGetProperty("port", out var port) && port.TryGetInt32(out var p) ? p : Wire.DefaultPort,
                root.TryGetProperty("name", out var name) ? name.GetString() ?? "Mac" : "Mac",
                root.TryGetProperty("host", out var host) ? host.GetString() ?? "" : "",
                root.TryGetProperty("codeRequired", out var code) && code.ValueKind == JsonValueKind.True);
        }
        catch (JsonException)
        {
            return null;
        }
    }

    /// <summary>Prefers a direct cable (169.254.x.x) when the Mac answers on several networks.</summary>
    public static MacEndpoint SelectBest(IReadOnlyList<MacEndpoint> replies) =>
        replies.FirstOrDefault(r => r.Address.StartsWith("169.254.", StringComparison.Ordinal)) ?? replies[0];

    /// <summary>255.255.255.255, every IPv4 interface's directed broadcast, and known addresses.</summary>
    public static List<IPAddress> ProbeTargets(IEnumerable<string>? knownAddresses)
    {
        var targets = new List<IPAddress> { IPAddress.Broadcast };
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (nic.OperationalStatus != OperationalStatus.Up || nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
            IPInterfaceProperties props;
            try { props = nic.GetIPProperties(); } catch (NetworkInformationException) { continue; }
            foreach (var ua in props.UnicastAddresses)
            {
                if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                IPAddress? mask = null;
                try { mask = ua.IPv4Mask; } catch (PlatformNotSupportedException) { } catch (NotImplementedException) { }
                if (mask == null || mask.Equals(IPAddress.Any)) continue;
                var a = ua.Address.GetAddressBytes();
                var m = mask.GetAddressBytes();
                var b = new byte[4];
                for (int i = 0; i < 4; i++) b[i] = (byte)(a[i] | ~m[i]);
                targets.Add(new IPAddress(b));
            }
        }
        foreach (var known in knownAddresses ?? Enumerable.Empty<string>())
        {
            if (string.IsNullOrWhiteSpace(known)) continue;
            if (IPAddress.TryParse(known, out var ip))
            {
                targets.Add(ip);
            }
            else
            {
                // A Bonjour name such as macmini.local; don't let a slow lookup stall discovery.
                try
                {
                    var lookup = Dns.GetHostAddressesAsync(known);
                    if (lookup.Wait(700)) targets.AddRange(lookup.Result.Where(x => x.AddressFamily == AddressFamily.InterNetwork));
                }
                catch (AggregateException) { }
                catch (SocketException) { }
            }
        }
        return targets.Distinct().ToList();
    }

    /// <summary>The adapters with a self-assigned address, for the log.</summary>
    public static string SelfAssignedAdapters()
    {
        var found = new List<string>();
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (nic.OperationalStatus != OperationalStatus.Up) continue;
            try
            {
                foreach (var ua in nic.GetIPProperties().UnicastAddresses)
                    if (ua.Address.AddressFamily == AddressFamily.InterNetwork && ua.Address.ToString().StartsWith("169.254.", StringComparison.Ordinal))
                        found.Add($"{nic.Name} {ua.Address}");
            }
            catch (NetworkInformationException) { }
        }
        return found.Count == 0 ? "none" : string.Join(", ", found);
    }

    public void Dispose() => udp.Dispose();
}
