namespace MacKVM.Core;

/// <summary>How the PC keyboard's Ctrl / Win / Alt become Control / Option / Command.</summary>
public enum ModifierLayout
{
    /// <summary>Alt (next to the space bar) is Command, Win is Option, like a Mac keyboard.</summary>
    Mac,
    /// <summary>Win is Command, Alt is Option, the macOS default for PC keyboards.</summary>
    PC,
    /// <summary>Ctrl is Command (Ctrl+C copies), Win is Control.</summary>
    Windows,
}

/// <summary>
/// Maps physical PC keys to macOS virtual key codes (Carbon kVK_*). Keys are identified by
/// their scan code, which names a position on the keyboard regardless of the Windows layout,
/// so the Mac's own input source decides which character is typed, as with a USB keyboard.
/// </summary>
public static class KeyMap
{
    public const ushort Command = 0x37, RightCommand = 0x36, Option = 0x3A, RightOption = 0x3D;
    public const ushort Control = 0x3B, RightControl = 0x3E, Shift = 0x38, RightShift = 0x3C;
    public const ushort Escape = 0x35, Space = 0x31, Tab = 0x30, UpArrow = 0x7E, Q = 0x0C, Four = 0x15;

    /// <summary>Scan code the system gives the fake Left Ctrl that AltGr sends on international layouts.</summary>
    public const int AltGrFakeControl = 0x21D;

    private const int Extended = 0xE000;

    // Scan code set 1 (what Windows reports), extended keys marked with 0xE000.
    private static readonly Dictionary<int, ushort> ScanToMac = new()
    {
        [0x01] = 0x35, // Esc
        [0x02] = 0x12, [0x03] = 0x13, [0x04] = 0x14, [0x05] = 0x15, [0x06] = 0x17, // 1-5
        [0x07] = 0x16, [0x08] = 0x1A, [0x09] = 0x1C, [0x0A] = 0x19, [0x0B] = 0x1D, // 6-0
        [0x0C] = 0x1B, [0x0D] = 0x18, [0x0E] = 0x33, [0x0F] = 0x30, // - = Backspace Tab
        [0x10] = 0x0C, [0x11] = 0x0D, [0x12] = 0x0E, [0x13] = 0x0F, [0x14] = 0x11, // Q W E R T
        [0x15] = 0x10, [0x16] = 0x20, [0x17] = 0x22, [0x18] = 0x1F, [0x19] = 0x23, // Y U I O P
        [0x1A] = 0x21, [0x1B] = 0x1E, [0x1C] = 0x24, [0x1D] = 0x3B, // [ ] Enter LCtrl
        [0x1E] = 0x00, [0x1F] = 0x01, [0x20] = 0x02, [0x21] = 0x03, [0x22] = 0x05, // A S D F G
        [0x23] = 0x04, [0x24] = 0x26, [0x25] = 0x28, [0x26] = 0x25, // H J K L
        [0x27] = 0x29, [0x28] = 0x27, [0x29] = 0x32, [0x2A] = 0x38, [0x2B] = 0x2A, // ; ' ` LShift \
        [0x2C] = 0x06, [0x2D] = 0x07, [0x2E] = 0x08, [0x2F] = 0x09, [0x30] = 0x0B, // Z X C V B
        [0x31] = 0x2D, [0x32] = 0x2E, [0x33] = 0x2B, [0x34] = 0x2F, [0x35] = 0x2C, // N M , . /
        [0x36] = 0x3C, [0x37] = 0x43, [0x38] = 0x3A, [0x39] = 0x31, [0x3A] = 0x39, // RShift Num* LAlt Space Caps
        [0x3B] = 0x7A, [0x3C] = 0x78, [0x3D] = 0x63, [0x3E] = 0x76, [0x3F] = 0x60, // F1-F5
        [0x40] = 0x61, [0x41] = 0x62, [0x42] = 0x64, [0x43] = 0x65, [0x44] = 0x6D, // F6-F10
        [0x45] = 0x47, [0x46] = 0x6B, // NumLock -> Clear, ScrollLock -> F14
        [0x47] = 0x59, [0x48] = 0x5B, [0x49] = 0x5C, [0x4A] = 0x4E, // Num7 Num8 Num9 Num-
        [0x4B] = 0x56, [0x4C] = 0x57, [0x4D] = 0x58, [0x4E] = 0x45, // Num4 Num5 Num6 Num+
        [0x4F] = 0x53, [0x50] = 0x54, [0x51] = 0x55, [0x52] = 0x52, [0x53] = 0x41, // Num1 Num2 Num3 Num0 Num.
        [0x56] = 0x0A, [0x57] = 0x67, [0x58] = 0x6F, [0x59] = 0x51, // ISO \ F11 F12 Num=
        [0x64] = 0x69, [0x65] = 0x6B, [0x66] = 0x71, [0x67] = 0x6A, // F13-F16
        [0x68] = 0x40, [0x69] = 0x4F, [0x6A] = 0x50, [0x6B] = 0x5A, // F17-F20
        [0x70] = 0x68, [0x73] = 0x5E, [0x7D] = 0x5D, [0x7E] = 0x5F, // Kana, Ro, Yen, Num,
        [Extended | 0x1C] = 0x4C, // Numpad Enter
        [Extended | 0x1D] = 0x3E, // Right Ctrl
        [Extended | 0x35] = 0x4B, // Numpad /
        [Extended | 0x37] = 0x69, // Print Screen -> F13
        [Extended | 0x38] = 0x3D, // Right Alt
        [Extended | 0x45] = 0x47, // Num Lock (reported as extended by Windows) -> Clear
        [Extended | 0x47] = 0x73, // Home
        [Extended | 0x48] = 0x7E, // Up
        [Extended | 0x49] = 0x74, // Page Up
        [Extended | 0x4B] = 0x7B, // Left
        [Extended | 0x4D] = 0x7C, // Right
        [Extended | 0x4F] = 0x77, // End
        [Extended | 0x50] = 0x7D, // Down
        [Extended | 0x51] = 0x79, // Page Down
        [Extended | 0x52] = 0x72, // Insert -> Help
        [Extended | 0x53] = 0x75, // Delete (forward)
        [Extended | 0x5B] = 0x37, // Left Win -> Command
        [Extended | 0x5C] = 0x36, // Right Win -> Command
        [Extended | 0x5D] = 0x6E, // Menu
    };

    // Keys whose scan codes are unreliable in a low-level hook, by Windows virtual-key code.
    private static readonly Dictionary<int, ushort> VirtualKeyToMac = new()
    {
        [0x13] = 0x71, // VK_PAUSE -> F15
        [0x03] = 0x71, // VK_CANCEL (Ctrl+Break) -> F15
        [0x2C] = 0x69, // VK_SNAPSHOT -> F13
        [0x90] = 0x47, // VK_NUMLOCK -> Clear
    };

    // Volume and media keys are "system defined" events on macOS (NX_KEYTYPE_*).
    private static readonly Dictionary<int, byte> VirtualKeyToMedia = new()
    {
        [0xAF] = 0,  // VK_VOLUME_UP -> NX_KEYTYPE_SOUND_UP
        [0xAE] = 1,  // VK_VOLUME_DOWN
        [0xAD] = 7,  // VK_VOLUME_MUTE
        [0xB3] = 16, // VK_MEDIA_PLAY_PAUSE -> NX_KEYTYPE_PLAY
        [0xB0] = 17, // VK_MEDIA_NEXT_TRACK
        [0xB1] = 18, // VK_MEDIA_PREV_TRACK
    };

    /// <summary>A stable id for a physical key: scan code, plus 0xE000 when extended.</summary>
    public static int PhysicalId(int scanCode, bool extended) => (scanCode & 0x1FF) | (extended ? Extended : 0);

    /// <summary>The macOS key code for a physical PC key, before modifier remapping.</summary>
    public static ushort? FromWindows(int scanCode, bool extended, int virtualKey)
    {
        if (VirtualKeyToMac.TryGetValue(virtualKey, out var byVk)) return byVk;
        return ScanToMac.TryGetValue(PhysicalId(scanCode, extended), out var mac) ? mac : null;
    }

    public static byte? MediaKey(int virtualKey) =>
        VirtualKeyToMedia.TryGetValue(virtualKey, out var key) ? key : null;

    /// <summary>Applies the chosen Ctrl/Win/Alt arrangement to a mapped key.</summary>
    public static ushort ApplyLayout(ushort macKey, ModifierLayout layout, bool rightAltIsAltGr = false)
    {
        // On layouts with AltGr, Right Alt types special characters; Option does that on a Mac.
        if (rightAltIsAltGr && macKey == RightOption) return RightOption;
        return layout switch
        {
            ModifierLayout.Mac => macKey switch
            {
                Option => Command, Command => Option,
                RightOption => RightCommand, RightCommand => RightOption,
                _ => macKey,
            },
            ModifierLayout.Windows => macKey switch
            {
                Control => Command, Command => Control,
                RightControl => RightCommand, RightCommand => RightControl,
                _ => macKey,
            },
            _ => macKey,
        };
    }

    public static string Describe(ModifierLayout layout) => layout switch
    {
        ModifierLayout.Mac => "Mac positions: Alt = ⌘ Command, Win = ⌥ Option",
        ModifierLayout.PC => "PC keyboard: Win = ⌘ Command, Alt = ⌥ Option",
        _ => "Windows habits: Ctrl = ⌘ Command, Win = ⌃ Control",
    };
}
