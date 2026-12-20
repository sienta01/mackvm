import Foundation

/// Minimal logger: writes to ~/Library/Logs/MacKVM/mackvm.log (rotated at 1 MB) and stderr.
/// At the login window there is no user, so that copy writes to /Library/Logs/MacKVM.
enum Log {
    private static let queue = DispatchQueue(label: "mackvm.log")
    private static var handle: FileHandle?
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static var verbose = false

    private(set) static var fileURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/MacKVM", isDirectory: true)
        .appendingPathComponent("mackvm.log")

    static func setup(loginWindow: Bool = false) {
        queue.sync {
            if loginWindow { fileURL = URL(fileURLWithPath: "/Library/Logs/MacKVM/login-window.log") }
            let fm = FileManager.default
            try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = (try? fm.attributesOfItem(atPath: fileURL.path))?[.size] as? UInt64, size > 1_000_000 {
                let old = fileURL.appendingPathExtension("1")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: fileURL, to: old)
            }
            if !fm.fileExists(atPath: fileURL.path) {
                fm.createFile(atPath: fileURL.path, contents: nil)
            }
            handle = try? FileHandle(forWritingTo: fileURL)
            _ = try? handle?.seekToEnd()
        }
    }

    static func info(_ message: @autoclosure () -> String) { write("INFO", message()) }
    static func warn(_ message: @autoclosure () -> String) { write("WARN", message()) }
    static func error(_ message: @autoclosure () -> String) { write("ERROR", message()) }
    static func debug(_ message: @autoclosure () -> String) {
        if verbose { write("DEBUG", message()) }
    }

    private static func write(_ level: String, _ message: String) {
        let now = Date()
        queue.async {
            let line = "\(formatter.string(from: now)) [\(level)] \(message)\n"
            let data = Data(line.utf8)
            FileHandle.standardError.write(data)
            try? handle?.write(contentsOf: data)
        }
    }
}
