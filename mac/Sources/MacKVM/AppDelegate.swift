import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = Settings.shared
    private var service: KVMService!
    private let systemAwake = SystemAwake()
    private var controller: StreamController { service.controller }
    private var statusItem: NSStatusItem?
    private var lastIconActive: Bool?

    func applicationDidFinishLaunching(_ notification: Notification) {
        service = KVMService(settings: settings)
        controller.onChange = { [weak self] in
            DispatchQueue.main.async { self?.refreshIcon() }
        }

        systemAwake.set(settings.keepAwake)
        if settings.loginWindowMode {
            // Nobody can answer a permission request here. The permissions are the Mac's, not
            // the user's, so allowing them in any account covers this copy too.
            Log.info("Running at the login window; Screen Recording \(Permissions.screenRecording ? "allowed" : "MISSING"), Accessibility \(Permissions.accessibility ? "allowed" : "MISSING")")
            service.start()
            return
        }
        registerLoginItemIfNeeded()

        if WebAssets.webDirectory == nil {
            Log.error("Web client files not found; the laptop will get 404 errors")
        }
        Log.info("Access code: \(settings.accessCode)")
        for address in NetworkInfo.ipv4Addresses() {
            Log.info("Reachable at http://\(address.address):\(settings.port)/ (\(address.displayName))")
        }
        if let name = NetworkInfo.bonjourHostName() {
            Log.info("Reachable at http://\(name):\(settings.port)/")
        }

        if settings.showUI {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            let menu = NSMenu()
            menu.delegate = self
            menu.autoenablesItems = false
            item.menu = menu
            statusItem = item
            refreshIcon()
        }

        if !settings.testPattern {
            if !Permissions.screenRecording { Permissions.requestScreenRecording() }
            if settings.injectInput && !Permissions.accessibility { Permissions.requestAccessibility() }
        }

        service.start()
    }

    /// A headless Mac must bring MacKVM back after every restart, so it adds itself to the
    /// login items once it runs from Applications (not from a development build folder).
    private func registerLoginItemIfNeeded() {
        let path = Bundle.main.bundleURL.path
        guard Bundle.main.bundleURL.pathExtension == "app",
              path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/"),
              !settings.launchAtLoginDisabled, !AccountSwitching.isInstalled else { return }
        switch SMAppService.mainApp.status {
        case .enabled:
            return
        case .requiresApproval:
            Log.warn("Launch at login needs approval in System Settings → General → Login Items")
        default:
            do {
                try SMAppService.mainApp.register()
                Log.info("MacKVM will start automatically at login")
            } catch {
                Log.warn("Could not add MacKVM to the login items: \(error.localizedDescription)")
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        systemAwake.set(false)
        service?.stop()
    }

    /// Lets go of the port and the virtual display, then calls `done`.
    func shutDown(then done: @escaping () -> Void) {
        Log.info("MacKVM is ending")
        systemAwake.set(false)
        service?.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: done)
    }

    // MARK: - Status item

    private func refreshIcon() {
        guard let button = statusItem?.button else { return }
        let active: Bool
        if case .streaming = controller.status { active = true } else { active = false }
        guard active != lastIconActive else { return }
        lastIconActive = active
        button.image = StatusIcon.image(active: active)
        button.title = ""
        button.toolTip = active ? "MacKVM: laptop connected" : "MacKVM: waiting for the laptop"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let port = settings.port

        // Connection status
        switch controller.status {
        case .idle where !service.isServing:
            menu.addItem(info("Another account is on the screen"))
        case .idle where !service.isListening:
            menu.addItem(info("Port \(port) is in use by another program or account"))
        case .idle:
            menu.addItem(info("Waiting for the laptop…"))
        case .starting(let peer):
            menu.addItem(info("Connecting \(peer)…"))
        case .streaming(let s):
            menu.addItem(info("Connected: \(s.peer) (\(s.client))"))
            menu.addItem(info(String(format: "%d×%d · %.0f fps · %.1f Mb/s", s.width, s.height, s.measuredFPS, s.megabitsPerSecond), indent: 1))
            menu.addItem(info(s.source, indent: 1))
        case .failed(let peer, let message):
            menu.addItem(info("Problem with \(peer):"))
            menu.addItem(info(String(message.prefix(90)), indent: 1))
        }
        if controller.hasActiveClient {
            menu.addItem(ActionItem("Disconnect Laptop") { [weak self] in self?.controller.disconnectClient() })
        }
        if settings.testPattern { menu.addItem(info("Test-pattern mode (--test-pattern)")) }
        if !settings.injectInput { menu.addItem(info("Input disabled (--no-inject)")) }
        menu.addItem(.separator())

        // How to connect
        menu.addItem(info("Open on the laptop (click to copy):"))
        var urls: [(String, String)] = []
        if let name = NetworkInfo.bonjourHostName() { urls.append(("http://\(name):\(port)", "")) }
        for a in NetworkInfo.ipv4Addresses() where a.isLinkLocal || settings.allowAnyNetwork {
            urls.append(("http://\(a.address):\(port)", a.displayName))
        }
        if urls.count <= 1 && !settings.allowAnyNetwork {
            menu.addItem(info("No direct link detected. Connect the USB-C cable.", indent: 1))
        }
        for (url, label) in urls {
            let item = ActionItem(label.isEmpty ? url : "\(url)  (\(label))") { Self.copy(url) }
            item.indentationLevel = 1
            menu.addItem(item)
        }
        let code = settings.accessCode
        let codeLabel = settings.requireCodeOnDirectLink ? "Access Code: \(code)" : "Access Code (Wi-Fi/LAN only): \(code)"
        menu.addItem(ActionItem(codeLabel) { Self.copy(code) })
        let regenerate = ActionItem("New Access Code") { [weak self] in self?.settings.regenerateAccessCode() }
        regenerate.isEnabled = !settings.isAccessCodeOverridden
        regenerate.indentationLevel = 1
        menu.addItem(regenerate)
        menu.addItem(.separator())

        // Display
        let display = NSMenu()
        for source in DisplaySource.allCases {
            display.addItem(ActionItem(source.title, checked: settings.displaySource == source) { [weak self] in
                self?.settings.displaySource = source
                self?.controller.restart()
            })
        }
        display.addItem(.separator())
        display.addItem(info("Virtual display resolution:"))
        for mode in ScalingMode.allCases {
            let item = ActionItem(mode.title, checked: settings.scaling == mode, enabled: settings.displaySource == .virtual) { [weak self] in
                self?.settings.scaling = mode
                self?.controller.restart()
            }
            item.indentationLevel = 1
            display.addItem(item)
        }
        display.addItem(.separator())
        if let plan = controller.displays.plan {
            display.addItem(info("Active: \(plan)"))
        }
        display.addItem(ActionItem("Remove Virtual Display", enabled: controller.displays.isActive && !controller.hasActiveClient) { [weak self] in
            self?.controller.removeVirtualDisplay()
        })
        if !VirtualDisplayManager.isSupported {
            display.addItem(info("Virtual displays are not available on this macOS"))
        }
        menu.addItem(submenu("Display", display))

        // Quality
        let quality = NSMenu()
        for q in Quality.allCases {
            quality.addItem(ActionItem(q.title, checked: settings.quality == q) { [weak self] in
                self?.settings.quality = q
                self?.controller.restart()
            })
        }
        quality.addItem(.separator())
        for fps in [30, 60] {
            quality.addItem(ActionItem("\(fps) frames per second", checked: settings.fps == fps) { [weak self] in
                self?.settings.fps = fps
                self?.controller.restart()
            })
        }
        menu.addItem(submenu("Quality", quality))

        menu.addItem(ActionItem("Stream Audio", checked: settings.audioEnabled) { [weak self] in
            guard let self else { return }
            self.settings.audioEnabled.toggle()
            self.controller.restart()
        })
        menu.addItem(ActionItem("Sync Clipboard", checked: settings.clipboardEnabled) { [weak self] in
            guard let self else { return }
            self.settings.clipboardEnabled.toggle()
            self.controller.restart()
        })
        menu.addItem(ActionItem("Require Access Code on Direct Cable", checked: settings.requireCodeOnDirectLink) { [weak self] in
            self?.settings.requireCodeOnDirectLink.toggle()
        })
        menu.addItem(ActionItem("Keep Mac Awake for the Laptop", checked: settings.keepAwake) { [weak self] in
            guard let self else { return }
            self.settings.keepAwake.toggle()
            self.systemAwake.set(self.settings.keepAwake)
        })
        menu.addItem(ActionItem("Allow Connections from Any Network", checked: settings.allowAnyNetwork) { [weak self] in
            self?.settings.allowAnyNetwork.toggle()
        })
        menu.addItem(.separator())

        // Permissions
        let perms = NSMenu()
        let screenOK = Permissions.screenRecording
        perms.addItem(ActionItem(screenOK ? "Screen Recording: allowed" : "Screen Recording: not allowed — Fix…", checked: screenOK) {
            Permissions.requestScreenRecording()
        })
        let axOK = Permissions.accessibility
        perms.addItem(ActionItem(axOK ? "Accessibility (keyboard & mouse): allowed" : "Accessibility (keyboard & mouse): not allowed — Fix…", checked: axOK) {
            Permissions.requestAccessibility()
        })
        let permsItem = submenu(screenOK && axOK ? "Permissions" : "Permissions ⚠︎", perms)
        menu.addItem(permsItem)

        if AccountSwitching.isInstalled {
            menu.addItem(ActionItem("Switch Account…", enabled: service.isServing) {
                if !AccountSwitching.showLoginWindow() { Log.warn("This macOS cannot open the login window from MacKVM") }
            })
            menu.addItem(info("Starts at login in every account"))
        } else if Bundle.main.bundleURL.pathExtension == "app" {
            let enabled = SMAppService.mainApp.status == .enabled
            menu.addItem(ActionItem("Launch at Login", checked: enabled) { [weak self] in
                self?.settings.launchAtLoginDisabled = enabled
                do {
                    if enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
                } catch {
                    Log.error("Launch at Login: \(error.localizedDescription)")
                }
            })
        }
        menu.addItem(ActionItem("Open Log") { NSWorkspace.shared.open(Log.fileURL) })
        menu.addItem(.separator())
        menu.addItem(ActionItem("Quit MacKVM") { NSApp.terminate(nil) })
    }

    private func info(_ title: String, indent: Int = 0) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.indentationLevel = indent
        return item
    }

    private func submenu(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        menu.autoenablesItems = false
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// A menu item that runs a closure.
final class ActionItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, checked: Bool = false, enabled: Bool = true, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        state = checked ? .on : .off
        isEnabled = enabled
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func fire() {
        handler()
    }
}
