import AppKit
import CoreGraphics
import Darwin
import Foundation

/// What macOS says about the login session this process runs in.
///
/// With fast user switching several accounts are logged in at once, each with its own copy of
/// MacKVM, and the login window is a session of its own. Only one of them is on the screen
/// ("on the console"), and only that one can be captured and controlled.
struct ConsoleState: Equatable {
    /// nil when the process has no window-server session (for example over SSH).
    var onConsole: Bool?
    /// False at the login window, true once somebody has logged in to this session.
    var loginDone: Bool?
    var locked = false
    /// Owner of /dev/console: the user on the screen, or root at the login window.
    var consoleUID: uid_t?

    static func current() -> ConsoleState {
        var state = ConsoleState()
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any] {
            state.onConsole = session["kCGSSessionOnConsoleKey"] as? Bool ?? false
            state.loginDone = session["kCGSessionLoginDoneKey"] as? Bool
            state.locked = session["CGSSessionScreenIsLocked"] as? Bool ?? false
        }
        var info = stat()
        if stat("/dev/console", &info) == 0 { state.consoleUID = info.st_uid }
        return state
    }

    /// Whether this copy of MacKVM is the one the laptop should reach.
    func shouldServe(loginWindow: Bool, uid: uid_t) -> Bool {
        if loginWindow {
            // launchd normally ends the login-window copy when somebody logs in. If it
            // outlives that, it must not keep the port from the user's copy.
            guard onConsole != false, loginDone != true else { return false }
            return loginDone == false || consoleUID == 0
        }
        return onConsole ?? (consoleUID == uid)
    }
}

/// Watches whether this session is on the screen, and whether it is locked. Main thread only.
final class ConsoleMonitor {
    var onChange: ((ConsoleState) -> Void)?
    private(set) var state = ConsoleState.current()
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.check() })
        }
        // The notifications are not documented for the login window, and locking has none.
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.check() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.removeAll()
    }

    private func check() {
        let now = ConsoleState.current()
        guard now != state else { return }
        state = now
        onChange?(now)
    }
}

/// Account switching from the laptop needs a copy of MacKVM at the login window, which
/// scripts/account-switching.sh installs for the whole Mac.
enum AccountSwitching {
    static let agentPath = "/Library/LaunchAgents/dev.mackvm.loginwindow.plist"

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: agentPath) }

    /// Shows the login window and leaves the current user logged in, like "Login Window…" in
    /// the fast user switching menu. macOS has no public call for this, so it is looked up at
    /// runtime; false if this macOS does not have it.
    static func showLoginWindow() -> Bool {
        guard let library = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
              let symbol = dlsym(library, "SACSwitchToLoginWindow") else { return false }
        typealias Function = @convention(c) () -> Int32
        let result = unsafeBitCast(symbol, to: Function.self)()
        Log.info("Switching to the login window (result \(result))")
        return true
    }
}
