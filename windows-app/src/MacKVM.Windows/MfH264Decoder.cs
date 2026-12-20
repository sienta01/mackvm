using System.Runtime.InteropServices;
using SharpGen.Runtime;
using Vortice.Direct3D11;
using Vortice.MediaFoundation;

namespace MacKVM.Windows;

/// <summary>
/// Windows' built-in H.264 decoder (Media Foundation), in low-latency mode and, when the
/// driver allows, decoding on the GPU straight into Direct3D 11 textures (DXVA).
/// Synchronous: one access unit in, normally one picture out.
/// </summary>
internal sealed class MfH264Decoder : IDisposable
{
    // Microsoft's H.264 decoder MFT and the attribute keys we use (from the Windows SDK headers).
    private static readonly Guid ClsidH264Decoder = new("62CE7E72-4C71-4d20-B15D-452831A87D9D");
    private static readonly Guid MF_MT_MAJOR_TYPE = new("48eba18e-f8c9-4687-bf11-0a74c9f96a8f");
    private static readonly Guid MF_MT_SUBTYPE = new("f7e34c9a-42e8-4714-b74b-cb29d72c35e5");
    private static readonly Guid MF_MT_FRAME_SIZE = new("1652c33d-d6b2-4012-b834-72030849a37d");
    private static readonly Guid MF_MT_INTERLACE_MODE = new("e2724bb8-e676-4806-b4b2-a8d6efb44ccd");
    private static readonly Guid MF_SA_D3D11_AWARE = new("206b4fc8-fcf9-4c51-afe3-9764369e33a0");
    private static readonly Guid MF_LOW_LATENCY = new("9c27891a-ed7a-40e1-88e8-b22727a024ee");
    private static readonly Guid MFMediaType_Video = new("73646976-0000-0010-8000-00AA00389B71");
    private static readonly Guid MFVideoFormat_H264 = new("34363248-0000-0010-8000-00AA00389B71");
    private static readonly Guid MFVideoFormat_NV12 = new("3231564E-0000-0010-8000-00AA00389B71");
    private const uint MFVideoInterlace_Progressive = 2;

    private const int MF_E_TRANSFORM_NEED_MORE_INPUT = unchecked((int)0xC00D6D72);
    private const int MF_E_TRANSFORM_STREAM_CHANGE = unchecked((int)0xC00D6D61);
    private const int MF_E_NOTACCEPTING = unchecked((int)0xC00D36B5);
    private const int MF_E_NO_MORE_TYPES = unchecked((int)0xC00D36B9);

    private readonly IMFTransform transform;
    private bool providesSamples;
    private int outputBufferSize;

    /// <summary>True when frames come out as GPU textures; false for software decoding.</summary>
    public bool UsesGpu { get; }
    public int SurfaceWidth { get; private set; }
    public int SurfaceHeight { get; private set; }

    public MfH264Decoder(IMFDXGIDeviceManager? deviceManager, int width, int height)
    {
        var clsid = ClsidH264Decoder;
        var iid = typeof(IMFTransform).GUID;
        Marshal.ThrowExceptionForHR(NativeMethods.CoCreateInstance(ref clsid, IntPtr.Zero, NativeMethods.CLSCTX_INPROC_SERVER, ref iid, out var pointer));
        transform = new IMFTransform(pointer);

        using (var attributes = transform.Attributes)
        {
            attributes.Set(MF_LOW_LATENCY, 1u).CheckError();
            if (deviceManager != null && attributes.GetUInt32(MF_SA_D3D11_AWARE, out var aware).Success && aware != 0)
            {
                try
                {
                    transform.ProcessMessage(TMessageType.MessageSetD3DManager, (UIntPtr)(ulong)deviceManager.NativePointer);
                    UsesGpu = true;
                }
                catch (SharpGenException e)
                {
                    Log.Warn($"GPU decoding unavailable (0x{e.HResult:X8}); decoding in software");
                }
            }
        }

        using (var input = MediaFactory.MFCreateMediaType())
        {
            input.Set(MF_MT_MAJOR_TYPE, MFMediaType_Video).CheckError();
            input.Set(MF_MT_SUBTYPE, MFVideoFormat_H264).CheckError();
            MediaFactory.MFSetAttributeSize(input, MF_MT_FRAME_SIZE, (uint)width, (uint)height).CheckError();
            input.Set(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive).CheckError();
            transform.SetInputType(0, input, 0);
        }
        SelectNv12Output();
        transform.ProcessMessage(TMessageType.MessageNotifyBeginStreaming, UIntPtr.Zero);
        transform.ProcessMessage(TMessageType.MessageNotifyStartOfStream, UIntPtr.Zero);
        Log.Info($"H.264 decoder ready: {width}x{height}, {(UsesGpu ? "GPU (DXVA)" : "software")}, surfaces {SurfaceWidth}x{SurfaceHeight}");
    }

    private void SelectNv12Output()
    {
        for (int i = 0; ; i++)
        {
            IMFMediaType type;
            try
            {
                type = transform.GetOutputAvailableType(0, i);
            }
            catch (SharpGenException e) when (e.HResult == MF_E_NO_MORE_TYPES)
            {
                throw new InvalidOperationException("The H.264 decoder offers no NV12 output");
            }
            using (type)
            {
                if (type.GetGUID(MF_MT_SUBTYPE) != MFVideoFormat_NV12) continue;
                transform.SetOutputType(0, type, 0);
                ulong size = type.GetUInt64(MF_MT_FRAME_SIZE);
                SurfaceWidth = (int)(size >> 32);
                SurfaceHeight = (int)(size & 0xFFFFFFFF);
                break;
            }
        }
        var info = transform.GetOutputStreamInfo(0);
        providesSamples = (info.Flags & ((int)OutputStreamInfoFlags.OutputStreamProvidesSamples | (int)OutputStreamInfoFlags.OutputStreamCanProvideSamples)) != 0;
        outputBufferSize = Math.Max(info.Size, SurfaceWidth * SurfaceHeight * 3 / 2);
    }

    /// <summary>Feeds one Annex B access unit. Returns the decoded pictures; the caller disposes them.</summary>
    public List<IMFSample> Decode(byte[] annexB, long timestamp100ns)
    {
        var pictures = new List<IMFSample>(1);
        using var buffer = MediaFactory.MFCreateMemoryBuffer(annexB.Length);
        buffer.Lock(out var pointer, out _, out _);
        Marshal.Copy(annexB, 0, pointer, annexB.Length);
        buffer.Unlock();
        buffer.CurrentLength = annexB.Length;
        using var sample = MediaFactory.MFCreateSample();
        sample.AddBuffer(buffer);
        sample.SampleTime = timestamp100ns;
        sample.SampleDuration = 166_667;

        for (int attempt = 0; ; attempt++)
        {
            try
            {
                transform.ProcessInput(0, sample, 0);
                break;
            }
            catch (SharpGenException e) when (e.HResult == MF_E_NOTACCEPTING && attempt < 3)
            {
                Drain(pictures);  // it wants its output collected first
            }
        }
        Drain(pictures);
        return pictures;
    }

    private void Drain(List<IMFSample> pictures)
    {
        while (true)
        {
            IMFSample? ours = null;
            if (!providesSamples)
            {
                ours = MediaFactory.MFCreateSample();
                using var outputBuffer = MediaFactory.MFCreateMemoryBuffer(outputBufferSize);
                ours.AddBuffer(outputBuffer);
            }
            var data = new OutputDataBuffer { StreamID = 0, Sample = ours! };
            var result = transform.ProcessOutput(ProcessOutputFlags.None, 1, ref data, out _);
            data.Events?.Dispose();
            if (result.Code == MF_E_TRANSFORM_NEED_MORE_INPUT)
            {
                ours?.Dispose();
                return;
            }
            if (result.Code == MF_E_TRANSFORM_STREAM_CHANGE)
            {
                ours?.Dispose();
                SelectNv12Output();
                Log.Info($"Decoder output changed: surfaces {SurfaceWidth}x{SurfaceHeight}");
                continue;
            }
            result.CheckError();
            if (data.Sample != null) pictures.Add(data.Sample);
        }
    }

    /// <summary>The GPU texture behind a decoded picture, if it has one.</summary>
    public static bool TryGetTexture(IMFSample picture, out ID3D11Texture2D? texture, out uint arraySlice)
    {
        texture = null;
        arraySlice = 0;
        using var buffer = picture.GetBufferByIndex(0);
        using var dxgi = buffer.QueryInterfaceOrNull<IMFDXGIBuffer>();
        if (dxgi == null) return false;
        texture = new ID3D11Texture2D(dxgi.GetResource(typeof(ID3D11Texture2D).GUID));
        arraySlice = dxgi.SubresourceIndex;
        return true;
    }

    public void Dispose()
    {
        try { transform.ProcessMessage(TMessageType.MessageNotifyEndStreaming, UIntPtr.Zero); } catch (SharpGenException) { }
        transform.Dispose();
    }
}
