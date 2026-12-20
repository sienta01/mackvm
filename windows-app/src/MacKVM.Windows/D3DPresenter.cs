using Vortice;
using Vortice.Direct3D;
using Vortice.Direct3D11;
using Vortice.DXGI;
using Vortice.Mathematics;
using Vortice.MediaFoundation;

namespace MacKVM.Windows;

/// <summary>
/// Shows decoded NV12 frames in a window. The GPU's video processor converts NV12 to RGB and
/// scales (letterboxed) in one step straight into a flip-model swap chain, so a frame never
/// leaves video memory. Presenting with sync interval 0 lets a newer frame replace one that
/// is still waiting, which keeps latency to at most one display refresh.
/// </summary>
internal sealed class D3DPresenter : IDisposable
{
    public ID3D11Device Device { get; }
    public IMFDXGIDeviceManager DeviceManager { get; }
    public string AdapterName { get; } = "GPU";

    private readonly ID3D11DeviceContext context;
    private readonly ID3D11VideoDevice videoDevice;
    private readonly ID3D11VideoContext videoContext;
    private readonly IDXGISwapChain1 swapChain;
    private readonly Dictionary<(IntPtr, uint), ID3D11VideoProcessorInputView> inputViews = new();
    private ID3D11VideoProcessorEnumerator? enumerator;
    private ID3D11VideoProcessor? processor;
    private ID3D11Texture2D? upload;
    private int inputW, inputH;   // decoder surface size (may be padded, e.g. 2112 for 2100)
    private int videoW, videoH;   // picture size
    private int outW, outH;       // window size

    public D3DPresenter(IntPtr hwnd, int width, int height)
    {
        outW = Math.Max(1, width);
        outH = Math.Max(1, height);
        var levels = new[] { FeatureLevel.Level_11_1, FeatureLevel.Level_11_0, FeatureLevel.Level_10_1, FeatureLevel.Level_10_0 };
        Device = D3D11.D3D11CreateDevice(DriverType.Hardware, DeviceCreationFlags.VideoSupport | DeviceCreationFlags.BgraSupport, levels);

        // Media Foundation's decoder uses the device from its own threads.
        using (var multithread = Device.QueryInterface<ID3D11Multithread>()) multithread.SetMultithreadProtected(true);
        context = Device.ImmediateContext;
        videoDevice = Device.QueryInterface<ID3D11VideoDevice>();
        videoContext = context.QueryInterface<ID3D11VideoContext>();

        DeviceManager = MediaFactory.MFCreateDXGIDeviceManager();
        DeviceManager.ResetDevice(Device).CheckError();

        using var dxgiDevice = Device.QueryInterface<IDXGIDevice1>();
        dxgiDevice.MaximumFrameLatency = 1;
        using var adapter = dxgiDevice.GetAdapter();
        try { AdapterName = adapter.Description.Description; } catch { }
        using var factory = adapter.GetParent<IDXGIFactory2>();
        var description = new SwapChainDescription1
        {
            Width = (uint)outW,
            Height = (uint)outH,
            Format = Format.B8G8R8A8_UNorm,
            BufferCount = 2,
            BufferUsage = Usage.RenderTargetOutput,
            SampleDescription = new SampleDescription(1, 0),
            Scaling = Scaling.Stretch,
            SwapEffect = SwapEffect.FlipDiscard,
            AlphaMode = AlphaMode.Ignore,
            Flags = SwapChainFlags.None,
        };
        swapChain = factory.CreateSwapChainForHwnd(Device, hwnd, description, null, null);
        factory.MakeWindowAssociation(hwnd, WindowAssociationFlags.IgnoreAltEnter);
        Log.Info($"Direct3D 11 ready on {AdapterName}, feature level {Device.FeatureLevel}");
    }

    public void SetVideoSize(int width, int height)
    {
        if (width == videoW && height == videoH) return;
        videoW = width;
        videoH = height;
        ResetProcessor();
    }

    public void Resize(int width, int height)
    {
        width = Math.Max(1, width);
        height = Math.Max(1, height);
        if (width == outW && height == outH) return;
        ResetProcessor();
        swapChain.ResizeBuffers(2, (uint)width, (uint)height, Format.Unknown, SwapChainFlags.None).CheckError();
        outW = width;
        outH = height;
    }

    /// <summary>Forget views of the previous decoder's surfaces.</summary>
    public void ClearInputViews()
    {
        foreach (var view in inputViews.Values) view.Dispose();
        inputViews.Clear();
    }

    /// <summary>Shows one decoder surface (a slice of the decoder's texture array).</summary>
    public void Present(ID3D11Texture2D texture, uint arraySlice)
    {
        if (videoW == 0 || videoH == 0) return;
        var surface = texture.Description;
        EnsureProcessor((int)surface.Width, (int)surface.Height);

        var key = (texture.NativePointer, arraySlice);
        if (!inputViews.TryGetValue(key, out var input))
        {
            input = videoDevice.CreateVideoProcessorInputView(texture, enumerator!, new VideoProcessorInputViewDescription
            {
                FourCC = 0,
                ViewDimension = VideoProcessorInputViewDimension.Texture2D,
                Texture2D = new Texture2DVideoProcessorInputView { MipSlice = 0, ArraySlice = arraySlice },
            });
            inputViews[key] = input;
        }

        using var backBuffer = swapChain.GetBuffer<ID3D11Texture2D>(0);
        using var output = videoDevice.CreateVideoProcessorOutputView(backBuffer, enumerator!, new VideoProcessorOutputViewDescription
        {
            ViewDimension = VideoProcessorOutputViewDimension.Texture2D,
        });
        videoContext.VideoProcessorSetStreamSourceRect(processor!, 0, true, new RawRect(0, 0, Math.Min(videoW, inputW), Math.Min(videoH, inputH)));
        videoContext.VideoProcessorSetStreamDestRect(processor!, 0, true, Letterbox(videoW, videoH, outW, outH));
        videoContext.VideoProcessorSetOutputTargetRect(processor!, true, new RawRect(0, 0, outW, outH));
        var stream = new VideoProcessorStream { Enable = true, InputSurface = input };
        videoContext.VideoProcessorBlt(processor!, output, 0, 1, new[] { stream }).CheckError();
        swapChain.Present(0, PresentFlags.None).CheckError();
    }

    /// <summary>Software-decoded frames: copy NV12 from system memory, then present.</summary>
    public void PresentNv12(IntPtr data, int pitch, int width, int height)
    {
        if (upload == null || (int)upload.Description.Width != width || (int)upload.Description.Height != height)
        {
            upload?.Dispose();
            ClearInputViews();
            upload = Device.CreateTexture2D(new Texture2DDescription(Format.NV12, (uint)width, (uint)height, 1, 1,
                BindFlags.ShaderResource, ResourceUsage.Dynamic, CpuAccessFlags.Write, 1, 0, ResourceOptionFlags.None));
        }
        var mapped = context.Map(upload, 0, MapMode.WriteDiscard, Vortice.Direct3D11.MapFlags.None);
        try
        {
            unsafe
            {
                byte* src = (byte*)data;
                byte* dst = (byte*)mapped.DataPointer;
                int rowPitch = (int)mapped.RowPitch;
                for (int y = 0; y < height; y++)  // luma
                    Buffer.MemoryCopy(src + (long)y * pitch, dst + (long)y * rowPitch, rowPitch, width);
                byte* srcUv = src + (long)pitch * height;
                byte* dstUv = dst + (long)rowPitch * height;
                for (int y = 0; y < height / 2; y++)  // interleaved chroma
                    Buffer.MemoryCopy(srcUv + (long)y * pitch, dstUv + (long)y * rowPitch, rowPitch, width);
            }
        }
        finally
        {
            context.Unmap(upload, 0);
        }
        Present(upload, 0);
    }

    public void Clear()
    {
        using var backBuffer = swapChain.GetBuffer<ID3D11Texture2D>(0);
        using var target = Device.CreateRenderTargetView(backBuffer);
        context.ClearRenderTargetView(target, new Color4(0f, 0f, 0f, 1f));
        swapChain.Present(0, PresentFlags.None);
    }

    private void EnsureProcessor(int surfaceW, int surfaceH)
    {
        if (processor != null && surfaceW == inputW && surfaceH == inputH) return;
        ResetProcessor();
        inputW = surfaceW;
        inputH = surfaceH;
        enumerator = videoDevice.CreateVideoProcessorEnumerator(new VideoProcessorContentDescription
        {
            InputFrameFormat = VideoFrameFormat.Progressive,
            InputFrameRate = new Rational(60, 1),
            InputWidth = (uint)inputW,
            InputHeight = (uint)inputH,
            OutputFrameRate = new Rational(60, 1),
            OutputWidth = (uint)outW,
            OutputHeight = (uint)outH,
            Usage = VideoUsage.PlaybackNormal,
        });
        processor = videoDevice.CreateVideoProcessor(enumerator, 0);
        videoContext.VideoProcessorSetStreamFrameFormat(processor, 0, VideoFrameFormat.Progressive);
        videoContext.VideoProcessorSetStreamAutoProcessingMode(processor, 0, false);
        // The Mac encodes BT.709 with limited (16-235) range; the window wants full-range RGB.
        videoContext.VideoProcessorSetStreamColorSpace(processor, 0, new VideoProcessorColorSpace { YCbCr_Matrix = 1, Nominal_Range = 1 });
        videoContext.VideoProcessorSetOutputColorSpace(processor, new VideoProcessorColorSpace { RGB_Range = 0, YCbCr_Matrix = 1, Nominal_Range = 2 });
        videoContext.VideoProcessorSetOutputBackgroundColor(processor, false, new VideoColor { Rgba = new VideoColorRgba { R = 0, G = 0, B = 0, A = 1 } });
    }

    private void ResetProcessor()
    {
        ClearInputViews();
        processor?.Dispose();
        enumerator?.Dispose();
        processor = null;
        enumerator = null;
    }

    private static RawRect Letterbox(int videoW, int videoH, int outW, int outH)
    {
        double scale = Math.Min((double)outW / videoW, (double)outH / videoH);
        int w = (int)Math.Round(videoW * scale), h = (int)Math.Round(videoH * scale);
        int x = (outW - w) / 2, y = (outH - h) / 2;
        return new RawRect(x, y, x + w, y + h);
    }

    public void Dispose()
    {
        ResetProcessor();
        upload?.Dispose();
        swapChain.Dispose();
        DeviceManager.Dispose();
        videoContext.Dispose();
        videoDevice.Dispose();
        context.Dispose();
        Device.Dispose();
    }
}
