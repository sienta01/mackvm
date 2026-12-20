import AppKit
import CoreGraphics
import Foundation
import IOKit.pwr_mgt

/// Keeps the Mac's display awake while a laptop is connected.
final class PowerAssertion {
    private var assertion: IOPMAssertionID = 0

    func begin() {
        guard assertion == 0 else { return }
        let reason = "MacKVM is streaming to a connected laptop" as CFString
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &assertion)
        // Wake the display if it was asleep.
        var activity: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity(reason, kIOPMUserActiveLocal, &activity)
    }

    func end() {
        guard assertion != 0 else { return }
        IOPMAssertionRelease(assertion)
        assertion = 0
    }
}

/// Keeps the Mac from idle-sleeping, so a laptop plugged in later can always reach it.
/// The display may still sleep; it wakes when a laptop connects.
final class SystemAwake {
    private var assertion: IOPMAssertionID = 0

    func set(_ on: Bool) {
        if on && assertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "MacKVM keeps the Mac reachable for the laptop" as CFString, &assertion)
        } else if !on && assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
    }
}

/// Two-way plain-text clipboard sync.
final class ClipboardSync {
    /// Called on the main thread when the Mac's clipboard changes.
    var onLocalChange: ((String) -> Void)?

    private var timer: Timer?
    private var lastChangeCount = 0
    private var lastText: String?

    func start() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.timer == nil else { return }
            self.lastChangeCount = NSPasteboard.general.changeCount
            self.timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
        }
    }

    func stop() {
        DispatchQueue.main.async {
            self.timer?.invalidate()
            self.timer = nil
        }
    }

    /// Text copied on the laptop.
    func setRemoteText(_ text: String) {
        DispatchQueue.main.async {
            let pb = NSPasteboard.general
            guard pb.string(forType: .string) != text else { return }
            pb.clearContents()
            pb.setString(text, forType: .string)
            self.lastChangeCount = pb.changeCount
            self.lastText = text
        }
    }

    private func poll() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount
        guard let text = pb.string(forType: .string), text != lastText, text.utf8.count <= 1_000_000 else { return }
        lastText = text
        onLocalChange?(text)
    }
}

enum Permissions {
    static var screenRecording: Bool { CGPreflightScreenCaptureAccess() }
    static var accessibility: Bool { CGPreflightPostEventAccess() }

    static func requestScreenRecording() {
        if !CGRequestScreenCaptureAccess() { openSettings("Privacy_ScreenCapture") }
    }

    static func requestAccessibility() {
        if !CGRequestPostEventAccess() { openSettings("Privacy_Accessibility") }
    }

    static func openSettings(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
