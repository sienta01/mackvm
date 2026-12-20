import AppKit

Settings.shared.applyCommandLine(CommandLine.arguments)
Log.setup(loginWindow: Settings.shared.loginWindowMode)
Log.info("MacKVM starting (pid \(getpid()), macOS \(ProcessInfo.processInfo.operatingSystemVersionString))")

// Without this, writing to a closed socket would kill the process.
signal(SIGPIPE, SIG_IGN)

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
// At the login window there is no Dock, menu bar or user to show anything to.
app.setActivationPolicy(Settings.shared.loginWindowMode ? .prohibited : .accessory)

// launchd ends the login-window copy with SIGTERM when somebody logs in. Let go of the port
// properly, because that user's MacKVM is about to ask for it.
signal(SIGTERM, SIG_IGN)
let terminated = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
terminated.setEventHandler { delegate.shutDown { exit(0) } }
terminated.resume()

app.run()
