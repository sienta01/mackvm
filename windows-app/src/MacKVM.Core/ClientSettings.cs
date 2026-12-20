using System.Text.Json;
using System.Text.Json.Serialization;

namespace MacKVM.Core;

/// <summary>The Windows app's preferences, stored as JSON.</summary>
public sealed class ClientSettings
{
    public ModifierLayout Layout { get; set; } = ModifierLayout.Mac;
    public double ScrollSpeed { get; set; } = 1.0;
    public bool Audio { get; set; } = true;
    public bool Clipboard { get; set; } = true;
    public bool Fullscreen { get; set; } = true;
    public bool ShowStatistics { get; set; }
    /// <summary>Open the Mac's window by itself when the cable is plugged in.</summary>
    public bool OpenWhenConnected { get; set; } = true;
    public bool StartWithWindows { get; set; } = true;
    /// <summary>Only needed for connections that are not over a direct cable.</summary>
    public string? AccessCode { get; set; }
    /// <summary>Skip discovery and always use this address (host or host:port).</summary>
    public string? ManualAddress { get; set; }
    public string? LastAddress { get; set; }
    public string? LastHost { get; set; }
    public int LastPort { get; set; } = Wire.DefaultPort;

    [JsonIgnore]
    public IEnumerable<string> KnownAddresses
    {
        get
        {
            if (!string.IsNullOrWhiteSpace(ManualAddress)) yield return ManualAddress.Split(':')[0];
            if (!string.IsNullOrWhiteSpace(LastAddress)) yield return LastAddress;
            if (!string.IsNullOrWhiteSpace(LastHost)) yield return LastHost;
        }
    }

    private static readonly JsonSerializerOptions Options = new()
    {
        WriteIndented = true,
        Converters = { new JsonStringEnumConverter() },
    };

    public static ClientSettings Load(string path)
    {
        try
        {
            if (File.Exists(path))
                return JsonSerializer.Deserialize<ClientSettings>(File.ReadAllText(path), Options) ?? new ClientSettings();
        }
        catch (Exception e) when (e is IOException or JsonException or UnauthorizedAccessException) { }
        return new ClientSettings();
    }

    public void Save(string path)
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            File.WriteAllText(path, JsonSerializer.Serialize(this, Options));
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }
}
