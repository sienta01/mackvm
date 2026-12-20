namespace MacKVM.Core;

/// <summary>The SPS/PPS and NAL length size from an AVCDecoderConfigurationRecord (avcC).</summary>
public sealed class AvcConfig
{
    public IReadOnlyList<byte[]> Sps { get; }
    public IReadOnlyList<byte[]> Pps { get; }
    public int NalLengthSize { get; }

    private AvcConfig(List<byte[]> sps, List<byte[]> pps, int nalLengthSize)
    {
        Sps = sps;
        Pps = pps;
        NalLengthSize = nalLengthSize;
    }

    public static AvcConfig Parse(ReadOnlySpan<byte> avcC)
    {
        if (avcC.Length < 7 || avcC[0] != 1) throw new FormatException("Not an avcC record");
        int nalLengthSize = (avcC[4] & 0x03) + 1;
        int pos = 5;
        var sps = ReadSets(avcC, ref pos, avcC[pos++] & 0x1F);
        if (pos >= avcC.Length) throw new FormatException("avcC has no PPS count");
        var pps = ReadSets(avcC, ref pos, avcC[pos++]);
        if (sps.Count == 0 || pps.Count == 0) throw new FormatException("avcC lacks SPS or PPS");
        return new AvcConfig(sps, pps, nalLengthSize);
    }

    private static List<byte[]> ReadSets(ReadOnlySpan<byte> data, ref int pos, int count)
    {
        var sets = new List<byte[]>(count);
        for (int i = 0; i < count; i++)
        {
            if (pos + 2 > data.Length) throw new FormatException("Truncated avcC");
            int length = data[pos] << 8 | data[pos + 1];
            pos += 2;
            if (pos + length > data.Length) throw new FormatException("Truncated avcC");
            sets.Add(data.Slice(pos, length).ToArray());
            pos += length;
        }
        return sets;
    }
}

/// <summary>
/// Converts the length-prefixed (AVCC) H.264 the Mac sends into the start-code (Annex B)
/// form Windows' Media Foundation decoder expects.
/// </summary>
public static class AnnexB
{
    private static readonly byte[] StartCode = { 0, 0, 0, 1 };

    /// <param name="parameterSets">Pass the config for keyframes, so SPS/PPS precede the IDR picture.</param>
    public static byte[] FromAvcc(ReadOnlySpan<byte> avcc, int nalLengthSize, AvcConfig? parameterSets)
    {
        int size = 0;
        if (parameterSets != null)
        {
            foreach (var s in parameterSets.Sps) size += 4 + s.Length;
            foreach (var p in parameterSets.Pps) size += 4 + p.Length;
        }
        // Each NAL keeps its length; the 4-byte start code replaces a 1..4-byte length field.
        int pos = 0;
        while (pos + nalLengthSize <= avcc.Length)
        {
            int length = ReadLength(avcc, pos, nalLengthSize);
            pos += nalLengthSize;
            if (length < 0 || pos + length > avcc.Length) throw new FormatException("Truncated AVCC NAL unit");
            size += 4 + length;
            pos += length;
        }

        var output = new byte[size];
        int o = 0;
        if (parameterSets != null)
        {
            foreach (var s in parameterSets.Sps) o = Append(output, o, s);
            foreach (var p in parameterSets.Pps) o = Append(output, o, p);
        }
        pos = 0;
        while (pos + nalLengthSize <= avcc.Length)
        {
            int length = ReadLength(avcc, pos, nalLengthSize);
            pos += nalLengthSize;
            StartCode.CopyTo(output, o);
            o += 4;
            avcc.Slice(pos, length).CopyTo(output.AsSpan(o));
            o += length;
            pos += length;
        }
        return output;
    }

    /// <summary>NAL unit types in an Annex B stream (5 = IDR, 7 = SPS, 8 = PPS, 1 = other slice).</summary>
    public static List<int> NalTypes(ReadOnlySpan<byte> annexB)
    {
        var types = new List<int>();
        for (int i = 0; i + 4 < annexB.Length; i++)
        {
            if (annexB[i] == 0 && annexB[i + 1] == 0 && annexB[i + 2] == 0 && annexB[i + 3] == 1)
            {
                types.Add(annexB[i + 4] & 0x1F);
                i += 4;
            }
        }
        return types;
    }

    private static int ReadLength(ReadOnlySpan<byte> data, int pos, int size)
    {
        int length = 0;
        for (int i = 0; i < size; i++) length = length << 8 | data[pos + i];
        return length;
    }

    private static int Append(byte[] output, int o, byte[] nal)
    {
        StartCode.CopyTo(output, o);
        nal.CopyTo(output, o + 4);
        return o + 4 + nal.Length;
    }
}
