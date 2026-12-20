import Foundation

enum DisplaySource: String, CaseIterable {
    /// Create a virtual display that matches the laptop panel (best for a headless Mac).
    case virtual
    /// Stream the Mac's main display, scaled to fit the laptop.
    case main

    var title: String {
        switch self {
        case .virtual: return "Virtual display matching the laptop"
        case .main: return "Mirror the main display"
        }
    }
}

enum ScalingMode: String, CaseIterable {
    case auto, native, retina, matchWindows

    var title: String {
        switch self {
        case .auto: return "Automatic"
        case .native: return "Native pixels (1:1, more space)"
        case .retina: return "Retina 2× (sharpest text)"
        case .matchWindows: return "Match Windows scaling (Retina, client scales)"
        }
    }
}

enum Quality: String, CaseIterable {
    case low, medium, high, ultra

    var title: String {
        switch self {
        case .low: return "Low (Wi-Fi)"
        case .medium: return "Medium"
        case .high: return "High"
        case .ultra: return "Ultra (cable only)"
        }
    }

    /// Bits per pixel per frame used to derive the H.264 bitrate.
    var bitsPerPixel: Double {
        switch self {
        case .low: return 0.04
        case .medium: return 0.08
        case .high: return 0.15
        case .ultra: return 0.3
        }
    }
}

/// User preferences (UserDefaults) plus command-line overrides that are never persisted.
final class Settings {
    static let shared = Settings()
    static let suiteName = "dev.mackvm.MacKVM"

    private let defaults: UserDefaults
    private let shared: SharedSettings

    // Command-line options
    private(set) var testPattern = false
    private(set) var injectInput = true
    private(set) var showUI = true
    /// This copy runs at the login window, as root, started by launchd.
    private(set) var loginWindowMode = false
    private var portOverride: UInt16?
    private(set) var fpsOverride: Int?
    /// Diagnostics: CGVirtualDisplaySettings.refreshDeadline in seconds (nil = MacKVM's default; 0 = macOS default).
    private(set) var refreshDeadlineOverride: Double?
    /// Diagnostics: ScreenCaptureKit minimum frame interval in milliseconds.
    private(set) var captureIntervalOverride: Double?
    private var codeOverride: String?
    private var allowAnyNetworkOverride: Bool?
    private var requireCodeOverride: Bool?

    init(shared: SharedSettings = .standard) {
        self.shared = shared
        // Inside the .app the bundle's own domain is used; `swift run` gets a fixed suite.
        if Bundle.main.bundleIdentifier != nil {
            defaults = .standard
        } else {
            defaults = UserDefaults(suiteName: Settings.suiteName) ?? .standard
        }
    }

    static let usage = """
    Usage: MacKVM [options]
      --port <n>              Listen on port n (default 7878)
      --fps <30|60>           Frame rate for this run (test pattern defaults to 30)
      --refresh-deadline <s>  Diagnostics: virtual display refresh deadline (default 0.001, 0 = macOS default)
      --capture-interval-ms <ms>  Diagnostics: minimum capture frame interval
      --code <digits>         Use this access code for this run
      --allow-any-network     Accept clients from any network, not only direct links
      --require-code          Ask for the access code on direct cable connections too
      --test-pattern          Stream a generated test pattern instead of the screen
      --no-inject             Log keyboard/mouse input instead of controlling the Mac
      --no-ui                 Do not show the menu bar icon
      --login-window          Run at the login window (started by launchd, see account-switching.sh)
      --share-settings        Copy this account's access code and network settings to all accounts, then exit
      --verbose               Verbose logging
    """

    func applyCommandLine(_ args: [String]) {
        var i = 1
        while i < args.count {
            let arg = args[i]
            func value() -> String? {
                i += 1
                return i < args.count ? args[i] : nil
            }
            switch arg {
            case "--port": if let v = value(), let p = UInt16(v) { portOverride = p }
            case "--fps": if let v = value(), let f = Int(v), (1...120).contains(f) { fpsOverride = f }
            case "--refresh-deadline": if let v = value(), let d = Double(v), d >= 0, d < 1 { refreshDeadlineOverride = d }
            case "--capture-interval-ms": if let v = value(), let d = Double(v), d >= 0, d < 1000 { captureIntervalOverride = d }
            case "--code": if let v = value(), !v.isEmpty { codeOverride = v }
            case "--allow-any-network": allowAnyNetworkOverride = true
            case "--require-code": requireCodeOverride = true
            case "--test-pattern": testPattern = true
            case "--no-inject": injectInput = false
            case "--no-ui": showUI = false
            case "--login-window": loginWindowMode = true; showUI = false
            case "--share-settings": exit(shareWithAllAccounts() ? 0 : 1)
            case "--verbose": Log.verbose = true
            case "--help", "-h":
                print(Settings.usage)
                exit(0)
            default:
                // Xcode/launchd may pass -NSDocumentRevisionsDebugMode etc.; ignore unknown args.
                break
            }
            i += 1
        }
    }

    /// Saves a setting for this account and, with account switching installed, for all of them.
    private func set(_ value: Any, forKey key: String) {
        defaults.set(value, forKey: key)
        if shared.isAvailable { shared.set([key: value]) }
    }

    /// Makes this account's settings the ones every account and the login window use.
    func shareWithAllAccounts() -> Bool {
        var values: [String: Any] = [
            "port": Int(port), "accessCode": accessCode,
            "allowAnyNetwork": allowAnyNetwork, "requireCodeOnDirectLink": requireCodeOnDirectLink,
        ]
        if let last = lastClient {
            values["lastClient"] = ["width": last.pixelWidth, "height": last.pixelHeight, "scale": last.scale] as [String: Any]
        }
        return shared.set(values)
    }

    var port: UInt16 {
        if let portOverride { return portOverride }
        let stored = shared["port"] as? Int ?? defaults.integer(forKey: "port")
        return (1...65535).contains(stored) ? UInt16(stored) : 7878
    }

    var accessCode: String {
        if let codeOverride { return codeOverride }
        if let code = shared["accessCode"] as? String, code.count >= 4 { return code }
        if let code = defaults.string(forKey: "accessCode"), code.count >= 4 { return code }
        return regenerateAccessCode()
    }

    @discardableResult
    func regenerateAccessCode() -> String {
        // SystemRandomNumberGenerator is cryptographically secure on Apple platforms.
        let code = String(format: "%06u", UInt32.random(in: 0..<1_000_000))
        set(code, forKey: "accessCode")
        return code
    }

    var isAccessCodeOverridden: Bool { codeOverride != nil }

    var allowAnyNetwork: Bool {
        get { allowAnyNetworkOverride ?? shared["allowAnyNetwork"] as? Bool ?? defaults.bool(forKey: "allowAnyNetwork") }
        set { allowAnyNetworkOverride = nil; set(newValue, forKey: "allowAnyNetwork") }
    }

    /// A direct cable needs physical access to the Mac, like plugging in a USB keyboard, so by
    /// default it is trusted without the access code. Other networks always need the code.
    var requireCodeOnDirectLink: Bool {
        get { requireCodeOverride ?? shared["requireCodeOnDirectLink"] as? Bool ?? defaults.bool(forKey: "requireCodeOnDirectLink") }
        set { requireCodeOverride = nil; set(newValue, forKey: "requireCodeOnDirectLink") }
    }

    /// Prevent idle system sleep so the laptop can always reach the Mac over the cable.
    var keepAwake: Bool {
        get { defaults.object(forKey: "keepAwake") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "keepAwake") }
    }

    /// MacKVM registers itself as a login item unless the user turned that off.
    var launchAtLoginDisabled: Bool {
        get { defaults.bool(forKey: "launchAtLoginDisabled") }
        set { defaults.set(newValue, forKey: "launchAtLoginDisabled") }
    }

    var displaySource: DisplaySource {
        get { DisplaySource(rawValue: defaults.string(forKey: "displaySource") ?? "") ?? .virtual }
        set { defaults.set(newValue.rawValue, forKey: "displaySource") }
    }

    var scaling: ScalingMode {
        get { ScalingMode(rawValue: defaults.string(forKey: "scaling") ?? "") ?? .auto }
        set { defaults.set(newValue.rawValue, forKey: "scaling") }
    }

    var quality: Quality {
        get { Quality(rawValue: defaults.string(forKey: "quality") ?? "") ?? .high }
        set { defaults.set(newValue.rawValue, forKey: "quality") }
    }

    var fps: Int {
        get { [30, 60].contains(defaults.integer(forKey: "fps")) ? defaults.integer(forKey: "fps") : 60 }
        set { defaults.set(newValue, forKey: "fps") }
    }

    var audioEnabled: Bool {
        get { defaults.object(forKey: "audio") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "audio") }
    }

    var clipboardEnabled: Bool {
        get { defaults.object(forKey: "clipboard") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "clipboard") }
    }

    /// The last client screen, so a headless Mac can recreate its display at launch.
    var lastClient: ClientScreen? {
        get {
            guard let dict = shared["lastClient"] as? [String: Any] ?? defaults.dictionary(forKey: "lastClient"),
                  let w = dict["width"] as? Int, let h = dict["height"] as? Int,
                  let s = dict["scale"] as? Double else { return nil }
            return ClientScreen(pixelWidth: w, pixelHeight: h, scale: s)
        }
        set {
            if let v = newValue {
                set(["width": v.pixelWidth, "height": v.pixelHeight, "scale": v.scale] as [String: Any], forKey: "lastClient")
            } else {
                defaults.removeObject(forKey: "lastClient")
            }
        }
    }
}

/// The laptop panel as reported by the client.
struct ClientScreen: Equatable {
    var pixelWidth: Int
    var pixelHeight: Int
    /// Windows display scaling (devicePixelRatio), e.g. 1.5 for 150 %.
    var scale: Double
}
