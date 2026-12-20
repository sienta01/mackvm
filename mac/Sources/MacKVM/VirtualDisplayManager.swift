import CoreGraphics
import CVirtualDisplay
import Foundation

/// What virtual display to create for a given laptop panel.
struct DisplayPlan: Equatable, CustomStringConvertible {
    /// Backing pixels of the virtual display (this is also the stream size).
    let pixelWidth: Int
    let pixelHeight: Int
    let hiDPI: Bool

    var description: String {
        hiDPI ? "\(pixelWidth)x\(pixelHeight) Retina (looks like \(pixelWidth / 2)x\(pixelHeight / 2))"
              : "\(pixelWidth)x\(pixelHeight)"
    }

    /// Largest frame H.264 level 5.2 allows (36 864 macroblocks), with a little margin.
    static let maxPixels = 8_800_000

    static func make(for screen: ClientScreen, scaling: ScalingMode) -> DisplayPlan {
        let w = max(640, screen.pixelWidth), h = max(400, screen.pixelHeight)
        func even(_ v: Double) -> Int { Int((v / 2).rounded()) * 2 }

        var plan: DisplayPlan
        switch scaling {
        case .native:
            plan = DisplayPlan(pixelWidth: even(Double(w)), pixelHeight: even(Double(h)), hiDPI: false)
        case .retina:
            plan = DisplayPlan(pixelWidth: even(Double(w)), pixelHeight: even(Double(h)), hiDPI: true)
        case .matchWindows:
            // Same workspace as Windows (panel / scale), rendered at 2x and scaled down by the client,
            // the way macOS "looks like" modes work on a MacBook.
            let s = screen.scale
            if s < 1.2 {
                plan = DisplayPlan(pixelWidth: even(Double(w)), pixelHeight: even(Double(h)), hiDPI: false)
            } else {
                plan = DisplayPlan(pixelWidth: even(2 * Double(w) / s), pixelHeight: even(2 * Double(h) / s), hiDPI: true)
            }
        case .auto:
            let retina = screen.scale >= 1.75
            plan = DisplayPlan(pixelWidth: even(Double(w)), pixelHeight: even(Double(h)), hiDPI: retina)
        }

        // Stay within what H.264 hardware decoders accept.
        let pixels = plan.pixelWidth * plan.pixelHeight
        if pixels > maxPixels {
            let f = (Double(maxPixels) / Double(pixels)).squareRoot()
            // Keep multiples of 4 so a Retina mode stays an integer number of points.
            plan = DisplayPlan(pixelWidth: Int(Double(plan.pixelWidth) * f) / 4 * 4,
                               pixelHeight: Int(Double(plan.pixelHeight) * f) / 4 * 4,
                               hiDPI: plan.hiDPI)
        }
        return plan
    }
}

/// Owns at most one virtual display. It stays alive between connections so windows do not
/// jump around, and is recreated only when a laptop with a different panel connects.
final class VirtualDisplayManager {
    private var display: KVMVirtualDisplay?
    private(set) var plan: DisplayPlan?
    private var mirrorFixes = 0

    var displayID: CGDirectDisplayID? { display?.displayID }
    var isActive: Bool { display != nil }

    static var isSupported: Bool { KVMVirtualDisplay.isAvailable() }

    /// CGVirtualDisplaySettings.refreshDeadline. The macOS default (0, "none") lets the
    /// WindowServer refresh a display that nothing physical drives at an erratic 30–45 Hz;
    /// measured on macOS 27 with a 3200x2100 Retina display, 1 ms gives 55–60 fps capture
    /// (1/60 s pins it at 30). `--refresh-deadline 0` restores the macOS default.
    static let refreshDeadline = 0.001

    /// Must be called on the main thread.
    @MainActor
    func ensure(_ plan: DisplayPlan) async throws -> CGDirectDisplayID {
        if let display, self.plan == plan {
            return display.displayID
        }
        destroy()
        guard KVMVirtualDisplay.isAvailable() else {
            throw KVMError.message("This version of macOS does not offer virtual displays; choose \"Mirror the main display\" instead.")
        }
        // How the Mac's own screens are set up, to put them back if macOS mirrors them.
        let before = ScreenSnapshot.capture()
        let ppi: Double = plan.hiDPI ? 220 : 110
        let size = CGSize(width: Double(plan.pixelWidth) / ppi * 25.4, height: Double(plan.pixelHeight) / ppi * 25.4)
        let serial = UInt32(truncatingIfNeeded: plan.pixelWidth &* 10_000 &+ plan.pixelHeight &+ (plan.hiDPI ? 1 : 0))
        guard let created = KVMVirtualDisplay(name: "MacKVM Display", pixelWidth: UInt(plan.pixelWidth),
                                              pixelHeight: UInt(plan.pixelHeight), hiDPI: plan.hiDPI,
                                              refreshRate: 60, sizeInMillimeters: size, serialNumber: serial,
                                              refreshDeadline: Settings.shared.refreshDeadlineOverride ?? VirtualDisplayManager.refreshDeadline) else {
            throw KVMError.message("macOS refused to create a \(plan) virtual display")
        }
        display = created
        self.plan = plan
        Log.info("Created virtual display \(created.displayID): \(plan), refresh deadline \(Settings.shared.refreshDeadlineOverride ?? VirtualDisplayManager.refreshDeadline) s")

        let id = created.displayID
        let besideMonitor = !before.modes.isEmpty
        mirrorFixes = 0
        // The modes appear shortly after creation; pick the one matching the plan. macOS may
        // mirror the new display with a monitor straight away: undo that first.
        for attempt in 0..<20 {
            if besideMonitor { await separateIfMirrored(id, plan: plan, restoring: before) }
            if VirtualDisplayManager.selectMode(displayID: id, plan: plan, log: attempt == 0) { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        if besideMonitor {
            Task { @MainActor [weak self] in await self?.watchMirroring(id, plan: plan, restoring: before) }
        }
        return id
    }

    func destroy() {
        if let display {
            Log.info("Removing virtual display \(display.displayID)")
        }
        display = nil
        plan = nil
    }

    // MARK: - Other screens

    /// The Mac's other screens: their modes and which one has the menu bar.
    struct ScreenSnapshot {
        var modes: [CGDirectDisplayID: CGDisplayMode] = [:]
        var main: CGDirectDisplayID = kCGNullDirectDisplay

        static func capture() -> ScreenSnapshot {
            var snapshot = ScreenSnapshot(main: CGMainDisplayID())
            for id in VirtualDisplayManager.otherDisplays() {
                if let mode = CGDisplayCopyDisplayMode(id) { snapshot.modes[id] = mode }
            }
            return snapshot
        }
    }

    static func onlineDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// Online displays that are not MacKVM's own (monitors, Sidecar, other apps' virtual displays).
    static func otherDisplays() -> [CGDirectDisplayID] {
        onlineDisplays().filter { CGDisplayVendorNumber($0) != KVMVirtualDisplay.vendorID }
    }

    /// Displays that share a mirror set with `id`, whichever of them is the primary.
    static func mirrorPartners(of id: CGDirectDisplayID) -> [CGDirectDisplayID] {
        let primary = CGDisplayMirrorsDisplay(id)
        let root = primary != kCGNullDirectDisplay ? primary : id
        return onlineDisplays().filter { other in
            other != id && (other == root || CGDisplayMirrorsDisplay(other) == root)
        }
    }

    /// How long after creating a display macOS may still mirror it.
    static let mirrorWatchSeconds = 4.0

    /// macOS may put a new display into a mirror set with a monitor that is already there,
    /// and then runs the monitor at the virtual display's resolution (a 2560x1440 monitor
    /// dropped to 1920x1080). MacKVM's display is a screen of its own beside the monitor,
    /// the way Maccar's is: undo the mirroring, give the monitors back their modes and the
    /// menu bar its screen. Saved permanently, so macOS remembers it for this set of screens
    /// and does not mirror it again.
    @MainActor
    private func separateIfMirrored(_ id: CGDirectDisplayID, plan: DisplayPlan, restoring before: ScreenSnapshot) async {
        guard display?.displayID == id, mirrorFixes < 3 else { return }
        let partners = Self.mirrorPartners(of: id)
        guard !partners.isEmpty else { return }
        mirrorFixes += 1
        Log.info("macOS mirrored the virtual display with display \(partners.map(String.init).joined(separator: ", ")); making it a separate screen")
        Self.unmirror([id] + partners)
        // Let WindowServer settle before looking at modes and positions.
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard display?.displayID == id else { return }
        Self.restore(before, except: id)
    }

    /// WindowServer can also apply a remembered mirror a moment after the display appears.
    @MainActor
    private func watchMirroring(_ id: CGDirectDisplayID, plan: DisplayPlan, restoring before: ScreenSnapshot) async {
        let end = Date().addingTimeInterval(Self.mirrorWatchSeconds)
        while Date() < end, display?.displayID == id {
            let fixes = mirrorFixes
            await separateIfMirrored(id, plan: plan, restoring: before)
            if mirrorFixes != fixes { Self.selectMode(displayID: id, plan: plan, log: false) }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private static func unmirror(_ ids: [CGDirectDisplayID]) {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        for id in ids where CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay {
            CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
        }
        let result = CGCompleteDisplayConfiguration(config, .permanently)
        if result != .success { Log.warn("Could not turn off mirroring: error \(result.rawValue)") }
    }

    private static func sameMode(_ a: CGDisplayMode, _ b: CGDisplayMode) -> Bool {
        a.pixelWidth == b.pixelWidth && a.pixelHeight == b.pixelHeight && a.width == b.width
            && abs(a.refreshRate - b.refreshRate) < 0.5
    }

    /// Puts the other screens back in their earlier modes, then gives the menu bar back to the
    /// screen that had it, moving every screen by the same amount so the arrangement stays.
    private static func restore(_ before: ScreenSnapshot, except virtualID: CGDirectDisplayID) {
        let online = Set(onlineDisplays())
        var config: CGDisplayConfigRef?
        var changed: [String] = []
        if CGBeginDisplayConfiguration(&config) == .success {
            let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
            for (id, old) in before.modes where id != virtualID && online.contains(id) {
                guard let now = CGDisplayCopyDisplayMode(id), !sameMode(now, old) else { continue }
                let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
                let target = modes.first { $0.ioDisplayModeID == old.ioDisplayModeID && sameMode($0, old) } ?? old
                CGConfigureDisplayWithDisplayMode(config, id, target, nil)
                changed.append("display \(id) back to \(target.width)x\(target.height) @\(Int(target.refreshRate.rounded())) Hz")
            }
            if changed.isEmpty {
                CGCancelDisplayConfiguration(config)
            } else {
                let result = CGCompleteDisplayConfiguration(config, .permanently)
                Log.info("Set \(changed.joined(separator: ", ")): \(result == .success ? "ok" : "error \(result.rawValue)")")
            }
        }

        let main = before.main
        guard main != kCGNullDirectDisplay, main != virtualID, online.contains(main), CGMainDisplayID() != main,
              CGBeginDisplayConfiguration(&config) == .success else { return }
        let shift = CGDisplayBounds(main).origin
        for id in online where CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay {
            let origin = CGDisplayBounds(id).origin
            CGConfigureDisplayOrigin(config, id, Int32(origin.x - shift.x), Int32(origin.y - shift.y))
        }
        let result = CGCompleteDisplayConfiguration(config, .permanently)
        Log.info("Menu bar back on display \(main): \(result == .success ? "ok" : "error \(result.rawValue)")")
    }

    /// Current backing size of a display in pixels.
    static func pixelSize(of displayID: CGDirectDisplayID) -> (Int, Int) {
        if let mode = CGDisplayCopyDisplayMode(displayID) {
            return (mode.pixelWidth, mode.pixelHeight)
        }
        return (Int(CGDisplayPixelsWide(displayID)), Int(CGDisplayPixelsHigh(displayID)))
    }

    /// Switches the display to the mode whose backing size matches the plan.
    @discardableResult
    static func selectMode(displayID: CGDirectDisplayID, plan: DisplayPlan, log: Bool) -> Bool {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode], !modes.isEmpty else {
            return false
        }
        if log || Log.verbose {
            let list = modes.map { "\($0.width)x\($0.height)@\($0.pixelWidth)x\($0.pixelHeight)" }.joined(separator: ", ")
            Log.info("Display \(displayID) modes: \(list)")
        }
        let wantPointWidth = plan.hiDPI ? plan.pixelWidth / 2 : plan.pixelWidth
        let matching = modes.filter { $0.pixelWidth == plan.pixelWidth && $0.pixelHeight == plan.pixelHeight && $0.isUsableForDesktopGUI() }
        guard let mode = matching.first(where: { $0.width == wantPointWidth }) ?? matching.first else {
            return false
        }
        if let current = CGDisplayCopyDisplayMode(displayID),
           current.pixelWidth == mode.pixelWidth, current.width == mode.width {
            return true
        }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        CGConfigureDisplayWithDisplayMode(config, displayID, mode, nil)
        let result = CGCompleteDisplayConfiguration(config, .forSession)
        Log.info("Display \(displayID) set to \(mode.width)x\(mode.height) points (\(mode.pixelWidth)x\(mode.pixelHeight) pixels): \(result == .success ? "ok" : "error \(result.rawValue)")")
        return result == .success
    }
}
