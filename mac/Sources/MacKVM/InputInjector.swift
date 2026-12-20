import AppKit
import CoreGraphics
import Foundation

/// Binary input messages sent by the client (little-endian).
enum InputMessage: UInt8 {
    case mouseMove = 0x10    // x u16, y u16 (0...65535 across the streamed display)
    case mouseButton = 0x11  // button u8 (DOM numbering), down u8, x u16, y u16
    case wheel = 0x12        // dx i16, dy i16 (pixels, DOM sign convention)
    case key = 0x13          // down u8, flags u8 (bit0 = auto-repeat), macOS virtual keycode u16
    case mediaKey = 0x14     // down u8, NX_KEYTYPE u8
    case ack = 0x20          // video sequence u32
}

/// Turns client input into CGEvents posted to the HID event tap, the same path a real
/// keyboard and mouse take. Needs Accessibility ("Post events") permission.
///
/// The copy of MacKVM at the login window posts them to its own session instead, as Chrome
/// Remote Desktop does. Before login macOS also refuses events from any program without a
/// `__CGPreLoginApp` section, which Package.swift adds.
final class InputInjector {
    struct DebugState {
        var x = 0.5
        var y = 0.5
        var buttons = ""
        var lastEvent = "none"
        var eventCount = 0
        var injecting = true
    }

    /// The display that receives absolute mouse positions.
    var displayID: CGDirectDisplayID {
        get { queue.sync { _displayID } }
        set { queue.async { self._displayID = newValue } }
    }

    var dryRun = false

    private let queue = DispatchQueue(label: "mackvm.input", qos: .userInteractive)
    let atLoginWindow: Bool
    var tap: CGEventTapLocation { atLoginWindow ? .cgSessionEventTap : .cghidEventTap }
    private let source: CGEventSource?
    private var _displayID = CGMainDisplayID()
    private var position = CGPoint.zero
    private var buttonsDown = Set<Int>()       // CG button numbers
    private var keysDown = Set<UInt16>()
    private var capsLock = false
    private var lastClick: (button: Int, time: TimeInterval, point: CGPoint, count: Int64)?
    private var warnedAboutPermission = false
    private var clickNumber: Int64 = 0
    private var checkedAtLoginWindow = Set<String>()

    private let debugLock = NSLock()
    private var debug = DebugState()

    init(atLoginWindow: Bool = false) {
        self.atLoginWindow = atLoginWindow
        source = atLoginWindow ? nil : CGEventSource(stateID: .hidSystemState)
    }

    func debugState() -> DebugState {
        debugLock.lock(); defer { debugLock.unlock() }
        var copy = debug
        copy.injecting = !dryRun
        return copy
    }

    func handle(_ data: Data) {
        queue.async { self.process([UInt8](data)) }
    }

    func releaseAll() {
        queue.async {
            for key in self.keysDown { self.postKey(key, down: false, isRepeat: false) }
            for button in self.buttonsDown { self.postButton(button, down: false) }
            self.keysDown.removeAll()
            self.buttonsDown.removeAll()
            self.updateDebug(event: "release all")
        }
    }

    // MARK: - Decoding

    private func process(_ b: [UInt8]) {
        guard let first = b.first, let type = InputMessage(rawValue: first) else { return }
        func u16(_ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
        func i16(_ i: Int) -> Int16 { Int16(bitPattern: u16(i)) }

        switch type {
        case .mouseMove where b.count >= 5:
            moveTo(normalizedX: u16(1), normalizedY: u16(3))
        case .mouseButton where b.count >= 7:
            moveTo(normalizedX: u16(3), normalizedY: u16(5), postEvent: false)
            // DOM: 0 left, 1 middle, 2 right, 3 back, 4 forward. CG: 0 left, 1 right, 2 middle, 3+, ...
            let domButton = Int(b[1])
            let cgButton = [0, 2, 1, 3, 4][min(domButton, 4)]
            postButton(cgButton, down: b[2] != 0)
        case .wheel where b.count >= 5:
            postScroll(dx: Int32(i16(1)), dy: Int32(i16(3)))
        case .key where b.count >= 5:
            postKey(u16(3), down: b[1] != 0, isRepeat: b[2] & 1 != 0)
        case .mediaKey where b.count >= 3:
            postMediaKey(Int(b[2]), down: b[1] != 0)
        default:
            break
        }
    }

    // MARK: - Mouse

    private func moveTo(normalizedX: UInt16, normalizedY: UInt16, postEvent: Bool = true) {
        let bounds = CGDisplayBounds(_displayID)
        let nx = Double(normalizedX) / 65535, ny = Double(normalizedY) / 65535
        position = CGPoint(x: bounds.minX + min(nx * bounds.width, bounds.width - 1),
                           y: bounds.minY + min(ny * bounds.height, bounds.height - 1))
        debugLock.lock(); debug.x = nx; debug.y = ny; debugLock.unlock()
        guard postEvent else { return }

        let type: CGEventType
        let button: CGMouseButton
        if buttonsDown.contains(0) {
            type = .leftMouseDragged; button = .left
        } else if buttonsDown.contains(1) {
            type = .rightMouseDragged; button = .right
        } else if let other = buttonsDown.first {
            type = .otherMouseDragged; button = CGMouseButton(rawValue: UInt32(other)) ?? .center
        } else {
            type = .mouseMoved; button = .left
        }
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: position, mouseButton: button) else { return }
        event.flags = currentFlags()
        post(event)
        updateDebug(event: nil)
    }

    private func postButton(_ button: Int, down: Bool) {
        let type: CGEventType
        switch (button, down) {
        case (0, true): type = .leftMouseDown
        case (0, false): type = .leftMouseUp
        case (1, true): type = .rightMouseDown
        case (1, false): type = .rightMouseUp
        case (_, true): type = .otherMouseDown
        case (_, false): type = .otherMouseUp
        }
        if down { buttonsDown.insert(button) } else { buttonsDown.remove(button) }

        // macOS only recognises double/triple clicks if the click count is set.
        let now = ProcessInfo.processInfo.systemUptime
        var count: Int64 = 1
        if down {
            if let last = lastClick, last.button == button, now - last.time <= NSEvent.doubleClickInterval,
               abs(last.point.x - position.x) <= 4, abs(last.point.y - position.y) <= 4 {
                count = last.count + 1
            }
            lastClick = (button, now, position, count)
        } else if let last = lastClick, last.button == button {
            count = last.count
        }

        let cgButton = CGMouseButton(rawValue: UInt32(button)) ?? .center
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: position, mouseButton: cgButton) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: count)
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        if atLoginWindow {
            if down { clickNumber += 1 }
            event.setIntegerValueField(.mouseEventNumber, value: clickNumber)
        }
        event.flags = currentFlags()
        post(event)
        let names = ["left", "right", "middle", "back", "forward"]
        updateDebug(event: "\(button < names.count ? names[button] : "button \(button)") \(down ? "down" : "up")\(count > 1 ? " ×\(count)" : "")")
    }

    private func postScroll(dx: Int32, dy: Int32) {
        // DOM: positive deltaY scrolls content down. CG: positive wheel1 scrolls up.
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: -dy, wheel2: -dx, wheel3: 0) else { return }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.location = position
        event.flags = currentFlags()
        post(event)
        updateDebug(event: "scroll \(dx), \(dy)")
    }

    // MARK: - Keyboard

    /// keycode -> (device-independent flag, device-dependent NX_DEVICE* bit)
    private static let modifiers: [UInt16: (CGEventFlags, UInt64)] = [
        0x38: (.maskShift, 0x02), 0x3C: (.maskShift, 0x04),
        0x3B: (.maskControl, 0x01), 0x3E: (.maskControl, 0x2000),
        0x3A: (.maskAlternate, 0x20), 0x3D: (.maskAlternate, 0x40),
        0x37: (.maskCommand, 0x08), 0x36: (.maskCommand, 0x10),
        0x3F: (.maskSecondaryFn, 0),
    ]
    private static let capsLockKey: UInt16 = 0x39
    private static let keypadKeys: Set<UInt16> = [0x41, 0x43, 0x45, 0x47, 0x4B, 0x4C, 0x4E, 0x51,
                                                  0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C]
    private static let arrowKeys: Set<UInt16> = [0x7B, 0x7C, 0x7D, 0x7E]
    /// F-keys, Help, Home, End, Page Up/Down, Forward Delete: macOS marks these with the Fn flag.
    private static let functionKeys: Set<UInt16> = [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F,
                                                    0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A,
                                                    0x72, 0x73, 0x77, 0x74, 0x79, 0x75]

    private func currentFlags() -> CGEventFlags {
        var flags = CGEventFlags(rawValue: 0x100)  // NX_NONCOALSESCEDMASK, present on all real events
        for key in keysDown {
            if let (mask, device) = InputInjector.modifiers[key] {
                flags.insert(mask)
                flags.insert(CGEventFlags(rawValue: device))
            }
        }
        if capsLock { flags.insert(.maskAlphaShift) }
        return flags
    }

    private func postKey(_ keycode: UInt16, down: Bool, isRepeat: Bool) {
        if keycode == InputInjector.capsLockKey {
            if down && !isRepeat { capsLock.toggle() }
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keycode, keyDown: down) else { return }
            event.type = .flagsChanged
            event.flags = currentFlags()
            post(event)
            updateDebug(event: "Caps Lock \(capsLock ? "on" : "off")")
            return
        }

        if InputInjector.modifiers[keycode] != nil {
            if down { keysDown.insert(keycode) } else { keysDown.remove(keycode) }
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keycode, keyDown: down) else { return }
            event.type = .flagsChanged
            event.flags = currentFlags()
            post(event)
            updateDebug(event: String(format: "modifier 0x%02X %@", keycode, down ? "down" : "up"))
            return
        }

        if down { keysDown.insert(keycode) } else { keysDown.remove(keycode) }
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keycode, keyDown: down) else { return }
        var flags = currentFlags()
        if InputInjector.keypadKeys.contains(keycode) { flags.insert(.maskNumericPad) }
        if InputInjector.arrowKeys.contains(keycode) { flags.formUnion([.maskNumericPad, .maskSecondaryFn]) }
        if InputInjector.functionKeys.contains(keycode) { flags.insert(.maskSecondaryFn) }
        event.flags = flags
        if isRepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        post(event)
        updateDebug(event: String(format: "key 0x%02X %@%@", keycode, down ? "down" : "up", isRepeat ? " (repeat)" : ""))
    }

    /// Volume and media keys are "system defined" events, not key codes.
    private func postMediaKey(_ key: Int, down: Bool) {
        updateDebug(event: "media key \(key) \(down ? "down" : "up")")
        guard !dryRun else { return }
        DispatchQueue.main.async { [tap] in
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
            let data1 = (key << 16) | ((down ? 0xA : 0xB) << 8)
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags,
                                           timestamp: 0, windowNumber: 0, context: nil,
                                           subtype: 8, data1: data1, data2: -1)
            event?.cgEvent?.post(tap: tap)
        }
    }

    // MARK: - Posting

    private func post(_ event: CGEvent) {
        guard !dryRun else { return }
        if !warnedAboutPermission && !CGPreflightPostEventAccess() {
            warnedAboutPermission = true
            Log.warn("Accessibility permission is missing: keyboard and mouse input will be ignored by macOS")
        }
        if event.type == .keyDown { checkArrival(of: .keyDown, named: "key press") }
        if event.type == .leftMouseDown { checkArrival(of: .leftMouseDown, named: "click") }
        event.post(tap: tap)
    }

    /// The login window can only be tried on a Mac where somebody switches accounts, so note
    /// in the log whether the first key and click got through. Never which key it was: people
    /// type passwords there.
    private func checkArrival(of type: CGEventType, named name: String) {
        guard atLoginWindow, checkedAtLoginWindow.insert(name).inserted else { return }
        let before = CGEventSource.counterForEventType(.combinedSessionState, eventType: type)
        queue.asyncAfter(deadline: .now() + 1) {
            let arrived = CGEventSource.counterForEventType(.combinedSessionState, eventType: type) != before
            if arrived {
                Log.info("First \(name) from the laptop reached the login window's session")
            } else {
                Log.warn("The first \(name) from the laptop did not reach the login window's session")
            }
        }
    }

    private func updateDebug(event: String?) {
        debugLock.lock()
        debug.eventCount += 1
        if let event { debug.lastEvent = event }
        let names = ["L", "R", "M", "B", "F"]
        debug.buttons = buttonsDown.sorted().map { $0 < names.count ? names[$0] : "\($0)" }.joined(separator: "+")
        debugLock.unlock()
    }
}
