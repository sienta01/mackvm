# MacKVM

Use a Windows laptop as the **screen, keyboard and mouse of a Mac**, for example a headless Mac mini, over a USB-C/Thunderbolt cable. It works like a crash-cart KVM with no capture card or HID dongle.

- **Mac side:** a menu-bar app. It creates a virtual display that matches the laptop's panel, encodes it with the hardware H.264 encoder, streams it, and turns the keystrokes and mouse movements it receives back into real input.
- **Windows side:** **MacKVM for Windows**, a native app (one `.exe`, no install, no admin rights). It sits in the notification area, starts with Windows, and **opens the Mac when you plug in the cable**. You never need the Mac's address, and a direct cable needs no access code. Video is decoded by Windows' own H.264 decoder on the GPU and drawn with Direct3D. While its window is active, every key goes to the Mac, Win and Alt+Tab included. A browser-based client (Microsoft Edge in app mode) remains available as an alternative.

Inspired by [Maccar](https://github.com/vidokun/Maccar), which gives a headless Mac mini a virtual display for an iPad through Sidecar. Sidecar doesn't exist for Windows, so MacKVM does the streaming and input itself. No code is shared with Maccar.

```
 Mac mini (MacKVM.app)                                         Windows laptop (MacKVM launcher + Edge)
 ┌──────────────────────────────────────┐   USB-C / TB cable   ┌──────────────────────────┐
 │ UDP discovery: "MacKVM here" ◀─────▶ │ ◀─ who's there? ───▶ │ finds the Mac by itself  │
 │ virtual display ─▶ ScreenCaptureKit  │   (IP link, :7878)   │ relay on localhost:47878 │
 │                                      │                      │ WebCodecs H.264 decode   │
 │   ─▶ VideoToolbox H.264, low latency │ ═══ video, audio ══▶ │   ─▶ canvas, fullscreen  │
 │ CGEvent keyboard / mouse  ◀──────────│ ◀══ input, acks ════ │ Keyboard Lock, pointer   │
 │ clipboard sync ◀───────────────────▶ │ ◀═══ clipboard ════▶ │ clipboard                │
 └──────────────────────────────────────┘                      └──────────────────────────┘
```

## 1. Connect the two computers

MacKVM runs over an ordinary IP link, so any of these works:

| Link | Speed | Notes |
|---|---|---|
| **Thunderbolt / USB4 cable** directly between the two | 10–40 Gb/s | The Mac shows it as *Thunderbolt Bridge*. Windows 11 supports USB4 host-to-host networking, but Mac-to-Windows support depends on the laptop's port and firmware. Plug it in and check for a new network adapter on Windows. |
| **Two USB-C Ethernet adapters** and a short Ethernet cable | 1–2.5 Gb/s | The reliable option. With no DHCP server, both sides give themselves a `169.254.x.x` address after about a minute. You can also set static IPs. |
| Same Wi-Fi or LAN | varies | Turn on *Allow Connections from Any Network* on the Mac. Traffic is not encrypted (see [Security](#security)). |

A direct cable gives the lowest latency and lets you use the *Ultra* quality setting.

## 2. Set up the Mac (once)

Requires macOS 14 or later and Xcode (or the Command Line Tools) to build.

Build MacKVM for Windows first, so the Mac can offer it to the laptop as a download. This needs the [.NET 10 SDK](https://dotnet.microsoft.com/download). Skip it if you only want the [browser view](#browser-view-alternative).

```bash
windows-app/build.sh
```

Then build and install the Mac app:

```bash
mac/scripts/build-app.sh --install
```

```bash
open /Applications/MacKVM.app
```

The MacKVM logo (a laptop with an arrow) appears in the menu bar. Its screen fills in while the laptop is connected. Allow both permissions in **System Settings → Privacy & Security**:

- **Screen & System Audio Recording**, to stream the screen and sound
- **Accessibility**, to apply the laptop's keyboard and mouse

After allowing them, quit MacKVM from its menu and open it again: macOS applies the Accessibility permission only from the next launch. The *Permissions* submenu shows their status. That's all the Mac needs: when it runs from Applications, MacKVM adds itself to the login items, keeps the Mac from idle-sleeping, and recreates its virtual display at every login.

> **Headless Mac mini:** permissions can only be granted from the Mac's own screen, once. Use any screen you have for that first setup: Screen Sharing from another Mac or a VNC client, an iPad through Sidecar or Maccar, or a monitor connected briefly. Also turn on automatic login (Users & Groups), because apps only start after a user logs in, and with FileVault on the Mac waits for the disk password at boot.

> **Rebuilding:** an ad-hoc signed build gets a new signature each time, so macOS asks for the permissions again. After you allow Screen Recording, macOS may offer *Quit & Reopen*, which restarts MacKVM without any command-line options. To avoid that, create a self-signed *Code Signing* certificate in Keychain Access and build with `MACKVM_SIGN_IDENTITY="Your Cert Name" scripts/build-app.sh --install`.

### Switch accounts from the laptop (optional)

Without this, the laptop reaches only accounts where MacKVM is running, and loses the Mac at the login window. To make it follow the Mac's screen like a hardware KVM, install account switching once, from an administrator account:

```bash
sudo mac/scripts/account-switching.sh install
```

Then restart the Mac. From now on the laptop shows whatever is on the Mac's screen: an account or the login window. To change accounts from the laptop, choose *Switch Account…* in the MacKVM menu on the Mac's menu bar, use the fast user switching menu, or log out. The picture drops for a few seconds and comes back at the login window, and again after logging in.

- **One access code for all accounts.** The code and the network settings of the account that runs the installer apply to every administrator account and the login window. Anyone with the code can reach any account that is on the screen, as with a monitor and keyboard. Passwords are still needed at the login window.
- **A locked screen** can't be streamed, so when the laptop is connected MacKVM opens the login window instead. Log in there to unlock the account.
- **The login window is shown by a copy of MacKVM that runs as root**, in `/Library/PrivilegedHelperTools/MacKVM`. It accepts the same connections as MacKVM in an account, and has no sound or clipboard.
- **After updating MacKVM**, run the installer again, because that copy is separate. `mac/scripts/account-switching.sh status` shows whether they match.
- `sudo mac/scripts/account-switching.sh uninstall` removes it.

## 3. Set up the Windows laptop (once)

### MacKVM for Windows (recommended)

1. Get **MacKVM.exe**. Use `MacKVM-x64.exe` for most laptops, or `MacKVM-arm64.exe` for Snapdragon/ARM laptops. Either:
   - open `http://<your-mac-name>.local:7878` in a browser on the laptop (for example `http://macmini.local:7878`, over the cable or Wi-Fi) and choose **Download MacKVM.exe** (offered if you ran `windows-app/build.sh` before building the Mac app), or
   - copy `windows-app/dist/MacKVM-x64.exe` to the laptop yourself.
2. Put it anywhere (for example in Documents) and run it. It's unsigned, so Windows SmartScreen may say it "protected your PC": choose *More info → Run anyway*.

That's all. MacKVM adds itself to Windows startup and waits in the notification area. **When you plug in the cable, the Mac's window opens fullscreen by itself.** Running MacKVM.exe again, or clicking its tray icon, also opens it.

| Shortcut | What it does |
|---|---|
| Ctrl+Alt+Shift+M | In the Mac's window: the MacKVM menu (fullscreen, send ⌘⌥⎋ / Lock Screen / Spotlight, modifier keys, scroll speed, audio, clipboard, reconnect, browser view). From Windows: back to the Mac. |
| Ctrl+Alt+Shift+W | Back to Windows (the Mac's window minimizes and gives the keyboard back) |

While the Mac's window is the active window, **every key goes to the Mac**: Win, Alt+Tab, Alt+F4, Ctrl+Esc, media and volume keys. Only Ctrl+Alt+Del and Win+L stay with Windows, because Windows reserves them. The tray icon's menu has *Open when the cable is connected*, *Start with Windows*, *Open in the browser view* and *Exit*. Settings and the log (`app.log`) are in `%LOCALAPPDATA%\MacKVM`.

If native video can't start on the laptop (for example no GPU video decoder, or Direct3D unavailable), MacKVM says so and offers to open the browser view instead.

> **Antivirus note:** MacKVM uses a low-level keyboard hook, the standard Windows way to pass Win and Alt+Tab to another computer (remote-desktop and KVM tools do the same). An unsigned app using one can occasionally be flagged by antivirus heuristics. The full source is in `windows-app/`.

### Browser view (alternative)

This needs no `.exe`, but keys are only captured in fullscreen, and you leave fullscreen by holding Esc. Get the setup in either of these ways. Neither needs administrator rights.

- **From this repository:** copy the `windows` folder to the laptop and double-click **MacKVM-Setup.cmd**.
- **From the Mac:** open `http://<your-mac-name>.local:7878` in Edge (for example `http://macmini.local:7878`, over the cable or Wi-Fi). Download **MacKVM-Setup.cmd** and double-click it. Windows may warn that the file came from another computer: choose *Keep*, then *More info → Run anyway*.

Setup copies the launcher to `%LOCALAPPDATA%\MacKVM`, adds **MacKVM** to the Start menu and the desktop, and starts it at every login.

**From then on, plug in the cable and the Mac's window opens by itself.** You can also start MacKVM from the Start menu. To remove it, run `powershell -ExecutionPolicy Bypass -File Install-MacKVM.ps1 -Uninstall`. Use `-NoAutoOpen` if you'd rather open it only from the Start menu.

**How the launcher finds the Mac:** it broadcasts a small UDP "is MacKVM here?" packet (port 7878) on every network adapter, and the Mac answers from whatever self-assigned address the cable got. The launcher then relays the Mac through `http://localhost:47878`. Browsers trust `localhost`, which turns on hardware video decoding and Keyboard Lock without any special flags, and the address never changes, so the window's settings are kept. Its log is `%LOCALAPPDATA%\MacKVM\launcher.log`.

### Using the browser view

- **Fullscreen** (button, or automatic after connecting) captures every key: Win, Alt+Tab, Alt+F4 and so on. Only Ctrl+Alt+Del stays with Windows.
- **Hold Esc for two seconds** to leave fullscreen and get back to Windows. A short Esc press goes to the Mac.
- **Ctrl+Alt+Shift+M** opens the menu: send ⌘⌥⎋ / Lock Screen / Spotlight / Mission Control, modifier layout, scroll speed, audio, clipboard, statistics.
- **Clipboard (text) syncs both ways.** Edge asks once for permission to read the clipboard.
- **Audio** from the Mac plays on the laptop.

### Modifier keys

Keys are sent by physical position, so the Mac's own keyboard layout decides which character you get, as with a USB keyboard. Pick how Ctrl / Win / Alt map:

| Layout | Ctrl | Win | Alt |
|---|---|---|---|
| **Mac positions** (default) | ⌃ Control | ⌥ Option | ⌘ Command, next to the space bar as on a Mac |
| PC keyboard | ⌃ Control | ⌘ Command | ⌥ Option |
| Windows habits | ⌘ Command, so Ctrl+C copies | ⌃ Control | ⌥ Option |

AltGr on international layouts is sent as Right Option. Print Screen, Scroll Lock and Pause become F13, F14 and F15, and Insert becomes Help.

## Mac menu options

| Option | What it does |
|---|---|
| **Display → Virtual display matching the laptop** (default) | Creates an in-memory display at the laptop's exact panel size, Maccar-style. Ideal for a headless Mac, which keeps it between connections so windows stay put. If the Mac has a monitor, the laptop gets a separate screen beside it, as with Maccar, and the monitor keeps its own resolution. macOS sometimes mirrors a new display onto the monitor, which drops the monitor to the laptop's resolution; MacKVM undoes that and macOS remembers it. Move the laptop's screen in System Settings → Displays → Arrange. With a monitor attached, the virtual display goes away 20 seconds after the laptop disconnects. |
| **Display → Mirror the main display** | Streams the Mac's existing main display, scaled down to fit the laptop. |
| **Virtual display resolution** | *Automatic* uses Retina 2× on high-density panels (Windows scaling ≥ 175 %) and native pixels otherwise. *Retina 2×* gives the sharpest text with half the workspace. *Native pixels* is 1:1 with the most space. *Match Windows scaling* gives the same workspace as Windows: rendered at 2× and scaled down by the laptop, like a MacBook's "looks like" modes. |
| **Quality** | Bitrate per pixel: Low (Wi-Fi), Medium, High (default, about 9 Mb/s at 1080p30 and 37 Mb/s at 2560×1600 @ 60), Ultra (cable only). Also 30 or 60 fps. |
| **Stream Audio**, **Sync Clipboard** | On by default. |
| **Require Access Code on Direct Cable** | Off by default: a direct cable is trusted, like plugging in a USB keyboard. Turn it on to ask for the code on every connection. |
| **Keep Mac Awake for the Laptop** | On by default. Prevents idle system sleep so a laptop plugged in later can reach the Mac. The display still sleeps and wakes when the laptop connects. |
| **Allow Connections from Any Network** | Off by default. See below. |
| **Launch at Login** | Turned on automatically when MacKVM runs from Applications. With account switching installed, MacKVM starts in every account instead. |
| **Switch Account…** | Opens the login window and leaves the current account logged in. Only with [account switching](#switch-accounts-from-the-laptop-optional) installed. |
| **Remove Virtual Display** | Removes the display while no laptop is connected. It is recreated at the next connection or login. |

## Security

- Control is accepted only over a **direct link** (loopback, `169.254.x.x`, `fe80::` or a Thunderbolt Bridge interface) unless you allow any network. The Mac also answers discovery only on direct links. The page and the Windows setup can be downloaded from any network; they contain nothing secret.
- **A direct cable needs no access code** by default. Plugging a cable into the Mac takes the same physical access as plugging in a USB keyboard. If the Mac's Ethernet port is on a network whose DHCP server can fail (devices then fall back to `169.254.x.x`), turn on *Require Access Code on Direct Cable*.
- Connections from **other networks always need the 6-digit access code** from the menu. After 5 wrong codes, all attempts are refused for a minute. *New Access Code* changes it. Headless, you can set your own: `defaults write dev.mackvm.MacKVM accessCode 482913`. With account switching installed, the shared code in `/Library/Application Support/MacKVM/shared.json` is used instead.
- One laptop controls the Mac at a time. A new connection disconnects the previous one.
- Video and keystrokes are **not encrypted**. That's fine on a cable between your two machines; think twice before allowing a shared network. Headless option: `defaults write dev.mackvm.MacKVM allowAnyNetwork -bool true` over SSH, then restart MacKVM.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Page says "Install MacKVM on this PC" | You opened the Mac's page in a normal Edge window. Run MacKVM-Setup.cmd once, then use the MacKVM window. |
| "MacKVM couldn't find your Mac" or "Looking for your Mac…" | Check that MacKVM is running on the Mac and the cable is in. On a fresh Ethernet link, Windows takes up to a minute to self-assign an address (`ipconfig` shows `169.254.x.x`). If your network blocks broadcasts, start the launcher with `-Mac macmini.local`. See `%LOCALAPPDATA%\MacKVM\launcher.log`. |
| Asks for an access code | You're not on a direct cable (for example over Wi-Fi), or *Require Access Code on Direct Cable* is on. The code is in the MacKVM menu, or set one with `defaults write`. |
| 403 "only accepts direct-link connections" | You reached the Mac over Wi-Fi or LAN. Use the direct-link address, or allow any network. |
| Black screen with a red banner about Screen Recording | Allow MacKVM in Privacy & Security → Screen & System Audio Recording, then reconnect. Newer macOS versions periodically ask to confirm this permission again. |
| Picture works but input does nothing | Allow MacKVM in Privacy & Security → Accessibility, then quit and reopen MacKVM (the permission applies from the next launch). After a rebuild, remove the old MacKVM entry and allow the new one. |
| Can't see the login window or lock screen | Install [account switching](#switch-accounts-from-the-laptop-optional). If it is installed, look in `/Library/Logs/MacKVM/login-window.log`. Without it, turn off *Require password after screen saver* or set a long delay (MacKVM keeps the display awake while connected), or unlock through Screen Sharing. |
| "Port 7878 is in use" in the log or menu | Another account's MacKVM still has the port. An up-to-date copy lets go of it when its account leaves the screen; an older one has to be quit in that account. |
| Win or Alt+Tab still go to Windows | Keys are only captured in fullscreen, and Edge may ask once to allow "keyboard control". |
| Blurry text | Use a Retina mode, raise Quality, or use 1:1 Native pixels. H.264 uses 4:2:0 chroma, so coloured text is slightly soft. |

Logs are in `~/Library/Logs/MacKVM/mackvm.log` (*Open Log* in the menu). In the client, open the menu and tick *Show statistics* for fps, bitrate, round-trip time and decoder queue.

## How it works

**Windows app** (`windows-app/`, C# on .NET 10):

- **Discovery:** the same UDP broadcast as the launcher, plus the Mac's last address and Bonjour name. When the Mac appears, the tray app opens the window.
- **Decode:** Windows' Media Foundation H.264 decoder in low-latency mode, decoding on the GPU (DXVA) straight into Direct3D 11 textures. There's a software fallback.
- **Display:** the GPU's video processor converts NV12 to RGB and scales into a flip-model swap chain. Presenting with sync interval 0 lets a newer frame replace one still waiting for the screen.
- **Input:** a low-level keyboard hook sends physical keys (scan codes) to the Mac and keeps Win and Alt+Tab from Windows while the window is active. AltGr becomes Option.
- **Audio and clipboard:** WASAPI shared mode with at most about 150 ms of buffer; text clipboard sync both ways.

**Mac and browser client:**

- **Virtual display:** private `CGVirtualDisplay` API (the technique behind Maccar, DeskPad and BetterDisplay), called from a small Objective-C bridge that resolves the classes at runtime, so a future macOS change fails gracefully. The display's mode is selected with `CGConfigureDisplayWithDisplayMode` so its pixel size matches the laptop exactly. MacKVM sets the undocumented `refreshDeadline` to 1 ms. With the macOS default (none), a display that nothing physical drives was captured at an erratic 30–45 fps; with 1 ms it reaches 55–60.
- **Capture:** ScreenCaptureKit delivers NV12 frames with the cursor drawn in, only when something changes, plus 48 kHz system audio. The minimum frame interval is 90 % of 1/fps, because exactly 1/fps drops frames that arrive slightly early.
- **Account switching:** every account runs its own MacKVM, and launchd starts one more inside the login window (`LimitLoadToSessionType`). Each watches whether its session is on the screen. The one that leaves lets go of port 7878 and resets its connections; the one that arrives takes the port, and the laptop reconnects.
- **Encode:** VideoToolbox H.264 with `EnableLowLatencyRateControl`, Constrained High profile, no B-frames, BT.709, keyframes on request.
- **Transport:** one port (7878) serves the page and a WebSocket. Video frames carry a sequence number and the client acks each one. When more than 3 frames are unacknowledged the Mac stops encoding and keeps only the newest captured frame, so latency never piles up in socket buffers.
- **Decode:** WebCodecs `VideoDecoder` with `optimizeForLatency`, drawn on a `desynchronized` canvas. The decoder rebuilds itself and requests a keyframe if the GPU resets.
- **Input:** `KeyboardEvent.code` (physical key) becomes a macOS virtual keycode, posted with `CGEvent` to the HID event tap with correct modifier flags, auto-repeat, double/triple-click counts, smooth pixel scrolling and media keys. At the login window they go to the session event tap instead. Before login macOS refuses events from any program without a `__CGPreLoginApp` section, so `Package.swift` links an empty one and `build-app.sh` checks for it.

## Measured performance

Measured on a Mac mini (macOS 27), streaming a 3200×2100 Retina virtual display to Chrome on the same Mac. A test window drew the current time as a barcode, and the client decoded it from the received video:

| | Result |
|---|---|
| Frame rate | 60 fps drawn (55–60 fps captured) |
| Mac screen → laptop picture | 29 ms best, 47 ms median, 59 ms for 90 % of frames (excludes the laptop panel's own refresh) |
| Encoder alone at 3200×2100 | 60 fps |

A real cable adds well under 1 ms. Expect a few more milliseconds for the Windows laptop's decoder.

## Development

**Windows app:** `windows-app/` builds on macOS, Linux or Windows with the .NET 10 SDK:

```bash
cd windows-app
./build.sh
```

This runs the tests and writes `dist/MacKVM-x64.exe` and `dist/MacKVM-arm64.exe`, both self-contained single files. The shared core (protocol, discovery, H.264 conversion, key map) is cross-platform and tested on macOS. With a test-pattern Mac host on port 7979, `MACKVM_TEST_PORT=7979 dotnet test tests/MacKVM.Core.Tests` also streams from it for real. The Windows-only parts (Media Foundation, Direct3D, WASAPI, keyboard hook) only run on Windows. After `build.sh`, `mac/scripts/build-app.sh` bundles the `.exe` files into MacKVM.app, so the Mac offers them for download.

**Mac app and browser client:**

```
mac/                     Swift package (macOS 14+)
  Sources/CVirtualDisplay/   Objective-C bridge to CGVirtualDisplay
  Sources/MacKVM/            app: server, capture, encoder, input, menu
  Tests/MacKVMTests/         WebSocket framing, display planning, flow control
  scripts/build-app.sh       builds and signs MacKVM.app
  scripts/account-switching.sh  installs the login-window copy and shared settings
  scripts/make-icon.swift    draws the logo (client/icon.svg) into Resources/AppIcon.icns
client/                  web client served to the laptop (no build step)
windows/                 MacKVM.ps1 launcher (discovery + localhost relay), installer, MacKVM-Setup.cmd
windows-app/             MacKVM for Windows (C#): MacKVM.Core (shared), MacKVM.Windows (app), tests, build.sh
```

```bash
cd mac && swift test
```

`MACKVM_DISPLAY_TEST=1 swift test --filter MonitorTests` creates a real virtual display next to the Mac's monitor. It checks that macOS does not mirror the display onto the monitor and that the monitor keeps its resolution.

After changing the logo, run `swift mac/scripts/make-icon.swift` to redraw the app icon. The menu bar icon is drawn in code in `StatusIcon.swift`.

Run without permissions or touching your displays. This streams an animated test pattern that shows the received mouse position and keys, and logs input instead of applying it:

```bash
cd mac && swift run MacKVM --test-pattern --no-inject --port 7979 --code 123456
```

Then open `http://localhost:7979` in Chrome or Edge on the same Mac (localhost counts as trusted). The Windows launcher also runs under PowerShell 7 on macOS for testing: `pwsh windows/MacKVM.ps1 -NoWindow -MacPort 7979` finds the Mac and relays it on `http://localhost:47878`. Other options: `--allow-any-network`, `--require-code`, `--no-ui`, `--verbose` (logs captured and sent frames per second), `--fps 30|60`, and for diagnostics `--refresh-deadline <seconds>` and `--capture-interval-ms <ms>`. The wire protocol is documented at the top of `mac/Sources/MacKVM/ClientSession.swift`.

## Limitations

- **MacKVM for Windows has only been used with one Windows laptop so far** (1920×1080). Other GPUs and display setups are untested. Its log (`%LOCALAPPDATA%\MacKVM\app.log`) records every step, and it offers the browser view if native video fails.
- Relies on the private `CGVirtualDisplay` API, which a future macOS could change. *Mirror the main display* keeps working without it.
- The login window needs [account switching](#switch-accounts-from-the-laptop-optional), which opens it through a private macOS call (`SACSwitchToLoginWindow`). The lock screen itself can't be captured. With FileVault on, nothing can reach the Mac before the disk password is entered at startup.
- Account switching was tested on macOS 27.2: logging in to another account and back, and connecting while the Mac was locked, with the passwords typed on the laptop. If keys or clicks stop working at the login window, for example after a macOS update, the log `/Library/Logs/MacKVM/login-window.log` says whether the first key and click got through.
- Ctrl+Alt+Del can't be captured on Windows. The laptop's Fn key is never visible to the browser.
- One client at a time, video only in H.264 4:2:0.

## License

[MIT](LICENSE)
