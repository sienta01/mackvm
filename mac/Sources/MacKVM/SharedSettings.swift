import Foundation

/// Settings that every account and the login window must agree on, so that the laptop stays
/// connected when another account comes on the screen: the access code and who may connect.
///
/// scripts/account-switching.sh creates the folder, readable and writable by administrators
/// only. Without it (or for an account that is not an administrator) each account uses its own.
struct SharedSettings {
    static let standard = SharedSettings(
        fileURL: URL(fileURLWithPath: "/Library/Application Support/MacKVM/shared.json"))

    let fileURL: URL

    /// The folder exists and this account may use it.
    var isAvailable: Bool {
        FileManager.default.isWritableFile(atPath: fileURL.deletingLastPathComponent().path)
    }

    func read() -> [String: Any] {
        guard let data = try? Data(contentsOf: fileURL) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    subscript(key: String) -> Any? { read()[key] }

    @discardableResult
    func set(_ values: [String: Any]) -> Bool {
        guard isAvailable else { return false }
        let merged = read().merging(values) { _, new in new }
        do {
            let data = try JSONSerialization.data(withJSONObject: merged, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: fileURL, options: .atomic)
            // New files get the folder's group (admin); let its members change the file too.
            try FileManager.default.setAttributes([.posixPermissions: 0o660], ofItemAtPath: fileURL.path)
            return true
        } catch {
            Log.warn("Could not save the settings shared between accounts: \(error.localizedDescription)")
            return false
        }
    }
}
