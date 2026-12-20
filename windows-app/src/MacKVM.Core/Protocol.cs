using System.Buffers.Binary;

namespace MacKVM.Core;

/// <summary>
/// The MacKVM wire format, shared with the Mac host (mac/Sources/MacKVM/ClientSession.swift)
/// and the web client (client/app.js). All integers are little-endian.
/// </summary>
public static class Wire
{
    public const int ProtocolVersion = 1;
    public const int DefaultPort = 7878;

    // Server -> client
    public const byte Video = 0x01;       // [flags u8: bit0 keyframe][seq u32][timestamp µs f64][AVCC H.264]
    public const byte Audio = 0x02;       // [channels u8][sample rate u32][reserved u32][Int16 PCM interleaved]

    // Client -> server
    public const byte MouseMove = 0x10;   // [x u16][y u16] (0..65535 across the picture)
    public const byte MouseButton = 0x11; // [button u8][down u8][x u16][y u16]
    public const byte Wheel = 0x12;       // [dx i16][dy i16] pixels, browser sign convention
    public const byte Key = 0x13;         // [down u8][flags u8: bit0 repeat][macOS keycode u16]
    public const byte MediaKey = 0x14;    // [down u8][NX_KEYTYPE u8]
    public const byte Ack = 0x20;         // [video sequence u32]

    public static byte[] MouseMoveMessage(ushort x, ushort y)
    {
        var b = new byte[5];
        b[0] = MouseMove;
        BinaryPrimitives.WriteUInt16LittleEndian(b.AsSpan(1), x);
        BinaryPrimitives.WriteUInt16LittleEndian(b.AsSpan(3), y);
        return b;
    }

    public static byte[] MouseButtonMessage(MouseButtonId button, bool down, ushort x, ushort y)
    {
        var b = new byte[7];
        b[0] = MouseButton;
        b[1] = (byte)button;
        b[2] = down ? (byte)1 : (byte)0;
        BinaryPrimitives.WriteUInt16LittleEndian(b.AsSpan(3), x);
        BinaryPrimitives.WriteUInt16LittleEndian(b.AsSpan(5), y);
        return b;
    }

    public static byte[] WheelMessage(short dx, short dy)
    {
        var b = new byte[5];
        b[0] = Wheel;
        BinaryPrimitives.WriteInt16LittleEndian(b.AsSpan(1), dx);
        BinaryPrimitives.WriteInt16LittleEndian(b.AsSpan(3), dy);
        return b;
    }

    public static byte[] KeyMessage(bool down, bool repeat, ushort macKeyCode)
    {
        var b = new byte[5];
        b[0] = Key;
        b[1] = down ? (byte)1 : (byte)0;
        b[2] = repeat ? (byte)1 : (byte)0;
        BinaryPrimitives.WriteUInt16LittleEndian(b.AsSpan(3), macKeyCode);
        return b;
    }

    public static byte[] MediaKeyMessage(bool down, byte nxKey) => new[] { MediaKey, down ? (byte)1 : (byte)0, nxKey };

    public static byte[] AckMessage(uint sequence)
    {
        var b = new byte[5];
        b[0] = Ack;
        BinaryPrimitives.WriteUInt32LittleEndian(b.AsSpan(1), sequence);
        return b;
    }

    public static bool TryParseVideo(byte[] message, out VideoFrame frame)
    {
        frame = default;
        if (message.Length <= 14 || message[0] != Video) return false;
        var span = message.AsSpan();
        frame = new VideoFrame(
            BinaryPrimitives.ReadUInt32LittleEndian(span[2..]),
            (message[1] & 1) == 1,
            BinaryPrimitives.ReadDoubleLittleEndian(span[6..]),
            new ReadOnlyMemory<byte>(message, 14, message.Length - 14));
        return true;
    }

    public static bool TryParseAudio(byte[] message, out AudioChunk chunk)
    {
        chunk = default;
        if (message.Length <= 10 || message[0] != Audio) return false;
        int channels = message[1] == 0 ? 2 : message[1];
        int rate = (int)BinaryPrimitives.ReadUInt32LittleEndian(message.AsSpan(2));
        int length = (message.Length - 10) & ~1;
        chunk = new AudioChunk(channels, rate == 0 ? 48000 : rate, new ReadOnlyMemory<byte>(message, 10, length));
        return true;
    }
}

/// <summary>Mouse buttons in browser (DOM) numbering, which the Mac expects.</summary>
public enum MouseButtonId : byte { Left = 0, Middle = 1, Right = 2, Back = 3, Forward = 4 }

public readonly record struct VideoFrame(uint Sequence, bool IsKeyframe, double TimestampMicros, ReadOnlyMemory<byte> Data);

public readonly record struct AudioChunk(int Channels, int SampleRate, ReadOnlyMemory<byte> Pcm);

public sealed record VideoConfig(string Codec, int Width, int Height, byte[] AvcC);

public sealed record StreamInfo(int Width, int Height, int Fps, string Source, bool Audio, bool Injecting);

/// <summary>What the laptop tells the Mac about its screen.</summary>
public sealed record ClientScreen(int PixelWidth, int PixelHeight, double Scale);
